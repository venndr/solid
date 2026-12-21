# The old release needed an application tag. Only loaded by a benchmark
# worker whose Solid version lacks the built-in include.
defmodule Bench.LegacyInclude do
  import NimbleParsec
  alias Solid.Parser.{Argument, BaseTag, Literal}

  @behaviour Solid.Tag

  @impl true
  def spec(_parser) do
    space = Literal.whitespace(min: 0)

    ignore(BaseTag.opening_tag())
    |> ignore(string("include"))
    |> ignore(space)
    |> tag(Argument.argument(), :template)
    |> tag(
      optional(
        optional(ignore(string(",")))
        |> ignore(space)
        |> concat(Argument.named_arguments())
      ),
      :arguments
    )
    |> tag(optional(concat(ignore(space), Argument.with_parameter())), :with_parameter)
    |> ignore(space)
    |> ignore(BaseTag.closing_tag())
  end

  @impl true
  def render([template: name, arguments: args, with_parameter: binding], context, opts) do
    {:ok, name, context} = Solid.Argument.get(name, context, opts)
    cache = Keyword.get(opts, :cache_module, Solid.Caching.NoCache)

    {:ok, vars, context} =
      Keyword.get(args, :named_arguments, [])
      |> Keyword.merge(Enum.reverse(Keyword.get(binding, :with_parameter, [])))
      |> Solid.Argument.parse_named_arguments(context, opts)

    vars =
      vars
      |> Enum.concat()
      |> Map.new()
      |> then(&Map.merge(context.counter_vars, &1))
      |> Map.merge(context.vars)
      |> Map.merge(context.iteration_vars)
      |> Map.put("parent", context.counter_vars)

    {fs, instance} = opts[:file_system]
    source = fs.read_template_file(name, instance)
    key = :crypto.hash(:md5, source) |> Base.encode16(case: :lower)

    page =
      case cache.get(key) do
        {:ok, page} ->
          page

        {:error, :not_found} ->
          page = Solid.parse!(source, opts)
          cache.put(key, page)
          page
      end

    {[text: Solid.render!(page, vars, opts)], context}
  end
end

defmodule Bench.LegacyParser do
  use Solid.Parser.Base, custom_tags: [Bench.LegacyInclude]
end
