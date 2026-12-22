defmodule Solid.Tags.RawTag do
  alias Solid.ParserContext
  @enforce_keys [:loc, :text]
  defstruct [:loc, :text, :mg_text]

  @behaviour Solid.Tag

  @impl true
  def parse("raw", loc, context) do
    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context),
         {:tokens, [{:end, _}]} <- {:tokens, tokens},
         {:ok, raw_body, mg_text, context} <- parse_raw_body(context) do
      {:ok, %__MODULE__{loc: loc, text: raw_body, mg_text: mg_text}, context}
    else
      {:tokens, tokens} -> {:error, "Unexpected token", Solid.Parser.meta_head(tokens)}
      {:error, reason, _rest, loc} -> {:error, reason, loc}
      error -> error
    end
  end

  @whitespace_bytes ~c" \f\r\t\v"

  defp parse_raw_body(%ParserContext{mode: :normal} = context) do
    parse_raw_body(context.rest, 0, 0, context.line, context.column, context)
  end

  defp parse_raw_body(context) do
    parse_liquid_raw_body(context.rest, 0, context.line, context.column, context)
  end

  defp parse_raw_body(text, len, keep, line, column, context) do
    case text do
      <<"\n", rest::binary>> ->
        parse_raw_body(rest, len + 1, keep, line + 1, 1, context)

      <<c, rest::binary>> when c in @whitespace_bytes ->
        parse_raw_body(rest, len + 1, keep, line, column + 1, context)

      <<"{%", rest::binary>> ->
        case end_tag(text, line, column, context) do
          {:ok, end_context} ->
            # MG consumed everything up to the opening brace of endraw.
            # Liquid also trims the body before a left-trimmed closing tag.
            finish = if match?(<<"-", _::binary>>, rest), do: keep, else: len
            start = min(context.liquid_trim, finish)
            body = binary_part(context.rest, start, finish - start)

            mg_text =
              if (finish < len or start > 0) and context.opts[:mg_syntax] do
                binary_part(context.rest, 0, len)
              end

            {:ok, body, mg_text, end_context}

          :not_found ->
            parse_raw_body(rest, len + 2, len + 2, line, column + 2, context)
        end

      "" ->
        {:error, "Raw tag not terminated", %{line: line, column: column}}

      <<_c, rest::binary>> ->
        parse_raw_body(rest, len + 1, len + 1, line, column + 1, context)
    end
  end

  defp parse_liquid_raw_body(text, len, line, column, context) do
    case text do
      <<"\n", rest::binary>> ->
        case end_tag(text, line, column, context) do
          {:ok, end_context} -> {:ok, binary_part(context.rest, 0, len), nil, end_context}
          :not_found -> parse_liquid_raw_body(rest, len + 1, line + 1, 1, context)
        end

      "" ->
        {:error, "Raw tag not terminated", %{line: line, column: column}}

      <<_c, rest::binary>> ->
        parse_liquid_raw_body(rest, len + 1, line, column + 1, context)
    end
  end

  defp end_tag(text, line, column, context) do
    context = %{context | rest: text, line: line, column: column, liquid_trim: 0}

    case Solid.Parser.maybe_tokenize_tag("endraw", context) do
      {:tag, _tag_name, _tokens, context} -> {:ok, context}
      {:not_found, _context} -> :not_found
    end
  end

  @doc false
  def value(%{mg_text: text}, :mg) when is_binary(text), do: text
  def value(tag, _), do: tag.text

  defimpl Solid.Renderable do
    def render(tag, context, _options) do
      {Solid.Tags.RawTag.value(tag, context.render_mode), context}
    end
  end

  # Only an empty raw block is blank: whitespace inside it is always rendered
  defimpl Solid.Block do
    def blank?(tag), do: tag.text == ""
  end
end
