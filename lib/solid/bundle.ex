defmodule Solid.Bundle do
  @moduledoc """
  An immutable, pre-parsed bundle of Solid templates implementing `Solid.FileSystem`.

  Every entry in a bundle is parsed once (optionally transformed and recompiled),
  wrapped in `%Solid.FileSystem.Prepared{}`, and indexed both by string name
  (exact and normalized with `:default_extension`) and by compact integer index
  in a tuple. No dynamic atoms are ever created from template names or contents.

  ## Persistent storage

  Bundles for published themes or static template sets can be stored in the
  bounded `:persistent_term` store via `put_persistent/3`, `get_persistent/1`,
  and `get_or_build_persistent/3`. Reads hit `:persistent_term` directly with
  zero copying, zero ETS access, and zero global GC.

  Keep draft, preview, or high-churn ephemeral bundles out of `:persistent_term`:
  overwriting or erasing `:persistent_term` keys triggers a global VM garbage
  collection pass across processes referencing the term, and frequent churn
  defeats the benefits of immutable storage. Use `retire_persistent/1` or
  `evict_oldest/1` when published bundles are retired.
  """

  @behaviour Solid.FileSystem

  alias Solid.FileSystem.Prepared

  @default_extension ".liquid"
  @default_max_bundles 64
  @registry_table :solid_bundle_registry
  @registry_owner :solid_bundle_registry_owner

  @type template_source :: binary()
  @type name :: binary()
  @type index :: non_neg_integer()
  @type transform_fun :: (name(), Solid.Template.t() -> Solid.Template.t())

  @type t :: %__MODULE__{
          entries: %{name() => Prepared.t()},
          by_index: tuple(),
          name_to_index: %{name() => index()},
          grammar: term(),
          digest: binary(),
          default_extension: binary()
        }

  @enforce_keys [:entries, :by_index, :name_to_index, :grammar, :digest, :default_extension]
  defstruct [:entries, :by_index, :name_to_index, :grammar, :digest, :default_extension]

  @bundle_opts [:transform, :strict, :digest, :default_extension, :max_bundles, :evict_batch]

  @doc """
  Build an immutable `%Solid.Bundle{}` from a map (or enumerable of `{name, source}` pairs).

  Entries are parsed once with `Solid.parse/2`. By default (`strict: false`),
  unparseable entries are recorded as `{:error, template_error}` inside their
  `%Solid.FileSystem.Prepared{}` struct (matching `Solid.FileSystem.prepare/2`)
  and `build/2` returns `{:ok, bundle}`. Pass `strict: true` to return
  `{:error, [{name, error}, ...]}` instead.

  ## Options

    * `:default_extension` - Extension used to alias template names in
      `name_to_index` (defaults to `".liquid"`). Pass `nil` or `""` to disable
      extension aliasing. Exact names always take precedence over aliases.
    * `:transform` - Optional 2-arity callback `(name, %Solid.Template{}) -> %Solid.Template{}`
      run on each successfully parsed template before recompiling its render plan.
    * `:strict` - When `true`, fail `build/2` with `{:error, errors}` if any
      template fails to parse. Defaults to `false`.
    * `:digest` - Explicit binary digest for the bundle. When omitted, a
      deterministic SHA-256 hex digest is computed from sorted `{name, source}` pairs.
    * Any remaining options (such as `:parser`, `:tags`, `:mg_syntax`,
      `:filters_in_conditional_tags`) are forwarded to `Solid.parse/2` and
      `Solid.FileSystem.grammar/1`.
  """
  @spec build(%{name() => template_source()} | [{name(), template_source()}], keyword()) ::
          {:ok, t()} | {:error, [{name(), Exception.t()}]}
  def build(templates, opts \\ []) do
    default_ext = normalize_extension(Keyword.get(opts, :default_extension, @default_extension))
    transform = Keyword.get(opts, :transform)
    strict? = Keyword.get(opts, :strict, false)
    explicit_digest = Keyword.get(opts, :digest)
    parse_opts = Keyword.drop(opts, @bundle_opts)

    if not is_nil(transform) and not is_function(transform, 2) do
      raise ArgumentError, "expected :transform to be a 2-arity function or nil"
    end

    if not is_nil(explicit_digest) and not is_binary(explicit_digest) do
      raise ArgumentError, "expected :digest to be a binary or nil"
    end

    sorted_pairs =
      templates
      |> Enum.map(fn
        {name, source} when is_binary(name) and is_binary(source) ->
          {name, source}

        other ->
          raise ArgumentError,
                "expected template entries to be {binary_name, binary_source} tuples, got: #{inspect(other)}"
      end)
      |> Enum.sort_by(&elem(&1, 0))

    grammar = Solid.FileSystem.grammar(parse_opts)
    parser = parse_opts[:parser] || Solid.Parser

    {prepared_list, errors} =
      prepare_all(sorted_pairs, parse_opts, parser, grammar, transform, [], [])

    case {strict?, errors} do
      {true, [_ | _]} ->
        {:error, :lists.reverse(errors)}

      _ ->
        digest = explicit_digest || compute_digest(sorted_pairs)
        bundle = assemble(prepared_list, grammar, digest, default_ext)
        {:ok, bundle}
    end
  end

  @doc """
  Same as `build/2`, but returns the bundle directly or raises `ArgumentError`
  when `strict: true` encounters parse errors.
  """
  @spec build!(%{name() => template_source()} | [{name(), template_source()}], keyword()) :: t()
  def build!(templates, opts \\ []) do
    case build(templates, opts) do
      {:ok, bundle} ->
        bundle

      {:error, errors} ->
        summary =
          Enum.map_join(errors, ", ", fn {name, err} -> "#{name}: #{Exception.message(err)}" end)

        raise ArgumentError, "failed to build Solid.Bundle: #{summary}"
    end
  end

  @doc """
  Compute a deterministic SHA-256 hex digest over `{name, source}` pairs.

  Pairs are sorted by name and length-prefixed before hashing so distinct
  name/source boundaries never collide.
  """
  @spec compute_digest(Enumerable.t()) :: binary()
  def compute_digest(pairs) do
    pairs
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(:crypto.hash_init(:sha256), fn {name, source}, hash ->
      hash
      |> :crypto.hash_update(<<byte_size(name)::unsigned-64>>)
      |> :crypto.hash_update(name)
      |> :crypto.hash_update(<<byte_size(source)::unsigned-64>>)
      |> :crypto.hash_update(source)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @impl Solid.FileSystem
  def read_template_file(name, %__MODULE__{} = bundle) when is_binary(name) do
    case fetch(bundle, name) do
      {:ok, prepared} ->
        {:ok, prepared}

      :error ->
        {:error, %Solid.FileSystem.Error{reason: "No such template '#{name}'"}}
    end
  end

  def read_template_file(name, %__MODULE__{}) do
    {:error, %Solid.FileSystem.Error{reason: "No such template '#{inspect(name)}'"}}
  end

  @doc """
  Look up a `%Solid.FileSystem.Prepared{}` entry by exact name or normalized alias.
  """
  @spec fetch(t(), name()) :: {:ok, Prepared.t()} | :error
  def fetch(%__MODULE__{name_to_index: name_to_index, by_index: by_index}, name)
      when is_binary(name) do
    case name_to_index do
      %{^name => idx} -> {:ok, elem(by_index, idx)}
      _ -> :error
    end
  end

  def fetch(%__MODULE__{}, _name), do: :error

  @doc """
  Look up the integer index of a template by exact name or normalized alias.
  """
  @spec fetch_index(t(), name()) :: {:ok, index()} | :error
  def fetch_index(%__MODULE__{name_to_index: name_to_index}, name) when is_binary(name) do
    case name_to_index do
      %{^name => idx} -> {:ok, idx}
      _ -> :error
    end
  end

  def fetch_index(%__MODULE__{}, _name), do: :error

  @doc """
  Fetch a `%Solid.FileSystem.Prepared{}` entry directly by integer index.

  Returns `nil` when `index` is out of bounds.
  """
  @spec get_by_index(t(), integer()) :: Prepared.t() | nil
  def get_by_index(%__MODULE__{by_index: by_index}, index)
      when is_integer(index) and index >= 0 and index < tuple_size(by_index),
      do: elem(by_index, index)

  def get_by_index(%__MODULE__{}, _index), do: nil

  @doc """
  Fetch the parsed `%Solid.Template{}` for `name`.

  Returns `{:ok, template}`, `{:error, template_error}` when the entry failed
  to parse, or `{:error, :not_found}` when `name` is absent from the bundle.
  """
  @spec template(t(), name()) :: {:ok, Solid.Template.t()} | {:error, Exception.t() | :not_found}
  def template(%__MODULE__{} = bundle, name) do
    case fetch(bundle, name) do
      {:ok, %Prepared{parsed: parsed}} -> parsed
      :error -> {:error, :not_found}
    end
  end

  @doc """
  Return the number of unique template entries in the bundle.
  """
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{by_index: by_index}), do: tuple_size(by_index)

  @doc """
  Retrieve a bundle previously stored in `:persistent_term`, or `nil`.

  This is a direct lock-free `:persistent_term.get/2` read with no ETS lookup
  and no copying.
  """
  @spec get_persistent(term()) :: t() | nil
  def get_persistent(key) do
    :persistent_term.get(pt_key(key), nil)
  end

  @doc """
  Store a compiled `%Solid.Bundle{}` in the bounded `:persistent_term` store.

  Intended for published or long-lived bundles only; drafts and previews should
  remain outside `:persistent_term`.

  ## Options

    * `:max_bundles` - Maximum number of entries retained in the store
      (defaults to `Application.get_env(:solid, :max_persistent_bundles, 64)`).
    * `:evict_batch` - Number of oldest entries to evict together when the cap
      is exceeded (defaults to `1`, meaning strictly cap at `:max_bundles`).
  """
  @spec put_persistent(term(), t(), keyword()) :: :ok
  def put_persistent(key, %__MODULE__{} = bundle, opts \\ []) do
    max_bundles = resolve_max_bundles(opts)
    evict_batch = resolve_evict_batch(opts)

    with_registry_lock(fn ->
      put_locked(key, bundle, max_bundles, evict_batch)
    end)
  end

  @doc """
  Return the cached bundle for `key`, or build and store it on a miss.

  `builder_or_templates` may be either a 0-arity builder function returning
  `%Solid.Bundle{} | {:ok, %Solid.Bundle{}} | {:error, reason}` or a template
  map/enumerable passed to `build/2`.

  Building happens outside the registry lock so concurrent builds of distinct
  keys do not block each other. The store is re-checked under the lock before
  writing so a losing racer reuses the winner's bundle without triggering an
  extra `:persistent_term` overwrite GC.

  Do not use this for drafts, previews, or unbounded user-generated keys.
  """
  @spec get_or_build_persistent(
          term(),
          (-> t() | {:ok, t()} | {:error, term()})
          | %{name() => template_source()}
          | [{name(), template_source()}],
          keyword()
        ) :: {:ok, t()} | {:error, term()}
  def get_or_build_persistent(key, builder_or_templates, opts \\ []) do
    case get_persistent(key) do
      %__MODULE__{} = bundle ->
        {:ok, bundle}

      nil ->
        case run_builder(builder_or_templates, opts) do
          {:ok, %__MODULE__{} = bundle} ->
            max_bundles = resolve_max_bundles(opts)
            evict_batch = resolve_evict_batch(opts)

            with_registry_lock(fn ->
              case get_persistent(key) do
                %__MODULE__{} = existing ->
                  {:ok, existing}

                nil ->
                  put_locked(key, bundle, max_bundles, evict_batch)
                  {:ok, bundle}
              end
            end)

          {:error, _} = error ->
            error
        end
    end
  end

  @doc """
  Remove `key` from the persistent bundle store and registry.
  """
  @spec retire_persistent(term()) :: :ok
  def retire_persistent(key) do
    with_registry_lock(fn ->
      tid = ensure_registry()

      case :ets.lookup(tid, {:entry, key}) do
        [{{:entry, ^key}, seq}] ->
          :ets.delete(tid, {:entry, key})
          :ets.delete(tid, {:order, seq})
          :ets.update_counter(tid, {:meta, :count}, {2, -1})
          :persistent_term.erase(pt_key(key))
          :ok

        [] ->
          :ok
      end
    end)
  end

  @doc """
  Evict up to `count` oldest bundles from the persistent store.

  Returns the list of evicted keys ordered from oldest to newest.
  """
  @spec evict_oldest(non_neg_integer()) :: [term()]
  def evict_oldest(count \\ 1)

  def evict_oldest(count) when is_integer(count) and count <= 0, do: []

  def evict_oldest(count) when is_integer(count) and count > 0 do
    with_registry_lock(fn ->
      tid = ensure_registry()
      evict_oldest_locked(tid, count, [])
    end)
  end

  @doc """
  Return the number of bundles currently tracked in the persistent store.
  """
  @spec persistent_count() :: non_neg_integer()
  def persistent_count do
    case :ets.whereis(@registry_table) do
      :undefined ->
        0

      tid ->
        case :ets.lookup(tid, {:meta, :count}) do
          [{{:meta, :count}, count}] -> count
          [] -> 0
        end
    end
  end

  # --- Build helpers ---

  defp normalize_extension(nil), do: ""
  defp normalize_extension(""), do: ""
  defp normalize_extension(ext) when is_binary(ext), do: ext

  defp normalize_extension(other) do
    raise ArgumentError,
          "expected :default_extension to be a binary or nil, got: #{inspect(other)}"
  end

  defp prepare_all([], _parse_opts, _parser, _grammar, _transform, acc, errors),
    do: {:lists.reverse(acc), errors}

  defp prepare_all([{name, source} | rest], parse_opts, parser, grammar, transform, acc, errors) do
    parsed =
      case Solid.parse(source, parse_opts) do
        {:ok, %Solid.Template{} = template} ->
          template = apply_transform(transform, name, template)
          {:ok, template}

        {:error, _} = error ->
          error
      end

    prepared = %Prepared{
      source: source,
      parsed: parsed,
      result: parsed,
      parser: parser,
      grammar: grammar
    }

    errors =
      case parsed do
        {:error, err} -> [{name, err} | errors]
        {:ok, _} -> errors
      end

    prepare_all(rest, parse_opts, parser, grammar, transform, [{name, prepared} | acc], errors)
  end

  defp apply_transform(nil, _name, template), do: template

  defp apply_transform(transform, name, template) do
    case transform.(name, template) do
      %Solid.Template{} = transformed ->
        recompile_template(transformed)

      other ->
        raise ArgumentError,
              "expected :transform to return %Solid.Template{}, got: #{inspect(other)}"
    end
  end

  defp recompile_template(%Solid.Template{} = template) do
    if function_exported?(Solid.Template, :recompile, 1) do
      apply(Solid.Template, :recompile, [template])
    else
      %{
        template
        | plan: Solid.RenderPlan.compile(template.parsed_template),
          plan_version: Solid.RenderPlan.version()
      }
    end
  end

  defp assemble(prepared_list, grammar, digest, default_ext) do
    entries = Map.new(prepared_list)
    by_index = prepared_list |> Enum.map(&elem(&1, 1)) |> List.to_tuple()

    indexed =
      prepared_list
      |> Enum.with_index()
      |> Enum.map(fn {{name, _prepared}, idx} -> {name, idx} end)

    exact_map = Map.new(indexed)
    name_to_index = add_extension_aliases(indexed, exact_map, default_ext)

    %__MODULE__{
      entries: entries,
      by_index: by_index,
      name_to_index: name_to_index,
      grammar: grammar,
      digest: digest,
      default_extension: default_ext
    }
  end

  defp add_extension_aliases(_indexed, exact_map, ""), do: exact_map

  defp add_extension_aliases(indexed, exact_map, ext) do
    ext_size = byte_size(ext)

    Enum.reduce(indexed, exact_map, fn {name, idx}, acc ->
      cond do
        String.ends_with?(name, ext) and byte_size(name) > ext_size ->
          bare = binary_part(name, 0, byte_size(name) - ext_size)
          Map.put_new(acc, bare, idx)

        Path.extname(name) == "" ->
          Map.put_new(acc, name <> ext, idx)

        true ->
          acc
      end
    end)
  end

  # --- Persistent store helpers ---

  defp pt_key(key), do: {__MODULE__, :bundle, key}

  defp resolve_max_bundles(opts) do
    max =
      Keyword.get_lazy(opts, :max_bundles, fn ->
        Application.get_env(:solid, :max_persistent_bundles, @default_max_bundles)
      end)

    if is_integer(max) and max >= 1 do
      max
    else
      raise ArgumentError, "expected :max_bundles to be a positive integer, got: #{inspect(max)}"
    end
  end

  defp resolve_evict_batch(opts) do
    batch = Keyword.get(opts, :evict_batch, 1)

    if is_integer(batch) and batch >= 1 do
      batch
    else
      raise ArgumentError,
            "expected :evict_batch to be a positive integer, got: #{inspect(batch)}"
    end
  end

  defp run_builder(builder, _opts) when is_function(builder, 0) do
    case builder.() do
      %__MODULE__{} = bundle -> {:ok, bundle}
      {:ok, %__MODULE__{} = bundle} -> {:ok, bundle}
      {:error, _} = error -> error
      other -> {:error, {:invalid_bundle, other}}
    end
  end

  defp run_builder(templates, opts), do: build(templates, opts)

  defp put_locked(key, bundle, max_bundles, evict_batch) do
    tid = ensure_registry()
    seq = :ets.update_counter(tid, {:meta, :seq}, {2, 1})

    count =
      case :ets.lookup(tid, {:entry, key}) do
        [{{:entry, ^key}, old_seq}] ->
          :ets.delete(tid, {:order, old_seq})
          :ets.insert(tid, [{{:entry, key}, seq}, {{:order, seq}, key}])
          :ets.lookup_element(tid, {:meta, :count}, 2)

        [] ->
          :ets.insert(tid, [{{:entry, key}, seq}, {{:order, seq}, key}])
          :ets.update_counter(tid, {:meta, :count}, {2, 1})
      end

    :persistent_term.put(pt_key(key), bundle)

    if count > max_bundles do
      overflow = count - max_bundles
      evict_count = min(count - 1, max(overflow, evict_batch))
      evict_oldest_locked(tid, evict_count, [])
    end

    :ok
  end

  defp evict_oldest_locked(tid, remaining, evicted) do
    do_evict_oldest(tid, remaining, evicted, 0)
  end

  defp do_evict_oldest(tid, 0, evicted, removed) do
    if removed > 0, do: :ets.update_counter(tid, {:meta, :count}, {2, -removed})
    :lists.reverse(evicted)
  end

  defp do_evict_oldest(tid, remaining, evicted, removed) do
    case :ets.next(tid, {:order, -1}) do
      {:order, _seq} = order_key ->
        case :ets.lookup(tid, order_key) do
          [{^order_key, key}] ->
            :ets.delete(tid, order_key)
            :ets.delete(tid, {:entry, key})
            :persistent_term.erase(pt_key(key))
            do_evict_oldest(tid, remaining - 1, [key | evicted], removed + 1)

          [] ->
            do_evict_oldest(tid, remaining, evicted, removed)
        end

      _ ->
        if removed > 0, do: :ets.update_counter(tid, {:meta, :count}, {2, -removed})
        :lists.reverse(evicted)
    end
  end

  defp with_registry_lock(fun) do
    :global.trans({{__MODULE__, :registry}, self()}, fun, [node()])
  end

  defp ensure_registry do
    case :ets.whereis(@registry_table) do
      :undefined -> start_registry()
      tid -> tid
    end
  end

  defp start_registry do
    case Process.whereis(@registry_owner) do
      nil ->
        parent = self()
        ref = make_ref()

        {pid, mref} =
          spawn_monitor(fn ->
            Process.register(self(), @registry_owner)
            tid = :ets.new(@registry_table, [:named_table, :public, :ordered_set])
            :ets.insert(tid, [{{:meta, :seq}, 0}, {{:meta, :count}, 0}])
            send(parent, {ref, tid})
            registry_loop()
          end)

        receive do
          {^ref, tid} ->
            Process.demonitor(mref, [:flush])
            tid

          {:DOWN, ^mref, :process, ^pid, reason} ->
            raise RuntimeError, "failed to start Solid.Bundle registry: #{inspect(reason)}"
        end

      _pid ->
        :ets.whereis(@registry_table)
    end
  end

  defp registry_loop do
    receive do
      _ -> registry_loop()
    end
  end
end
