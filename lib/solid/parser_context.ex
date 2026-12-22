defmodule Solid.ParserContext do
  alias Solid.Lexer

  @type t :: %__MODULE__{
          rest: binary,
          line: Lexer.line(),
          column: Lexer.column(),
          mode: :normal | :liquid_tag,
          liquid_trim: non_neg_integer,
          tags: %{String.t() => module} | nil,
          opts: keyword,
          patterns: {delimiters :: :binary.cp(), newline :: :binary.cp()} | nil
        }

  @enforce_keys [:rest, :line, :column, :mode]
  defstruct [:rest, :line, :column, :mode, tags: nil, opts: [], patterns: nil, liquid_trim: 0]
end
