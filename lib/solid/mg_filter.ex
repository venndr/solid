defmodule Solid.MGFilter do
  @moduledoc false

  # Names and arities are part of the MG contract. In particular a filter
  # added by Liquid (or a new arity such as sort/2) used to be an identity
  # operation, with an UndefinedFilterError in strict mode.
  @filters (for {name, arity} <- Solid.Filter.__info__(:functions),
                name not in [:apply, :__struct__],
                into: %{} do
              {{Atom.to_string(name), arity}, Function.capture(Solid.Filter, name, arity)}
            end)

  # The old renderer joined flattened lists with String.Chars. A list of
  # maps or tuples, for example, could pass through a filter but would then
  # raise on output. Keep Liquid's handling of those collections.
  def printable?([head | tail]) do
    element_printable?(head) and printable?(tail)
  end

  def printable?([]), do: true
  def printable?(value) when is_map(value) and not is_struct(value), do: true
  def printable?(value), do: element_printable?(value)

  defp element_printable?(value) when is_binary(value) or is_number(value) or is_atom(value),
    do: true

  defp element_printable?(value) when is_list(value), do: printable?(value)
  defp element_printable?(value), do: String.Chars.impl_for(value) != nil

  # Whether the old filter result could be used depends on its consumer.
  # A list of maps can be counted or tested in a condition, even though
  # printing it or passing it to join would have raised.
  defp usable?(value, _) when is_binary(value), do: true
  defp usable?(_, :value), do: true
  defp usable?(value, :output) when is_number(value) or is_atom(value), do: true
  defp usable?(value, :output), do: printable?(value)

  # When a text conversion fails, MG can still count, test or assign the
  # original collection. Keep Liquid's fallback if the result must instead
  # be printed directly. A join always needs printable elements.
  defp usable?(value, {name, _}), do: intermediate?(value, name)
  defp usable?(value, %Solid.Filter{function: name}), do: intermediate?(value, name)

  defp usable?(value, name) when is_atom(name), do: usable?(value, Atom.to_string(name))

  defp usable?(value, "size"), do: is_list(value)

  defp usable?(value, name) when name in ~w(append capitalize downcase join prepend split upcase),
    do: element_printable?(value)

  defp usable?(value, name) when name in ~w(default escape escape_once url_encode url_decode),
    do: printable?(value)

  defp usable?(_, _), do: true

  defp intermediate?(value, name) when is_list(value) and name not in ["join", :join], do: true
  defp intermediate?(value, name), do: usable?(value, name)

  @properties ~w(compact map sort sort_natural uniq where reject has find find_index)
  # Resolve fixed-arity MG calls at compile time. Property filters and optional
  # arities still need the caller’s options.
  for {{name, arity}, fun} <- @filters,
      not is_map_key(@filters, {name, arity + 1}),
      arity == 1 or name not in @properties do
    args = List.duplicate(Macro.var(:_, nil), arity)
    def call(unquote(name), unquote(args) = args, _, next), do: invoke(unquote(fun), args, next)
  end

  def call(name, [input | _] = args, opts, next) do
    arity = length(args)
    fun = Map.get(@filters, {name, arity})

    cond do
      # For typed assignments, a missing Access callback was a filter
      # error. Keep Liquid's matcher path for output and new filters.
      name in @properties and arity > 1 and (next != :value or is_nil(fun)) and
          matched_structs?(input) ->
        :fallback

      is_nil(fun) ->
        missing(input, next)

      # With no custom module, MG tried the options arity first. An
      # ArgumentError or UndefinedFunctionError retried the shorter form.
      is_map_key(@filters, {name, arity + 1}) and !opts[:custom_filters] ->
        case invoke(Map.fetch!(@filters, {name, arity + 1}), args ++ [opts], next) do
          :error -> invoke(fun, args, next)
          result -> result
        end

      true ->
        invoke(fun, args, next)
    end
  end

  defp matched_structs?([%_{} = item | _]),
    do: Solid.Matcher.impl_for(item) not in [Solid.Matcher.Any, nil]

  defp matched_structs?(_), do: false

  defp invoke(fun, [input | _] = args, next) do
    result = apply(fun, args)

    if usable?(result, next), do: {:ok, result}, else: :fallback
  rescue
    # MG treated these as a missing filter. Other unsupported input types
    # raised before MG could produce a result, so try the newer implementation.
    _ in [ArgumentError, UndefinedFunctionError] ->
      missing(input, next)

    _ in [
      ArithmeticError,
      BadMapError,
      FunctionClauseError,
      MatchError,
      Protocol.UndefinedError,
      Solid.ArgumentError
    ] ->
      :fallback
  end

  defp missing(input, next) do
    if usable?(input, next), do: :error, else: :fallback
  end
end
