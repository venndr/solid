defmodule Solid.Tag do
  alias Solid.{Lexer, ParserContext, Renderable, Tags}
  alias Solid.Parser.Loc

  @callback parse(
              tag_name :: binary,
              Loc.t(),
              ParserContext.t()
            ) ::
              {:ok, Renderable.t(), ParserContext.t()}
              | {:error, reason :: binary, Lexer.loc()}
              | {:error, reason :: binary, rest :: binary, Lexer.loc()}

  @callback spec(module()) :: NimbleParsec.t()
  @callback render(list(), Solid.Context.t(), keyword()) ::
              {list(Solid.Template.rendered_data()), Solid.Context.t()} | String.t() | list()

  @optional_callbacks parse: 3, spec: 1, render: 3

  def default_tags do
    %{
      "#" => Tags.InlineCommentTag,
      "assign" => Tags.AssignTag,
      "break" => Tags.BreakTag,
      "capture" => Tags.CaptureTag,
      "case" => Tags.CaseTag,
      "comment" => Tags.CommentTag,
      "continue" => Tags.ContinueTag,
      "cycle" => Tags.CycleTag,
      "decrement" => Tags.CounterTag,
      "doc" => Tags.DocTag,
      "echo" => Tags.EchoTag,
      "for" => Tags.ForTag,
      "if" => Tags.IfTag,
      "include" => Tags.IncludeTag,
      "ifchanged" => Tags.IfchangedTag,
      "increment" => Tags.CounterTag,
      "raw" => Tags.RawTag,
      "render" => Tags.RenderTag,
      "unless" => Tags.IfTag,
      "tablerow" => Tags.TablerowTag
    }
  end

  @spec parse(tag_name :: binary, Loc.t(), ParserContext.t()) ::
          {:ok, Renderable.t(), ParserContext.t()}
          | {:error, reason :: binary, Lexer.loc()}
          | {:error, reason :: binary, rest :: binary, Lexer.loc()}
  def parse(tag_name, loc, context) do
    module = (context.tags || default_tags())[tag_name]

    if module && !excluded?(tag_name, context) do
      module.parse(tag_name, loc, context)
    else
      {:error, "Unexpected tag '#{tag_name}'", %{line: loc.line, column: loc.column}}
    end
  end

  @doc false
  def enabled?(name, module, context) do
    (context.tags || default_tags())[name] == module and !excluded?(name, context)
  end

  defp excluded?(name, context) do
    parser = context.opts[:parser]

    parser && function_exported?(parser, :__solid_excluded__, 0) &&
      name in parser.__solid_excluded__()
  end

  alias Solid.Context

  @doc """
  Basic custom tag spec that accepts optional arguments
  """
  @spec basic(String.t()) :: NimbleParsec.t()
  def basic(name) do
    import NimbleParsec
    space = Solid.Parser.Literal.whitespace(min: 0)

    ignore(Solid.Parser.BaseTag.opening_tag())
    |> ignore(string(name))
    |> ignore(space)
    |> tag(optional(Solid.Parser.Argument.arguments()), :arguments)
    |> ignore(Solid.Parser.BaseTag.closing_tag())
  end

  @doc """
  Evaluate a tag and return the condition that succeeded or nil
  """
  @spec eval(any, Context.t(), keyword()) :: {iolist | nil, Context.t()}
  def eval(tag, context, options) do
    case do_eval(tag, context, options) do
      {text, context} -> {text, context}
      text when is_binary(text) -> {[text: text], context}
      text -> {text, context}
    end
  end

  defp do_eval([], _context, _options), do: nil

  defp do_eval([{tag_module, tag_data}], context, options) do
    tag_module.render(tag_data, context, options)
  end
end
