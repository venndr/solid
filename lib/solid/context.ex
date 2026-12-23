defmodule Solid.Context do
  alias Solid.{AccessLiteral, AccessVariable, Argument, Literal, Variable}

  defstruct vars: %{},
            counter_vars: %{},
            render_mode: :liquid,
            iteration_vars: %{},
            cycle_state: %{},
            registers: %{},
            partials: nil,
            errors: [],
            matcher_module: Solid.Matcher,
            map_matcher: nil,
            matcher_options: [],
            settings: nil,
            tags: Solid.Tag.default_tags()

  @type t :: %__MODULE__{
          vars: map,
          counter_vars: map,
          render_mode: :mg | :liquid,
          iteration_vars: %{optional(String.t()) => term},
          cycle_state: map,
          registers: map,
          partials: Solid.Partial.state(),
          errors: Solid.errors(),
          matcher_module: module,
          map_matcher: :builtin | :fallback | module | nil,
          matcher_options: keyword(),
          settings: Solid.RenderPlan.settings(),
          tags: %{String.t() => module}
        }
  @type scope :: :counter_vars | :vars | :iteration_vars

  @include_bindings_key {__MODULE__, :include_bindings}
  @parent_bindings_key {__MODULE__, :parent_bindings}

  @doc """
  Returns the bindings passed to the current `include` partial, or `%{}` when outside one.
  """
  @spec include_bindings(t()) :: map()
  def include_bindings(%__MODULE__{registers: %{@include_bindings_key => bindings}})
      when is_map(bindings),
      do: bindings

  def include_bindings(_context), do: %{}

  @doc """
  Returns the value of a binding passed to the current `include` partial, or `default` if absent.
  """
  @spec get_include_binding(t(), term(), term()) :: term()
  def get_include_binding(context, key, default \\ nil) do
    Map.get(include_bindings(context), key, default)
  end

  @doc false
  def put_include_bindings(registers, bindings) when is_map(bindings) do
    bindings =
      if is_map_key(bindings, "parent"), do: Map.delete(bindings, "parent"), else: bindings

    if map_size(bindings) == 0 do
      registers
    else
      case registers do
        %{@include_bindings_key => existing} when is_map(existing) and map_size(existing) > 0 ->
          Map.put(registers, @include_bindings_key, Map.merge(existing, bindings))

        _ ->
          Map.put(registers, @include_bindings_key, bindings)
      end
    end
  end

  @doc false
  def put_include_frame(registers, args) when is_map(args) do
    args = if is_map_key(args, "parent"), do: Map.delete(args, "parent"), else: args

    case registers do
      %{@include_bindings_key => existing} when is_map(existing) and map_size(existing) > 0 ->
        merged = if map_size(args) == 0, do: existing, else: Map.merge(existing, args)

        registers
        |> Map.put(@parent_bindings_key, existing)
        |> Map.put(@include_bindings_key, merged)

      _ when map_size(args) == 0 ->
        registers

      _ ->
        Map.put(registers, @include_bindings_key, args)
    end
  end

  @doc false
  def parent_bindings(%__MODULE__{registers: %{@parent_bindings_key => bindings}})
      when is_map(bindings),
      do: bindings

  def parent_bindings(_context), do: nil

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
          {:ok, term, t}
          | {:error, {:not_found, [term()]}, t}
          | {:error, {{:protocol_not_implemented, module}, [term()]}, t}
  def get_in(context, variable, scopes, opts \\ [])

  def get_in(context, keys, scopes, opts) when is_list(keys) do
    keys = resolve_references(context, keys, scopes, opts)
    lookup_key(context, keys, scopes, opts)
  end

  def get_in(context, %Variable{identifier: id, accesses: []}, scopes, opts)
      when is_binary(id) do
    get_from_scopes(scopes, context, [id], :not_found, opts)
  end

  def get_in(
        context,
        %Variable{identifier: id, accesses: [%AccessLiteral{value: key}]},
        scopes,
        opts
      )
      when is_binary(id) do
    get_from_scopes(scopes, context, [id, key], :not_found, opts)
  end

  def get_in(
        %{render_mode: :mg} = context,
        %Variable{identifier: id, accesses: [%AccessVariable{variable: index}]} = variable,
        scopes,
        opts
      )
      when is_binary(id) do
    # The old list matcher raised for a non-integer key. Keep Liquid's
    # index resolution, including both strict errors for an unbound index.
    if index.identifier != "size" and builtin_list?(context, id, scopes) do
      {:ok, key, context} = Argument.get(index, context, [], opts)
      get_from_scopes(scopes, context, [id, key], :not_found, opts)
    else
      resolve_variable(context, variable, scopes, opts)
    end
  end

  def get_in(context, variable, scopes, opts) do
    resolve_variable(context, variable, scopes, opts)
  end

  defp resolve_variable(context, variable, scopes, opts) do
    {keys, context} = resolve_accesses(variable.accesses, [], context, opts)
    # A leading bracket ({{ [foo] }}) starts directly on the scope map.
    keys = if variable.identifier, do: [variable.identifier | keys], else: keys
    get_from_scopes(scopes, context, keys, :not_found, opts)
  end

  # Look only at ordinary bindings. Inspecting the parent must not invoke
  # an application matcher twice or reinterpret a custom list protocol.
  @doc false
  def builtin_list?(%{matcher_module: Solid.Matcher} = context, id, scopes) do
    value =
      Enum.reduce_while(List.wrap(scopes), nil, fn scope, _ ->
        case Map.fetch!(context, scope) do
          %{^id => value} when not is_nil(value) -> {:halt, value}
          _ -> {:cont, nil}
        end
      end)

    is_list(value) and Solid.Matcher.Builtins.builtin?(value) and
      Solid.Matcher.Builtins.builtin?(%{})
  end

  def builtin_list?(_, _, _), do: false

  defp resolve_accesses([], keys, context, _opts), do: {:lists.reverse(keys), context}

  defp resolve_accesses([%AccessLiteral{value: value} | rest], keys, context, opts) do
    resolve_accesses(rest, [value | keys], context, opts)
  end

  # In MG a bare, unbound subscript names a literal key. A variable that
  # actually holds nil is bound and must not be replaced by its name.
  defp resolve_accesses(
         [%AccessVariable{variable: %Variable{identifier: name, accesses: []}} | rest],
         keys,
         %{render_mode: :mg} = context,
         opts
       )
       when is_binary(name) do
    scopes = Keyword.get(opts, :scopes, [:iteration_vars, :vars, :counter_vars])

    key =
      case get_from_scopes(scopes, context, [name], :not_found, opts) do
        {:ok, value, _} -> value
        {:error, _, _} -> name
      end

    resolve_accesses(rest, [key | keys], context, opts)
  end

  defp resolve_accesses([%AccessVariable{variable: access_variable} | rest], keys, context, opts) do
    {:ok, v, context} = Argument.get(access_variable, context, [], opts)
    resolve_accesses(rest, [v | keys], context, opts)
  end

  @spec get_counter(t, [String.t()]) :: term | nil
  def get_counter(context, name) do
    case get_from_scope(context, :counter_vars, name, context.matcher_options) do
      {:ok, value} -> value
      {:error, :not_found} -> nil
      nil when context.render_mode == :mg -> nil
    end
  end

  # `blank` and `empty` read as `""`, so `cycle empty, 'a'` shares the state of `cycle '', 'a'`
  defp cycle_slug(%Literal{value: %struct{}}) when struct in [Literal.Blank, Literal.Empty],
    do: cycle_slug(%Literal{loc: nil, value: ""})

  # `inspect/2` keeps apart values that print the same, such as `nil` and `''`, or `1` and `'1'`.
  # Without the limits, long strings that start the same would share their state
  defp cycle_slug(%Literal{value: value}),
    do: "l:" <> inspect(value, limit: :infinity, printable_limit: :infinity)

  defp cycle_slug(%Variable{} = variable) do
    # Using inspect here to include Parser.Loc and ensure variables are always different because that's how liquid treats it
    "v:#{inspect(variable)}-" <> cycle_slug(variable.accesses)
  end

  # Unlike a plain variable, a range is keyed on its text alone: two tags that both cycle
  # over `(a..b)` share their state
  defp cycle_slug(%Solid.Range{start: start, finish: finish}) do
    "r:" <> range_bound_slug(start) <> ".." <> range_bound_slug(finish)
  end

  defp cycle_slug(%AccessLiteral{value: value}), do: "al:#{value}"
  defp cycle_slug(%AccessVariable{variable: variable}), do: "av:#{variable}"

  defp cycle_slug(list) when is_list(list) do
    list
    |> Enum.map(&cycle_slug/1)
    |> Enum.join(",")
  end

  defp range_bound_slug(%Variable{original_name: name}), do: "v:" <> name

  defp range_bound_slug(%Literal{value: %struct{}}) when struct in [Literal.Blank, Literal.Empty],
    do: "l:"

  defp range_bound_slug(%Literal{value: value}), do: "l:#{value}"

  @doc """
  Find the current value that `cycle` must return
  """
  @spec run_cycle(t(), name :: Argument.t() | nil, values :: [Argument.t()]) ::
          {t(), Argument.t() | nil}
  def run_cycle(context, name, values) do
    {name, context} =
      if name do
        # Liquid gem seems to evaluate when it's properly named
        {:ok, value, context} = Argument.get(name, context, [], context.matcher_options)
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

        # A named MG cycle owns the first list supplied for that name.
        values = if context.render_mode == :mg, do: cycle_map, else: values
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

  @compile {:inline, get_from_scope: 4, missing_root?: 2, guarded_scope?: 2}
  defp get_from_scope(context, scope, variable, opts)
       when scope in [:vars, :counter_vars, :iteration_vars] do
    data = Map.fetch!(context, scope)

    case context do
      %{settings: {_, :fast_scopes, _, _, _}}
      when scope in [:iteration_vars, :vars] and is_map(data) and not is_struct(data) ->
        case variable do
          [key | _] when not is_map_key(data, key) ->
            {:error, :not_found}

          _ ->
            Solid.Matcher.Builtins.resolve(
              context.matcher_module,
              data,
              variable,
              opts,
              context.render_mode
            )
        end

      # Use the Map implementation selected at render entry, even on empty
      # scopes. A struct still dispatches to its own protocol implementation.
      %{render_mode: :mg, matcher_module: Solid.Matcher, map_matcher: impl}
      when impl not in [nil, :builtin, :fallback] and is_map(data) and not is_struct(data) ->
        Solid.Matcher.Builtins.match_scope(impl, data, variable, opts)

      _ ->
        lookup(context, scope, data, variable, opts)
    end
  end

  defp lookup(context, scope, data, variable, opts) do
    # Built-in scope maps hold bindings. Missing names such as "size"
    # must not read virtual properties of the scope itself.
    if missing_root?(data, variable) and guarded_scope?(context, scope) do
      {:error, :not_found}
    else
      Solid.Matcher.Builtins.resolve(
        context.matcher_module,
        data,
        variable,
        opts,
        context.render_mode
      )
    end
  end

  # MG lets host matchers resolve virtual names even on empty local scopes.
  # Liquid only asks them for missing names on the supplied render data.
  defp guarded_scope?(%{render_mode: :liquid}, scope) when scope in [:iteration_vars, :vars],
    do: true

  # Without an installed protocol the standalone fallback exposes virtual
  # properties of the input map, never of Solid's own local bindings.
  defp guarded_scope?(%{matcher_module: Solid.Matcher, map_matcher: kind}, :counter_vars)
       when not is_nil(kind),
       do: kind == :builtin

  defp guarded_scope?(%{matcher_module: Solid.Matcher}, :counter_vars),
    do: Solid.Matcher.Builtins.builtin?(%{})

  defp guarded_scope?(_, :counter_vars), do: false
  defp guarded_scope?(context, _scope), do: builtin_scope?(context)

  @doc false
  def builtin_scope?(%{matcher_module: Solid.Matcher, map_matcher: kind})
      when not is_nil(kind), do: kind in [:builtin, :fallback]

  def builtin_scope?(%{matcher_module: Solid.Matcher}),
    do: Solid.Matcher.Builtins.map_matcher() in [:builtin, :fallback]

  # The upstream match/2 API predates MG's option-aware host matchers.
  # Keep its local bindings and include inheritance unchanged.
  def builtin_scope?(%{matcher_module: module}),
    do: not Solid.Matcher.Builtins.accepts_options?(module)

  defp missing_root?(data, [key | _]) when is_map(data) and not is_map_key(data, key),
    do: not is_struct(data)

  defp missing_root?(_data, _variable), do: false

  # Walk scopes in priority order, returning the first non-nil match. A nil
  # match only wins if no lower-priority scope holds a non-nil value.
  defp get_from_scopes(scope, context, variable, :not_found, opts) when is_atom(scope),
    do: Tuple.insert_at(get_from_scope(context, scope, variable, opts), 2, context)

  defp get_from_scopes([], context, variable, :not_found, _),
    do: {:error, {:not_found, variable}, context}

  defp get_from_scopes([], context, _variable, :nil_found, _), do: {:ok, nil, context}

  defp get_from_scopes([:counter_vars] = scopes, context, [key | keys] = variable, found, opts) do
    case context do
      %{settings: {_, :fast_scopes, _, _, _}, registers: %{@include_bindings_key => bindings}}
      when key != "parent" and is_map_key(bindings, key) ->
        case Solid.Matcher.Builtins.resolve(
               context.matcher_module,
               bindings,
               variable,
               opts,
               context.render_mode
             ) do
          {:ok, value} -> {:ok, value, context}
          _ -> {:ok, nil, context}
        end

      %{settings: {_, :fast_scopes, _, _, _}, registers: %{@parent_bindings_key => parent}}
      when key == "parent" ->
        case keys do
          [] when is_map(context.counter_vars) and not is_struct(context.counter_vars) ->
            {:ok, Map.merge(context.counter_vars, parent), context}

          [] ->
            {:ok, Map.put(parent, "parent", context.counter_vars), context}

          [sub | _] when is_map_key(parent, sub) ->
            case Solid.Matcher.Builtins.resolve(
                   context.matcher_module,
                   parent,
                   keys,
                   opts,
                   context.render_mode
                 ) do
              {:ok, value} -> {:ok, value, context}
              _ -> {:ok, nil, context}
            end

          ["parent" | rest] when is_struct(context.counter_vars) ->
            get_from_fast_counter(context, rest, found, opts)

          _ when is_struct(context.counter_vars) ->
            {:ok, nil, context}

          _ ->
            get_from_fast_counter(context, keys, found, opts)
        end

      _ ->
        do_get_from_scopes(scopes, context, variable, found, opts)
    end
  end

  defp get_from_scopes(scopes, context, variable, found, opts),
    do: do_get_from_scopes(scopes, context, variable, found, opts)

  defp get_from_fast_counter(context, keys, found, opts) do
    case Solid.Matcher.Builtins.resolve(
           context.matcher_module,
           context.counter_vars,
           keys,
           opts,
           context.render_mode
         ) do
      {:ok, nil} ->
        {:ok, nil, context}

      {:ok, value} ->
        {:ok, value, context}

      {:error, {:protocol_not_implemented, _} = reason} when context.render_mode != :mg ->
        {:error, {reason, ["parent" | keys]}, context}

      _ when found == :nil_found ->
        {:ok, nil, context}

      _ ->
        {:error, {:not_found, ["parent" | keys]}, context}
    end
  end

  defp do_get_from_scopes([scope | scopes], context, variable, found, opts) do
    case get_from_scope(context, scope, variable, opts) do
      {:ok, nil} ->
        get_from_scopes(scopes, context, variable, :nil_found, opts)

      {:ok, value} ->
        {:ok, value, context}

      {:error, {:protocol_not_implemented, _} = reason} when context.render_mode != :mg ->
        {:error, {reason, variable}, context}

      _error ->
        get_from_scopes(scopes, context, variable, found, opts)
    end
  end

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
    Enum.reduce_while(scopes, {:error, {:not_found, key}}, fn scope, acc ->
      case Solid.Matcher.Builtins.resolve(
             context.matcher_module,
             Map.fetch!(context, scope),
             key,
             opts,
             context.render_mode
           ) do
        {:ok, nil} -> {:cont, {:ok, nil}}
        {:ok, _} = value -> {:halt, value}
        _error -> {:cont, acc}
      end
    end)
  end
end
