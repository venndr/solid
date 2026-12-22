defmodule Solid.MGSyntaxTest do
  use ExUnit.Case, async: true

  defp render(source, data, opts \\ []) do
    page = Solid.parse!(source, opts)
    assert {:ok, result} = Solid.render(page, data, opts)
    assert {:ok, ^result} = Solid.render(%{page | plan: nil}, data, opts)
    IO.chardata_to_string(result)
  end

  test "loop options can touch and reversed can follow either slice parameter" do
    for opts <- [
          "offset: 1 limit: 2 reversed",
          "limit:2reversed offset:1",
          "reversedoffset:1 limit:2",
          "reversedreversed limit: 2 offset: 1",
          "limit:1 limit:2 offset:1 reversed"
        ] do
      source =
        "{% for i in xs #{opts} %}{{ i }}:{{ forloop.index }}/{{ forloop.length }};{% endfor %}"

      assert render(source, %{"xs" => ~w(a b c d)}) == "c:1/2;b:2/2;"
    end
  end

  test "a literal zero limit takes the whole remaining sequence in MG only" do
    source = "{% for i in xs offset: 1 limit: 0 %}{{ i }}{% else %}empty{% endfor %}"
    data = %{"xs" => [1, 2, 3], "zero" => 0}
    assert render(source, data) == "23"
    assert render(source, data, parser: Solid.Parser.Legacy) == "23"
    assert render(source, %{"xs" => []}) == "empty"
    assert render(String.replace(source, "limit: 0", "limit: zero"), data) == "empty"
    assert {:ok, output, []} = Solid.render_with_errors(Solid.parse!(source), data)
    assert IO.iodata_to_binary(output) == "empty"
  end

  test "zero limits keep ranges lazy and nested MG loops hide parentloop" do
    source =
      "{% for i in (1..1000000000000) limit: 0 %}{{ forloop.length }}{% break %}{% endfor %}" <>
        "{% for i in (1..2) %}{% for j in (3..1) offset:1 limit:0 reversed %}" <>
        "|{{ forloop.parentloop.index }}{{ j }}{% endfor %}{% endfor %}"

    assert render(source, %{}) == "1000000000000|1|2|1|2"
  end

  test "numeric dot keys keep their spelling and differ from bracket indices" do
    data = %{"a" => %{"0" => 2, "01" => %{"-1" => "yes"}}, "xs" => ["a"]}

    source =
      "{{ a.0 }}:{{ a.01.-1 }}:{{ xs.0 }}:{{ xs[0] }}:" <>
        "{% for i in (a.0..3) %}{{ i }}{% endfor %}" <>
        "{% case a.0 %}{% when 2 %}!{% endcase %}"

    assert render(source, data) == "2:yes::a:23!"
  end

  test "contains is a name in operand positions and an operator after an operand" do
    data = %{"contains" => "abc", "containsb" => "literal", "b" => "b", "xs" => [2, -2, 1.5]}

    source =
      "{{ contains }}|{{ containsb }}|" <>
        "{% if contains containsb and 'b'containsb %}a{% endif %}" <>
        "{% if xs contains2 and xs contains-2 %}b{% endif %}" <>
        "{% unless contains contains 'z' %}c{% endunless %}" <>
        "{% if xs contains1.5 %}d{% endif %}"

    assert render(source, data) == "abc|literal|abcd"
  end

  test "compact tag names, MG assignment targets and loop sources retain their spelling" do
    data = %{"s" => "M", "01a" => ["A"], "1a" => %{"b" => ["B"]}}

    source =
      "{% assignx? = s %}{% assign 01x = x? %}" <>
        "{% ifx? %}{{ ['01x'] }}{% endif %}{% if'a' %}!{% endif %}" <>
        "{% fori in 01a %}{{ i }}{% endfor %}{% for i in 1a.b %}{{ i }}{% endfor %}"

    assert render(source, data) == "M!AB"
    assert render("{% for i inax %}{{ i }}{% endfor %}", %{"ax" => [1, 2]}) == "12"
    assert render("{% for i in -2c %}{{ i }}{% endfor %}", %{"-2c" => [3]}) == "3"
    path = "{% for i in 1.2.3 %}{{ i }}{% else %}e{% endfor %}"
    assert render(path, %{}) == "e"
    assert render(path, %{"1" => %{"2" => %{"3" => ["x"]}}}) == "x"
    assert {:error, _} = Solid.parse("{% assign 1 x = s %}")
  end

  test "older loop bindings parse and render without evaluating the name as a lookup" do
    for name <- ~w(a.b a[0] a['k'] 'x' 1 -1.5 contains) do
      assert render("{% for #{name} in xs %}x{% endfor %}", %{"xs" => [1, 2]}) == "xx"
    end

    for malformed <- ["empty", "blank", "1", "i in", "i in xs reversedbad", "a. in xs"] do
      assert {:error, %Solid.TemplateError{}} = Solid.parse("{% for #{malformed} %}{% endfor %}")
    end
  end

  test "incomplete comment contents stay hidden and balanced raw blocks retain their boundaries" do
    for body <- ["{{ a", "{% raw %}", "{% unclosed ", "{% raw %}{% endcomment %}{% endraw %}"] do
      assert render("a {% comment %}#{body}{% endcomment -%} b", %{}) == "a b"
    end

    assert {:error, _} = Solid.parse("{% comment %}{{ a")
  end

  test "MG names inside a custom block use the enclosing parser and its tag restrictions" do
    source = "{% frame 'F' %}{% fori in xs limit:1reversed %}{{ i }}{% endfor %}{% endframe %}"
    data = %{"xs" => ["a", "b"]}
    assert render(source, data, parser: Solid.MGParser) == "F[a]"
    tags = Map.delete(Solid.Tag.default_tags(), "for")
    assert {:error, _} = Solid.parse(source, parser: Solid.MGParser, tags: tags)
  end

  defmodule RejectTag do
    @behaviour Solid.Tag

    @impl true
    def parse(_, loc, _), do: {:error, "disabled by host", Map.from_struct(loc)}
  end

  test "an exact tag or a replacement for a built-in takes precedence over compact syntax" do
    source = "{% ifa %}x{% endif %}"

    for name <- ["ifa", "if"] do
      tags = Map.put(Solid.Tag.default_tags(), name, RejectTag)
      assert {:error, _} = Solid.parse(source, tags: tags)
    end
  end

  test "compact syntax keeps the original positions of diagnostics" do
    source = "{% ifa %}{{ a | divided_by: 0 }}{% endif %}"
    page = Solid.parse!(source)
    assert {:error, [%Solid.ArgumentError{} = error], _} = Solid.render(page, %{"a" => 1})
    assert error.loc == %Solid.Parser.Loc{line: 1, column: 17}
  end

  test "the upstream grammar stays strict" do
    for source <- [
          "{{ a.0 }}",
          "{{ contains }}",
          "{% ifa %}x{% endif %}",
          "{% if 'a'containsb %}x{% endif %}",
          "{% for i in xs limit: 1 reversed %}x{% endfor %}",
          "{% for 'i' in xs %}x{% endfor %}",
          "{% assign x? = s %}",
          "{% assign 1x = s %}",
          "{% comment %}{% raw %}{% endcomment %}"
        ] do
      assert {:ok, _} = Solid.parse(source)
      assert {:error, _} = Solid.Parser.parse_tree(source)
      assert {:error, %Solid.TemplateError{}} = Solid.parse(source, mg_syntax: false)
    end
  end
end
