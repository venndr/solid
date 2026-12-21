defmodule Solid.UndefinedVariableError do
  defexception [:variable]

  @impl true
  def message(exception), do: "Undefined variable #{exception.variable}"
end

defmodule Solid.UndefinedFilterError do
  defexception [:filter]

  @impl true
  def message(exception), do: "Undefined filter #{exception.filter}"
end

defmodule Solid.Context do
  defstruct vars: %{},
            counter_vars: %{},
            iteration_vars: %{},
            cycle_state: %{},
            partials: nil,
            errors: [],
            matcher_module: Solid.Matcher

  @type t :: %__MODULE__{
          vars: map,
          counter_vars: map,
          iteration_vars: %{optional(String.t()) => term},
          cycle_state: map,
          partials: map() | nil | :external | {binary(), module(), binary()},
          errors: [Exception.t()],
          matcher_module: module
        }
  @type scope :: :counter_vars | :vars | :iteration_vars

  def put_errors(context, []), do: context

  def put_errors(context, errors) when is_list(errors) do
    %{context | errors: errors ++ context.errors}
  end

  def put_errors(context, error) do
    %{context | errors: [error | context.errors]}
  end

  @doc """
  Get data from context respecting the scope order provided.

  Possible scope values: :counter_vars, :vars or :iteration_vars

  `opts` is passed through to the matcher so it can reach data threaded
  via the render options.
  """
  @spec get_in(t(), [term()], [scope], keyword()) ::
          {:ok, term} | {:error, {:not_found, [term()]}}
  def get_in(context, key, scopes, opts \\ []) do
    key = if references?(key), do: resolve_references(context, key, scopes, opts), else: key
    lookup_key(context, key, scopes, opts)
  end

  defp references?([]), do: false
  defp references?([{:reference, _} | _]), do: true
  defp references?([_ | tail]), do: references?(tail)

  @doc """
  Find the current value that `cycle` must return
  """
  @spec run_cycle(t(), [values: [String.t()]] | [name: String.t(), values: [String.t()]]) ::
          {t(), String.t()}
  def run_cycle(%__MODULE__{cycle_state: cycle_state} = context, cycle) do
    name = Keyword.get(cycle, :name, cycle[:values])

    case cycle_state[name] do
      {current_index, cycle_map} ->
        limit = map_size(cycle_map)
        next_index = if current_index + 1 < limit, do: current_index + 1, else: 0

        {%{context | cycle_state: %{context.cycle_state | name => {next_index, cycle_map}}},
         cycle_map[next_index]}

      nil ->
        values = Keyword.fetch!(cycle, :values)
        cycle_map = cycle_to_map(values)
        current_index = 0

        {%{context | cycle_state: Map.put_new(cycle_state, name, {current_index, cycle_map})},
         cycle_map[current_index]}
    end
  end

  defp resolve_references(context, key, scopes, opts) do
    Enum.map(key, fn
      {:reference, reference} ->
        case lookup_key(context, [reference], scopes, opts) do
          {:ok, resolved} -> resolved
          {:error, _} -> reference
        end

      part ->
        part
    end)
  end

  # Scopes are tried in the order given; the first non-nil match wins and the
  # remaining scopes are never evaluated. An {:ok, nil} match is kept as a
  # fallback but can still be overridden by a non-nil match from a later scope.
  defp lookup_key(context, key, scopes, opts) do
    lookup_key(context, key, scopes, opts, :missing)
  end

  defp lookup_key(_context, key, [], _opts, :missing), do: {:error, {:not_found, key}}
  defp lookup_key(_context, _key, [], _opts, :nil_found), do: {:ok, nil}

  defp lookup_key(context, key, [scope | scopes], opts, found) do
    case get_from_scope(context, scope, key, opts) do
      {:ok, nil} -> lookup_key(context, key, scopes, opts, :nil_found)
      {:ok, _} = value -> value
      _ -> lookup_key(context, key, scopes, opts, found)
    end
  end

  defp cycle_to_map(cycle), do: cycle_to_map(cycle, 0, %{})
  defp cycle_to_map([], _, map), do: map

  defp cycle_to_map([head | tail], index, map),
    do: cycle_to_map(tail, index + 1, Map.put(map, index, head))

  defp get_from_scope(context, :vars, key, opts) do
    context.matcher_module.match(context.vars, key, opts)
  end

  defp get_from_scope(context, :counter_vars, key, opts) do
    context.matcher_module.match(context.counter_vars, key, opts)
  end

  defp get_from_scope(context, :iteration_vars, key, opts) do
    context.matcher_module.match(context.iteration_vars, key, opts)
  end
end
