defmodule Solid.Object do
  @moduledoc """
  Liquid objects are arguments with filter(s) applied to them
  """
  alias Solid.{Argument, Context}

  @spec render(Keyword.t(), Context.t(), Keyword.t()) :: {:ok, String.t(), Context.t()}
  def render([], context, _options), do: {:ok, [], context}

  def render(object, context, options) when is_list(object) do
    argument = object[:argument]

    {:ok, value, context} =
      Argument.get(argument, context, [filters: object[:filters]] ++ options)

    {:ok, stringify!(value), context}
  end

  @doc false
  def stringify!(value) when is_binary(value), do: value
  def stringify!(value) when is_integer(value), do: Integer.to_string(value)

  def stringify!(value) when is_list(value) do
    value
    |> List.flatten()
    |> Enum.join()
  end

  def stringify!(value) when is_map(value) and not is_struct(value) do
    inspect(value)
  end

  def stringify!(value), do: to_string(value)
end
