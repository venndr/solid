defmodule Solid.Parser.Output do
  @moduledoc false

  import NimbleParsec
  alias Solid.Parser.{Argument, Literal}

  # The full parser and the partial scanner must accept exactly the same
  # object syntax, including literals, bracket references and filters.
  space = Literal.whitespace(min: 0)
  close = string("}}")
  trim_close = string("-}}") |> concat(space) |> ignore()

  object =
    ignore(string("{{"))
    |> ignore(optional(string("-")))
    |> ignore(space)
    |> lookahead_not(close)
    |> tag(Argument.argument(), :argument)
    |> optional(tag(repeat(Argument.filter()), :filters))
    |> ignore(space)
    |> ignore(choice([trim_close, close]))
    |> tag(:object)

  defparsec(:object, object, export_combinator: true)

  # For output-only partials skip directly between delimiters. Delegate tags
  # and all failures to the full grammar for the original line and byte offset.
  def parse(source) do
    if :binary.match(source, "{%") == :nomatch and String.valid?(source),
      do: scan(source, []),
      else: :fallback
  end

  defp scan(source, acc) do
    case :binary.match(source, "{{") do
      :nomatch ->
        {:ok, :lists.reverse(text(source, acc))}

      {size, _} ->
        before = binary_part(source, 0, size)
        rest = binary_part(source, size, byte_size(source) - size)

        case object(rest) do
          {:ok, [entry], tail, _, _, _} -> scan(tail, [entry | text(prefix(before, rest), acc)])
          _ -> :fallback
        end
    end
  end

  defp text("", acc), do: acc
  defp text(text, acc), do: [{:text, [text]} | acc]

  def prefix(text, <<?{, c, ?-, _::binary>>) when c in [?{, ?%], do: trim(text, byte_size(text))
  def prefix(text, _), do: text

  defp trim(_text, 0), do: ""

  defp trim(text, size) do
    if :binary.at(text, size - 1) in [32, 10, 13, 9] do
      trim(text, size - 1)
    else
      binary_part(text, 0, size)
    end
  end
end
