defmodule Solid.RenderPlan do
  @moduledoc false

  # Keep the original parse tree available for custom matchers, strict error
  # reporting and filter overrides. Prepared entries resolve only syntax and
  # built-in filter arities. Their values always come from the current render.
  alias Solid.{AccessLiteral, AccessVariable, Literal, Object, StandardFilter, Text, Variable}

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
              {{Atom.to_string(name), arity}, if(arity == 2, do: {name, fun}, else: fun)}
            end)

  @names Map.new(StandardFilter.__info__(:functions), fn {name, _} -> {name, true} end)

  defguardp ordinary_map(value) when is_map(value) and not is_struct(value)

  # Prepared lookups handle numbers directly. An application can implement
  # the matcher protocol for Integer or Float, so check both before selecting.
  def select(%{plan: plan, parsed_template: tree, tags: _}, context, opts)
      when is_list(plan) and context.matcher_module == Solid.Matcher and
             ordinary_map(context.counter_vars) and ordinary_map(context.vars) and
             ordinary_map(context.iteration_vars) do
    with true <- context.tags == Solid.Tag.default_tags(),
         true <- builtin_matchers?(),
         partials when partials != :fallback <- options(opts, nil) do
      {plan, %{context | partials: partials}}
    else
      _ -> {tree, context}
    end
  end

  def select(template, context, _), do: {template.parsed_template, context}

  # Host applications may replace any of the built-ins. Never bypass
  # their protocol implementations with direct field reads.
  defp builtin_matchers? do
    alias Solid.Matcher.Builtins

    Builtins.builtin?(%{}) and Builtins.builtin?([]) and Builtins.builtin?("") and
      Builtins.builtin?(nil) and Builtins.builtin?({}) and Builtins.builtin?(0) and
      Builtins.builtin?(0.0)
  end

  # Resolve the file system and cache once per render. Explicit NoCache
  # and non-default parser settings use the regular partial loader.
  defp options([], {:cache, _}), do: nil
  defp options([], :external), do: nil
  defp options([], partials), do: partials
  defp options([{:scopes, _} | _], _), do: :fallback
  defp options([{:parser, _} | rest], _), do: options(rest, :external)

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

  # Prepared files retain their original tree for strict and custom renders.
  def partial(%{plan: nil, parsed_template: tree}), do: partial([], tree)
  def partial(%{plan: plan}), do: partial_plan(plan)

  def partial([], [%Text{text: text}]), do: text
  def partial([text], []) when is_binary(text), do: text
  def partial(prefix, []), do: {:inline, :lists.reverse(prefix)}
  def partial(prefix, tree), do: partial_plan(:lists.reverse(prefix, body(tree)))

  defp partial_plan(plan) do
    if read_only?(plan), do: {:inline, plan}, else: {:plan, plan}
  end

  defp read_only?([]), do: true
  defp read_only?([text | rest]) when is_binary(text), do: read_only?(rest)
  defp read_only?([{op, _} | rest]) when op in [:out, :echo, :emit], do: read_only?(rest)

  defp read_only?([{:branch, _, yes, no} | rest]),
    do: read_only?(yes) and read_only?(no) and read_only?(rest)

  defp read_only?([{:block, body} | rest]), do: read_only?(body) and read_only?(rest)
  defp read_only?(_), do: false

  # Compile common token sequences without constructing intermediate
  # objects, variable accesses and filters. Other shapes use Object.parse/1.
  @doc false
  def output([{:identifier, _, key}, {:dot, _}, {:identifier, _, field}, {:end, _}])
      when key not in ["size", "first"], do: {:out, {:get, key, [field]}}

  def output([token, {:end, _}]) do
    case scalar(token) do
      :unsupported -> :fallback
      expr -> {:out, expr}
    end
  end

  def output([token, {:pipe, _}, {:identifier, loc, name}, {:end, _}]) do
    with {:ok, fun} <- Map.fetch(@filters, {name, 1}),
         input when input != :unsupported <- scalar(token) do
      {:out, {:call, fun, Solid.Parser.Loc.new(loc), input}}
    else
      _ -> :fallback
    end
  end

  def output([token, {:pipe, _}, {:identifier, loc, name}, {:colon, _}, arg, {:end, _}]) do
    with {:ok, fun} <- Map.fetch(@filters, {name, 2}),
         input when input != :unsupported <- scalar(token),
         arg when arg != :unsupported <- scalar(arg) do
      {:out, {:call, fun, Solid.Parser.Loc.new(loc), input, arg}}
    else
      _ -> :fallback
    end
  end

  def output(tokens) do
    case Object.parse(tokens) do
      {:ok, object, _} -> entry(object)
      _ -> :fallback
    end
  end

  defp scalar({:identifier, _, name}) when name not in ["first", "size"] do
    if Variable.literal?(name), do: :unsupported, else: {:get, name, []}
  end

  defp scalar({:string, _, value, _}), do: value
  defp scalar({type, _, value}) when type in [:integer, :float], do: value
  defp scalar(_), do: :unsupported

  defp body(entries), do: :lists.map(&entry/1, entries)
  defp entry(%Text{text: text}), do: text
  defp entry(%Object{} = object), do: expression(:out, object, object)
  defp entry(%EchoTag{object: object} = tag), do: expression(:echo, object, tag)

  defp entry(%AssignTag{argument: %Variable{original_name: name}, object: object} = tag),
    do: expression({:set, name}, object, tag)

  defp entry(%CaptureTag{argument: %Variable{original_name: name}, body: [%Text{text: text}]}),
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
       ) do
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

  # Unique string cases can be selected in one map lookup. A duplicate
  # must render every matching body, and numeric comparisons use loose
  # equality, so leave those and dynamic alternatives to the tag.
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
  defp static_row([%ContinueTag{} | _], acc), do: {:repeat, :lists.reverse([[] | acc])}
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

  defp simple_loop?({op, expr}) when op in [:out, :echo, :truthy], do: simple_loop?(expr)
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

  # Only operands preserve the blank and empty sentinels. An assignment,
  # filter input or case subject sees an ordinary empty string.
  defp operand(%Literal{value: value}), do: value
  defp operand(arg), do: argument(arg)

  defp argument(%Literal{value: %struct{}}) when struct in [Literal.Blank, Literal.Empty], do: ""
  defp argument(%Literal{value: value}), do: value

  # Map.first and Map.size are virtual properties even when the map has no
  # matching key. Let the matcher resolve them using the full iteration scope.
  defp argument(%Variable{identifier: name, accesses: accesses})
       when is_binary(name) and name not in ["size", "first"] do
    case accesses do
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
