defmodule Solid.Tags.CaseTag do
  alias Solid.{Argument, Parser}

  @type t :: %__MODULE__{
          loc: Parser.Loc.t(),
          argument: Argument.t(),
          cases: [{[Argument.t()] | :else, [Parser.entry()]}]
        }

  @enforce_keys [:loc, :argument, :cases]
  defstruct [:loc, :argument, :cases]

  @behaviour Solid.Tag

  @impl true
  def parse("case", loc, context) do
    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context),
         {:ok, argument, [{:end, _}]} <- Argument.parse(tokens),
         {:ok, cases, context} <- parse_cases(context) do
      {:ok, %__MODULE__{loc: loc, argument: argument, cases: cases}, context}
    else
      {:ok, _argument, rest} -> {:error, "Unexpected token", Parser.meta_head(rest)}
      {:error, reason, _rest, loc} -> {:error, reason, loc}
      error -> error
    end
  end

  defp parse_cases(context) do
    # We just want to parse whatever is after {% case %} and before the first when, else or endcase
    with {:ok, _, tag_name, tokens, context} <-
           Parser.parse_until(context, ~w(when else endcase), "Expected endcase") do
      do_parse_cases(tag_name, tokens, context, [])
    end
  end

  defp do_parse_cases("when", tokens, context, acc) do
    with {:ok, arguments} <- parse_arguments(tokens),
         {:ok, result, tag_name, tokens, context} <-
           Parser.parse_until(context, ~w(when else endcase), "Expected endcase") do
      do_parse_cases(tag_name, tokens, context, [
        {arguments, Parser.remove_blank_text_if_blank_body(result)} | acc
      ])
    end
  end

  defp do_parse_cases("else", tokens, context, acc) do
    with {:tokens, [{:end, _}]} <- {:tokens, tokens},
         {:ok, result, tag_name, tokens, context} <-
           Parser.parse_until(context, ~w(when else endcase), "Expected endcase") do
      do_parse_cases(tag_name, tokens, context, [
        {:else, Parser.remove_blank_text_if_blank_body(result)} | acc
      ])
    else
      {:tokens, tokens} ->
        {:error, "Unexpected token on else", Parser.meta_head(tokens)}

      error ->
        error
    end
  end

  defp do_parse_cases("endcase", tokens, context, acc) do
    case tokens do
      [{:end, _}] -> {:ok, Enum.reverse(acc), context}
      _ -> {:error, "Unexpected token on endcase", Parser.meta_head(tokens)}
    end
  end

  defp parse_arguments(tokens, acc \\ []) do
    with {:ok, argument, tokens} <- Argument.parse(tokens) do
      case tokens do
        [{:comma, _} | tokens] -> parse_arguments(tokens, [argument | acc])
        [{:identifier, _, "or"} | tokens] -> parse_arguments(tokens, [argument | acc])
        [{:end, _}] -> {:ok, Enum.reverse([argument | acc])}
        _ -> {:error, "Expected ',' or 'or'", Parser.meta_head(tokens)}
      end
    end
  end

  defimpl Solid.Renderable do
    def render(tag, context, options) do
      {:ok, value, context} = Solid.Argument.get(tag.argument, context, [], options)
      eval_cases(tag.cases, value, true, [], context, options)
    end

    defp eval_cases([], _value, _render_else?, acc, context, _options) do
      {:lists.reverse(acc), context}
    end

    defp eval_cases([{:else, body} | rest], value, true, acc, context, options) do
      eval_cases(rest, value, true, :lists.reverse(body, acc), context, options)
    end

    defp eval_cases([{:else, _body} | rest], value, false, acc, context, options) do
      eval_cases(rest, value, false, acc, context, options)
    end

    defp eval_cases([{arguments, body} | rest], value, render_else?, acc, context, options) do
      {render_else?, acc, context} =
        eval_when_args(arguments, body, value, render_else?, acc, context, options)

      eval_cases(rest, value, render_else?, acc, context, options)
    end

    # Several when alternatives can match. Evaluate each one, in order, even
    # after finding a match, so repeated bodies and lookup errors are retained.
    defp eval_when_args([], _body, _value, render_else?, acc, context, _options) do
      {render_else?, acc, context}
    end

    defp eval_when_args([arg | rest], body, value, render_else?, acc, context, options) do
      {:ok, evaluated, context} = Solid.Argument.get(arg, context, [], options)

      if evaluated == value do
        eval_when_args(rest, body, value, false, :lists.reverse(body, acc), context, options)
      else
        eval_when_args(rest, body, value, render_else?, acc, context, options)
      end
    end
  end
end
