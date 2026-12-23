defprotocol Solid.Matcher do
  @fallback_to_any true
  @doc """
  Assigns context to values.

  `opts` carries the render options passed to `Solid.render/3`, so custom
  matchers can reach data threaded through them (e.g. the full rendering
  context) without resorting to out-of-band lookups.
  """
  def match(_, _, opts)
end

defmodule Solid.Matcher.Builtins do
  @doc """
  Solid comes with built-in matchers for the Atom, Map, List, and String/BitString types, as well
  as a fallback matcher for the Any type.

  The using macro supports options to selectively include (`:only`) and exclude (`:except`)
  individual matchers, should you wish to replace all or a subset with a custom matcher.

  The full list of available matchers is `:any`, `:atom`, `:list`, `:map`, `:string`, `:tuple`

  Examples:

  # include all built-in matchers
  use Solid.Matcher.Builtins

  # selectively include only a subset
  use Solid.Matcher.Builtins, only: [:any, :list]

  # selectively exclude a subset
  use Solid.Matcher.Builtins, except: [:map, :atom]
  """

  @all_matchers [:any, :atom, :string, :list, :map, :tuple]

  @type matcher :: :any | :atom | :list | :map | :string | :tuple
  @type option :: {:only, list(matcher())} | {:except, list(matcher())}
  @type options :: list(option())
  @spec __using__(options()) :: Macro.t()
  defmacro __using__(opts) do
    excluded = Keyword.get(opts, :except, [])

    included =
      opts
      |> Keyword.get(:only, @all_matchers)
      |> Enum.reject(fn m -> m in excluded end)

    for {name, type} <- [
          any: Any,
          atom: Atom,
          string: BitString,
          string: String,
          list: List,
          map: Map,
          tuple: Tuple
        ],
        name in included do
      target = Module.concat(Solid.Matcher.Default, if(type == String, do: BitString, else: type))

      quote do
        defimpl Solid.Matcher, for: unquote(type) do
          @doc false
          def __solid_builtin__, do: true
          defdelegate match(value, path, opts), to: unquote(target)
        end
      end
    end
  end

  # Do not define implementations in the dependency. The host can replace
  # even Map or List before protocol consolidation. A standalone Solid call
  # can still render ordinary data without installing global implementations.
  @doc false
  @compile {:inline, lookup: 4, lookup: 3, path_options: 3}
  def lookup(data, keys, opts, mode), do: lookup(data, keys, path_options(keys, mode, opts))

  @doc false
  @compile {:inline, mg_mode?: 1}
  def mg_mode?([{__MODULE__, :mg} | _]), do: true
  def mg_mode?(opts), do: opts[__MODULE__] == :mg

  @doc false
  def lookup(data, keys, opts) do
    case Solid.Matcher.impl_for(data) do
      nil -> match_default(data, keys, opts)
      impl -> resolve(impl, data, keys, opts)
    end
  end

  # Most names already differ in length, which is cheaper to compare.
  defguardp virtual(key)
            when is_binary(key) and byte_size(key) in 4..5 and key in ["first", "last"]

  # A host matcher may delegate the rest of a path directly to the
  # protocol. Carry the mode through that call for virtual properties,
  # without changing the options for ordinary lookups or filters.
  defp path_options([key], :mg, opts) when not virtual(key), do: opts

  defp path_options([key, field], :mg, opts) when not virtual(key) and not virtual(field),
    do: opts

  defp path_options([key | _], :mg, opts) when virtual(key), do: [{__MODULE__, :mg} | opts]
  defp path_options([_ | keys], :mg, opts), do: path_options(keys, :mg, opts)
  defp path_options(_, _, opts), do: opts

  @doc false
  def resolve(Solid.Matcher, data, keys, opts, mode), do: lookup(data, keys, opts, mode)

  def resolve(module, data, keys, opts, mode),
    do: resolve(module, data, keys, path_options(keys, mode, opts))

  @doc false
  def resolve(Solid.Matcher, data, keys, opts), do: lookup(data, keys, opts)

  def resolve(module, data, keys, opts) do
    cond do
      module == builtin(data) and :erlang.module_loaded(module) and
          function_exported?(module, :__solid_builtin__, 0) ->
        match_default(data, keys, opts)

      accepts_options?(module) ->
        module.match(data, keys, opts)

      # An unconsolidated fallback protocol can return the Any module's
      # name even when an application has not installed that implementation.
      module == Solid.Matcher.Any ->
        match_default(data, keys, opts)

      true ->
        module.match(data, keys)
    end
  end

  @doc false
  @compile {:inline, accepts_options?: 1}
  def accepts_options?(module) do
    function_exported?(module, :match, 3) or
      (Code.ensure_loaded?(module) and function_exported?(module, :match, 3))
  end

  # Host applications may replace any of the built-ins. Never bypass
  # their protocol implementations with direct field reads.
  @doc false
  def builtin_matchers?(map_matcher \\ map_matcher()) do
    map_matcher == :builtin and builtin?([]) and builtin?("") and builtin?(nil) and
      builtin?({}) and builtin?(0) and builtin?(0.0)
  end

  @doc false
  def map_matcher, do: map_matcher(Solid.Matcher.impl_for(%{}))

  # With no implementations installed, an unconsolidated protocol can
  # name Any even though resolve/4 will fall back to Default.Map.
  @doc false
  def map_matcher(Solid.Matcher.Any) do
    if Code.ensure_loaded?(Solid.Matcher.Any), do: Solid.Matcher.Any, else: :fallback
  end

  def map_matcher(impl), do: if(builtin?(impl, %{}), do: :builtin, else: impl)

  @doc false
  def match_scope(impl, data, keys, opts),
    do: match_map(impl, data, keys, path_options(keys, :mg, opts))

  # An implementation for maps always has this name, so the VM can link the
  # call instead of looking up the function for every scope.
  @compile {:no_warn_undefined, Solid.Matcher.Map}
  @compile {:inline, match_map: 4, ask: 5}
  # A scope holds only bindings, so the bundled matcher needs the name itself.
  defp match_map(:builtin, data, [name | _] = keys, opts),
    do: if(is_map_key(data, name), do: Solid.Matcher.Default.Map.match(data, keys, opts))

  defp match_map(Solid.Matcher.Map, data, keys, opts),
    do: Solid.Matcher.Map.match(data, keys, opts)

  defp match_map(impl, data, keys, opts), do: impl.match(data, keys, opts)

  # The struct a render starts from and its matcher, if that takes options.
  @doc false
  def struct_matcher(%struct{} = data) do
    impl = Solid.Matcher.impl_for(data)
    if not is_nil(impl) and accepts_options?(impl), do: {struct, impl}, else: :none
  end

  def struct_matcher(_), do: :none

  # Find a value in the default MG scopes. A host's matcher is asked about every
  # scope, even an empty one, until one returns a value other than nil.
  @doc false
  def find(context, struct, keys, opts) do
    %{iteration_vars: loops, vars: vars, counter_vars: data, map_matcher: impl} = context
    opts = path_options(keys, :mg, opts)

    with nil <- find_in(loops, impl, struct, keys, opts),
         nil <- find_in(vars, impl, struct, keys, opts),
         do: find_in(data, impl, struct, keys, opts)
  end

  defp find_in(data, impl, struct, keys, opts) do
    case ask(data, impl, struct, keys, opts) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp ask(data, impl, _, keys, opts) when is_map(data) and not is_struct(data),
    do: match_map(impl, data, keys, opts)

  defp ask(%struct{} = data, _, {struct, impl}, keys, opts), do: impl.match(data, keys, opts)
  defp ask(data, _, _, keys, opts), do: lookup(data, keys, opts)

  @doc false
  @compile {:inline, builtin?: 1, builtin?: 2, builtin: 1}
  def builtin?(value), do: builtin?(Solid.Matcher.impl_for(value), value)

  @doc false
  def builtin?(nil, _value), do: true

  def builtin?(impl, value) do
    impl == builtin(value) and
      (function_exported?(impl, :__solid_builtin__, 0) or builtin_after_load?(impl))
  end

  # A consolidated protocol can name a module before the VM loads it.
  # Recheck the marker even if another render just finished loading it.
  defp builtin_after_load?(impl) do
    (:erlang.module_loaded(impl) or Code.ensure_loaded?(impl)) and
      function_exported?(impl, :__solid_builtin__, 0)
  end

  for {type, guard} <- [
        {List, :is_list},
        {BitString, :is_bitstring},
        {Tuple, :is_tuple},
        {Atom, :is_atom}
      ] do
    defp builtin(value) when unquote(guard)(value),
      do: unquote(Module.concat(Solid.Matcher, type))
  end

  defp builtin(value) when is_map(value) and not is_struct(value), do: Solid.Matcher.Map
  defp builtin(_), do: Solid.Matcher.Any

  defp match_default(data, [], _opts), do: {:ok, data}

  defp match_default(data, keys, opts) when is_map(data) and not is_struct(data),
    do: Solid.Matcher.Default.Map.match(data, keys, opts)

  defp match_default(data, keys, opts) when is_list(data),
    do: Solid.Matcher.Default.List.match(data, keys, opts)

  defp match_default(data, keys, opts) when is_bitstring(data),
    do: Solid.Matcher.Default.BitString.match(data, keys, opts)

  defp match_default(data, keys, opts) when is_tuple(data),
    do: Solid.Matcher.Default.Tuple.match(data, keys, opts)

  defp match_default(data, keys, opts) when is_atom(data),
    do: Solid.Matcher.Default.Atom.match(data, keys, opts)

  defp match_default(data, keys, opts),
    do: Solid.Matcher.Default.Any.match(data, keys, opts)
