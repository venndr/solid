defmodule Solid.RenderPlan do
  @moduledoc false

  alias Solid.{Filter, Matcher, Tag}

  # Only capture known functions. In MG a filter of arity n+1 gets first
  # refusal with the render options appended, so let normal dispatch handle
  # overloaded arities. External captures also work with the ~LIQUID sigil.
  @exports Filter.__info__(:functions)
  @filters (for {name, arity} <- @exports,
                arity in 1..3,
                name != :apply,
                {name, arity + 1} not in @exports,
                into: %{} do
              {{Atom.to_string(name), arity}, Function.capture(Filter, name, arity)}
            end)
  @names Map.new(@exports, fn {name, _} -> {name, true} end)

  def compile(text: _), do: nil
  def compile(entries) when is_list(entries), do: body(entries)
  def compile(_), do: nil

  # A caller can replace the Map implementation even when using Solid.Matcher.
  # Check the implementation, not just the name of the protocol. Templates
  # serialized before plans existed still have a usable parsed_template.
  def select(%{plan: plan, parsed_template: tree}, %{matcher_module: Matcher} = context, opts)
      when is_list(plan) and is_map(context.counter_vars) and not is_struct(context.counter_vars) do
    if options?(opts) and builtin_map?(), do: plan, else: tree
  end

  def select(template, _context, _opts), do: template.parsed_template

  defp builtin_map? do
    impl = Matcher.impl_for(%{})

    function_exported?(impl, :__solid_builtin__, 0) or
      (Code.ensure_loaded?(impl) and function_exported?(impl, :__solid_builtin__, 0))
  end

  defp options?([]), do: standard_filters?(Application.get_env(:solid, :custom_filters, Filter))

  defp options?(opts) do
    opts[:strict_variables] in [false, nil] and opts[:strict_filters] in [false, nil] and
      not Keyword.has_key?(opts, :scopes) and not Keyword.has_key?(opts, :filters) and
      standard_filters?(
        opts[:custom_filters] || Application.get_env(:solid, :custom_filters, Filter)
      )
  end

  defp standard_filters?(Filter), do: true

  defp standard_filters?(module) when is_atom(module) do
    function_exported?(module, :__info__, 1) and
      not Enum.any?(module.__info__(:functions), fn {name, _} -> is_map_key(@names, name) end)
  end

  defp standard_filters?(_), do: false

  defp body(entries), do: :lists.map(&entry/1, entries)

  defp entry({:object, [argument: arg, filters: filters]} = raw),
    do: output(:out, arg, filters, raw)

  defp entry({:tag, [{Tag.Echo, [argument: arg, filters: filters]}]} = raw),
    do: output(:echo, arg, filters, raw)

  defp entry({:tag, [{Tag.Assign, [field: [name], argument: arg, filters: filters]}]} = raw),
    do: output({:set, name}, arg, filters, raw)

  defp entry({:tag, [{Tag.Capture, [field: [name], result: entries]}]}),
    do: {:capture, name, body(entries)}

  defp entry({:tag, [{Tag.Raw, raw}]}), do: {:text, [raw]}
  defp entry({:tag, [{Tag.Comment, _}]}), do: {:text, []}

  defp entry({:tag, [{Tag.Counter, [{op, default}, {:field, [key]}]}]}) when key != "size",
    do: {:counter, key, op, default}

  defp entry({:tag, [{Tag.Cycle, cycle}]}), do: {:cycle, cycle}

  defp entry({:tag, [{Tag.If, [{kind, exp}, {:elsif_exps, elsifs} | other]}]} = raw) do
    clauses = [{kind, exp} | elsifs]

    case conditional(clauses, other) do
      :fallback -> raw
      branch -> branch
    end
  end

  defp entry({:tag, [{Tag.Case, [{:case_exp, [arg]}, {:whens, choices} | other]}]}) do
    {:case, argument(arg), Map.new(choices, fn {k, v} -> {k, body(v)} end), otherwise(other)}
  end

  defp entry(
         {:tag,
          [
            {Tag.For,
             [
               {:field, [key]},
               {:enumerable, [source]},
               {:parameters, params},
               {:result, entries} | other
             ]}
          ]}
       ) do
    entries = body(entries)
    result = if key != "forloop" and simple?(entries), do: {:items, entries}, else: entries
    {:loop, key, argument(source), params, result, otherwise(other)}
  end

  # A custom tag always sees the unchanged tag data and render options.
  defp entry(raw), do: raw

  # Only skip per-row metadata when no instruction can see it. Dynamic
  # references, custom tags, nested loops and partials take the general path.
  defp simple?(entries) when is_list(entries), do: Enum.all?(entries, &simple?/1)
  defp simple?(nil), do: true
  defp simple?({:text, _}), do: true
  defp simple?({:literal, _}), do: true
  defp simple?({:get, key, _}), do: key != "forloop"
  defp simple?({op, expr}) when op in [:out, :echo], do: simple?(expr)
  defp simple?({{:set, _}, expr}), do: simple?(expr)
  defp simple?({:call, _, arg}), do: simple?(arg)
  defp simple?({:call, _, a, b}), do: simple?(a) and simple?(b)
  defp simple?({:call, _, a, b, c}), do: simple?(a) and simple?(b) and simple?(c)
  defp simple?({:compare, a, _, b}), do: simple?(a) and simple?(b)

  defp simple?({:branch, test, _, yes, no}),
    do: simple?(test) and simple?(yes) and simple?(no)

  defp simple?(_), do: false

  defp otherwise([]), do: nil
  defp otherwise(else_exp: [result: entries]), do: body(entries)

  defp conditional([], other), do: otherwise(other)

  defp conditional([{kind, [expression: [test], result: entries]} | rest], other) do
    with test when test != :fallback <- condition(test),
         tail when tail != :fallback <- conditional(rest, other) do
      {:branch, test, kind == :unless_exp, body(entries), tail}
    end
  end

  defp conditional(_, _), do: :fallback

  defp condition(arg1: left, op: [op], arg2: right) do
    with a when a != :fallback <- condition(left),
         b when b != :fallback <- condition(right) do
      {:compare, a, op, b}
    end
  end

  defp condition(argument: [arg], filters: filters), do: filters(filters, argument(arg))

  defp output(op, [arg], filters, raw) do
    case filters(filters, argument(arg)) do
      :fallback -> raw
      expr -> {op, expr}
    end
  end

  defp argument({:range, [first: first, last: last]}), do: {:range, bound(first), bound(last)}

  defp argument({:value, value}), do: {:literal, value}

  defp argument({:field, [key | tail] = path}) do
    if key == "size" or Enum.any?(tail, &match?({:reference, _}, &1)),
      do: {:path, path},
      else: {:get, key, tail}
  end

  defp bound(value) when is_integer(value), do: {:literal, value}
  defp bound(field), do: argument(field)

  defp filters([], input), do: input

  defp filters([{:filter, [name, {:arguments, args}]} | rest], input) do
    with false <- match?([named_arguments: _], args),
         {:ok, fun} <- Map.fetch(@filters, {name, 1 + length(args)}) do
      call =
        case args do
          [] -> {:call, fun, input}
          [a] -> {:call, fun, input, argument(a)}
          [a, b] -> {:call, fun, input, argument(a), argument(b)}
        end

      filters(rest, call)
    else
      _ -> :fallback
    end
  end
end
