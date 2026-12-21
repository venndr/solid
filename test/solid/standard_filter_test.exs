defmodule Solid.StandardFilterTest do
  use ExUnit.Case, async: true
  alias Solid.StandardFilter
  doctest Solid.StandardFilter

  @loc %Solid.Parser.Loc{line: 1, column: 1}

  test "string filters count and slice graphemes at ASCII and Unicode boundaries" do
    for prefix <- ["", "a", "ABCdef", "1234567", "a longer prefix "],
        suffix <- ["", "\r\n", "\t\n", "a\u0301", "ß", "ǳΟΔΟΣ", "東京", "👩🏼‍💻", "🇪🇸"] do
      string = prefix <> suffix <> "XyZ"

      assert StandardFilter.size(string) == String.length(string)
      assert StandardFilter.capitalize(string) == String.capitalize(string)
      assert StandardFilter.upcase(string) == String.upcase(string)
      assert StandardFilter.downcase(string) == String.downcase(string)

      for start <- [-100, -3, -1, 0, 1, byte_size(prefix), 100],
          count <- [0, 1, 2, 7, 100] do
        assert StandardFilter.slice(string, start, count) == String.slice(string, start, count)
      end
    end
  end

  test "integer arithmetic keeps precision and uses the divisor's sign" do
    large = Integer.pow(10, 40) + 1
    assert StandardFilter.plus(large, 2) === large + 2
    assert StandardFilter.minus(large, 2) === large - 2
    assert StandardFilter.times(large, 3) === large * 3
    assert StandardFilter.divided_by(-7, 3) === -3
    assert StandardFilter.modulo(-7, 3) === 2
    assert StandardFilter.modulo(7, -3) === -2

    assert {:error, %Solid.ArgumentError{message: "divided by 0", loc: @loc}} =
             StandardFilter.apply("modulo", [5, 0], @loc, [])
  end

  test "ceil and floor respect the active decimal precision" do
    Decimal.Context.with(%Decimal.Context{precision: 2}, fn ->
      for integer <- [-189, 189, 1234] do
        expected = Decimal.new(integer) |> Decimal.round(0, :ceiling) |> Decimal.to_integer()
        assert StandardFilter.ceil(integer) === expected

        expected = Decimal.new(integer) |> Decimal.round(0, :floor) |> Decimal.to_integer()
        assert StandardFilter.floor(integer) === expected
      end
    end)
  end

  describe "apply/4" do
    test "basic filter" do
      assert StandardFilter.apply("upcase", ["ac"], @loc, []) == {:ok, "AC"}
    end

    test "argument error" do
      assert StandardFilter.apply("base64_url_safe_decode", [1], @loc, []) == {
               :error,
               %Solid.ArgumentError{
                 message: "invalid base64 provided to base64_url_safe_decode",
                 loc: @loc
               }
             }
    end

    test "wrong arity" do
      assert StandardFilter.apply("upcase", ["ac", "extra", "arg"], @loc, []) == {
               :error,
               %Solid.WrongFilterArityError{
                 filter: :upcase,
                 expected_arity: 1,
                 arity: 3,
                 loc: @loc
               }
             }
    end

    test "filter not found" do
      assert StandardFilter.apply("no_filter_here", [1, 2, 3], @loc, []) == {:ok, 1}
    end

    test "filter not found with strict_filters" do
      assert StandardFilter.apply("no_filter_here", [1, 2, 3], @loc, strict_filters: true) ==
               {
                 :error,
                 %Solid.UndefinedFilterError{filter: "no_filter_here", loc: @loc},
                 1
               }
    end
  end

  test "it applies a function as custom filter" do
    user_locale = "en"

    custom_filters = fn
      "format_number", [num] ->
        {:ok, "#{user_locale}: #{num}"}

      "format_number", [num, locale] ->
        {:ok, "#{locale}: #{num}"}

      _, _ ->
        :error
    end

    assert "en: 41" ==
             "{{ number | format_number }}"
             |> Solid.parse!()
             |> Solid.render!(%{"number" => 41}, custom_filters: custom_filters)
             |> to_string()

    assert "fr: 41" ==
             "{{ number | format_number: 'fr' }}"
             |> Solid.parse!()
             |> Solid.render!(%{"number" => 41}, custom_filters: custom_filters)
             |> to_string()
  end

  test "custom filter throw undefined error" do
    assert ["41"] ==
             "{{ number | format_number }}"
             |> Solid.parse!()
             |> Solid.render!(%{"number" => 41},
               custom_filters: fn _func, _args ->
                 apply(Map, :does_not_exist, [])
               end
             )
  end
end
