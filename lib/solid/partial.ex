defmodule Solid.Partial do
  @moduledoc false

  alias Solid.{Argument, Context, RenderPlan, Renderer}
  alias Solid.FileSystem.Prepared

  @typep cache_state :: map() | {module(), {binary(), binary()} | nil}
  @type state :: {module(), term(), cache_state()} | map() | nil

  # Bound retained sources when a dynamic file system returns new content
  # on each iteration. Nothing in this map outlives the render.
  @max_partials 32

  # Always ask the file system, including for repeated or dynamic names.
  def load(name, loc, context, options, mode \\ :reuse)

  def load(name, loc, %{partials: {module, instance, memo}} = context, options, mode) do
    case Solid.FileSystem.read(module, name, instance) do
      {:ok, file} when is_tuple(memo) ->
        source = if is_struct(file, Prepared), do: file.source, else: file
        cached(source, context, options)

      {:ok, %Prepared{grammar: nil} = file} ->
        loaded(RenderPlan.prepared(file), context, options)

      {:ok, file} ->
        source = if is_struct(file, Prepared), do: file.source, else: file

        cond do
          mode == :once ->
            loaded(RenderPlan.parse_partial(source), context, options)

          is_map_key(memo, source) ->
            {:ok, :erlang.map_get(source, memo), context, options}

          true ->
            result = RenderPlan.parse_partial(source)
            context = remember(result, source, context)
            loaded(result, context, options)
        end

      {:error, error} ->
        missing(error, loc, context)
    end
  end

  def load(name, loc, context, options, _) do
    options = Keyword.put(options, :tags, context.tags)

    case load(name, context, options) do
      {{:error, %Solid.TemplateError{}} = error, context} -> loaded(error, context, options)
      {{:error, error}, context} -> missing(error, loc, context)
      {result, context} -> loaded(result, context, options)
    end
  end

  # MG tag implementations can request a complete template rather than
  # the optimized instructions used by the built-in renderer.
  @doc false
  def init(opts) do
    if opts[:file_system] && !Keyword.has_key?(opts, :cache_module), do: %{}
  end

  @doc false
  def load(name, context, options) do
    {file_system, instance} = options[:file_system] || {Solid.BlankFileSystem, nil}

    case Solid.FileSystem.read(file_system, name, instance) do
      {:ok, file} ->
        cache = Keyword.get(options, :cache_module, Solid.Caching.NoCache)

        with true <- is_binary(file) and reusable?(context),
             false <- Keyword.has_key?(options, :cache_module),
             key when not is_nil(key) <- memo_key(file, options) do
          fetch_legacy(file, key, context, options)
        else
          _ -> {fetch(file, cache, options), context}
        end

      {:error, _} = error ->
        {error, context}
    end
  end

  # When a custom matcher needs the original tree, start the same bounded
  # memo lazily inside MG loops. Every iteration still reads the file.
  defp reusable?(%{partials: nil, render_mode: :mg, iteration_vars: vars}), do: map_size(vars) > 0
  defp reusable?(%{partials: memo}), do: is_map(memo)

  # Solid.Parser.Base extensions only parse tags. A source containing just
  # text and output expressions uses Solid's own grammar throughout. Never
  # skip an application's parse/1 callback or custom tag code.
  defp memo_key(source, options) do
    case Solid.FileSystem.grammar(options) do
      nil ->
        source

      parser when is_atom(parser) and parser != Solid.Parser.Legacy ->
        if :binary.match(source, "{%") == :nomatch and
             Code.ensure_loaded?(parser) and function_exported?(parser, :__solid_excluded__, 0),
           do: {parser, source}

      _ ->
        nil
    end
  end

  defp fetch_legacy(source, key, %{partials: memo} = context, opts) do
    case memo do
      %{^key => template} ->
        {{:ok, template}, context}

      _ ->
        case Solid.parse(source, opts) do
          {:ok, template} = result ->
            {result, %{context | partials: memoize(memo || %{}, key, template)}}

          error ->
            {error, context}
        end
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

  defp for_render({:ok, %Solid.Template{plan: plan, tags: _} = template} = result)
       when is_list(plan) do
    if template.tags == Solid.Tag.default_tags(),
      do: {:ok, RenderPlan.partial(template)},
      else: result
  end

  defp for_render(result), do: result

  defp remember({:ok, template}, source, %{partials: {module, instance, memo}} = context) do
    %{context | partials: {module, instance, memoize(memo, source, template)}}
  end

  defp remember({:error, _}, _, context), do: context

  defp memoize(memo, source, template) do
    memo = if map_size(memo) < @max_partials, do: memo, else: %{}
    Map.put(memo, source, template)
  end

  @compile {:inline, loaded: 3}
  defp loaded({:ok, template}, context, options), do: {:ok, template, context, options}
  defp loaded({:error, error}, context, _), do: {:error, [], Context.put_errors(context, error)}

  defp missing(error, loc, context) do
    error = if Map.has_key?(error, :loc), do: %{error | loc: loc}, else: error
    {:error, "This liquid context does not allow includes.", Context.put_errors(context, error)}
  end

  # Strict mode and custom matchers can still use the original parse tree.
  # A different grammar or a custom cache must receive the original source.
  defp fetch(%Prepared{} = file, cache, options) do
    if cache == Solid.Caching.NoCache and Map.has_key?(file, :parsed) and
         file.grammar == Solid.FileSystem.grammar(options) do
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
      case Solid.FileSystem.grammar(options) do
        nil -> source
        Solid.Parser.Legacy -> source
        grammar -> :erlang.term_to_binary({grammar, source})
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

  # In MG, the source of a "with ... as" binding was parsed as a field.
  # Even a bare number looked up a string key rather than supplying a number.
  def binding(kind, %Solid.Literal{value: number}, %{render_mode: :mg} = context, opts)
      when kind in [:with, "with"] and is_number(number),
      do: binding(kind, [value: number], context, opts)

  def binding(kind, [value: number], %{render_mode: :mg} = context, opts)
      when kind in [:with, "with"] and is_number(number) do
    fields = String.split(to_string(number), ".")
    Argument.get([field: fields], context, opts)
  end

  def binding(_, source, context, opts), do: Argument.get(source, context, [], opts)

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

  def render(text, _, context, _) when is_binary(text),
    do: {[Renderer.text(text, context.render_mode)], context}

  def render({:inline, entries}, inner, context, options) do
    {text, inner} =
      Renderer.render(
        entries,
        %{inner | matcher_options: options, render_mode: context.render_mode},
        options
      )

    {text, Context.put_errors(context, inner.errors)}
  end

  # In a prepared render, the parent already checked the matcher and filter
  # options. Start an isolated scope and return only errors and parsed sources.
  def render({:plan, entries}, inner, %{partials: partials} = context, options) do
    inner = if is_struct(inner, Context), do: inner, else: %Context{counter_vars: inner}

    {text, inner} =
      Renderer.render(
        entries,
        %{
          inner
          | partials: partials,
            matcher_options: options,
            render_mode: context.render_mode
        },
        options
      )

    finish(text, inner, context)
  catch
    {exp, text, inner} when exp in [:break_exp, :continue_exp] ->
      finish(text, inner, context)
  end

  def render(template, inner, context, options) do
    case Solid.render_template(template, inner, options, context.render_mode) do
      {:ok, text, []} -> {text, context}
      {:ok, text, errors} -> {text, Context.put_errors(context, Enum.reverse(errors))}
      {:error, errors, text} -> {text, Context.put_errors(context, Enum.reverse(errors))}
    end
  end

  defp finish(text, inner, context) do
    {text, Context.put_errors(%{context | partials: inner.partials}, inner.errors)}
  end
end
