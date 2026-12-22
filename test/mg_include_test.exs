defmodule Solid.MGIncludeTest do
  use ExUnit.Case, async: true

  defmodule Files do
    @behaviour Solid.FileSystem

    @impl true
    def read_template_file(name, files), do: Map.fetch!(files, name)
  end

  defmodule Shop do
    defstruct [:title]
  end

  defmodule UpstreamMatcher do
    def match(data, keys), do: Solid.Matcher.match(data, keys, [])
  end

  # This host exposes computed names on scopes and consults only the
  # original render data when a partial has no binding of its own.
  defmodule HostMatcher do
    def match(%Shop{title: title}, ["title"], _opts), do: {:ok, title}
    def match(%Shop{}, _, _), do: {:error, :not_found}

    def match(scope, ["size"], _) when is_map(scope),
      do: {:ok, Map.get(scope, "size", map_size(scope))}

    def match(scope, [key | rest] = path, opts) when is_map(scope) do
      case scope do
        %{^key => value} -> match(value, rest, opts)
        %{"parent" => parent} -> match(root(parent), path, opts)
        _ -> {:error, :not_found}
      end
    end

    def match(data, keys, opts), do: Solid.Matcher.match(data, keys, opts)

    defp root(%{"parent" => parent}), do: root(parent)
    defp root(data), do: data
  end

  defp render(source, data, files, opts \\ []) do
    page = Solid.parse!(source, opts)
    opts = [file_system: {Files, files}] ++ opts
    assert {:ok, text} = Solid.render(page, data, opts)
    assert {:ok, ^text} = Solid.render(%{page | plan: nil}, data, opts)
    IO.iodata_to_binary(text)
  end

  test "a host matcher controls parent lookup without inheriting outer include arguments" do
    files = %{
      "outer" =>
        "{% assign saved = item %}{% for i in (1..2) %}{% include 'inner' %}{% endfor %}" <>
          "{% include 'inner', item: 'inner' %}",
      "inner" => "[{{ item }}:{{ parent.item }}:{{ title }}:{{ saved }}:{{ i }}]"
    }

    source = "{% include 'outer', item: 'v' %}"

    for data <- [%Shop{title: "shop"}, %{"title" => "shop"}],
        files <- [files, Solid.FileSystem.prepare(files)] do
      assert render(source, data, files, matcher_module: HostMatcher) ==
               "[:v:shop:v:1][:v:shop:v:2][inner:v:shop:v:]"
    end

    assert render(source, %{"title" => "shop"}, files) ==
             "[v:v:shop:v:1][v:v:shop:v:2][inner:v:shop:v:]"
  end

  test "MG asks a host matcher about missing names on every local scope" do
    files = %{"row" => "{{ size }}"}
    source = "{{ size }}|{% assign size = 'v' %}{{ size }}|{% include 'row' %}"
    data = %{"size" => "root"}
    opts = [matcher_module: HostMatcher, file_system: {Files, files}]

    assert render(source, data, files, matcher_module: HostMatcher) == "0|0|0"
    assert render(source, data, files) == "root|v|v"
    assert {:ok, output, []} = Solid.render_with_errors(Solid.parse!(source), data, opts)
    assert IO.iodata_to_binary(output) == "root|v|v"
  end

  test "a struct stays under parent while a partial's arguments form a plain map" do
    files = %{"row" => "{{ name }}|{{ parent.title }}"}
    source = "{% include 'row', name: 'local' %}"

    assert render(source, %Shop{title: "shop"}, files, matcher_module: HostMatcher) ==
             "local|shop"
  end

  test "a match/2 module still sees local names only when bound and inherits input keys" do
    files = %{"outer" => "{% include 'inner' %}", "inner" => "{{ item }}:{{ size }}"}
    source = "{{ size }}|{% assign size = 'v' %}{{ size }}|{% include 'outer', item: 'x' %}"

    assert render(source, %{"value" => 1}, files, matcher_module: UpstreamMatcher) == "1|v|x:v"
  end

  test "include for reuses setup without sharing assignments, counters or loop control" do
    data = %{"items" => ["a", "b"], "item" => "original"}
    source = "{% include 'row' for items as item %}|{{ item }}{{ saved }}"

    for stop <- ["break", "continue"] do
      files = %{
        "row" =>
          "{{ item }}:{{ saved }}:{% assign saved = item %}{% increment n %};" <>
            "{% #{stop} %}unreachable"
      }

      for rows <- [files, Solid.FileSystem.prepare(files)] do
        assert render(source, data, rows, matcher_module: HostMatcher) == "a::0;b::0;|original"

        assert render("{% assign item = 'local' %}" <> source, data, rows,
                 matcher_module: HostMatcher
               ) == "local::0;local::0;|local"
      end
    end
  end

  test "each include row keeps its own strict errors in source order" do
    page = Solid.parse!("{% include 'row' for items as item %}")
    files = %{"row" => "{% if item %}{{ one }}{% else %}{{ two }}{% endif %}{{ three }};"}
    opts = [file_system: {Files, files}, matcher_module: HostMatcher, strict_variables: true]
    assert {:error, errors, text} = Solid.render(page, %{"items" => [true, false]}, opts)
    assert IO.iodata_to_binary(text) == ";;"
    assert Enum.map(errors, & &1.variable) == [["one"], ["three"], ["two"], ["three"]]
  end

  test "a context saved before the matcher cache was added can be rendered" do
    data = %Solid.Context{counter_vars: %{"title" => "shop"}} |> Map.delete(:map_matcher)
    assert render("{% include 'row' %}", data, %{"row" => "{{ title }}"}) == "shop"
  end

  @tag :tmp_dir
  test "the first render uses the installed Map protocol implementation", %{tmp_dir: dir} do
    # Keep the application-specific protocol and consolidation out of the test VM.
    paths = Path.expand("../*/ebin", Application.app_dir(:solid))
    script = Path.join(__DIR__, "support/mg_matcher.exs")

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 1:1", "-pa", paths, script, dir], stderr_to_stdout: true)

    assert status == 0, output
  end

  test "compact include syntax works with both MG parsers and inside a partial" do
    data = %{"tpl" => "card", "x" => "X"}

    for opts <- [[], [parser: Solid.Parser.Legacy]],
        source <- [
          "{% includetpl v:x %}",
          "{% include'card'v: x %}",
          "{% include 'card'with x as v %}",
          "{% include 'card' withx as v %}",
          "{% include 'card' with x asv %}",
          "{% includetpl withx asv %}",
          "{% include\n\"card\"withx asv %}"
        ] do
      files = %{"card" => "[{{ v }}]", "outer" => source}
      assert render(source, data, files, opts) == "[X]"
      assert render("{% include 'outer' %}", data, files, opts) == "[X]"
      assert {:error, _} = Solid.parse(source, parser: Solid.MGRestrictedParser)
    end
  end

  test "binding keywords can still be named arguments" do
    source = "{% include'card'with: 1, for: 2, as: 3 %}"
    assert render(source, %{}, %{"card" => "{{ with }}/{{ for }}/{{ as }}"}) == "1/2/3"
  end

  test "compact template names do not extend newer syntax to unrecognized tags" do
    for opts <- [[], [parser: Solid.Parser.Legacy]],
        args <- ["with x", "withx", "for list as i", "with x as v, w: 1"] do
      assert {:error, _} = Solid.parse("{% includetpl #{args} %}", opts)
    end
  end

  defmodule RejectTag do
    @behaviour Solid.Tag

    @impl true
    def parse(_, loc, _), do: {:error, "disabled by host", Map.from_struct(loc)}
  end

  defmodule RegisteredInclude do
    use Solid.Parser.Base, custom_tags: [Solid.Tag.Include]
  end

  test "MG with-as looks up numeric field names while bare with still binds literals" do
    files = %{"row" => "[{{ v }}{{ row }}]"}

    for opts <- [[], [parser: RegisteredInclude], [parser: Solid.Parser.Legacy]],
        tag <- ~w(include render) do
      source = "{% #{tag} 'row' with 3 as v %}"
      assert render(source, %{}, files, opts) == "[]"
      assert render(source, %{"3" => "key"}, files, opts) == "[key]"
      assert render("{% #{tag} 'row' with x as v %}", %{"x" => 3}, files, opts) == "[3]"
    end

    for tag <- ~w(include render) do
      assert render("{% assign 3 = 7 %}{% #{tag} 'row' with 3 as v %}", %{}, files) == "[7]"
      assert render("{% #{tag} 'row' with 3 %}", %{}, files) == "[3]"
      page = Solid.parse!("{% #{tag} 'row' with 3 as v %}")
      assert {:ok, result, []} = Solid.render_with_errors(page, %{}, file_system: {Files, files})
      assert IO.iodata_to_binary(result) == "[3]"
    end
  end

  test "compact include cannot bypass exclusions, replacements or an exact host tag" do
    source = "{% includetpl %}"
    tags = Solid.Tag.default_tags()

    for opts <- [[], [parser: RegisteredInclude], [parser: Solid.Parser.Legacy]] do
      assert {:ok, _} = Solid.parse(source, opts)
      assert {:error, _} = Solid.parse(source, [mg_syntax: false] ++ opts)

      assert {:error, _} =
               Solid.parse("{% include 'card' withx as v %}", [mg_syntax: false] ++ opts)

      for allowed <- [
            Map.delete(tags, "include"),
            Map.put(tags, "include", RejectTag),
            Map.put(tags, "includetpl", RejectTag)
          ] do
        assert {:error, %Solid.TemplateError{}} = Solid.parse(source, [tags: allowed] ++ opts)
      end
    end
  end

  test "a restricted legacy parser also checks the tags inside partials" do
    tags = Map.delete(Solid.Tag.default_tags(), "echo")
    page = Solid.parse!("{% includetpl %}", parser: Solid.Parser.Legacy, tags: tags)
    opts = [file_system: {Files, %{"card" => "{% echo 'disabled' %}"}}]

    assert {:error, [%Solid.TemplateError{}], output} =
             Solid.render(page, %{"tpl" => "card"}, opts)

    assert IO.iodata_to_binary(output) == ""
  end
end
