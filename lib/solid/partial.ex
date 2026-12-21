defmodule Solid.Partial do
  @moduledoc false

  alias Solid.{Argument, Context, RenderPlan, Renderer}
  alias Solid.FileSystem.Prepared

  # Bound retained sources when a dynamic file system returns new content
  # on each iteration. Nothing in this map outlives the render.
  @max_partials 32

  # Always ask the file system, including for repeated or dynamic names.
  def load(name, loc, %{partials: {module, instance, memo}} = context, options) do
    case module.read_template_file(name, instance) do
      {:ok, %Prepared{result: result}} ->
        loaded(result, context, options)

      {:ok, source} when is_map_key(memo, source) ->
        {:ok, :erlang.map_get(source, memo), context, options}

      {:ok, source} ->
        result = compile(source)
        context = remember(result, source, context)
        loaded(result, context, options)

      {:error, error} ->
        missing(error, loc, context)
    end
  end

  def load(name, loc, context, options) do
    {file_system, instance} = options[:file_system] || {Solid.BlankFileSystem, nil}
    options = Keyword.put(options, :tags, context.tags)

    case file_system.read_template_file(name, instance) do
      {:ok, file} ->
        cache = Keyword.get(options, :cache_module, Solid.Caching.NoCache)
        loaded(fetch(file, cache, options), context, options)

      {:error, error} ->
        missing(error, loc, context)
    end
  end

  defp remember({:ok, template}, source, %{partials: {module, instance, memo}} = context) do
    memo = if map_size(memo) < @max_partials, do: memo, else: %{}
    %{context | partials: {module, instance, Map.put(memo, source, template)}}
  end

  defp remember({:error, _}, _, context), do: context

  @compile {:inline, loaded: 3}
  defp loaded({:ok, template}, context, options), do: {:ok, template, context, options}
  defp loaded({:error, error}, context, _), do: {:error, [], Context.put_errors(context, error)}

  defp missing(error, loc, context) do
    error = if Map.has_key?(error, :loc), do: %{error | loc: loc}, else: error
    {:error, "This liquid context does not allow includes.", Context.put_errors(context, error)}
  end

  def compile("{" <> _ = source), do: parse(source)

  def compile(source) do
    if :binary.match(source, "{") == :nomatch, do: {:ok, source}, else: parse(source)
  end

  defp parse(source) do
    with {:ok, template} <- Solid.parse(source), do: {:ok, RenderPlan.partial(template)}
  end

  # Strict mode and custom matchers can still use the original parse tree.
  # A different grammar or a custom cache must receive the original source.
  defp fetch(%Prepared{} = file, cache, options) do
    if cache == Solid.Caching.NoCache and default_grammar?(options) do
      case file.result do
        {:ok, {:inline, template}} -> {:ok, template}
        result -> result
      end
    else
      fetch(file.source, cache, options)
    end
  end

  defp fetch(source, Solid.Caching.NoCache, options), do: Solid.parse(source, options)

  defp fetch(source, cache, options) do
    # Keep the existing key for default parsing. A partial compiled with custom
    # tags or conditional filters must not bypass a different caller's policy.
    key_input =
      if default_grammar?(options) do
        source
      else
        :erlang.term_to_binary({source, options[:tags], options[:filters_in_conditional_tags]})
      end

    key = :crypto.hash(:md5, key_input) |> Base.encode16(case: :lower)

    case cache.get(key) do
      {:ok, template} ->
        {:ok, template}

      {:error, :not_found} ->
        with {:ok, template} <- Solid.parse(source, options) do
          cache.put(key, template)
          {:ok, template}
        end
    end
  end

  defp default_grammar?(options),
    do: options[:tags] == Solid.Tag.default_tags() and !options[:filters_in_conditional_tags]

  def bindings([], context, _options), do: {%{}, context}
  def bindings(args, context, _options) when args == %{}, do: {%{}, context}

  def bindings([{key, arg}], context, options) do
    {:ok, value, context} = Argument.get(arg, context, [], options)
    {%{key => value}, context}
  end

  def bindings(arguments, context, options) do
    Enum.reduce(arguments, {%{}, context}, fn {key, arg}, {vars, context} ->
      {:ok, value, context} = Argument.get(arg, context, [], options)
      {Map.put(vars, key, value), context}
    end)
  end

  def render("", _, context, _), do: {[], context}
  def render(text, _, context, _) when is_binary(text), do: {[text], context}

  def render({:inline, template}, inner, context, options) do
    {text, inner} = Renderer.render(template.plan, inner, options)
    {text, Context.put_errors(context, inner.errors)}
  end

  # In a prepared render, the parent already checked the matcher and filter
  # options. Start an isolated scope and return only errors and parsed sources.
  def render(template, inner, %{partials: partials} = context, options) when is_tuple(partials) do
    inner = if is_struct(inner, Context), do: inner, else: %Context{counter_vars: inner}
    {text, inner} = Renderer.render(template.plan, %{inner | partials: partials}, options)
    finish(text, inner, context)
  catch
    {exp, text, inner} when exp in [:break_exp, :continue_exp] ->
      finish(text, inner, context)
  end

  def render(template, inner, context, options) do
    case Solid.render(template, inner, options) do
      {:ok, text, []} -> {text, context}
      {:ok, text, errors} -> {text, Context.put_errors(context, Enum.reverse(errors))}
      {:error, errors, text} -> {text, Context.put_errors(context, Enum.reverse(errors))}
    end
  end

  defp finish(text, inner, context) do
    {text, Context.put_errors(%{context | partials: inner.partials}, inner.errors)}
  end
end
