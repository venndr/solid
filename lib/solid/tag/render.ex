defmodule Solid.Tag.Render do
  import NimbleParsec
  alias Solid.Parser.{BaseTag, Argument, Literal}

  @behaviour Solid.Tag

  @impl true
  def spec(_parser) do
    space = Literal.whitespace(min: 0)

    ignore(BaseTag.opening_tag())
    |> ignore(string("render"))
    |> ignore(space)
    |> tag(Argument.argument(), :template)
    |> tag(
      optional(
        ignore(string(","))
        |> ignore(space)
        |> concat(Argument.named_arguments())
      ),
      :arguments
    )
    |> tag(
      optional(
        ignore(space)
        |> concat(Argument.with_parameter())
      ),
      :with_parameter
    )
    |> ignore(space)
    |> ignore(BaseTag.closing_tag())
  end

  @impl true
  def render(
        [template: template_binding, arguments: argument_binding, with_parameter: with_binding],
        context,
        options
      ) do
    {:ok, template, context} = Solid.Argument.get(template_binding, context, options)
    args = Keyword.get(argument_binding, :named_arguments, [])
    binding = Keyword.get(with_binding, :with_parameter, [])
    args = if binding == [], do: args, else: Keyword.merge(args, Enum.reverse(binding))
    {vars, context} = Solid.Argument.bindings(args, context, options)

    case Solid.Partial.load(template, context, options) do
      {{:ok, template}, context} ->
        {text, context} = Solid.Partial.render(template, vars, context, options)
        {[text: text], context}

      {{:error, error}, context} ->
        {[], Solid.Context.put_errors(context, error)}
    end
  end
end
