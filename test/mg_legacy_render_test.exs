defmodule Solid.MGLegacyRenderTest do
  use ExUnit.Case, async: true

  alias Solid.UndefinedFilterError

  defmodule Files do
    @behaviour Solid.FileSystem
    @impl true
    def read_template_file(name, files), do: Map.fetch!(files, name)
  end

  defmodule Record do
    defstruct [:title]

    defimpl Solid.Matcher do
      def match(row, ["title"], _opts), do: {:ok, row.title}
      def match(row, [], _opts), do: {:ok, row}
      def match(_, _, _), do: {:error, :not_found}
    end
  end

  defmodule PrintableRecord do
    defstruct [:title]

    defimpl String.Chars do
      def to_string(row), do: "[#{row.title}]"
    end

    defimpl Solid.Matcher do
      def match(row, ["title"], _opts), do: {:ok, row.title}
      def match(row, [], _opts), do: {:ok, row}
      def match(_, _, _), do: {:error, :not_found}
    end
  end

  defmodule RecordFilters do
    def titles(rows, separator, _opts) do
      send(self(), {:titles, rows})
      Enum.map_join(rows, separator, & &1.title)
    end
  end

  defmodule HostMatcher do
    def match(%Record{}, ["apps"], _), do: nil
    def match(map, ["size"], _) when is_map(map), do: {:ok, map_size(map)}
    def match(data, path, opts), do: Solid.Matcher.match(data, path, opts)
  end

  @data %{"a" => "A", "list" => [3, 1, 2]}

  defp render(source, data \\ @data, opts \\ []) do
    page = Solid.parse!(source, opts)
    result = Solid.render(page, data, opts)
    assert result === Solid.render(%{page | plan: nil}, data, opts)

    case result do
      {:ok, body} -> IO.iodata_to_binary(body)
      {:error, errors, body} -> {:error, errors, IO.iodata_to_binary(body)}
    end
  end

  defp liquid(source, data \\ @data, opts \\ []) do
    page = Solid.parse!(source, opts)
    assert {:ok, body, []} = Solid.render_with_errors(page, data, opts)
    assert {:ok, ^body, []} = Solid.render_with_errors(%{page | plan: nil}, data, opts)
    IO.iodata_to_binary(body)
  end

  test "MG read the two sides of a decimal as integers, including signed zero" do
    source = "{{ 0.05 }}:{{ 10.001 }}:{% assign q = -0.5 %}{{ q }}:{{ -00.00 }}:{{ n }}"
    data = %{"n" => -0.05}
    assert render(source, data) == "0.5:10.1:0.5:0.0:-0.05"
    assert liquid(source, data) == "0.05:10.001:-0.5:-0.0:-0.05"
    assert render("{{ 0.05 }}", %{}, mg_syntax: false) == "0.05"
  end

  test "MG accepts signed exponents only after a fractional part" do
    assert render("{{ 1.1e2 }}:{{ 1.1E-2 }}:{{ 01.050e-02 }}:{{ 0.00E+2 }}") ==
             "110.0:0.011:0.015:0.0"

    for source <- ["{{ 1e2 }}", "{{ 1.1e }}", "{{ 1.1e+ }}", "{{ 1.1e-2x }}"] do
      assert {:error, _} = Solid.parse(source)
    end

    assert {:error, _} = Solid.parse("{{ 1.1e2 }}", mg_syntax: false)

    compact = "{% if xs contains1.05E+2 and0.05e-1 == 0.05 -%}y{% else %}n{% endif %}"
    assert render(compact, %{"xs" => [150.0]}) == "n"
    assert render("{% if xs contains1.05E+2-%} y{% endif %}", %{"xs" => [150.0]}) == "y"
  end

  test "literals in filter arguments, comparisons and case keys respect the render mode" do
    source =
      "{{ 0.05 | plus: 0.05 }}:" <>
        "{% if 0.05 == 0.5 %}yes{% else %}no{% endif %}:" <>
        "{% case 0.5 %}{% when 0.5 %}a{% when 0.05 %}b{% endcase %}"

    assert render(source) == "1.0:yes:b"
    assert liquid(source) == "0.1:no:a"
  end

  test "a space is output even when it is the entire branch" do
    source = "{% for x in list %}{{ x }}{% unless forloop.last %} {% endunless %}{% endfor %}"
    assert render(source) == "3 1 2"
    assert liquid(source) == "312"

    for {block, expected} <- [
          {"{% if a %}\n {% endif %}", "\n "},
          {"{% if false %}{% else %} {% endif %}", " "},
          {"{% for x in list %}\t{% endfor %}", "\t\t\t"},
          {"{% for x in missing %}{% else %} {% endfor %}", " "},
          {"{% case a %}{% when 'A' %}  {% endcase %}", "  "},
          {"{% case 1 %}{% when 2 %}{% else %} {% endcase %}", " "}
        ] do
      assert render(block) == expected
      assert liquid(block) == ""
    end
  end

  test "MG keeps the raw body through the start of the closing tag" do
    for {source, expected, upstream} <- [
          {"A{%- raw -%} {{ x }} {%- endraw -%} B", "A{{ x }} B", "A{{ x }}B"},
          {"A {% raw -%} R\t{%- endraw -%}\n B", "A R\tB", "A RB"},
          {"A {% raw %}  {%- endraw %} B", "A    B", "A  B"},
          {"A {% raw -%} R\t{% endraw -%}\n B", "A R\tB", "A R\tB"}
        ] do
      assert render(source) == expected
      assert liquid(source) == upstream
      assert render(source, %{}, mg_syntax: false) == upstream
    end
  end

  test "MG whitespace control stops at vertical tabs and form feeds" do
    for w <- ["\v", "\f"] do
      for {source, mg, upstream} <- [
            {"A \t#{w} {{- a -}} #{w} \t B", "A \t#{w}A#{w} \t B", "AAB"},
            {"{{ a -}}\n#{w} \t {{- a }}", "A#{w}A", "AA"},
            {"{{ a -}}#{w}", "A#{w}", "A"},
            {"#{w}{%- assign z = 1 -%}#{w}", w <> w, ""},
            {"{% if a -%}#{w}{%- endif %}", w, ""},
            {"{% if false -%}#{w}{%- else -%}#{w}x{%- endif %}", w <> "x", "x"},
            {"{% capture x -%}#{w}{%- endcapture %}[{{ x }}]", "[#{w}]", "[]"},
            {"{% raw -%}#{w} abc #{w}{%- endraw -%} #{w} B", "#{w} abc #{w}#{w} B", "abcB"},
            {"{% comment -%}#{w}c{%- endcomment %} #{w}", " #{w}", " #{w}"},
            {"{{ a }}#{w} {{ a }}", "A#{w} A", "A#{w} A"}
          ] do
        assert render(source) == mg
        assert liquid(source) == upstream
        assert render(source, @data, mg_syntax: false) == upstream
      end
    end
  end

  test "the first completed row remains in the loop scope and is visible to includes" do
    body = "{% for x in list %}{{ x }}{% endfor %}"
    after_loop = "{% if forloop %}{{ forloop.index }}:{{ forloop.length }}{% endif %}"
    opts = [file_system: {Files, %{"row" => after_loop}}]
    assert render(body <> after_loop <> "{% include 'row' %}", @data, opts) == "3121:31:3"
    assert render(body <> "{{size}}", @data, matcher_module: HostMatcher) == "3121"
    assert liquid(body <> after_loop) == "312"

    next = "{% for y in (1..2) %}.{% endfor %}"
    assert render(body <> next <> after_loop) == "312..1:3"
    assert render("{% for x in missing %}{% endfor %}" <> after_loop) == ""
  end

  test "an interrupted row replaces the previous loop metadata" do
    for {body, expected} <- [
          {"{% break %}", "1"},
          {"x{% continue %}", "xxx3"},
          {"{% if forloop.index == 2 %}{% break %}{% endif %}", "2"},
          {"{% if forloop.index == 2 %}{% continue %}{% endif %}", "2"}
        ] do
      source = "{% for x in list %}" <> body <> "{% endfor %}{{ forloop.index }}"
      assert render(source) == expected
    end
  end

  test "only Liquid exposes the outer loop, MG keeps the original seven keys" do
    source =
      "{% for x in (1..2) %}{% for y in (1..2) %}" <>
        "{{ forloop.parentloop.index }}{{ forloop.index }}{% endfor %}" <>
        ":{{ forloop.index }};{% endfor %}"

    assert render(source) == "12:1;12:2;"
    assert liquid(source) == "1112:1;2122:2;"

    fields = render("{% for x in (1..1) %}{{ forloop }}{% endfor %}")

    assert fields ==
             inspect(%{
               "index" => 1,
               "index0" => 0,
               "rindex" => 1,
               "rindex0" => 0,
               "first" => true,
               "last" => true,
               "length" => 1
             })
  end

  test "a named cycle keeps its original values even as the group length changes" do
    source = ~s({% cycle "g": "a", "b" %}{% cycle "g": "c", "d" %})
    assert render(source) == "ab"
    assert render(source <> ~s({% cycle "g": "e" %})) == "aba"
    assert liquid(source) == "ad"
  end

  test "MG keeps only the last branch for each literal when key" do
    source =
      ~s({% case a %}{% when 'A' %}one{% when 'B' %}x{% when "A" %}two{% else %}e{% endcase %})

    assert render(source) == "two"
    assert render(source, %{"a" => "B"}) == "x"
    assert render(source, %{"a" => "C"}) == "e"
    assert liquid(source) == "onetwo"

    empty =
      "{% case a %}{% when 'A' %}{% assign x = 'leaked' %}{% when 'A' %}{% else %}e{% endcase %}"

    assert render(empty <> "{{ x }}") == ""
    assert liquid(empty <> "{{ x }}") == "leaked"
  end

  test "MG uses exact numeric keys, even when two numbers compare equal in Liquid" do
    source =
      "{% case a %}{% when 1 %}i{% when 1.0 %}f{% when 01 %}I{% when '1' %}s{% endcase %}"

    assert render(source, %{"a" => 1}) == "I"
    assert render(source, %{"a" => 1.0}) == "f"
    assert render(source, %{"a" => "1"}) == "s"
    assert liquid(source, %{"a" => 1}) == "ifI"
  end

  test "a case with newer when syntax retains all matches and lookup errors" do
    for alternatives <- ["'A', 'A'", "'A' or 'A'", "a, 'A'"] do
      source = "{% case a %}{% when #{alternatives} %}x{% when 'A' %}y{% endcase %}"
      assert render(source) == "xxy"
      assert liquid(source) == "xxy"
    end

    source = "{% case a %}{% when 'A' %}x{% when missing %}m{% when 'A' %}y{% endcase %}"

    assert {:error, [%Solid.UndefinedVariableError{}], "xy"} =
             render(source, @data, strict_variables: true)
  end

  test "compact tag names and branch delimiters work in their respective blocks" do
    opts = [file_system: {Files, %{"q" => "Q"}}]
    data = Map.put(@data, "tpl", "q")

    for {block, expected} <- [
          {"{% render'q' %}{% rendertpl %}", "QQ"},
          {"{% echo'x' %}{% echoa %}", "xA"},
          {"{% capturez %}Z{% endcapture %}{{ z }}", "Z"},
          {~s({% cycle"a","b" %}{% cycle"g":"c","d" %}), "ac"},
          {"{% case'x' %}{% when'x' %}y{% endcase %}", "y"},
          {"{% casea %}{% when'A' %}y{% endcase %}", "y"},
          {"{% if false %}{% elsif'x' %}y{% endif %}", "y"},
          {"{% if false %}{% elsifa %}y{% endif %}", "y"},
          {"{% incrementc %}{% decrementc %}", "01"},
          {"{% if a anda %}y{% endif %}", "y"},
          {"{% if a != 'A' orundef %}y{% else %}n{% endif %}", "n"},
          {"{% if 2.5 and2.5-%} y{% endif %}", "y"}
        ] do
      assert render(block, data, opts) == expected
      assert {:error, _} = Solid.parse(block, mg_syntax: false)
    end
  end

  test "compact forms respect disabled tags and do not split operand names" do
    for {keyword, source} <- [
          {"render", "{% render'q' %}"},
          {"echo", "{% echoa %}"},
          {"cycle", ~s({% cycle"x" %})}
        ] do
      tags = Map.delete(Solid.Tag.default_tags(), keyword)
      assert {:error, _} = Solid.parse(source, tags: tags)
    end

    assert render("{% if order and android %}Y{% endif %}", %{"order" => 1, "android" => 2}) ==
             "Y"
  end

  test "an adjacent dash belongs to an MG field but a filter or quoted name can trim" do
    assert render("{{ a-}}  x{{-a-}}") == "  x"
    assert render("{{ a-}}", %{"a-" => "named"}) == "named"
    assert render("{% if obj.and2-%}yes{% endif %}", %{"obj" => %{"and2-" => true}}) == "yes"
    assert render("{% if a-%}y{% else %}n{% endif %}{% assign q = a-%}{{ q }}") == "n"
    assert render("{% increment size-%}") == "0"
    assert render("{{ list | size-}}  x{{ a -}}  x") == "3xAx"
    assert render("{% include 'q'-%} x", @data, file_system: {Files, %{"q" => "Q"}}) == "Qx"
    assert liquid("{{ a-}}  x", @data, mg_syntax: false) == "Ax"
  end

  test "echo inserts bytes and iodata, keeping text in Liquid blocks" do
    source = "{% echo 3 %}{% echo list %}{% echo 255 %}{% echo list | size %}"
    assert render(source) == <<3, 3, 1, 2, 255, 3>>
    assert liquid(source) == "33122553"
    assert render("{% echo 256 %}|{% echo 2.5 %}|{% liquid\n echo 3\n%}") == "256|2.5|3"
    assert render("{% echo list %}", %{"list" => ["a", [0, "b"]]}) == <<"a", 0, "b">>
  end

  test "assign keeps sorted maps and structs as values without a printing error" do
    source = "{% assign q = rows | sort %}{% for row in q %}{{ row.title }}{% endfor %}"

    for rows <- [
          [%{"title" => "B"}, %{"title" => "A"}],
          [%Record{title: "B"}, %Record{title: "A"}]
        ] do
      assert render(source, %{"rows" => rows}) == "AB"
      assert render(source, %{"rows" => rows}, strict_filters: true) == "AB"
    end
  end

  test "failed text conversions keep the collection available to the following filter" do
    source = "{{ rows | upcase | append: '!' | size }}"

    for rows <- [[%{"title" => "B"}, %{"title" => "A"}], [%Record{}, %Record{}]] do
      data = %{"rows" => rows}
      assert render(source, data) == "2"

      assert {:error,
              [%UndefinedFilterError{filter: "upcase"}, %UndefinedFilterError{filter: "append"}],
              "2"} =
               render(source, data, strict_filters: true)

      assert {:error, [%UndefinedFilterError{filter: "downcase"}], "2"} =
               render("{% assign q = rows | downcase | default: 'x' %}{{ q | size }}", data,
                 strict_filters: true
               )
    end

    for property <- ["where: 'title', 'X'", "map: 'title'"] do
      assert {:error, [%UndefinedFilterError{}], "1"} =
               render(
                 "{% assign q = rows | " <> property <> " %}{{ q | size }}",
                 %{"rows" => [%Record{}]},
                 strict_filters: true
               )
    end
  end

  test "an isolated render seeds counters from its arguments" do
    opts = [file_system: {Files, %{"inc" => "{% increment a %}{{ a }}"}}]
    source = "{% render 'inc', a: 2 %}:{{ a }}"
    assert render(source, @data, opts) == "23:A"
    assert liquid(source, @data, opts) == "02:A"
  end

  test "failed MG property filters leave the original list available to later filters" do
    data = %{"rows" => [%Record{title: "A"}, %Record{title: "B"}]}
    source = "{% assign q = rows | where: 'title', 'A' | escape_once %}{{ q | size }}"

    assert render(source, data) == "2"

    assert {:error,
            [
              %UndefinedFilterError{filter: "where"},
              %UndefinedFilterError{filter: "escape_once"}
            ], "2"} = render(source, data, strict_filters: true)

    assert {:error, [%UndefinedFilterError{filter: "map"}], "2"} =
             render("{{ rows | map: 'title' | size }}", data, strict_filters: true)

    assert render("{{ rows | map: 'title' | join: ',' }}", data, strict_filters: true) == "A,B"
  end

  test "MG keeps printable structs on a failed property access" do
    rows = [%PrintableRecord{title: "A"}, %PrintableRecord{title: "B"}]
    source = "{{ rows | where: 'title', 'A' | join: '-' }}"

    assert {:error, [%UndefinedFilterError{filter: "where"}], "[A]-[B]"} =
             render(source, %{"rows" => rows}, strict_filters: true)

    assert liquid(source, %{"rows" => rows}) == "[A]"
  end

  test "an application filter can consume the original struct list once" do
    rows = [%Record{title: "A"}, %Record{title: "B"}]
    page = Solid.parse!("{{ rows | where: 'title', 'A' | titles: '-' }}")
    opts = [strict_filters: true, custom_filters: RecordFilters]

    assert {:error, [%UndefinedFilterError{filter: "where"}], result} =
             Solid.render(page, %{"rows" => rows}, opts)

    assert IO.iodata_to_binary(result) == "A-B"
    assert_received {:titles, ^rows}
    refute_received {:titles, _}
  end

  test "a chain that formerly raised on final output keeps the Liquid fallback" do
    data = %{"rows" => [%{"k" => "x"}]}
    assert render("{{ rows | abs | append: 'k' }}", data, strict_filters: true) == "0k"
  end

  test "old plans recompile static continue and filter instructions from the stored tree" do
    source =
      "{% for x in list %}{% continue %}{% endfor %}" <>
        "{{ forloop.index }}{{ a | downcase | slice: 0, 1 }}"

    page = Solid.parse!(source)
    stale = %{page | plan_version: 1, plan: ["outdated"]}
    assert IO.iodata_to_binary(Solid.render!(stale, @data)) == "3a"
    assert Solid.render_with_errors(stale, @data) == Solid.render_with_errors(page, @data)
  end

  test "a host matcher can return nil for a missing counter" do
    assert render("{% increment apps %}{{ apps }}", %Record{}, matcher_module: HostMatcher) == "0"
  end
end
