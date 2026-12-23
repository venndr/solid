defmodule Solid.CompiledFilters do
  @moduledoc """
  Compile-time filter dispatch generator for custom filter modules.

  Using this module introspects `custom.__info__(:functions)` at compile time
  and emits:

    * `__solid_filter_table__/0` returning the `RenderPlan` filter table mapping
      both `{atom_name, liquid_arity}` and `{name_str, liquid_arity}` to:
      `{:custom, &Mod.f/a}`, `{:custom_opts, &Mod.f/(a+1)}`, or
      `{:custom_opts_retry, &Mod.f/(a+1), &Mod.f/a}`.
    * `resolve/2` for zero-allocation lookup of `{name_str | atom_name, liquid_arity}`.
    * `apply1/5`, `apply2/6`, `apply3/7`, `apply4/8`, and `apply_filter/5` static
      jump-table dispatchers with direct remote calls (zero `Kernel.apply/3`,
      zero `function_exported?/3`, zero dynamic atom creation) and exact
      `Solid.StandardFilter` error and `:empty` retry semantics.

  ## Example

      defmodule MyApp.CompiledFilters do
        use Solid.CompiledFilters, custom: MyApp.Filters
      end
  """

  alias Solid.{MGFilter, StandardFilter}

  @type table_entry ::
          {:custom, function()}
          | {:custom_opts, function()}
          | {:custom_opts_retry, function(), function()}

  @type filter_table :: %{{atom() | binary(), pos_integer()} => table_entry()}

  @doc """
  Build the `RenderPlan` custom-filter dispatch table for `module`.

  Matches `Solid.StandardFilter.apply_custom/5` resolution rules exactly:

    * `Solid.StandardFilter` returns `%{}` because standard built-ins are not
      custom overrides.
    * Dunder functions (`__*__`) and 0-arity helpers are excluded.
    * For `Solid.Filter`, internal `:apply` is excluded.
    * For any candidate `liquid_arity >= 1`:
      * Both `f/(a+1)` and `f/a` exported -> `{:custom_opts_retry, &Mod.f/(a+1), &Mod.f/a}`
      * Only `f/(a+1)` exported -> `{:custom_opts, &Mod.f/(a+1)}`
      * Only `f/a` exported -> `{:custom, &Mod.f/a}`
  """
  @spec build_table(module()) :: filter_table()
  def build_table(StandardFilter), do: %{}

  def build_table(module) when is_atom(module) do
    Code.ensure_compiled!(module)

    arities_by_name =
      module.__info__(:functions)
      |> Enum.reduce(%{}, fn {name, arity}, acc ->
        if filter_function?(module, name, arity) do
          Map.update(acc, name, MapSet.new([arity]), &MapSet.put(&1, arity))
        else
          acc
        end
      end)

    for {name, arities} <- arities_by_name,
        liquid_arity <- candidate_liquid_arities(arities),
        entry = classify_entry(module, name, liquid_arity, arities),
        key <- [{name, liquid_arity}, {Atom.to_string(name), liquid_arity}],
        into: %{} do
      {key, entry}
    end
  end

  @doc """
  Look up a `{name, liquid_arity}` entry in a filter table built by `build_table/1`.
  """
  @spec resolve(filter_table(), binary() | atom(), pos_integer()) :: table_entry() | nil
  def resolve(table, name, liquid_arity)
      when is_map(table) and is_integer(liquid_arity) and liquid_arity >= 1 do
    Map.get(table, {name, liquid_arity})
  end

  def resolve(_table, _name, _liquid_arity), do: nil

  defmacro __using__(opts) do
    custom_ast =
      case Keyword.fetch(opts, :custom) do
        {:ok, mod} -> mod
        :error -> raise ArgumentError, "use Solid.CompiledFilters requires :custom option"
      end

    custom = Macro.expand(custom_ast, __CALLER__)

    if not is_atom(custom) or is_nil(custom) do
      raise ArgumentError,
            "expected :custom to be a module atom, got: #{inspect(custom)}"
    end

    table = Solid.CompiledFilters.build_table(custom)

    atom_entries =
      table
      |> Enum.filter(fn {{name, _arity}, _entry} -> is_atom(name) end)
      |> Enum.sort_by(fn {{name, arity}, _entry} -> {Atom.to_string(name), arity} end)

    by_arity =
      Enum.group_by(atom_entries, fn {{_name, arity}, _entry} -> arity end)

    resolve_clauses =
      for {{name, arity}, entry} <- atom_entries do
        name_str = Atom.to_string(name)
        esc_entry = Macro.escape(entry)

        quote do
          def resolve(unquote(name_str), unquote(arity)), do: unquote(esc_entry)
          def resolve(unquote(name), unquote(arity)), do: unquote(esc_entry)
        end
      end

    apply1_clauses = build_apply_clauses(custom, Map.get(by_arity, 1, []), 1)
    apply2_clauses = build_apply_clauses(custom, Map.get(by_arity, 2, []), 2)
    apply3_clauses = build_apply_clauses(custom, Map.get(by_arity, 3, []), 3)
    apply4_clauses = build_apply_clauses(custom, Map.get(by_arity, 4, []), 4)

    high_arity_clauses =
      for {{name, arity}, entry} <- atom_entries, arity >= 5 do
        name_str = Atom.to_string(name)
        arg_vars = Macro.generate_arguments(arity, __MODULE__)
        esc_entry = Macro.escape(entry)

        quote do
          def apply_filter(
                unquote(name_str),
                [unquote_splicing(arg_vars)] = args,
                loc,
                opts,
                mode
              )
              when mode != :builtin do
            Solid.CompiledFilters.__invoke_entry__(
              unquote(custom),
              unquote(name),
              unquote(name_str),
              unquote(esc_entry),
              args,
              loc,
              opts,
              mode
            )
          end
        end
      end

    escaped_table = Macro.escape(table)

    quote do
      @doc false
      @spec __solid_filter_table__() :: Solid.CompiledFilters.filter_table()
      def __solid_filter_table__, do: unquote(escaped_table)

      @doc """
      Resolve a custom filter entry by string or atom name and Liquid arity.
      """
      @spec resolve(binary() | atom(), pos_integer()) :: Solid.CompiledFilters.table_entry() | nil
      unquote_splicing(resolve_clauses)
      def resolve(_name, _arity), do: nil

      @doc """
      Apply a 1-argument (input-only) filter via the compiled static jump table.
      """
      def apply1(filter, a1, loc, opts, mode \\ :liquid)

      def apply1(filter, a1, loc, opts, :builtin),
        do: Solid.StandardFilter.apply(filter, [a1], loc, opts, :builtin)

      unquote_splicing(apply1_clauses)

      def apply1(filter, a1, loc, opts, mode),
        do: Solid.CompiledFilters.__fallback__(filter, [a1], loc, opts, mode)

      @doc """
      Apply a 2-argument filter via the compiled static jump table.
      """
      def apply2(filter, a1, a2, loc, opts, mode \\ :liquid)

      def apply2(filter, a1, a2, loc, opts, :builtin),
        do: Solid.StandardFilter.apply(filter, [a1, a2], loc, opts, :builtin)

      unquote_splicing(apply2_clauses)

      def apply2(filter, a1, a2, loc, opts, mode),
        do: Solid.CompiledFilters.__fallback__(filter, [a1, a2], loc, opts, mode)

      @doc """
      Apply a 3-argument filter via the compiled static jump table.
      """
      def apply3(filter, a1, a2, a3, loc, opts, mode \\ :liquid)

      def apply3(filter, a1, a2, a3, loc, opts, :builtin),
        do: Solid.StandardFilter.apply(filter, [a1, a2, a3], loc, opts, :builtin)

      unquote_splicing(apply3_clauses)

      def apply3(filter, a1, a2, a3, loc, opts, mode),
        do: Solid.CompiledFilters.__fallback__(filter, [a1, a2, a3], loc, opts, mode)

      @doc """
      Apply a 4-argument filter via the compiled static jump table.
      """
      def apply4(filter, a1, a2, a3, a4, loc, opts, mode \\ :liquid)

      def apply4(filter, a1, a2, a3, a4, loc, opts, :builtin),
        do: Solid.StandardFilter.apply(filter, [a1, a2, a3, a4], loc, opts, :builtin)

      unquote_splicing(apply4_clauses)

      def apply4(filter, a1, a2, a3, a4, loc, opts, mode),
        do: Solid.CompiledFilters.__fallback__(filter, [a1, a2, a3, a4], loc, opts, mode)

      @doc """
      Apply a filter with an argument list via the compiled static jump table.
      """
      def apply_filter(filter, args, loc, opts, mode \\ :liquid)

      def apply_filter(filter, args, loc, opts, :builtin),
        do: Solid.StandardFilter.apply(filter, args, loc, opts, :builtin)

      def apply_filter(filter, [a1], loc, opts, mode),
        do: apply1(filter, a1, loc, opts, mode)

      def apply_filter(filter, [a1, a2], loc, opts, mode),
        do: apply2(filter, a1, a2, loc, opts, mode)

      def apply_filter(filter, [a1, a2, a3], loc, opts, mode),
        do: apply3(filter, a1, a2, a3, loc, opts, mode)

      def apply_filter(filter, [a1, a2, a3, a4], loc, opts, mode),
        do: apply4(filter, a1, a2, a3, a4, loc, opts, mode)

      unquote_splicing(high_arity_clauses)

      def apply_filter(filter, args, loc, opts, mode),
        do: Solid.CompiledFilters.__fallback__(filter, args, loc, opts, mode)
    end
  end

  # --- Compile-time helpers ---

  defp filter_function?(_module, _name, arity) when arity < 1, do: false
  defp filter_function?(Solid.Filter, :apply, _arity), do: false

  defp filter_function?(_module, name, _arity) do
    str = Atom.to_string(name)
    not (String.starts_with?(str, "__") and String.ends_with?(str, "__"))
  end

  defp candidate_liquid_arities(arities) do
    arities
    |> Enum.flat_map(fn
      1 -> [1]
      n when n >= 2 -> [n - 1, n]
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp classify_entry(module, name, liquid_arity, arities) do
    has_opts? = MapSet.member?(arities, liquid_arity + 1)
    has_plain? = MapSet.member?(arities, liquid_arity)

    cond do
      has_opts? and has_plain? ->
        {:custom_opts_retry, Function.capture(module, name, liquid_arity + 1),
         Function.capture(module, name, liquid_arity)}

      has_opts? ->
        {:custom_opts, Function.capture(module, name, liquid_arity + 1)}

      has_plain? ->
        {:custom, Function.capture(module, name, liquid_arity)}
    end
  end

  defp build_apply_clauses(custom, entries, arity) do
    fun_name = :"apply#{arity}"
    arg_vars = Macro.generate_arguments(arity, __MODULE__)
    first_arg = hd(arg_vars)

    for {{name, ^arity}, entry} <- entries do
      name_str = Atom.to_string(name)
      esc_entry = Macro.escape(entry)

      call_expr =
        case entry do
          {:custom, _fun} ->
            quote do
              unquote(custom).unquote(name)(unquote_splicing(arg_vars))
            end

          {:custom_opts, _f_opts} ->
            quote do
              unquote(custom).unquote(name)(unquote_splicing(arg_vars), opts)
            end

          {:custom_opts_retry, _f_opts, _f_plain} ->
            quote do
              try do
                unquote(custom).unquote(name)(unquote_splicing(arg_vars), opts)
              rescue
                ArgumentError ->
                  unquote(custom).unquote(name)(unquote_splicing(arg_vars))
              end
            end
        end

      undef_arity =
        case entry do
          {:custom, _} -> arity
          _ -> arity + 1
        end

      quote do
        def unquote(fun_name)(unquote(name_str), unquote_splicing(arg_vars), loc, opts, mode) do
          try do
            {:ok, unquote(call_expr)}
          rescue
            e in [ArithmeticError, FunctionClauseError, Protocol.UndefinedError] ->
              case mode do
                {:mg, _, _} when unquote(first_arg) === :empty ->
                  Solid.CompiledFilters.__dispatch_entry__(
                    unquote(custom),
                    unquote(name),
                    unquote(name_str),
                    unquote(esc_entry),
                    ["" | [unquote_splicing(tl(arg_vars))]],
                    loc,
                    opts,
                    mode
                  )

                _ ->
                  reraise e, __STACKTRACE__
              end

            e in ArgumentError ->
              Solid.CompiledFilters.__handle_arg_error__(
                unquote(name_str),
                unquote(first_arg),
                e,
                loc,
                opts,
                mode
              )

            e in Solid.ArgumentError ->
              Solid.CompiledFilters.__handle_solid_arg_error__(
                unquote(name_str),
                unquote(first_arg),
                e,
                loc,
                opts,
                mode
              )

            UndefinedFunctionError ->
              Solid.CompiledFilters.__handle_undef_error__(
                unquote(custom),
                unquote(name),
                unquote(name_str),
                unquote(undef_arity),
                [unquote_splicing(arg_vars)],
                loc,
                opts,
                mode
              )
          end
        end
      end
    end
  end

  # --- Runtime helpers ---

  @doc false
  def __invoke_entry__(mod, name, name_str, entry, [input | rest] = args, loc, opts, mode) do
    try do
      __dispatch_entry__(mod, name, name_str, entry, args, loc, opts, mode)
    rescue
      e in [ArithmeticError, FunctionClauseError, Protocol.UndefinedError] ->
        case mode do
          {:mg, _, _} when input === :empty ->
            __dispatch_entry__(mod, name, name_str, entry, ["" | rest], loc, opts, mode)

          _ ->
            reraise e, __STACKTRACE__
        end
    end
  end

  @doc false
  def __dispatch_entry__(mod, name, name_str, entry, [input | _] = args, loc, opts, mode) do
    undef_arity =
      case entry do
        {:custom, _} -> length(args)
        _ -> length(args) + 1
      end

    try do
      result =
        case entry do
          {:custom, fun} ->
            Kernel.apply(fun, args)

          {:custom_opts, f_opts} ->
            Kernel.apply(f_opts, args ++ [opts])

          {:custom_opts_retry, f_opts, f_plain} ->
            try do
              Kernel.apply(f_opts, args ++ [opts])
            rescue
              ArgumentError -> Kernel.apply(f_plain, args)
            end
        end

      {:ok, result}
    rescue
      e in ArgumentError ->
        __handle_arg_error__(name_str, input, e, loc, opts, mode)

      e in Solid.ArgumentError ->
        __handle_solid_arg_error__(name_str, input, e, loc, opts, mode)

      UndefinedFunctionError ->
        __handle_undef_error__(mod, name, name_str, undef_arity, args, loc, opts, mode)
    end
  end

  @doc false
  def __handle_arg_error__(_filter, _input, error, loc, _opts, :liquid),
    do: {:error, %Solid.ArgumentError{message: Exception.message(error), loc: loc}}

  def __handle_arg_error__(filter, input, _error, loc, opts, _mode),
    do: missing_filter(filter, input, loc, opts)

  @doc false
  def __handle_solid_arg_error__(_filter, _input, error, loc, _opts, :liquid),
    do: {:error, %{error | loc: loc}}

  def __handle_solid_arg_error__(filter, input, _error, loc, opts, _mode),
    do: missing_filter(filter, input, loc, opts)

  @doc false
  def __handle_undef_error__(
        mod,
        name,
        name_str,
        undef_arity,
        [input | _] = args,
        loc,
        opts,
        mode
      ) do
    case Enum.find(mod.__info__(:functions), &(elem(&1, 0) == name)) do
      {^name, expected_arity} when mode == :liquid ->
        {:error,
         %Solid.WrongFilterArityError{
           filter: name,
           expected_arity: expected_arity,
           arity: undef_arity,
           loc: loc
         }}

      {^name, _expected_arity} ->
        missing_filter(name_str, input, loc, opts)

      nil ->
        __fallback__(name_str, args, loc, opts, mode)
    end
  end

  @doc false
  def __fallback__(filter, args, loc, opts, :liquid) do
    StandardFilter.apply(
      filter,
      args,
      loc,
      Keyword.put(opts, :custom_filters, StandardFilter),
      :liquid
    )
  end

  def __fallback__(filter, [input | _] = args, loc, opts, {:mg, filters, purpose}) do
    next = MGFilter.consumer(filter, args, filters, purpose, opts)

    case MGFilter.call(filter, args, opts, next) do
      :error -> missing_filter(filter, input, loc, opts)
      result -> result
    end
  end

  def __fallback__(filter, args, loc, opts, mode) do
    StandardFilter.apply(
      filter,
      args,
      loc,
      Keyword.put(opts, :custom_filters, StandardFilter),
      mode
    )
  end

  defp missing_filter(filter, input, loc, opts) do
    if Keyword.get(opts, :strict_filters, false) do
      {:error, %Solid.UndefinedFilterError{loc: loc, filter: filter}, input}
    else
      {:ok, input}
    end
  end
end
