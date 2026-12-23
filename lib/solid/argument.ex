defmodule Solid.Argument do
  alias Solid.{
    AccessLiteral,
    Context,
    Filter,
    Lexer,
    Literal,
    MatcherNotImplementedError,
    StandardFilter,
    UndefinedVariableError,
    Variable
  }

  alias Solid.Parser.Loc

  @type t :: Variable.t() | Literal.t() | Solid.Range.t()

  @spec parse(Lexer.tokens()) ::
          {:ok, t, Lexer.tokens()} | {:error, binary, Lexer.loc()}
  def parse(tokens) do
    case Literal.parse(tokens) do
      {:ok, literal, rest} -> {:ok, literal, rest}
      {:error, _, _} -> parse_range(tokens)
    end
  end

  defp parse_range(tokens) do
    case Solid.Range.parse(tokens) do
      {:ok, range, rest} -> {:ok, range, rest}
      {:error, _, _} -> parse_variable(tokens)
    end
  end

  defp parse_variable(tokens) do
    case Variable.parse(tokens) do
      {:ok, var, rest} ->
        {:ok, var, rest}

      {:error, "Variable expected", meta} ->
        {:error, "Argument expected", meta}

      {:error, reason, meta} ->
        {:error, reason, meta}
    end
  end

  @spec parse_with_filters(Lexer.tokens()) ::
          {:ok, t, [Filter.t()], Lexer.tokens()} | {:error, binary, Lexer.loc()}
  def parse_with_filters(tokens) do
    with {:ok, argument, rest} <- parse(tokens),
         {:ok, filters, rest} <- filters(rest) do
      {:ok, argument, filters, rest}
    end
  end

  defp filters(tokens, filters \\ []) do
    case tokens do
      [{:pipe, _}, {:identifier, meta, filter} | rest] ->
        case rest do
          [{:colon, colon_meta} | rest] ->
            case arguments(rest) do
              {:ok, [], positional_arguments, _} when map_size(positional_arguments) == 0 ->
                {:error, "Arguments expected", colon_meta}

              {:ok, positional_arguments, named_arguments, rest} ->
                filter =
                  %Filter{
                    loc: Loc.new(meta),
                    function: filter,
                    positional_arguments: positional_arguments,
                    named_arguments: named_arguments
                  }

                filters(rest, [filter | filters])

              error ->
                error
            end

          _ ->
            filter =
              %Filter{
                loc: Loc.new(meta),
                function: filter,
                positional_arguments: [],
                named_arguments: %{}
              }

            filters(rest, [filter | filters])
        end

      # MG permits repeated separators before a filter.
      [{:pipe, _}, {:pipe, _} = pipe | rest] ->
        filters([pipe | rest], filters)

      [{:pipe, meta} | _rest] ->
        {:error, "Filter expected", meta}

      _ ->
        {:ok, Enum.reverse(filters), tokens}
    end
  end

  defp arguments(tokens, positional_arguments \\ [], named_arguments \\ %{})

  defp arguments([{:end, _}] = tokens, positional_arguments, named_arguments),
    do: {:ok, Enum.reverse(positional_arguments), named_arguments, tokens}

  # Another filter coming up
  defp arguments([{:pipe, _} | _rest] = tokens, positional_arguments, named_arguments) do
    {:ok, Enum.reverse(positional_arguments), named_arguments, tokens}
  end

  defp arguments(tokens, positional_arguments, named_arguments) do
    case tokens do
      [{:identifier, _meta, variable_name}, {:colon, _} | rest] ->
        case parse(rest) do
          {:ok, argument, rest} ->
            named_arguments = Map.put(named_arguments, variable_name, argument)

            case rest do
              [{:comma, _} | rest] ->
                arguments(rest, positional_arguments, named_arguments)

              _ ->
                {:ok, Enum.reverse(positional_arguments), named_arguments, rest}
            end

          error ->
            error
        end

      _rest ->
        case parse(tokens) do
          {:ok, argument, rest} ->
            positional_arguments = [argument | positional_arguments]

            case rest do
              [{:comma, _} | rest] ->
                arguments(rest, positional_arguments, named_arguments)

              _ ->
                {:ok, Enum.reverse(positional_arguments), named_arguments, rest}
            end

          error ->
            error
        end
    end
  end

  @default_scopes [:iteration_vars, :vars, :counter_vars]

  @doc "Similar to get/4 but outputs a printable representation"
  @spec render(t, Context.t(), [Filter.t()], Keyword.t()) :: {:ok, binary, Context.t()}
  @spec render(t, Context.t(), [Filter.t()], Keyword.t(), :text | :echo) ::
          {:ok, iodata | byte, Context.t()}
  def render(arg, context, filters, opts \\ [], format \\ :text) do
    case get(arg, context, filters, opts) do
      {:ok, value, _} = text when is_binary(value) ->
        text

      {:ok, nil, context} ->
        {:ok, "", context}

      {:ok, true, context} ->
        {:ok, "true", context}

      {:ok, false, context} ->
        {:ok, "false", context}

      {:ok, value, context} when is_float(value) ->
        text =
          if context.render_mode == :mg,
            do: Float.to_string(value),
            else: Solid.NumberHelper.float_to_string(value)

        {:ok, text, context}

      {:ok, value, context} when is_integer(value) and format != :echo ->
        {:ok, Integer.to_string(value), context}

      {:ok, value, context} ->
        {:ok, printed(value, arg, context, filters, format), context}
    end
  end

  @compile {:inline, printed: 5}
  defp printed(value, arg, context, filters, format) do
    if is_map(value) and not is_struct(value) and context.render_mode == :mg do
      case {arg, filters} do
        {%Variable{identifier: id, accesses: []}, []} ->
          stringify_lookup!(value, {:get, id, []}, context)

        {%Variable{identifier: id, accesses: [%Solid.AccessLiteral{value: key}]}, []} ->
          stringify_lookup!(value, {:get, id, [key]}, context)

        _ ->
          stringify!(value, if(liquid_syntax?(filters), do: :liquid, else: :mg))
      end
    else
      if format == :echo,
        do: echo!(value, nil, context),
        else: stringify!(value, context.render_mode)
    end
  end

  # MG inserts the result of echo directly into the iolist. Preserve valid
  # bytes and nested iodata, keeping text output for unsupported values.
  @doc false
  def echo!(byte, _, %{render_mode: :mg}) when is_integer(byte) and byte in 0..255, do: byte

  def echo!(list, _, %{render_mode: :mg}) when is_list(list) do
    _ = :erlang.iolist_size(list)
    list
  rescue
    ArgumentError -> stringify!(list, :mg)
  end

  def echo!(value, expr, context), do: stringify_lookup!(value, expr, context)

  @doc false
  def liquid_syntax?(filters) do
    Enum.any?(filters || [], &mixed_arguments?/1)
  end

  defp mixed_arguments?(filter),
    do: filter.positional_arguments != [] and map_size(filter.named_arguments) != 0

  # Maps have different printed representations. Keep the Liquid form
  # for lists' virtual fields and assignments using Liquid-only syntax.
  @doc false
  def stringify_lookup!(value, _, _) when is_binary(value), do: value

  def stringify_lookup!(value, {:get, id, [key]}, %{render_mode: :mg} = context)
      when is_map(value) and not is_struct(value) and key in ["first", "last"] do
    scopes = Keyword.get(context.matcher_options, :scopes, @default_scopes)

    if Context.builtin_list?(context, id, scopes),
      do: stringify!(value),
      else: stringify!(value, :mg)
  end

  def stringify_lookup!(value, {:get, id, []}, %{render_mode: :mg} = context)
      when is_map(value) and not is_struct(value) do
    if Map.get(context.registers, {__MODULE__, id}) === value,
      do: stringify!(value),
      else: stringify!(value, :mg)
  end

  def stringify_lookup!(value, _, context), do: stringify!(value, context.render_mode)

  @doc false
  def stringify!(value, _) when is_binary(value), do: value
  def stringify!(nil, _), do: ""
  def stringify!(true, _), do: "true"
  def stringify!(false, _), do: "false"
  def stringify!(value, _) when is_integer(value), do: Integer.to_string(value)

  def stringify!(value, :liquid) when is_float(value),
    do: Solid.NumberHelper.float_to_string(value)

  def stringify!(value, :mg) when is_float(value), do: Float.to_string(value)
  def stringify!(value, :liquid), do: stringify!(value)

  def stringify!(value, :mg) do
    if Solid.MGFilter.printable?(value),
      do: Solid.Object.stringify!(value),
      else: stringify!(value)
  end

  @doc false
  def stringify!(value) when is_binary(value), do: value
  def stringify!(nil), do: ""
  def stringify!(true), do: "true"
  def stringify!(false), do: "false"
  def stringify!(value) when is_integer(value), do: Integer.to_string(value)

  def stringify!(value) when is_list(value) do
    value
    |> List.flatten()
    |> Enum.map_join(&stringify!/1)
  end

  def stringify!(value) when is_float(value), do: Solid.NumberHelper.float_to_string(value)

  def stringify!(%Decimal{} = value), do: Solid.NumberHelper.decimal_to_string(value)

  def stringify!(value) when is_map(value) and not is_struct(value) do
    Solid.Inspect.inspect(value)
  end

  def stringify!(%Literal.Empty{}), do: ""
  def stringify!(%Literal.Blank{}), do: ""

  def stringify!(range) when is_struct(range, Range) do
    "#{range.first}..#{range.last}"
  end

  def stringify!(two_tuple) when is_tuple(two_tuple) and tuple_size(two_tuple) == 2 do
    "#{elem(two_tuple, 0)}#{elem(two_tuple, 1)}"
  end

  def stringify!(value), do: to_string(value)

  @blank_literals [Literal.Blank, Literal.Empty]

  @doc """
  Like `get/4`, for an operand of a comparison (`==`, `!=`, `contains`, ...)
  or a `when` value. A bare `blank` or `empty` is kept as `%Literal.Blank{}` or
  `%Literal.Empty{}`, so the comparison checks the other side's emptiness.
  """
  @spec get_operand(t, Context.t(), [Filter.t()], Keyword.t()) :: {:ok, term, Context.t()}
  def get_operand(arg, context, filters, opts \\ [])

  def get_operand(%Variable{} = arg, context, [], opts), do: resolve(arg, context, opts)

  def get_operand(arg, %{render_mode: :mg} = context, filters, opts),
    do: do_fetch(arg, context, filters, opts, :value)

  def get_operand(%Literal{value: %struct{} = literal}, context, [], _opts)
      when struct in @blank_literals,
      do: {:ok, literal, context}

  def get_operand(arg, context, filters, opts), do: get(arg, context, filters, opts)

  @doc "Resolve a legacy tag argument, including optional filters."
  def get(arg, context), do: get(arg, context, [])
  def get(arg, context, opts) when is_list(arg), do: Solid.LegacyArgument.get(arg, context, opts)
  def get(arg, context, filters), do: get(arg, context, filters, [])

  defdelegate bindings(ast, context, opts), to: Solid.LegacyArgument
  defdelegate parse_named_arguments(ast, context, opts \\ []), to: Solid.LegacyArgument

  @spec get(t, Context.t(), [Filter.t()], Keyword.t()) :: {:ok, term, Context.t()}
  def get(arg, context, filters, opts) when is_list(arg),
    do: Solid.LegacyArgument.get(arg, context, filters, opts)

  def get(%Variable{} = arg, context, [], opts), do: resolve(arg, context, opts)

  def get(arg, context, filters, opts) do
    case fetch(arg, context, filters, opts) do
      {:ok, _, _} = found -> found
      {:error, exception, context} -> {:ok, Exception.message(exception), context}
    end
  end

  @doc """
  Like `get/4`, but tells a filter that fails apart from a value.

  In Liquid mode a filter error can return `{:error, exception, context}`.
  `get/4` uses the message as the value in that case. In MG mode the input
  continues through the chain and the context carries any errors.
  """
  @spec fetch(t, Context.t(), [Filter.t()], Keyword.t()) ::
          {:ok, term, Context.t()} | {:error, Exception.t(), Context.t()}
  def fetch(arg, context, filters, opts \\ [])

  def fetch(arg, context, filters, opts), do: do_fetch(arg, context, filters, opts, :output)

  @doc false
  def fetch_assignment(arg, context, filters, opts),
    do: do_fetch(arg, context, filters, opts, :value)

  # The old parser reserved `empty` but treated `blank` as a variable name.
  defp do_fetch(
         %Literal{value: %Literal.Blank{}, loc: loc},
         %{render_mode: :mg} = context,
         filters,
         opts,
         purpose
       ) do
    variable = %Variable{identifier: "blank", original_name: "blank", accesses: [], loc: loc}
    {:ok, value, resolved} = resolve(variable, context, opts)
    error = if resolved.errors != context.errors, do: hd(resolved.errors)
    apply_filters(value, filters, resolved, opts, purpose, {:blank, error})
  end

  defp do_fetch(%Literal{value: value}, context, [], _, _) when not is_struct(value),
    do: {:ok, value, context}

  defp do_fetch(arg, context, filters, opts, _) when filters in [nil, []],
    do: resolve(arg, context, opts)

  defp do_fetch(arg, context, filters, opts, purpose) do
    {:ok, value, context} = resolve(arg, context, opts)
    apply_filters(value, filters, context, opts, purpose)
  end

  @compile {:inline, mixed_arguments?: 1, filter_args: 4, do_get: 3, search: 3}

  # The short way to look up variables searches the default scopes and has no
  # way to report a missing variable.
  @doc false
  def default_search?([{key, _} | opts]) when key not in [:scopes, :strict_variables],
    do: default_search?(opts)

  def default_search?([{:strict_variables, strict} | opts]) when strict in [nil, false],
    do: default_search?(opts)

  def default_search?(opts), do: opts == []

  # In MG a literal path can usually go straight to the scopes. The settings are
  # for the very list of options a render started with, so check other lists.
  # Never compare them by value: they can hold all of an application's files.
  defp resolve(arg, %{settings: {_own, mode, struct, _filter_config, _shared}} = context, opts)
       when mode in [:mg_host, :builtin] and struct != nil do
    with %Variable{identifier: id, accesses: accesses} when is_binary(id) <- arg,
         path when is_list(path) <- path(accesses),
         # A tag can still have changed the context since the render started
         %{render_mode: :mg, matcher_module: Solid.Matcher, map_matcher: impl}
         when impl not in [nil, :fallback] <- context,
         true <- default_search?(opts) do
      {:ok, Solid.Matcher.Builtins.find(context, struct, [id | path], opts), context}
    else
      _ -> search(arg, context, opts)
    end
  end

  # Older serialized contexts carried a 3-tuple settings field.
  defp resolve(arg, %{settings: {own, struct, _}} = context, opts) when struct != nil do
    with %Variable{identifier: id, accesses: accesses} when is_binary(id) <- arg,
         path when is_list(path) <- path(accesses),
         %{render_mode: :mg, matcher_module: Solid.Matcher, map_matcher: impl}
         when impl not in [nil, :fallback] <- context,
         true <- :erts_debug.same(own, opts) or default_search?(opts) do
      {:ok, Solid.Matcher.Builtins.find(context, struct, [id | path], opts), context}
    else
      _ -> search(arg, context, opts)
    end
  end

  defp resolve(arg, context, opts), do: search(arg, context, opts)

  defp path([]), do: []
  defp path([%AccessLiteral{value: key}]), do: [key]

  defp path([%AccessLiteral{value: key} | rest]) do
    with keys when is_list(keys) <- path(rest), do: [key | keys]
  end

  defp path(_), do: :dynamic

  defp search(arg, context, opts) do
    case do_get(arg, context, opts) do
      {:ok, _, _} = resolved ->
        resolved

      {:error, {:not_found, key}, context} ->
        context =
          if Keyword.get(opts, :strict_variables, false) do
            Context.put_errors(context, %UndefinedVariableError{
              variable: key,
              original_name: arg.original_name,
              loc: arg.loc
            })
          else
            context
          end

        {:ok, nil, context}

      {:error, {{:protocol_not_implemented, mod}, key}, context} ->
        context =
          if Keyword.get(opts, :strict_variables, false) do
            Context.put_errors(context, %MatcherNotImplementedError{
              struct: mod,
              variable: key,
              original_name: arg.original_name,
              loc: arg.loc
            })
          else
            context
          end

        {:ok, nil, context}
    end
  end

  # MG exposed the atom :empty to expressions, filters and output.
  defp do_get(%Literal{value: %Literal.Empty{}}, %{render_mode: :mg} = context, _opts),
    do: {:ok, :empty, context}

  defp do_get(%Literal{value: %struct{}}, context, _options) when struct in @blank_literals,
    do: {:ok, "", context}

  defp do_get(%Literal{value: %Literal.Float{} = number}, context, _options),
    do: {:ok, Map.fetch!(number, context.render_mode), context}

  defp do_get(%Literal{value: value}, context, _options), do: {:ok, value, context}

  defp do_get(%Variable{} = variable, context, options) do
    scopes = Keyword.get(options, :scopes, @default_scopes)
    Context.get_in(context, variable, scopes, options)
  end

  defp do_get(%Solid.Range{} = range, context, options),
    do: Solid.Range.resolve(range, context, options, :liquid)

  defp apply_filters(input, filters, context, opts, purpose, literal \\ nil)

  defp apply_filters(input, filters, context, _opts, _, _) when filters in [nil, []],
    do: {:ok, input, context}

  defp apply_filters(input, [filter | filters], context, opts, purpose, literal) do
    {args, context} = filter_args(input, filter, context, opts)

    {result, context} =
      cond do
        context.render_mode == :liquid ->
          {StandardFilter.apply(filter.function, args, filter.loc, opts), context}

        # The old parser rejected mixed positional and named arguments.
        mixed_arguments?(filter) ->
          {args, context} = liquid_input(args, context, literal)
          {StandardFilter.apply(filter.function, args, filter.loc, opts), context}

        true ->
          mode = {:mg, filters, purpose}

          case StandardFilter.apply(filter.function, args, filter.loc, opts, mode) do
            :fallback ->
              {args, context} = liquid_input(args, context, literal)
              {StandardFilter.apply(filter.function, args, filter.loc, opts, :builtin), context}

            result ->
              {result, context}
          end
      end

    case result do
      {:ok, value} ->
        if filters == [],
          do: {:ok, value, context},
          else: apply_filters(value, filters, context, opts, purpose)

      {:error, exception, value} when context.render_mode == :mg ->
        apply_filters(value, filters, Context.put_errors(context, exception), opts, purpose)

      {:error, exception} when context.render_mode == :mg ->
        apply_filters(input, filters, Context.put_errors(context, exception), opts, purpose)

      {:error, exception, value} ->
        {:ok, value, Context.put_errors(context, exception)}

      {:error, exception} ->
        {:error, exception, Context.put_errors(context, exception)}
    end
  end

  # In a Liquid-only expression blank is a literal. Undo only the
  # provisional lookup error, keeping errors from the filter arguments.
  defp liquid_input([_ | args], context, {:blank, error}) do
    context = if error, do: %{context | errors: List.delete(context.errors, error)}, else: context
    {["" | args], context}
  end

  defp liquid_input([:empty | args], context, _), do: {["" | args], context}
  defp liquid_input(args, context, _), do: {args, context}

  defp filter_args(input, %{positional_arguments: args, named_arguments: named}, context, opts)
       when map_size(named) == 0 do
    case args do
      [] ->
        {[input], context}

      [%Literal{value: value}] when not is_struct(value) ->
        {[input, value], context}

      [arg] ->
        {:ok, value, context} = get(arg, context, [], opts)
        {[input, value], context}

      [%Literal{value: v1}, %Literal{value: v2}]
      when not is_struct(v1) and not is_struct(v2) ->
        {[input, v1, v2], context}

      [arg1, arg2] ->
        {:ok, v1, context} = get(arg1, context, [], opts)
        {:ok, v2, context} = get(arg2, context, [], opts)
        {[input, v1, v2], context}

      args ->
        {values, context} = positional_args(args, context, opts)
        {[input | values], context}
    end
  end

  defp filter_args(input, filter, context, opts) do
    {values, context} = positional_args(filter.positional_arguments, context, opts)

    {named, context} =
      Enum.reduce(filter.named_arguments, {%{}, context}, fn {key, arg}, {named, context} ->
        {:ok, value, context} = get(arg, context, [], opts)
        {Map.put(named, key, value), context}
      end)

    args = if named == %{}, do: values, else: values ++ [named]
    {[input | args], context}
  end

  defp positional_args(args, context, opts) do
    Enum.map_reduce(args, context, fn arg, context ->
      {:ok, value, context} = get(arg, context, [], opts)
      {value, context}
    end)
  end
end
