defmodule Solid.Tags.EchoTag do
  @enforce_keys [:loc, :object]
  defstruct [:loc, :object, format: :text]

  @behaviour Solid.Tag

  @impl true
  def parse("echo", loc, context) do
    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context),
         {:ok, object, [{:end, _}]} <- Solid.Object.parse(tokens) do
      format = if context.opts[:mg_syntax] && context.mode == :normal, do: :echo, else: :text
      {:ok, %__MODULE__{loc: loc, object: object, format: format}, context}
    else
      {:error, reason, _rest, loc} -> {:error, reason, loc}
      error -> error
    end
  end

  defimpl Solid.Renderable do
    def render(tag, context, options) do
      {:ok, value, context} =
        Solid.Argument.render(
          tag.object.argument,
          context,
          tag.object.filters,
          options,
          Map.get(tag, :format, :echo)
        )

      {[value], context}
    end
  end
end
