defmodule Solid.BinaryCondition do
  alias Solid.{Argument, Filter}
  alias Solid.Literal.{Blank, Empty}

  defstruct [
    :loc,
    :child_condition,
    :left_argument,
    :operator,
    :right_argument,
    left_argument_filters: [],
    right_argument_filters: []
  ]

  @type t :: %__MODULE__{
          loc: Solid.Parser.Loc.t(),
          child_condition: {:and | :or, t | Solid.UnaryCondition.t()} | nil,
          left_argument: Argument.t(),
          left_argument_filters: [Filter.t()],
          operator: Solid.Lexer.operator(),
          right_argument: Argument.t(),
          right_argument_filters: [Filter.t()]
        }

  @not_equal_operators [:!=, :<>]
  @blank_literals [Blank, Empty]

  @spec eval({term, Solid.Lexer.operator(), term}) :: {:ok, boolean} | {:error, binary}
  def eval({v1, op, v2}) do
    case eval_op(v1, op, v2) do
      bool when is_boolean(bool) -> {:ok, bool}
      {:error, _} = error -> error
    end
  end

  @spec eval_op(term, Solid.Lexer.operator(), term) :: boolean | {:error, binary}
  # `x != blank` is the negation of `x == blank` (same for `empty` and `<>`).
  # These must come before the wildcard clauses below, which would otherwise
  # swallow the negated operators for maps.
  def eval_op(v1, op, %struct{} = literal)
      when op in @not_equal_operators and struct in @blank_literals do
    case eval_op(v1, :==, literal) do
      bool when is_boolean(bool) -> not bool
      {:error, _} = error -> error
    end
  end

  def eval_op(%struct{} = literal, op, v2)
      when op in @not_equal_operators and struct in @blank_literals do
    case eval_op(literal, :==, v2) do
      bool when is_boolean(bool) -> not bool
      {:error, _} = error -> error
    end
  end

  def eval_op(v1, :==, %Empty{}) when is_binary(v1), do: v1 == ""
  def eval_op(%Empty{}, :==, v2) when is_binary(v2), do: v2 == ""

  def eval_op(v1, :==, %Blank{}) when is_binary(v1), do: Solid.Text.blank_text?(v1)
  def eval_op(%Blank{}, :==, v2) when is_binary(v2), do: Solid.Text.blank_text?(v2)

  def eval_op(v1, :==, %Blank{}) when v1 in [nil, false], do: true
  def eval_op(%Blank{}, :==, v2) when v2 in [nil, false], do: true

  for struct <- [Blank, Empty] do
    @struct struct
    def eval_op(v1, :==, %@struct{}) when is_map(v1) and not is_struct(v1), do: v1 == %{}
    def eval_op(%@struct{}, :==, v2) when is_map(v2) and not is_struct(v2), do: v2 == %{}

    def eval_op(v1, :==, %@struct{}) when is_list(v1), do: v1 == []
    def eval_op(%@struct{}, :==, v2) when is_list(v2), do: v2 == []

    def eval_op(v1, _, %@struct{}) when is_map(v1) and not is_struct(v1), do: false
    def eval_op(%@struct{}, _, v2) when is_map(v2) and not is_struct(v2), do: false
  end

  def eval_op(v1, _, v2)
      when (is_map(v1) or is_map(v2)) and not is_struct(v1) and not is_struct(v2),
      do: false

  def eval_op(nil, :contains, _v2), do: false
  def eval_op(_v1, :contains, nil), do: false
  def eval_op(v1, :contains, v2) when is_list(v1), do: v2 in v1

  def eval_op(v1, :contains, v2) when is_binary(v1) and is_binary(v2),
    do: String.contains?(v1, v2)

  def eval_op(v1, :contains, v2) when is_binary(v1), do: String.contains?(v1, to_string(v2))

  def eval_op(_v1, :contains, _v2), do: false

  def eval_op(v1, :<=, nil) when is_number(v1), do: false
  def eval_op(v1, :<, nil) when is_number(v1), do: false
  def eval_op(nil, :>=, v2) when is_number(v2), do: false
  def eval_op(nil, :>, v2) when is_number(v2), do: false

  def eval_op(v1, op, v2)
      when op in ~w(< <= > >=)a and is_binary(v1) and is_integer(v2) do
    {:error, "comparison of String with #{v2} failed"}
  end

  def eval_op(v1, op, v2)
      when op in ~w(< <= > >=)a and is_integer(v1) and is_binary(v2) do
    {:error, "comparison of Integer with String failed"}
  end

  def eval_op(v1, op, v2)
      when op in ~w(< <= > >=)a and is_float(v1) and is_binary(v2) do
    {:error, "comparison of Float with String failed"}
  end

  def eval_op(v1, :==, v2), do: v1 == v2
  def eval_op(v1, op, v2) when op in @not_equal_operators, do: v1 != v2
  def eval_op(v1, :<, v2), do: v1 < v2
  def eval_op(v1, :<=, v2), do: v1 <= v2
  def eval_op(v1, :>, v2), do: v1 > v2
  def eval_op(v1, :>=, v2), do: v1 >= v2
end
