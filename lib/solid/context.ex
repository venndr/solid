defmodule Solid.Context do
  alias Solid.{AccessLiteral, AccessVariable, Argument, Literal, Variable}

  defstruct vars: %{},
            counter_vars: %{},
            iteration_vars: %{},
            cycle_state: %{},
            registers: %{},
            partials: nil,
            errors: [],
            matcher_module: Solid.Matcher,
            tags: Solid.Tag.default_tags()

  @type t :: %__MODULE__{
          vars: map,
          counter_vars: map,
          iteration_vars: %{optional(String.t()) => term},
          cycle_state: map,
          registers: map,
          partials: {module(), term(), map()} | nil,
          errors: Solid.errors(),
          matcher_module: module,
          tags: %{String.t() => module}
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
  Get data from context respecting the provided scope order.

  Possible scope values: :counter_vars, :vars or :iteration_vars
  """
  @spec get_in(t, Variable.t(), [scope], keyword) ::
          {:ok, term, t} | {:error, {:not_found, [term()]}, t}
  def get_in(context, variable, scopes, opts \\ [])

  def get_in(context, %Variable{identifier: id, accesses: []}, scopes, _opts)
      when is_binary(id) do
    get_from_scopes(scopes, context, [id], :not_found)
  end

  def get_in(
        context,
        %Variable{identifier: id, accesses: [%AccessLiteral{value: key}]},
        scopes,
        _opts
      )
      when is_binary(id) do
    get_from_scopes(scopes, context, [id, key], :not_found)
  end

  def get_in(context, variable, scopes, opts) do
    {keys, context} = resolve_accesses(variable.accesses, [], context, opts)
    # A leading bracket ({{ [foo] }}) starts directly on the scope map.
    keys = if variable.identifier, do: [variable.identifier | keys], else: keys
    get_from_scopes(scopes, context, keys, :not_found)
  end

  defp resolve_accesses([], keys, context, _opts), do: {:lists.reverse(keys), context}

  defp resolve_accesses([%AccessLiteral{value: value} | rest], keys, context, opts) do
    resolve_accesses(rest, [value | keys], context, opts)
  end

  defp resolve_accesses([%AccessVariable{variable: access_variable} | rest], keys, context, opts) do
    {:ok, v, context} = Argument.get(access_variable, context, [], opts)
    resolve_accesses(rest, [v | keys], context, opts)
  end

  @spec get_counter(t, [String.t()]) :: term | nil
  def get_counter(context, name) do
    case context.matcher_module.match(context.counter_vars, name) do
      {:ok, value} -> value
      {:error, :not_found} -> nil
    end
  end

  defp cycle_slug(%Literal{value: value}), do: "l:#{value}"

  defp cycle_slug(%Variable{} = variable) do
    # Using inspect here to include Parser.Loc and ensure variables are always different because that's how liquid treats it
    "v:#{inspect(variable)}-" <> cycle_slug(variable.accesses)
  end

  defp cycle_slug(%AccessLiteral{value: value}), do: "al:#{value}"
  defp cycle_slug(%AccessVariable{variable: variable}), do: "av:#{variable}"

  defp cycle_slug(list) when is_list(list) do
    Enum.map_join(list, ",", &cycle_slug/1)
  end

  @doc """
  Find the current value that `cycle` must return
  """
  @spec run_cycle(t(), name :: Argument.t() | nil, values :: [Argument.t()]) ::
          {t(), Argument.t() | nil}
  def run_cycle(context, name, values) do
    {name, context} =
      if name do
        # Liquid gem seems to evaluate when it's properly named
        {:ok, value, context} = Argument.get(name, context, [])
        {value, context}
      else
        {cycle_slug(values), context}
      end

    advance_cycle(context, name, cycle_to_map(values))
  end

  @doc false
  def prepare_cycle(values), do: {cycle_slug(values), cycle_to_map(values)}

  @doc false
  def advance_cycle(%__MODULE__{cycle_state: cycle_state} = context, name, values) do
    case Map.get(cycle_state, name) do
      {current_index, cycle_map} ->
        limit = map_size(cycle_map)
        next_index = if current_index + 1 < limit, do: current_index + 1, else: 0

        cycle_state = %{context.cycle_state | name => {next_index, values}}

        {%{context | cycle_state: cycle_state}, Map.get(values, next_index)}

      nil ->
        cycle_state = Map.put_new(cycle_state, name, {0, values})
        {%{context | cycle_state: cycle_state}, Map.get(values, 0)}
    end
  end

  defp cycle_to_map(cycle), do: cycle_to_map(cycle, 0, %{})
  defp cycle_to_map([], _index, acc), do: acc

  defp cycle_to_map([value | rest], index, acc),
    do: cycle_to_map(rest, index + 1, Map.put(acc, index, value))

  # Walk scopes in priority order, returning the first non-nil match. A nil
  # match only wins if no lower-priority scope holds a non-nil value.
  defp get_from_scopes(scope, context, variable, :not_found)
       when scope in [:vars, :iteration_vars, :counter_vars] do
    Tuple.insert_at(
      match_scope(context.matcher_module, Map.fetch!(context, scope), variable),
      2,
      context
    )
  end

  defp get_from_scopes([], context, variable, :not_found),
    do: {:error, {:not_found, variable}, context}

  defp get_from_scopes([], context, _variable, :nil_found), do: {:ok, nil, context}

  defp get_from_scopes([scope | scopes], context, variable, found)
       when scope in [:vars, :iteration_vars, :counter_vars] do
    data = Map.fetch!(context, scope)

    case match_scope(context.matcher_module, data, variable) do
      {:ok, nil} -> get_from_scopes(scopes, context, variable, :nil_found)
      {:ok, value} -> {:ok, value, context}
      _error -> get_from_scopes(scopes, context, variable, found)
    end
  end

  defp match_scope(Solid.Matcher, data, keys) when is_map(data) and not is_struct(data),
    do: Solid.Matcher.Map.match(data, keys)

  defp match_scope(matcher, data, keys), do: matcher.match(data, keys)
end
