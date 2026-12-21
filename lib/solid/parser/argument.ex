defmodule Solid.Parser.Argument do
  import NimbleParsec
  alias Solid.Parser.{Variable, Literal}

  @dialyzer :no_opaque

  defp space(), do: Literal.whitespace(min: 0)
  defp identifier(), do: ascii_string([?a..?z, ?A..?Z, ?0..?9, ?_, ?-, ??], min: 1)

  def argument_name() do
    identifier()
    |> concat(ascii_string([?a..?z, ?A..?Z, ?_], min: 0))
    |> reduce({Enum, :join, []})
  end

  # Reuse the generated functions. Embedding the full grammar in each
  # object, argument and filter also duplicates it in every custom parser.
  defcombinator(:field, Variable.field())
  defcombinator(:argument, choice([Literal.value(), parsec(:field)]))

  def argument, do: parsec({__MODULE__, :argument})

  def named_argument() do
    argument_name()
    |> ignore(string(":"))
    |> ignore(space())
    |> concat(argument())
  end

  def positional_arguments() do
    argument()
    |> repeat(
      ignore(space())
      |> ignore(string(","))
      |> ignore(space())
      |> concat(argument())
    )
  end

  def named_arguments() do
    named_argument()
    |> repeat(
      ignore(space())
      |> ignore(string(","))
      |> ignore(space())
      |> concat(named_argument())
    )
    |> tag(:named_arguments)
  end

  def with_parameter() do
    ignore(string("with"))
    |> ignore(space())
    |> concat(parsec({__MODULE__, :field}))
    |> ignore(space())
    |> ignore(string("as"))
    |> ignore(space())
    |> concat(argument_name())
    |> tag(:with_parameter)
  end

  def filter() do
    filter_name =
      ascii_string([?a..?z, ?A..?Z], 1)
      |> concat(ascii_string([?a..?z, ?A..?Z, ?_, ?0..?9], min: 0))
      |> reduce({Enum, :join, []})

    ignore(space())
    |> ignore(string("|"))
    |> times(min: 1)
    |> ignore(space())
    |> concat(filter_name)
    |> tag(
      optional(ignore(string(":")) |> ignore(space()) |> concat(arguments())),
      :arguments
    )
    |> tag(:filter)
  end

  def arguments(), do: choice([named_arguments(), positional_arguments()])
end
