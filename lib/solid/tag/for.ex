defmodule Solid.Tag.For do
  import NimbleParsec
  alias Solid.Parser.{BaseTag, Literal, Variable, Argument}

  @behaviour Solid.Tag

  @impl true
  def spec(parser) do
    space = Literal.whitespace(min: 0)

    range =
      ignore(string("("))
      |> unwrap_and_tag(choice([integer(min: 1), Variable.field()]), :first)
      |> ignore(string(".."))
      |> unwrap_and_tag(choice([integer(min: 1), Variable.field()]), :last)
      |> ignore(string(")"))
      |> tag(:range)

    limit =
      ignore(string("limit"))
      |> ignore(space)
      |> ignore(string(":"))
      |> ignore(space)
      |> unwrap_and_tag(integer(min: 1), :limit)
      |> ignore(space)

    offset =
      ignore(string("offset"))
      |> ignore(space)
      |> ignore(string(":"))
      |> ignore(space)
      |> unwrap_and_tag(integer(min: 1), :offset)
      |> ignore(space)

    reversed =
      string("reversed")
      |> replace({:reversed, 0})
      |> ignore(space)

    for_parameters =
      repeat(choice([limit, offset, reversed]))
      |> reduce({Enum, :into, [%{}]})

    ignore(BaseTag.opening_tag())
    |> ignore(string("for"))
    |> ignore(space)
    |> concat(Argument.argument())
    |> ignore(space)
    |> ignore(string("in"))
    |> ignore(space)
    |> tag(choice([Variable.field(), range]), :enumerable)
    |> ignore(space)
    |> unwrap_and_tag(for_parameters, :parameters)
    |> ignore(BaseTag.closing_tag())
    |> tag(parsec({parser, :liquid_entry}), :result)
    |> optional(tag(BaseTag.else_tag(parser), :else_exp))
    |> ignore(BaseTag.opening_tag())
    |> ignore(string("endfor"))
    |> ignore(BaseTag.closing_tag())
  end

  @impl true
  def render(
        [{:field, [key]}, {:enumerable, source}, {:parameters, parameters} | blocks],
        context,
        options
      ) do
    {:ok, enumerable, context} = enumerable(source, context, options)

    render_values(
      key,
      enumerable,
      parameters,
      blocks[:result],
      blocks[:else_exp][:result],
      context,
      options
    )
  end

  @doc false
  def render_values(key, values, parameters, body, default, context, options) do
    case apply_parameters(values, parameters) do
      [] -> {default, context}
      items -> do_for(key, items, body, context, options)
    end
  end

  defp do_for(key, enumerable, body, context, options) do
    length = Enum.count(enumerable)
    items = if is_list(enumerable), do: enumerable, else: Enum.to_list(enumerable)

    {result, context} =
      case body do
        {:items, entries} ->
          # MG restores an existing outer forloop and otherwise retains the
          # first row's metadata after a loop with no break or continue.
          initial = context.iteration_vars

          context =
            if items != [] and not is_map_key(initial, "forloop") do
              %{
                context
                | iteration_vars: Map.put(initial, "forloop", build_forloop_map(0, length))
              }
            else
              context
            end

          Solid.Renderer.render_items(items, key, entries, context, options)

        entries ->
          rows(items, 0, length, key, entries, context, options, [])
      end

    {[text: result], %{context | iteration_vars: Map.delete(context.iteration_vars, key)}}
  end

  defp rows([], _, _, _, _, context, _, acc), do: {:lists.reverse(acc), context}

  defp rows([item | rest], index, length, key, entries, context, options, acc) do
    vars = Map.put(context.iteration_vars, key, item)

    vars =
      if key == "forloop",
        do: vars,
        else: Map.put(vars, "forloop", build_forloop_map(index, length))

    result =
      try do
        {row, updated} = Solid.render(entries, %{context | iteration_vars: vars}, options)
        {row, restore_initial_forloop_value(updated, context)}
      catch
        {:continue_exp, row, updated} -> {row, updated}
        {:break_exp, row, updated} -> {:break, row, updated}
      end

    case result do
      {:break, row, updated} -> {:lists.reverse([row | acc]), updated}
      {row, updated} -> rows(rest, index + 1, length, key, entries, updated, options, [row | acc])
    end
  end

  defp build_forloop_map(index, length) do
    %{
      "index" => index + 1,
      "index0" => index,
      "rindex" => length - index,
      "rindex0" => length - index - 1,
      "first" => index == 0,
      "last" => length == index + 1,
      "length" => length
    }
  end

  defp restore_initial_forloop_value(acc_context, %{
         iteration_vars: %{"forloop" => initial_forloop}
       }) do
    iteration_vars = Map.put(acc_context.iteration_vars, "forloop", initial_forloop)
    %{acc_context | iteration_vars: iteration_vars}
  end

  defp restore_initial_forloop_value(acc_context, _) do
    acc_context
  end

  defp enumerable([range: [first: first, last: last]], context, options) do
    {:ok, first, context} = integer_or_field(first, context, options)
    {:ok, last, context} = integer_or_field(last, context, options)
    step = if first > last, do: -1, else: 1
    {:ok, first..last//step, context}
  end

  defp enumerable(field, context, options) do
    {:ok, value, context} = Solid.Argument.get(field, context, options)
    {:ok, value || [], context}
  end

  defp apply_parameters(enumerable, parameters) do
    enumerable
    |> offset(parameters)
    |> limit(parameters)
    |> reversed(parameters)
  end

  defp offset(enumerable, %{offset: offset}) do
    Enum.slice(enumerable, offset..-1//1)
  end

  defp offset(enumerable, _), do: enumerable

  defp limit(enumerable, %{limit: 0}), do: enumerable

  defp limit(enumerable, %{limit: limit}) do
    Enum.slice(enumerable, 0..(limit - 1))
  end

  defp limit(enumerable, _), do: enumerable

  defp reversed(enumerable, %{reversed: _}) do
    Enum.reverse(enumerable)
  end

  defp reversed(enumerable, _), do: enumerable

  defp integer_or_field(value, context, _options) when is_integer(value),
    do: {:ok, value, context}

  defp integer_or_field(field, context, options),
    do: Solid.Argument.get([field], context, options)
end
