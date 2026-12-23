defmodule Solid.RenderPlan do
  @moduledoc false

  # Keep the original parse tree available for strict_variables reporting,
  # custom :scopes, and Liquid-only mixed filter arguments. Prepared entries
  # resolve only syntax and built-in filter arities. Values, custom filter
  # tables, and matcher behavior always come from the current render.
  alias Solid.{AccessLiteral, AccessVariable, Literal, Object, StandardFilter, Text, Variable}
  alias Solid.Matcher.Builtins

  alias Solid.Tags.{
    AssignTag,
    BreakTag,
    CaptureTag,
    CaseTag,
    CommentTag,
    ContinueTag,
    CounterTag,
    CycleTag,
    EchoTag,
    ForTag,
    IfTag,
    IncludeTag,
    InlineCommentTag,
    RawTag,
    RenderTag,
    TablerowTag
  }

  @type t :: [term()]
  @type lookup_mode :: :builtin | :mg_host | :liquid_host | :fast_scopes
  @type filter_table :: nil | {:callback, (String.t(), list() -> term())} | map()
  @type filter_config :: {filter_table(), boolean()}

  # v3 uses full path lists ({:get, [key | keys]} / {:get_virtual, [key | keys]}),
  # compiled compound conditions, flat branch chains, multi-arg/dynamic includes,
  # render tags, external filter calls, and static exit-free branch markers.
  @version 3
  def version, do: @version

  # Use only functions exported by the library. Template input never creates
  # atoms or code, and external captures work with Macro.escape in ~LIQUID.
  # Property filters call match/3 with the current render options, so a
  # bare function capture is only valid when no property was specified.
  @property_filters ~w(compact map sort sort_natural uniq where reject has find find_index)a
  @property_filter_strings Enum.map(@property_filters, &Atom.to_string/1)
  @filters (for {name, arity} <- StandardFilter.__info__(:functions),
                name not in [:apply, :undefined_call_error],
                arity == 1 or name not in @property_filters,
                into: %{} do
              fun = Function.capture(StandardFilter, name, arity)
              {{Atom.to_string(name), arity}, {name, fun}}
            end)

  defguardp ordinary_map(value) when is_map(value) and not is_struct(value)
  defguardp virtual_key(key) when is_binary(key) and key in ["first", "last"]

  @type settings ::
          {keyword(), lookup_mode(), {module(), module()} | :none, filter_config(),
           shared() | boolean() | nil}
          | nil

  @type shared :: %{
          options: keyword(),
          matcher: module(),
          map_matcher: module() | :builtin | :fallback | nil,
          struct: :none | nil,
          builtin?: boolean(),
          grammar: term(),
          parser?: boolean()
        }

  # Both a page and a repeated partial can resolve their render options once.
  def start(template, data, %{options: opts, parser?: parser?} = shared, render_mode) do
    if parser? or is_nil(Map.get(template, :parser)) do
      %{matcher: matcher, map_matcher: map_matcher} = shared
      fc = Map.get(shared, :filter_config, :unset)
      strict? = Map.get(shared, :strict_filters?, false)
      fast? = Map.get(shared, :fast_scopes?, false)
      start(template, data, matcher, map_matcher, opts, render_mode, shared, strict?, fast?, fc)
    else
      start(template, data, opts, render_mode)
    end
  end

  def start(template, data, options, render_mode) do
    options =
      case Map.get(template, :parser) do
        nil -> options
        parser -> Keyword.put_new(options, :parser, parser)
      end

    {matcher, options, strict?, fast?, custom} = render_options(options)

    start(
      template,
      data,
      matcher,
      map_matcher(matcher),
      options,
      render_mode,
      nil,
      strict?,
      fast?,
      {:raw, custom}
    )
  end

  @compile {:inline, render_options: 1, map_matcher: 1}
  # Resolve the caller's options in a single pass, including for nested partials.
  defp render_options([]) do
    case Application.get_env(:solid, :custom_filters) do
      nil -> {Solid.Matcher, [], false, false, nil}
      custom -> {Solid.Matcher, [{:custom_filters, custom}], false, false, custom}
    end
  end

  defp render_options([{:file_system, _}] = opts) do
    case Application.get_env(:solid, :custom_filters) do
      nil -> {Solid.Matcher, opts, false, false, nil}
      custom -> {Solid.Matcher, [{:custom_filters, custom} | opts], false, false, custom}
    end
  end

  defp render_options(opts) do
    {matcher, strict?, fast?, custom} =
      scan_options(opts, Solid.Matcher, false, false, :unset)

    case custom do
      :unset ->
        case Application.get_env(:solid, :custom_filters) do
          nil ->
            {matcher, opts, strict?, fast?, nil}

          app_custom ->
            {matcher, [{:custom_filters, app_custom} | opts], strict?, fast?, app_custom}
        end

      value ->
        {matcher, opts, strict?, fast?, value}
    end
  end

  defp scan_options([], matcher, strict?, fast?, custom),
    do: {matcher, strict?, fast?, custom}

  defp scan_options([{:matcher_module, mod} | rest], _matcher, strict?, fast?, custom),
    do: scan_options(rest, mod, strict?, fast?, custom)

  defp scan_options([{:strict_filters, flag} | rest], matcher, _strict?, fast?, custom),
    do: scan_options(rest, matcher, flag == true, fast?, custom)

  defp scan_options([{:fast_scopes, flag} | rest], matcher, strict?, _fast?, custom),
    do: scan_options(rest, matcher, strict?, flag == true, custom)

  defp scan_options([{:custom_filters, value} | rest], matcher, strict?, fast?, _custom),
    do: scan_options(rest, matcher, strict?, fast?, value)

  defp scan_options([_ | rest], matcher, strict?, fast?, custom),
    do: scan_options(rest, matcher, strict?, fast?, custom)

  defp map_matcher(Solid.Matcher), do: Builtins.map_matcher()
  defp map_matcher(_), do: nil

  @doc false
  def filter_config(opts) do
    custom =
      if is_list(opts) do
        case Keyword.fetch(opts, :custom_filters) do
          {:ok, value} -> value
          :error -> Application.get_env(:solid, :custom_filters)
        end
      else
        opts[:custom_filters] || Application.get_env(:solid, :custom_filters)
      end

    strict? = Keyword.get(opts, :strict_filters, false) == true
    {build_filter_config(custom), strict?}
  end

  defp build_filter_config(nil), do: nil
  defp build_filter_config(StandardFilter), do: nil
  defp build_filter_config(callback) when is_function(callback, 2), do: {:callback, callback}

  defp build_filter_config(mod) when is_atom(mod) do
    cond do
      not Code.ensure_loaded?(mod) ->
        nil

      function_exported?(mod, :__solid_filter_table__, 0) ->
        mod.__solid_filter_table__()

      true ->
        case :code.which(mod) do
          path when is_list(path) and path != [] ->
            md5 = mod.module_info(:md5)
            key = {__MODULE__, :filter_table, mod}

            case :persistent_term.get(key, nil) do
              {^md5, table} ->
                table

              _ ->
                table = build_filter_table(mod)
                :persistent_term.put(key, {md5, table})
                table
            end

          _ ->
            build_filter_table(mod)
        end
    end
  end

  defp build_filter_config(_), do: nil

  defp build_filter_table(mod) do
    exports =
      mod.module_info(:exports)
      |> Enum.reject(fn {name, _} ->
        name in [:__info__, :module_info, :__struct__, :__solid_filter_table__] or
          (mod == Solid.Filter and name == :apply)
      end)

    export_set = MapSet.new(exports)

    Enum.reduce(exports, %{}, fn {name, arity}, acc ->
      name_str = Atom.to_string(name)

      acc =
        if arity >= 1 do
          entry =
            if MapSet.member?(export_set, {name, arity + 1}) do
              {:custom_opts_retry, Function.capture(mod, name, arity + 1),
               Function.capture(mod, name, arity)}
            else
              {:custom, Function.capture(mod, name, arity)}
            end

          acc
          |> Map.put({name, arity}, entry)
          |> Map.put({name_str, arity}, entry)
        else
          acc
        end

      if arity >= 2 and not MapSet.member?(export_set, {name, arity - 1}) do
        liquid_arity = arity - 1
        entry = {:custom_opts, Function.capture(mod, name, arity)}

        acc
        |> Map.put({name, liquid_arity}, entry)
        |> Map.put({name_str, liquid_arity}, entry)
      else
        acc
      end
    end)
  end

  # Partials with the same options and tags have the same grammar and matchers.
  # Work these out for the first one, from the settings of the render it is in.
  def share(options, struct, builtin?) do
    matcher = Keyword.get(options, :matcher_module, Solid.Matcher)

    %{
      options: options,
      matcher: matcher,
      map_matcher: map_matcher(matcher),
      struct: if(struct, do: :none),
      builtin?: builtin?,
      # The grammar of prepared files that need no cache or parser
      grammar:
        if(Keyword.get(options, :cache_module, Solid.Caching.NoCache) == Solid.Caching.NoCache,
          do: Solid.FileSystem.grammar(options),
          else: :none
        ),
      parser?: Keyword.has_key?(options, :parser)
    }
  end

  # Build a single context after choosing whether to use the plan.
  # Keep older templates that predate :tags or :plan on the original tree.
  defp start(
         %{plan: plan} = template,
         data,
         Solid.Matcher,
         map_matcher,
         opts,
         mode,
         shared,
         strict?,
         fast?,
         fc_input
       )
       when is_list(plan) and ordinary_map(data) do
    {entries, state, lookup_mode, builtin?} =
      select(template, Solid.Matcher, data, %{}, %{}, opts, map_matcher, mode, shared, fast?)

    struct_matcher =
      if lookup_mode == :builtin,
        do: :none,
        else: Builtins.struct_matcher(data)

    fc = resolve_fc(fc_input, strict?, opts)

    # Keep non-strict renders lazy (Partial.share/2 builds shared only if a
    # tree-path partial is ever loaded). Call share/3 once for strict_filters
    # renders with partials so existing share/3 trace tests remain intact.
    shared_val =
      cond do
        shared ->
          shared

        strict? and state != nil ->
          opts
          |> Solid.RenderPlan.share(struct_matcher != :none, builtin?)
          |> Map.put(:filter_config, fc)

        true ->
          builtin?
      end

    settings = {opts, lookup_mode, struct_matcher, fc, shared_val}

    {entries,
     %Solid.Context{
       counter_vars: data,
       tags: Map.get(template, :tags) || Solid.Tag.default_tags(),
       map_matcher: map_matcher,
       matcher_options: opts,
       render_mode: mode,
       partials: state,
       settings: settings
     }}
  end

  defp start(template, data, matcher, map_matcher, opts, mode, shared, strict?, fast?, fc_input) do
    tags = Map.get(template, :tags) || Solid.Tag.default_tags()

    context =
      case data do
        %Solid.Context{} ->
          # A caller may have serialized its context before these two existed.
          data |> Map.put_new(:map_matcher, nil) |> Map.put_new(:settings, nil)

        _ ->
          %Solid.Context{counter_vars: data}
      end

    {entries, state, lookup_mode, builtin?, fc} =
      case template do
        %{plan: plan} when is_list(plan) ->
          {entries, state, lookup_mode, builtin?} =
            select(
              template,
              matcher,
              context.counter_vars,
              context.vars,
              context.iteration_vars,
              opts,
              map_matcher,
              mode,
              shared,
              fast?
            )

          {entries, state, lookup_mode, builtin?, resolve_fc(fc_input, strict?, opts)}

        _ ->
          # Defer filter_config on tree-path (plan: nil) renders so hosts like
          # ygg_dropin never build a filter table unless a planned partial runs.
          fc =
            if not strict? and fc_input in [{:raw, nil}, {:raw, StandardFilter}],
              do: {nil, false},
              else: :unset

          {template.parsed_template, nil, nil, known_builtin?(shared, matcher, map_matcher), fc}
      end

    effective_mode =
      lookup_mode ||
        cond do
          mode == :mg -> :mg_host
          true -> :liquid_host
        end

    struct_matcher =
      cond do
        effective_mode == :builtin -> :none
        match?(%{struct: :none}, shared) -> :none
        true -> Builtins.struct_matcher(context.counter_vars)
      end

    shared_val =
      cond do
        shared ->
          shared

        strict? and state != nil ->
          opts
          |> Solid.RenderPlan.share(struct_matcher != :none, builtin?)
          |> Map.put(:filter_config, fc)

        true ->
          builtin?
      end

    settings = {opts, effective_mode, struct_matcher, fc, shared_val}

    {entries,
     %{
       context
       | matcher_module: matcher,
         map_matcher: map_matcher,
         matcher_options: opts,
         tags: tags,
         partials: state,
         settings: settings,
         render_mode: mode
     }}
  end

  @compile {:inline, resolve_fc: 3}
  defp resolve_fc({:raw, nil}, strict?, _opts), do: {nil, strict?}
  defp resolve_fc({:raw, StandardFilter}, strict?, _opts), do: {nil, strict?}
  defp resolve_fc({:raw, custom}, strict?, _opts), do: {build_filter_config(custom), strict?}
  defp resolve_fc(:unset, _strict?, opts), do: filter_config(opts)
  defp resolve_fc(cached_fc, _strict?, _opts), do: cached_fc

  # Check cheap option gates before protocol checks, and never re-run
  # builtin_matchers?/1 when shared.builtin? is already known to be false.
  defp select(
         template,
         matcher,
         data,
         vars,
         iteration_vars,
         opts,
         map_matcher,
         mode,
         shared,
         fast?
       ) do
    tags = Map.get(template, :tags)
    grammar_opts = if tags != nil, do: Keyword.put_new(opts, :tags, tags), else: opts

    case if is_map(data), do: plan_options(grammar_opts, nil), else: :fallback do
      :fallback ->
        {template.parsed_template, nil, nil, known_builtin?(shared, matcher, map_matcher)}

      partials ->
        builtin? =
          case shared do
            %{builtin?: flag} ->
              flag

            _ ->
              matcher == Solid.Matcher and Builtins.builtin_matchers?(map_matcher)
          end

        lookup_mode =
          choose_lookup_mode(matcher, data, vars, iteration_vars, fast?, builtin?, mode)

        {current_plan(template), partials, lookup_mode, builtin?}
    end
  end

  defp known_builtin?(%{builtin?: flag}, _, _), do: flag
  defp known_builtin?(_, Solid.Matcher, map_matcher), do: Builtins.builtin_matchers?(map_matcher)
  defp known_builtin?(_, _, _), do: false

  defp choose_lookup_mode(matcher, data, vars, iteration_vars, fast?, builtin?, mode) do
    cond do
      fast? and ordinary_map(vars) and ordinary_map(iteration_vars) ->
        :fast_scopes

      builtin? and matcher == Solid.Matcher and ordinary_map(data) and ordinary_map(vars) and
          ordinary_map(iteration_vars) ->
        :builtin

      mode == :mg ->
        :mg_host

      true ->
        :liquid_host
    end
  end

  @doc false
  def for_lookup_mode({:inline, entries}, mode) when mode != :builtin, do: {:plan, entries}
  def for_lookup_mode(template, _mode), do: template

  # Templates cached by an earlier version hold a copy of the default tags.
  def default_tags?(tags), do: is_nil(tags) or tags == Solid.Tag.default_tags()

  # Resolve the file system, cache mode, and grammar once per render.
  # Keep :scopes and strict_variables: true on the tree path.
  defp plan_options(opts, acc), do: finalize_options(options(opts, acc), opts)

  defp finalize_options(:fallback, _opts), do: :fallback
  defp finalize_options(nil, _opts), do: nil
  defp finalize_options({:cache, _}, _opts), do: nil

  defp finalize_options({fs, instance, memo}, opts),
    do: {fs, instance, memo, Solid.FileSystem.grammar(opts)}

  defp options([file_system: {fs, instance}], nil), do: {fs, instance, %{}}
  defp options([], partials), do: partials
  defp options([{:scopes, _} | _], _), do: :fallback

  defp options([{:strict_variables, flag} | _], _) when flag not in [nil, false],
    do: :fallback

  defp options([{:cache_module, cache} | rest], nil) when cache != Solid.Caching.NoCache,
    do: options(rest, {:cache, cache})

  defp options([{:cache_module, cache} | rest], {fs, instance, memo})
       when is_map(memo) and cache != Solid.Caching.NoCache,
       do: options(rest, {fs, instance, {cache, nil}})

  defp options([{:file_system, {fs, instance}} | rest], {:cache, cache}),
    do: options(rest, {fs, instance, {cache, nil}})

  defp options([{:file_system, {module, instance}} | rest], nil),
    do: options(rest, {module, instance, %{}})

  defp options([{:cache_module, Solid.Caching.NoCache} | rest], {fs, instance, _}),
    do: options(rest, {fs, instance, %{}})

  defp options([_ | rest], partials), do: options(rest, partials)

  @spec compile(Solid.Parser.parse_tree()) :: t() | nil
  def compile([%Text{}]), do: nil
  def compile([%Object{filters: []}]), do: nil
  def compile(entries), do: body(entries)

  defp current_plan(%{plan_version: @version, plan: plan}), do: plan
  defp current_plan(%{parsed_template: tree}), do: body(tree)

  # Prepared files retain their original tree for strict_variables and custom renders.
  def partial(%{plan: nil, parsed_template: tree}), do: partial_tree(tree)
  def partial(template), do: partial_plan(current_plan(template))

  def prepared(file), do: prepared(file, :default)

  def prepared(
        %{
          parsed:
            {:ok, %{__struct__: Solid.Template, plan_version: @version, plan: plan} = template},
          result: {:ok, %{__struct__: Solid.Template}}
        },
        match_grammar
      )
      when is_list(plan) do
    if match_grammar != :default or
         (is_nil(Map.get(template, :parser)) and default_tags?(Map.get(template, :tags))),
       do: {:ok, partial(template)},
       else: {:ok, template}
  end

  def prepared(
        %{
          parsed:
            {:ok,
             %{
               __struct__: Solid.Template,
               plan_version: @version,
               parsed_template: [%{__struct__: Solid.Text, text: text}]
             }},
          result: {:ok, %{__struct__: Solid.Template}}
        },
        match_grammar
      )
      when match_grammar != :default and is_binary(text),
      do: {:ok, text}

  def prepared(%{parsed: {:ok, %{plan_version: @version}}, result: result}, _match_grammar),
    do: result

  def prepared(%{parsed: {:ok, template}}, _match_grammar), do: {:ok, partial(template)}
  def prepared(%{result: result}, _match_grammar), do: result

  defp partial_tree([%Text{text: text}]), do: text
  defp partial_tree(tree), do: partial_plan(body(tree))

  @on_load :init_pattern
  defp init_pattern do
    key = {__MODULE__, :brace}

    if :persistent_term.get(key, nil) == nil,
      do: :persistent_term.put(key, :binary.compile_pattern("{"))

    :ok
  end

  # Read text and simple output expressions directly into the render plan.
  # Evaluate data and filters only after validating the whole template.
  def parse_partial(text) do
    scan(text, text, :persistent_term.get({__MODULE__, :brace}), [])
  end

  defp scan("", _, _, acc), do: {:ok, {:inline, :lists.reverse(acc)}}

  defp scan(text, source, pattern, acc) do
    case :binary.match(text, pattern) do
      :nomatch when acc == [] ->
        {:ok, text}

      :nomatch ->
        {:ok, {:inline, :lists.reverse(acc, [text])}}

      {pos, 1} ->
        with <<before::binary-size(^pos), "{{", rest::binary>> <- text,
             {:out, value, rest} <- output(rest, source, acc) do
          acc = if pos == 0, do: acc, else: [before | acc]
          scan(rest, source, pattern, [{:out, value} | acc])
        else
          _ -> parse_remainder(source, text, acc)
        end
    end
  end

  # Resume at the start of this text run so a trimming delimiter can
  # remove the preceding whitespace. Completed outputs need no second parse.
  defp parse_remainder(source, rest, acc) do
    case Solid.Parser.parse_remainder(source, rest) do
      {:ok, tree} when acc == [] -> {:ok, partial_tree(tree)}
      {:ok, tree} -> {:ok, partial_plan(:lists.reverse(acc, body(tree)))}
      {:error, errors} -> {:error, Solid.template_error(source, errors)}
    end
  end

  defp partial_plan(plan) do
    if read_only?(plan), do: {:inline, plan}, else: {:plan, plan}
  end

  defp read_only?([]), do: true
  defp read_only?([text | rest]) when is_binary(text), do: read_only?(rest)

  defp read_only?([{op, _} | rest]) when op in [:out, :echo, :echo_text, :emit],
    do: read_only?(rest)

  defp read_only?([{:branch, _, yes, no} | rest]),
    do: read_only?(yes) and read_only?(no) and read_only?(rest)

  defp read_only?([{:branch_chain, clauses, else_body} | rest]),
    do:
      Enum.all?(clauses, fn {_, b} -> read_only?(b) end) and read_only?(else_body) and
        read_only?(rest)

  defp read_only?([{:block, body} | rest]), do: read_only?(body) and read_only?(rest)
  defp read_only?(_), do: false

  # Outputs of consecutive fields on one object can share the validated
  # object name. A different prefix goes through the normal scanner.
  @compile {:inline, output: 3, output: 2, output_end: 3, identifier: 1, get_op: 1}

  defp output(text, source, [{:out, {op, [name, _]}} | _]) when op in [:get, :get_virtual] do
    size = byte_size(name)

    case text do
      <<" ", ^name::binary-size(^size), ".", field::binary>> -> output_field(name, field)
      <<^name::binary-size(^size), ".", field::binary>> -> output_field(name, field)
      _ -> output(text, source)
    end
  end

  defp output(text, source, _), do: output(text, source)

  defp output_field(name, field) do
    size = Solid.Lexer.identifier_size(field)

    case field do
      <<key::binary-size(^size), " }}", tail::binary>> when key != "contains" ->
        {:out, get_op([name, key]), tail}

      <<key::binary-size(^size), "}}", tail::binary>> when key != "contains" ->
        {:out, get_op([name, key]), tail}

      _ ->
        nil
    end
  end

  # Only accept a complete output. Comparisons, other punctuation or
  # whitespace control return to the full grammar before evaluation.
  defp output(" " <> text, source), do: output(text, source)

  defp output(<<c, _::binary>> = text, source) when c in [?', ?"] do
    size = Solid.Lexer.quoted_size(text)

    case text do
      <<_, value::binary-size(^size), _, " ", rest::binary>> -> output_end(rest, source, value)
      <<_, value::binary-size(^size), _, rest::binary>> -> output_end(rest, source, value)
      _ -> nil
    end
  end

  defp output(text, source) do
    with {name, rest} when name not in ["first", "size"] <- identifier(text) do
      case rest do
        "." <> field ->
          with {key, rest} <- identifier(field),
               do: output_end(rest, source, get_op([name, key]))

        rest ->
          unless Variable.literal?(name), do: output_end(rest, source, {:get, [name]})
      end
    end
  end

  defp get_op(path) do
    if virtual_path?(path), do: {:get_virtual, path}, else: {:get, path}
  end

  defp virtual_path?([key | _]) when virtual_key(key), do: true
  defp virtual_path?([_ | rest]), do: virtual_path?(rest)
  defp virtual_path?([]), do: false

  defp output_end("}}" <> tail, _, value), do: {:out, value, tail}
  defp output_end(_, :argument, _), do: nil
  defp output_end("| " <> filter, source, value), do: output_filter(filter, source, value)
  defp output_end("|" <> filter, source, value), do: output_filter(filter, source, value)
  defp output_end(_, _, _), do: nil

  # Limit the prefix that would need to be scanned to locate a failed filter.
  defp output_filter(text, source, _) when byte_size(source) - byte_size(text) > 4096, do: nil

  defp output_filter(text, source, input) do
    filter_call(text, {source, byte_size(source) - byte_size(text)}, input)
  end

  # Match a built-in filter and its delimiter in one pass. This avoids
  # slicing off the name and allocating an intermediate pair of arities.
  for {{name, 1}, op} <- @filters, ending <- ["}}", " }}"] do
    defp filter_call(<<unquote(name <> ending), tail::binary>>, loc, input) do
      {:out, {:call, unquote(Macro.escape(op)), loc, input}, tail}
    end
  end

  for {{name, 2}, op} <- @filters do
    defp filter_call(<<unquote(name <> ":"), arg::binary>>, loc, input) do
      filter_argument(arg, unquote(Macro.escape(op)), loc, input)
    end
  end

  defp filter_call(_, _, _), do: nil

  defp filter_argument(arg, op, loc, input) do
    with {:out, value, tail} <- output(arg, :argument),
         do: {:out, {:call, op, loc, input, value}, tail}
  end

  defp identifier(text) do
    size = Solid.Lexer.identifier_size(text)

    case text do
      <<name::binary-size(^size), " ", rest::binary>> when name != "contains" -> {name, rest}
      <<name::binary-size(^size), rest::binary>> when name != "contains" -> {name, rest}
      _ -> nil
    end
  end

  defp body(entries), do: :lists.map(&entry/1, entries)
  defp entry(%Text{mg_only: true} = text), do: text
  defp entry(%Text{text: text}), do: text
  defp entry(%Object{} = object), do: expression(:out, object, object)

  defp entry(%EchoTag{format: :text, object: object} = tag),
    do: expression(:echo_text, object, tag)

  defp entry(%EchoTag{object: object} = tag), do: expression(:echo, object, tag)

  defp entry(%AssignTag{argument: %Variable{original_name: name}, object: object} = tag),
    do: expression({:set, name}, object, tag)

  defp entry(%CaptureTag{
         argument: %Variable{original_name: name},
         body: [%Text{text: text, mg_only: false}]
       }),
       do: {{:set, name}, text}

  defp entry(%CaptureTag{} = tag), do: %{tag | body: body(tag.body)}

  defp entry(%CommentTag{}), do: {:emit, []}
  defp entry(%InlineCommentTag{}), do: {:emit, []}
  defp entry(%RawTag{} = tag), do: tag

  defp entry(%CounterTag{operation: op, loc: loc, argument: %Variable{original_name: key}})
       when key not in ["first", "size"],
       do: {:counter, op, key, loc}

  defp entry(%CycleTag{name: nil, values: values} = tag) do
    if Enum.all?(values, &match?(%Literal{value: v} when is_binary(v), &1)) do
      {name, cycle} = Solid.Context.prepare_cycle(values)
      {:cycle, name, cycle}
    else
      tag
    end
  end

  defp entry(%CaseTag{} = tag) do
    cases = Enum.map(tag.cases, fn {args, entries} -> {args, body(entries)} end)

    with subject when subject != :unsupported <- argument(tag.argument),
         {choices, default} <- choices(cases, %{}) do
      exit? = Enum.any?(Map.values(choices), &can_exit?/1) or can_exit?(default)

      if exit?,
        do: {:case_exit, subject, choices, default},
        else: {:case, subject, choices, default}
    else
      _ -> %{tag | cases: cases}
    end
  end

  defp entry(%TablerowTag{} = tag), do: %{tag | body: body(tag.body)}

  # Only fold bare literals. Filters and compound conditions must still
  # be evaluated at render time, including their errors.
  defp entry(
         %IfTag{
           condition: %Solid.UnaryCondition{
             argument: %Literal{value: value},
             child_condition: nil,
             argument_filters: []
           }
         } = tag
       )
       when not is_struct(value, Literal.Blank) and not is_struct(value, Literal.Empty) do
    case {Solid.UnaryCondition.eval(value) == (tag.tag_name == :if), tag.elsifs} do
      {true, _} ->
        block(tag.body)

      {false, []} ->
        block(tag.else_body)

      {false, [{condition, entries} | rest]} ->
        entry(%{tag | tag_name: :if, condition: condition, body: entries, elsifs: rest})
    end
  end

  defp entry(%IfTag{elsifs: []} = tag) do
    yes = body(tag.body)
    no = body(tag.else_body)

    case condition(tag.condition) do
      :unsupported ->
        %{tag | body: yes, else_body: no}

      test ->
        test = if tag.tag_name == :if, do: test, else: {:not, test}
        exit? = can_exit?(yes) or can_exit?(no)
        if exit?, do: {:branch_exit, test, yes, no}, else: {:branch, test, yes, no}
    end
  end

  defp entry(%IfTag{} = tag) do
    raw_clauses = [{tag.condition, tag.body} | tag.elsifs]

    compiled =
      Enum.map(Enum.with_index(raw_clauses), fn {{cond_ast, entries}, idx} ->
        case condition(cond_ast) do
          :unsupported ->
            :unsupported

          test ->
            test = if idx == 0 and tag.tag_name == :unless, do: {:not, test}, else: test
            {test, body(entries)}
        end
      end)

    else_body = body(tag.else_body)

    if :unsupported in compiled do
      elsifs = Enum.map(tag.elsifs, fn {cond_ast, entries} -> {cond_ast, body(entries)} end)
      %{tag | body: body(tag.body), elsifs: elsifs, else_body: else_body}
    else
      exit? = Enum.any?(compiled, fn {_, b} -> can_exit?(b) end) or can_exit?(else_body)

      if exit?,
        do: {:branch_chain_exit, compiled, else_body},
        else: {:branch_chain, compiled, else_body}
    end
  end

  defp entry(%IncludeTag{template: %Literal{value: name}, binding: nil} = tag)
       when is_binary(name) do
    case split_include_args(tag.arguments, true) do
      :unsupported -> tag
      {static, dynamic} -> {:include, name, static, dynamic, tag.loc}
    end
  end

  defp entry(%IncludeTag{template: template, binding: nil} = tag) do
    with name_expr when name_expr != :unsupported <- argument(template),
         {static, dynamic} <- split_include_args(tag.arguments, true) do
      {:include_dyn, name_expr, static, dynamic, tag.loc}
    else
      _ -> tag
    end
  end

  defp entry(%RenderTag{template: name, arguments: args} = tag)
       when is_binary(name) and is_map(args) do
    case split_include_args(Map.to_list(args), false) do
      :unsupported -> tag
      {static, dynamic} -> {:render, name, static, dynamic, tag.loc}
    end
  end

  defp entry(%ForTag{} = tag) do
    entries = body(tag.body)
    prepared = %{tag | body: loop_body(entries), else_body: body(tag.else_body)}

    case tag.enumerable do
      %Solid.Range{start: %Literal{value: first}, finish: %Literal{value: last}}
      when is_integer(first) and is_integer(last) and is_binary(tag.variable.identifier) and
             map_size(tag.parameters) == 0 ->
        name = "#{tag.variable.identifier}-#{tag.enumerable}"
        %{prepared | enumerable: {:range, name, first, last}}

      %Solid.Range{start: start_arg, finish: finish_arg} = range
      when is_binary(tag.variable.identifier) ->
        with start_expr when start_expr != :unsupported <- argument(start_arg),
             finish_expr when finish_expr != :unsupported <- argument(finish_arg) do
          name = "#{tag.variable.identifier}-#{range}"
          %{prepared | enumerable: {:variable, name, {:range_expr, start_expr, finish_expr}}}
        else
          _ -> prepared
        end

      %Variable{} = variable when is_binary(tag.variable.identifier) ->
        case argument(variable) do
          :unsupported ->
            prepared

          lookup ->
            name = "#{tag.variable.identifier}-#{variable}"
            %{prepared | enumerable: {:variable, name, lookup}}
        end

      _ ->
        prepared
    end
  end

  defp entry(tag), do: tag

  # Split static literal args from dynamic expressions while preserving
  # left-to-right evaluation order and last-wins semantics for duplicate keys.
  defp split_include_args(args, drop_parent?) do
    case do_split_include_args(args, drop_parent?, %{}, [], MapSet.new()) do
      :unsupported -> :unsupported
      {static, dynamic} -> {static, :lists.reverse(dynamic)}
    end
  end

  defp include_argument(%Literal{value: %Literal.Float{mg: mg, liquid: liq}}),
    do: {:float, mg, liq}

  defp include_argument(arg), do: argument(arg)

  defp do_split_include_args([], _drop_parent?, static, dynamic, _dyn_keys),
    do: {static, dynamic}

  defp do_split_include_args([{key, arg} | rest], drop_parent?, static, dynamic, dyn_keys) do
    case include_argument(arg) do
      :unsupported ->
        :unsupported

      expr when not is_tuple(expr) ->
        cond do
          drop_parent? and key == "parent" ->
            do_split_include_args(rest, drop_parent?, static, dynamic, dyn_keys)

          MapSet.member?(dyn_keys, key) ->
            do_split_include_args(rest, drop_parent?, static, [{key, expr} | dynamic], dyn_keys)

          true ->
            do_split_include_args(
              rest,
              drop_parent?,
              Map.put(static, key, expr),
              dynamic,
              dyn_keys
            )
        end

      expr ->
        do_split_include_args(
          rest,
          drop_parent?,
          static,
          [{key, expr} | dynamic],
          MapSet.put(dyn_keys, key)
        )
    end
  end

  # Both modes can select unique string cases in one map lookup. Leave
  # duplicate keys and numeric comparisons to the tag's mode-specific rules.
  defp choices([], choices), do: {choices, []}
  defp choices([{:else, body}], choices), do: {choices, body}
  defp choices([{[], _} | rest], choices), do: choices(rest, choices)

  defp choices([{[%Literal{value: key} | tail], body} | rest], choices)
       when is_binary(key) and not is_map_key(choices, key) do
    choices([{tail, body} | rest], Map.put(choices, key, body))
  end

  defp choices(_, _), do: :unsupported

  # A literal-only loop has the same output on every iteration. An
  # unconditional exit contributes an empty list and ends the current row.
  defp loop_body(entries) do
    case static_row(entries, []) do
      :dynamic -> if simple_loop?(entries), do: {:items, entries}, else: entries
      static -> static
    end
  end

  defp static_row([], acc), do: {:repeat, :lists.reverse(acc)}
  defp static_row([text | rest], acc) when is_binary(text), do: static_row(rest, [text | acc])
  defp static_row([{:emit, out} | rest], acc), do: static_row(rest, [out | acc])
  defp static_row([%BreakTag{} | _], acc), do: {:once, :lists.reverse([[] | acc])}
  defp static_row([%ContinueTag{} | _], acc), do: {:continue, :lists.reverse([[] | acc])}
  defp static_row(_, _), do: :dynamic

  defp block(entries) do
    compiled = body(entries)
    if can_exit?(compiled), do: {:block_exit, compiled}, else: {:block, compiled}
  end

  defp can_exit?(list) when is_list(list), do: Enum.any?(list, &can_exit?/1)
  defp can_exit?(text) when is_binary(text), do: false
  defp can_exit?({:emit, _}), do: false
  defp can_exit?({op, _}) when op in [:out, :echo, :echo_text], do: false
  defp can_exit?({{:set, _}, _}), do: false
  defp can_exit?({:counter, _, _, _}), do: false
  defp can_exit?({:cycle, _, _}), do: false
  defp can_exit?({:include, _, _, _, _}), do: false
  defp can_exit?({:include_dyn, _, _, _, _}), do: false
  defp can_exit?({:render, _, _, _, _}), do: false
  defp can_exit?({:block, body}), do: can_exit?(body)
  defp can_exit?({:branch, _, yes, no}), do: can_exit?(yes) or can_exit?(no)

  defp can_exit?({:branch_chain, clauses, else_body}),
    do: Enum.any?(clauses, fn {_, b} -> can_exit?(b) end) or can_exit?(else_body)

  defp can_exit?({:case, _, choices, default}),
    do: Enum.any?(Map.values(choices), &can_exit?/1) or can_exit?(default)

  defp can_exit?(%Object{}), do: false
  defp can_exit?(%AssignTag{}), do: false
  defp can_exit?(%CommentTag{}), do: false
  defp can_exit?(%InlineCommentTag{}), do: false
  defp can_exit?(%RawTag{}), do: false
  defp can_exit?(%Text{}), do: false
  defp can_exit?(%ForTag{}), do: false
  defp can_exit?(%IncludeTag{}), do: false
  defp can_exit?(%RenderTag{}), do: false
  defp can_exit?(%CounterTag{}), do: false
  defp can_exit?(%CycleTag{}), do: false
  defp can_exit?(%EchoTag{}), do: false
  defp can_exit?(_), do: true

  # A fully prepared body with no reference to forloop can run without
  # constructing a metadata map for each row. Unknown entries need the full
  # iteration scope, including the loop variable and forloop metadata.
  defp simple_loop?(list) when is_list(list), do: Enum.all?(list, &simple_loop?/1)
  defp simple_loop?({:emit, _}), do: true
  defp simple_loop?({:block, entries}), do: simple_loop?(entries)
  defp simple_loop?({:get, [key | _]}), do: key != "forloop"
  defp simple_loop?({:get_virtual, [key | _]}), do: key != "forloop"
  defp simple_loop?({:index, key, index}), do: key != "forloop" and simple_loop?(index)
  defp simple_loop?({:range_expr, a, b}), do: simple_loop?(a) and simple_loop?(b)
  defp simple_loop?({:not, cond_expr}), do: simple_loop?(cond_expr)

  defp simple_loop?({op, l, r}) when op in [:and, :or, :and_rtl, :or_rtl],
    do: simple_loop?(l) and simple_loop?(r)

  defp simple_loop?({:branch, test, yes, no}),
    do: simple_loop?(test) and simple_loop?(yes) and simple_loop?(no)

  defp simple_loop?({:branch_chain, clauses, else_body}),
    do:
      Enum.all?(clauses, fn {c, b} -> simple_loop?(c) and simple_loop?(b) end) and
        simple_loop?(else_body)

  defp simple_loop?({:case, subject, choices, default}),
    do:
      simple_loop?(subject) and Enum.all?(Map.values(choices), &simple_loop?/1) and
        simple_loop?(default)

  defp simple_loop?({:compare, left, _, right, _}), do: simple_loop?(left) and simple_loop?(right)
  defp simple_loop?({:call, _, _, input}), do: simple_loop?(input)
  defp simple_loop?({:call, _, _, input, arg}), do: simple_loop?(input) and simple_loop?(arg)

  defp simple_loop?({:call, _, _, input, a, b}),
    do: simple_loop?(input) and simple_loop?(a) and simple_loop?(b)

  defp simple_loop?({:call_ext, _, _, input}), do: simple_loop?(input)
  defp simple_loop?({:call_ext, _, _, input, a}), do: simple_loop?(input) and simple_loop?(a)

  defp simple_loop?({:call_ext, _, _, input, a, b}),
    do: simple_loop?(input) and simple_loop?(a) and simple_loop?(b)

  defp simple_loop?({:call_ext_args, _, _, input, args, _}),
    do: simple_loop?(input) and simple_loop?(args)

  defp simple_loop?({:call_ext_named, _, _, input, pos, named, _}),
    do:
      simple_loop?(input) and simple_loop?(pos) and
        Enum.all?(named, fn {_, v} -> simple_loop?(v) end)

  defp simple_loop?({:render, _, _, dynamic_pairs, _}),
    do: Enum.all?(dynamic_pairs, fn {_, v} -> simple_loop?(v) end)

  defp simple_loop?({op, expr}) when op in [:out, :echo, :echo_text, :truthy],
    do: simple_loop?(expr)

  defp simple_loop?({{:set, _}, expr}), do: simple_loop?(expr)
  defp simple_loop?({:float, _, _}), do: true
  defp simple_loop?(%Literal.Blank{}), do: true
  defp simple_loop?(%Literal.Empty{}), do: true
  defp simple_loop?(term), do: is_binary(term) or is_number(term) or is_atom(term)

  defp condition(cond_ast) do
    with left when left != :unsupported <- single_condition(cond_ast) do
      case cond_ast.child_condition do
        nil ->
          left

        {op, child} when op in [:and, :or] ->
          case condition(child) do
            :unsupported ->
              :unsupported

            right ->
              if cond_has_filter?(left) or cond_has_filter?(right) do
                rtl_op = if op == :and, do: :and_rtl, else: :or_rtl
                {rtl_op, left, right}
              else
                {op, left, right}
              end
          end

        _ ->
          :unsupported
      end
    end
  end

  defp cond_has_filter?({op, _, _}) when op in [:and_rtl, :or_rtl], do: true

  defp cond_has_filter?({op, l, r}) when op in [:and, :or],
    do: cond_has_filter?(l) or cond_has_filter?(r)

  defp cond_has_filter?({:truthy, expr}), do: expr_has_call?(expr)
  defp cond_has_filter?({:compare, l, _, r, _}), do: expr_has_call?(l) or expr_has_call?(r)
  defp cond_has_filter?({:not, c}), do: cond_has_filter?(c)
  defp cond_has_filter?(_), do: false

  defp expr_has_call?(expr) when is_tuple(expr),
    do: elem(expr, 0) in [:call, :call_ext, :call_ext_args, :call_ext_named]

  defp expr_has_call?(_), do: false

  defp single_condition(%Solid.UnaryCondition{argument: arg, argument_filters: arg_filters}) do
    base =
      case arg_filters do
        [] -> argument(arg)
        _ -> filters(arg_filters, argument(arg))
      end

    case base do
      :unsupported -> :unsupported
      value -> {:truthy, value}
    end
  end

  defp single_condition(%Solid.BinaryCondition{} = condition) do
    left_base =
      case condition.left_argument_filters do
        [] -> operand(condition.left_argument)
        lf -> filters(lf, argument(condition.left_argument))
      end

    right_base =
      case condition.right_argument_filters do
        [] -> operand(condition.right_argument)
        rf -> filters(rf, argument(condition.right_argument))
      end

    if left_base != :unsupported and right_base != :unsupported do
      {:compare, left_base, condition.operator, right_base, condition.loc}
    else
      :unsupported
    end
  end

  defp single_condition(_), do: :unsupported

  defp expression(instruction, object, fallback) do
    case filters(object.filters, argument(object.argument)) do
      :unsupported -> fallback
      value -> {instruction, value}
    end
  end

  # Keep mode-dependent literals on the tree. Empty is safe to inline
  # only when used as a comparison operand.
  defp operand(%Literal{value: %Literal.Empty{} = value}), do: value
  defp operand(arg), do: argument(arg)

  defp argument(%Literal{value: %Literal.Float{}}), do: :unsupported
  defp argument(%Literal{value: %Literal.Empty{}}), do: :unsupported
  defp argument(%Literal{value: %Literal.Blank{}}), do: :unsupported
  defp argument(%Literal{value: value}), do: value

  defp argument(%Variable{identifier: name, accesses: accesses}) when is_binary(name) do
    case accesses do
      [%AccessVariable{variable: index}] ->
        case argument(index) do
          :unsupported -> :unsupported
          index -> {:index, name, index}
        end

      _ ->
        case literal_path(accesses) do
          :unsupported -> :unsupported
          keys -> get_op([name | keys])
        end
    end
  end

  defp argument(_), do: :unsupported

  defp literal_path([]), do: []

  defp literal_path([%AccessLiteral{value: value} | tail]) do
    with keys when is_list(keys) <- literal_path(tail), do: [value | keys]
  end

  defp literal_path(_), do: :unsupported

  defp filters(_, :unsupported), do: :unsupported
  defp filters([], input), do: input

  defp filters(
         [%{function: name, loc: loc, positional_arguments: args, named_arguments: named} | rest],
         input
       )
       when map_size(named) == 0 do
    arguments = Enum.map(args, &argument/1)

    if :unsupported in arguments do
      :unsupported
    else
      call =
        case Map.fetch(@filters, {name, length(arguments) + 1}) do
          {:ok, fun} ->
            case arguments do
              [] -> {:call, fun, loc, input}
              [arg] -> {:call, fun, loc, input, arg}
              [a, b] -> {:call, fun, loc, input, a, b}
              _ -> {:call_ext_args, name, loc, input, arguments, nil}
            end

          :error ->
            rest_info =
              if name in @property_filter_strings and arguments != [], do: rest, else: nil

            case arguments do
              [] ->
                {:call_ext, name, loc, input}

              [arg] when is_nil(rest_info) ->
                {:call_ext, name, loc, input, arg}

              [a, b] when is_nil(rest_info) ->
                {:call_ext, name, loc, input, a, b}

              _ ->
                {:call_ext_args, name, loc, input, arguments, rest_info}
            end
        end

      filters(rest, call)
    end
  end

  # Keep mixed positional + named arguments on the AST fallback because MG
  # treats them as Liquid-only syntax (with blank literal and map printing rules).
  defp filters(
         [%{function: name, loc: loc, positional_arguments: [], named_arguments: named} | rest],
         input
       )
       when map_size(named) > 0 do
    named_pairs =
      Enum.map(named, fn {k, v} -> {k, argument(v)} end)

    if Enum.any?(named_pairs, fn {_, v} -> v == :unsupported end) do
      :unsupported
    else
      rest_info = if name in @property_filter_strings, do: rest, else: nil
      filters(rest, {:call_ext_named, name, loc, input, [], named_pairs, rest_info})
    end
  end

  defp filters(_, _), do: :unsupported
end
