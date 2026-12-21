defmodule Solid.Partial do
  @moduledoc false

  alias Solid.{Argument, Context, RenderPlan, Renderer}
  alias Solid.FileSystem.Prepared

  @typep cache_state :: map() | {module(), {binary(), binary()} | nil}
  @type state :: {module(), term(), cache_state()} | nil

  # Bound retained sources when a dynamic file system returns new content
  # on each iteration. Nothing in this map outlives the render.
  @max_partials 32

  # Always ask the file system, including for repeated or dynamic names.
  def load(name, loc, %{partials: {module, instance, memo}} = context, options) do
    case module.read_template_file(name, instance) do
      {:ok, file} when is_tuple(memo) ->
        source = if is_struct(file, Prepared), do: file.source, else: file
        cached(source, context, options)

      {:ok, %Prepared{result: result}} ->
        loaded(result, context, options)

      {:ok, source} when is_map_key(memo, source) ->
        {:ok, :erlang.map_get(source, memo), context, options}

      {:ok, source} ->
        result = compile_for_render(source)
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

  # Cache adapters still see every request. Keep the last content key to
  # avoid hashing identical sources on successive calls in a loop.
  defp cached(source, %{partials: {fs, instance, {cache, last}}} = context, options) do
    {key, context} =
      case last do
        {^source, key} ->
          {key, context}

        _ ->
          key = cache_key(source)
          {key, %{context | partials: {fs, instance, {cache, {source, key}}}}}
      end

    case for_render(fetch_key(source, key, cache, [])) do
      {:ok, %Solid.Template{} = template} ->
        {:ok, template, context, Keyword.put(options, :tags, context.tags)}

      result ->
        loaded(result, context, options)
    end
  end

  # The outer render already checked scopes, filters and matcher. Reuse
  # the selected plan after the adapter has done its lookup. A cache can
  # return a custom template, which still needs full option selection.
  defp for_render({:ok, %Solid.Template{parsed_template: [%Solid.Text{text: text}]}}),
    do: {:ok, text}

  defp for_render({:ok, %Solid.Template{plan: plan} = template} = result)
       when is_list(plan) do
    if template.tags == Solid.Tag.default_tags(),
      do: {:ok, RenderPlan.partial(template)},
      else: result
  end

  defp for_render(result), do: result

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

  defp compile_for_render(source) do
    case Solid.Parser.parse_partial(source, &RenderPlan.output/1) do
      {:ok, prefix, tree} -> {:ok, RenderPlan.partial(prefix, tree)}
      {:error, errors} -> {:error, Solid.template_error(source, errors)}
    end
  end

  # Strict mode and custom matchers can still use the original parse tree.
  # A different grammar or a custom cache must receive the original source.
  defp fetch(%Prepared{} = file, cache, options) do
    if cache == Solid.Caching.NoCache and default_grammar?(options) do
      file.parsed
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

    fetch_key(source, cache_key(key_input), cache, options)
  end

  defp cache_key(input), do: :crypto.hash(:md5, input) |> Base.encode16(case: :lower)

  defp fetch_key(source, key, cache, options) do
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

  def render({:inline, entries}, inner, context, options) do
    {text, inner} = Renderer.render(entries, inner, options)
    {text, Context.put_errors(context, inner.errors)}
  end

  # In a prepared render, the parent already checked the matcher and filter
  # options. Start an isolated scope and return only errors and parsed sources.
  def render({:plan, entries}, inner, %{partials: partials} = context, options) do
    inner = if is_struct(inner, Context), do: inner, else: %Context{counter_vars: inner}
    {text, inner} = Renderer.render(entries, %{inner | partials: partials}, options)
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
