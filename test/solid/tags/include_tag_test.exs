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

  defp render(source, data, files, options \\ []) do
    template = Solid.parse!(source, options)
    opts = Keyword.put(options, :file_system, {Files, files})
    {:ok, output, []} = Solid.render(template, data, opts)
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
             Solid.render(template, %{"file" => 12}, file_system: {Files, %{}})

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
            ], output} = Solid.render(Solid.parse!(source), %{}, opts)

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
             Solid.render(template, %{}, file_system: {Files, files}, cache_module: Cache)
  end

  test "cached partials respect the conditional filter setting" do
    files = %{"test" => "{% if names | size > 1 %}yes{% endif %}"}
    source = "{% include 'test' %}"
    opts = [file_system: {Files, files}, cache_module: Cache]
    data = %{"names" => ~w(a b)}

    assert render(source, data, files, cache_module: Cache, filters_in_conditional_tags: true) ==
             "yes"

    assert {:ok, [[]], [%Solid.TemplateError{}]} = Solid.render(Solid.parse!(source), data, opts)
  end
end
