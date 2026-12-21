defmodule Solid.Partial do
  @moduledoc false

  alias Solid.{Caching.NoCache, Context, FileSystem.Prepared, Renderer, Template}

  # Bound memory even for a dynamic file system returning unique sources.
  @max_sources 32

  def init(opts) do
    if opts[:file_system] do
      case Keyword.fetch(opts, :cache_module) do
        :error -> %{}
        {:ok, NoCache} -> nil
        {:ok, _cache} -> :external
      end
    end
  end

  def load(name, context, opts) do
    {fs, instance} = opts[:file_system] || {Solid.BlankFileSystem, nil}
    parser = Keyword.get(opts, :parser, Solid.Parser)
    cache = Keyword.get(opts, :cache_module, :default)

    # Read on every invocation, even after a hit. Reusing the name alone
    # would serve stale content from stateful or request-scoped file systems.
    case fs.read_template_file(name, instance) do
      %Prepared{parser: ^parser, result: result} when cache in [:default, NoCache] ->
        {result, context}

      %Prepared{source: source} ->
        fetch(source, parser, cache, context, opts)

      source ->
        fetch(source, parser, cache, context, opts)
    end
  end

  # User parsers may perform work of their own. They opt in to reuse with
  # prepared files or a cache adapter, just as on the previous release.
  defp fetch(source, Solid.Parser, :default, %{partials: memo} = context, opts)
       when is_map(memo) do
    case memo do
      %{^source => template} ->
        {{:ok, template}, context}

      _ ->
        case parse(source, opts) do
          {:ok, template} = result ->
            memo = if map_size(memo) < @max_sources, do: memo, else: %{}
            {result, %{context | partials: Map.put(memo, source, template)}}

          error ->
            {error, context}
        end
    end
  end

  defp fetch(source, _, cache, context, opts) when cache in [:default, NoCache],
    do: {Solid.parse(source, opts), context}

  defp fetch(source, parser, cache, context, opts) do
    {key, context} = cache_key(source, parser, context)

    case cache.get(key) do
      {:ok, _} = result ->
        {result, context}

      {:error, :not_found} ->
        result = Solid.parse(source, opts)
        with {:ok, template} <- result, do: cache.put(key, template)
        {result, context}
    end
  end

  defp parse(source, opts) do
    case Solid.Parser.Output.parse(source) do
      {:ok, tree} -> {:ok, Template.new(tree)}
      :fallback -> Solid.parse(source, opts)
    end
  end

  # Only the key can be reused. Cache adapters may return a different
  # template for each lookup, even for consecutive identical sources.
  defp cache_key(source, parser, %{partials: {source, parser, key}} = context), do: {key, context}

  defp cache_key(source, parser, context) do
    input = if parser == Solid.Parser, do: source, else: :erlang.term_to_binary({parser, source})
    key = :crypto.hash(:md5, input) |> Base.encode16(case: :lower)

    if context.partials == :external or is_tuple(context.partials),
      do: {key, %{context | partials: {source, parser, key}}},
      else: {key, context}
  end

  def render(%Template{parsed_template: [text: text]}, _, context, _), do: {[text], context}

  def render(template, values, context, opts) do
    inner = %Context{
      counter_vars: values,
      matcher_module: Keyword.get(opts, :matcher_module, Solid.Matcher),
      partials: context.partials
    }

    {text, inner} = Renderer.template(template, inner, opts)
    {text, Context.put_errors(%{context | partials: inner.partials}, inner.errors)}
  end
end
