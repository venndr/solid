defmodule Solid.Renderer do
  @moduledoc false

  alias Solid.{
    Argument,
    BinaryCondition,
    Context,
    DateFormat,
    Object,
    Renderable,
    StandardFilter,
    Text
  }

  alias Solid.Tags.{
    AssignTag,
    BreakTag,
    CaptureTag,
    ContinueTag,
    ForTag,
    IfTag,
    IncludeTag,
    RenderTag
  }

  require DateFormat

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

  # A page or a partial owns its break/continue boundary. The containing
  # loop must still receive the text and errors produced before the tag.
  # A single include comprising the entire template cannot reuse its own
  # result. Nested renders, including loop bodies, still share their memo.
  def render_root([{:include, name, argument, loc}], context, options) do
    args = include_args(argument, context.vars, context, nil)
    {result, context} = IncludeTag.render_partial(name, args, loc, context, options, :once)
    {[List.wrap(result)], context}
  catch
    {exp, result, context} when exp in [:break_exp, :continue_exp] -> {[result], context}
  end

  def render_root(entries, context, options) do
    render(entries, context, options)
  catch
    {exp, result, context} when exp in [:break_exp, :continue_exp] -> {result, context}
  end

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
    case fields(entries, key, context.render_mode) do
      nil -> render_items(values, key, entries, context, opts)
      fields -> {:lists.map(&row(fields, &1, context), values), context}
    end
  end

  defp fields([], _, _), do: []

  defp fields([text | rest], key, mode) when is_binary(text) do
    if tail = fields(rest, key, mode), do: [{:text, text(text, mode)} | tail]
  end

  defp fields([{:out, {:get, key, path}} | rest], key, mode) do
    if tail = fields(rest, key, mode), do: [path | tail]
  end

  defp fields(_, _, _), do: nil

  defp row([], _, _), do: []

  defp row([{:text, text}, [field] | rest], item, context)
       when not is_struct(item) and is_binary(:erlang.map_get(field, item)),
       do: [text, :erlang.map_get(field, item) | row(rest, item, context)]

  defp row([{:text, text} | rest], item, context),
    do: [text | row(rest, item, context)]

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

  defp items([], _, _, vars, context, _, acc), do: {:lists.reverse(acc), put_vars(context, vars)}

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
    value = argument(expr, vars, context, binding)

    run(rest, vars, context, binding, opts, [
      stringify_lookup(value, expr, context),
      text(text, context.render_mode) | acc
    ])
  end

  # Emit a literal and a filtered output in the same pass.
  defp run([text, {:out, expr} | rest], vars, %{render_mode: :mg} = context, binding, opts, acc)
       when is_binary(text) and elem(expr, 0) == :call do
    mg_emit(:out, :output, expr, rest, vars, context, binding, opts, [[text] | acc])
  end

  defp run([text | rest], vars, context, binding, opts, acc) when is_binary(text) do
    run(rest, vars, context, binding, opts, [text(text, context.render_mode) | acc])
  end

  defp run([%Solid.Tags.RawTag{} = tag | rest], vars, context, binding, opts, acc) do
    value = Solid.Tags.RawTag.value(tag, context.render_mode)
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
       when operation in [:out, :echo, :echo_text] do
    value = argument(expr, vars, context, binding)

    output =
      case operation do
        :out -> stringify_lookup(value, expr, context)
        :echo_text -> [stringify_lookup(value, expr, context)]
        :echo -> [Argument.echo!(value, expr, context)]
      end

    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run(
         [{{:set, _} = op, expr} | rest],
         vars,
         %{render_mode: :mg} = context,
         binding,
         opts,
         acc
       )
       when elem(expr, 0) == :call do
    mg_emit(op, :value, expr, rest, vars, context, binding, opts, acc)
  end

  defp run([{operation, expr} | rest], vars, %{render_mode: :mg} = context, binding, opts, acc)
       when operation in [:out, :echo, :echo_text] and elem(expr, 0) == :call do
    mg_emit(operation, :output, expr, rest, vars, context, binding, opts, acc)
  end

  defp run([{operation, expr} | rest], vars, context, binding, opts, acc)
       when operation in [:out, :echo, :echo_text] or elem(operation, 0) == :set do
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

  defp run(
         [%Text{mg_only: true} | rest],
         vars,
         %{render_mode: :liquid} = context,
         binding,
         opts,
         acc
       ),
       do: run(rest, vars, context, binding, opts, acc)

  defp run([%Text{text: text} | rest], vars, context, binding, opts, acc) do
    run(rest, vars, context, binding, opts, [text(text, context.render_mode) | acc])
  end

  defp run([entry | rest], vars, context, binding, opts, acc) do
    {result, vars, context} =
      try do
        case entry do
          %Object{argument: arg, filters: filters} ->
            {:ok, value, updated} = Argument.render(arg, put_vars(context, vars), filters, opts)
            {value, updated.vars, updated}

          %IfTag{} ->
            {body, updated} =
              Renderable.Solid.Tags.IfTag.render(entry, put_vars(context, vars), opts)

            case body do
              [] when context.render_mode == :mg ->
                {"", updated.vars, updated}

              # A planned branch may contain a single literal instead of a
              # text struct. It still has the wrapping of a text node.
              [text] when is_binary(text) ->
                {[text(text, context.render_mode)], updated.vars, updated}

              body ->
                run(List.wrap(body), updated.vars, updated, nil, opts, [])
            end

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
            case branch(test, yes, no, vars, context, binding) do
              [] when context.render_mode == :mg ->
                {"", vars, context}

              [] ->
                {[], vars, context}

              [text] = body when is_binary(text) and context.render_mode == :mg ->
                {[body], vars, context}

              [text] = body when is_binary(text) ->
                {body, vars, context}

              {:error, error} ->
                {[text(Exception.message(error), context.render_mode)], vars,
                 Context.put_errors(context, error)}

              body ->
                run(body, vars, context, binding, opts, [])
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

  # Typed filters yield only numbers or strings. General filters can return
  # arbitrary data, including tuples, and always carry their updated context.
  @compile {:inline, mg_emit: 9, emit: 8}
  defp mg_emit(op, purpose, expr, rest, vars, context, binding, opts, acc) do
    case mg_value(expr, vars, context, binding, purpose) do
      {result, updated} -> emit(op, result, rest, vars, updated, binding, opts, acc)
      result -> emit(op, result, rest, vars, context, binding, opts, acc)
    end
  end

  @compile {:inline, stringify_lookup: 3, stringify: 2}
  defp stringify_lookup(value, _, _) when is_binary(value), do: value

  defp stringify_lookup(value, expr, context),
    do: Argument.stringify_lookup!(value, expr, context)

  defp stringify(value, _) when is_binary(value), do: value
  defp stringify(value, _) when is_integer(value), do: Integer.to_string(value)
  defp stringify(value, mode), do: Argument.stringify!(value, mode)

  defp emit(:out, value, rest, vars, context, binding, opts, acc),
    do:
      run(rest, vars, context, binding, opts, [
        stringify(value, context.render_mode) | acc
      ])

  defp emit(:echo_text, value, rest, vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [[stringify(value, context.render_mode)] | acc])

  defp emit(:echo, value, rest, vars, context, binding, opts, acc),
    do:
      run(rest, vars, context, binding, opts, [
        [Argument.echo!(value, nil, context)] | acc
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

  defp do_render(tag, context, options) when is_struct(tag) do
    case render_tag(tag, context, options) do
      {[], _} = rendered ->
        rendered

      # As in a branch, a literal keeps the wrapping of a text node.
      {[value], updated} when is_binary(value) and tag.__struct__ in [Solid.Tags.CaseTag, ForTag] ->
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

  # The implementations for these built-in tags are known at compile time.
  @compile {:inline, render_tag: 3}
  for tag <- [ForTag, RenderTag, IncludeTag, AssignTag, CaptureTag] do
    impl = Module.concat(Renderable, tag)

    defp render_tag(%unquote(tag){} = tag, context, options),
      do: unquote(impl).render(tag, context, options)
  end

  defp render_tag(tag, context, options), do: Renderable.render(tag, context, options)

  @compile {:inline, branch: 6}
  defp branch({:truthy, arg}, yes, no, vars, context, binding) do
    if argument(arg, vars, context, binding), do: yes, else: no
  end

  defp branch({:compare, left, op, right, loc}, yes, no, vars, context, binding) do
    case BinaryCondition.eval_op(
           argument(left, vars, context, binding),
           op,
           argument(right, vars, context, binding),
           context.render_mode
         ) do
      true -> yes
      false -> no
      {:error, reason} -> {:error, %Solid.ArgumentError{message: reason, loc: loc}}
    end
  end

  defguardp plain(value)
            when is_binary(value) or is_number(value) or is_atom(value) or is_list(value) or
                   is_tuple(value) or (is_map(value) and not is_struct(value))

  defp value(literal, _, _, _) when not is_tuple(literal), do: literal

  defp value({:get, key, []}, _vars, _context, {key, item}) when plain(item) and not is_nil(item),
    do: item

  defp value({:get, key, keys}, vars, context, {key, item}),
    do: lookup_item(item, key, keys, vars, context)

  defp value({:get, key, []}, vars, context, binding) when binding != :include do
    with nil <- read(context.iteration_vars, key, context),
         nil <- read(vars, key, context),
         do: read(context.counter_vars, key, context)
  end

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

  defp value({:get, key, [field] = path}, vars, context, _binding) do
    case context.iteration_vars do
      %{^key => %{^field => value} = item}
      when not is_struct(item) and plain(value) and not is_nil(value) ->
        value

      %{^key => item} ->
        lookup_item(item, key, path, vars, context)

      _ ->
        lookup_vars(key, path, vars, context)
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
  defp value({:call, {_, fun}, loc, input}, vars, context, binding) do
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

  defp value({:call, {_, fun}, loc, input, arg1, arg2}, vars, context, binding) do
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

  # What concat/2 does for a long text, without the call
  defp fast_binary({:append, _}, a, b) when is_binary(a) and byte_size(a) > 64 and is_binary(b),
    do: a <> b

  defp fast_binary({:append, _}, a, b) when is_binary(a) and is_binary(b),
    do: Solid.StringHelper.concat(a, b)

  defp fast_binary({:prepend, _}, a, b) when is_binary(a) and is_binary(b),
    do: Solid.StringHelper.concat(b, a)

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

  # Run a single-field lookup on the bound row without building a scope.
  # Missing or nil fields can still resolve in an outer scope.
  @compile {:inline, argument: 4, mg_call: 6}
  defp argument({:get, key, [field] = path}, vars, context, {key, item}) do
    case item do
      %{^field => v} when not is_struct(item) and plain(v) and not is_nil(v) -> v
      _ -> lookup_item(item, key, path, vars, context)
    end
  end

  defp argument(expr, vars, context, binding) when is_tuple(expr),
    do: value(expr, vars, context, binding)

  defp argument(literal, _, _, _), do: literal

  # Every call instruction stores its input at index 3. Only a chain
  # needs the consumer to determine whether an intermediate value is usable.
  defp mg_value(expr, vars, context, binding, next) when elem(elem(expr, 3), 0) == :call do
    {name, _} = filter = elem(expr, 1)
    consumer = if next == :output, do: name, else: filter

    case mg_value(elem(expr, 3), vars, context, binding, consumer) do
      {input, updated} ->
        with_context(mg_call(expr, input, vars, updated, binding, next), updated)

      input ->
        mg_call(expr, input, vars, context, binding, next)
    end
  end

  defp mg_value(expr, vars, context, binding, next) do
    input = argument(elem(expr, 3), vars, context, binding)
    mg_call(expr, input, vars, context, binding, next)
  end

  # A typed result must also carry any errors from earlier calls.
  defp with_context({_, _} = result, _), do: result
  defp with_context(result, context), do: {result, context}

  defp mg_call({:call, {name, _}, loc, _}, v, _, context, _, next) do
    case name do
      :capitalize when is_binary(v) -> Solid.StringHelper.capitalize(v)
      :escape when is_binary(v) -> Solid.HTML.html_escape(v)
      :upcase when is_binary(v) -> Solid.StringHelper.upcase(v)
      :downcase when is_binary(v) -> Solid.StringHelper.downcase(v)
      :size when is_binary(v) -> Solid.StringHelper.grapheme_length(v)
      :size when is_list(v) -> length(v)
      :ceil when is_number(v) -> ceil(v)
      :floor when is_number(v) -> floor(v)
      _ -> mg_filter(name, loc, [v], context, next)
    end
  end

  # Numeric calendar fields always produce a string for a clock or Unix input.
  defp mg_call({:call, {:date, _}, _, _, format}, v, _, _, _, _)
       when v in ["now", "today"] and DateFormat.numeric_format?(format),
       do: DateFormat.local_field(format, :erlang.system_time(:second))

  defp mg_call({:call, {:date, _}, _, _, format}, v, _, _, _, _)
       when is_integer(v) and DateFormat.numeric_format?(format),
       do: Solid.Filter.date(v, format)

  defp mg_call({:call, {name, _} = op, loc, _, arg}, v, vars, context, binding, next) do
    a = argument(arg, vars, context, binding)

    case fast_binary(op, v, a) do
      :fallback -> mg_filter(name, loc, [v, a], context, next)
      result -> result
    end
  end

  defp mg_call({:call, {name, _}, loc, _, a, b}, v, vars, context, binding, next) do
    a = argument(a, vars, context, binding)
    b = argument(b, vars, context, binding)

    if name == :slice and is_binary(v) and is_integer(a) and is_integer(b) and b >= 0,
      do: Solid.StringHelper.slice(v, a, b),
      else: mg_filter(name, loc, [v, a, b], context, next)
  end

  # Strict filters and overrides use the tree. A missing filter on the plan
  # therefore always passes its input through without recording an error.
  defp mg_filter(name, loc, [input | _] = args, context, next) do
    case Solid.MGFilter.run(name, args, context.matcher_options, next) do
      {:ok, result} ->
        {result, context}

      :error ->
        {input, context}

      :fallback ->
        case StandardFilter.apply(Atom.to_string(name), args, loc, context.matcher_options) do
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

  defp scoped(item, [field], _)
       when not is_struct(item) and plain(:erlang.map_get(field, item)) do
    case :erlang.map_get(field, item) do
      nil -> :next
      value -> {:ok, value}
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

  defp access(data, [key], _) when not is_struct(data) and plain(:erlang.map_get(key, data)),
    do: :erlang.map_get(key, data)

  defp access(data, [key | keys], context) when is_map_key(data, key) and not is_struct(data),
    do: access(:erlang.map_get(key, data), keys, context)

  defp access(value, keys, context) do
    case Solid.Matcher.Builtins.lookup(value, keys, context.matcher_options, context.render_mode) do
      {:ok, result} -> result
      _ -> nil
    end
  end
end
