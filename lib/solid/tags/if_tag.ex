defmodule Solid.Tags.IfTag do
  @moduledoc """
  Handle if and unless tags
  """
  @behaviour Solid.Tag

  alias Solid.{ConditionExpression, Parser.Loc, Parser}

  @enforce_keys [:loc, :tag_name, :body, :elsifs, :else_body, :condition]
  defstruct [:loc, :tag_name, :body, :elsifs, :else_body, :condition, blank: false]

  @type t :: %__MODULE__{
          loc: Loc.t(),
          tag_name: :if | :unless,
          elsifs: [{ConditionExpression.condition(), [Parser.entry()]}],
          body: [Parser.entry()],
          else_body: [Parser.entry()],
          condition: ConditionExpression.condition(),
          blank: boolean
        }

  defp ignore_until_end("if", "endif", context), do: {:ok, context}
  defp ignore_until_end("unless", "endunless", context), do: {:ok, context}

  defp ignore_until_end(starting_tag_name, _tag_name, context) do
    tags = if starting_tag_name == "if", do: "endif", else: "endunless"

    case Parser.parse_until(context, tags, "Expected endif") do
      {:ok, _result, _tag_name, _tokens, context} ->
        {:ok, context}

      {:error, "Expected 'endif'", meta} ->
        {:error, "Expected '#{tags}'", meta}

      {:error, reason, meta} ->
        {:error, "Expected '#{tags}'. Got: #{reason}", meta}
    end
  end

  @impl true
  def parse(starting_tag_name, loc, context) when starting_tag_name in ["if", "unless"] do
    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context),
         {:ok, condition} <- ConditionExpression.parse(tokens, context.opts),
         {:ok, body, tag_name, tokens, context} <- parse_body(starting_tag_name, context),
         {:ok, elsifs, tag_name, context} <-
           parse_elsifs(starting_tag_name, tag_name, tokens, context),
         {:ok, else_body, tag_name, context} <-
           parse_else_body(starting_tag_name, tag_name, context),
         # Here we ignore until and endif or endunless is found ignoring extra
         # elses and elsifs
         {:ok, context} <- ignore_until_end(starting_tag_name, tag_name, context) do
      tag = %__MODULE__{
        tag_name: String.to_existing_atom(starting_tag_name),
        body: body,
        else_body: else_body,
        elsifs: elsifs,
        condition: condition,
        loc: loc
      }

      {:ok, mark_blank_body(tag, context), context}
    end
  end

  # Liquid strips whitespace from every branch, or from none: a branch that is
  # blank on its own keeps its whitespace when another branch has output, even
  # if that other branch is never rendered.
  #
  # The result is stored in `blank` so that an enclosing tag reads it instead of
  # walking this tag's branches again
  defp mark_blank_body(tag, context) do
    blank =
      Solid.Block.blank?(tag.body) and
        Enum.all?(tag.elsifs, fn {_condition, body} -> Solid.Block.blank?(body) end) and
        Solid.Block.blank?(tag.else_body)

    if blank do
      %{
        tag
        | body: Parser.blank_body(tag.body, context),
          elsifs:
            Enum.map(tag.elsifs, fn {condition, body} ->
              {condition, Parser.blank_body(body, context)}
            end),
          else_body: Parser.blank_body(tag.else_body, context),
          blank: true
      }
    else
      tag
    end
  end

  defp parse_body(starting_tag_name, context) do
    tags = if starting_tag_name == "if", do: ~w(elsif else endif), else: ~w(elsif else endunless)
    expected_end_tag = if starting_tag_name == "if", do: "endif", else: "endunless"

    case Parser.parse_until(context, tags, "Expected 'endif'") do
      {:ok, result, tag_name, tokens, context} ->
        {:ok, result, tag_name, tokens, context}

      {:error, "Expected 'endif'", meta} ->
        {:error, "Expected '#{expected_end_tag}'", meta}

      {:error, reason, meta} ->
        {:error, "Expected one of '#{Enum.join(tags, "', '")}' tags. Got: #{reason}", meta}
    end
  end

  defp parse_elsifs(starting_tag_name, tag_name, tokens, context, acc \\ [])

  defp parse_elsifs("if", "endif", _tokens, context, acc),
    do: {:ok, Enum.reverse(acc), "endif", context}

  defp parse_elsifs("unless", "endunless", _tokens, context, acc),
    do: {:ok, Enum.reverse(acc), "endunless", context}

  defp parse_elsifs(_starting_tag_name, "else", _tokens, context, acc),
    do: {:ok, Enum.reverse(acc), "else", context}

  defp parse_elsifs(starting_tag_name, "elsif", tokens, context, acc) do
    tags = if starting_tag_name == "if", do: ~w(else endif), else: ~w(else endunless)

    case Parser.maybe_tokenize_tag(tags, context) do
      {:tag, tag_name, _tokens, context} ->
        {:ok, Enum.reverse(acc), tag_name, context}

      _ ->
        with {:ok, condition} <- ConditionExpression.parse(tokens, context.opts),
             {:ok, body, tag_name, tokens, context} <- parse_body(starting_tag_name, context) do
          parse_elsifs(starting_tag_name, tag_name, tokens, context, [
            {condition, body} | acc
          ])
        end
    end
  end

  defp parse_else_body("if", "endif", context), do: {:ok, [], "endif", context}
  defp parse_else_body("unless", "endunless", context), do: {:ok, [], "endunless", context}

  defp parse_else_body(starting_tag_name, "else", context) do
    tag = if starting_tag_name == "if", do: ~w(endif else elsif), else: ~w(endunless else elsif)
    expected_tag = if starting_tag_name == "if", do: "endif", else: "endunless"

    case Parser.parse_until(context, tag, "Expected 'endif'") do
      {:ok, result, tag_name, _tokens, context} ->
        {:ok, result, tag_name, context}

      {:error, "Expected 'endif'", meta} ->
        {:error, "Expected '#{expected_tag}'", meta}

      {:error, reason, meta} ->
        {:error, "Expected '#{expected_tag}' tag. Got: #{reason}", meta}
    end
  end

  defimpl Solid.Block do
    def blank?(tag), do: tag.blank
  end

  defimpl Solid.Renderable do
    def render(tag, context, options) do
      case ConditionExpression.eval(tag.condition, context, options) do
        {:ok, result, updated} when result == (tag.tag_name == :if) ->
          {tag.body, updated}

        {:ok, _, updated} ->
          eval_elsifs(tag.elsifs, tag.else_body, on_false(context, updated), options)

        {:error, exception, updated} ->
          return_error(exception, updated)
      end
    end

    defp on_false(%{render_mode: :mg}, updated), do: updated
    defp on_false(context, _updated), do: context

    defp eval_elsifs([], else_body, context, _options), do: {else_body || [], context}

    defp eval_elsifs([{condition, body} | rest], else_body, context, options) do
      case ConditionExpression.eval(condition, context, options) do
        {:ok, true, updated} -> {body, updated}
        {:ok, false, updated} -> eval_elsifs(rest, else_body, on_false(context, updated), options)
        {:error, exception, updated} -> return_error(exception, updated)
      end
    end

    defp return_error(exception, context) do
      {Exception.message(exception), Solid.Context.put_errors(context, exception)}
    end
  end
end