end

defmodule Solid.Matcher.Default.Any do
  @moduledoc false
  def match(data, [], _), do: {:ok, data}
  def match(%{__struct__: module}, _, _), do: {:error, {:protocol_not_implemented, module}}
  def match(_, _, _), do: {:error, :not_found}
end

defmodule Solid.Matcher.Default.List do
  @moduledoc false
  import Solid.Matcher.Builtins, only: [lookup: 3]
  def match(data, [], _), do: {:ok, data}
  def match([first | _], ["first" | keys], opts), do: lookup(first, keys, opts)
  def match([], ["first" | keys], opts), do: lookup(nil, keys, opts)
  def match(data, ["last" | keys], opts), do: lookup(List.last(data), keys, opts)
  def match(data, ["size" | keys], opts), do: lookup(length(data), keys, opts)
  def match([first | _], [0 | keys], opts), do: lookup(first, keys, opts)
  def match([], [0 | _], _), do: {:error, :not_found}

  def match(data, [key | keys], opts) when is_integer(key) do
    case Enum.fetch(data, key) do
      {:ok, value} -> lookup(value, keys, opts)
      _ -> {:error, :not_found}
    end
  end

  def match(_, _, _), do: {:error, :not_found}
end

defmodule Solid.Matcher.Default.Map do
  @moduledoc false
  import Solid.Matcher.Builtins, only: [lookup: 3]
  def match(data, [], _), do: {:ok, data}

  def match(data, [key | keys], opts) do
    case data do
      %{^key => value} when is_map(value) and not is_struct(value) ->
        match(value, keys, opts)

      %{^key => value} ->
        lookup(value, keys, opts)

      _ when key == "first" ->
        if Solid.Matcher.Builtins.mg_mode?(opts),
          do: {:error, :not_found},
          else: lookup(first_pair(data), keys, opts)

      _ when key == "size" ->
        lookup(map_size(data), keys, opts)

      _ ->
        {:error, :not_found}
    end
  end

  defp first_pair(data) do
    case Enum.take(data, 1) do
      [{key, value}] -> [key, value]
      [] -> nil
    end
  end
