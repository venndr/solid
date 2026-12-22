defmodule Solid.Tags.AssignTag do
  alias Solid.{AccessLiteral, Argument, Parser, Object, Variable}

  @type t :: %__MODULE__{
          loc: Parser.Loc.t(),
          argument: Argument.t(),
          object: Object.t()
        }

  @enforce_keys [:loc, :argument, :object]
  defstruct [:loc, :argument, :object]

  @behaviour Solid.Tag

  @impl true
  def parse("assign", loc, context) do
    mg = context.opts[:mg_syntax]

    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context, :assign),
         {:ok, argument, tokens} <- Argument.parse(tokens),
         :ok <- validate_target(argument, mg),
         {:ok, tokens} <- expect_assignment(tokens),
         {:ok, object, [{:end, _}]} <- Solid.Object.parse(tokens) do
      {:ok, %__MODULE__{loc: loc, argument: argument, object: object}, context}
    else
      {:error, reason, _rest, loc} -> {:error, reason, loc}
      error -> error
    end
  end

  # MG allows a trailing question mark. Both grammars require a variable
  # as the assignment target, never a literal or a range.
  defp validate_target(%Variable{}, true), do: :ok

  defp validate_target(%Variable{} = variable, _) do
    segments =
      for %AccessLiteral{access_type: :dot, value: value} <- variable.accesses, do: value

    if Enum.any?([variable.identifier | segments], &question_mark?/1) do
      {:error, "Invalid variable name '#{variable}'", Map.from_struct(variable.loc)}
    else
      :ok
    end
  end

  defp validate_target(%{loc: loc}, _),
    do: {:error, "Expected a variable name", Map.from_struct(loc)}

  defp question_mark?(segment), do: is_binary(segment) and String.ends_with?(segment, "?")

  defp expect_assignment([{:assignment, _} | tokens]), do: {:ok, tokens}
  defp expect_assignment(tokens), do: {:error, "Expected '='", Parser.meta_head(tokens)}

  defimpl Solid.Renderable do
    def render(tag, context, options) do
      case Solid.Argument.fetch_assignment(
             tag.object.argument,
             context,
             tag.object.filters,
             options
           ) do
        {:ok, new_value, context} ->
          name =
            case tag.argument do
              %Variable{original_name: name} -> name
              argument -> to_string(argument)
            end

          context = %{context | vars: Map.put(context.vars, name, new_value)}

          # Preserve the typed map for further lookups while remembering
          # its Liquid representation if the template outputs it directly.
          if context.render_mode == :mg and is_map(new_value) and not is_struct(new_value) and
               Solid.Argument.liquid_syntax?(tag.object.filters) do
            {[],
             %{context | registers: Map.put(context.registers, {Solid.Argument, name}, new_value)}}
          else
            {[], context}
          end

        # The error is in the context already. The variable keeps the value it had
        {:error, _exception, context} ->
          {[], context}
      end
    end
  end

  defimpl Solid.Block do
    def blank?(_), do: true
  end
end
