defmodule Solid.Partial do
  @moduledoc false

  alias Solid.{Argument, Context, RenderPlan, Renderer}
  alias Solid.FileSystem.Prepared

  @typep cache_state :: map() | {module(), {binary(), binary()} | nil}
  @type state ::
          {module(), term(), cache_state(), term()}
          | {module(), term(), cache_state()}
          | map()
          | nil

  # Bound retained sources when a dynamic file system returns new content
  # on each iteration. Nothing in this map outlives the render.
  @max_partials 32

  # Always ask the file system (except direct Solid.Bundle lookup), including
  # for repeated or dynamic names.
  def load(name, loc, context, options, mode \\ :reuse)

  # Direct bundle fast path: skip Solid.FileSystem.read completely for matching grammar.
  def load(
        name,
        loc,
        %{
          partials:
            {Solid.Bundle,
             %{__struct__: Solid.Bundle, name_to_index: n2i, by_index: by_index, grammar: grammar} =
               bundle, memo, grammar}
        } = context,
        options,
        _mode
      )
      when not is_tuple(memo) do
    case n2i do
      %{^name => idx} ->
        file = elem(by_index, idx)
        loaded(RenderPlan.prepared(file, grammar), context, options)

      _ ->
        case Solid.FileSystem.read(Solid.Bundle, name, bundle) do
          {:ok, %Prepared{grammar: ^grammar} = file} ->
            loaded(RenderPlan.prepared(file, grammar), context, options)

          {:ok, file} ->
            source = if is_struct(file, Prepared), do: file.source, else: file
            load_source(source, grammar, context, options, :reuse)

          {:error, error} ->
            missing(error, loc, context)
        end
    end
  end

  def load(name, loc, %{partials: {module, instance, memo, grammar}} = context, options, mode) do
    case Solid.FileSystem.read(module, name, instance) do
      {:ok, file} when is_tuple(memo) ->
        source = if is_struct(file, Prepared), do: file.source, else: file
        cached(source, grammar, context, options)

      {:ok, %Prepared{grammar: ^grammar} = file} ->
        loaded(RenderPlan.prepared(file, grammar), context, options)

      {:ok, file} ->
        source = if is_struct(file, Prepared), do: file.source, else: file
        load_source(source, grammar, context, options, mode)

      {:error, error} ->
        missing(error, loc, context)
    end
  end

  # Support legacy 3-tuple partials state if passed by an external caller.
  def load(name, loc, %{partials: {module, instance, memo}} = context, options, mode) do
    grammar = Solid.FileSystem.grammar(options)
    load(name, loc, %{context | partials: {module, instance, memo, grammar}}, options, mode)
  end

  def load(name, loc, context, options, _) do
    {shared, context} = share(context, options)

    parse_opts =
      if shared,
        do: Map.get(shared, :parse_options, shared.options),
        else: Keyword.put(options, :tags, context.tags)

    case fetch_template(name, context, parse_opts, shared) do
      # Plain text needs no scope, only the maps a scope would be made from
      {{:ok, %Solid.Template{parsed_template: [%Solid.Text{text: text}]}},
       %{counter_vars: %{}, vars: %{}, iteration_vars: %{}} = context}
      when is_binary(text) and text != "" ->
        {:ok, text, context, options}

      {{:ok, template}, context} ->
        {:ok, template, context, shared || options}

      {{:error, %Solid.TemplateError{}} = error, context} ->
        loaded(error, context, options)

      {{:error, error}, context} ->
        missing(error, loc, context)
    end
  end

  defp load_source(source, nil, context, options, mode) do
    {_, _, memo, _} = context.partials

    cond do
      mode == :once ->
        loaded(RenderPlan.parse_partial(source), context, options)

      is_map_key(memo, source) ->
        case context.settings do
          {_, :builtin, _, {_, _}, _} ->
            {:ok, :erlang.map_get(source, memo), context, options}

          _ ->
            loaded({:ok, :erlang.map_get(source, memo)}, context, options)
        end

      true ->
        result = RenderPlan.parse_partial(source)
        context = remember(result, source, context)
        loaded(result, context, options)
    end
  end

  defp load_source(source, grammar, context, options, mode) do
    {_, _, memo, _} = context.partials
    key = source_memo_key(source, grammar)

    parse_opts =
      if is_nil(Keyword.get(options, :tags)) and context.tags != Solid.Tag.default_tags(),
        do: Keyword.put(options, :tags, context.tags),
        else: options

    cond do
      mode == :once or is_nil(key) ->
        loaded(parse_for_render(source, parse_opts), context, options)

      is_map_key(memo, key) ->
        case context.settings do
          {_, :builtin, _, {_, _}, _} ->
            {:ok, :erlang.map_get(key, memo), context, options}

          _ ->
            loaded({:ok, :erlang.map_get(key, memo)}, context, options)
        end

      true ->
        result = parse_for_render(source, parse_opts)
        context = remember(result, key, context)
        loaded(result, context, options)
    end
  end

  defp parse_for_render(source, options) do
    case Solid.parse(source, options) do
      {:ok, %Solid.Template{} = template} ->
        if is_nil(template.parser) and RenderPlan.default_tags?(template.tags),
          do: {:ok, RenderPlan.partial(template)},
          else: {:ok, template}

      error ->
        error
    end
  end

  # Only memoize raw sources when the grammar is safe to reuse without re-running
  # standalone NimbleParsec custom parsers (matching memo_key/2 semantics).
  defp source_memo_key(source, grammar) when is_tuple(grammar), do: source

  defp source_memo_key(source, parser) when is_atom(parser) and parser != Solid.Parser.Legacy do
    if :binary.match(source, "{%") == :nomatch and
         Code.ensure_loaded?(parser) and function_exported?(parser, :__solid_excluded__, 0),
       do: {parser, source}
  end

  defp source_memo_key(_, _), do: nil

  # The list of options in a result of load/5, to look up arguments with
  def options(%{options: options}), do: options
  def options(options), do: options

  # A context made by the caller has no settings, and a tag may pass on other
  # options than it got. Each partial then works everything out for itself.
  defp share(%{settings: {own, _mode, struct, fc, shared}, tags: tags} = context, options) do
    cond do
      not :erts_debug.same(own, options) ->
        {nil, context}

      match?(%{tags: ^tags}, shared) ->
        {shared, context}

      true ->
        parse_options = Keyword.put(options, :tags, tags)

        shared =
          parse_options
          |> RenderPlan.share(struct != :none, shared == true)
          |> Map.merge(%{
            options: options,
            parse_options: parse_options,
            tags: tags,
            filter_config: fc
          })

        {shared, put_shared(context, shared)}
    end
  end

  defp share(context, _), do: {nil, context}

  defp put_shared(%{settings: {own, mode, struct, fc, _}} = context, shared),
    do: %{context | settings: {own, mode, struct, fc, shared}}

  # MG tag implementations can request a complete template rather than
  # the optimized instructions used by the built-in renderer.
  @doc false
  def init(opts) do
    if opts[:file_system] && !Keyword.has_key?(opts, :cache_module), do: %{}
  end

  @doc false
  def load(name, context, options), do: fetch_template(name, context, options, nil)

  defp fetch_template(name, context, options, shared) do
    {file_system, instance} = options[:file_system] || {Solid.BlankFileSystem, nil}

    case Solid.FileSystem.read(file_system, name, instance) do
      {:ok, %Prepared{grammar: grammar, parsed: parsed}} when grammar == shared.grammar ->
        {parsed, context}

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
  defp cached(
         source,
         grammar,
         %{partials: {fs, instance, {cache, last}, grammar}} = context,
         options
       ) do
    {key, context} =
      case last do
        {^source, key} ->
          {key, context}

        _ ->
          key_input =
            case grammar do
              nil -> source
              Solid.Parser.Legacy -> source
              _ -> :erlang.term_to_binary({grammar, source})
            end

          key = cache_key(key_input)
          {key, %{context | partials: {fs, instance, {cache, {source, key}}, grammar}}}
      end

    parse_opts =
      if !Keyword.has_key?(options, :tags) and context.tags != Solid.Tag.default_tags(),
        do: Keyword.put(options, :tags, context.tags),
        else: options

    case for_render(fetch_key(source, key, cache, parse_opts)) do
      {:ok, %Solid.Template{} = template} ->
        {:ok, template, context, Keyword.delete(options, :tags)}

      result ->
        loaded(result, context, options)
    end
  end

  # The outer render already checked scopes, filters and matcher. Reuse
  # the selected plan after the adapter has done its lookup. A cache can
  # return a custom template, which still needs full option selection.
  defp for_render({:ok, %Solid.Template{parsed_template: [%Solid.Text{text: text}]}})
       when is_binary(text),
       do: {:ok, text}

  defp for_render({:ok, %Solid.Template{plan: plan} = template} = result)
       when is_list(plan) do
    if is_nil(Map.get(template, :parser)) and RenderPlan.default_tags?(template.tags),
      do: {:ok, RenderPlan.partial(template)},
      else: result
  end

  defp for_render(result), do: result

  defp remember(
         {:ok, template},
         key,
         %{partials: {module, instance, memo, grammar}} = context
       ) do
    %{context | partials: {module, instance, memoize(memo, key, template), grammar}}
  end

  defp remember({:error, _}, _, context), do: context

  defp memoize(memo, source, template) do
    memo = if map_size(memo) < @max_partials, do: memo, else: %{}
    Map.put(memo, source, template)
  end

  @compile {:inline, loaded: 3}
  defp loaded({:ok, template}, context, options) do
    {mode, context} =
      case context.settings do
        {own, lookup_mode, struct, :unset, shared} ->
          fc = RenderPlan.filter_config(options)
          {lookup_mode, %{context | settings: {own, lookup_mode, struct, fc, shared}}}

        {_, lookup_mode, _, _, _} ->
          {lookup_mode, context}

        _ ->
          {:mg_host, context}
      end

    {:ok, RenderPlan.for_lookup_mode(template, mode), context, options}
  end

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

  # An include starts from its parent scope, which saves a copy of the map
  # for adding it last. The last argument of a name wins.
  def bindings(args, context, options, base \\ %{})
  def bindings([], context, _options, base), do: {base, context}
  def bindings(args, context, _options, base) when args == %{}, do: {base, context}

  # From four arguments on, building the map in one step is cheaper than a copy
  # of it for each argument.
  def bindings([_, _, _, _ | _] = args, context, options, base),
    do: collect(args, context, options, Map.to_list(base), [])

  def bindings([{key, arg} | rest], context, options, base) do
    {:ok, value, context} = Argument.get(arg, context, [], options)
    bindings(rest, context, options, Map.put(base, key, value))
  end

  def bindings(arguments, context, options, base) do
    Enum.reduce(arguments, {base, context}, fn {key, arg}, {vars, context} ->
      {:ok, value, context} = Argument.get(arg, context, [], options)
      {Map.put(vars, key, value), context}
    end)
  end

  defp collect([], context, _, base, acc),
    do: {:maps.from_list(:lists.reverse(acc, base)), context}

  defp collect([{key, arg} | rest], context, options, base, acc) do
    {:ok, value, context} = Argument.get(arg, context, [], options)
    collect(rest, context, options, base, [{key, value} | acc])
  end

  def render("", _, context, _), do: {[], context}

  def render(text, _, context, _) when is_binary(text),
    do: {[Renderer.text(text, context.render_mode)], context}

  def render({:inline, entries}, inner, context, options) do
    inner =
      %{
        inner
        | partials: context.partials,
          matcher_options: options,
          render_mode: context.render_mode,
          matcher_module: context.matcher_module,
          map_matcher: context.map_matcher,
          tags: context.tags,
          settings: context.settings
      }

    {text, inner} = Renderer.render(entries, inner, options)
    finish(text, inner, context)
  end

  # Inherit the parent's resolved matchers, tags, partials, and settings so
  # nested partials do not re-run protocol checks or drop context.settings.
  def render({:plan, entries}, inner, context, options) do
    inner =
      if is_struct(inner, Context) do
        %{
          inner
          | partials: context.partials,
            matcher_options: options,
            render_mode: context.render_mode,
            matcher_module: context.matcher_module,
            map_matcher: context.map_matcher,
            tags: context.tags,
            settings: context.settings
        }
      else
        %Context{
          counter_vars: inner,
          partials: context.partials,
          matcher_options: options,
          render_mode: context.render_mode,
          matcher_module: context.matcher_module,
          map_matcher: context.map_matcher,
          tags: context.tags,
          settings: context.settings
        }
      end

    {text, inner} = Renderer.render(entries, inner, options)
    finish(text, inner, context)
  catch
    {exp, text, inner} when exp in [:break_exp, :continue_exp] ->
      finish(text, inner, context)
  end

  # Thread partials memo across nested tree-path includes when the template's
  # grammar matches the caller's partials state.
  def render(%Solid.Template{} = template, inner, context, options) do
    {entries, inner_ctx} = RenderPlan.start(template, inner, options, context.render_mode)

    same_grammar? =
      case context.partials do
        {_, _, _, grammar} ->
          inner_grammar =
            case inner_ctx.partials do
              {_, _, _, g} -> g
              _ -> Solid.FileSystem.grammar(inner_ctx.matcher_options)
            end

          grammar == inner_grammar and is_nil(Map.get(template, :parser)) and
            inner_ctx.tags == context.tags

        _ ->
          false
      end

    inner_ctx =
      if same_grammar?,
        do: %{inner_ctx | partials: context.partials},
        else: inner_ctx

    {text, inner_ctx} = Renderer.render_root(entries, inner_ctx, inner_ctx.matcher_options)

    if same_grammar? do
      finish(text, inner_ctx, context)
    else
      {text, Context.put_errors(context, inner_ctx.errors)}
    end
  end

  defp finish(text, %{partials: partials} = inner, %{partials: partials} = context),
    do: {text, Context.put_errors(context, inner.errors)}

  defp finish(text, inner, context) do
    {text, Context.put_errors(%{context | partials: inner.partials}, inner.errors)}
  end
end
