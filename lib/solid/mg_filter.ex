defmodule Solid.MGFilter do
  @moduledoc false

  # Names and arities are part of the MG contract. In particular a filter
  # added by Liquid (or a new arity such as sort/2) used to be an identity
  # operation, with an UndefinedFilterError in strict mode.
  @filters (for {name, arity} <- Solid.Filter.__info__(:functions),
                name not in [:apply, :__struct__],
                into: %{} do
              {{name, arity}, Function.capture(Solid.Filter, name, arity)}
            end)

  @names Map.new(@filters, fn {{name, _}, _} -> {Atom.to_string(name), name} end)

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

  # Legacy where/2 looks for the key in the map itself, even on a struct.
  def consumer("where", [[%_{} | _], _], _, _, _), do: :value

  # A bare find assignment can be dereferenced as a single record. The
  # old list would have raised on that access, so retain the host lookup.
  def consumer("find", [[%_{} | _], _ | _], [], :value, _), do: :output

  def consumer(name, [[%_{} | _], _ | _], filters, purpose, opts) when name in @properties do
    custom = opts[:custom_filters] || Application.get_env(:solid, :custom_filters)
    property_consumer(filters, purpose, custom)
  end

  def consumer(_, _, [], purpose, _), do: purpose
  def consumer(_, _, [filter], :output, _), do: filter.function
  def consumer(_, _, [filter | _], _, _), do: filter

  # A list of structs can survive a failed property access in MG if
  # it is stored, tested or counted. Printing or joining it could raise.
  defp property_consumer([], purpose, _), do: purpose

  defp property_consumer([%{function: name} | _], _, _)
       when name in ~w(size plus minus round date at_most), do: :value

  defp property_consumer([%{function: name} | _], _, _)
       when name in ~w(join times divided_by remove), do: :output

  defp property_consumer([filter | rest], purpose, custom) do
    if custom_only?(filter, custom), do: :value, else: property_consumer(rest, purpose, custom)
  end

  # A host-only filter can consume the list directly. Check its exported
  # arities without calling application code or interning template input.
  defp custom_only?(filter, module) when is_atom(module) and module != nil do
    if not is_map_key(@names, filter.function) and Code.ensure_loaded?(module) do
      name = String.to_existing_atom(filter.function)
      arity = 1 + length(filter.positional_arguments) + min(map_size(filter.named_arguments), 1)
      function_exported?(module, name, arity) or function_exported?(module, name, arity + 1)
    end
  rescue
    ArgumentError -> false
  end

  defp custom_only?(_, _), do: false

  # Resolve fixed-arity MG calls at compile time. Property filters and optional
  # arities still need the caller’s options. Templates name a filter with a
  # string, render plans with an atom. Sort them, since the order of atoms in a
  # large map differs from one compilation to the next.
  for {{name, arity}, fun} <- Enum.sort(@filters),
      not is_map_key(@filters, {name, arity + 1}),
      arity == 1 or Atom.to_string(name) not in @properties do
    args = List.duplicate(Macro.var(:_, nil), arity)
    string = Atom.to_string(name)
    def call(unquote(string), unquote(args) = args, _, next), do: invoke(unquote(fun), args, next)
    def run(unquote(name), unquote(args) = args, _, next), do: invoke(unquote(fun), args, next)
  end

  def call(name, [input | _] = args, opts, next) do
    case @names do
      %{^name => atom} -> run(atom, args, opts, next)
      _ -> missing(input, next)
    end
  end

  def run(name, [input | _] = args, opts, next) do
    arity = length(args)
    fun = Map.get(@filters, {name, arity})

    cond do
      is_nil(fun) ->
        missing(input, next)

      # With no custom module, MG tried the options arity first. An
      # ArgumentError or UndefinedFunctionError retried the shorter form.
      is_map_key(@filters, {name, arity + 1}) and !opts[:custom_filters] ->
        if is_list(opts),
          do: probe_optional(name, args, fun, opts, next),
          else: probe_with_opts(name, arity, args, fun, opts, next)

      true ->
        invoke(fun, args, next)
    end
  end

  defp probe_optional(:round, [input] = args, fun, _opts, next) do
    if usable?(input, next), do: invoke(fun, args, next), else: :fallback
  end

  defp probe_optional(name, [_input, _arg], _fun, _opts, _next)
       when name in [:slice, :replace, :replace_first],
       do: :fallback

  defp probe_optional(:truncate, [input, length], _fun, _opts, _next) do
    cond do
      not is_binary(input) -> :fallback
      String.length(input) > length -> :fallback
      true -> {:ok, input}
    end
  end

  defp probe_optional(:truncatewords, [input, max_words] = args, fun, _opts, next) do
    cond do
      is_nil(input) -> {:ok, ""}
      not is_binary(input) -> :fallback
      length(String.split(input, " ")) > max_words -> invoke(fun, args, next)
      usable?(nil, next) -> {:ok, nil}
      true -> :fallback
    end
  end

  defp probe_optional(name, args, fun, opts, next),
    do: probe_with_opts(name, length(args), args, fun, opts, next)

  defp probe_with_opts(name, arity, args, fun, opts, next) do
    case invoke(Map.fetch!(@filters, {name, arity + 1}), args ++ [opts], next) do
      :error -> invoke(fun, args, next)
      result -> result
    end
  end

  defp invoke(fun, [input | rest] = args, next) do
    result =
      case rest do
        [] -> fun.(input)
        [arg] -> fun.(input, arg)
        _ -> apply(fun, args)
      end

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
