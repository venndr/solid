defmodule Solid.Tags.ForTag do
  alias Solid.{Argument, Parser, Variable}
  alias Solid.Tags.CollectionSlice

  import Solid.NumberHelper, only: [to_integer: 1]

  @typep parameter :: :limit | :offset

  @type t :: %__MODULE__{
          loc: Parser.Loc.t(),
          variable: Variable.t(),
          enumerable: Argument.t(),
          reversed: boolean,
          parameters: %{parameter => Argument.t()},
          body: [Parser.entry()],
          else_body: [Parser.entry()],
          blank: boolean
        }

  @enforce_keys [:loc, :enumerable, :variable, :reversed, :parameters, :body, :else_body]
  defstruct [
    :loc,
    :enumerable,
    :variable,
    :reversed,
    :parameters,
    :body,
    :else_body,
    blank: false
  ]

  @behaviour Solid.Tag

  @impl true
  def parse("for", loc, context) do
    mg = context.opts[:mg_syntax]

    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context, :for),
         {:ok, variable, tokens} <- binding(tokens, mg),
         {:ok, tokens} <- consume_in(tokens, mg),
         {:ok, enumerable, tokens} <- Argument.parse(tokens),
         {:ok, reversed, parameters} <- parse_parameters(tokens, mg, false, %{}),
         {:ok, body, tag_name, _tokens, context} <-
           Parser.parse_until(context, ~w(else endfor), "Expected endfor"),
         {:ok, else_body, context} <- parse_else_body(tag_name, context) do
      tag = %__MODULE__{
        loc: loc,
        enumerable: enumerable,
        variable: variable,
        reversed: reversed,
        parameters: parameters,
        body: body,
        else_body: else_body
      }

      {:ok, mark_blank_body(tag, context), context}
    end
  end

  # Liquid strips whitespace from both the loop body and the else body, or from
  # neither: a body that is blank on its own keeps its whitespace when the other
  # one has output.
  #
  # The result is stored in `blank` so that an enclosing tag reads it instead of
  # walking this tag's bodies again
  defp mark_blank_body(tag, context) do
    if Solid.Block.blank?(tag.body) and Solid.Block.blank?(tag.else_body) do
      %{
        tag
        | body: Parser.blank_body(tag.body, context),
          else_body: Parser.blank_body(tag.else_body, context),
          blank: true
      }
    else
      tag
    end
  end

  defp parse_else_body("endfor", context), do: {:ok, [], context}

  defp parse_else_body("else", context) do
    with {:ok, result, _tag_name, _tokens, context} <-
           Parser.parse_until(context, "endfor", "Expected endfor") do
      {:ok, result, context}
    end
  end

  # Older MG parsers accepted a field path or a literal as the loop
  # binding. Store it as a name so the body uses the usual loop scope.
  defp binding([{:identifier, loc, _}, {type, _} | _] = tokens, true)
       when type in [:dot, :open_square] do
    with {:ok, %Variable{original_name: name}, rest} <- Variable.parse(tokens) do
      Variable.parse_name([{:identifier, loc, name} | rest])
    else
      _ -> {:error, "Variable name expected", loc}
    end
  end

  defp binding([{:string, loc, name, _} | tokens], true),
    do: Variable.parse_name([{:identifier, loc, name} | tokens])

  defp binding([{type, loc, n} | tokens], true) when type in [:float, :integer],
    do: Variable.parse_name([{:identifier, loc, to_string(n)} | tokens])

  defp binding(tokens, _), do: Variable.parse_name(tokens)

  defp consume_in([{:identifier, _, "in"} | tokens], _), do: {:ok, tokens}

  defp consume_in([{:identifier, loc, "in" <> name} | tokens], true),
    do: {:ok, [{:identifier, %{loc | column: loc.column + 2}, name} | tokens]}

  defp consume_in(tokens, _), do: {:error, "Expected 'in'", Parser.meta_head(tokens)}

  # Liquid requires a single leading reversed. MG accepted it anywhere
  # among the options, including next to a number or another option.
  defp parse_parameters([{:identifier, _, "reversed"} | rest], mg, reversed, acc)
       when mg == true or (not reversed and map_size(acc) == 0),
       do: parse_parameters(rest, mg, true, acc)

  defp parse_parameters([{:identifier, loc, "reversed" <> name} | rest], true, _, acc) do
    option = {:identifier, %{loc | column: loc.column + byte_size("reversed")}, name}
    parse_parameters([option | rest], true, true, acc)
  end

  defp parse_parameters(tokens, mg, reversed, acc) do
    tokens
    |> drop_comma
    |> case do
      [{:end, _}] ->
        {:ok, reversed, acc}

      [{:identifier, _, param}, {:colon, _} | tokens] when param in ~w(limit offset) ->
        case Argument.parse(tokens) do
          {:ok, argument, tokens} ->
            parse_parameters(
              tokens,
              mg,
              reversed,
              Map.put(acc, String.to_existing_atom(param), argument)
            )

          _ ->
            {:error, "Invalid parameter for #{param}", Parser.meta_head(tokens)}
        end

      _ ->
        {:error, "Expected parameters are offset and limit", Parser.meta_head(tokens)}
    end
  end

  defp drop_comma([{:comma, _meta} | tokens]), do: tokens
  defp drop_comma(tokens), do: tokens

  defimpl Solid.Block do
    def blank?(tag), do: tag.blank
  end

  defimpl Solid.Renderable do
    def render(%{enumerable: {:range, name, first, last}} = tag, context, options) do
      range = Solid.Range.values(first, last, context.render_mode)
      render_values(range, tag, name, context, options)
    end

    def render(%{enumerable: {:variable, name, lookup}} = tag, context, options) do
      value = Solid.Renderer.lookup_variable(lookup, context)
      render_values(value, tag, name, context, options)
    end

    def render(tag, context, options) do
      name = "#{tag.variable.identifier}-#{enumerable_name(tag.enumerable)}"

      {:ok, value, context} =
        case tag.enumerable do
          %Solid.Range{} = range ->
            Solid.Range.resolve(range, context, options, context.render_mode)

          argument ->
            Argument.get(argument, context, [], options)
        end

      render_values(value, tag, name, context, options)
    end

    defp enumerable_name(%Variable{original_name: name}), do: name

    defp enumerable_name(%Solid.Range{
           start: %Solid.Literal{value: a},
           finish: %Solid.Literal{value: b}
         })
         when is_integer(a) and is_integer(b), do: "(#{a}..#{b})"

    defp enumerable_name(arg), do: to_string(arg)

    defp render_values(value, tag, name, context, options) do
      values = enumerable(value, context.render_mode)

      case apply_parameters(values, tag, name, context, options) do
        {:ok, values, size, context} ->
          do_for(values, tag, name, size, context, options)

        {:error, message, context} ->
          exception = %Solid.ArgumentError{loc: tag.loc, message: message}
          context = Solid.Context.put_errors(context, exception)
          {Exception.message(exception), context}
      end
    end

    defp do_for([], tag, _for_name, _size, context, _options), do: {tag.else_body, context}

    # Planned list loops do not need a metadata map for every item.
    defp do_for(
           values,
           %{body: {:items, body}, variable: %{identifier: key}},
           _,
           size,
           %{iteration_vars: vars} = context,
           options
         )
         when is_list(values) and
                (map_size(vars) == 0 or
                   (context.render_mode == :mg and not is_map_key(vars, key) and
                      key != "forloop")) do
      {rows, context} = Solid.Renderer.render_items(values, key, body, context, options)
      {rows, remember_loop(context, key, size, :repeat)}
    end

    defp do_for(enumerable, tag, for_name, size, context, options) do
      key = tag.variable.identifier
      initial = context.iteration_vars

      {rows, context} =
        case tag.body do
          {:once, row} ->
            {[Solid.Renderer.static_row(row, context.render_mode)],
             remember_loop(context, key, size, :once)}

          {kind, row} when kind in [:repeat, :continue] ->
            row = Solid.Renderer.static_row(row, context.render_mode)

            {List.duplicate(row, size), remember_loop(context, key, size, kind)}

          {:items, body} when is_list(enumerable) ->
            {rows, context} = Solid.Renderer.render_items(enumerable, key, body, context, options)
            {rows, remember_loop(context, key, size, :repeat)}

          body ->
            body =
              case body do
                {:items, entries} -> entries
                entries -> entries
              end

            loop = {key, size, initial, for_name}
            {rows, context} = render_rows(enumerable, 0, loop, body, context, options, [])
            {:lists.reverse(rows), context}
        end

      iteration_vars = Map.delete(context.iteration_vars, key)

      iteration_vars =
        cond do
          context.render_mode == :mg ->
            iteration_vars

          key != "forloop" and initial["forloop"] != nil ->
            Map.put(iteration_vars, "forloop", initial["forloop"])

          true ->
            Map.delete(iteration_vars, "forloop")
        end

      {rows, %{context | iteration_vars: iteration_vars}}
    end

    # MG restored the previous forloop after each completed row. Without
    # a previous value the first row remains visible. A break or continue
    # skips that restoration, leaving the interrupted row instead.
    defp remember_loop(%{render_mode: :mg, iteration_vars: vars} = context, key, length, kind)
         when key != "forloop" and (kind != :repeat or not is_map_key(vars, "forloop")) do
      index = if kind == :continue, do: length - 1, else: 0
      %{context | iteration_vars: Map.put(vars, "forloop", loop_fields(index, length))}
    end

    defp remember_loop(context, _, _, _), do: context

    # Each row overwrites forloop before it can be read. Carry the scope
    # to restore and write it once at the end, instead of twice per row.
    defp finish_rows({_, _, %{"forloop" => saved}, _}, %{render_mode: :mg} = context, acc) do
      {acc, %{context | iteration_vars: Map.put(context.iteration_vars, "forloop", saved)}}
    end

    defp finish_rows(_, context, acc), do: {acc, context}

    defp render_rows([], _, loop, _, context, _, acc), do: finish_rows(loop, context, acc)

    defp render_rows([value | rest], index, loop, body, context, options, acc) do
      render_row(value, rest, nil, 0, index, loop, body, context, options, acc)
    end

    # Walk ranges one value at a time without allocating a Range struct per step.
    defp render_rows(
           %Range{first: value, last: last, step: step},
           index,
           loop,
           body,
           context,
           options,
           acc
         ) do
      render_row(value, :range, last, step, index, loop, body, context, options, acc)
    end

    defp render_row(value, rest, last, step, index, loop, body, context, options, acc) do
      {key, length, initial, for_name} = loop

      vars =
        if key == "forloop" do
          Map.put(context.iteration_vars, "forloop", value)
        else
          fields =
            if context.render_mode == :mg,
              do: loop_fields(index, length),
              else: loop_fields(index, length, initial["forloop"], for_name)

          case context.iteration_vars do
            iter when map_size(iter) == 0 ->
              %{key => value, "forloop" => fields}

            %{"forloop" => _} = iter when map_size(iter) == 1 ->
              %{key => value, "forloop" => fields}

            %{^key => _, "forloop" => _} = iter ->
              %{iter | key => value, "forloop" => fields}

            iter ->
              Map.merge(iter, %{key => value, "forloop" => fields})
          end
        end

      result =
        try do
          Solid.Renderer.render(body, %{context | iteration_vars: vars}, options)
        catch
          {:break_exp, row, context} -> {:break, row, context}
          {:continue_exp, row, context} -> {:continue, row, context}
        end

      case result do
        {:break, row, context} ->
          {[row | acc], context}

        {:continue, row, context} ->
          loop =
            if context.render_mode == :mg,
              do: put_elem(loop, 2, context.iteration_vars),
              else: loop

          next_row(value, rest, last, step, index + 1, loop, body, context, options, [row | acc])

        {row, context} ->
          loop =
            if index == 0 and context.render_mode == :mg and not is_map_key(initial, "forloop"),
              do: put_elem(loop, 2, context.iteration_vars),
              else: loop

          next_row(value, rest, last, step, index + 1, loop, body, context, options, [row | acc])
      end
    end

    @compile {:inline, next_row: 10}
    defp next_row(value, :range, last, _step, _index, loop, _body, context, _options, acc)
         when value == last,
         do: finish_rows(loop, context, acc)

    defp next_row(value, :range, last, step, index, loop, body, context, options, acc),
      do: render_row(value + step, :range, last, step, index, loop, body, context, options, acc)

    defp next_row(_value, rest, _last, _step, index, loop, body, context, options, acc),
      do: render_rows(rest, index, loop, body, context, options, acc)

    defp loop_fields(index, length) do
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

    defp loop_fields(index, length, parentloop, for_name) do
      %{
        "index" => index + 1,
        "index0" => index,
        "rindex" => length - index,
        "rindex0" => length - index - 1,
        "first" => index == 0,
        "last" => length == index + 1,
        "length" => length,
        "parentloop" => parentloop,
        "name" => for_name
      }
    end

    defp enumerable(%Range{} = range, :mg), do: range

    defp enumerable(value, _mode) do
      case value do
        enumerable
        when is_list(enumerable) or (is_map(enumerable) and not is_struct(enumerable)) ->
          enumerable

        %Range{first: first, last: last} when first <= last ->
          first..last

        %Range{} ->
          []

        "" ->
          []

        # A non-empty string is iterated once, as a whole, ignoring offset and limit
        string when is_binary(string) ->
          string

        # Anything else (numbers, booleans, structs) is not iterable
        _ ->
          []
      end
    end

    # Unit-step ranges already end on an item, so no reslicing is needed.
    defp apply_parameters(
           %Range{step: step} = range,
           %{parameters: params} = tag,
           name,
           context,
           _options
         )
         when step in [-1, 1] and map_size(params) == 0 do
      size = Range.size(range)
      registers = Map.put(context.registers, name, size)
      values = if size == 0, do: [], else: apply_reversed(range, tag)
      {:ok, values, size, %{context | registers: registers}}
    end

    defp apply_parameters(enumerable, %{parameters: params} = tag, for_name, context, _options)
         when is_list(enumerable) and map_size(params) == 0 do
      size = length(enumerable)
      registers = Map.put(context.registers, for_name, size)
      {:ok, apply_reversed(enumerable, tag), size, %{context | registers: registers}}
    end

    defp apply_parameters(enumerable, tag, for_name, context, options) do
      with {:ok, from, context} <- offset(tag, for_name, context, options),
           {:ok, limit, context} <- limit(tag, context, options) do
        to = if limit, do: from + limit
        segment = CollectionSlice.slice(enumerable, from, to)
        # `offset: continue` resumes where this segment ends
        size = Enum.count(segment)
        next_offset = from + size
        context = %{context | registers: Map.put(context.registers, for_name, next_offset)}
        {:ok, apply_reversed(segment, tag), size, context}
      end
    end

    defp offset(tag, for_name, context, options) do
      if argument = tag.parameters[:offset] do
        if continue?(argument) do
          {:ok, context.registers[for_name] || 0, context}
        else
          {:ok, offset, context} = Argument.get(argument, context, [], options)

          case to_integer(offset) do
            {:ok, offset} -> {:ok, offset, context}
            {:error, message} -> {:error, message, context}
          end
        end
      else
        {:ok, 0, context}
      end
    end

    defp continue?(%Variable{identifier: "continue", accesses: []}) do
      true
    end

    defp continue?(_), do: false

    # MG sliced through index -1 for a literal zero, keeping every item.
    # A variable limit and Liquid's render_with_errors keep their own rules.
    defp limit(
           %{parameters: %{limit: %Solid.Literal{value: 0}}},
           %{render_mode: :mg} = context,
           _
         ),
         do: {:ok, nil, context}

    defp limit(tag, context, options) do
      if argument = tag.parameters[:limit] do
        {:ok, limit, context} = Argument.get(argument, context, [], options)

        case to_integer(limit) do
          {:ok, limit} -> {:ok, limit, context}
          {:error, message} -> {:error, message, context}
        end
      else
        {:ok, nil, context}
      end
    end

    defp apply_reversed(%Range{first: first, last: last, step: step}, %{reversed: true}),
      do: last..first//-step

    defp apply_reversed(enumerable, %{reversed: true}), do: Enum.reverse(enumerable)
    defp apply_reversed(enumerable, _tag), do: enumerable
  end
end
