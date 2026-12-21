defmodule Solid.Tags.ForTag do
  alias Solid.{Argument, Parser, Variable}

  import Solid.NumberHelper, only: [to_integer: 1]

  @typep parameter :: :limit | :offset

  @type t :: %__MODULE__{
          loc: Parser.Loc.t(),
          variable: Variable.t(),
          enumerable: Argument.t(),
          reversed: boolean,
          parameters: %{parameter => Argument.t()},
          body: [Parser.entry()],
          else_body: [Parser.entry()]
        }

  @enforce_keys [:loc, :enumerable, :variable, :reversed, :parameters, :body, :else_body]
  defstruct [:loc, :enumerable, :variable, :reversed, :parameters, :body, :else_body]

  @behaviour Solid.Tag

  @impl true
  def parse("for", loc, context) do
    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context),
         {:ok, variable, tokens} <- Variable.parse(tokens),
         {:ok, tokens} <- consume_in(tokens),
         {:ok, enumerable, tokens} <- Argument.parse(tokens),
         {:ok, reversed, tokens} <- parse_reversed(tokens),
         {:ok, parameters, tokens} <- parse_parameters(tokens),
         {:end, [{:end, _}]} <- {:end, tokens},
         {:ok, body, tag_name, _tokens, context} <-
           Parser.parse_until(context, ~w(else endfor), "Expected endfor"),
         {:ok, else_body, context} <- parse_else_body(tag_name, context) do
      {:ok,
       %__MODULE__{
         loc: loc,
         enumerable: enumerable,
         variable: variable,
         reversed: reversed,
         parameters: parameters,
         body: Parser.remove_blank_text_if_blank_body(body),
         else_body: Parser.remove_blank_text_if_blank_body(else_body)
       }, context}
    else
      {:end, tokens} -> {:error, "Unexpected token", Parser.meta_head(tokens)}
      error -> error
    end
  end

  defp parse_else_body("endfor", context), do: {:ok, [], context}

  defp parse_else_body("else", context) do
    with {:ok, result, _tag_name, _tokens, context} <-
           Parser.parse_until(context, "endfor", "Expected endfor") do
      {:ok, result, context}
    end
  end

  defp consume_in(tokens) do
    case tokens do
      [{:identifier, _meta, "in"} | tokens] -> {:ok, tokens}
      _ -> {:error, "Expected 'in'", Parser.meta_head(tokens)}
    end
  end

  defp parse_reversed(tokens) do
    case tokens do
      [{:identifier, _meta, "reversed"} | tokens] -> {:ok, true, tokens}
      _ -> {:ok, false, tokens}
    end
  end

  defp parse_parameters(tokens, acc \\ %{}) do
    tokens
    |> drop_comma
    |> case do
      [{:end, _}] = tokens ->
        {:ok, acc, tokens}

      [{:identifier, _, param}, {:colon, _} | tokens] when param in ~w(limit offset) ->
        case Argument.parse(tokens) do
          {:ok, argument, tokens} ->
            parse_parameters(tokens, Map.put(acc, String.to_existing_atom(param), argument))

          _ ->
            {:error, "Invalid parameter for #{param}", Parser.meta_head(tokens)}
        end

      _ ->
        {:error, "Expected parameters are offset and limit", Parser.meta_head(tokens)}
    end
  end

  defp drop_comma([{:comma, _meta} | tokens]), do: tokens
  defp drop_comma(tokens), do: tokens

  defimpl Solid.Renderable do
    # Resolve fixed endpoints at parse time but never expand a range then.
    def render(%{enumerable: {:range, name, first, last}} = tag, context, options) do
      count = max(0, last - first + 1)
      context = %{context | registers: Map.put(context.registers, name, count + 1)}

      values =
        cond do
          count == 0 -> []
          match?({:once, _}, tag.body) -> [first]
          match?({:repeat, _}, tag.body) -> first..last
          tag.reversed -> :lists.seq(last, first, -1)
          true -> :lists.seq(first, last)
        end

      do_for(values, tag, name, context, options)
    end

    def render(%{enumerable: {:variable, name, lookup}} = tag, context, options) do
      value = Solid.Renderer.lookup_variable(lookup, context)
      render_values(value, tag, name, context, options)
    end

    def render(tag, context, options) do
      name = "#{tag.variable.identifier}-#{tag.enumerable}"
      {:ok, value, context} = Argument.get(tag.enumerable, context, [], options)
      render_values(value, tag, name, context, options)
    end

    defp render_values(value, tag, name, context, options) do
      case apply_parameters(enumerable(value), tag, name, context, options) do
        {:ok, values, context} ->
          do_for(values, tag, name, context, options)

        {:error, message, context} ->
          exception = %Solid.ArgumentError{loc: tag.loc, message: message}
          context = Solid.Context.put_errors(context, exception)
          {Exception.message(exception), context}
      end
    end

    defp do_for([], tag, _for_name, context, _options), do: {tag.else_body, context}

    defp do_for(enumerable, tag, for_name, context, options) do
      key = tag.variable.identifier
      parent = Map.get(context.iteration_vars, "forloop")

      {rows, context} =
        case tag.body do
          {:once, row} ->
            {[row], context}

          {:repeat, row} ->
            {List.duplicate(row, Enum.count(enumerable)), context}

          {:items, body} ->
            Solid.Renderer.render_items(enumerable, key, body, context, options)

          body ->
            loop = {key, length(enumerable), parent, for_name}
            {rows, context} = render_rows(enumerable, 0, loop, body, context, options, [])
            {:lists.reverse(rows), context}
        end

      iteration_vars = Map.delete(context.iteration_vars, key)

      iteration_vars =
        if key != "forloop" and parent != nil do
          Map.put(iteration_vars, "forloop", parent)
        else
          Map.delete(iteration_vars, "forloop")
        end

      {rows, %{context | iteration_vars: iteration_vars}}
    end

    defp render_rows([], _index, _loop, _body, context, _options, acc), do: {acc, context}

    defp render_rows([value | rest], index, loop, body, context, options, acc) do
      {key, length, parent, for_name} = loop
      vars = Map.put(context.iteration_vars, key, value)

      vars =
        if key == "forloop" do
          vars
        else
          Map.put(vars, "forloop", build_forloop_map(index, length, parent, for_name))
        end

      result =
        try do
          Solid.render(body, %{context | iteration_vars: vars}, options)
        catch
          {:break_exp, row, context} -> {:break, row, context}
          {:continue_exp, row, context} -> {row, context}
        end

      case result do
        {:break, row, context} -> {[row | acc], context}
        {row, context} -> render_rows(rest, index + 1, loop, body, context, options, [row | acc])
      end
    end

    defp build_forloop_map(index, length, parentloop, forloop_name) do
      %{
        "index" => index + 1,
        "index0" => index,
        "rindex" => length - index,
        "rindex0" => length - index - 1,
        "first" => index == 0,
        "last" => length == index + 1,
        "length" => length,
        "parentloop" => parentloop,
        "name" => forloop_name
      }
    end

    defp enumerable(value) when is_list(value) or (is_map(value) and not is_struct(value)),
      do: value

    defp enumerable(%Range{first: first, last: last}) when first <= last, do: first..last
    defp enumerable(%Range{}), do: []
    defp enumerable(value) when value in [nil, false], do: []
    defp enumerable(value), do: [value]

    defp apply_parameters(enumerable, %{parameters: params} = tag, for_name, context, _options)
         when is_list(enumerable) and map_size(params) == 0 do
      registers = Map.put(context.registers, for_name, length(enumerable) + 1)
      {:ok, apply_reversed(enumerable, tag), %{context | registers: registers}}
    end

    defp apply_parameters(enumerable, tag, for_name, context, options) do
      with {:ok, start, context} <- offset(tag, for_name, context, options),
           {:ok, finish, context} <- limit(enumerable, tag, context, options) do
        last_offset = start + finish
        context = %{context | registers: Map.put(context.registers, for_name, last_offset + 1)}
        enumerable = Enum.slice(enumerable, start..last_offset//1)
        {:ok, apply_reversed(enumerable, tag), context}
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

    defp limit(enumerable, tag, context, options) do
      if argument = tag.parameters[:limit] do
        {:ok, limit, context} = Argument.get(argument, context, [], options)

        case to_integer(limit) do
          {:ok, limit} -> {:ok, limit - 1, context}
          {:error, message} -> {:error, message, context}
        end
      else
        {:ok, Enum.count(enumerable), context}
      end
    end

    defp apply_reversed(enumerable, tag) do
      if tag.reversed do
        Enum.reverse(enumerable)
      else
        enumerable
      end
    end
  end
end
