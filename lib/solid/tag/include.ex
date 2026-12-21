defmodule Solid.Tag.Include do
  @moduledoc """
  Legacy Liquid partials with access to caller data, assigns and loop variables.
  Prefer the isolated `render` tag for new templates.
  """
  import NimbleParsec
  alias Solid.Parser.{Argument, BaseTag, Literal}
  alias Solid.{Context, Partial}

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
      |> ignore(gap)
      |> concat(Argument.argument_name())
    )
    |> tag(:binding)

  defcombinator(
    :include,
    ignore(BaseTag.opening_tag())
    |> ignore(string("include"))
    |> ignore(choice([gap, lookahead(ascii_char([?', ?"]))]))
    |> tag(Argument.argument(), :template)
    |> choice([binding |> optional(named), optional(named) |> optional(binding)])
    |> ignore(BaseTag.closing_tag())
  )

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

    {binding, context} = binding(args[:binding], name, context, opts)

    case Partial.load(name, context, opts) do
      {{:ok, template}, context} ->
        {text, context} = rows(binding, vars, template, context, opts)
        {[text: text], context}

      {{:error, error}, context} ->
        {[], Context.put_errors(context, error)}
    end
  end

  defp binding(nil, _, context, _), do: {nil, context}

  defp binding([kind, arg | names], name, context, opts) do
    {:ok, value, context} = Solid.Argument.get([arg], context, opts)
    key = List.first(names) || Path.basename(name)
    {{kind, key, value}, context}
  end

  defp rows(nil, vars, template, context, opts),
    do: Partial.render(template, scope(vars, context), context, opts)

  defp rows({"for", key, items}, vars, template, context, opts) when is_list(items) do
    base = scope(vars, context)

    shadowed =
      key == "parent" or is_map_key(context.vars, key) or is_map_key(context.iteration_vars, key)

    Enum.map_reduce(items, context, fn item, context ->
      values = if shadowed, do: base, else: Map.put(base, key, item)
      Partial.render(template, values, context, opts)
    end)
  end

  defp rows({_, key, value}, vars, template, context, opts),
    do: rows(nil, Map.put(vars, key, value), template, context, opts)

  defp scope(args, context) do
    context.counter_vars
    |> Map.merge(args)
    |> Map.merge(context.vars)
    |> Map.merge(context.iteration_vars)
    |> Map.put("parent", context.counter_vars)
  end
end
