defmodule Solid.Tags.IncludeTag do
  @moduledoc """
  Renders a partial with access to the caller's variables.

  The deprecated `include` tag accepts a literal or dynamic template name,
  named arguments, and an optional `with` or `for` binding. Prefer `render`
  for new templates that need an isolated scope.
  """

  alias Solid.{Argument, Context, Lexer, Parser, Partial}

  @type t :: %__MODULE__{
          loc: Parser.Loc.t(),
          template: Argument.t(),
          arguments: [{binary(), Argument.t()}],
          binding: {binary(), Argument.t(), binary() | nil} | nil
        }

  @enforce_keys [:loc, :template]
  defstruct [:loc, :template, :binding, arguments: []]

  @behaviour Solid.Tag

  @impl true
  def parse("include", loc, context) do
    with {:ok, tokens, context} <- Lexer.tokenize_tag_end(context),
         {:ok, template, rest} <- Argument.parse(tokens),
         {:ok, args, binding} <- arguments(rest, [], nil) do
      tag = %__MODULE__{loc: loc, template: template, arguments: args, binding: binding}
      {:ok, tag, context}
    end
  end

  defp arguments([{:end, _}], args, binding), do: {:ok, Enum.reverse(args), binding}
  defp arguments([{:comma, _} | rest], args, binding), do: argument(rest, args, binding)
  defp arguments(tokens, args, binding), do: argument(tokens, args, binding)

  defp argument([{:identifier, _, key}, {:colon, _} | rest], args, binding) do
    with {:ok, value, rest} <- Argument.parse(rest) do
      arguments(rest, [{key, value} | args], binding)
    end
  end

  # Accept a binding before or after the named arguments.
  defp argument([{:identifier, _, kind} | rest], args, nil) when kind in ["with", "for"] do
    with {:ok, source, rest} <- Argument.parse(rest) do
      case rest do
        [{:identifier, _, "as"}, {:identifier, _, name} | tail] ->
          arguments(tail, args, {kind, source, name})

        _ ->
          arguments(rest, args, {kind, source, nil})
      end
    end
  end

  defp argument(tokens, _, _) do
    {:error, "Expected named arguments, 'with' or 'for'", Parser.meta_head(tokens)}
  end

  defimpl Solid.Renderable do
    def render(tag, context, options) do
      {:ok, name, context} = Argument.get(tag.template, context, [], options)

      if is_binary(name) do
        {args, context} = Partial.bindings(tag.arguments, context, options)
        {rows, context} = bindings(tag.binding, name, args, context, options)

        case Partial.load(name, tag.loc, context, options) do
          {:ok, template, options} ->
            Enum.map_reduce(rows, context, fn args, context ->
              # Loop bindings and assigns take precedence over explicit arguments.
              # Keep the caller's original input available via parent as well.
              vars =
                context.counter_vars
                |> Map.merge(args)
                |> Map.merge(context.vars)
                |> Map.merge(context.iteration_vars)
                |> Map.put("parent", context.counter_vars)

              Partial.render(template, vars, context, options)
            end)

          {:error, output, context} ->
            {output, context}
        end
      else
        error = %Solid.ArgumentError{
          message: "Argument error in tag 'include' - Illegal template name",
          loc: tag.loc
        }

        {Exception.message(error), Context.put_errors(context, error)}
      end
    end

    defp bindings(nil, _name, args, context, _options), do: {[args], context}

    defp bindings({kind, source, key}, name, args, context, options) do
      {:ok, value, context} = Argument.get(source, context, [], options)
      key = key || Path.basename(name)

      if kind == "for" and is_list(value) do
        {Stream.map(value, &Map.put(args, key, &1)), context}
      else
        {[Map.put(args, key, value)], context}
      end
    end
  end
end
