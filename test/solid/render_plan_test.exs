defmodule Solid.RenderPlanTest do
  use ExUnit.Case, async: true
  import Solid.Sigil

  defp compare(source, data \\ %{}) do
    template = Solid.parse!(source)
    reference = Solid.render_with_errors(%{template | plan: nil}, data)
    assert Solid.render_with_errors(template, data) === reference

    restored = template |> :erlang.term_to_binary() |> :erlang.binary_to_term()
    assert Solid.render_with_errors(restored, data) === reference
    reference
  end

  test "comments, raw text and folded branches preserve nested output" do
    assert {:ok, [[], [], ["{{ text }}"], ["true"], ["no"]], []} =
             compare("""
             {%- comment -%}ignored{%- endcomment -%}
             {%- # ignored -%}
             {%- raw -%}{{ text }}{%- endraw -%}
             {%- if false -%}never{%- elsif true -%}{{ true }}{%- endif -%}
             {%- unless true -%}never{%- elsif false -%}never{%- else -%}no{%- endunless -%}
             """)

    compare("{% if false %}x{% elsif 'a' < 1 %}y{% else %}z{% endif %}")
    compare("{% if 0 %}{% assign a = 'x' %}{% echo a %}{% endif %}{{ a }}")
    compare("{% unless nil %}{% break %}{% endunless %}unreachable")
  end

  test "literal and dynamic cycles share the caller's cycle state" do
    compare(
      """
      {% cycle 'x', 'y' %}{% cycle 'x', 'y' %}{% cycle 'x', 'y' %}
      {% cycle nil, 'x' %}{% cycle nil, 'x' %}
      {% cycle 'a', v %}{% cycle 'a', v %}
      {% cycle 'l:x,l:y': 'a', 'b', 'c' %}{% cycle 'x', 'y' %}
      """,
      %{"v" => "value"}
    )

    assert {:ok, [["a"], ["b"], []], []} =
             compare("""
             {%- cycle 'g': 'a', 'b', 'c' -%}
             {%- cycle 'g': 'a', 'b', 'c' -%}
             {%- cycle 'g': 'x', 'y' -%}
             """)
  end

  test "counters keep initial numbers and use the matcher for virtual properties" do
    for value <- [nil, false, 0, 3, 5.25] do
      compare("{% increment n %}{% decrement n %}{{ n }}{% increment size %}", %{"n" => value})
    end
  end

  test "case selects unique string keys and still evaluates duplicate and numeric alternatives" do
    for key <- ["a", "b", "c", 1, 1.0, nil] do
      data = %{"key" => key, "other" => "a"}

      compare(
        "{% case key %}{% when 'a', 'b' %}ab{% when 'c' %}c{% else %}other{% endcase %}",
        data
      )

      compare(
        "{% case key %}{% when 'a', other %}one{% when 'a' %}two{% when 1 %}number{% endcase %}",
        data
      )
    end
  end

  test "an unconditional break returns just the first row of a large range" do
    page = Solid.parse!("{% for i in (1..100000) %}once{% break %}{% endfor %}")
    assert {:ok, [[["once", []]]], []} = Solid.render_with_errors(page, %{})
  end

  test "loop paths use current assigns, enclosing rows and the original offset register" do
    data = %{
      "batches" => [%{"rows" => %{"a" => [1, 2, 3]}}, %{"rows" => %{"a" => [4, 5, 6]}}],
      "key" => "a",
      "rows" => %{"a" => [7, 8, 9]}
    }

    for path <- ["batch.rows.a", "rows[key]", "rows.a"] do
      {:ok, result, []} =
        compare(
          "{% for batch in batches %}{% assign rows = batch.rows %}" <>
            "{% for i in #{path} limit: 1 %}{{ forloop.name }}={{ i }}{% endfor %}" <>
            "{% for i in #{path} offset: continue %}{{ i }}{% endfor %}{% endfor %}",
          data
        )

      assert IO.iodata_to_binary(result) == "i-#{path}=123i-#{path}=456"
    end
  end

  test "loop lookups preserve empty, scalar, range and virtual map values" do
    for data <- [%{}, %{"rows" => nil}, %{"rows" => false}, %{"rows" => 1}, %{"rows" => 2..4}],
        path <- ["rows", "size", "first", "missing"] do
      compare("{% for i in #{path} %}{{ forloop.name }}{% else %}empty{% endfor %}", data)
    end
  end

  test "static rows and literal ranges preserve loop exits, offsets and surrounding scope" do
    for range <- ["(1..3)", "(3..1)", "(-2..0) reversed", "items", "items limit: 1"],
        row <- [
          "",
          "text",
          "a{% break %}b",
          "a{% continue %}b",
          "{% raw %}x{% endraw %}{% break %}",
          "{{ forloop.name }}:{{ i }}",
          "{% if i == 2 %}{% continue %}{% endif %}{{ forloop.index }}"
        ] do
      compare(
        "{% for i in #{range} %}#{row}{% else %}empty{% endfor %}" <>
          "{% for i in items offset: continue %}{{ i }}{% endfor %}",
        %{"items" => [1, 2, 3]}
      )
    end

    compare("""
    {% for i in (1..2) %}
      {% for j in (3..4) %}{{ forloop.parentloop.index }}{% endfor %}
      {% for i in (1..3) %}x{% break %}{% endfor %}{{ i }}:{{ forloop.index }}
    {% endfor %}
    """)
  end

  test "the sigil can embed precomputed control flow and output" do
    template = ~LIQUID"""
    {% comment %}c{% endcomment %}{% raw %}{{ r }}{% endraw %}
    {% cycle "a", "b" %}{% cycle "a", "b" %}
    {% increment n %}{% decrement n %}
    {% for i in (1..3) %}{{ forloop.index }}{% if i == 2 %}{% continue %}{% endif %}{% endfor %}
    {% case x %}{% when "ok" %}yes{% else %}no{% endcase %}
    {% if false %}x{% elsif true %}{{ y | default: "z" | escape }}{% endif %}
    """

    data = %{"x" => "ok", "y" => "<b>hi</b>"}

    assert IO.iodata_to_binary(Solid.render!(template, data)) ==
             "{{ r }}\nab\n01\n123\nyes\n&lt;b&gt;hi&lt;/b&gt;\n"

    assert {:ok, text, []} = Solid.render_with_errors(template, data)

    assert IO.iodata_to_binary(text) ==
             "{{ r }}\nab\n00\n123\nyes\n&lt;b&gt;hi&lt;/b&gt;\n"
  end
end
