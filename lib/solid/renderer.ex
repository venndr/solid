defmodule Solid.Renderer do
  @moduledoc false

  alias Solid.{Argument, BinaryCondition, Context, Object, Renderable, StandardFilter, Text}
  alias Solid.Tags.{BreakTag, ContinueTag, ForTag, IncludeTag, RenderTag}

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
      fields -> {:lists.map(&row(fields, &1), values), context}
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

  defp row([], _), do: []
  defp row([text | rest], item) when is_binary(text), do: [text | row(rest, item)]

  defp row([[field] | rest], item)
       when not is_struct(item) and is_binary(:erlang.map_get(field, item)),
       do: [:erlang.map_get(field, item) | row(rest, item)]

  defp row([path | rest], item), do: [Argument.stringify!(access(item, path)) | row(rest, item)]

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
    do: {:lists.reverse(acc, [text]), vars, context}

  # Consume a text and lookup pair together. There are no filter errors
  # to trap for a simple variable.
  defp run([text, {:out, {:get, _, _} = expr} | rest], vars, context, binding, opts, acc)
       when is_binary(text) do
    value = value(expr, vars, context, binding)
    run(rest, vars, context, binding, opts, [Argument.stringify!(value), text | acc])
  end

  defp run([text | rest], vars, context, binding, opts, acc) when is_binary(text) do
    run(rest, vars, context, binding, opts, [text | acc])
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
      Solid.Tags.CounterTag.count(op, key, read(context.counter_vars, key) || 0, loc, context)

    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run([%BreakTag{} | _], vars, context, _, _, acc),
    do: throw({:break_exp, :lists.reverse([[] | acc]), put_vars(context, vars)})

  defp run([%ContinueTag{} | _], vars, context, _, _, acc),
    do: throw({:continue_exp, :lists.reverse([[] | acc]), put_vars(context, vars)})

  # A lookup without filters cannot signal a filter error.
  defp run([{:out, {:get, _, _} = expr} | rest], vars, context, binding, opts, acc) do
    value = value(expr, vars, context, binding)
    run(rest, vars, context, binding, opts, [Argument.stringify!(value) | acc])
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
    run(rest, vars, context, binding, opts, [text | acc])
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

          {:block, body} ->
            run(body, vars, context, binding, opts, [])

          {:branch, test, yes, no} ->
            {body, context} = branch(test, yes, no, vars, context, binding)

            case body do
              [] -> {[], vars, context}
              [text] when is_binary(text) -> {body, vars, context}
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

  @compile {:inline, emit: 8}
  defp emit(:out, value, rest, vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [Argument.stringify!(value) | acc])

  defp emit(:echo, value, rest, vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [[Argument.stringify!(value)] | acc])

  defp emit({:set, name}, value, rest, vars, context, binding, opts, acc),
    do: run(rest, Map.put(vars, name, value), context, binding, opts, [[] | acc])

  defp do_render(%Object{argument: arg, filters: filters}, context, options) do
    {:ok, result, context} = Argument.render(arg, context, filters, options)
    {result, context}
  end

  defp do_render(tag, context, options) when is_struct(tag) do
    case Renderable.render(tag, context, options) do
      {[], _} = rendered ->
        rendered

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
           value(right, vars, context, binding)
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
    do: access(context.counter_vars, path)

  defp value({:get, key, []}, args, context, :include)
       when not is_map_key(context.iteration_vars, key) and not is_map_key(context.vars, key) and
              not is_map_key(args, key) and is_binary(:erlang.map_get(key, context.counter_vars)),
       do: :erlang.map_get(key, context.counter_vars)

  defp value({:get, key, [field] = path}, args, context, :include)
       when not is_map_key(context.iteration_vars, key) and not is_map_key(context.vars, key) do
    case args do
      %{^key => %{^field => result} = item} when not is_struct(item) and plain(result) -> result
      %{^key => item} -> access(item, path)
      _ -> fetch(context.counter_vars, key, path)
    end
  end

  defp value({:get, key, path}, args, context, :include) do
    cond do
      is_map_key(context.iteration_vars, key) ->
        access(:erlang.map_get(key, context.iteration_vars), path)

      is_map_key(context.vars, key) ->
        access(:erlang.map_get(key, context.vars), path)

      is_map_key(args, key) ->
        access(:erlang.map_get(key, args), path)

      true ->
        fetch(context.counter_vars, key, path)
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
    with nil <- read(context.iteration_vars, key),
         nil <- read(vars, key),
         do: read(context.counter_vars, key)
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

  @compile {:inline, binary_filter: 4}
  defp binary_filter({:default, _}, _, a, _) when is_binary(a) and a != "", do: a
  defp binary_filter({:append, _}, _, a, b) when is_binary(a) and is_binary(b), do: a <> b
  defp binary_filter({:prepend, _}, _, a, b) when is_binary(a) and is_binary(b), do: b <> a
  defp binary_filter({:plus, _}, _, a, b) when is_integer(a) and is_integer(b), do: a + b
  defp binary_filter({:minus, _}, _, a, b) when is_integer(a) and is_integer(b), do: a - b
  defp binary_filter({:times, _}, _, a, b) when is_integer(a) and is_integer(b), do: a * b

  defp binary_filter({:modulo, _}, _, a, b) when is_integer(a) and is_integer(b) and b != 0,
    do: Integer.mod(a, b)

  defp binary_filter({_, fun}, loc, a, b) do
    fun.(a, b)
  rescue
    e in Solid.ArgumentError ->
      throw({:filter_error, %{e | loc: loc}})

    UndefinedFunctionError ->
      throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

    e in ArgumentError ->
      throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
  end

  # Check the whole path at each scope: a missing or nil field can fall
  # through to a value on a different object of the same name.
  @compile {:inline, read: 2, fetch: 3}
  defp read(data, key) do
    case data do
      %{^key => value} when plain(value) -> value
      %{^key => value} -> access(value, [])
      _ -> nil
    end
  end

  # A missing implementation stops the search. Only a genuine miss or a
  # nil match may expose a binding in the next scope.
  defp lookup_item(item, key, keys, vars, context) do
    case scoped(item, keys) do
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
        case scoped(item, keys) do
          :next -> fetch(context.counter_vars, key, keys)
          {:ok, value} -> value
        end

      _ ->
        fetch(context.counter_vars, key, keys)
    end
  end

  defp scoped(item, keys) do
    case Solid.Matcher.match(item, keys) do
      {:ok, nil} -> :next
      {:ok, value} -> {:ok, value}
      {:error, {:protocol_not_implemented, _}} -> {:ok, nil}
      _ -> :next
    end
  end

  defp fetch(data, key, keys) do
    case data do
      %{^key => value} -> access(value, keys)
      _ -> nil
    end
  end

  defp access([first | _], [0]) when plain(first), do: first

  defp access(value, []) when plain(value), do: value

  defp access(data, [key | keys]) when is_map_key(data, key) and not is_struct(data),
    do: access(:erlang.map_get(key, data), keys)

  defp access(value, keys) do
    case Solid.Matcher.match(value, keys) do
      {:ok, result} -> result
      _ -> nil
    end
  end
end
