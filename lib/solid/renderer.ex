defmodule Solid.Renderer do
  @moduledoc false

  alias Solid.{Argument, BinaryCondition, Context, Object, Renderable, StandardFilter, Text}
  alias Solid.Tags.{BreakTag, ContinueTag, ForTag, IncludeTag, RenderTag}

  # MG text nodes are single-element lists. Objects remain scalar strings.
  @compile {:inline, text: 2}
  def text(value, :mg), do: [value]
  def text(value, :liquid), do: value

  # Static loop rows contain literal text and empty tag placeholders.
  def static_row(row, :liquid), do: row

  def static_row(row, :mg),
    do: Enum.map(row, fn value -> if is_binary(value), do: [value], else: value end)

  def to_binary(output, :liquid), do: IO.iodata_to_binary(output)
  def to_binary(output, :mg), do: IO.chardata_to_string(output)

  # A single include comprising the entire template cannot reuse its own
  # result. Nested renders, including loop bodies, still share their memo.
  def render_root([{:include, name, argument, loc}], context, options) do
    args = include_args(argument, context.vars, context, nil)
    {result, context} = IncludeTag.render_partial(name, args, loc, context, options, :once)
    {[List.wrap(result)], context}
  catch
    {exp, result, context} when exp in [:break_exp, :continue_exp] ->
      throw({exp, [result], context})
  end

  def render_root(entries, context, options), do: render(entries, context, options)

  # Run prepared instructions and raw parse tree entries in the same pass.
  # Keep assigns outside the context until a tag or caller can observe them.
  @spec render(list(), Context.t(), keyword()) :: {iolist(), Context.t()}
  def render(entries, context, options) do
    {output, vars, context} = run(entries, context.vars, context, nil, options, [])
    {output, put_vars(context, vars)}
  end

  @compile {:inline, include_args: 4}
  defp include_args(nil, _, _, _), do: %{}

  defp include_args({key, expr}, vars, context, binding),
    do: %{key => value(expr, vars, context, binding)}

  # A for tag enters with the current assigns already in the context.
  def lookup_variable(lookup, context), do: value(lookup, context.vars, context, nil)

  @compile {:inline, put_vars: 2}
  defp put_vars(%{vars: vars} = context, vars), do: context
  defp put_vars(context, vars), do: %{context | vars: vars}

  # A partial consisting only of output and branches can read directly from
  # the caller's scopes. It cannot change assignments or control flow.
  def render_include(entries, args, context, options) do
    {text, _, context} = run(entries, args, context, :include, options, [])
    {text, context}
  end

  # A partial interpolating only the bound value can build each output
  # row in order, without a new scope or a reversed intermediate list.
  def render_rows(values, key, entries, context, opts) do
    case fields(entries, key) do
      nil -> render_items(values, key, entries, context, opts)
      fields -> {:lists.map(&row(fields, &1, context), values), context}
    end
  end

  defp fields([], _), do: []

  defp fields([text | rest], key) when is_binary(text) do
    if tail = fields(rest, key), do: [text | tail]
  end

  defp fields([{:out, {:get, key, path}} | rest], key) do
    if tail = fields(rest, key), do: [path | tail]
  end

  defp fields(_, _), do: nil

  defp row([], _, _), do: []

  defp row([text | rest], item, context) when is_binary(text),
    do: [text(text, context.render_mode) | row(rest, item, context)]

  defp row([[field] | rest], item, context)
       when not is_struct(item) and is_binary(:erlang.map_get(field, item)),
       do: [:erlang.map_get(field, item) | row(rest, item, context)]

  defp row([[key] = path | rest], item, context) when is_list(item) and key in ["first", "last"],
    do: [Argument.stringify!(access(item, path, context)) | row(rest, item, context)]

  defp row([path | rest], item, context),
    do: [
      Argument.stringify!(access(item, path, context), context.render_mode)
      | row(rest, item, context)
    ]

  # Only fully prepared loops without references to forloop use this path.
  # Passing the current binding directly avoids two map updates per item.
  def render_items(values, key, entries, context, opts) do
    items(values, key, entries, context.vars, context, opts, [])
  end

  defp items([], _, _, vars, context, _, acc), do: {:lists.reverse(acc), %{context | vars: vars}}

  defp items([item | rest], key, body, vars, context, opts, acc) do
    {row, vars, context} = run(body, vars, context, {key, item}, opts, [])
    items(rest, key, body, vars, context, opts, [row | acc])
  end

  defp run([], vars, context, _binding, _opts, []), do: {[], vars, context}
  defp run([], vars, context, _binding, _opts, [_] = acc), do: {acc, vars, context}
  defp run([], vars, context, _binding, _opts, acc), do: {:lists.reverse(acc), vars, context}

  defp run([text], vars, context, _binding, _opts, acc) when is_binary(text),
    do: {:lists.reverse(acc, [text(text, context.render_mode)]), vars, context}

  # Consume a text and lookup pair together. There are no filter errors
  # to trap for a simple variable.
  defp run([text, {:out, {:get, _, _} = expr} | rest], vars, context, binding, opts, acc)
       when is_binary(text) do
    value = value(expr, vars, context, binding)

    run(rest, vars, context, binding, opts, [
      Argument.stringify_lookup!(value, expr, context),
      text(text, context.render_mode) | acc
    ])
  end

  defp run([text | rest], vars, context, binding, opts, acc) when is_binary(text) do
    run(rest, vars, context, binding, opts, [text(text, context.render_mode) | acc])
  end

  defp run([%Solid.Tags.RawTag{text: value} | rest], vars, context, binding, opts, acc) do
    output = raw(value, context.render_mode)
    run(rest, vars, context, binding, opts, [[output] | acc])
  end

  defp run([{:emit, output} | rest], vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [output | acc])

  defp run([{:cycle, name, cycle} | rest], vars, context, binding, opts, acc) do
    {context, literal} = Context.advance_cycle(context, name, cycle)
    output = if literal, do: [literal.value], else: []
    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run([{:counter, op, key, loc} | rest], vars, context, binding, opts, acc) do
    {output, context} =
      Solid.Tags.CounterTag.count(
        op,
        key,
        read(context.counter_vars, key, context),
        loc,
        context
      )

    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run([%BreakTag{} | _], vars, context, _, _, acc),
    do: throw({:break_exp, :lists.reverse([[] | acc]), put_vars(context, vars)})

  defp run([%ContinueTag{} | _], vars, context, _, _, acc),
    do: throw({:continue_exp, :lists.reverse([[] | acc]), put_vars(context, vars)})

  # A lookup without filters cannot signal a filter error.
  defp run([{operation, {:get, _, _} = expr} | rest], vars, context, binding, opts, acc)
       when operation in [:out, :echo] do
    value = value(expr, vars, context, binding)
    output = Argument.stringify_lookup!(value, expr, context)
    output = if operation == :echo, do: [output], else: output

    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run([{operation, expr} | rest], vars, %{render_mode: :mg} = context, binding, opts, acc)
       when (operation in [:out, :echo] or elem(operation, 0) == :set) and elem(expr, 0) == :call do
    {result, context} = mg_value(expr, vars, context, binding, :output)
    emit(operation, result, rest, vars, context, binding, opts, acc)
  end

  defp run([{operation, expr} | rest], vars, context, binding, opts, acc)
       when operation in [:out, :echo] or elem(operation, 0) == :set do
    try do
      value(expr, vars, context, binding)
    catch
      {:filter_error, error} when elem(operation, 0) == :set ->
        run(rest, vars, Context.put_errors(context, error), binding, opts, [[] | acc])

      {:filter_error, error} ->
        error = %{error | loc: Solid.Parser.filter_location(error.loc)}
        context = Context.put_errors(context, error)
        emit(operation, Exception.message(error), rest, vars, context, binding, opts, acc)
    else
      value -> emit(operation, value, rest, vars, context, binding, opts, acc)
    end
  end

  defp run([%Text{text: text} | rest], vars, context, binding, opts, acc) do
    run(rest, vars, context, binding, opts, [text(text, context.render_mode) | acc])
  end

  defp run([entry | rest], vars, context, binding, opts, acc) do
    {result, vars, context} =
      try do
        case entry do
          {:include, name, argument, loc} ->
            args = include_args(argument, vars, context, binding)

            {result, context} =
              IncludeTag.render_partial(name, args, loc, put_vars(context, vars), opts)

            {List.wrap(result), vars, context}

          {:case, subject, choices, default} ->
            body = Map.get(choices, value(subject, vars, context, binding), default)
            run(body, vars, context, binding, opts, [])

          {:block, []} when context.render_mode == :mg ->
            {"", vars, context}

          {:block, body} ->
            run(body, vars, context, binding, opts, [])

          {:branch, test, yes, no} ->
            {body, context} = branch(test, yes, no, vars, context, binding)

            case body do
              [] when context.render_mode == :mg -> {"", vars, context}
              [] -> {[], vars, context}
              [text] when is_binary(text) -> {[text(text, context.render_mode)], vars, context}
              _ -> run(body, vars, context, binding, opts, [])
            end

          _ ->
            {result, context} = do_render(entry, put_vars(context, vars), opts)
            {result, context.vars, context}
        end
      catch
        {exp, result, context} when exp in [:break_exp, :continue_exp] ->
          throw({exp, :lists.reverse([result | acc]), context})
      end

    run(rest, vars, context, binding, opts, [result | acc])
  end

  # A raw MG tag returns Unicode code points. Preserve arbitrary byte
  # sequences from the upstream parser if they cannot be decoded.
  defp raw(value, :liquid), do: value

  defp raw(value, :mg) do
    case :unicode.characters_to_list(value) do
      chars when is_list(chars) -> chars
      _ -> value
    end
  end

  @compile {:inline, emit: 8}
  defp emit(:out, value, rest, vars, context, binding, opts, acc),
    do:
      run(rest, vars, context, binding, opts, [
        Argument.stringify!(value, context.render_mode) | acc
      ])

  defp emit(:echo, value, rest, vars, context, binding, opts, acc),
    do:
      run(rest, vars, context, binding, opts, [
        [Argument.stringify!(value, context.render_mode)] | acc
      ])

  defp emit({:set, name}, value, rest, vars, context, binding, opts, acc),
    do: run(rest, Map.put(vars, name, value), context, binding, opts, [[] | acc])

  # Custom spec/render tags can return a keyword tree, including a block
  # containing upstream nodes. Keep the same context and break/continue flow.
  defp do_render({:text, text}, context, _opts), do: {text, context}

  defp do_render({:object, object}, context, opts) do
    {:ok, text, context} = Object.render(object, context, opts)
    {text, context}
  end

  defp do_render({:tag, tag}, context, opts) do
    case Solid.Tag.eval(tag, context, opts) do
      {nil, context} -> {"", context}
      {body, context} -> render(List.wrap(body), context, opts)
    end
  end

  defp do_render(%Object{argument: arg, filters: filters}, context, options) do
    {:ok, result, context} = Argument.render(arg, context, filters, options)
    {result, context}
  end

  defp do_render(tag, context, options) when is_struct(tag) do
    case Renderable.render(tag, context, options) do
      {[], updated} when tag.__struct__ == Solid.Tags.IfTag and context.render_mode == :mg ->
        {"", updated}

      {[], _} = rendered ->
        rendered

      # A planned branch may contain a single literal instead of a
      # text struct. It still has the wrapping of a text node.
      {[value], updated}
      when is_binary(value) and tag.__struct__ in [Solid.Tags.IfTag, Solid.Tags.CaseTag, ForTag] ->
        {[text(value, context.render_mode)], updated}

      {[value], _} = rendered when is_binary(value) ->
        rendered

      # Partials and loops return rendered rows. A loop's unrendered else
      # entries still need to go through the renderer.
      {[row | _], _} = rendered
      when is_list(row) and tag.__struct__ in [ForTag, IncludeTag, RenderTag] ->
        rendered

      {result, context} ->
        render(List.wrap(result), context, options)
    end
  end

  defp do_render(iolist, context, _options), do: {iolist, context}

  defp branch({:truthy, arg}, yes, no, vars, context, binding) do
    if value(arg, vars, context, binding), do: {yes, context}, else: {no, context}
  end

  defp branch({:compare, left, op, right, loc}, yes, no, vars, context, binding) do
    case BinaryCondition.eval_op(
           value(left, vars, context, binding),
           op,
           value(right, vars, context, binding),
           context.render_mode
         ) do
      true ->
        {yes, context}

      false ->
        {no, context}

      {:error, reason} ->
        error = %Solid.ArgumentError{message: reason, loc: loc}
        {[Exception.message(error)], Context.put_errors(context, error)}
    end
  end

  defguardp plain(value)
            when is_binary(value) or is_number(value) or is_atom(value) or is_list(value) or
                   is_tuple(value) or (is_map(value) and not is_struct(value))

  defp value(literal, _, _, _) when not is_tuple(literal), do: literal

  # Include merges scopes at the top level, even for nil values. Choose the
  # winning key *before* walking its path, without constructing a merged map.
  defp value({:get, "parent", path}, _, context, :include),
    do: access(context.counter_vars, path, context)

  defp value({:get, key, []}, args, context, :include)
       when not is_map_key(context.iteration_vars, key) and not is_map_key(context.vars, key) and
              not is_map_key(args, key) and is_binary(:erlang.map_get(key, context.counter_vars)),
       do: :erlang.map_get(key, context.counter_vars)

  defp value({:get, key, [field] = path}, args, context, :include)
       when not is_map_key(context.iteration_vars, key) and not is_map_key(context.vars, key) do
    case args do
      %{^key => %{^field => result} = item} when not is_struct(item) and plain(result) -> result
      %{^key => item} -> access(item, path, context)
      _ -> fetch(context.counter_vars, key, path, context)
    end
  end

  defp value({:get, key, path}, args, context, :include) do
    cond do
      is_map_key(context.iteration_vars, key) ->
        access(:erlang.map_get(key, context.iteration_vars), path, context)

      is_map_key(context.vars, key) ->
        access(:erlang.map_get(key, context.vars), path, context)

      is_map_key(args, key) ->
        access(:erlang.map_get(key, args), path, context)

      true ->
        fetch(context.counter_vars, key, path, context)
    end
  end

  defp value({:get, key, []}, _vars, _context, {key, item}) when plain(item) and not is_nil(item),
    do: item

  defp value({:get, key, [field] = path}, vars, context, {key, item}) do
    case item do
      %{^field => value} when not is_struct(item) and plain(value) and not is_nil(value) -> value
      _ -> lookup_item(item, key, path, vars, context)
    end
  end

  defp value({:get, key, keys}, vars, context, {key, item}),
    do: lookup_item(item, key, keys, vars, context)

  defp value({:get, key, []}, vars, context, _binding) do
    with nil <- read(context.iteration_vars, key, context),
         nil <- read(vars, key, context),
         do: read(context.counter_vars, key, context)
  end

  defp value({:get, key, [field] = path}, vars, context, _binding) do
    case context.iteration_vars do
      %{^key => %{^field => value} = item}
      when not is_struct(item) and plain(value) and not is_nil(value) ->
        value

      _ ->
        lookup(key, path, vars, context)
    end
  end

  defp value({:get, key, keys}, vars, context, _binding), do: lookup(key, keys, vars, context)

  defp value(
         {:index, key, {:get, name, []} = index},
         vars,
         %{render_mode: :mg} = context,
         binding
       ) do
    subscript =
      case value(index, vars, context, binding) do
        nil
        when not is_map_key(vars, name) and not is_map_key(context.iteration_vars, name) and
               not is_map_key(context.counter_vars, name) and
               not (is_tuple(binding) and elem(binding, 0) == name) ->
          name

        value ->
          value
      end

    value({:get, key, [subscript]}, vars, context, binding)
  end

  defp value({:index, key, index}, vars, context, binding) do
    value({:get, key, [value(index, vars, context, binding)]}, vars, context, binding)
  end

  # Evaluate arguments before calling a filter. Only exceptions from the
  # filter itself are converted to Liquid errors.
  defp value({:call, fun, loc, input}, vars, context, binding) do
    v = value(input, vars, context, binding)

    try do
      fun.(v)
    rescue
      e in Solid.ArgumentError ->
        throw({:filter_error, %{e | loc: loc}})

      UndefinedFunctionError ->
        throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

      e in ArgumentError ->
        throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
    end
  end

  defp value({:call, fun, loc, input, arg}, vars, context, binding) do
    v = if is_tuple(input), do: value(input, vars, context, binding), else: input
    a = if is_tuple(arg), do: value(arg, vars, context, binding), else: arg
    binary_filter(fun, loc, v, a)
  end

  defp value({:call, fun, loc, input, arg1, arg2}, vars, context, binding) do
    v = value(input, vars, context, binding)
    a = value(arg1, vars, context, binding)
    b = value(arg2, vars, context, binding)

    try do
      fun.(v, a, b)
    rescue
      e in Solid.ArgumentError ->
        throw({:filter_error, %{e | loc: loc}})

      UndefinedFunctionError ->
        throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

      e in ArgumentError ->
        throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
    end
  end

  @compile {:inline, fast_binary: 3}
  defp fast_binary({:default, _}, a, _) when is_binary(a) and a != "", do: a
  defp fast_binary({:append, _}, a, b) when is_binary(a) and is_binary(b), do: a <> b
  defp fast_binary({:prepend, _}, a, b) when is_binary(a) and is_binary(b), do: b <> a
  defp fast_binary({:plus, _}, a, b) when is_integer(a) and is_integer(b), do: a + b
  defp fast_binary({:minus, _}, a, b) when is_integer(a) and is_integer(b), do: a - b
  defp fast_binary({:times, _}, a, b) when is_integer(a) and is_integer(b), do: a * b

  defp fast_binary({:modulo, _}, a, b) when is_integer(a) and is_integer(b) and b != 0,
    do: Integer.mod(a, b)

  defp fast_binary(_, _, _), do: :fallback

  defp binary_filter({_, fun} = op, loc, a, b) do
    case fast_binary(op, a, b) do
      :fallback -> fun.(a, b)
      value -> value
    end
  rescue
    e in Solid.ArgumentError ->
      throw({:filter_error, %{e | loc: loc}})

    UndefinedFunctionError ->
      throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

    e in ArgumentError ->
      throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
  end

  # Only recurse into the plan for nested calls. Most inputs are a direct
  # lookup or a literal and cannot change the render context.
  @compile {:inline, mg_input: 5}
  defp mg_input(expr, vars, context, binding, next) when elem(expr, 0) == :call,
    do: mg_value(expr, vars, context, binding, next)

  defp mg_input(expr, vars, context, binding, _),
    do: {value(expr, vars, context, binding), context}

  defp mg_value({:call, fun, loc, input}, vars, context, binding, next) do
    {:name, name} = Function.info(fun, :name)
    {v, context} = mg_input(input, vars, context, binding, fun)

    # These typed calls have identical results in both render modes.
    case name do
      name when is_binary(v) and name in ~w(upcase downcase capitalize size escape)a ->
        {fun.(v), context}

      :size when is_list(v) ->
        {length(v), context}

      :ceil when is_number(v) ->
        {ceil(v), context}

      :floor when is_number(v) ->
        {floor(v), context}

      name ->
        mg_filter(name, loc, [v], context, next)
    end
  end

  defp mg_value({:call, {name, fun} = op, loc, input, arg}, vars, context, binding, next) do
    {v, context} = mg_input(input, vars, context, binding, fun)
    a = if is_tuple(arg), do: value(arg, vars, context, binding), else: arg

    case fast_binary(op, v, a) do
      :fallback -> mg_filter(name, loc, [v, a], context, next)
      result -> {result, context}
    end
  end

  defp mg_value({:call, fun, loc, input, a, b}, vars, context, binding, next) do
    {:name, name} = Function.info(fun, :name)
    {v, context} = mg_input(input, vars, context, binding, fun)
    a = value(a, vars, context, binding)
    b = value(b, vars, context, binding)

    case name do
      :slice when is_binary(v) and is_integer(a) and is_integer(b) and b >= 0 ->
        {Solid.StringHelper.slice(v, a, b), context}

      name ->
        mg_filter(name, loc, [v, a, b], context, next)
    end
  end

  # Strict filters and overrides use the tree. A missing filter on the plan
  # therefore always passes its input through without recording an error.
  defp mg_filter(name, loc, [input | _] = args, context, next) do
    name = Atom.to_string(name)

    case Solid.MGFilter.call(name, args, context.matcher_options, next) do
      {:ok, result} ->
        {result, context}

      :error ->
        {input, context}

      :fallback ->
        case StandardFilter.apply(name, args, loc, context.matcher_options) do
          {:ok, result} ->
            {result, context}

          {:error, error} ->
            error = %{error | loc: Solid.Parser.filter_location(loc)}
            {input, Context.put_errors(context, error)}
        end
    end
  end

  # Check the whole path at each scope: a missing or nil field can fall
  # through to a value on a different object of the same name.
  @compile {:inline, read: 3, fetch: 4}
  defp read(data, key, context) do
    case data do
      %{^key => value} when plain(value) -> value
      %{^key => value} -> access(value, [], context)
      _ -> nil
    end
  end

  # MG also searches the next scope when an item has no matcher.
  defp lookup_item(item, key, keys, vars, context) do
    case scoped(item, keys, context) do
      :next -> lookup_vars(key, keys, vars, context)
      {:ok, value} -> value
    end
  end

  defp lookup(key, keys, vars, context) do
    case context.iteration_vars do
      %{^key => item} -> lookup_item(item, key, keys, vars, context)
      _ -> lookup_vars(key, keys, vars, context)
    end
  end

  defp lookup_vars(key, keys, vars, context) do
    case vars do
      %{^key => item} ->
        case scoped(item, keys, context) do
          :next -> fetch(context.counter_vars, key, keys, context)
          {:ok, value} -> value
        end

      _ ->
        fetch(context.counter_vars, key, keys, context)
    end
  end

  defp scoped(item, keys, context) do
    case Solid.Matcher.Builtins.lookup(item, keys, context.matcher_options, context.render_mode) do
      {:ok, nil} -> :next
      {:ok, value} -> {:ok, value}
      {:error, {:protocol_not_implemented, _}} when context.render_mode != :mg -> {:ok, nil}
      _ -> :next
    end
  end

  defp fetch(data, key, keys, context) do
    case data do
      %{^key => value} -> access(value, keys, context)
      _ -> nil
    end
  end

  defp access([first | _], [0], _) when plain(first), do: first

  defp access(value, [], _) when plain(value), do: value

  defp access(data, [key | keys], context) when is_map_key(data, key) and not is_struct(data),
    do: access(:erlang.map_get(key, data), keys, context)

  defp access(value, keys, context) do
    case Solid.Matcher.Builtins.lookup(value, keys, context.matcher_options, context.render_mode) do
      {:ok, result} -> result
      _ -> nil
    end
  end
end
