defmodule Solid.Tags.IncludeTag do
  @moduledoc """
  Renders a partial with access to the caller's variables.

  The deprecated `include` tag accepts a literal or dynamic template name,
  named arguments, and an optional `with` or `for` binding. Prefer `render`
  for new templates that need an isolated scope.
  """

  alias Solid.{Argument, Context, Lexer, Parser, Partial}

  @type t :: %__MODULE__{
          loc: Parser.Loc.t(),
          template: Argument.t(),
          arguments: [{binary(), Argument.t()}],
          binding: {binary(), Argument.t(), binary() | nil} | nil
        }

  @enforce_keys [:loc, :template]
  defstruct [:loc, :template, :binding, arguments: []]

  @behaviour Solid.Tag

  @impl true
  def parse("include", loc, context) do
    with {:ok, tokens, context} <- Lexer.tokenize_tag_end(context),
         {:ok, template, rest} <- Argument.parse(tokens),
         {:ok, args, binding} <- arguments(rest, [], nil) do
      tag = %__MODULE__{loc: loc, template: template, arguments: args, binding: binding}
      {:ok, tag, context}
    end
  end

  defp arguments([{:end, _}], args, binding), do: {:ok, Enum.reverse(args), binding}
  defp arguments([{:comma, _} | rest], args, binding), do: argument(rest, args, binding)
  defp arguments(tokens, args, binding), do: argument(tokens, args, binding)

  defp argument([{:identifier, _, key}, {:colon, _} | rest], args, binding) do
    with {:ok, value, rest} <- Argument.parse(rest) do
      arguments(rest, [{key, value} | args], binding)
    end
  end

  # Accept a binding before or after the named arguments.
  defp argument([{:identifier, _, kind} | rest], args, nil) when kind in ["with", "for"] do
    with {:ok, source, rest} <- Argument.parse(rest) do
      case rest do
        [{:identifier, _, "as"}, {:identifier, _, name} | tail] ->
          arguments(tail, args, {kind, source, name})

        _ ->
          arguments(rest, args, {kind, source, nil})
      end
    end
  end

  defp argument(tokens, _, _) do
    {:error, "Expected named arguments, 'with' or 'for'", Parser.meta_head(tokens)}
  end

  defimpl Solid.Renderable do
    defdelegate render(tag, context, options), to: Solid.Tags.IncludeTag
  end

  @impl true
  def render(tag, context, options) do
    {:ok, name, context} = Argument.get(tag.template, context, [], options)

    if is_binary(name) do
      {args, context} = Partial.bindings(tag.arguments, context, options, base(context))
      {rows, context} = bindings(tag.binding, name, args, context, options)

      render_partial(name, rows, tag.loc, context, options)
    else
      invalid_name(tag, context)
    end
  end

  # A plan finds the parent by itself. A scope needs it, and adding it last
  # would copy the map once more.
  defp base(%{partials: {_, _, _, _}}), do: %{}
  defp base(%{partials: {_, _, _}}), do: %{}
  defp base(context), do: %{"parent" => context.counter_vars}

  defp invalid_name(_tag, %{render_mode: :mg} = context) do
    {[],
     Context.put_errors(
       context,
       ArgumentError.exception("Illegal template name in tag 'include'")
     )}
  end

  defp invalid_name(tag, context) do
    error = %Solid.ArgumentError{
      message: "Argument error in tag 'include' - Illegal template name",
      loc: tag.loc
    }

    {Exception.message(error), Context.put_errors(context, error)}
  end

  @doc false
  def render_partial(name, rows, loc, context, options, mode \\ :reuse) do
    case Partial.load(name, loc, context, options, mode) do
      {:ok, template, context, options} ->
        render_rows(rows, template, context, options)

      {:error, output, context} ->
        {output, context}
    end
  end

  defp render_rows(args, text, context, _) when is_map(args) and is_binary(text) and text != "",
    do: {[[Solid.Renderer.text(text, context.render_mode)]], context}

  defp render_rows(args, {:inline, entries}, context, options) when is_map(args) do
    case context.settings do
      {_, mode, _, _, _} when mode != :builtin ->
        {row, context} = row(args, {:plan, entries}, context, options)
        {[row], context}

      _ ->
        {text, context} = Solid.Renderer.render_include(entries, args, context, options)
        {[text], context}
    end
  end

  defp render_rows(args, template, context, options) when is_map(args) do
    {row, context} = row(args, template, context, options)
    {[row], context}
  end

  defp render_rows({items, key, args}, {:inline, entries}, context, options) do
    case context.settings do
      {_, mode, _, _, _} when mode != :builtin ->
        render_rows({items, key, args}, {:plan, entries}, context, options)

      _ ->
        {binding, vars} = row_scope(key, args, context)

        inner = %Context{
          counter_vars: vars,
          matcher_options: options,
          render_mode: context.render_mode
        }

        {rows, inner} = Solid.Renderer.render_rows(items, binding, entries, inner, options)
        {rows, Context.put_errors(context, inner.errors)}
    end
  end

  # A custom matcher or parser needs the full template. Choose the render
  # options once, then start each item from the same immutable context.
  defp render_rows({[_ | _] = items, key, args}, %Solid.Template{} = template, context, options)
       when context.render_mode == :mg and not is_struct(context.vars) and
              not is_struct(context.iteration_vars) do
    {binding, vars} = row_scope(key, args, context)
    {entries, base} = Solid.RenderPlan.start(template, vars, options, :mg)

    Enum.map_reduce(items, context, fn item, context ->
      inner = if binding, do: %{base | counter_vars: Map.put(vars, binding, item)}, else: base
      {text, inner} = Solid.Renderer.render_root(entries, inner, base.matcher_options)
      {text, Context.put_errors(context, inner.errors)}
    end)
  end

  defp render_rows({items, key, args}, template, context, options) do
    Enum.map_reduce(items, context, fn item, context ->
      row(Map.put(args, key, item), template, context, options)
    end)
  end

  defp row(_args, text, context, options) when is_binary(text),
    do: Partial.render(text, nil, context, options)

  defp row(args, template, context, options) do
    Partial.render(template, include_vars(args, context), context, options)
  end

  # Pass the item separately unless an assign, an enclosing loop or parent shadows it.
  defp row_scope(key, args, context) do
    vars = include_vars(args, context)

    if key == "parent" or is_map_key(context.vars, key) or
         is_map_key(context.iteration_vars, key) do
      {nil, vars}
    else
      {key, Map.delete(vars, key)}
    end
  end

  defp include_vars(args, context) do
    # MG host matchers follow "parent" themselves. Copying the caller's
    # input here would leak outer arguments and turn a scope into a struct.
    locals =
      if context.render_mode == :mg and
           (is_struct(context.counter_vars) or not Context.builtin_scope?(context)) do
        args
      else
        Map.merge(context.counter_vars, args)
      end

    locals
    |> merge_nonempty(context.vars)
    |> merge_nonempty(context.iteration_vars)
    |> put_parent(context.counter_vars)
  end

  defp merge_nonempty(left, right) when map_size(right) == 0, do: left
  defp merge_nonempty(left, right) when map_size(left) == 0, do: right
  defp merge_nonempty(left, right), do: Map.merge(left, right)

  defp put_parent(%{"parent" => current} = merged, parent) when current === parent, do: merged
  defp put_parent(merged, parent), do: Map.put(merged, "parent", parent)

  defp bindings(nil, _name, args, context, _options), do: {args, context}

  defp bindings({kind, source, key}, name, args, context, options) do
    {:ok, value, context} = Partial.binding(key && kind, source, context, options)
    key = key || Path.basename(name)

    if kind == "for" and is_list(value) do
      {{value, key, args}, context}
    else
      {Map.put(args, key, value), context}
    end
  end
end
