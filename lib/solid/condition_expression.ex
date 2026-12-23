defmodule Solid.ConditionExpression do
  alias Solid.{Argument, BinaryCondition, Context, Lexer, UnaryCondition}

  @type condition :: BinaryCondition.t() | UnaryCondition.t()

  @spec parse(Lexer.tokens(), keyword) :: {:ok, condition} | {:error, reason :: term, Lexer.loc()}
  def parse(tokens, opts \\ []) do
    with {:ok, first_argument, first_filters, rest} <- parse_argument(tokens, opts) do
      case operator(rest, opts) do
        [{:end, _}] ->
          {:ok,
           %Solid.UnaryCondition{
             argument: first_argument,
             argument_filters: first_filters,
             loc: first_argument.loc
           }}

        [{:identifier, _, relation} | rest] when relation in ["and", "or"] ->
          with {:ok, child_condition} <- parse(rest, opts) do
            {:ok,
             %Solid.UnaryCondition{
               argument: first_argument,
               argument_filters: first_filters,
               loc: first_argument.loc,
               child_condition: {String.to_atom(relation), child_condition}
             }}
          end

        [{:comparison, _, operator} | rest] ->
          with {:ok, second_argument, second_filters, rest} <-
                 parse_argument(rest, opts) do
            case operator(rest, opts) do
              [{:end, _}] ->
                {:ok,
                 %Solid.BinaryCondition{
                   left_argument: first_argument,
                   left_argument_filters: first_filters,
                   operator: operator,
                   right_argument: second_argument,
                   right_argument_filters: second_filters,
                   loc: first_argument.loc
                 }}

              [{:identifier, _, relation} | rest] when relation in ["and", "or"] ->
                with {:ok, child_condition} <- parse(rest, opts) do
                  {:ok,
                   %Solid.BinaryCondition{
                     left_argument: first_argument,
                     left_argument_filters: first_filters,
                     operator: operator,
                     right_argument: second_argument,
                     right_argument_filters: second_filters,
                     loc: first_argument.loc,
                     child_condition: {String.to_atom(relation), child_condition}
                   }}
                end

              _ ->
                {:error, "Expected condition", Solid.Parser.meta_head(rest)}
            end
          end

        _ ->
          {:error, "Expected Condition", Solid.Parser.meta_head(rest)}
      end
    end
  end

  # In MG, "contains" is a name until a left operand has been parsed.
  # The right operand may touch the operator, as in 'a'containsb.
  defp operator([{:identifier, loc, "contains" <> suffix} | rest] = tokens, opts) do
    if opts[:mg_syntax] do
      right = %{loc | column: loc.column + byte_size("contains")}
      [{:comparison, loc, :contains} | operand(suffix, right, rest)]
    else
      tokens
    end
  end

  # Split a compact conjunction only in operator position. An operand
  # such as "order" or "android" is still a complete variable name.
  for relation <- ["and", "or"] do
    defp operator([{:identifier, loc, unquote(relation) <> suffix} | rest] = tokens, opts)
         when suffix != "" do
      if opts[:mg_syntax] do
        right = %{loc | column: loc.column + unquote(byte_size(relation))}
        [{:identifier, loc, unquote(relation)} | operand(suffix, right, rest)]
      else
        tokens
      end
    end
  end

  defp operator(tokens, _opts), do: tokens

  defp operand("", _, rest), do: rest

  # Before the operator is separated, contains1.5 looks like a field
  # access, whereas containsb.0 really is a field access on b.
  defp operand(name, loc, [{:dot, _}, {:identifier, _, fraction} | rest] = tokens) do
    number = name <> "." <> fraction

    case Float.parse(number) do
      {value, ""} -> [{:float, loc, Lexer.mg_float(number, value)} | rest]
      _ -> [{:identifier, loc, name} | tokens]
    end
  end

  defp operand(name, loc, rest) do
    case Integer.parse(name) do
      {value, ""} -> [{:integer, loc, value} | rest]
      _ -> [{:identifier, loc, name} | rest]
    end
  end

  defp parse_argument(tokens, opts) do
    if opts[:filters_in_conditional_tags] do
      Argument.parse_with_filters(tokens)
    else
      with {:ok, argument, rest} <- Argument.parse(tokens) do
        {:ok, argument, [], rest}
      end
    end
  end

  @spec eval(condition, Context.t(), keyword) ::
          {:ok, boolean, Context.t()} | {:error, Exception.t(), Context.t()}
  # MG evaluates both operands, from right to left. That ordering is
  # observable by matchers and in the list of strict-variable errors.
  def eval(
        %{child_condition: {operator, right}} = condition,
        %{render_mode: :mg} = context,
        options
      ) do
    with {:ok, right_value, context} <- eval(right, context, options),
         {:ok, left_value, context} <- eval_one(condition, context, options) do
      value = if operator == :and, do: left_value and right_value, else: left_value or right_value
      {:ok, value, context}
    end
  end

  def eval(condition, context, options) do
    with {:ok, left_side, context} = result <- eval_one(condition, context, options) do
      case condition.child_condition do
        {:and, child_condition} when left_side -> eval(child_condition, context, options)
        {:or, child_condition} when not left_side -> eval(child_condition, context, options)
        _ -> result
      end
    end
  end

  # Evaluate a comparison or a value without the conditions chained to it.
  defp eval_one(%BinaryCondition{} = condition, context, options) do
    {:ok, left_argument, context} =
      Argument.get_operand(
        condition.left_argument,
        context,
        condition.left_argument_filters,
        options
      )

    {:ok, right_argument, context} =
      Argument.get_operand(
        condition.right_argument,
        context,
        condition.right_argument_filters,
        options
      )

    case BinaryCondition.eval_op(
           left_argument,
           condition.operator,
           right_argument,
           context.render_mode
         ) do
      {:error, reason} -> {:error, build_error(reason, condition.loc), context}
      result -> {:ok, result, context}
    end
  end

  defp eval_one(%UnaryCondition{} = condition, context, options) do
    {:ok, argument, context} =
      if context.render_mode == :mg do
        Argument.get_operand(condition.argument, context, condition.argument_filters, options)
      else
        Argument.get(condition.argument, context, condition.argument_filters, options)
      end

    {:ok, UnaryCondition.eval(argument), context}
  end

  defp build_error(reason, loc), do: %Solid.ArgumentError{message: reason, loc: loc}
end
