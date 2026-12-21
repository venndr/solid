defmodule Solid.Argument do
  @moduledoc """
  An Argument can be a field that will be inside the context or
  a value (String, Integer, etc)
  """

  alias Solid.{Context, Filter, UndefinedVariableError}

  @spec get([field: [String.t() | integer]] | [value: term], Context.t(), Keyword.t()) ::
          {:ok, term, Context.t()}
  def get(arg, context, opts \\ [])

  def get(arg, context, []) do
    get(arg, context, [], [])
  end

  def get(arg, context, opts) do
    {filters, opts} = Keyword.pop(opts, :filters, [])
    get(arg, context, filters, opts)
  end

  @doc false
  def get([value: value], context, filters, opts), do: result(value, filters, context, opts)

  def get([field: keys], context, filters, opts) do
    scopes = Keyword.get(opts, :scopes, [:iteration_vars, :vars, :counter_vars])

    case Context.get_in(context, keys, scopes, opts) do
      {:ok, value} ->
        result(value, filters, context, opts)

      {:error, {:not_found, key}} ->
        context =
          if Keyword.get(opts, :strict_variables, false) do
            Context.put_errors(context, %UndefinedVariableError{variable: key})
          else
            context
          end

        result(nil, filters, context, opts)
    end
  end

  defp result(input, filters, context, _) when filters in [[], nil], do: {:ok, input, context}

  defp result(input, filters, context, opts) do
    {value, context} = apply_filters(input, filters, context, opts)
    {:ok, value, context}
  end

  defp apply_filters(input, [], context, _opts), do: {input, context}

  defp apply_filters(
         input,
         [{:filter, [filter, {:arguments, [{:named_arguments, args}]}]} | filters],
         context,
         opts
       ) do
    {:ok, values, context} = parse_named_arguments(args, context, opts)

    {result, context} =
      filter
      |> Filter.apply([input | values], opts)
      |> case do
        {:error, exception, value} ->
          {value, Context.put_errors(context, exception)}

        {:ok, value} ->
          {value, context}
      end

    apply_filters(result, filters, context, opts)
  end

  defp apply_filters(input, [{:filter, [filter, {:arguments, args}]} | filters], context, opts) do
    {values, context} = positional(args, context, opts)

    {result, context} =
      filter
      |> Filter.apply([input | values], opts)
      |> case do
        {:error, exception, value} ->
          {value, Context.put_errors(context, exception)}

        {:ok, value} ->
          {value, context}
      end

    apply_filters(result, filters, context, opts)
  end

  defp positional([], context, _opts), do: {[], context}

  defp positional([arg | args], context, opts) do
    {:ok, value, context} = get([arg], context, [], opts)
    {tail, context} = positional(args, context, opts)
    {[value | tail], context}
  end

  @spec parse_named_arguments(list, Context.t(), Keyword.t()) :: {:ok, list, Context.t()}
  def parse_named_arguments(ast, context, opts \\ []) do
    {map, context} = bindings(ast, context, opts)
    {:ok, [map], context}
  end

  @doc false
  def bindings(ast, context, opts), do: bindings(ast, %{}, context, opts)

  defp bindings([], map, context, _opts), do: {map, context}

  defp bindings([name, arg | rest], map, context, opts) do
    {:ok, value, context} = get([arg], context, opts)
    bindings(rest, Map.put(map, name, value), context, opts)
  end
end
