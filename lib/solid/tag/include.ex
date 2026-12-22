defmodule Solid.Tag.Include do
  @moduledoc """
  Legacy Liquid partials with access to caller data, assigns and loop variables.
  Prefer the isolated `render` tag for new templates.
  """
  import NimbleParsec
  alias Solid.Parser.{Argument, BaseTag, Literal}
  alias Solid.Context

  @behaviour Solid.Tag

  space = Literal.whitespace(min: 0)
  gap = Literal.whitespace(min: 1)
  separator = choice([space |> string(",") |> concat(space), gap])
  named = ignore(separator) |> concat(Argument.named_arguments())

  binding =
    ignore(separator)
    |> choice([string("with"), string("for")])
    |> ignore(gap)
    |> concat(Argument.argument())
    |> optional(
      ignore(gap)
      |> ignore(string("as"))
      |> ignore(space)
      |> concat(Argument.argument_name())
      |> lookahead_not(string(":"))
    )
    |> tag(:binding)

  ordinary =
    ignore(choice([gap, lookahead(ascii_char([?', ?"]))]))
    |> tag(Argument.argument(), :template)
    |> choice([binding |> optional(named), optional(named) |> optional(binding)])
    |> ignore(BaseTag.closing_tag())

  # MG allowed adjacent names and arguments, but only supported a field
  # with an explicit alias after named arguments. Keep that grammar separate
  # so a misspelled tag cannot acquire the newer "for" or bare "with" forms.
  compact =
    ignore(space)
    |> tag(Argument.argument(), :template)
    |> optional(
      optional(ignore(string(",")))
      |> ignore(space)
      |> concat(Argument.named_arguments())
    )
    |> optional(ignore(space) |> concat(Argument.with_parameter()) |> map(:with_binding))
    |> ignore(BaseTag.closing_tag())

  defcombinator(
    :include,
    ignore(BaseTag.opening_tag())
    |> ignore(string("include"))
    |> choice([ordinary, compact])
  )

  defp with_binding({:with_parameter, pair}), do: {:binding, ["with" | pair]}

  @impl true
  def spec(_parser), do: parsec({__MODULE__, :include})

  @impl true
  def render([{:template, template} | args], context, opts) do
    {:ok, name, context} = Solid.Argument.get(template, context, opts)

    if is_binary(name) do
      partial(name, args, context, opts)
    else
      error = ArgumentError.exception("Illegal template name in tag 'include'")
      {[], Context.put_errors(context, error)}
    end
  end

  defp partial(name, args, context, opts) do
    {vars, context} =
      Solid.Argument.bindings(Keyword.get(args, :named_arguments, []), context, opts)

    {rows, context} = rows(args[:binding], name, vars, context, opts)
    {text, context} = Solid.Tags.IncludeTag.render_partial(name, rows, nil, context, opts)
    {[text: text], context}
  end

  defp rows(nil, _, vars, context, _), do: {vars, context}

  defp rows([kind, arg | names], name, vars, context, opts) do
    {:ok, value, context} = Solid.Partial.binding(List.first(names) && kind, [arg], context, opts)
    key = List.first(names) || Path.basename(name)

    if kind == "for" and is_list(value) do
      {{value, key, vars}, context}
    else
      {Map.put(vars, key, value), context}
    end
  end
end
