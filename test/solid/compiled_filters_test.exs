defmodule Solid.CompiledFiltersTest do
  use ExUnit.Case, async: true

  alias Solid.Parser.Loc
  alias Solid.StandardFilter

  @loc %Loc{line: 1, column: 5}

  defmodule SampleFilters do
    def __helper_internal__(x), do: x
    def zero_arity, do: :ignored

    # Plain 1-arg filter
    def exclaim(input), do: "#{input}!"

    # Opts-only 1-arg filter (exported as arity 2)
    def greet(input, opts), do: "#{opts[:prefix] || "hi"} #{input}"

    # Both plain and opts (arity 1 and 2) -> custom_opts_retry for liquid_arity 1, custom for 2
    def round_ish(input), do: "plain:#{input}"
    def round_ish(input, opts) when is_list(opts), do: "opts:#{opts[:tag]}:#{input}"
    def round_ish(_input, :bad_opt), do: raise(ArgumentError, "reject opt")
    def round_ish(input, precision) when is_integer(precision), do: "prec:#{input}:#{precision}"
    def round_ish(_input, opts) when is_map(opts), do: raise(ArgumentError, "not opts")

    # 3-arg plain filter
    def wrap3(input, left, right), do: "#{left}#{input}#{right}"

    # 4-arg filter with opts retry
    def join4(a, b, c, d), do: "#{a}-#{b}-#{c}-#{d}"

    def join4(a, b, c, d, opts) do
      if opts[:reject], do: raise(ArgumentError, "nope"), else: "#{opts[:sep]}#{a}#{b}#{c}#{d}"
    end

    # 5-arg filter (beyond apply4)
    def pack5(a, b, c, d, e), do: "#{a}|#{b}|#{c}|#{d}|#{e}"

    # Error and :empty retry behavior
    def upcase(_input), do: raise(ArgumentError, "custom upcase")
    def solid_boom(_input), do: raise(Solid.ArgumentError, message: "solid boom")

    def empty_fc(input) when is_binary(input), do: "bin:#{input}"

    def empty_retry_both(:empty, _opts), do: raise(ArgumentError, "reject atom")
    def empty_retry_both("", _opts), do: "empty_opts_ok"

    def empty_retry_both(:empty), do: raise(FunctionClauseError)
    def empty_retry_both(""), do: "empty_plain_ok"

    def empty_arith(:empty, _opts), do: raise(ArithmeticError, message: "badarith")
    def empty_arith(v, opts) when is_binary(v), do: "#{opts[:tag]}:#{v}"

    def broken_call(_input), do: apply(Map, :does_not_exist, [])
    def broken_call(_input, _extra, _extra2), do: :ok

    def only_opts_boom(_input, _opts), do: raise(ArgumentError, "opts boom")
  end

  defmodule Compiled do
    use Solid.CompiledFilters, custom: Solid.CompiledFiltersTest.SampleFilters
  end

  defmodule EmptyFilters do
  end

  defmodule CompiledEmpty do
    use Solid.CompiledFilters, custom: Solid.CompiledFiltersTest.EmptyFilters
  end

  defmodule Item do
    defstruct [:k]
  end

  describe "__solid_filter_table__/0 and resolve/2" do
    test "matches exact plan-v3 tuple contract for both atom and string keys" do
      table = Compiled.__solid_filter_table__()

      # Dunder and 0-arity helpers are excluded
      refute Map.has_key?(table, {:__helper_internal__, 1})
      refute Map.has_key?(table, {"__helper_internal__", 1})
      refute Map.has_key?(table, {:__info__, 1})
      refute Map.has_key?(table, {:zero_arity, 0})
      refute Map.has_key?(table, {"zero_arity", 0})

      # Plain 1-arg
      assert table[{:exclaim, 1}] === {:custom, &SampleFilters.exclaim/1}
      assert table[{"exclaim", 1}] === {:custom, &SampleFilters.exclaim/1}
      assert Compiled.resolve("exclaim", 1) === {:custom, &SampleFilters.exclaim/1}
      assert Compiled.resolve(:exclaim, 1) === {:custom, &SampleFilters.exclaim/1}
      assert Compiled.resolve("exclaim", 2) == nil

      # Opts-only (exported as /2)
      assert table[{:greet, 1}] === {:custom_opts, &SampleFilters.greet/2}
      assert table[{"greet", 1}] === {:custom_opts, &SampleFilters.greet/2}
      assert table[{:greet, 2}] === {:custom, &SampleFilters.greet/2}
      assert table[{"greet", 2}] === {:custom, &SampleFilters.greet/2}

      # Both /1 and /2 exported -> custom_opts_retry for arity 1, custom for arity 2
      assert table[{:round_ish, 1}] ===
               {:custom_opts_retry, &SampleFilters.round_ish/2, &SampleFilters.round_ish/1}

      assert table[{"round_ish", 1}] ===
               {:custom_opts_retry, &SampleFilters.round_ish/2, &SampleFilters.round_ish/1}

      assert table[{:round_ish, 2}] === {:custom, &SampleFilters.round_ish/2}
      assert Compiled.resolve("round_ish", 2) === {:custom, &SampleFilters.round_ish/2}

      # Higher arities
      assert table[{:wrap3, 3}] === {:custom, &SampleFilters.wrap3/3}

      assert table[{:join4, 4}] ===
               {:custom_opts_retry, &SampleFilters.join4/5, &SampleFilters.join4/4}

      assert table[{:pack5, 5}] === {:custom, &SampleFilters.pack5/5}
      assert Compiled.resolve("missing_filter", 1) == nil
    end

    test "build_table/1 returns empty map for StandardFilter and excludes Filter.apply" do
      assert Solid.CompiledFilters.build_table(StandardFilter) == %{}
      filter_table = Solid.CompiledFilters.build_table(Solid.Filter)
      refute Map.has_key?(filter_table, {:apply, 3})
      refute Map.has_key?(filter_table, {"apply", 3})
      assert filter_table[{"upcase", 1}] === {:custom, &Solid.Filter.upcase/1}
      assert CompiledEmpty.__solid_filter_table__() == %{}
    end

    test "resolve/3 works on runtime tables and rejects invalid arities" do
      table = Compiled.__solid_filter_table__()

      assert Solid.CompiledFilters.resolve(table, "exclaim", 1) ===
               {:custom, &SampleFilters.exclaim/1}

      assert Solid.CompiledFilters.resolve(table, "exclaim", 0) == nil
      assert Solid.CompiledFilters.resolve(table, "exclaim", -1) == nil
    end
  end

  describe "parity with Solid.StandardFilter.apply/5" do
    test "dispatches apply1..apply4 and apply_filter identically in liquid and mg modes" do
      base_opts = [custom_filters: SampleFilters, prefix: "hello", tag: "T", sep: ":"]

      cases = [
        {"exclaim", ["hi"], base_opts, :liquid},
        {"exclaim", ["hi"], base_opts, {:mg, [], :output}},
        {"greet", ["ada"], base_opts, :liquid},
        {"greet", ["ada"], base_opts, {:mg, [], :output}},
        {"round_ish", ["x"], base_opts, :liquid},
        {"round_ish", ["x", 2], base_opts, :liquid},
        {"round_ish", ["x", :bad_opt], base_opts, :liquid},
        {"wrap3", ["mid", "[", "]"], base_opts, :liquid},
        {"join4", ["a", "b", "c", "d"], base_opts, :liquid},
        {"join4", ["a", "b", "c", "d"], [reject: true] ++ base_opts, :liquid},
        {"pack5", [1, 2, 3, 4, 5], base_opts, :liquid},
        {"pack5", [1, 2, 3, 4, 5], base_opts, {:mg, [], :output}},
        # Built-in fallback (not in custom module)
        {"append", ["foo", "bar"], base_opts, :liquid},
        {"append", ["foo", "bar"], base_opts, {:mg, [], :output}},
        {"downcase", ["ABC"], base_opts, :builtin},
        {"exclaim", ["hi"], base_opts, :builtin},
        # Unknown filters
        {"totally_unknown_999", ["val"], base_opts, :liquid},
        {"totally_unknown_999", ["val"], [strict_filters: true] ++ base_opts, :liquid},
        {"totally_unknown_999", ["val"], [strict_filters: true] ++ base_opts, {:mg, [], :output}},
        # MG-only fallback / non-MG filter behavior
        {"escape", ["<b>"], base_opts, {:mg, [], :output}},
        {"escape", ["<b>"], [strict_filters: true] ++ base_opts, {:mg, [], :output}},
        {"escape", ["<b>"], base_opts, :liquid}
      ]

      for {name, args, opts, mode} <- cases do
        expected = StandardFilter.apply(name, args, @loc, opts, mode)
        actual = Compiled.apply_filter(name, args, @loc, opts, mode)
        assert actual === expected, "mismatch for #{name}/#{length(args)} mode=#{inspect(mode)}"

        case args do
          [a1] ->
            assert Compiled.apply1(name, a1, @loc, opts, mode) === expected

          [a1, a2] ->
            assert Compiled.apply2(name, a1, a2, @loc, opts, mode) === expected

          [a1, a2, a3] ->
            assert Compiled.apply3(name, a1, a2, a3, @loc, opts, mode) === expected

          [a1, a2, a3, a4] ->
            assert Compiled.apply4(name, a1, a2, a3, a4, @loc, opts, mode) === expected

          _ ->
            :ok
        end
      end
    end

    test "matches custom ArgumentError, Solid.ArgumentError, and UndefinedFunctionError semantics" do
      base_opts = [custom_filters: SampleFilters, strict_filters: true]

      for {name, args} <- [
            {"upcase", ["abc"]},
            {"solid_boom", ["abc"]},
            {"only_opts_boom", ["abc"]},
            {"broken_call", ["abc"]}
          ],
          opts <- [[custom_filters: SampleFilters], base_opts],
          mode <- [:liquid, {:mg, [], :output}] do
        expected = StandardFilter.apply(name, args, @loc, opts, mode)
        actual = Compiled.apply_filter(name, args, @loc, opts, mode)

        assert actual === expected,
               "mismatch for #{name} opts=#{inspect(opts)} mode=#{inspect(mode)}"
      end
    end

    test "matches custom_opts_retry and :empty fallback semantics in MG mode" do
      opts = [custom_filters: SampleFilters, tag: "OK"]
      mg_mode = {:mg, [], :output}

      for {name, args} <- [
            {"empty_fc", [:empty]},
            {"empty_retry_both", [:empty]},
            {"empty_arith", [:empty]}
          ] do
        expected = StandardFilter.apply(name, args, @loc, opts, mg_mode)
        actual = Compiled.apply_filter(name, args, @loc, opts, mg_mode)
        assert actual === expected, "mismatch for #{name} with :empty in MG mode"
      end

      # In :liquid mode, :empty is not retried as "".
      assert_raise FunctionClauseError, fn ->
        Compiled.apply1("empty_fc", :empty, @loc, opts, :liquid)
      end
    end

    test "does not retry shorter arity when only opts arity is exported" do
      opts = [custom_filters: SampleFilters]

      assert {:error, %Solid.ArgumentError{message: "opts boom", loc: @loc}} =
               Compiled.apply1("only_opts_boom", "x", @loc, opts, :liquid)

      assert {:ok, "x"} = Compiled.apply1("only_opts_boom", "x", @loc, opts, {:mg, [], :output})
    end

    test "matches MG custom-only downstream consumer rule for property filters on structs" do
      opts = [custom_filters: SampleFilters]

      next_filter = %Solid.Filter{
        loc: @loc,
        function: "exclaim",
        positional_arguments: [],
        named_arguments: %{}
      }

      mode = {:mg, [next_filter], :output}
      args = [[%Item{k: 1}], "k"]

      assert Compiled.apply_filter("map", args, @loc, opts, mode) ===
               StandardFilter.apply("map", args, @loc, opts, mode)
    end

    test "never creates dynamic atoms from unknown filter names" do
      unique = "no_atom_filter_#{System.unique_integer([:positive])}_#{:rand.uniform(999_999)}"

      assert {:ok, "v"} = Compiled.apply1(unique, "v", @loc, custom_filters: SampleFilters)

      assert {:error, %Solid.UndefinedFilterError{filter: ^unique, loc: @loc}, "v"} =
               Compiled.apply1(unique, "v", @loc,
                 custom_filters: SampleFilters,
                 strict_filters: true
               )

      assert_raise ArgumentError, fn -> String.to_existing_atom(unique) end
    end

    test "validates :custom option in use Solid.CompiledFilters" do
      assert_raise ArgumentError, fn ->
        Code.compile_string("""
        defmodule BadCompiledNoOpt do
          use Solid.CompiledFilters
        end
        """)
      end

      assert_raise ArgumentError, fn ->
        Code.compile_string("""
        defmodule BadCompiledNil do
          use Solid.CompiledFilters, custom: nil
        end
        """)
      end
    end
  end
end
