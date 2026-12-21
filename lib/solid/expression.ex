defmodule Solid.Expression do
  @moduledoc """
  Expression evaluation for the following binary operators:
    == != > < >= <=
  Also combine expressions with `and`, `or`
  """

  alias Solid.{Argument, Context}

  @type value :: number | iolist | boolean | nil

  @doc """
  Evaluate a single expression
  iex> Solid.Expression.eval({"Beer Pack", :contains, "Pack"})
  true
  iex> Solid.Expression.eval({1, :==, 2})
  false
  iex> Solid.Expression.eval({1, :==, 1})
  true
  iex> Solid.Expression.eval({1, :!=, 2})
  true
  iex> Solid.Expression.eval({1, :!=, 1})
  false
  iex> Solid.Expression.eval({1, :<, 2})
  true
  iex> Solid.Expression.eval({1, :<, 1})
  false
  iex> Solid.Expression.eval({1, :>, 2})
  false
  iex> Solid.Expression.eval({2, :>, 1})
  true
  iex> Solid.Expression.eval({1, :>=, 1})
  true
  iex> Solid.Expression.eval({1, :>=, 0})
  true
  iex> Solid.Expression.eval({1, :>=, 2})
  false
  iex> Solid.Expression.eval({1, :<=, 1})
  true
  iex> Solid.Expression.eval({1, :<=, 0})
  false
  iex> Solid.Expression.eval({1, :<=, 2})
  true
  iex> Solid.Expression.eval({"Meat", :contains, "Pack"})
  false
  iex> Solid.Expression.eval({["Beer", "Pack"], :contains, "Pack"})
  true
  iex> Solid.Expression.eval({["Meat"], :contains, "Pack"})
  false
  iex> Solid.Expression.eval({nil, :contains, "Pack"})
  false
  iex> Solid.Expression.eval({"Meat", :contains, nil})
  false
  iex> Solid.Expression.eval(true)
  true
  iex> Solid.Expression.eval(false)
  false
  iex> Solid.Expression.eval(nil)
  false
  iex> Solid.Expression.eval(1)
  true
  iex> Solid.Expression.eval("")
  true
  iex> Solid.Expression.eval({0, :<=, nil})
  false
  iex> Solid.Expression.eval({1.0, :<, nil})
  false
  iex> Solid.Expression.eval({nil, :>=, 1.0})
  false
  iex> Solid.Expression.eval({nil, :>, 0})
  false
  """
  @spec eval({value, atom, value} | value) :: boolean
  def eval({v1, op, v2}), do: eval_op(v1, op, v2)
  def eval(value), do: value not in [nil, false]

  @doc false
  def eval_op(nil, :contains, _v2), do: false
  def eval_op(_v1, :contains, nil), do: false
  def eval_op(v1, :contains, :empty) when is_binary(v1), do: true
  def eval_op(v1, :contains, v2) when is_list(v1), do: v2 in v1

  def eval_op(v1, :contains, v2) when is_binary(v1) and is_binary(v2),
    do: String.contains?(v1, v2)

  def eval_op(v1, :contains, v2) when is_binary(v1) and is_list(v2) do
    String.contains?(v1, v2)
  rescue
    ArgumentError -> Solid.BinaryCondition.eval_op(v1, :contains, v2)
  end

  def eval_op(v1, :contains, v2), do: Solid.BinaryCondition.eval_op(v1, :contains, v2)
  def eval_op(a, :<>, b), do: Solid.BinaryCondition.eval_op(a, :<>, b)

  def eval_op(a, op, b)
      when op in [:<, :<=, :>, :>=] and
             ((is_binary(a) and (is_number(b) or is_struct(b, Decimal))) or
                (is_binary(b) and (is_number(a) or is_struct(a, Decimal)))),
      do: false

  def eval_op(v1, op, nil) when op in [:<=, :<] and is_number(v1), do: false
  def eval_op(nil, op, v2) when op in [:>=, :>] and is_number(v2), do: false
  def eval_op(v1, :==, :empty) when is_list(v1) or is_binary(v1), do: v1 in [[], ""]
  def eval_op(v1, :!=, :empty) when is_list(v1) or is_binary(v1), do: v1 not in [[], ""]
  def eval_op(a, :==, b), do: a == b
  def eval_op(a, :!=, b), do: a != b
  def eval_op(a, :<, b), do: a < b
  def eval_op(a, :<=, b), do: a <= b
  def eval_op(a, :>, b), do: a > b
  def eval_op(a, :>=, b), do: a >= b
  def eval_op(a, op, b), do: apply(Kernel, op, [a, b])

  @doc """
  Evaluate a list of expressions combined with `or`, `and`
  """
  @spec eval(list, Context.t(), Keyword.t()) :: {boolean, Context.t()}
  def eval(exps, context, opts \\ [])

  def eval([], context, _opts), do: {nil, context}
  def eval([exp], context, opts), do: do_eval(exp, context, opts)

  # Liquid combines conditions from right to left. Evaluate both sides in
  # that order so strict errors and calls to application matchers stay ordered.
  def eval([exp, op | rest], context, opts) do
    {right, context} = eval(rest, context, opts)
    {left, context} = do_eval(exp, context, opts)

    case op do
      :bool_and -> {left and right, context}
      :bool_or -> {left or right, context}
    end
  end

  defp do_eval([arg1: v1, op: [op], arg2: v2], context, opts) do
    {:ok, v1, context} = get_argument(v1, context, opts)
    {:ok, v2, context} = get_argument(v2, context, opts)
    {eval_op(v1, op, v2), context}
  end

  defp do_eval(value, context, opts) do
    {:ok, value, context} = get_argument(value, context, opts)
    {eval(value), context}
  end

  defp get_argument([argument: argument, filters: filters], context, opts) do
    Argument.get(argument, context, [{:filters, filters} | opts])
  end

  defp get_argument([argument: argument], context, opts) do
    Argument.get(argument, context, opts)
  end

  defp get_argument(argument, context, opts) do
    Argument.get(argument, context, opts)
  end
end
