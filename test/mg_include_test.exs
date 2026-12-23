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
    # Strict filters keep every partial on its tree, with settings shared by its includes
    opts = [strict_filters: true] ++ opts
    assert {:ok, ^text} = Solid.render(page, data, opts)
    # Naming the default scopes turns off the short way to look up variables
    scopes = [scopes: [:iteration_vars, :vars, :counter_vars]]
    assert {:ok, ^text} = Solid.render(page, data, scopes ++ opts)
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

  test "the last argument with a name wins, but parent is always the caller's scope" do
    files = %{"row" => "{{ a }}{{ b }}:{{ parent.a }}"}

    for {arguments, expected} <- [
          {", a: 1, b: 2, a: 3", "32:root"},
          {", parent: 'x', b: a, a: 1", "1root:root"},
          {", parent: 'x'", "root:root"},
          {", a: 1, b: 2, parent: 'x', a: 3", "32:root"},
          {" with 'x' as parent", "root:root"}
        ],
        opts <- [[], [matcher_module: HostMatcher]] do
      source = "{% include 'row'#{arguments} %}"
      assert render(source, %{"a" => "root"}, files, opts) == expected
    end
  end

  defmodule Greeting do
    def greet(name, opts), do: opts[:greeting] <> name
  end

  defmodule OtherOptions do
    def render({body, extra}, context, opts) do
      {text, context} = Solid.render(body, context, extra ++ opts)
      {[text: text], context}
    end
  end

  test "a tag can render its partials with other options than the page" do
    body = Solid.parse!("{% include 'row', name: 'Jo' %}").parsed_template
    tag = {:tag, [{OtherOptions, {body, [greeting: "Yo "]}}]}
    page = %Solid.Template{parsed_template: body ++ [tag] ++ body}
    files = %{"row" => "{% include 'name' %}", "name" => "{{ name | greet }};"}
    opts = [file_system: {Files, files}, custom_filters: Greeting, greeting: "Hi "]
    assert {:ok, text} = Solid.render(page, %{}, opts)
    assert IO.iodata_to_binary(text) == "Hi Jo;Yo Jo;Hi Jo;"
  end

  defmodule Cache do
    @behaviour Solid.Caching

    @impl true
    def get(key), do: Process.get(key, {:error, :not_found})

    @impl true
    def put(_, _), do: :ok
  end

  defmodule Changed do
    def render({:saved, body}, context, opts) do
      # Only a context without functions can be loaded again with this option
      {context, opts} =
        {context, opts} |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])

      render({%{}, body}, context, opts)
    end

    def render({:task, body}, context, opts),
      do: Task.async(fn -> render({%{}, body}, context, opts) end) |> Task.await()

    def render({:liquid, body}, context, opts) do
      {text, _} = Solid.render_with_errors(body, %{context | render_mode: :liquid}, opts)
      {[text: text], context}
    end

    def render({fields, body}, context, opts) do
      {text, changed} = Solid.render(body, Map.merge(context, fields), opts)
      {[text: text], Map.merge(changed, Map.take(context, Map.keys(fields)))}
    end
  end

  test "a tag can copy, save or change the context it renders its body with" do
    source = "{% include 'row', b: a %}{% render 'cell', b: c.d %}{{ c.first }}"
    body = Solid.parse!(source).parsed_template
    files = %{"row" => "{{ a }}{% include 'cell' %}", "cell" => "{{ b }}{{ c.size }};"}
    opts = [file_system: {Files, files}, strict_filters: true]
    data = %{"a" => 1, "c" => %{"d" => 2}}

    for {change, expected} <- [
          {%{}, "111;2;"},
          {:task, "111;2;"},
          {:saved, "111;2;"},
          {:liquid, "111;2;d2"},
          {%{map_matcher: nil}, "111;2;"},
          {%{matcher_module: HostMatcher}, "1;2;"},
          {%{counter_vars: %{"a" => 3}}, "33;;"},
          {%{vars: %{"a" => 4}}, "441;2;"}
        ] do
      page = %Solid.Template{
        parsed_template: body ++ [{:tag, [{Changed, {change, body}}]}] ++ body
      }

      assert {:ok, text} = Solid.render(page, data, opts)
      assert IO.iodata_to_binary(text) == "111;2;" <> expected <> "111;2;"
    end
  end

  test "arguments of a partial see the caller's scope after another partial" do
    files = %{
      "row" => "{% include 'cell', v: a %}{% render 'cell', v: b.c, w: a %}",
      "cell" => "{{ v }}{{ w }}{{ parent.a }}{{ forloop.index }};",
      "list" => "{% render 'cell' for b.d as v %}{% render 'cell' with b.c as v %}"
    }

    data = %{"a" => 1, "b" => %{"c" => 2, "d" => [3, 4]}}
    source = "{% include 'row' %}{% include 'row', a: 5 %}{% include 'list' %}{{ a }}"
    assert render(source, data, files) == "11;21;55;25;31;42;2;1"
  end

  test "a file system, cache or input of an odd kind still does what it did before" do
    page = Solid.parse!("{% include 'row' %}")
    strict = [strict_filters: true]

    for other <- [nil, :error, ~c"text"], opts <- [[], strict] do
      opts = [file_system: {Files, %{"row" => other}}] ++ opts
      assert_raise CaseClauseError, fn -> Solid.render(page, %{}, opts) end
    end

    for source <- ["text", "{{ a }}"], opts <- [[], strict] do
      opts = [file_system: {Files, %{"row" => source}}] ++ opts
      assert_raise BadMapError, fn -> Solid.render(page, nil, opts) end
    end

    template = %Solid.Template{parsed_template: [%Solid.Text{loc: nil, text: ["a", [?b]]}]}
    Process.put(:crypto.hash(:md5, "row") |> Base.encode16(case: :lower), {:ok, template})
    opts = [file_system: {Files, %{"row" => "row"}}, cache_module: Cache] ++ strict
    page = Solid.parse!("{% include 'row' %}{% for i in (1..2) %}{% include 'row' %}{% endfor %}")
    assert {:ok, text} = Solid.render(page, %{}, opts)
    assert IO.iodata_to_binary(text) == "ababab"
  end

  test "bundled matchers find the same variables in every way to render" do
    files = %{
      "row" => "{{ loop.index }}{{ a }}{{ parent.x.y }}{% include 'cell', c: a, b: b %};",
      "cell" => "{{ c }}{{ b.size }}{% assign a = 'in' %}{{ a }}{{ size }}{{ first }}{{ x.size }}"
    }

    data = %{
      "x" => %{"y" => "v", "z" => nil},
      "a" => "root",
      "b" => "text",
      "key" => "y",
      "list" => [%{"y" => 1}, nil, %{}]
    }

    for {source, expected} <- [
          {"{% assign a = nothing %}{% assign b = false %}{{ a }}|{{ b }}|{{ x.nothing.y }}",
           "root|false|"},
          {"{{ size }}|{{ x.size }}|{{ first }}|{{ x.first }}|{{ x.z.size }}|{{ list.size }}",
           "|2||||3"},
          {"{% for a in list %}{{ a.y }}{{ a.size }}{{ b }};{% endfor %}{{ list.first.y }}",
           "11text;4text;0text;1"},
          {"{% for i in list %}{% include 'row', loop: forloop, a: i.y %}{% endfor %}{{ a }}",
           "11v14in2;2v4in2;3v4in2;root"},
          {"{% if a and nothing or x.y == 'v' %}{{ x[key] }}{{ x['y'] }}{{ [key] }}{% endif %}",
           "vv"},
          {"{% assign x = 'v' %}{{ x.y }}|{{ x | append: key | append: nothing }}", "v|vy"}
        ] do
      assert render(source, data, files) == expected
    end
  end

  test "all partials of a page share the settings made for the first one" do
    page = Solid.parse!("{% for i in (1..3) %}{% include 'row' %}{% endfor %}{% render 'row' %}")
    files = %{"row" => "{% include 'cell' %};", "cell" => "{{ i }}"}
    :erlang.trace_pattern({Solid.RenderPlan, :share, 3}, true, [])

    task =
      Task.async(fn ->
        receive do: (:start -> :ok)
        opts = [file_system: {Files, files}, strict_filters: true]
        page |> Solid.render!(%{}, opts) |> IO.iodata_to_binary()
      end)

    :erlang.trace(task.pid, true, [:call])
    send(task.pid, :start)
    assert Task.await(task) == "1;2;3;;"
    assert_receive {:trace, _, :call, {_, :share, _}}
    refute_receive {:trace, _, :call, {_, :share, _}}
  end

  test "a cached partial keeps its own tags and parser for the partials it includes" do
    outer = "{% render 'inner' %}"
    key = :crypto.hash(:md5, outer) |> Base.encode16(case: :lower)
    tags = Map.put(Solid.Tag.default_tags(), "current_line", CustomTags.CurrentLine)

    for {grammar, inner, expected} <- [
          {[tags: tags], "{% current_line %}", "1"},
          {[parser: Solid.MGParser], "{% frame 'x' %}y{% endframe %}", "x[y]"}
        ] do
      Process.put(key, Solid.parse(outer, grammar))
      files = {Files, %{"outer" => outer, "inner" => inner}}
      page = Solid.parse!("{% include 'outer' %}{% include 'inner' %}")
      opts = [file_system: files, cache_module: Cache, strict_filters: true]
      assert {:error, [%Solid.TemplateError{}], text} = Solid.render(page, %{}, opts)
      assert IO.iodata_to_binary(text) == expected
    end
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

  test "a context saved before its private fields were added can be rendered" do
    data = %Solid.Context{counter_vars: %{"title" => "shop"}}

    for fields <- [[:map_matcher], [:settings], [:map_matcher, :settings]] do
      data = Map.drop(data, fields)
      assert render("{% include 'row' %}", data, %{"row" => "{{ title }}"}) == "shop"
    end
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
