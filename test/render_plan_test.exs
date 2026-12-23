defmodule Solid.MGRenderPlanTest do
  use ExUnit.Case, async: true
  import Solid.Sigil

  defmodule Filters do
    def upcase(value, opts), do: "#{opts[:request]}/#{value}"
    def upcase(_), do: raise("the arity with options takes precedence")
    def append(_, _, _), do: raise(ArgumentError)
    def append(value, suffix), do: "#{value}--#{suffix}"
  end

  defmodule Matcher do
    def match(_, ["request"], opts), do: {:ok, opts[:request]}
    def match(map, keys, opts), do: Solid.Matcher.match(map, keys, opts)
  end

  test "old cached templates and sigils keep the public tree and exact iolist" do
    template = ~LIQUID"A{{ x | upcase | append: '!' }}B"
    data = %{"x" => "hi"}

    old_template =
      template |> Map.delete(:plan) |> :erlang.term_to_binary() |> :erlang.binary_to_term()

    assert {:ok, [["A"], "HI!", ["B"]]} = Solid.render(old_template, data)
    assert Solid.render(template, data) === Solid.render(old_template, data)

    # Until v0.21.7 every template held a copy of the default tags
    old_template = %{template | tags: Solid.Tag.default_tags()}
    start = &Solid.RenderPlan.start(&1, data, [], :mg)
    assert start.(template) === start.(old_template)

    assert {output, %Solid.Context{}} =
             Solid.render(template.parsed_template, %Solid.Context{counter_vars: data}, [])

    assert Solid.render!(template, data) === output
  end

  test "the same template respects the matcher, filter overrides and options for each render" do
    template = Solid.parse!("{{ request | upcase | append: '!' }}")
    data = %{"request" => "from data"}
    assert Solid.render!(template, data) == ["FROM DATA!"]

    for request <- ["a", "b"] do
      opts = [matcher_module: Matcher, custom_filters: Filters, request: request]
      assert Solid.render!(template, data, opts) == ["#{request}/#{request}--!"]

      assert Solid.render!(template, data, Keyword.delete(opts, :matcher_module)) ==
               ["#{request}/from data--!"]
    end

    assert Solid.render!(template, data) == ["FROM DATA!"]
  end

  test "strict render errors keep right-to-left evaluation and unsuppressed filter errors" do
    template = Solid.parse!("{% if a and b or c %}x{% endif %}{{ d | unknown }}")

    assert {:error, errors, ["", ""]} =
             Solid.render(template, %{}, strict_filters: true, strict_variables: true)

    assert [
             %Solid.UndefinedVariableError{variable: ["c"]},
             %Solid.UndefinedVariableError{variable: ["b"]},
             %Solid.UndefinedVariableError{variable: ["a"]},
             %Solid.UndefinedVariableError{variable: ["d"]},
             %Solid.UndefinedFilterError{filter: "unknown"}
           ] = errors
  end

  test "map paths preserve scope fallthrough, bracket references and virtual sizes" do
    data = %{
      "x" => %{"a" => "A", "flag" => true},
      "y" => %{"a" => nil, "flag" => false},
      "key" => "a",
      "s" => "go\r\n",
      "nested" => %{"size" => 17}
    }

    source = "{% assign x = y %}{{ x.a }}{{ x[key] }}{{ x.flag }}:{{ s.size }}:{{ nested.size }}"
    template = Solid.parse!(source)
    assert IO.iodata_to_binary(Solid.render!(template, data)) == "AAfalse:3:17"
    assert Solid.render(template, data) === Solid.render(%{template | plan: nil}, data)
  end

  test "loop bindings, nested exits, cases and missing branches retain their exact iolists" do
    sources = [
      "{% for x in xs %}{{x}}{% assign saved = x %}{% else %}{{ fallback }}{% endfor %}{{saved}}:{{forloop.index}}",
      "{% for x in xs %}{% if x == 2 %}{% continue %}{% endif %}{{ forloop.index }}{{ x }}{% endfor %}",
      "{% for x in (1..4) %}{{x}}{% if x == 2 %}B{% break %}{% endif %}y{% endfor %}{{ forloop.index }}",
      "{% for x in xs %}{% for y in (1..2) %}{{x}}:{{y}}{% endfor %}{{forloop.index}}{% endfor %}",
      "{% for x in xs %}{% capture v %}{{ x }}{% endcapture %}{% increment n %}{% cycle \"a\", \"b\" %}{{ v }}{% endfor %}",
      "{% case a %}{% when 1 %}A{% when 2 %}B{% else %}{{ a }}{% endcase %}",
      "{% unless a %}x{% elsif a == 1 %}one{% else %}other{% endunless %}",
      "{% if a %}{% endif %}{% comment %}hi{% endcomment %}{% raw %}{{a}}{% endraw %}"
    ]

    for source <- sources, xs <- [[], [1, 2, 3], [false, nil]], a <- [false, 1, 2, 3] do
      template = Solid.parse!(source)
      data = %{"a" => a, "xs" => xs, "fallback" => "empty"}
      assert Solid.render(template, data) === Solid.render(%{template | plan: nil}, data)
    end
  end

  test "an outer loop is visible again after a loop with no metadata reads" do
    template =
      Solid.parse!(
        "{% for x in (1..2) %}{% for y in (1..3) %}{{ y }}{% endfor %}/{{ forloop.index }};{% endfor %}"
      )

    assert template |> Solid.render!(%{}) |> IO.iodata_to_binary() == "123/1;123/2;"
  end

  test "runs of literal text retain single braces, trim boundaries and parser positions" do
    raw = Solid.parse!("{% raw %}☕ {{ x }} {% endraw %}")
    assert {:ok, [[~c"☕ {{ x }} "]]} = Solid.render(raw, %{})

    source = "A {b} {c}  \t\r\n {{- x -}} \n ☕"
    assert {:ok, [["A {b} {c}"], "1", ["☕"]]} = Solid.render(Solid.parse!(source), %{"x" => 1})

    assert {:error, "expected end of string", "{%- broken %}", %{}, {2, 2}, 4} =
             Solid.Parser.parse("A\n \t{%- broken %}")

    assert {:error, "expected end of string", "{% bad %}", %{}, {3, 6}, 6} =
             Solid.Parser.parse("☃{\n\n{% bad %}")
  end
end
