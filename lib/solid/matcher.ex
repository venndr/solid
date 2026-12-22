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
  def lookup(data, keys, opts) do
    resolve(Solid.Matcher.impl_for(data) || default(data), data, keys, opts)
  end

  # A host matcher may delegate the rest of a path directly to the
  # protocol. Carry the mode through that call for virtual properties,
  # without changing the options for ordinary lookups or filters.
  defp path_options([key, field], :mg, opts)
       when key not in ["first", "last"] and field not in ["first", "last"], do: opts

  defp path_options([key | _], :mg, opts) when key in ["first", "last"],
    do: [{__MODULE__, :mg} | opts]

  defp path_options([_], :mg, opts), do: opts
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
      accepts_options?(module) ->
        module.match(data, keys, opts)

      # An unconsolidated fallback protocol can return the Any module's
      # name even when an application has not installed that implementation.
      module == Solid.Matcher.Any ->
        default(data).match(data, keys, opts)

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
    do: impl.match(data, keys, path_options(keys, :mg, opts))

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

    defp default(value) when unquote(guard)(value),
      do: unquote(Module.concat(Solid.Matcher.Default, type))
  end

  defp builtin(value) when is_map(value) and not is_struct(value), do: Solid.Matcher.Map
  defp builtin(_), do: Solid.Matcher.Any
  defp default(value) when is_map(value) and not is_struct(value), do: Solid.Matcher.Default.Map
  defp default(_), do: Solid.Matcher.Default.Any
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
  def match(data, ["first" | keys], opts), do: lookup(List.first(data), keys, opts)
  def match(data, ["last" | keys], opts), do: lookup(List.last(data), keys, opts)
  def match(data, ["size" | keys], opts), do: lookup(length(data), keys, opts)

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
        if opts[Solid.Matcher.Builtins] == :mg,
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
      opts[Solid.Matcher.Builtins] == :mg -> {:error, :not_found}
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
