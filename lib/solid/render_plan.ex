defmodule Solid.RenderPlan do
  @moduledoc false

  # Keep the original parse tree available for custom matchers, strict error
  # reporting and filter overrides. Prepared entries resolve only syntax and
  # built-in filter arities. Their values always come from the current render.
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
    TablerowTag
  }

  @type t :: [term()]

  # Older plans did not retain the filter name for every arity or distinguish
  # a static continue from a completed row. Rebuild them from the cached tree.
  @version 2
  def version, do: @version

  # Use only functions exported by the library. Template input never creates
  # atoms or code, and external captures work with Macro.escape in ~LIQUID.
  # Property filters call match/3 with the current render options, so a
  # bare function capture is only valid when no property was specified.
  @property_filters ~w(compact map sort sort_natural uniq where reject has find find_index)a
  @filters (for {name, arity} <- StandardFilter.__info__(:functions),
                name not in [:apply, :undefined_call_error],
                arity == 1 or name not in @property_filters,
                into: %{} do
              fun = Function.capture(StandardFilter, name, arity)
              {{Atom.to_string(name), arity}, {name, fun}}
            end)

  @names Map.new(StandardFilter.__info__(:functions), fn {name, _} -> {name, true} end)

  defguardp ordinary_map(value) when is_map(value) and not is_struct(value)

  # What a render can reuse while its tags pass on the very same options: how to
  # look up variables (nil for the general search) and what its partials share.
  # Before the first partial, true means that all matchers are the bundled ones.
  @type settings :: {keyword(), :none | {module(), module()} | nil, shared() | boolean()} | nil
  @type shared :: %{
          options: keyword(),
          matcher: module(),
          map_matcher: module() | nil,
          struct: :none | nil,
          builtin?: boolean(),
          grammar: term(),
          parser?: boolean()
        }

  # Both a page and a repeated partial can resolve their render options once.
  def start(template, data, %{options: opts, parser?: parser?} = shared, render_mode) do
    if parser? or is_nil(Map.get(template, :parser)) do
      %{matcher: matcher, map_matcher: map_matcher} = shared
      start(template, data, matcher, map_matcher, opts, render_mode, shared)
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

    {matcher, options} = render_options(options)
    start(template, data, matcher, map_matcher(matcher), options, render_mode, nil)
  end

  @compile {:inline, render_options: 1, default_filters: 1, map_matcher: 1, settings: 5}
  # Resolve the caller's options once, including for any nested partials.
  defp render_options([]), do: {Solid.Matcher, default_filters([])}
  defp render_options([{:file_system, _}] = opts), do: {Solid.Matcher, default_filters(opts)}

  defp render_options(opts) do
    matcher = Keyword.get(opts, :matcher_module, Solid.Matcher)
    {matcher, if(Keyword.has_key?(opts, :custom_filters), do: opts, else: default_filters(opts))}
  end

  defp default_filters(opts) do
    case Application.get_env(:solid, :custom_filters) do
      nil -> opts
      custom -> [{:custom_filters, custom} | opts]
    end
  end

  defp map_matcher(Solid.Matcher), do: Builtins.map_matcher()
  defp map_matcher(_), do: nil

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
         %{plan: plan, tags: tags} = template,
         data,
         Solid.Matcher,
         map_matcher,
         opts,
         mode,
         shared
       )
       when is_list(plan) and ordinary_map(data) do
    {entries, state, builtin?} = select(template, opts, map_matcher, shared)

    {entries,
     %Solid.Context{
       counter_vars: data,
       tags: tags || Solid.Tag.default_tags(),
       map_matcher: map_matcher,
       matcher_options: opts,
       render_mode: mode,
       partials: state,
       # A plan with a file system loads its partials without these
       settings: if(!state, do: settings(data, map_matcher, opts, mode, shared || builtin?))
     }}
  end

  defp start(template, data, matcher, map_matcher, opts, mode, shared) do
    tags = Map.get(template, :tags) || Solid.Tag.default_tags()

    context =
      case data do
        %Solid.Context{} ->
          # A caller may have serialized its context before these two existed.
          data = data |> Map.put_new(:map_matcher, nil) |> Map.put_new(:settings, nil)

          %{
            data
            | matcher_module: matcher,
              map_matcher: map_matcher,
              matcher_options: opts,
              tags: tags,
              partials: nil,
              settings: settings(data.counter_vars, map_matcher, opts, mode, shared || false),
              render_mode: mode
          }

        _ ->
          %Solid.Context{
            counter_vars: data,
            render_mode: mode,
            matcher_module: matcher,
            map_matcher: map_matcher,
            matcher_options: opts,
            settings: settings(data, map_matcher, opts, mode, shared || false),
            tags: tags
          }
      end

    case template do
      %{plan: plan, tags: _}
      when is_list(plan) and matcher == Solid.Matcher and
             ordinary_map(context.counter_vars) and ordinary_map(context.vars) and
             ordinary_map(context.iteration_vars) ->
        {entries, state, _} = select(template, opts, map_matcher, shared)
        {entries, %{context | partials: state}}

      _ ->
        {template.parsed_template, context}
    end
  end

  defp settings(_, _, opts, _, %{struct: struct} = shared), do: {opts, struct, shared}

  defp settings(data, map_matcher, opts, mode, builtin?) do
    struct =
      if mode == :mg and map_matcher not in [nil, :fallback] and
           Solid.Argument.default_search?(opts),
         do: Builtins.struct_matcher(data)

    {opts, struct, builtin?}
  end

  defp select(template, opts, map_matcher, shared) do
    with true <- default_tags?(template.tags),
         true <- (shared && shared.builtin?) || Builtins.builtin_matchers?(map_matcher),
         partials when partials != :fallback <- options(opts, nil) do
      {current_plan(template), partials, true}
    else
      _ -> {template.parsed_template, nil, false}
    end
  end

  # Templates cached by an earlier version hold a copy of the default tags.
  def default_tags?(tags), do: is_nil(tags) or tags == Solid.Tag.default_tags()

  # Resolve the file system and cache once per render. Explicit NoCache
  # and non-default parser settings use the regular partial loader.
  defp options([file_system: {fs, instance}], nil), do: {fs, instance, %{}}
  defp options([], {:cache, _}), do: nil
  defp options([], :external), do: nil
  defp options([], partials), do: partials
  defp options([{:scopes, _} | _], _), do: :fallback
  defp options([{:parser, _} | rest], _), do: options(rest, :external)
  defp options([{:mg_syntax, flag} | rest], _) when flag != true, do: options(rest, :external)

  defp options([{:custom_filters, filters} | rest], partials) do
    if standard_filters?(filters), do: options(rest, partials), else: :fallback
  end

  defp options([{mode, flag} | _], _)
       when mode in [:strict_variables, :strict_filters] and flag not in [nil, false],
       do: :fallback

  defp options([{:filters_in_conditional_tags, true} | rest], partials),
    do: options(rest, partials)

  defp options([{:cache_module, cache} | rest], nil) when cache != Solid.Caching.NoCache,
    do: options(rest, {:cache, cache})

  defp options([{:cache_module, cache} | rest], {fs, instance, memo})
       when is_map(memo) and cache != Solid.Caching.NoCache,
       do: options(rest, {fs, instance, {cache, nil}})

  defp options([{:file_system, {fs, instance}} | rest], {:cache, cache}),
    do: options(rest, {fs, instance, {cache, nil}})

  defp options([{:file_system, {module, instance}} | rest], nil),
    do: options(rest, {module, instance, %{}})

  defp options([{key, _} | rest], _)
       when key in [:cache_module, :file_system, :filters_in_conditional_tags],
       do: options(rest, :external)

  defp options([_ | rest], partials), do: options(rest, partials)

  defp standard_filters?(StandardFilter), do: true

  # A module exporting a built-in name, even with a different arity, can
  # override it. Leave callbacks and unloaded modules to normal dispatch.
  defp standard_filters?(module) when is_atom(module) do
    function_exported?(module, :__info__, 1) and
      not Enum.any?(module.__info__(:functions), fn {name, _} -> is_map_key(@names, name) end)
  end

  defp standard_filters?(_), do: false

  @spec compile(Solid.Parser.parse_tree()) :: t() | nil
  def compile([%Text{}]), do: nil
  def compile([%Object{filters: []}]), do: nil
  def compile(entries), do: body(entries)

  defp current_plan(%{plan_version: @version, plan: plan}), do: plan
  defp current_plan(%{parsed_template: tree}), do: body(tree)

  # Prepared files retain their original tree for strict and custom renders.
  def partial(%{plan: nil, parsed_template: tree}), do: partial_tree(tree)
  def partial(template), do: partial_plan(current_plan(template))

  def prepared(%{parsed: {:ok, %{plan_version: @version}}, result: result}), do: result
  def prepared(%{parsed: {:ok, template}}), do: {:ok, partial(template)}
  def prepared(%{result: result}), do: result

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

  defp read_only?([{:block, body} | rest]), do: read_only?(body) and read_only?(rest)
  defp read_only?(_), do: false

  # Outputs of consecutive fields on one object can share the validated
  # object name. A different prefix goes through the normal scanner.
  @compile {:inline, output: 3, output: 2, output_end: 3, identifier: 1}

  defp output(text, source, [{:out, {:get, name, [_]}} | _]) do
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
        {:out, {:get, name, [key]}, tail}

      <<key::binary-size(^size), "}}", tail::binary>> when key != "contains" ->
        {:out, {:get, name, [key]}, tail}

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
               do: output_end(rest, source, {:get, name, [key]})

        rest ->
          unless Variable.literal?(name), do: output_end(rest, source, {:get, name, []})
      end
    end
  end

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
      {:case, subject, choices, default}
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
       when not is_struct(value, Literal.Blank) do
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
      :unsupported -> %{tag | body: yes, else_body: no}
      test when tag.tag_name == :if -> {:branch, test, yes, no}
      test -> {:branch, test, no, yes}
    end
  end

  defp entry(%IfTag{} = tag) do
    elsifs = Enum.map(tag.elsifs, fn {condition, entries} -> {condition, body(entries)} end)
    %{tag | body: body(tag.body), elsifs: elsifs, else_body: body(tag.else_body)}
  end

  defp entry(%IncludeTag{template: %Literal{value: name}, binding: nil} = tag)
       when is_binary(name) do
    case tag.arguments do
      [] ->
        {:include, name, nil, tag.loc}

      [{key, arg}] ->
        case argument(arg) do
          :unsupported -> tag
          expr -> {:include, name, {key, expr}, tag.loc}
        end

      _ ->
        tag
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

  defp block(entries), do: {:block, body(entries)}

  # A fully prepared body with no reference to forloop can run without
  # constructing a metadata map for each row. Unknown entries need the full
  # iteration scope, including the loop variable and forloop metadata.
  defp simple_loop?(list) when is_list(list), do: Enum.all?(list, &simple_loop?/1)
  defp simple_loop?({:emit, _}), do: true
  defp simple_loop?({:block, entries}), do: simple_loop?(entries)
  defp simple_loop?({:get, key, _}), do: key != "forloop"
  defp simple_loop?({:index, key, index}), do: key != "forloop" and simple_loop?(index)

  defp simple_loop?({:branch, test, yes, no}),
    do: simple_loop?(test) and simple_loop?(yes) and simple_loop?(no)

  defp simple_loop?({:compare, left, _, right, _}), do: simple_loop?(left) and simple_loop?(right)
  defp simple_loop?({:call, _, _, input}), do: simple_loop?(input)
  defp simple_loop?({:call, _, _, input, arg}), do: simple_loop?(input) and simple_loop?(arg)

  defp simple_loop?({:call, _, _, input, a, b}),
    do: simple_loop?(input) and simple_loop?(a) and simple_loop?(b)

  defp simple_loop?({op, expr}) when op in [:out, :echo, :echo_text, :truthy],
    do: simple_loop?(expr)

  defp simple_loop?({{:set, _}, expr}), do: simple_loop?(expr)
  defp simple_loop?(%Literal.Blank{}), do: true
  defp simple_loop?(%Literal.Empty{}), do: true
  defp simple_loop?(term), do: is_binary(term) or is_number(term) or is_atom(term)

  defp condition(%Solid.UnaryCondition{argument: arg, child_condition: nil, argument_filters: []}) do
    case argument(arg) do
      :unsupported -> :unsupported
      value -> {:truthy, value}
    end
  end

  defp condition(
         %Solid.BinaryCondition{
           child_condition: nil,
           left_argument_filters: [],
           right_argument_filters: []
         } = condition
       ) do
    with left when left != :unsupported <- operand(condition.left_argument),
         right when right != :unsupported <- operand(condition.right_argument) do
      {:compare, left, condition.operator, right, condition.loc}
    end
  end

  defp condition(_), do: :unsupported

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

  # Map.first and Map.size are virtual properties even when the map has no
  # matching key. Let the matcher resolve them using the full iteration scope.
  defp argument(%Variable{identifier: name, accesses: accesses})
       when is_binary(name) and name not in ["size", "first"] do
    case accesses do
      # An unbound subscript may be a literal map key in MG. The list
      # matcher also has a virtual last property, so resolve this on the tree.
      [%AccessVariable{variable: %Variable{identifier: "last", accesses: []}}] ->
        :unsupported

      [%AccessVariable{variable: index}] ->
        case argument(index) do
          :unsupported -> :unsupported
          index -> {:index, name, index}
        end

      _ ->
        case literal_path(accesses) do
          :unsupported -> :unsupported
          keys -> {:get, name, keys}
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
    with {:ok, fun} <- Map.fetch(@filters, {name, length(args) + 1}),
         arguments = Enum.map(args, &argument/1),
         false <- :unsupported in arguments do
      case arguments do
        [] -> filters(rest, {:call, fun, loc, input})
        [arg] -> filters(rest, {:call, fun, loc, input, arg})
        [a, b] -> filters(rest, {:call, fun, loc, input, a, b})
        _ -> :unsupported
      end
    else
      _ -> :unsupported
    end
  end

  defp filters(_, _), do: :unsupported
end
