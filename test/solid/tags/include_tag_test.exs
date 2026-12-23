defmodule Solid.Tags.IncludeTagTest do
  use ExUnit.Case, async: true

  alias Solid.Parser.Loc

  defmodule Files do
    @behaviour Solid.FileSystem

    @impl true
    def read_template_file(name, files) do
      send(self(), {:read, name})

      case Map.fetch(files, name) do
        {:ok, source} -> {:ok, source}
        :error -> {:error, %Solid.FileSystem.Error{reason: "missing #{name}"}}
      end
    end
  end

  defmodule Cache do
    @behaviour Solid.Caching

    @impl true
    def get(key) do
      send(self(), {:get, key})
      Process.get({__MODULE__, key}, {:error, :not_found})
    end

    @impl true
    def put(key, value) do
      send(self(), {:put, key})
      Process.put({__MODULE__, key}, {:ok, value})
      :ok
    end
  end

  defmodule ChangingCache do
    @behaviour Solid.Caching

    @impl true
    def get(key) do
      send(self(), {:get, key})
      source = if Process.put(__MODULE__, true), do: "B{{ x }}", else: "A{{ x }}"
      Solid.parse(source)
    end

    @impl true
    def put(_, _), do: raise("unexpected cache miss")
  end

  defp render(source, data, files, options \\ []) do
    template = Solid.parse!(source, options)
    opts = Keyword.put(options, :file_system, {Files, files})
    {:ok, output, []} = Solid.render_with_errors(template, data, opts)
    IO.iodata_to_binary(output)
  end

  test "include inherits caller data and assignments, while render stays isolated" do
    files = %{"header" => "{{ site }}:{{ title }}{% assign title = 'inner' %}"}

    source =
      "{% assign title = 'outer' %}{% include 'header' %}|{% render 'header' %}|{{ title }}"

    assert render(source, %{"site" => "shop"}, files) == "shop:outer|:|outer"
  end

  test "dynamic names and named parameters work with a trailing with-as binding" do
    files = %{"card" => "{{ label }} {{ product.title }} {{ price }}"}
    data = %{"config" => %{"snippet" => "card"}, "items" => [%{"title" => "Tea", "price" => 2}]}

    source =
      "{% include config.snippet, label: 'New', price: items[0].price with items[0] as product %}"

    assert render(source, data, files) == "New Tea 2"

    source = "{% include 'card' with items[0] as product, label: 'Used', price: 1 %}"
    assert render(source, data, files) == "Used Tea 1"
  end

  test "loop variables and assigns take precedence, with original data under parent" do
    source = """
    {%- assign title = 'assigned' -%}
    {%- for item in items -%}
      {%- include 'card' item: 'arg', title: 'arg', label: 'arg' -%}
    {%- endfor -%}
    """

    files = %{"card" => "{{forloop.index}}:{{item}}/{{title}}/{{label}}/{{parent.label}};"}
    data = %{"items" => ~w(a b), "label" => "root"}
    assert render(source, data, files) == "1:a/assigned/arg/root;2:b/assigned/arg/root;"
  end

  test "include resolves a shadowed key before looking up its fields, even for nil and false" do
    files = %{
      "row" =>
        "{{ item.title }}:{{ flag }}:{{ label }}:{{ parent.item.title }}:{{ forloop.index }};"
    }

    data = %{
      "item" => %{"title" => "original"},
      "flag" => true,
      "label" => "original",
      "items" => [%{"title" => "one"}, %{}, nil]
    }

    source = """
    {%- assign label = nil -%}
    {%- assign flag = false -%}
    {%- for item in items -%}
      {%- include 'row', item: parent.item, flag: true, label: 'arg' -%}
    {%- endfor -%}
    """

    for templates <- [files, Solid.FileSystem.prepare(files)] do
      assert render(source, data, templates) ==
               "one:false::original:1;:false::original:2;:false::original:3;"
    end
  end

  test "a nested partial keeps assignments, counters and loop exits local to each row" do
    files = %{
      "row" => "{% assign inside = item %}{% include 'child' %}{% break %}unreachable",
      "child" => "{{ inside }}:{{ parent.inside }}:{% increment n %};"
    }

    source = "{% include 'row' for items as item %}{{ inside }}{% increment n %}"
    data = %{"items" => ~w(a b)}

    for templates <- [files, Solid.FileSystem.prepare(files)] do
      assert render(source, data, templates) == "a::0;b::0;0"
    end
  end

  test "include for respects shadowing and keeps a separate output list for each item" do
    files = %{"row" => "{{ item.title }};", "name" => "{{ parent.name }};"}

    data = %{
      "name" => "root",
      "item" => %{"title" => "input"},
      "items" => [%{"title" => "A"}, %{"title" => false}, %{}, nil, %{"title" => 42}],
      "outer" => [%{"title" => "outer"}]
    }

    page = Solid.parse!("{% include 'row' for items as item, item: item %}")
    assigned = "{% assign item = nil %}{% include 'row' for items as item %}"
    loop = "{% for item in outer %}{% include 'row' for items as item %}{% endfor %}"

    for templates <- [files, Solid.FileSystem.prepare(files)] do
      assert {:ok, [[["A", ";"], ["false", ";"], ["", ";"], ["", ";"], ["42", ";"]]], []} =
               Solid.render_with_errors(page, data, file_system: {Files, templates})

      assert render(assigned, data, templates) == ";;;;;"
      assert render(loop, data, templates) == String.duplicate("outer;", 5)

      assert render("{% include 'name' for items as parent %}", data, templates) ==
               String.duplicate("root;", 5)
    end
  end

  test "include for keeps errors in source order across rows" do
    files = %{"row" => "{{ 8 | divided_by: item }}:{{ 9 | modulo: item }};"}
    page = Solid.parse!("{% include 'row' for numbers as item %}")

    for templates <- [files, Solid.FileSystem.prepare(files)] do
      assert {:ok, [[first, ["4", ":", "1", ";"], last]], errors} =
               Solid.render_with_errors(page, %{"numbers" => [0, 2, 0]},
                 file_system: {Files, templates}
               )

      assert first == last
      assert Enum.map(errors, & &1.loc.column) == [8, 35, 8, 35]
    end
  end

  test "an unaliased with binding uses the partial basename and for iterates over a list" do
    files = %{"menu/card" => "{{card.title}}"}
    data = %{"items" => [%{"title" => "Tea"}, %{"title" => "Coffee"}]}
    assert render("{% include 'menu/card' with items[1] %}", data, files) == "Coffee"
    assert render("{% include 'menu/card' for items %}", data, files) == "TeaCoffee"
    assert render("{% include 'menu/card' for items %}", %{"items" => []}, files) == ""
  end

  test "nested includes inherit tags and filters" do
    files = %{"a" => "{% include 'b' %}", "b" => "{% current_line %}:{{ x | double }}"}
    tags = Map.put(Solid.Tag.default_tags(), "current_line", CustomTags.CurrentLine)
    filters = fn "double", [x] -> {:ok, 2 * x} end
    opts = [tags: tags, custom_filters: filters]
    assert render("{% include 'a', x: 2 %}", %{}, files, opts) == "1:4"

    assert {:error, %Solid.TemplateError{}} =
             Solid.parse("{% include 'a' %}", tags: Map.delete(tags, "include"))
  end

  test "invalid names and malformed bindings do not reach the file system" do
    for source <- [
          "{% include %}",
          "{% include 'a', %}",
          "{% include 'a' with %}",
          "{% include 'a' with b as %}",
          "{% include 'a' x: %}",
          "{% include 'a' with b with c %}"
        ] do
      assert {:error, %Solid.TemplateError{}} = Solid.parse(source)
    end

    template = Solid.parse!("{% include file %}")

    assert {:ok, _, [%Solid.ArgumentError{loc: %Loc{line: 1}}]} =
             Solid.render_with_errors(template, %{"file" => 12}, file_system: {Files, %{}})

    refute_received {:read, _}
  end

  test "partial errors retain the caller location and strict errors keep their order" do
    files = %{"broken" => "{% invalid %}", "ok" => "{{ missing }}{{ x | bad_filter }}"}
    source = "A\n{% include 'unknown' %}{% include 'broken' %}{% include 'ok', x: absent %}B"
    opts = [file_system: {Files, files}, strict_variables: true, strict_filters: true]

    assert {:error,
            [
              %Solid.FileSystem.Error{loc: %Loc{line: 2, column: 1}} = error,
              %Solid.TemplateError{},
              %Solid.UndefinedVariableError{original_name: "absent"},
              %Solid.UndefinedVariableError{original_name: "missing"},
              %Solid.UndefinedFilterError{filter: "bad_filter"}
            ], output} = Solid.render_with_errors(Solid.parse!(source), %{}, opts)

    assert Exception.message(error) == "missing unknown"
    assert IO.iodata_to_binary(output) == "A\nThis liquid context does not allow includes.B"
  end

  test "the cache reuses parsing while file reads and argument values stay current" do
    opts = [cache_module: Cache]
    source = "{% for i in items %}{% include 'card', x: i %}{% endfor %}"
    files = %{"card" => "<{{ x }}>"}
    assert render(source, %{"items" => [1, 2]}, files, opts) == "<1><2>"
    assert_received {:read, "card"}
    assert_received {:read, "card"}
    assert_received {:get, key}
    assert_received {:put, ^key}
    assert_received {:get, ^key}
    refute_received {:put, _}

    assert render("{% include 'card', x: 3 %}", %{}, %{"card" => "[{{ x }}]"}, opts) == "[3]"
  end

  test "a cached partial cannot re-enable a tag removed by the caller" do
    files = %{"card" => "{% echo 'ok' %}"}
    source = "{% include 'card' %}"
    assert render(source, %{}, files, cache_module: Cache) == "ok"

    tags = Map.delete(Solid.Tag.default_tags(), "echo")
    template = Solid.parse!(source, tags: tags)

    assert {:ok, [[]], [%Solid.TemplateError{}]} =
             Solid.render_with_errors(template, %{},
               file_system: {Files, files},
               cache_module: Cache
             )
  end

  test "output-only prefixes keep names, whitespace, filter locations and later parse errors" do
    page = Solid.parse!("{% include 'item' %}{% render 'item', x: x %}")
    data = %{"x" => %{"a" => "A"}, "nil" => "shadow", "true" => %{"a" => "field"}}

    for source <- [
          "before {{- x.a -}} {{ true.a }}{{ nil }}{{ false }}",
          "{{ x.a }}\n{{ 5 | divided_by: 0 }} then {% echo x.a %}",
          "{{ 's' | upcase }}{{ x.a | append: '!' }}{{ empty | default: 'ok' }}",
          "{{ x.a }}\n{% assign b = 'test' %}{{ b }}",
          "{{ x.a }}\n{% invalid %}\n{{- broken | -}}",
          "{{ x.a }} after {{ unclosed"
        ] do
      files = %{"item" => source}

      reference =
        Solid.render_with_errors(page, data,
          file_system: {Files, files},
          cache_module: Solid.Caching.NoCache
        )

      for templates <- [files, Solid.FileSystem.prepare(files)] do
        assert Solid.render_with_errors(page, data, file_system: {Files, templates}) === reference
      end
    end
  end

  test "raw interpolations match the full parser, including nested fields and filter errors" do
    data = %{
      "items" => [%{"a" => "Æther", "a-b" => "&amp;", "b?" => false}],
      "item2" => %{"a" => "other"},
      "n" => 1,
      "zero" => 0
    }

    for tag <- ["include", "render"],
        source <- [
          "{{ item.a }}/{{item.a-b}}/{{ item.b? }}/{{ item2.a }}",
          "{{item.a | upcase}}/{{ item.a-b | escape_once }}/{{ item.a-b | escape }}",
          "{{item.b? | default: '}}'}}/{{ item.a | append: '{{' }}",
          "{{item.a | upcase_extra}}/{{ item.a | escape_once_more }}",
          "{{item.a|upcase-}} {{item.a-}} {{item.a|append:'!'}}",
          "{{item.a | upcase   }}/{{item.a | append : '!' }}/{{item.a | upcase | size}}",
          "{{ item.a }}\n\n▲ {{ n | divided_by: zero }}\n{{ n | modulo: zero }}",
          "{{ n | divided_by: zero }}\n{{ 'not closed }}",
          "{{ item.contains }}",
          "{{ item.a }}{{ item..a }}",
          "{{ item.a }}  {{- item2.a -}}  end",
          "{{ item.a }}  {%- if item.a %} ok {% endif %}",
          "{{ item.a }} " <> String.duplicate("μ\n", 1500) <> "{{ n | divided_by: zero }}",
          "{{ item.a }}{{ item.a -}}\n {{ item['a'] }}",
          "{{ 'line\nbreak' }} {{ n | divided_by: zero }}",
          "{{ item.a }}\n{% assign item = 'changed' %}{{ item }}"
        ] do
      page =
        Solid.parse!("{% #{tag} 'row', item: items[0], item2: item2, n: n, zero: zero %}")

      opts = [file_system: {Files, %{"row" => source}}]

      reference =
        Solid.render_with_errors(page, data, [cache_module: Solid.Caching.NoCache] ++ opts)

      assert Solid.render_with_errors(page, data, opts) === reference, "#{tag} #{source}"

      assert Solid.render(page, data, opts) ===
               Solid.render(page, data, [cache_module: Solid.Caching.NoCache] ++ opts),
             "MG #{tag} #{source}"
    end
  end

  test "filter locations reflect byte offsets in raw partials and errors stay in source order" do
    page = Solid.parse!("{% include 'row' %}")
    files = %{"row" => "a\né {{ n | divided_by: zero }}\n{{n|modulo:zero}}"}
    data = %{"n" => 1, "zero" => 0}
    assert {:ok, _, errors} = Solid.render_with_errors(page, data, file_system: {Files, files})
    assert Enum.map(errors, & &1.loc) == [%Loc{line: 2, column: 11}, %Loc{line: 3, column: 5}]
  end

  test "prepared files still honor the caller's tags and conditional filter setting" do
    files =
      Solid.FileSystem.prepare(%{
        "custom" => "{% current_line %}",
        "restricted" => "{% echo 'ok' %}",
        "conditional" => "{% if names | size > 1 %}yes{% endif %}"
      })

    tags = Map.put(Solid.Tag.default_tags(), "current_line", CustomTags.CurrentLine)
    assert render("{% include 'custom' %}", %{}, files, tags: tags) == "1"
    assert render("{% include 'restricted' %}", %{}, files) == "ok"

    page = Solid.parse!("{% include 'restricted' %}", tags: Map.delete(tags, "echo"))

    assert {:ok, [[]], [%Solid.TemplateError{}]} =
             Solid.render_with_errors(page, %{}, file_system: {Files, files})

    data = %{"names" => ~w(a b)}
    source = "{% include 'conditional' %}"
    assert render(source, data, files, filters_in_conditional_tags: true) == "yes"

    assert {:ok, [[]], [%Solid.TemplateError{}]} =
             Solid.render_with_errors(Solid.parse!(source), data,
               file_system: {Files, files},
               filters_in_conditional_tags: false
             )
  end

  test "raw, prepared and cached partials respect the caller's MG syntax setting" do
    files = %{"row" => "{{ a.0 }}"}
    source = "{% include 'row' %}"
    page = Solid.parse!(source)
    data = %{"a" => %{"0" => "yes"}}

    for templates <- [
          files,
          Solid.FileSystem.prepare(files),
          Solid.FileSystem.prepare(files, mg_syntax: false)
        ],
        cache <- [[], [cache_module: Cache]] do
      opts = [file_system: {Files, templates}] ++ cache
      assert {:ok, output} = Solid.render(page, data, opts)
      assert IO.iodata_to_binary(output) == "yes"

      assert {:ok, [[]], [%Solid.TemplateError{}]} =
               Solid.render_with_errors(page, data, [mg_syntax: false] ++ opts)
    end
  end

  test "prepared files use the same external cache keys and calls as raw sources" do
    source = "{% include 'item' %}"
    files = %{"item" => "{{ name }}"}

    # Strict filters load the partial for its tree instead of a plan
    for opts <- [[cache_module: Cache], [cache_module: Cache, strict_filters: true]] do
      assert render(source, %{"name" => "one"}, files, opts) == "one"
      assert_received {:get, key}
      assert_received {:put, ^key}

      prepared = Solid.FileSystem.prepare(files)
      assert render(source, %{"name" => "two"}, prepared, opts) == "two"
      assert_received {:get, ^key}
      refute_received {:put, _}
      Process.delete({Cache, key})
    end
  end

  test "a loop without a plan reads a partial for every row but parses its source once" do
    page = Solid.parse!("{% for i in (1..3) %}{% include 'row' %}{% endfor %}")
    :erlang.trace_pattern({Solid, :parse, 2}, true, [])
    :erlang.trace_pattern({Solid.RenderPlan, :parse_partial, 1}, true, [])

    task =
      Task.async(fn ->
        receive do: (:start -> :ok)
        opts = [file_system: {Files, %{"row" => "{{ i }}"}}, strict_variables: true]
        text = page |> Solid.render!(%{}, opts) |> IO.iodata_to_binary()
        {text, Process.info(self(), :messages)}
      end)

    :erlang.trace(task.pid, true, [:call])
    send(task.pid, :start)
    reads = List.duplicate({:read, "row"}, 3)
    assert Task.await(task) == {"123", {:messages, reads}}
    assert_receive {:trace, _, :call, {_, :parse, ["{{ i }}", _]}}
    refute_receive {:trace, _, :call, {_, :parse, _}}

    strict_task =
      Task.async(fn ->
        receive do: (:start -> :ok)
        opts = [file_system: {Files, %{"row" => "{{ i }}"}}, strict_filters: true]
        text = page |> Solid.render!(%{}, opts) |> IO.iodata_to_binary()
        {text, Process.info(self(), :messages)}
      end)

    :erlang.trace(strict_task.pid, true, [:call])
    send(strict_task.pid, :start)
    assert Task.await(strict_task) == {"123", {:messages, reads}}
    assert_receive {:trace, _, :call, {Solid.RenderPlan, :parse_partial, ["{{ i }}"]}}
    refute_receive {:trace, _, :call, {Solid.RenderPlan, :parse_partial, _}}
    refute_receive {:trace, _, :call, {Solid, :parse, _}}
  end

  test "a repeated source reuses the key but respects every cache response" do
    template = Solid.parse!("{% include 'item', x: 1 %}{% render 'item', x: 2 %}")
    files = %{"item" => "{{ x }}"}
    expected = :crypto.hash(:md5, files["item"]) |> Base.encode16(case: :lower)

    for opts <- [
          [cache_module: ChangingCache, file_system: {Files, files}],
          [file_system: {Files, Solid.FileSystem.prepare(files)}, cache_module: ChangingCache]
        ] do
      Process.delete(ChangingCache)
      assert {:ok, output, []} = Solid.render_with_errors(template, %{}, opts)
      assert IO.iodata_to_binary(output) == "A1B2"
      assert_received {:get, ^expected}
      assert_received {:get, ^expected}
      refute_received {:get, _}
    end
  end

  test "cached partials respect the conditional filter setting" do
    files = %{"test" => "{% if names | size > 1 %}yes{% endif %}"}
    source = "{% include 'test' %}"
    opts = [file_system: {Files, files}, cache_module: Cache]
    data = %{"names" => ~w(a b)}

    assert render(source, data, files, cache_module: Cache, filters_in_conditional_tags: true) ==
             "yes"

    assert {:ok, [[]], [%Solid.TemplateError{}]} =
             Solid.render_with_errors(
               Solid.parse!(source),
               data,
               [filters_in_conditional_tags: false] ++ opts
             )
  end
end
