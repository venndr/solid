defmodule Solid.MGFrame do
  @behaviour Solid.Tag
  import NimbleParsec
  alias Solid.Parser.{Argument, BaseTag}

  @impl true
  def spec(parser) do
    ignore(BaseTag.opening_tag())
    |> ignore(string("frame "))
    |> tag(Argument.argument(), :title)
    |> ignore(BaseTag.closing_tag())
    |> tag(parsec({parser, :liquid_entry}), :body)
    |> ignore(BaseTag.opening_tag())
    |> ignore(string("endframe"))
    |> ignore(BaseTag.closing_tag())
  end

  @impl true
  def render([title: title, body: body], context, opts) do
    {:ok, title, context} = Solid.Argument.get(title, context, opts)
    {text, context} = Solid.render(body, context, opts)
    {[text: [title, "[", text, "]"]], context}
  end
end

defmodule Solid.MGInclude do
  @behaviour Solid.Tag

  @impl true
  def spec(_parser), do: Solid.Tag.basic("include")

  @impl true
  def render([arguments: [value: name]], _context, opts), do: opts[:prefix] <> name
end

defmodule Solid.MGParser do
  use Solid.Parser.Base,
    custom_tags: [Solid.MGFrame, Solid.MGInclude],
    excluded_tags: [Solid.Tag.Raw]
end

defmodule Solid.MGRestrictedParser do
  use Solid.Parser.Base, excluded_tags: [Solid.Tag.Render, Solid.Tag.Include]
end
