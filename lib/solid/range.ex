defmodule Solid.Range do
  @moduledoc """
  Range representation

  (first..last)
  (1..5)
  """
  alias Solid.Parser.Loc

  alias Solid.{Argument, Lexer}

  @type t :: %__MODULE__{
          loc: Loc.t(),
          start: Argument.t(),
          finish: Argument.t()
        }

  @enforce_keys [:loc, :start, :finish]
  defstruct [:loc, :start, :finish]

  defimpl String.Chars do
    def to_string(range) do
      "(#{range.start}..#{range.finish})"
    end
  end

  @doc false
  def resolve(range, context, options, mode) do
    {:ok, first, context} = Argument.get(range.start, context, [], options)
    {:ok, last, context} = Argument.get(range.finish, context, [], options)
    {:ok, values(first, last, mode), context}
  end

  # Only MG for-loops accepted descending integer bounds. For other uses
  # and non-integer bounds, retain Liquid's coercion and ascending step.
  @doc false
  def values(first, last, :mg) when is_integer(first) and is_integer(last) and first > last,
    do: first..last//-1

  def values(first, last, _) when is_integer(first) and is_integer(last), do: first..last//1
  def values(first, last, _), do: integer(first)..integer(last)//1

  defp integer(value) do
    case Solid.NumberHelper.to_integer(value) do
      {:ok, integer} -> integer
      _ -> 0
    end
  end

  @spec parse(Lexer.tokens()) :: {:ok, t, Lexer.tokens()} | {:error, binary, Lexer.loc()}
  def parse(tokens) do
    with [{:open_round, meta} | tokens] <- tokens,
         {:ok, start, tokens} <- Argument.parse(tokens),
         [{:dot, _}, {:dot, _} | tokens] <- tokens,
         {:ok, finish, tokens} <- Argument.parse(tokens),
         [{:close_round, _} | tokens] <- tokens do
      {:ok, %__MODULE__{loc: Loc.new(meta), start: start, finish: finish}, tokens}
    else
      _ ->
        {:error, "Range expected", Solid.Parser.meta_head(tokens)}
    end
  end
end
