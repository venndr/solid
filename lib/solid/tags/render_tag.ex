defmodule Solid.Tags.RenderTag do
  alias Solid.{Argument, Context, Parser, Partial}
  alias Solid.Parser.Loc

  @type t :: %__MODULE__{
          loc: Loc.t(),
          template: binary | keyword,
          arguments:
            {:with | :with_default, {source :: Argument.t(), destination :: binary}}
            | {:for, {source :: Argument.t(), destination :: binary}}
            | %{binary => Argument.t()}
            | {:mg, list()}
        }

  @enforce_keys [:loc, :template, :arguments]
  defstruct [:loc, :template, :arguments]

  @behaviour Solid.Tag

  @impl true
  def parse("render", loc, context) do
    with {:ok, tokens, context} <- Solid.Lexer.tokenize_tag_end(context),
         {:ok, template, tokens} <- template(tokens),
         {:ok, arguments} <- parse_arguments(tokens, template) do
      {:ok, %__MODULE__{loc: loc, template: template, arguments: arguments}, context}
    end
  end

  defp parse_arguments(tokens, template) do
    case tokens do
      [{:identifier, _, "with"} | rest] -> parse_with_or_for_arguments(rest, :with, template)
      [{:identifier, _, "for"} | rest] -> parse_with_or_for_arguments(rest, :for, template)
      # Parse optional comma
      [{:comma, _} | rest] -> parse_list_of_arguments(rest)
      # No initial comma
      [{:identifier, _, _} | _] -> parse_list_of_arguments(tokens)
      [{:end, _}] -> {:ok, %{}}
      _ -> {:error, "Expected arguments, 'with' or 'for'", Parser.meta_head(tokens)}
    end
  end

  defp parse_with_or_for_arguments(tokens, type, template) do
    with {:ok, first, tokens} <- Argument.parse(tokens) do
      case tokens do
        [{:identifier, _, "as"}, {:identifier, _, key}, {:end, _}] ->
          {:ok, {type, {first, key}}}

        [{:end, _}]
        when type == :with and
               (is_number(first.value) or is_struct(first.value, Solid.Literal.Float)) ->
          {:ok, {:with_default, {first, template}}}

        [{:end, _}] ->
          {:ok, {type, {first, template}}}

        _ ->
          {:error, "Unexpected token", Parser.meta_head(tokens)}
      end
    end
  end

  defp parse_list_of_arguments(tokens, acc \\ %{}) do
    case tokens do
      [{:identifier, _, key}, {:colon, _} | rest] ->
        with {:ok, value, rest} <- Argument.parse(rest) do
          acc = Map.put(acc, key, value)

          case rest do
            [{:comma, _} | rest] ->
              parse_list_of_arguments(rest, acc)

            [{:end, _}] ->
              {:ok, acc}

            _ ->
              {:error, "Expected arguments, 'with' or 'for'", Solid.Parser.meta_head(rest)}
          end
        end

      _ ->
        {:error, "Expected arguments, 'with' or 'for'", Solid.Parser.meta_head(tokens)}
    end
  end

  defp template(tokens) do
    case tokens do
      [{:string, _meta, value, _quotes} | rest] -> {:ok, value, rest}
      _ -> {:error, "Expected template name as a quoted string", Parser.meta_head(tokens)}
    end
  end

  # Accept dynamic MG names and older argument names without changing
  # how rendered partials are loaded, cached, or isolated.
  @doc false
  def from_mg(loc, template: name, arguments: args, with_parameter: binding) do
    args =
      Keyword.get(args, :named_arguments, []) ++
        Enum.reverse(Keyword.get(binding, :with_parameter, []))

    %__MODULE__{loc: loc, template: name, arguments: {:mg, args}}
  end

  defimpl Solid.Renderable do
    def render(%{arguments: {:mg, args}} = tag, context, options) do
      {:ok, name, context} = Argument.get(tag.template, context, options)

      if is_binary(name) do
        {:ok, [vars], context} = Argument.parse_named_arguments(args, context, options)

        case Partial.load(name, tag.loc, context, options) do
          {:ok, template, context, options} -> render_one(vars, template, context, options)
          {:error, output, context} -> {output, context}
        end
      else
        error = %Solid.ArgumentError{
          message: "Argument error in tag 'render' - Illegal template name",
          loc: tag.loc
        }

        {Exception.message(error), Context.put_errors(context, error)}
      end
    end

    def render(tag, context, options) do
      case Partial.load(tag.template, tag.loc, context, options) do
        {:ok, template, context, options} ->
          render_bindings(tag.arguments, template, context, options)

        {:error, output, context} ->
          {output, context}
      end
    end

    defp render_bindings({kind, {source, destination}}, template, context, options) do
      {:ok, value, context} = Partial.binding(kind, source, context, Partial.options(options))

      if kind == :for and is_list(value) do
        count = length(value)

        {rows, {context, _}} =
          Enum.map_reduce(value, {context, 0}, fn item, {context, index} ->
            inner = %Context{
              # A loop in the partial must not inherit this as its parentloop.
              vars: Map.put(%{"forloop" => build_forloop_map(index, count)}, destination, item)
            }

            {row, context} = Partial.render(template, inner, context, options)
            {row, {context, index + 1}}
          end)

        {rows, context}
      else
        render_one(%{destination => value}, template, context, options)
      end
    end

    defp render_bindings(args, template, context, options) do
      {vars, context} = Partial.bindings(args, context, Partial.options(options))
      render_one(vars, template, context, options)
    end

    defp render_one(vars, template, context, options) do
      # MG rendered arguments as the input map. Counter changes remain local.
      inner =
        if context.render_mode == :mg,
          do: %Context{counter_vars: vars},
          else: %Context{vars: vars}

      {row, context} = Partial.render(template, inner, context, options)
      {[row], context}
    end

    defp build_forloop_map(index, length) do
      %{
        "index" => index + 1,
        "index0" => index,
        "rindex" => length - index,
        "rindex0" => length - index - 1,
        "first" => index == 0,
        "last" => length == index + 1,
        "length" => length
      }
    end
  end
end
