defmodule Solid.Tag.IncludeTest do
  use ExUnit.Case, async: true

  alias Solid.{FileSystem, TemplateError, UndefinedFilterError, UndefinedVariableError}

  defmodule Files do
    @behaviour Solid.FileSystem

    @impl true
    def read_template_file(name, files) do
      send(self(), {:read, name})

      case Map.fetch!(files, name) do
        fun when is_function(fun, 0) -> fun.()
        file -> file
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
      Solid.parse(if(Process.put(__MODULE__, true), do: "B{{ x }}", else: "A{{ x }}"))
    end

    @impl true
    def put(_, _), do: raise("unexpected cache miss")
  end

  defmodule CountingParser do
    def parse(source) do
      send(self(), {:parse, source})
      Solid.Parser.parse(source)
    end
  end

  defp render(source, data, files, opts \\ []) do
    template = Solid.parse!(source)
    options = Keyword.put(opts, :file_system, {Files, files})
    template |> Solid.render!(data, options) |> IO.iodata_to_binary()
  end

  test "include inherits caller data and assignments, render has an isolated scope" do
    files = %{"header" => "{{ site }}:{{ title }}{% assign title = 'inner' %}"}

    source =
      "{% assign title = 'outer' %}{% include 'header' %}|{% render 'header' %}|{{ title }}"

    for templates <- [files, FileSystem.prepare(files)] do
      assert render(source, %{"site" => "shop"}, templates) == "shop:outer|:|outer"
    end
  end

  test "dynamic names and named parameters work on either side of a binding" do
    files = %{"menu/card" => "{{ label }} {{ product.title }} {{ price }}"}

    data = %{
      "config" => %{"snippet" => "menu/card"},
      "items" => [%{"title" => "Tea", "price" => 2}]
    }

    source =
      "{% include config.snippet, label: 'New', price: items[0].price with items[0] as product %}"

    assert render(source, data, files) == "New Tea 2"
    source = "{% include 'menu/card' with items[0] as product, label: 'Used', price: 1 %}"
    assert render(source, data, files) == "Used Tea 1"
  end

  test "an unaliased with or for binding uses the basename" do
    files = %{"menu/card" => "{{card.title}}"}
    data = %{"items" => [%{"title" => "Tea"}, %{"title" => "Coffee"}]}

    assert render("{% include 'menu/card' with items[1] %}", data, files) == "Coffee"
    assert render("{% include 'menu/card' for items %}", data, files) == "TeaCoffee"
    assert render("{% include 'menu/card' for items %}", %{"items" => []}, files) == ""
  end

  test "iteration values and assigns including false and nil shadow arguments and inputs" do
    source = """
    {%- assign label = nil -%}
    {%- assign flag = false -%}
    {%- for item in items -%}
      {%- include 'row' item: item, flag: true, label: 'arg' -%}
    {%- endfor -%}
    """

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

    for templates <- [files, FileSystem.prepare(files)] do
      assert render(source, data, templates) ==
               "one:false::original:1;:false::original:2;:false::original:3;"
    end
  end

  test "assignments, counters and loop exits in nested partials stay local to each row" do
    files = %{
      "row" => "{% assign inside = item %}{% include 'child' %}{% break %}unreachable",
      "child" => "{{ inside }}:{{ parent.inside }}:{% increment n %};"
    }

    source = "{% include 'row' for items as item %}{{ inside }}{% increment n %}"

    for templates <- [files, FileSystem.prepare(files)] do
      assert render(source, %{"items" => ~w(a b)}, templates) == "a::0;b::0;0"
    end
  end

  test "a registered include takes precedence, and a parser can exclude the built-in tag" do
    source = "{% include 'card' %}"
    template = Solid.parse!(source, parser: Solid.MGParser)

    assert template |> Solid.render!(%{}, prefix: "custom-") |> IO.iodata_to_binary() ==
             "custom-card"

    assert {:error, %TemplateError{}} = Solid.parse(source, parser: Solid.MGRestrictedParser)
  end

  test "malformed bindings and non-string names never call the file system" do
    for invalid <- ["", "'a',", "'a' with", "'a' with b as", "'a' x:", "'a' with b with c"] do
      assert {:error, %TemplateError{}} = Solid.parse("{% include #{invalid} %}")
    end

    template = Solid.parse!("A{% include file %}B")

    assert {:error, [%ArgumentError{}], text} =
             Solid.render(template, %{"file" => 12}, file_system: {Files, %{}})

    assert IO.iodata_to_binary(text) == "AB"
    refute_received {:read, _}
  end

  test "partial errors keep their source order, including across rows" do
    files = %{"broken" => "{% invalid %}", "row" => "{{ missing }}{{ x | bad_filter }}"}
    source = "A{% include 'broken' %}{% include 'row' for items as x %}B"
    page = Solid.parse!(source)

    for templates <- [files, FileSystem.prepare(files)] do
      assert {:error, errors, text} =
               Solid.render(page, %{"items" => [1, 2]},
                 file_system: {Files, templates},
                 strict_variables: true,
                 strict_filters: true
               )

      assert [
               %TemplateError{},
               %UndefinedVariableError{variable: ["missing"]},
               %UndefinedFilterError{filter: "bad_filter"},
               %UndefinedVariableError{variable: ["missing"]},
               %UndefinedFilterError{filter: "bad_filter"}
             ] = errors

      assert IO.iodata_to_binary(text) == "A12B"
    end
  end

  test "output-only partials share the full grammar and defer malformed inputs to it" do
    for source <- [
          "",
          "☕ {",
          "{}\r\n\t{{- x -}} {{ y }}",
          "{{ 'a }} b' | upcase }}",
          "{{ a[which].value | slice: -2, 1 }}",
          "{{ false }}{{ nil.x }}",
          "A{%- if x -%}Y{%- endif %}",
          "A\n{{ x }}\n{{ broken",
          <<255, ?{, ?{>>
        ] do
      files = %{"part" => source}
      opts = [file_system: {Files, files}]
      ctx = %Solid.Context{partials: Solid.Partial.init(opts)}
      {result, _} = Solid.Partial.load("part", ctx, opts)
      assert result === Solid.parse(source)
    end
  end

  test "a file can change between calls, including when a name already appeared" do
    source = "{% for x in xs %}{% include 'part' %}{% endfor %}"

    files = %{
      "part" => fn ->
        [next | remaining] = Process.get(:files)
        Process.put(:files, remaining)
        next
      end
    }

    for opts <- [[], [parser: Solid.MGParser, matcher_module: Solid.RootLookupMatcher]] do
      Process.put(:files, ["a{{ x }}", "b{{ x }}", "a{{ x }}"])
      assert render(source, %{"xs" => [1, 2, 3]}, files, opts) == "a1b2a3"
      assert Process.get(:files) == []
    end
  end

  test "an MG loop can reuse output expressions without skipping custom parsing" do
    files = %{"row" => "[{{ x }}]", "tag" => "{% assign x = 1 %}"}
    ctx = %Solid.Context{render_mode: :mg, iteration_vars: %{"x" => 1}}
    opts = [file_system: {Files, files}, parser: Solid.MGParser]

    assert {{:ok, template}, cached} = Solid.Partial.load("row", ctx, opts)
    assert cached.partials == %{{Solid.MGParser, "[{{ x }}]"} => template}
    assert {{:ok, ^template}, ^cached} = Solid.Partial.load("row", cached, opts)
    assert_received {:read, "row"}
    assert_received {:read, "row"}
    assert {{:ok, _}, ^cached} = Solid.Partial.load("tag", cached, opts)

    uncached = [cache_module: Solid.Caching.NoCache] ++ opts
    assert {{:ok, _}, ^ctx} = Solid.Partial.load("row", ctx, uncached)

    for _ <- 1..2 do
      standalone = Keyword.put(opts, :parser, CountingParser)
      assert {{:ok, _}, ^cached} = Solid.Partial.load("row", cached, standalone)
      assert_received {:parse, "[{{ x }}]"}
    end
  end

  test "the default memo is scoped to a render, bounded and disabled by explicit NoCache" do
    files = %{"x" => "{{ x }}", "y" => "{{ x }}"}
    opts = [file_system: {Files, files}]
    memo = Solid.Partial.init(opts)
    ctx = %Solid.Context{partials: memo}
    assert {{:ok, first}, ctx} = Solid.Partial.load("x", ctx, opts)
    assert ctx.partials == %{"{{ x }}" => first}
    assert {{:ok, ^first}, ^ctx} = Solid.Partial.load("y", ctx, opts)
    assert_received {:read, "x"}
    assert_received {:read, "y"}
    assert Solid.Partial.init(opts) == %{}
    assert Solid.Partial.init([cache_module: Solid.Caching.NoCache] ++ opts) == nil

    ctx =
      Enum.reduce(1..100, ctx, fn i, ctx ->
        {{:ok, _}, ctx} =
          Solid.Partial.load("x", ctx, file_system: {Files, %{"x" => "text #{i}"}})

        ctx
      end)

    assert map_size(ctx.partials) <= 32
  end

  test "custom parsers opt in to reuse with prepared files" do
    source = "{% include 'card' %}{% include 'card' %}"
    files = %{"card" => "Hi"}
    assert render(source, %{}, files, parser: CountingParser) == "HiHi"
    assert_received {:parse, "Hi"}
    assert_received {:parse, "Hi"}

    prepared = FileSystem.prepare(files, parser: CountingParser)
    assert_received {:parse, "Hi"}
    assert render(source, %{}, prepared, parser: CountingParser) == "HiHi"
    refute_received {:parse, _}
  end

  test "prepared and cached templates cannot enable tags excluded by another parser" do
    files = %{"card" => "{% render 'value' %}", "value" => "allowed"}
    source = "{% include 'card' %}"
    assert render(source, %{}, files, cache_module: Cache) == "allowed"

    for {templates, opts} <- [{FileSystem.prepare(files), []}, {files, [cache_module: Cache]}] do
      options = [file_system: {Files, templates}, parser: Solid.MGRestrictedParser] ++ opts
      assert {:error, [%TemplateError{}], [[]]} = Solid.render(Solid.parse!(source), %{}, options)
    end
  end

  test "a new cache lookup is made for every read and callbacks retain MG keys" do
    files = %{"card" => "<{{ x }}>"}
    source = "{% for i in items %}{% include 'card', x: i %}{% endfor %}"
    data = %{"items" => [1, 2]}
    assert render(source, data, files, cache_module: Cache) == "<1><2>"
    key = :crypto.hash(:md5, files["card"]) |> Base.encode16(case: :lower)
    assert_received {:read, "card"}
    assert_received {:read, "card"}
    assert_received {:get, ^key}
    assert_received {:put, ^key}
    assert_received {:get, ^key}
    refute_received {:put, _}

    assert render(source, data, FileSystem.prepare(files), cache_module: ChangingCache) == "A1B2"
    assert_received {:get, ^key}
    assert_received {:get, ^key}
  end
end
