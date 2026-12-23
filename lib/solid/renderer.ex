defmodule Solid.Renderer do
  @moduledoc false

  alias Solid.{
    Argument,
    BinaryCondition,
    Context,
    DateFormat,
    Object,
    Partial,
    Renderable,
    StandardFilter,
    Text
  }

  alias Solid.Matcher.Builtins

  alias Solid.Tags.{
    AssignTag,
    BreakTag,
    CaptureTag,
    CommentTag,
    ContinueTag,
    ForTag,
    IfTag,
    IncludeTag,
    InlineCommentTag,
    RenderTag
  }

  require DateFormat

  @compile {:no_warn_undefined, Solid.Matcher.Map}

  defguardp plain(value)
            when is_binary(value) or is_number(value) or is_atom(value) or is_list(value) or
                   is_tuple(value) or (is_map(value) and not is_struct(value))

  defguardp call_expr?(expr)
            when is_tuple(expr) and
                   elem(expr, 0) in [:call, :call_ext, :call_ext_args, :call_ext_named]

  defguardp virtual_key?(key) when is_binary(key) and key in ["first", "last"]

  # MG text nodes are single-element lists. Objects remain scalar strings.
  @compile {:inline, text: 2}
  def text(value, :mg), do: [value]
  def text(value, :liquid), do: value

  # Static loop rows contain literal text and empty tag placeholders.
  def static_row(row, :liquid), do: row

  def static_row(row, :mg),
    do: Enum.map(row, fn value -> if is_binary(value), do: [value], else: value end)

  def to_binary(output, :liquid), do: IO.iodata_to_binary(output)
  def to_binary(output, :mg), do: IO.chardata_to_string(output)

  # A page or a partial owns its break/continue boundary. The containing
  # loop must still receive the text and errors produced before the tag.
  # A single include comprising the entire template cannot reuse its own
  # result. Nested renders, including loop bodies, still share their memo.
  def render_root([{:include, name, static_args, dynamic_pairs, loc}], context, options) do
    args = include_args(static_args, dynamic_pairs, context.vars, context, nil)
    {result, context} = render_include_op(name, args, loc, context, options, :once)
    {[List.wrap(result)], context}
  catch
    {exp, result, context} when exp in [:break_exp, :continue_exp] -> {[result], context}
  end

  def render_root(entries, context, options) do
    render(entries, context, options)
  catch
    {exp, result, context} when exp in [:break_exp, :continue_exp] -> {result, context}
  end

  # Run prepared instructions and raw parse tree entries in the same pass.
  # Keep assigns outside the context until a tag or caller can observe them.
  @spec render(list(), Context.t(), keyword()) :: {iolist(), Context.t()}
  def render(entries, context, options) do
    context = guard_settings(context, options)
    {output, vars, context} = run(entries, context.vars, context, nil, options, [])
    {output, put_vars(context, vars)}
  end

  @compile {:inline, guard_settings: 2}
  defp guard_settings(
         %{matcher_module: Solid.Matcher, map_matcher: mm, settings: {own_opts, _, _, _, _}} =
           context,
         options
       )
       when not is_nil(mm) do
    if :erts_debug.same(own_opts, options), do: context, else: %{context | settings: nil}
  end

  defp guard_settings(
         %{matcher_module: m, settings: {own_opts, _, _, _, %{matcher: m}}} = context,
         options
       ) do
    if :erts_debug.same(own_opts, options), do: context, else: %{context | settings: nil}
  end

  defp guard_settings(%{settings: {own_opts, _, _, _, _}} = context, options) do
    if :erts_debug.same(own_opts, options) and
         context.matcher_module == Keyword.get(own_opts, :matcher_module, Solid.Matcher) do
      context
    else
      %{context | settings: nil}
    end
  end

  defp guard_settings(context, _options), do: context

  @compile {:inline, include_args: 5}
  defp include_args(static_args, [], _vars, _context, _binding), do: static_args

  defp include_args(static_args, [{key, expr}], vars, context, binding),
    do: Map.put(static_args, key, value(expr, vars, context, binding))

  defp include_args(static_args, [{k1, e1}, {k2, e2}], vars, context, binding) do
    v1 = value(e1, vars, context, binding)
    v2 = value(e2, vars, context, binding)
    static_args |> Map.put(k1, v1) |> Map.put(k2, v2)
  end

  defp include_args(static_args, dynamic_pairs, vars, context, binding) do
    Enum.reduce(dynamic_pairs, static_args, fn {key, expr}, acc ->
      Map.put(acc, key, value(expr, vars, context, binding))
    end)
  end

  # A for tag enters with the current assigns already in the context.
  def lookup_variable({:range_expr, start_expr, finish_expr}, context) do
    first = value(start_expr, context.vars, context, nil)
    last = value(finish_expr, context.vars, context, nil)
    Solid.Range.values(first, last, context.render_mode)
  end

  def lookup_variable(lookup, context), do: value(lookup, context.vars, context, nil)

  @compile {:inline, put_vars: 2}
  defp put_vars(%{vars: vars} = context, vars), do: context
  defp put_vars(context, vars), do: %{context | vars: vars}

  # A partial consisting only of output and branches can read directly from
  # the caller's scopes. It cannot change assignments or control flow.
  def render_include(entries, args, context, options) do
    context = guard_settings(context, options)
    {text, _, context} = run(entries, args, context, :include, options, [])
    {text, context}
  end

  # A partial interpolating only the bound value can build each output
  # row in order, without a new scope or a reversed intermediate list.
  def render_rows(values, key, entries, context, opts) do
    context = guard_settings(context, opts)

    case fields(entries, key, context.render_mode) do
      nil -> render_items(values, key, entries, context, opts)
      fields -> {:lists.map(&row(fields, &1, context), values), context}
    end
  end

  defp fields([], _, _), do: []

  defp fields([text | rest], key, mode) when is_binary(text) do
    if tail = fields(rest, key, mode), do: [{:text, text(text, mode)} | tail]
  end

  defp fields([{:out, {op, [key | path]}} | rest], key, mode) when op in [:get, :get_virtual] do
    if tail = fields(rest, key, mode), do: [path | tail]
  end

  defp fields(_, _, _), do: nil

  defp row([], _, _), do: []

  defp row([{:text, text}, [field] | rest], item, context)
       when not is_struct(item) and is_binary(:erlang.map_get(field, item)),
       do: [text, :erlang.map_get(field, item) | row(rest, item, context)]

  defp row([{:text, text} | rest], item, context),
    do: [text | row(rest, item, context)]

  defp row([[field] | rest], item, context)
       when not is_struct(item) and is_binary(:erlang.map_get(field, item)),
       do: [:erlang.map_get(field, item) | row(rest, item, context)]

  defp row([[key] = path | rest], item, context) when is_list(item) and key in ["first", "last"],
    do: [Argument.stringify!(access_default(item, path, context)) | row(rest, item, context)]

  defp row([path | rest], item, context),
    do: [
      Argument.stringify!(access_default(item, path, context), context.render_mode)
      | row(rest, item, context)
    ]

  # Only fully prepared loops without references to forloop use the binding
  # fast path when no custom Map matcher can observe iteration_vars itself.
  def render_items(values, key, entries, context, opts) do
    context = guard_settings(context, opts)

    case context do
      %{settings: {_, mode, _, _, _}, map_matcher: mm, matcher_module: Solid.Matcher}
      when mode in [:builtin, :fast_scopes] or (mode == :mg_host and mm in [:builtin, :fallback]) ->
        items(values, key, entries, context.vars, context, opts, [])

      %{settings: nil, map_matcher: :builtin, matcher_module: Solid.Matcher} ->
        items(values, key, entries, context.vars, context, opts, [])

      _ ->
        host_items(
          values,
          key,
          entries,
          length(values),
          0,
          context.iteration_vars,
          context,
          opts,
          []
        )
    end
  end

  defp items([], _, _, vars, context, _, acc), do: {:lists.reverse(acc), put_vars(context, vars)}

  defp items([item | rest], key, body, vars, context, opts, acc) do
    {row, vars, context} = run(body, vars, context, {key, item}, opts, [])
    items(rest, key, body, vars, context, opts, [row | acc])
  end

  defp host_items([], _, _, _, _, initial, context, _, acc) do
    {:lists.reverse(acc), %{context | iteration_vars: initial}}
  end

  defp host_items([item | rest], key, body, total, index, initial, context, opts, acc) do
    iter_vars = Map.put(context.iteration_vars, key, item)

    iter_vars =
      if key != "forloop" and context.render_mode == :mg do
        Map.put(iter_vars, "forloop", %{
          "index" => index + 1,
          "index0" => index,
          "rindex" => total - index,
          "rindex0" => total - index - 1,
          "first" => index == 0,
          "last" => total == index + 1,
          "length" => total
        })
      else
        iter_vars
      end

    {row, vars, updated} =
      run(body, context.vars, %{context | iteration_vars: iter_vars}, nil, opts, [])

    host_items(rest, key, body, total, index + 1, initial, put_vars(updated, vars), opts, [
      row | acc
    ])
  end

  defp run([], vars, context, _binding, _opts, []), do: {[], vars, context}
  defp run([], vars, context, _binding, _opts, [_] = acc), do: {acc, vars, context}
  defp run([], vars, context, _binding, _opts, acc), do: {:lists.reverse(acc), vars, context}

  defp run([text], vars, context, _binding, _opts, acc) when is_binary(text),
    do: {:lists.reverse(acc, [text(text, context.render_mode)]), vars, context}

  # Consume a text and lookup pair together. There are no filter errors
  # to trap for a simple variable.
  defp run([text, {:out, {:get, _} = expr} | rest], vars, context, binding, opts, acc)
       when is_binary(text) do
    value = argument(expr, vars, context, binding)

    run(rest, vars, context, binding, opts, [
      stringify_lookup(value, expr, context),
      text(text, context.render_mode) | acc
    ])
  end

  defp run([text, {:out, {:get_virtual, _} = expr} | rest], vars, context, binding, opts, acc)
       when is_binary(text) do
    value = argument(expr, vars, context, binding)

    run(rest, vars, context, binding, opts, [
      stringify_lookup(value, expr, context),
      text(text, context.render_mode) | acc
    ])
  end

  # Emit a literal and a filtered output in the same pass.
  defp run([text, {:out, expr} | rest], vars, %{render_mode: :mg} = context, binding, opts, acc)
       when is_binary(text) and call_expr?(expr) do
    mg_emit(:out, :output, expr, rest, vars, context, binding, opts, [[text] | acc])
  end

  defp run([text | rest], vars, context, binding, opts, acc) when is_binary(text) do
    run(rest, vars, context, binding, opts, [text(text, context.render_mode) | acc])
  end

  defp run([%Solid.Tags.RawTag{} = tag | rest], vars, context, binding, opts, acc) do
    value = Solid.Tags.RawTag.value(tag, context.render_mode)
    output = raw(value, context.render_mode)
    run(rest, vars, context, binding, opts, [[output] | acc])
  end

  defp run([{:emit, output} | rest], vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [output | acc])

  defp run([{:cycle, name, cycle} | rest], vars, context, binding, opts, acc) do
    {context, literal} = Context.advance_cycle(context, name, cycle)
    output = if literal, do: [literal.value], else: []
    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run([{:counter, op, key, loc} | rest], vars, context, binding, opts, acc) do
    {output, context} =
      Solid.Tags.CounterTag.count(
        op,
        key,
        read_counter(context.counter_vars, key, context),
        loc,
        context
      )

    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run([%BreakTag{} | _], vars, context, _, _, acc),
    do: throw({:break_exp, :lists.reverse([[] | acc]), put_vars(context, vars)})

  defp run([%ContinueTag{} | _], vars, context, _, _, acc),
    do: throw({:continue_exp, :lists.reverse([[] | acc]), put_vars(context, vars)})

  # A lookup without filters cannot signal a filter error.
  defp run([{operation, {:get, _} = expr} | rest], vars, context, binding, opts, acc)
       when operation in [:out, :echo, :echo_text] do
    value = argument(expr, vars, context, binding)

    output =
      case operation do
        :out -> stringify_lookup(value, expr, context)
        :echo_text -> [stringify_lookup(value, expr, context)]
        :echo -> [echo_lookup(value, expr, context)]
      end

    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run([{operation, {:get_virtual, _} = expr} | rest], vars, context, binding, opts, acc)
       when operation in [:out, :echo, :echo_text] do
    value = argument(expr, vars, context, binding)

    output =
      case operation do
        :out -> stringify_lookup(value, expr, context)
        :echo_text -> [stringify_lookup(value, expr, context)]
        :echo -> [echo_lookup(value, expr, context)]
      end

    run(rest, vars, context, binding, opts, [output | acc])
  end

  defp run(
         [{{:set, _} = op, expr} | rest],
         vars,
         %{render_mode: :mg} = context,
         binding,
         opts,
         acc
       )
       when call_expr?(expr) do
    mg_emit(op, :value, expr, rest, vars, context, binding, opts, acc)
  end

  defp run([{operation, expr} | rest], vars, %{render_mode: :mg} = context, binding, opts, acc)
       when operation in [:out, :echo, :echo_text] and call_expr?(expr) do
    mg_emit(operation, :output, expr, rest, vars, context, binding, opts, acc)
  end

  defp run([{operation, expr} | rest], vars, context, binding, opts, acc)
       when operation in [:out, :echo, :echo_text] or elem(operation, 0) == :set do
    try do
      value(expr, vars, context, binding)
    catch
      {:filter_error, error} when elem(operation, 0) == :set ->
        error = %{error | loc: Solid.Parser.filter_location(error.loc)}
        run(rest, vars, Context.put_errors(context, error), binding, opts, [[] | acc])

      {:filter_error_value, error, fallback} ->
        error = %{error | loc: Solid.Parser.filter_location(error.loc)}
        context = Context.put_errors(context, error)
        emit(operation, fallback, rest, vars, context, binding, opts, acc)

      {:filter_error, error} ->
        error = %{error | loc: Solid.Parser.filter_location(error.loc)}
        context = Context.put_errors(context, error)
        emit(operation, Exception.message(error), rest, vars, context, binding, opts, acc)
    else
      value -> emit(operation, value, rest, vars, context, binding, opts, acc)
    end
  end

  defp run(
         [%Text{mg_only: true} | rest],
         vars,
         %{render_mode: :liquid} = context,
         binding,
         opts,
         acc
       ),
       do: run(rest, vars, context, binding, opts, acc)

  defp run([%Text{text: text} | rest], vars, context, binding, opts, acc) do
    run(rest, vars, context, binding, opts, [text(text, context.render_mode) | acc])
  end

  # Direct top-level clauses for nodes that cannot throw break/continue (no try/catch).
  defp run([%CommentTag{} | rest], vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [[] | acc])

  defp run([%InlineCommentTag{} | rest], vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [[] | acc])

  defp run([%Object{argument: arg, filters: filters} | rest], vars, context, binding, opts, acc) do
    {:ok, value, updated} = Argument.render(arg, put_vars(context, vars), filters, opts)
    run(rest, updated.vars, updated, binding, opts, [value | acc])
  end

  defp run([%AssignTag{} = tag | rest], vars, context, binding, opts, acc) do
    {result, updated} = Renderable.Solid.Tags.AssignTag.render(tag, put_vars(context, vars), opts)
    run(rest, updated.vars, updated, binding, opts, [result | acc])
  end

  defp run(
         [{:include, name, static_args, dynamic_pairs, loc} | rest],
         vars,
         context,
         binding,
         opts,
         acc
       ) do
    args = include_args(static_args, dynamic_pairs, vars, context, binding)
    {result, updated} = render_include_op(name, args, loc, put_vars(context, vars), opts, :reuse)
    run(rest, vars, updated, binding, opts, [List.wrap(result) | acc])
  end

  defp run(
         [{:include_dyn, name_expr, static_args, dynamic_pairs, loc} | rest],
         vars,
         context,
         binding,
         opts,
         acc
       ) do
    name = value(name_expr, vars, context, binding)

    {result, updated} =
      if is_binary(name) do
        args = include_args(static_args, dynamic_pairs, vars, context, binding)
        render_include_op(name, args, loc, put_vars(context, vars), opts, :reuse)
      else
        invalid_include_name(loc, put_vars(context, vars))
      end

    run(rest, vars, updated, binding, opts, [List.wrap(result) | acc])
  end

  defp run(
         [{:render, name, static_args, dynamic_pairs, loc} | rest],
         vars,
         context,
         binding,
         opts,
         acc
       ) do
    {result, updated} =
      render_tag_op(name, static_args, dynamic_pairs, loc, vars, context, binding, opts)

    run(rest, vars, updated, binding, opts, [result | acc])
  end

  defp run([{:block, []} | rest], vars, %{render_mode: :mg} = context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, ["" | acc])

  defp run([{:block, body} | rest], vars, context, binding, opts, acc) do
    {result, vars, context} = run(body, vars, context, binding, opts, [])
    run(rest, vars, context, binding, opts, [result | acc])
  end

  defp run([{:branch, test, yes, no} | rest], vars, context, binding, opts, acc) do
    {result, vars, context} = run_branch(test, yes, no, vars, context, binding, opts)
    run(rest, vars, context, binding, opts, [result | acc])
  end

  defp run([{:branch_chain, clauses, else_body} | rest], vars, context, binding, opts, acc) do
    {result, vars, context} =
      run_branch_chain(clauses, else_body, vars, context, binding, opts)

    run(rest, vars, context, binding, opts, [result | acc])
  end

  defp run([{:case, subject, choices, default} | rest], vars, context, binding, opts, acc) do
    body = Map.get(choices, value(subject, vars, context, binding), default)
    {result, vars, context} = run(body, vars, context, binding, opts, [])
    run(rest, vars, context, binding, opts, [result | acc])
  end

  # Only nodes that can throw :break_exp or :continue_exp pay for try/catch.
  defp run([entry | rest], vars, context, binding, opts, acc) do
    {result, vars, context} =
      try do
        case entry do
          {:branch_exit, test, yes, no} ->
            run_branch(test, yes, no, vars, context, binding, opts)

          {:branch_chain_exit, clauses, else_body} ->
            run_branch_chain(clauses, else_body, vars, context, binding, opts)

          {:case_exit, subject, choices, default} ->
            body = Map.get(choices, value(subject, vars, context, binding), default)
            run(body, vars, context, binding, opts, [])

          {:block_exit, []} when context.render_mode == :mg ->
            {"", vars, context}

          {:block_exit, body} ->
            run(body, vars, context, binding, opts, [])

          %IfTag{} ->
            {body, updated} =
              Renderable.Solid.Tags.IfTag.render(entry, put_vars(context, vars), opts)

            run_branch_body(body, updated.vars, updated, nil, opts)

          _ ->
            {result, context} = do_render(entry, put_vars(context, vars), opts)
            {result, context.vars, context}
        end
      catch
        {exp, result, context} when exp in [:break_exp, :continue_exp] ->
          throw({exp, :lists.reverse([result | acc]), context})
      end

    run(rest, vars, context, binding, opts, [result | acc])
  end

  @compile {:inline, run_branch: 7, run_branch_body: 5}
  defp run_branch({:truthy, arg}, yes, no, vars, context, binding, opts)
       when not call_expr?(arg) do
    if argument(arg, vars, context, binding),
      do: run_branch_body(yes, vars, context, binding, opts),
      else: run_branch_body(no, vars, context, binding, opts)
  end

  defp run_branch({:compare, left, op, right, loc}, yes, no, vars, context, binding, opts)
       when not call_expr?(left) and not call_expr?(right) do
    case BinaryCondition.eval_op(
           argument(left, vars, context, binding),
           op,
           argument(right, vars, context, binding),
           context.render_mode
         ) do
      true ->
        run_branch_body(yes, vars, context, binding, opts)

      false ->
        run_branch_body(no, vars, context, binding, opts)

      {:error, reason} ->
        error = %Solid.ArgumentError{message: reason, loc: loc}

        {[text(Exception.message(error), context.render_mode)], vars,
         Context.put_errors(context, error)}
    end
  end

  defp run_branch(test, yes, no, vars, context, binding, opts) do
    case eval_cond(test, vars, context, binding) do
      {true, updated} ->
        run_branch_body(yes, vars, updated, binding, opts)

      {false, updated} ->
        run_branch_body(no, vars, on_false(context, updated), binding, opts)

      {:error, error, updated} ->
        {[text(Exception.message(error), context.render_mode)], vars,
         Context.put_errors(updated, error)}
    end
  end

  defp run_branch_chain([], else_body, vars, context, binding, opts) do
    run_branch_body(else_body, vars, context, binding, opts)
  end

  defp run_branch_chain([{{:truthy, arg}, body} | rest], else_body, vars, context, binding, opts)
       when not call_expr?(arg) do
    if argument(arg, vars, context, binding),
      do: run_branch_body(body, vars, context, binding, opts),
      else: run_branch_chain(rest, else_body, vars, context, binding, opts)
  end

  defp run_branch_chain(
         [{{:compare, left, op, right, loc}, body} | rest],
         else_body,
         vars,
         context,
         binding,
         opts
       )
       when not call_expr?(left) and not call_expr?(right) do
    case BinaryCondition.eval_op(
           argument(left, vars, context, binding),
           op,
           argument(right, vars, context, binding),
           context.render_mode
         ) do
      true ->
        run_branch_body(body, vars, context, binding, opts)

      false ->
        run_branch_chain(rest, else_body, vars, context, binding, opts)

      {:error, reason} ->
        error = %Solid.ArgumentError{message: reason, loc: loc}

        {[text(Exception.message(error), context.render_mode)], vars,
         Context.put_errors(context, error)}
    end
  end

  defp run_branch_chain([{test, body} | rest], else_body, vars, context, binding, opts) do
    case eval_cond(test, vars, context, binding) do
      {true, updated} ->
        run_branch_body(body, vars, updated, binding, opts)

      {false, updated} ->
        run_branch_chain(rest, else_body, vars, on_false(context, updated), binding, opts)

      {:error, error, updated} ->
        {[text(Exception.message(error), context.render_mode)], vars,
         Context.put_errors(updated, error)}
    end
  end

  defp on_false(%{render_mode: :mg}, updated), do: updated
  defp on_false(context, _updated), do: context

  defp run_branch_body([], vars, %{render_mode: :mg} = context, _binding, _opts),
    do: {"", vars, context}

  defp run_branch_body([], vars, context, _binding, _opts), do: {[], vars, context}

  defp run_branch_body([text] = body, vars, %{render_mode: :mg} = context, _binding, _opts)
       when is_binary(text),
       do: {[body], vars, context}

  defp run_branch_body([text] = body, vars, context, _binding, _opts) when is_binary(text),
    do: {body, vars, context}

  defp run_branch_body(body, vars, context, binding, opts),
    do: run(List.wrap(body), vars, context, binding, opts, [])

  defp render_include_op(name, args, loc, context, opts, mode) do
    case Partial.load(name, loc, context, opts, mode) do
      {:ok, text, context, _} when is_binary(text) and text != "" ->
        {[[text(text, context.render_mode)]], context}

      {:ok, "", context, _} ->
        {[], context}

      {:ok, {:inline, entries}, context, partial_opts} ->
        case lookup_mode(context) do
          :builtin ->
            {text, context} = render_include(entries, args, context, partial_opts)
            {[text], context}

          :fast_scopes ->
            {row, context} = render_fast_include({:plan, entries}, args, context, partial_opts)
            {[row], context}

          _ ->
            {row, context} = render_host_include({:plan, entries}, args, context, partial_opts)
            {[row], context}
        end

      {:ok, template, context, partial_opts} ->
        case lookup_mode(context) do
          :fast_scopes ->
            {row, context} = render_fast_include(template, args, context, partial_opts)
            {[row], context}

          _ ->
            {row, context} = render_host_include(template, args, context, partial_opts)
            {[row], context}
        end

      {:error, output, context} when is_binary(output) ->
        {[text(output, context.render_mode)], context}

      {:error, output, context} ->
        {output, context}
    end
  end

  defp render_fast_include(template, args, context, partial_opts) do
    registers = Context.put_include_frame(context.registers, args)
    inner = %{context | registers: registers}
    Partial.render(template, inner, context, partial_opts)
  end

  defp render_host_include(template, args, context, partial_opts) do
    counter_vars = include_vars(args, context)
    registers = Context.put_include_bindings(%{}, args)
    inner = %Context{counter_vars: counter_vars, registers: registers}
    Partial.render(template, inner, context, partial_opts)
  end

  defp include_vars(args, context) do
    locals =
      if context.render_mode == :mg and
           (is_struct(context.counter_vars) or not Context.builtin_scope?(context)) do
        args
      else
        maybe_merge(context.counter_vars, args)
      end

    locals
    |> maybe_merge(context.vars)
    |> maybe_merge(context.iteration_vars)
    |> Map.put("parent", context.counter_vars)
  end

  defp maybe_merge(map, other) when is_map(map) and map_size(other) == 0, do: map
  defp maybe_merge(map, other), do: Map.merge(map, other)

  defp invalid_include_name(_loc, %{render_mode: :mg} = context) do
    {[],
     Context.put_errors(
       context,
       ArgumentError.exception("Illegal template name in tag 'include'")
     )}
  end

  defp invalid_include_name(loc, context) do
    error = %Solid.ArgumentError{
      message: "Argument error in tag 'include' - Illegal template name",
      loc: loc
    }

    {Exception.message(error), Context.put_errors(context, error)}
  end

  defp render_tag_op(name, static_args, dynamic_pairs, loc, vars, context, binding, opts) do
    case Partial.load(name, loc, put_vars(context, vars), opts) do
      {:ok, template, context, partial_opts} ->
        args = include_args(static_args, dynamic_pairs, vars, context, binding)

        inner =
          if context.render_mode == :mg,
            do: %Context{counter_vars: args},
            else: %Context{vars: args}

        {row, context} = Partial.render(template, inner, context, partial_opts)
        {[row], context}

      {:error, output, context} when is_binary(output) ->
        {[text(output, context.render_mode)], context}

      {:error, output, context} ->
        {output, context}
    end
  end

  # A raw MG tag returns Unicode code points. Preserve arbitrary byte
  # sequences from the upstream parser if they cannot be decoded.
  defp raw(value, :liquid), do: value

  defp raw(value, :mg) do
    case :unicode.characters_to_list(value) do
      chars when is_list(chars) -> chars
      _ -> value
    end
  end

  # Typed filters yield only numbers or strings. General filters can return
  # arbitrary data, including tuples, and always carry their updated context.
  @compile {:inline, mg_emit: 9, emit: 8}
  defp mg_emit(op, purpose, expr, rest, vars, context, binding, opts, acc) do
    case mg_value(expr, vars, context, binding, purpose, purpose) do
      {result, updated} -> emit(op, result, rest, vars, updated, binding, opts, acc)
      result -> emit(op, result, rest, vars, context, binding, opts, acc)
    end
  end

  @compile {:inline, stringify_lookup: 3, echo_lookup: 3, stringify: 2}
  defp stringify_lookup(value, _, _) when is_binary(value), do: value
  defp stringify_lookup(value, _, _) when is_integer(value), do: Integer.to_string(value)

  defp stringify_lookup(value, expr, %{render_mode: :mg} = context)
       when is_map(value) and not is_struct(value) do
    Argument.stringify_lookup!(value, legacy_expr(expr), context)
  end

  defp stringify_lookup(value, _, context), do: Argument.stringify!(value, context.render_mode)

  defp echo_lookup(value, expr, %{render_mode: :mg} = context)
       when is_map(value) and not is_struct(value) do
    Argument.echo!(value, legacy_expr(expr), context)
  end

  defp echo_lookup(value, expr, context), do: Argument.echo!(value, expr, context)

  defp legacy_expr({tag, [id | keys]}) when tag in [:get, :get_virtual], do: {:get, id, keys}
  defp legacy_expr(other), do: other

  defp stringify(value, _) when is_binary(value), do: value
  defp stringify(value, _) when is_integer(value), do: Integer.to_string(value)
  defp stringify(value, mode), do: Argument.stringify!(value, mode)

  defp emit(:out, value, rest, vars, context, binding, opts, acc),
    do:
      run(rest, vars, context, binding, opts, [
        stringify(value, context.render_mode) | acc
      ])

  defp emit(:echo_text, value, rest, vars, context, binding, opts, acc),
    do: run(rest, vars, context, binding, opts, [[stringify(value, context.render_mode)] | acc])

  defp emit(:echo, value, rest, vars, context, binding, opts, acc),
    do:
      run(rest, vars, context, binding, opts, [
        [Argument.echo!(value, nil, context)] | acc
      ])

  defp emit({:set, name}, value, rest, vars, context, binding, opts, acc),
    do: run(rest, Map.put(vars, name, value), context, binding, opts, [[] | acc])

  # Custom spec/render tags can return a keyword tree, including a block
  # containing upstream nodes. Keep the same context and break/continue flow.
  defp do_render({:text, text}, context, _opts), do: {text, context}

  defp do_render({:object, object}, context, opts) do
    {:ok, text, context} = Object.render(object, context, opts)
    {text, context}
  end

  defp do_render({:tag, tag}, context, opts) do
    case Solid.Tag.eval(tag, context, opts) do
      {nil, context} -> {"", context}
      {body, context} -> render(List.wrap(body), context, opts)
    end
  end

  defp do_render(tag, context, options) when is_struct(tag) do
    case render_tag(tag, context, options) do
      {[], _} = rendered ->
        rendered

      # As in a branch, a literal keeps the wrapping of a text node.
      {[value], updated} when is_binary(value) and tag.__struct__ in [Solid.Tags.CaseTag, ForTag] ->
        {[text(value, context.render_mode)], updated}

      {[value], _} = rendered when is_binary(value) ->
        rendered

      # Partials and loops return rendered rows. A loop's unrendered else
      # entries still need to go through the renderer.
      {[row | _], _} = rendered
      when is_list(row) and tag.__struct__ in [ForTag, IncludeTag, RenderTag] ->
        rendered

      {result, context} ->
        render(List.wrap(result), context, options)
    end
  end

  defp do_render(iolist, context, _options), do: {iolist, context}

  # The implementations for these built-in tags are known at compile time.
  @compile {:inline, render_tag: 3}
  for tag <- [ForTag, RenderTag, IncludeTag, AssignTag, CaptureTag] do
    impl = Module.concat(Renderable, tag)

    defp render_tag(%unquote(tag){} = tag, context, options),
      do: unquote(impl).render(tag, context, options)
  end

  defp render_tag(tag, context, options), do: Renderable.render(tag, context, options)

  # --- Condition evaluation ---

  defp eval_cond({:not, inner}, vars, context, binding) do
    case eval_cond(inner, vars, context, binding) do
      {bool, updated} -> {not bool, updated}
      {:error, _, _} = error -> error
    end
  end

  defp eval_cond({:truthy, arg}, vars, context, binding) do
    {val, updated} = eval_cond_arg(arg, vars, context, binding)
    {if(val, do: true, else: false), updated}
  end

  defp eval_cond({:compare, left, op, right, loc}, vars, context, binding) do
    {lval, updated} = eval_cond_arg(left, vars, context, binding)
    {rval, updated} = eval_cond_arg(right, vars, updated, binding)

    case BinaryCondition.eval_op(lval, op, rval, context.render_mode) do
      true -> {true, updated}
      false -> {false, updated}
      {:error, reason} -> {:error, %Solid.ArgumentError{message: reason, loc: loc}, updated}
    end
  end

  # Right-to-left non-short-circuit evaluation only in MG mode; Liquid
  # always short-circuits left-to-right (matching ConditionExpression.eval/3).
  defp eval_cond({:and_rtl, left, right}, vars, %{render_mode: :mg} = context, binding) do
    {rval, updated} = eval_cond(right, vars, context, binding)
    {lval, updated} = eval_cond(left, vars, updated, binding)
    {lval and rval, updated}
  end

  defp eval_cond({:and_rtl, left, right}, vars, context, binding) do
    case eval_cond(left, vars, context, binding) do
      {true, updated} -> eval_cond(right, vars, updated, binding)
      other -> other
    end
  end

  defp eval_cond({:or_rtl, left, right}, vars, %{render_mode: :mg} = context, binding) do
    {rval, updated} = eval_cond(right, vars, context, binding)
    {lval, updated} = eval_cond(left, vars, updated, binding)
    {lval or rval, updated}
  end

  defp eval_cond({:or_rtl, left, right}, vars, context, binding) do
    case eval_cond(left, vars, context, binding) do
      {false, updated} -> eval_cond(right, vars, updated, binding)
      other -> other
    end
  end

  defp eval_cond({:and, left, right}, vars, context, binding) do
    if rtl_mg?(context) do
      {rval, updated} = eval_cond(right, vars, context, binding)
      {lval, updated} = eval_cond(left, vars, updated, binding)
      {lval and rval, updated}
    else
      case eval_cond(left, vars, context, binding) do
        {true, updated} -> eval_cond(right, vars, updated, binding)
        other -> other
      end
    end
  end

  defp eval_cond({:or, left, right}, vars, context, binding) do
    if rtl_mg?(context) do
      {rval, updated} = eval_cond(right, vars, context, binding)
      {lval, updated} = eval_cond(left, vars, updated, binding)
      {lval or rval, updated}
    else
      case eval_cond(left, vars, context, binding) do
        {false, updated} -> eval_cond(right, vars, updated, binding)
        other -> other
      end
    end
  end

  @compile {:inline, rtl_mg?: 1}
  defp rtl_mg?(%{render_mode: :mg, settings: {_, :builtin, _, _, _}}), do: false
  defp rtl_mg?(%{render_mode: :mg}), do: true
  defp rtl_mg?(_), do: false

  defp eval_cond_arg(expr, vars, %{render_mode: :mg} = context, binding)
       when call_expr?(expr) do
    case mg_value(expr, vars, context, binding, :value, :value) do
      {val, updated} -> {val, updated}
      val -> {val, context}
    end
  end

  defp eval_cond_arg(expr, vars, context, binding) when call_expr?(expr) do
    try do
      value(expr, vars, context, binding)
    catch
      {:filter_error_value, error, fallback} ->
        error = %{error | loc: Solid.Parser.filter_location(error.loc)}
        {fallback, Context.put_errors(context, error)}

      {:filter_error, error} ->
        error = %{error | loc: Solid.Parser.filter_location(error.loc)}
        {Exception.message(error), Context.put_errors(context, error)}
    else
      val -> {val, context}
    end
  end

  defp eval_cond_arg(expr, vars, context, binding),
    do: {argument(expr, vars, context, binding), context}

  # --- Lookup engine ---

  @compile {:inline, lookup_mode: 1, filter_config: 1, struct_matcher: 1}
  defp lookup_mode(%{settings: {_, mode, _, _, _}}), do: mode
  defp lookup_mode(%{render_mode: :mg}), do: :mg_host
  defp lookup_mode(_), do: :liquid_host

  defp filter_config(%{settings: {_, _, _, {_, _} = fc, _}}), do: fc
  defp filter_config(context), do: Solid.RenderPlan.filter_config(context.matcher_options)

  defp struct_matcher(%{settings: {_, _, sm, _, _}}), do: sm
  defp struct_matcher(_), do: :none

  defp value(literal, _, _, _) when not is_tuple(literal), do: literal
  defp value({:float, mg, _}, _, %{render_mode: :mg}, _), do: mg
  defp value({:float, _, liq}, _, _, _), do: liq

  # Direct :builtin fast clauses (avoid lookup_mode case and extra hop).
  defp value({:get, [key]}, _vars, %{settings: {_, :builtin, _, _, _}}, {key, item})
       when plain(item) and not is_nil(item),
       do: item

  defp value({:get, [key]}, vars, %{settings: {_, :builtin, _, _, _}} = context, binding)
       when binding != :include and not is_tuple(binding) do
    with nil <- read_builtin(context.iteration_vars, key, context, false),
         nil <- read_builtin(vars, key, context, false),
         do: read_builtin(context.counter_vars, key, context, false)
  end

  defp value({:get, [key]}, args, %{settings: {_, :builtin, _, _, _}} = context, :include)
       when key != "parent" and not is_map_key(context.iteration_vars, key) and
              not is_map_key(context.vars, key) and not is_map_key(args, key) and
              is_binary(:erlang.map_get(key, context.counter_vars)),
       do: :erlang.map_get(key, context.counter_vars)

  defp value(
         {:get, [key, field]},
         vars,
         %{settings: {_, :builtin, _, _, _}} = context,
         {key, item}
       ) do
    case item do
      %{^field => v} when not is_struct(item) and plain(v) and not is_nil(v) -> v
      _ -> lookup_builtin_item(item, key, [field], vars, context, false)
    end
  end

  defp value({:get, [key, field]}, vars, %{settings: {_, :builtin, _, _, _}} = context, binding)
       when binding != :include and not is_tuple(binding) do
    case context.iteration_vars do
      %{^key => %{^field => value} = item}
      when not is_struct(item) and plain(value) and not is_nil(value) ->
        value

      %{^key => item} ->
        lookup_builtin_item(item, key, [field], vars, context, false)

      _ ->
        lookup_builtin_vars(key, [field], [key, field], vars, context, false)
    end
  end

  defp value({op, [key | _] = keys}, vars, context, binding)
       when op in [:get, :get_virtual] do
    case lookup_mode(context) do
      :builtin -> lookup_builtin(op == :get_virtual, key, keys, vars, context, binding)
      :fast_scopes -> lookup_fast_scopes(op == :get_virtual, key, keys, vars, context, binding)
      :mg_host -> lookup_mg_host(op == :get_virtual, key, keys, vars, context, binding)
      :liquid_host -> lookup_liquid_host(key, keys, vars, context, binding)
    end
  end

  defp value({:index, key, {:get, [name]} = index}, vars, %{render_mode: :mg} = context, binding) do
    subscript =
      case value(index, vars, context, binding) do
        nil
        when not is_map_key(vars, name) and not is_map_key(context.iteration_vars, name) and
               not is_map_key(context.counter_vars, name) and
               not (is_tuple(binding) and elem(binding, 0) == name) ->
          name

        value ->
          value
      end

    op = if virtual_key?(subscript), do: :get_virtual, else: :get
    value({op, [key, subscript]}, vars, context, binding)
  end

  defp value({:index, key, index}, vars, context, binding) do
    subscript = value(index, vars, context, binding)
    op = if virtual_key?(subscript), do: :get_virtual, else: :get
    value({op, [key, subscript]}, vars, context, binding)
  end

  # --- Filter evaluation (:liquid mode) ---

  # Zero-allocation fast path when no custom filter table is active.
  defp value(
         {:call, {_, fun}, loc, input},
         vars,
         %{settings: {_, _, _, {nil, _}, _}} = context,
         binding
       ) do
    v = value(input, vars, context, binding)

    try do
      fun.(v)
    rescue
      e in Solid.ArgumentError ->
        throw({:filter_error, %{e | loc: loc}})

      UndefinedFunctionError ->
        throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

      e in ArgumentError ->
        throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
    end
  end

  defp value(
         {:call, op, loc, input, arg},
         vars,
         %{settings: {_, _, _, {nil, _}, _}} = context,
         binding
       ) do
    v = if is_tuple(input), do: value(input, vars, context, binding), else: input
    a = if is_tuple(arg), do: value(arg, vars, context, binding), else: arg
    binary_filter(op, loc, v, a)
  end

  defp value(
         {:call, {_, fun}, loc, input, arg1, arg2},
         vars,
         %{settings: {_, _, _, {nil, _}, _}} = context,
         binding
       ) do
    v = value(input, vars, context, binding)
    a = value(arg1, vars, context, binding)
    b = value(arg2, vars, context, binding)

    try do
      fun.(v, a, b)
    rescue
      e in Solid.ArgumentError ->
        throw({:filter_error, %{e | loc: loc}})

      UndefinedFunctionError ->
        throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

      e in ArgumentError ->
        throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
    end
  end

  defp value({:call, {name, fun}, loc, input}, vars, context, binding) do
    v = value(input, vars, context, binding)
    call_liquid_builtin(name, fun, loc, [v], context)
  end

  defp value({:call, {name, _} = op, loc, input, arg}, vars, context, binding) do
    v = if is_tuple(input), do: value(input, vars, context, binding), else: input
    a = if is_tuple(arg), do: value(arg, vars, context, binding), else: arg
    call_liquid_binary(name, op, loc, v, a, context)
  end

  defp value({:call, {name, fun}, loc, input, arg1, arg2}, vars, context, binding) do
    v = value(input, vars, context, binding)
    a = value(arg1, vars, context, binding)
    b = value(arg2, vars, context, binding)
    call_liquid_builtin(name, fun, loc, [v, a, b], context)
  end

  defp value({:call_ext, name_str, loc, input}, vars, context, binding) do
    v = value(input, vars, context, binding)
    call_liquid_ext(name_str, loc, [v], context)
  end

  defp value({:call_ext, name_str, loc, input, arg}, vars, context, binding) do
    v = value(input, vars, context, binding)
    a = value(arg, vars, context, binding)
    call_liquid_ext(name_str, loc, [v, a], context)
  end

  defp value({:call_ext, name_str, loc, input, a1, a2}, vars, context, binding) do
    v = value(input, vars, context, binding)
    a = value(a1, vars, context, binding)
    b = value(a2, vars, context, binding)
    call_liquid_ext(name_str, loc, [v, a, b], context)
  end

  defp value({:call_ext_args, name_str, loc, input, arg_exprs, _rest}, vars, context, binding) do
    v = value(input, vars, context, binding)
    args = [v | Enum.map(arg_exprs, &value(&1, vars, context, binding))]
    call_liquid_ext(name_str, loc, args, context)
  end

  defp value(
         {:call_ext_named, name_str, loc, input, pos_exprs, named_pairs, _rest},
         vars,
         context,
         binding
       ) do
    v = value(input, vars, context, binding)
    pos = Enum.map(pos_exprs, &value(&1, vars, context, binding))
    named = Map.new(named_pairs, fn {k, expr} -> {k, value(expr, vars, context, binding)} end)
    call_liquid_ext(name_str, loc, [v | pos] ++ [named], context)
  end

  defp call_liquid_builtin(name, fun, loc, args, context) do
    {table, _strict?} = filter_config(context)

    case dispatch_custom(table, name, nil, args, loc, context.matcher_options, :liquid) do
      :miss -> invoke_builtin_liquid(fun, loc, args)
      {:ok, result} -> result
      {:error, error} -> throw({:filter_error, error})
      {:error, error, val} -> throw({:filter_error_value, error, val})
    end
  end

  defp call_liquid_binary(name, op, loc, a, b, context) do
    {table, _strict?} = filter_config(context)

    case dispatch_custom(table, name, nil, [a, b], loc, context.matcher_options, :liquid) do
      :miss -> binary_filter(op, loc, a, b)
      {:ok, result} -> result
      {:error, error} -> throw({:filter_error, error})
      {:error, error, val} -> throw({:filter_error_value, error, val})
    end
  end

  defp call_liquid_ext(name_str, loc, args, context) do
    {table, _strict?} = filter_config(context)

    case dispatch_custom(table, name_str, name_str, args, loc, context.matcher_options, :liquid) do
      :miss ->
        case StandardFilter.apply(name_str, args, loc, context.matcher_options, :builtin) do
          {:ok, result} -> result
          {:error, error, val} -> throw({:filter_error_value, error, val})
          {:error, error} -> throw({:filter_error, error})
        end

      {:ok, result} ->
        result

      {:error, error} ->
        throw({:filter_error, error})

      {:error, error, val} ->
        throw({:filter_error_value, error, val})
    end
  end

  defp invoke_builtin_liquid(fun, loc, args) do
    case args do
      [v] -> fun.(v)
      [v, a, b] -> fun.(v, a, b)
    end
  rescue
    e in Solid.ArgumentError ->
      throw({:filter_error, %{e | loc: loc}})

    UndefinedFunctionError ->
      throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

    e in ArgumentError ->
      throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
  end

  @compile {:inline, fast_binary: 3}
  defp fast_binary({:default, _}, a, _) when is_binary(a) and a != "", do: a

  # What concat/2 does for a long text, without the call
  defp fast_binary({:append, _}, a, b) when is_binary(a) and byte_size(a) > 64 and is_binary(b),
    do: a <> b

  defp fast_binary({:append, _}, a, b) when is_binary(a) and is_binary(b),
    do: Solid.StringHelper.concat(a, b)

  defp fast_binary({:prepend, _}, a, b) when is_binary(a) and is_binary(b),
    do: Solid.StringHelper.concat(b, a)

  defp fast_binary({:plus, _}, a, b) when is_integer(a) and is_integer(b), do: a + b
  defp fast_binary({:minus, _}, a, b) when is_integer(a) and is_integer(b), do: a - b
  defp fast_binary({:times, _}, a, b) when is_integer(a) and is_integer(b), do: a * b

  defp fast_binary({:modulo, _}, a, b) when is_integer(a) and is_integer(b) and b != 0,
    do: Integer.mod(a, b)

  defp fast_binary(_, _, _), do: :fallback

  defp binary_filter({_, fun} = op, loc, a, b) do
    case fast_binary(op, a, b) do
      :fallback -> fun.(a, b)
      value -> value
    end
  rescue
    e in Solid.ArgumentError ->
      throw({:filter_error, %{e | loc: loc}})

    UndefinedFunctionError ->
      throw({:filter_error, StandardFilter.undefined_call_error(fun, loc)})

    e in ArgumentError ->
      throw({:filter_error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}})
  end

  # --- Custom filter dispatch (shared between :mg and :liquid) ---

  defp dispatch_custom(nil, _key, _name_str, _args, _loc, _opts, _mode), do: :miss

  defp dispatch_custom({:callback, fun}, key, name_str, args, loc, _opts, mode) do
    str = name_str || Atom.to_string(key)

    case call_custom_entry({:callback, fun, str}, args, loc, [], mode) do
      :error -> :miss
      other -> other
    end
  end

  defp dispatch_custom(table, key, _name_str, args, loc, opts, mode) when is_map(table) do
    case Map.get(table, {key, length(args)}) do
      nil ->
        :miss

      entry ->
        case call_custom_entry(entry, args, loc, opts, mode) do
          :error -> :miss
          other -> other
        end
    end
  end

  defp call_custom_entry(entry, [:empty | rest] = args, loc, opts, :mg) do
    invoke_custom_entry(entry, args, loc, opts)
  rescue
    _ in [ArithmeticError, FunctionClauseError, Protocol.UndefinedError] ->
      invoke_custom_entry(entry, ["" | rest], loc, opts)
  end

  defp call_custom_entry(entry, args, loc, opts, _mode),
    do: invoke_custom_entry(entry, args, loc, opts)

  defp invoke_custom_entry({:custom, fun}, args, loc, _opts) do
    {:ok, call_arity(fun, args)}
  rescue
    e in ArgumentError ->
      {:error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}}

    e in Solid.ArgumentError ->
      {:error, %{e | loc: loc}}

    UndefinedFunctionError ->
      custom_undefined_error(fun, length(args), loc)
  end

  defp invoke_custom_entry({:custom_opts, fun}, args, loc, opts) do
    {:ok, call_arity(fun, args ++ [opts])}
  rescue
    e in ArgumentError ->
      {:error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}}

    e in Solid.ArgumentError ->
      {:error, %{e | loc: loc}}

    UndefinedFunctionError ->
      custom_undefined_error(fun, length(args) + 1, loc)
  end

  defp invoke_custom_entry({:custom_opts_retry, f_opts, f_plain}, args, loc, opts) do
    try do
      {:ok, call_arity(f_opts, args ++ [opts])}
    rescue
      ArgumentError ->
        try do
          {:ok, call_arity(f_plain, args)}
        rescue
          e in ArgumentError ->
            {:error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}}

          e in Solid.ArgumentError ->
            {:error, %{e | loc: loc}}

          UndefinedFunctionError ->
            custom_undefined_error(f_plain, length(args) + 1, loc)
        end

      e in Solid.ArgumentError ->
        {:error, %{e | loc: loc}}

      UndefinedFunctionError ->
        custom_undefined_error(f_opts, length(args) + 1, loc)
    end
  end

  defp invoke_custom_entry({:callback, fun, name_str}, args, loc, _opts) do
    fun.(name_str, args)
  rescue
    e in ArgumentError ->
      {:error, %Solid.ArgumentError{message: Exception.message(e), loc: loc}}

    e in Solid.ArgumentError ->
      {:error, %{e | loc: loc}}

    UndefinedFunctionError ->
      :error
  end

  defp custom_undefined_error(fun, arity, loc) do
    {:module, mod} = Function.info(fun, :module)
    {:name, name} = Function.info(fun, :name)

    if function_exported?(mod, :__info__, 1) do
      case Enum.find(mod.__info__(:functions), &(elem(&1, 0) == name)) do
        {^name, expected_arity} ->
          {:error,
           %Solid.WrongFilterArityError{
             filter: name,
             expected_arity: expected_arity,
             arity: arity,
             loc: loc
           }}

        _ ->
          :error
      end
    else
      :error
    end
  end

  defp call_arity(fun, [a]), do: fun.(a)
  defp call_arity(fun, [a, b]), do: fun.(a, b)
  defp call_arity(fun, [a, b, c]), do: fun.(a, b, c)
  defp call_arity(fun, [a, b, c, d]), do: fun.(a, b, c, d)
  defp call_arity(fun, args), do: apply(fun, args)

  # --- Filter evaluation (:mg mode) ---

  @compile {:inline, argument: 4, mg_call: 7}
  defp argument(
         {:get, [key, field]},
         vars,
         %{settings: {_, :builtin, _, _, _}} = context,
         {key, item}
       ) do
    case item do
      %{^field => v} when not is_struct(item) and plain(v) and not is_nil(v) -> v
      _ -> lookup_builtin_item(item, key, [field], vars, context, false)
    end
  end

  defp argument(expr, vars, context, binding) when is_tuple(expr),
    do: value(expr, vars, context, binding)

  defp argument(literal, _, _, _), do: literal

  # Every call instruction stores its input at index 3. Only a chain
  # needs the consumer to determine whether an intermediate value is usable.
  defp mg_value(expr, vars, context, binding, next, purpose) when call_expr?(elem(expr, 3)) do
    consumer = mg_consumer(expr, next)

    case mg_value(elem(expr, 3), vars, context, binding, consumer, purpose) do
      {input, updated} ->
        with_context(mg_call(expr, input, vars, updated, binding, next, purpose), updated)

      input ->
        mg_call(expr, input, vars, context, binding, next, purpose)
    end
  end

  defp mg_value(expr, vars, context, binding, next, purpose) do
    input = argument(elem(expr, 3), vars, context, binding)
    mg_call(expr, input, vars, context, binding, next, purpose)
  end

  defp mg_consumer({:call, {name, _}, _, _}, :output), do: name
  defp mg_consumer({:call, filter, _, _}, _), do: filter
  defp mg_consumer({:call, {name, _}, _, _, _}, :output), do: name
  defp mg_consumer({:call, filter, _, _, _}, _), do: filter
  defp mg_consumer({:call, {name, _}, _, _, _, _}, :output), do: name
  defp mg_consumer({:call, filter, _, _, _, _}, _), do: filter
  defp mg_consumer(expr, :output), do: elem(expr, 1)
  defp mg_consumer(expr, _), do: {elem(expr, 1), nil}

  # A typed result must also carry any errors from earlier calls.
  defp with_context({_, _} = result, _), do: result
  defp with_context(result, context), do: {result, context}

  # Zero-allocation fast paths when no custom filter table is active.
  defp mg_call(
         {:call, {name, _}, loc, _},
         v,
         _,
         %{settings: {_, _, _, {nil, strict?}, _}} = context,
         _,
         next,
         _purpose
       ) do
    case name do
      :capitalize when is_binary(v) -> Solid.StringHelper.capitalize(v)
      :escape when is_binary(v) -> Solid.HTML.html_escape(v)
      :upcase when is_binary(v) -> Solid.StringHelper.upcase(v)
      :downcase when is_binary(v) -> Solid.StringHelper.downcase(v)
      :size when is_binary(v) -> Solid.StringHelper.grapheme_length(v)
      :size when is_list(v) -> length(v)
      :ceil when is_number(v) -> ceil(v)
      :floor when is_number(v) -> floor(v)
      _ -> mg_filter(name, loc, [v], context, next, strict?)
    end
  end

  defp mg_call({:call, {name, _}, loc, _}, v, _, context, _, next, _purpose) do
    {table, strict?} = filter_config(context)

    case dispatch_custom(table, name, nil, [v], loc, context.matcher_options, :mg) do
      {:ok, result} ->
        {result, context}

      {:error, error, value} ->
        {value, Context.put_errors(context, error)}

      {:error, _} ->
        mg_custom_error(Atom.to_string(name), loc, v, context, strict?)

      :miss ->
        case name do
          :capitalize when is_binary(v) -> Solid.StringHelper.capitalize(v)
          :escape when is_binary(v) -> Solid.HTML.html_escape(v)
          :upcase when is_binary(v) -> Solid.StringHelper.upcase(v)
          :downcase when is_binary(v) -> Solid.StringHelper.downcase(v)
          :size when is_binary(v) -> Solid.StringHelper.grapheme_length(v)
          :size when is_list(v) -> length(v)
          :ceil when is_number(v) -> ceil(v)
          :floor when is_number(v) -> floor(v)
          _ -> mg_filter(name, loc, [v], context, next, strict?)
        end
    end
  end

  # Numeric calendar fields always produce a string for a clock or Unix input.
  defp mg_call(
         {:call, {:date, _}, _, _, format},
         v,
         _,
         %{settings: {_, _, _, {nil, _}, _}},
         _,
         _,
         _purpose
       )
       when v in ["now", "today"] and DateFormat.numeric_format?(format),
       do: DateFormat.local_field(format, :erlang.system_time(:second))

  defp mg_call(
         {:call, {:date, _}, _, _, format},
         v,
         _,
         %{settings: {_, _, _, {nil, _}, _}},
         _,
         _,
         _purpose
       )
       when is_integer(v) and DateFormat.numeric_format?(format),
       do: Solid.Filter.date(v, format)

  defp mg_call(
         {:call, {name, _} = op, loc, _, arg},
         v,
         vars,
         %{settings: {_, _, _, {nil, strict?}, _}} = context,
         binding,
         next,
         _purpose
       ) do
    a = argument(arg, vars, context, binding)

    case fast_binary(op, v, a) do
      :fallback -> mg_filter(name, loc, [v, a], context, next, strict?)
      result -> result
    end
  end

  defp mg_call({:call, {name, _} = op, loc, _, arg}, v, vars, context, binding, next, _purpose) do
    a = argument(arg, vars, context, binding)
    {table, strict?} = filter_config(context)

    case dispatch_custom(table, name, nil, [v, a], loc, context.matcher_options, :mg) do
      {:ok, result} ->
        {result, context}

      {:error, error, value} ->
        {value, Context.put_errors(context, error)}

      {:error, _} ->
        mg_custom_error(Atom.to_string(name), loc, v, context, strict?)

      :miss ->
        case fast_binary(op, v, a) do
          :fallback -> mg_filter(name, loc, [v, a], context, next, strict?)
          result -> result
        end
    end
  end

  defp mg_call(
         {:call, {name, _}, loc, _, a, b},
         v,
         vars,
         %{settings: {_, _, _, {nil, strict?}, _}} = context,
         binding,
         next,
         _purpose
       ) do
    a = argument(a, vars, context, binding)
    b = argument(b, vars, context, binding)

    if name == :slice and is_binary(v) and is_integer(a) and is_integer(b) and b >= 0,
      do: Solid.StringHelper.slice(v, a, b),
      else: mg_filter(name, loc, [v, a, b], context, next, strict?)
  end

  defp mg_call({:call, {name, _}, loc, _, a, b}, v, vars, context, binding, next, _purpose) do
    a = argument(a, vars, context, binding)
    b = argument(b, vars, context, binding)
    {table, strict?} = filter_config(context)

    case dispatch_custom(table, name, nil, [v, a, b], loc, context.matcher_options, :mg) do
      {:ok, result} ->
        {result, context}

      {:error, error, value} ->
        {value, Context.put_errors(context, error)}

      {:error, _} ->
        mg_custom_error(Atom.to_string(name), loc, v, context, strict?)

      :miss ->
        if name == :slice and is_binary(v) and is_integer(a) and is_integer(b) and b >= 0,
          do: Solid.StringHelper.slice(v, a, b),
          else: mg_filter(name, loc, [v, a, b], context, next, strict?)
    end
  end

  defp mg_call({:call_ext, name_str, loc, _}, v, _, context, _, next, purpose) do
    mg_ext(name_str, loc, [v], nil, context, next, purpose)
  end

  defp mg_call({:call_ext, name_str, loc, _, arg}, v, vars, context, binding, next, purpose) do
    a = argument(arg, vars, context, binding)
    mg_ext(name_str, loc, [v, a], nil, context, next, purpose)
  end

  defp mg_call({:call_ext, name_str, loc, _, a, b}, v, vars, context, binding, next, purpose) do
    a = argument(a, vars, context, binding)
    b = argument(b, vars, context, binding)
    mg_ext(name_str, loc, [v, a, b], nil, context, next, purpose)
  end

  defp mg_call(
         {:call_ext_args, name_str, loc, _, arg_exprs, rest_filters},
         v,
         vars,
         context,
         binding,
         next,
         purpose
       ) do
    args = [v | Enum.map(arg_exprs, &argument(&1, vars, context, binding))]
    mg_ext(name_str, loc, args, rest_filters, context, next, purpose)
  end

  defp mg_call(
         {:call_ext_named, name_str, loc, _, pos_exprs, named_pairs, rest_filters},
         v,
         vars,
         context,
         binding,
         next,
         purpose
       ) do
    pos = Enum.map(pos_exprs, &argument(&1, vars, context, binding))
    named = Map.new(named_pairs, fn {k, expr} -> {k, argument(expr, vars, context, binding)} end)
    mg_ext(name_str, loc, [v | pos] ++ [named], rest_filters, context, next, purpose)
  end

  defp mg_ext(name_str, loc, [input | _] = args, rest_filters, context, next, purpose) do
    {table, strict?} = filter_config(context)

    case dispatch_custom(table, name_str, name_str, args, loc, context.matcher_options, :mg) do
      {:ok, result} ->
        {result, context}

      {:error, error, value} ->
        {value, Context.put_errors(context, error)}

      {:error, _} ->
        mg_custom_error(name_str, loc, input, context, strict?)

      :miss ->
        effective_next =
          if rest_filters != nil and match?([[%_{} | _], _ | _], args) do
            Solid.MGFilter.consumer(
              name_str,
              args,
              rest_filters,
              purpose,
              context.matcher_options
            )
          else
            next
          end

        mg_filter(name_str, loc, args, context, effective_next, strict?)
    end
  end

  # Match StandardFilter.dispatch/5 in MG mode: a custom filter error does not
  # fall through to built-in filters; it becomes UndefinedFilterError when strict
  # or passes the input through unchanged when permissive.
  defp mg_custom_error(name_str, loc, input, context, true) do
    error = %Solid.UndefinedFilterError{loc: Solid.Parser.filter_location(loc), filter: name_str}
    {input, Context.put_errors(context, error)}
  end

  defp mg_custom_error(_name_str, _loc, input, context, false), do: {input, context}

  defp mg_filter(name, loc, [input | _] = args, context, next, strict?) do
    result =
      if is_atom(name),
        do: Solid.MGFilter.run(name, args, context.matcher_options, next),
        else: Solid.MGFilter.call(name, args, context.matcher_options, next)

    case result do
      {:ok, value} ->
        {value, context}

      :error when strict? ->
        name_str = if is_atom(name), do: Atom.to_string(name), else: name

        error = %Solid.UndefinedFilterError{
          loc: Solid.Parser.filter_location(loc),
          filter: name_str
        }

        {input, Context.put_errors(context, error)}

      :error ->
        {input, context}

      :fallback ->
        name_str = if is_atom(name), do: Atom.to_string(name), else: name

        case StandardFilter.apply(name_str, args, loc, context.matcher_options, :builtin) do
          {:ok, value} ->
            {value, context}

          {:error, error, value} ->
            error = %{error | loc: Solid.Parser.filter_location(loc)}
            {value, Context.put_errors(context, error)}

          {:error, error} ->
            error = %{error | loc: Solid.Parser.filter_location(loc)}
            {input, Context.put_errors(context, error)}
        end
    end
  end

  # --- :builtin lookup ---

  defp lookup_builtin(virtual?, key, [_], vars, context, binding)
       when binding != :include do
    case binding do
      {^key, item} ->
        if plain(item) and not is_nil(item),
          do: item,
          else: lookup_builtin_item(item, key, [], vars, context, virtual?)

      _ ->
        with nil <- read_builtin(context.iteration_vars, key, context, virtual?),
             nil <- read_builtin(vars, key, context, virtual?),
             do: read_builtin(context.counter_vars, key, context, virtual?)
    end
  end

  defp lookup_builtin(virtual?, key, [key | path], args, context, :include) do
    if key == "parent" do
      access_default(context.counter_vars, path, context)
    else
      cond do
        is_map_key(context.iteration_vars, key) ->
          access_default(:erlang.map_get(key, context.iteration_vars), path, context)

        is_map_key(context.vars, key) ->
          access_default(:erlang.map_get(key, context.vars), path, context)

        is_map_key(args, key) ->
          case {:erlang.map_get(key, args), path} do
            {item, [field]}
            when not is_struct(item) and plain(:erlang.map_get(field, item)) ->
              :erlang.map_get(field, item)

            {item, _} ->
              access_default(item, path, context)
          end

        true ->
          case context.counter_vars do
            %{^key => value} when path == [] and is_binary(value) -> value
            %{^key => value} -> access_default(value, path, context)
            _ when virtual? -> nil
            _ -> nil
          end
      end
    end
  end

  defp lookup_builtin(virtual?, key, [key | path], vars, context, {key, item}) do
    lookup_builtin_item(item, key, path, vars, context, virtual?)
  end

  defp lookup_builtin(virtual?, key, [key, field] = keys, vars, context, _binding) do
    path = [field]

    case context.iteration_vars do
      %{^key => %{^field => value} = item}
      when not is_struct(item) and plain(value) and not is_nil(value) ->
        value

      %{^key => item} ->
        lookup_builtin_item(item, key, path, vars, context, virtual?)

      _ ->
        lookup_builtin_vars(key, path, keys, vars, context, virtual?)
    end
  end

  defp lookup_builtin(virtual?, key, [key | path] = keys, vars, context, _binding) do
    case context.iteration_vars do
      %{^key => item} -> lookup_builtin_item(item, key, path, vars, context, virtual?)
      _ -> lookup_builtin_vars(key, path, keys, vars, context, virtual?)
    end
  end

  defp read_builtin(data, key, context, virtual?) do
    case data do
      %{^key => value} when plain(value) -> value
      %{^key => value} -> access_default(value, [], context)
      _ when virtual? -> nil
      _ -> nil
    end
  end

  defp read_counter(data, key, %{settings: {_, :builtin, _, _, _}} = context),
    do: read_builtin(data, key, context, false)

  defp read_counter(_data, key, context) do
    case Context.get_counter(context, [key]) do
      nil -> nil
      value -> value
    end
  end

  defp lookup_builtin_item(item, key, path, vars, context, virtual?) do
    case scoped_default(item, path, context) do
      :next -> lookup_builtin_vars(key, path, [key | path], vars, context, virtual?)
      {:ok, value} -> value
    end
  end

  defp lookup_builtin_vars(key, path, keys, vars, context, _virtual?) do
    case vars do
      %{^key => item} ->
        case scoped_default(item, path, context) do
          :next -> fetch_default(context.counter_vars, key, path, keys, context)
          {:ok, value} -> value
        end

      _ ->
        fetch_default(context.counter_vars, key, path, keys, context)
    end
  end

  defp scoped_default(item, [field], _)
       when not is_struct(item) and plain(:erlang.map_get(field, item)) do
    case :erlang.map_get(field, item) do
      nil -> :next
      value -> {:ok, value}
    end
  end

  defp scoped_default(item, keys, context) do
    case Builtins.lookup(item, keys, context.matcher_options, context.render_mode) do
      {:ok, nil} -> :next
      {:ok, value} -> {:ok, value}
      {:error, {:protocol_not_implemented, _}} when context.render_mode != :mg -> {:ok, nil}
      _ -> :next
    end
  end

  defp fetch_default(data, key, path, _keys, context) do
    case data do
      %{^key => value} -> access_default(value, path, context)
      _ -> nil
    end
  end

  defp access_default([first | _], [0], _) when plain(first), do: first
  defp access_default(value, [], _) when plain(value), do: value

  defp access_default(data, [key], _)
       when not is_struct(data) and plain(:erlang.map_get(key, data)),
       do: :erlang.map_get(key, data)

  defp access_default(data, [key | keys], context)
       when is_map_key(data, key) and not is_struct(data),
       do: access_default(:erlang.map_get(key, data), keys, context)

  defp access_default(value, keys, context) do
    case Builtins.lookup(value, keys, context.matcher_options, context.render_mode) do
      {:ok, result} -> result
      _ -> nil
    end
  end

  # --- :fast_scopes lookup (opt-in: is_map_key on local scopes, host matcher only on root/non-plain) ---

  defp lookup_fast_scopes(virtual?, key, [key | path] = keys, vars, context, binding) do
    opts =
      if virtual? and context.render_mode == :mg,
        do: [{Builtins, :mg} | context.matcher_options],
        else: context.matcher_options

    first_res =
      case binding do
        {^key, item} -> fast_scope_value(item, path, opts, context)
        _ -> :next
      end

    with :next <- first_res,
         :next <- fast_scope_map(context.iteration_vars, key, path, opts, context),
         :next <- fast_scope_map(vars, key, path, opts, context) do
      case context.registers do
        %{{Context, :include_bindings} => bindings}
        when key != "parent" and is_map_key(bindings, key) ->
          fast_include_value(:erlang.map_get(key, bindings), path, opts, context)

        %{{Context, :parent_bindings} => parent} when key == "parent" ->
          fast_parent(parent, path, opts, context)

        _ ->
          fast_root(context.counter_vars, keys, opts, context)
      end
    else
      {:ok, value} -> value
      :stop -> nil
    end
  end

  defp fast_scope_map(scope, key, path, opts, context) do
    case scope do
      %{^key => item} -> fast_scope_value(item, path, opts, context)
      _ -> :next
    end
  end

  defp fast_scope_value(item, [], _opts, _context) when plain(item) do
    if is_nil(item), do: :next, else: {:ok, item}
  end

  defp fast_scope_value(item, [field], _opts, _context)
       when not is_struct(item) and is_map_key(item, field) and
              plain(:erlang.map_get(field, item)) do
    case :erlang.map_get(field, item) do
      nil -> :next
      value -> {:ok, value}
    end
  end

  defp fast_scope_value(item, [field | rest], opts, context)
       when not is_struct(item) and is_map_key(item, field) do
    fast_scope_value(:erlang.map_get(field, item), rest, opts, context)
  end

  defp fast_scope_value(item, path, opts, context) do
    case resolve_value(item, path, opts, context) do
      {:ok, nil} -> :next
      {:ok, value} -> {:ok, value}
      {:error, {:protocol_not_implemented, _}} when context.render_mode != :mg -> :stop
      _ -> :next
    end
  end

  defp fast_include_value(item, [], _opts, _context) when plain(item), do: item

  defp fast_include_value(item, [field], _opts, _context)
       when not is_struct(item) and is_map_key(item, field) and
              plain(:erlang.map_get(field, item)),
       do: :erlang.map_get(field, item)

  defp fast_include_value(item, [field | rest], opts, context)
       when not is_struct(item) and is_map_key(item, field),
       do: fast_include_value(:erlang.map_get(field, item), rest, opts, context)

  defp fast_include_value(item, path, opts, context) do
    case resolve_value(item, path, opts, context) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp fast_parent(parent, [], _opts, context) do
    if is_map(context.counter_vars) and not is_struct(context.counter_vars),
      do: Map.merge(context.counter_vars, parent),
      else: Map.put(parent, "parent", context.counter_vars)
  end

  defp fast_parent(parent, [sub | _] = path, opts, context) when is_map_key(parent, sub) do
    fast_include_value(parent, path, opts, context)
  end

  defp fast_parent(_parent, ["parent" | rest], opts, %{counter_vars: data} = context)
       when is_struct(data) do
    fast_root(data, rest, opts, context)
  end

  defp fast_parent(_parent, _path, _opts, %{counter_vars: data}) when is_struct(data), do: nil

  defp fast_parent(_parent, path, opts, context),
    do: fast_root(context.counter_vars, path, opts, context)

  defp fast_root(data, keys, opts, context) do
    result =
      case context do
        %{matcher_module: Solid.Matcher, map_matcher: impl}
        when impl not in [nil, :builtin, :fallback] and is_map(data) and not is_struct(data) ->
          ask_map(impl, data, keys, opts)

        %{matcher_module: Solid.Matcher} ->
          ask_non_map(data, keys, opts, context)

        %{matcher_module: mod} ->
          Builtins.resolve(mod, data, keys, opts)
      end

    case result do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp resolve_value(item, keys, opts, %{matcher_module: Solid.Matcher} = context),
    do: ask_non_map(item, keys, opts, context)

  defp resolve_value(item, keys, opts, %{matcher_module: mod}),
    do: Builtins.resolve(mod, item, keys, opts)

  # --- :mg_host lookup (exact MG matcher call order & empty-scope semantics) ---

  defp lookup_mg_host(virtual?, key, keys, vars, context, binding) do
    opts =
      if virtual?,
        do: [{Builtins, :mg} | context.matcher_options],
        else: context.matcher_options

    case binding do
      {^key, item} ->
        case ask_non_map(item, tl(keys), opts, context) do
          {:ok, value} when not is_nil(value) -> value
          _ -> search_mg_scopes(key, keys, vars, context, opts)
        end

      _ ->
        search_mg_scopes(key, keys, vars, context, opts)
    end
  end

  defp search_mg_scopes(key, keys, vars, context, opts) do
    with nil <- ask_mg_scope(:iteration_vars, context.iteration_vars, key, keys, opts, context),
         nil <- ask_mg_scope(:vars, vars, key, keys, opts, context),
         do: ask_mg_scope(:counter_vars, context.counter_vars, key, keys, opts, context)
  end

  defp ask_mg_scope(scope, data, key, keys, opts, context) do
    result =
      case context do
        %{matcher_module: Solid.Matcher, map_matcher: impl}
        when impl not in [nil, :builtin, :fallback] and is_map(data) and not is_struct(data) ->
          ask_map(impl, data, keys, opts)

        %{matcher_module: Solid.Matcher, map_matcher: :builtin}
        when is_map(data) and not is_struct(data) ->
          if is_map_key(data, key),
            do: Solid.Matcher.Default.Map.match(data, keys, opts),
            else: {:error, :not_found}

        %{matcher_module: Solid.Matcher, map_matcher: :fallback}
        when scope in [:iteration_vars, :vars] and is_map(data) and not is_struct(data) ->
          if is_map_key(data, key),
            do: Solid.Matcher.Default.Map.match(data, keys, opts),
            else: {:error, :not_found}

        %{matcher_module: Solid.Matcher} ->
          ask_non_map(data, keys, opts, context)

        %{matcher_module: mod} ->
          if scope in [:iteration_vars, :vars] and is_map(data) and not is_struct(data) and
               not is_map_key(data, key) and not Builtins.accepts_options?(mod) do
            {:error, :not_found}
          else
            Builtins.resolve(mod, data, keys, opts)
          end
      end

    case result do
      {:ok, value} -> value
      _ -> nil
    end
  end

  # --- :liquid_host lookup (exact Liquid scope guard & protocol_not_implemented semantics) ---

  defp lookup_liquid_host(key, keys, vars, context, binding) do
    opts = context.matcher_options

    first =
      case binding do
        {^key, item} ->
          case resolve_value(item, tl(keys), opts, context) do
            {:ok, nil} -> :nil_found
            {:ok, value} -> {:ok, value}
            {:error, {:protocol_not_implemented, _}} -> :stop
            _ -> :next
          end

        _ ->
          :next
      end

    case first do
      {:ok, value} ->
        value

      :stop ->
        nil

      _ ->
        with :next <-
               ask_liquid_scope(:iteration_vars, context.iteration_vars, key, keys, opts, context),
             :next <- ask_liquid_scope(:vars, vars, key, keys, opts, context),
             :next <-
               ask_liquid_scope(:counter_vars, context.counter_vars, key, keys, opts, context) do
          nil
        else
          {:ok, value} -> value
          :stop -> nil
        end
    end
  end

  defp ask_liquid_scope(scope, data, key, keys, opts, context) do
    guarded? =
      scope in [:iteration_vars, :vars] or
        case context do
          %{matcher_module: Solid.Matcher, map_matcher: :builtin} -> true
          _ -> false
        end

    result =
      if guarded? and is_map(data) and not is_struct(data) and not is_map_key(data, key) do
        {:error, :not_found}
      else
        case context do
          %{matcher_module: Solid.Matcher} -> ask_non_map(data, keys, opts, context)
          %{matcher_module: mod} -> Builtins.resolve(mod, data, keys, opts)
        end
      end

    case result do
      {:ok, nil} -> :next
      {:ok, value} -> {:ok, value}
      {:error, {:protocol_not_implemented, _}} -> :stop
      _ -> :next
    end
  end

  @compile {:inline, ask_map: 4, ask_non_map: 4}
  defp ask_map(Solid.Matcher.Map, data, keys, opts), do: Solid.Matcher.Map.match(data, keys, opts)
  defp ask_map(impl, data, keys, opts), do: impl.match(data, keys, opts)

  defp ask_non_map(%struct{} = data, keys, opts, context) do
    case struct_matcher(context) do
      {^struct, impl} -> impl.match(data, keys, opts)
      _ -> Builtins.lookup(data, keys, opts)
    end
  end

  defp ask_non_map(data, keys, opts, _context), do: Builtins.lookup(data, keys, opts)
end