end

defmodule Solid.Matcher.Default.BitString do
  @moduledoc false
  import Solid.Matcher.Builtins, only: [lookup: 3]
  def match(data, [], _), do: {:ok, data}

  def match(data, ["size" | keys], opts),
    do: lookup(Solid.StringHelper.grapheme_length(data), keys, opts)

  def match(data, [key | keys], opts) when key in ["first", "last"] do
    cond do
      Solid.Matcher.Builtins.mg_mode?(opts) -> {:error, :not_found}
      key == "first" -> lookup(String.first(data) || "", keys, opts)
      key == "last" -> lookup(String.last(data) || "", keys, opts)
    end
  end

  def match(_, _, _), do: {:error, :not_found}
end

defmodule Solid.Matcher.Default.Atom do
  @moduledoc false
  def match(data, [], _), do: {:ok, data}
  def match(_, _, _), do: {:error, :not_found}
end

defmodule Solid.Matcher.Default.Tuple do
  @moduledoc false
  def match(data, [], _), do: {:ok, data}
  def match(data, ["size"], _), do: {:ok, tuple_size(data)}
  def match(data, ["first" | keys], opts), do: match(data, [0 | keys], opts)
  def match(data, ["last" | keys], opts), do: match(data, [tuple_size(data) - 1 | keys], opts)

  def match(data, [key | keys], opts)
      when is_integer(key) and key >= 0 and key < tuple_size(data),
      do: Solid.Matcher.Builtins.lookup(elem(data, key), keys, opts)

  def match(_, _, _), do: {:error, :not_found}
end
