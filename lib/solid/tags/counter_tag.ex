defmodule Solid.Tags.CounterTag do
  alias Solid.Argument

  @type t :: %__MODULE__{
          loc: Solid.Parser.Loc.t(),
          argument: Argument.t(),
          operation: :increment | :decrement
        }

  @enforce_keys [:loc, :argument, :operation]
  defstruct [:loc, :argument, :operation]

  @behaviour Solid.Tag

  @impl true
  def parse(counter, loc, context) when counter in ~w(increment decrement) do
    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context),
         {:ok, argument, [{:end, _}]} <- Argument.parse(tokens) do
      {:ok, %__MODULE__{loc: loc, argument: argument, operation: String.to_atom(counter)},
       context}
    else
      {:ok, _var, rest} ->
        {:error, "Unexpected token after argument", Solid.Parser.meta_head(rest)}

      {:error, reason, _, loc} ->
        {:error, reason, loc}

      {:error, reason, loc} ->
        {:error, reason, loc}
    end
  end

  @doc false
  # MG emits the previous counter and only then stores the next value.
  # Its initial decrement is -1 and a missing counter is a strict-mode error.
  def count(operation, key, value, loc, %{render_mode: :mg} = context)
      when value in [nil, false] or is_number(value) do
    context =
      if is_nil(value) and context.matcher_options[:strict_variables] do
        Solid.Context.put_errors(context, %Solid.UndefinedVariableError{
          variable: [key],
          original_name: key,
          loc: loc
        })
      else
        context
      end

    {initial, step} = if operation == :increment, do: {0, 1}, else: {-1, -1}
    output = value || initial

    {[to_string(output)],
     %{context | counter_vars: Map.put(context.counter_vars, key, output + step)}}
  end

  def count(operation, key, value, loc, context) when value in [nil, false],
    do: count(operation, key, 0, loc, context)

  def count(operation, key, value, _loc, context) when is_number(value) do
    {output, value} =
      case operation do
        :increment -> {value, value + 1}
        :decrement -> {value - 1, value - 1}
      end

    context = %{context | counter_vars: Map.put(context.counter_vars, key, value)}
    text = if is_integer(output), do: Integer.to_string(output), else: to_string(output)
    {[text], context}
  end

  def count(_operation, _key, _value, loc, context) do
    exception = %Solid.ArgumentError{loc: loc, message: "internal"}
    {[Exception.message(exception)], Solid.Context.put_errors(context, exception)}
  end

  defimpl Solid.Renderable do
    def render(tag, context, _options) do
      key = to_string(tag.argument)
      value = Solid.Context.get_counter(context, [key])
      Solid.Tags.CounterTag.count(tag.operation, key, value, tag.loc, context)
    end
  end
end
