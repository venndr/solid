defmodule Solid.Renderer do
  @moduledoc false

  alias Solid.{Context, Expression, Object, Tag}

  def template(template, context, opts) do
    render(Solid.RenderPlan.select(template, context, opts), context, opts)
  catch
    {exp, text, context} when exp in [:break_exp, :continue_exp] -> {text, context}
  end

  # Raw trees, custom tag bodies and prepared instructions use the same
  # accumulator. Keep assigns separate until a tag can observe the context.
  def render(entries, context, opts) do
    {output, vars, context} = run(entries, context.vars, context, opts, [])
    {output, put_vars(context, vars)}
  end

  def render_items(items, key, entries, context, opts) do
    rows(items, key, entries, context.vars, context, opts, [])
  end

  defp rows([], _, _, vars, context, _, acc),
    do: {:lists.reverse(acc), put_vars(context, vars)}

  defp rows([item | rest], key, entries, vars, context, opts, acc) do
    # A fully planned body cannot expose the context to a tag. Supply the
    # binding directly to lookups instead of rebuilding two maps per row.
    {row, vars, _} = run(entries, vars, {key, item, context}, opts, [])
    rows(rest, key, entries, vars, context, opts, [row | acc])
  end

  @compile {:inline, put_vars: 2}
  defp put_vars(%{vars: vars} = context, vars), do: context
  defp put_vars(context, vars), do: %{context | vars: vars}

  defp run([], vars, context, _, []), do: {[], vars, context}
  defp run([], vars, context, _, [_] = acc), do: {acc, vars, context}
  defp run([], vars, context, _, acc), do: {:lists.reverse(acc), vars, context}

  defp run([{:text, text} | rest], vars, context, opts, acc),
    do: run(rest, vars, context, opts, [text | acc])

  defp run([{:out, expr} | rest], vars, context, opts, acc) do
    text = Object.stringify!(value(expr, vars, context, opts))
    run(rest, vars, context, opts, [text | acc])
  end

  defp run([{:echo, expr} | rest], vars, context, opts, acc) do
    text = value(expr, vars, context, opts)
    run(rest, vars, context, opts, [[text] | acc])
  end

  defp run([{{:set, key}, expr} | rest], vars, context, opts, acc) do
    item = value(expr, vars, context, opts)
    run(rest, Map.put(vars, key, item), context, opts, [[] | acc])
  end

  defp run([{:counter, key, op, default} | rest], vars, context, opts, acc) do
    current = Map.get(context.counter_vars, key) || default
    context = %{context | counter_vars: Map.put(context.counter_vars, key, current + op)}
    run(rest, vars, context, opts, [[to_string(current)] | acc])
  end

  defp run([{:cycle, cycle} | rest], vars, context, opts, acc) do
    {context, text} = Context.run_cycle(context, cycle)
    run(rest, vars, context, opts, [[text] | acc])
  end

  defp run([entry | rest], vars, context, opts, acc) do
    {output, vars, context} =
      try do
        case entry do
          {:branch, _, _, _, _} ->
            branch(entry, vars, context, opts)

          {:case, arg, choices, default} ->
            key = value(arg, vars, context, opts)
            block(Map.get(choices, key, default), vars, context, opts)

          {:loop, key, source, params, body, default} ->
            items = value(source, vars, context, opts) || []

            {rendered, context} =
              Tag.For.render_values(
                key,
                items,
                params,
                body,
                default,
                put_vars(context, vars),
                opts
              )

            block(rendered, context.vars, context, opts)

          {:capture, name, body} ->
            {text, vars, context} = run(body, vars, context, opts, [])
            {[], Map.put(vars, name, IO.iodata_to_binary(text)), context}

          {:object, object} ->
            {:ok, text, context} = Object.render(object, put_vars(context, vars), opts)
            {text, context.vars, context}

          {:tag, tag} ->
            {body, context} = Tag.eval(tag, put_vars(context, vars), opts)
            block(body, context.vars, context, opts)
        end
      catch
        {exp, text, context} when exp in [:break_exp, :continue_exp] ->
          throw({exp, :lists.reverse([text | acc]), context})
      end

    run(rest, vars, context, opts, [output | acc])
  end

  # Missing branches and empty branches are distinct in MG's public iolists.
  defp block(nil, vars, context, _), do: {"", vars, context}
  defp block(false, vars, context, _), do: {"", vars, context}
  defp block([text: text], vars, context, _), do: {[text], vars, context}
  defp block(body, vars, context, opts), do: run(body, vars, context, opts, [])

  defp branch({:branch, test, negate, yes, no}, vars, context, opts) do
    if condition(test, vars, context, opts) != negate,
      do: block(yes, vars, context, opts),
      else: branch(no, vars, context, opts)
  end

  defp branch(body, vars, context, opts), do: block(body, vars, context, opts)

  defp condition({:compare, a, op, b}, vars, ctx, opts),
    do: Expression.eval_op(value(a, vars, ctx, opts), op, value(b, vars, ctx, opts))

  defp condition(test, vars, ctx, opts), do: Expression.eval(value(test, vars, ctx, opts))

  defp value({:literal, value}, _, _, _), do: value

  defp value({:range, first, last}, vars, context, opts) do
    first = value(first, vars, context, opts)
    last = value(last, vars, context, opts)
    first..last
  end

  defp value({:get, key, []}, _vars, {key, item, _}, _) when not is_nil(item), do: item

  defp value({:get, key, []}, vars, {key, nil, context}, _) do
    with nil <- Map.get(vars, key), do: Map.get(context.counter_vars, key)
  end

  defp value({:get, key, keys}, vars, {key, item, context}, opts) do
    with nil <- access(item, keys, context.matcher_module, opts),
         nil <- read(vars, key, keys, context.matcher_module, opts),
         do: read(context.counter_vars, key, keys, context.matcher_module, opts)
  end

  defp value({:get, _, _} = get, vars, {_, _, context}, opts), do: value(get, vars, context, opts)

  defp value({:get, key, []}, vars, context, _) do
    with nil <- Map.get(context.iteration_vars, key),
         nil <- Map.get(vars, key),
         do: Map.get(context.counter_vars, key)
  end

  defp value({:get, key, keys}, vars, context, opts) do
    with nil <- read(context.iteration_vars, key, keys, context.matcher_module, opts),
         nil <- read(vars, key, keys, context.matcher_module, opts),
         do: read(context.counter_vars, key, keys, context.matcher_module, opts)
  end

  defp value({:path, keys}, vars, context, opts) do
    case Context.get_in(
           put_vars(context, vars),
           keys,
           [:iteration_vars, :vars, :counter_vars],
           opts
         ) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp value({:call, fun, input}, vars, ctx, opts) do
    v = value(input, vars, ctx, opts)

    try do
      fun.(v)
    rescue
      _ in [ArgumentError, UndefinedFunctionError] -> v
    end
  end

  defp value({:call, fun, input, arg}, vars, ctx, opts) do
    v = value(input, vars, ctx, opts)
    a = value(arg, vars, ctx, opts)

    try do
      fun.(v, a)
    rescue
      _ in [ArgumentError, UndefinedFunctionError] -> v
    end
  end

  defp value({:call, fun, input, a, b}, vars, ctx, opts) do
    v = value(input, vars, ctx, opts)
    a = value(a, vars, ctx, opts)
    b = value(b, vars, ctx, opts)

    try do
      fun.(v, a, b)
    rescue
      _ in [ArgumentError, UndefinedFunctionError] -> v
    end
  end

  defp read(scope, key, keys, matcher, opts) do
    case scope do
      %{^key => value} -> access(value, keys, matcher, opts)
      _ -> nil
    end
  end

  # Only plain maps with the bundled matcher can bypass protocol dispatch.
  # Lists, structs and virtual size fields keep the application's match/3.
  defp access(map, [key], _, _) when is_map(map) and not is_struct(map) and key != "size",
    do: Map.get(map, key)

  defp access(map, [key | keys], matcher, opts)
       when is_map(map) and not is_struct(map) and key != "size",
       do: read(map, key, keys, matcher, opts)

  defp access(item, keys, matcher, opts) do
    case matcher.match(item, keys, opts) do
      {:ok, value} -> value
      _ -> nil
    end
  end
end
