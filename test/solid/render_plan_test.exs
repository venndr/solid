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

  defmodule LiquidFiles do
    @behaviour Solid.FileSystem
    @impl true
    def read_template_file(name, files) do
      if pid = Process.get(:liq_fs_spy), do: send(pid, {:liq_read, name})
      Map.fetch!(files, name)
    end
  end

  defmodule LiquidFilters do
    def rp_liq_yell(v), do: String.upcase(to_string(v)) <> "!"
    def boom(_v), do: raise(ArgumentError, "boom")
    def upcase(v, _opts), do: "O:" <> to_string(v)
    def upcase(_v), do: raise("opts arity preferred")
  end

  test "Liquid plan v3 parity for strict_filters, overrides, compound conds, elsif, and nested includes" do
    files = %{
      "outer" => "{% include 'inner', x: y %}{% include 'inner', x: y %}",
      "inner" => "[{{ x | rp_liq_yell }}]"
    }

    opts = [
      file_system: {LiquidFiles, files},
      custom_filters: LiquidFilters,
      strict_filters: true
    ]

    for source <- [
          "{{ a | upcase }}|{{ a | rp_liq_yell }}|{{ a | missing }}|{{ a | boom }}",
          "{% if a == 'hi' and b %}Y{% elsif c < 1 %}E{% else %}N{% endif %}",
          "{% if a | missing %}X{% elsif b %}Y{% endif %}",
          "{% include 'outer', y: a %}",
          "{% render 'inner', x: a %}"
        ] do
      tpl = Solid.parse!(source)
      data = %{"a" => "hi", "b" => true, "c" => "str"}

      assert Solid.render_with_errors(tpl, data, opts) ===
               Solid.render_with_errors(%{tpl | plan: nil}, data, opts)
    end

    # Nested tree-path include threads partials memo (strict_variables forces tree path)
    strict_tpl = Solid.parse!("{% include 'outer', y: a %}")
    strict_opts = [strict_variables: true] ++ opts

    assert Solid.render_with_errors(strict_tpl, %{"a" => "hi"}, strict_opts) ===
             Solid.render_with_errors(%{strict_tpl | plan: nil}, %{"a" => "hi"}, strict_opts)
  end

  test "Partial.render/4 threads partials memo across nested %Solid.Template{} includes" do
    files = %{
      "outer" => "{% include 'inner' %}{% include 'inner' %}",
      "inner" => "{{ x }}"
    }

    outer_tpl = Solid.parse!(files["outer"])
    opts = [file_system: {LiquidFiles, files}]

    ctx = %Solid.Context{
      counter_vars: %{"x" => "ok"},
      render_mode: :mg,
      partials: {LiquidFiles, files, %{}, nil},
      matcher_options: opts
    }

    {text, updated} = Solid.Partial.render(outer_tpl, %{"x" => "ok"}, ctx, opts)
    assert IO.iodata_to_binary(text) == "okok"
    {_, _, memo, _} = updated.partials
    assert is_map_key(memo, "{{ x }}")
  end

  test "Liquid unless and compound condition filters preserve on_false error discarding and short-circuiting" do
    for source <- [
          "{% unless false | nope %}A{% else %}B{% endunless %}",
          "{% unless true | nope %}A{% else %}B{% endunless %}",
          "{% unless 'str' < 1 %}A{% else %}B{% endunless %}",
          "{% if true or true | nope2 %}A{% else %}B{% endif %}",
          "{% if false and true | nope2 %}A{% else %}B{% endif %}",
          "{% if false or true | nope2 %}A{% else %}B{% endif %}",
          "{% if true and true | nope2 %}A{% else %}B{% endif %}",
          "{% unless false or true | nope2 %}A{% else %}B{% endunless %}"
        ] do
      tpl = Solid.parse!(source)

      assert Solid.render_with_errors(tpl, %{}, strict_filters: true) ===
               Solid.render_with_errors(%{tpl | plan: nil}, %{}, strict_filters: true)

      assert Solid.render(tpl, %{}, strict_filters: true) ===
               Solid.render(%{tpl | plan: nil}, %{}, strict_filters: true)
    end
  end
end
