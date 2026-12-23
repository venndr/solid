defmodule Solid.MGRenderingTest do
  use ExUnit.Case, async: true

  alias Solid.UndefinedFilterError

  defmodule Filters do
    def escape(input), do: Solid.Filter.escape(input)
    def default(nil, replacement), do: replacement
    def default(value, _), do: value

    def broken(_, opts) do
      send(self(), opts[:marker])
      raise ArgumentError, "private filter detail"
    end
  end

  defmodule Files do
    @behaviour Solid.FileSystem

    @impl true
    def read_template_file(name, files), do: {:ok, Map.fetch!(files, name)}
  end

  defmodule DelegatingMatcher do
    def match(data, [key | keys], opts) do
      :request = Keyword.fetch!(opts, :marker)

      case Map.fetch(data, key) do
        {:ok, value} -> Solid.Matcher.match(value, keys, opts)
        :error -> {:error, :not_found}
      end
    end
  end

  # Exercise the compiled and ordinary paths with exactly the same arguments.
  defp render(source, data, opts \\ []) do
    page = Solid.parse!(source, opts)
    result = Solid.render(page, data, opts)
    assert result === Solid.render(%{page | plan: nil}, data, opts)

    case result do
      {:ok, text} -> IO.iodata_to_binary(text)
      {:error, errors, text} -> {:error, errors, IO.iodata_to_binary(text)}
    end
  end

  test "failed and unknown filters retain the input, continue the chain and report errors in order" do
    source = """
    {%- assign x = 5 | escape | plus: 1 -%}
    {{ x }}|{{ 5 | url_encode }}|{% echo 'hello' | unknown | upcase %}|{{ 'abc' | sort: 'n' }}
    """

    assert render(source, %{}) == "6|5|HELLO|abc\n"

    errors =
      for name <- ~w(escape url_encode unknown sort), do: %UndefinedFilterError{filter: name}

    assert render(source, %{}, strict_filters: true) == {:error, errors, "6|5|HELLO|abc\n"}

    exception =
      assert_raise Solid.RenderError, fn ->
        Solid.render!(Solid.parse!(source), %{}, strict_filters: true)
      end

    assert exception.errors == errors
    assert IO.iodata_to_binary(exception.result) == "6|5|HELLO|abc\n"
  end

  test "a plan finds every built-in filter and arity that the tree finds by name" do
    data = %{"text" => "b a", "rows" => [%{"k" => 2}, %{"k" => 1}]}

    for {name, _} <- Solid.Filter.__info__(:functions),
        name not in [:__struct__, :apply],
        input <- ~w(text rows 5 missing),
        arguments <- ["", ": 'k'", ": 'k', 1", ": 1, 2, 3"],
        opts <- [[], [strict_filters: true]] do
      # The helper compares both
      render("{{ #{input} | #{name}#{arguments} }}", data, opts)
    end
  end

  test "a raising application filter cannot put its exception message on a page" do
    page = Solid.parse!("{{ 'hello' | broken | upcase }}|{{ 5 | escape }}")
    opts = [custom_filters: Filters, strict_filters: true, marker: :called]
    assert {:error, errors, body} = Solid.render(page, %{}, opts)
    assert IO.iodata_to_binary(body) == "HELLO|5"

    assert errors == [
             %UndefinedFilterError{filter: "broken"},
             %UndefinedFilterError{filter: "escape"}
           ]

    assert_received :called
    refute_received :called

    assert {:ok, diagnostics, [%Solid.ArgumentError{}, %Solid.ArgumentError{}]} =
             Solid.render_with_errors(page, %{}, opts)

    assert IO.iodata_to_binary(diagnostics) =~ "Liquid error (line 1): private filter detail"
  end

  test "a successful numeric filter preserves earlier errors in output, assignment and echo" do
    source =
      "x{{ v | divided_by: 0 | plus: 1 | times: 3 }}" <>
        "{% assign x = v | divided_by: 0 | plus: 1 %}{{ x }}" <>
        "{% echo v | divided_by: 0 | plus: 1 | modulo: 0 | plus: 9 %}"

    assert {:error, errors, <<"x186", 15>>} = render(source, %{"v" => 5})
    assert Enum.map(errors, & &1.message) == List.duplicate("divided by 0", 4)

    assert Enum.map(errors, & &1.loc.column) ==
             for({pos, _} <- :binary.matches(source, ["divided_by", "modulo"]), do: pos + 1)
  end

  test "a tuple passed through a filter is still a value for the next filter" do
    assert render("{{ pair | default: 'F' | first }}", %{"pair" => {"a", "b"}}) == ""
  end

  test "include for reuses text but renders each field in the current mode" do
    files = %{"row" => "[{{ item.k }}={{ item.v }}]"}
    data = %{"rows" => [%{"k" => "x", "v" => 2}, %{"k" => false, "v" => "abc"}, %{}]}
    fields = [{"x", "2"}, {"false", "abc"}, {"", ""}]
    mg = for {k, v} <- fields, do: [["["], k, ["="], v, ["]"]]
    liquid = for {k, v} <- fields, do: ["[", k, "=", v, "]"]

    for partials <- [files, Solid.FileSystem.prepare(files)] do
      opts = [file_system: {Files, partials}]
      page = Solid.parse!("{% include 'row' for rows as item %}", opts)
      assert {:ok, [^mg]} = Solid.render(page, data, opts)
      assert {:ok, [^liquid], []} = Solid.render_with_errors(page, data, opts)
    end
  end

  test "local clock fields follow the sampled second, even across a clock change" do
    for format <- ~w(%Y %m %d %H %M %S),
        second <- [0, 1_710_053_999, 1_710_054_000, 1_710_054_000, 1_710_053_999, 0] do
      local = :calendar.system_time_to_local_time(second, :second) |> NaiveDateTime.from_erl!()
      assert Solid.DateFormat.local_field(format, second) == Calendar.strftime(local, format)
    end
  end

  test "MG orders all text above numbers without coercing it or reporting errors" do
    source =
      for op <- ~w(> >= < <= == !=), into: "" do
        "{% if text #{op} n %}text #{op} n;{% endif %}" <>
          "{% if n #{op} text %}n #{op} text;{% endif %}"
      end

    for text <- ["5", "", "-123", "hello"], n <- [3, 5, 1000, -2.5, Decimal.new(5)] do
      assert render(source, %{"text" => text, "n" => n}) ==
               "text > n;text >= n;n < text;n <= text;text != n;n != text;"
    end
  end

  test "MG ordering applies in branches, compound conditions and unless" do
    source = """
    {% if n > '3' %}a{% else %}b{% endif %}
    {% if '3' < n %}a{% elsif n < '3' %}b{% else %}c{% endif %}
    {% unless n >= '3' %}yes{% endunless %}
    {% if n <= '3' and '5' >= 5 and '5' > 3 and 3 < '5' %}yes{% endif %}
    """

    for opts <- [[], [strict_filters: true, strict_variables: true]] do
      assert render(source, %{"n" => 5}, opts) == "b\nb\nyes\nyes\n"
    end

    page = Solid.parse!("{% if 5 > '3' %}a{% else %}b{% endif %}")
    assert {:ok, body, [%Solid.ArgumentError{}]} = Solid.render_with_errors(page, %{})
    assert IO.iodata_to_binary(body) =~ "Liquid error"
  end

  test "MG loops count down for literal and dynamic integer bounds" do
    for range <- ["(5..1)", "(n..1)", "(n..last)", "items"] do
      source = "{% for i in #{range} %}{{ i }}{% else %}empty{% endfor %}"
      data = %{"n" => 5, "last" => 1, "items" => 5..1//-1}
      assert render(source, data) == "54321"
      assert {:ok, body, []} = Solid.render_with_errors(Solid.parse!(source), data)
      assert IO.iodata_to_binary(body) == "empty"
    end

    source = "{% for i in (n..last) %}{{ i }}{% else %}empty{% endfor %}"
    assert render(source, %{"n" => 2, "last" => 2}) == "2"
    assert render(source, %{"n" => 2, "last" => -1}) == "210-1"
    assert render(source, %{"n" => 5, "last" => 1}, parser: Solid.Parser.Legacy) == "54321"
    assert render(source, %{"n" => 5}) == "empty"
    assert render(source, %{"n" => 5, "last" => "1"}) == "empty"
    assert render("{{ (5..1) | join: '-' }}", %{}) == ""
  end

  test "descending range slices stay lazy and respect offsets, reversal and loop metadata" do
    source =
      "{% for i in (5..1) reversed offset: 1 limit: 2 %}{{ i }}{% endfor %}|" <>
        "{% for i in (5..1) offset: continue %}{{ i }}{% endfor %}|" <>
        "{% for i in (5..1) offset: 5 %}{{ i }}{% else %}empty{% endfor %}"

    assert render(source, %{}) == "34|21|empty"

    source =
      "{% for i in (1000000000000..1) %}{{ i }}:{{ forloop.length }}" <>
        "{% break %}{% endfor %}"

    assert render(source, %{}) == "1000000000000:1000000000000"

    source = "{% for i in items reversed %}{{ i }}{% endfor %}"
    assert render(source, %{"items" => 6..1//-2}) == "246"
  end

  test "descending inner loops hide the outer forloop and restore it afterwards" do
    source =
      "{% for i in (2..1) %}{% for j in (3..2) %}" <>
        "{{ forloop.parentloop.index }}{{ j }}{% endfor %}:{{ forloop.index }};{% endfor %}"

    assert render(source, %{}) == "32:1;32:2;"
  end

  test "missing bracket references name the key, while bound values including nil win" do
    data = %{"dict" => %{"key" => "legacy", "a" => "A", nil => "nil"}}
    source = "{{ dict[key] }}:{{ dict[key] | upcase }}"
    assert render(source, data, strict_variables: true) == "legacy:LEGACY"
    assert render(source, data) == "legacy:LEGACY"
    assert render(source, Map.put(data, "key", "a")) == "A:A"
    assert render(source, Map.put(data, "key", nil)) == "nil:NIL"

    assert render(
             "{% for key in keys %}{{ dict[key] }}{% endfor %}",
             Map.put(data, "keys", [nil, "a"])
           ) == "nilA"
  end

  test "MG keeps real map keys and the newer list properties without inventing string fields" do
    data = %{
      "title" => "yes",
      "object" => %{"first" => "key"},
      "rows" => [%{"value" => "one"}, %{"value" => "two"}]
    }

    source =
      "{{ title.first }}|{{ title.last }}|{{ title.size }}|{{ object.first }}|{{ rows.first.value }}|{{ rows.last.value }}"

    assert render(source, data) == "||3|key|one|two"

    assert render(source, data, matcher_module: DelegatingMatcher, marker: :request) ==
             "||3|key|one|two"

    assert render("{{ object.first }}", %{"object" => %{"k" => "v"}}) == ""
    assert {:ok, body, []} = Solid.render_with_errors(Solid.parse!(source), data)
    assert IO.iodata_to_binary(body) == "y|s|3|key|one|two"
  end

  test "MG keeps split boundaries and passes out-of-range slice results to custom filters as nil" do
    source =
      "{{ 'x=' | split: '=' | size }}|{{ 'ab' | split: '' | join: '-' }}|{{ 'abc' | slice: 999 | default: 'F' }}"

    assert render(source, %{}) == "2|-a-b-|F"
    assert render(source, %{}, custom_filters: Filters, strict_filters: true) == "2|-a-b-|F"
  end

  test "MG text, numeric, date and collection filters keep their original result types" do
    data = %{
      "bytes" => [65, 98],
      "words" => ["a", "B"],
      "items" => [%{"k" => false}, %{"k" => 1}, %{}]
    }

    for {source, expected} <- [
          {"{{ 'abc' | first }}:{{ 'abc' | last }}:{{ 'abc' | plus: 1 }}", "::"},
          {"{{ 'x' | at_least: 3 }}:{{ 'x' | at_most: 3 }}", "x:3"},
          {"{{ 'hello' | truncate: 'x' }}|{{ 'hello' | truncatewords: 1 }}", "hello|"},
          {"{{ '2026-03-04' | date: '%d %b' }}|{{ '12.50' | date: '%Y' }}", "2026-03-04|12.50"},
          {"{{ 0 | date: '%Y' }}|{{ 2.5 | date: '%Y' }}", "1970|"},
          {"{{ bytes | upcase }}:{{ bytes | append: 'x' }}:{{ words | downcase }}", "AB:Abx:ab"},
          {"{{ bytes | strip_html }}|{{ bytes | where: 'k' }}", "Ab|"},
          {"{{ items | first }}", ~S(%{"k" => false})},
          {"{{ empty | upcase }}|{{ blank | plus: 1 }}", "EMPTY|1"}
        ] do
      assert render(source, data) == expected
      assert render(source, data, strict_filters: true) == expected
    end

    assert render("{{ items | where: 'k' | size }}", data, custom_filters: Filters) == "2"

    assert render("{{ bytes | sum }}", data, strict_filters: true) ==
             {:error, [%UndefinedFilterError{filter: "sum"}], "6598"}
  end

  test "keep Liquid support for formerly unrenderable inputs and syntax" do
    data = %{"items" => [%{"k" => 2}, %{"k" => 1}]}
    assert render("{{ items | sort: 'k' }}", data) == ~S({"k"=>1}{"k"=>2})
    assert render("{{ 'abc' | abs }}:{{ nil | default: 'F', allow_false: true }}", %{}) == "0:F"
    assert render("{% case 2 %}{% when 1 or 2 %}B{% endcase %}", %{}) == "B"

    assert {:error, [%Solid.ArgumentError{}], "ABC"} =
             render("{{ 'abc' | slice: 'bad' | upcase }}", %{})

    assert {:error, [%Solid.ArgumentError{}], "0"} =
             render("{{ 0 | date: '%1001Y' }}", %{})
  end

  test "a literal fallback preserves strict errors from the filter's arguments" do
    opts = [strict_filters: true, strict_variables: true]

    assert render("{{ blank | size }}|{{ empty | default: 'F', allow_false: true }}", %{}, opts) ==
             "0|F"

    assert render("{{ blank | join: missing }}", %{}, opts) ==
             {:error, [%Solid.UndefinedVariableError{variable: ["missing"]}], ""}

    assert render("{{ blank | plus: 1 }}", %{}, opts) ==
             {:error, [%Solid.UndefinedVariableError{variable: ["blank"]}], "1"}
  end

  test "cached templates and prepared files re-evaluate literals folded by v0.21.0" do
    source = "{{ empty }}|{% if blank %}yes{% else %}no{% endif %}"
    page = Solid.parse!(source)
    old_plan = [{:out, ""}, "|", {:block, ["yes"]}]
    old = page |> Map.delete(:plan_version) |> Map.put(:plan, old_plan)

    for data <- [%{}, %{"blank" => true}] do
      assert Solid.render(old, data) == Solid.render(page, data)
      assert Solid.render_with_errors(old, data) == Solid.render_with_errors(page, data)
    end

    file = Solid.FileSystem.prepare(%{"row" => source})["row"]
    stale = %{file | parsed: {:ok, old}, result: {:ok, {:inline, old_plan}}}
    opts = [file_system: {Files, %{"row" => stale}}]
    assert render("{% include 'row' %}", %{}, opts) == "empty|no"
  end

  test "map output follows the syntax that produced it without losing typed field access" do
    data = %{"rows" => [%{"k" => "x"}], "object" => %{"k" => "x"}}
    old = ~S(%{"k" => "x"})
    liquid = ~S({"k"=>"x"})

    assert render("{{ rows | first }}|{{ rows.first }}", data) == old <> "|" <> liquid

    assert render("{% echo rows.first %}|{{ rows[last] }}|{{ rows[size] }}", data) ==
             liquid <> "||1"

    assert render("{{ object | default: 'F', allow_false: true }}", data) == liquid

    source = "{% assign x = object | default: 'F', allow_false: true %}{{ x }}|{{ x.k }}"
    assert render(source, data) == liquid <> "|x"

    assert {:error, errors, ""} = render("{{ rows[missing] }}", data, strict_variables: true)
    assert Enum.map(errors, & &1.variable) == [["missing"], ["rows", nil]]
  end

  test "a collection can pass through a failed filter without being converted to text" do
    data = %{"rows" => [%{}]}
    strict = [strict_filters: true]
    assert render("{{ rows | split: '' | join: '-' }}", data, strict) == "[-{-}-]"

    assert render("{{ rows | split: '=' | size }}", data, strict) ==
             {:error, [%UndefinedFilterError{filter: "split"}], "1"}

    assert render("{% if rows | escape %}yes{% endif %}", data, strict) ==
             {:error, [%UndefinedFilterError{filter: "escape"}], "yes"}

    assert render("{{ rows | compact }}", %{"rows" => [["A", nil], ["B"]]}, strict) == "AB"
  end

  test "include aliases and filter errors work in raw and prepared partials" do
    files = %{
      "child" => "[{{ item }}|{{ product }}]{{ n | escape }}",
      "row" => "{{ 'abc' | slice: 'bad' }}"
    }

    data = %{"n" => 5, "product" => "P"}

    for files <- [files, Solid.FileSystem.prepare(files)] do
      opts = [file_system: {Files, files}]

      assert {:error, [%Solid.ArgumentError{loc: %{line: 1}}], "abc"} =
               render("{% include 'row' %}", data, opts)

      for alias <- ["as item", "asitem"] do
        source = "{% include 'child' with product #{alias} %}"
        assert render(source, data, opts) == "[P|P]5"

        assert render(source, data, [strict_filters: true] ++ opts) ==
                 {:error, [%UndefinedFilterError{filter: "escape"}], "[P|P]5"}
      end
    end

    source = "{% include 'child' with product asitem %}"
    assert {:error, _} = Solid.Parser.parse_tree(source)
    assert {:error, _} = Solid.parse(source, parser: Solid.MGRestrictedParser)
    assert {:ok, _, "", _, _, _} = Solid.Parser.parse(source)
  end

  test "replace_last, strip_newlines and newline_to_br preserve edge semantics" do
    assert Solid.Filter.replace_last("aaaaa", "aa", "b") == "aaab"
    assert Solid.Filter.replace_last("abc", "", "#") == "ab#c"
    assert Solid.Filter.replace_last("", "", "#") == ""
    assert Solid.Filter.replace_last("e\u0301", "\u0301", "x") == "e\u0301"
    assert Solid.Filter.replace_last("a\r\nb", "\n", "x") == "a\r\nb"
    assert Solid.Filter.replace_last("caféé", "é", "!") == "café!"
    assert Solid.Filter.replace_last("a" <> <<255>> <> "a", "a", "b") == "a" <> <<255>> <> "b"

    long_needle = String.duplicate("a", 20)

    assert Solid.Filter.replace_last(String.duplicate("a", 40), long_needle, "b") ==
             String.duplicate("a", 20) <> "b"

    assert Solid.Filter.strip_newlines("plain") === "plain"
    assert Solid.Filter.strip_newlines("a\nb\rc") == "ab\rc"
    assert Solid.Filter.strip_newlines("a\r\nb\nc") == "abc"
    assert Solid.Filter.newline_to_br("plain") === "plain"
    assert Solid.Filter.newline_to_br("a\nb\nc") == "a<br />\nb<br />\nc"
    assert Solid.Filter.newline_to_br("a\r\nb\nc") == "a<br />\r\nb<br />\nc"
  end

  test "MGFilter optional-arity shortcuts match probe semantics and preserve quirks" do
    assert Solid.MGFilter.run(:round, [1.2], [], :output) == {:ok, 1}
    assert Solid.MGFilter.run(:round, ["1.2"], [], :output) == :error
    assert Solid.MGFilter.run(:slice, ["abcd", 1], [], :output) == :fallback

    assert Solid.MGFilter.run(:slice, ["abcd", 1], [custom_filters: Filters], :output) ==
             {:ok, "b"}

    assert Solid.MGFilter.run(:replace, ["abc", "a"], [], :output) == :fallback
    assert Solid.MGFilter.run(:replace, ["abc", "z"], [], :output) == :fallback

    assert Solid.MGFilter.run(:replace, ["abc", "a"], [custom_filters: Filters], :output) ==
             {:ok, "bc"}

    assert Solid.MGFilter.run(:replace_first, ["aba", "a"], [], :output) == :fallback

    assert Solid.MGFilter.run(:replace_first, ["aba", "a"], [custom_filters: Filters], :output) ==
             {:ok, "ba"}

    assert Solid.MGFilter.run(:truncate, ["hello world", 5], [], :output) == :fallback
    assert Solid.MGFilter.run(:truncate, ["hi", 5], [], :output) == {:ok, "hi"}
    assert Solid.MGFilter.run(:truncate, ["hi", "x"], [], :output) == {:ok, "hi"}
    assert Solid.MGFilter.run(:truncate, [123, 5], [], :output) == :fallback
    assert Solid.MGFilter.run(:truncatewords, [nil, 2], [], :output) == {:ok, ""}
    assert Solid.MGFilter.run(:truncatewords, [123, 2], [], :output) == :fallback

    assert Solid.MGFilter.run(:truncatewords, ["hello world", 1], [], :output) ==
             {:ok, "hello..."}

    assert Solid.MGFilter.run(:truncatewords, ["hello world", 1.5], [], :output) == :fallback
    assert Solid.MGFilter.run(:truncatewords, ["hello", 5], [], :output) == {:ok, nil}
    assert Solid.MGFilter.run(:where, [[%{"a" => 1}], "a"], [], :output) == {:ok, []}
    assert Solid.MGFilter.run(:join, [["a", "b"]], [], :output) == :fallback
  end

  test "sequential MG loops, ranges, floats and echo raw bytes match both execution paths" do
    source =
      "{% for x in a %}{{ x }}{% endfor %}|{% for y in b %}{{ y }}{% endfor %}|" <>
        "{% for i in (1..3) %}{{ i }}{% endfor %}|{% echo byte %}|{{ big }}|{{ flag }}|{{ nil_v }}|{{ neg }}"

    data = %{
      "a" => [1, 2],
      "b" => [3, 4],
      "byte" => 65,
      "big" => 1.0e15,
      "flag" => true,
      "nil_v" => nil,
      "neg" => false
    }

    assert render(source, data) == "12|34|123|A|1.0e15|true||false"

    page = Solid.parse!(source)
    assert {:ok, liquid, []} = Solid.render_with_errors(page, data)
    assert IO.iodata_to_binary(liquid) == "12|34|123|65|1.0e+15|true||false"

    assert {:ok, "1.0e15", _} =
             Solid.Argument.render(
               %Solid.Literal{value: 1.0e15, loc: nil},
               %Solid.Context{render_mode: :mg},
               []
             )

    assert {:ok, "1.0e+15", _} =
             Solid.Argument.render(
               %Solid.Literal{value: 1.0e15, loc: nil},
               %Solid.Context{render_mode: :liquid},
               []
             )

    assert {:ok, "HI"} = Solid.StandardFilter.apply("upcase", ["hi"], nil, custom_filters: nil)
    assert Solid.StandardFilter.abs(-7) == 7
    assert Solid.StandardFilter.abs("-7.5") == 7.5
    assert Solid.StandardFilter.at_least(2, 5) == 5
    assert Solid.StandardFilter.at_most(2, 5) == 2
    assert Solid.StandardFilter.sum([1, 2, 3]) == 6
    assert Solid.StandardFilter.sum(["1.0", "2"]) == 3.0
  end
end
