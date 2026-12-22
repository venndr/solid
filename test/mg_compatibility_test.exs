defmodule Solid.MGCompatibilityTest do
  use ExUnit.Case, async: true

  defmodule Wrapper do
    use Solid, nomatchers: true, delegates: [:parse!, :render]
  end

  defmodule Files do
    @behaviour Solid.FileSystem
    @impl true
    def read_template_file(name, files), do: Map.fetch!(files, name <> ".liquid")
  end

  defmodule Filters do
    def greet(value), do: "fallback #{value}"
    def greet(value, opts), do: Keyword.fetch!(opts, :greeting) <> value
  end

  alias Solid.MGParser, as: Parser

  test "the public API and wrapper keep MG results while diagnostics retain source locations" do
    template = Wrapper.parse!("Hi {{ who }}")
    assert {:ok, [["Hi "], "Pat"]} = Wrapper.render(template, %{"who" => "Pat"})
    refute function_exported?(Wrapper, :parse, 1)
    error = %Solid.UndefinedVariableError{variable: ["who"]}

    assert {:error, [^error], [["Hi "], ""]} =
             Solid.render(template, %{}, strict_variables: true)

    exception =
      assert_raise Solid.RenderError, fn ->
        Solid.render!(template, %{}, strict_variables: true)
      end

    assert exception.errors == [error]
    assert exception.result == [["Hi "], ""]

    assert {:error, [%Solid.UndefinedVariableError{loc: %{line: 1}, original_name: "who"}], _} =
             Solid.render_with_errors(template, %{}, strict_variables: true)
  end

  test "MG tags and upstream syntax can be nested in a partial" do
    source =
      "{% frame heading %}{% doc %}ignored{% enddoc %}{% ifchanged %}{{ name | greet }}{% endifchanged %}{% endframe %}"

    data = %{"heading" => "Title", "name" => "Jen"}

    opts = [
      file_system: {Files, %{"row.liquid" => source}},
      custom_filters: Filters,
      greeting: "Hi ",
      strict_filters: true
    ]

    template = Solid.parse!("{% render 'row', heading: heading, name: name %}", parser: Parser)
    assert {:ok, result} = Solid.render(template, data, opts)
    assert IO.iodata_to_binary(result) == "Title[Hi Jen]"
  end

  test "legacy exclusions also apply in nested renders" do
    source = "{% raw %}not available{% endraw %}"

    assert {:error, %Solid.TemplateError{line: {1, 0}, header: header}} =
             Solid.parse(source, parser: Parser)

    assert header == String.slice(source, 0..20)
    template = Solid.parse!("{% render 'private' %}", parser: Parser)

    assert {:error, [%Solid.TemplateError{}], _} =
             Solid.render(template, %{}, file_system: {Files, %{"private.liquid" => source}})
  end

  test "standalone parsecs and old cached keyword trees still render" do
    assert {:ok, tree, "", _, _, _} = Solid.Parser.parse("{{ name | upcase }}")
    template = %Solid.Template{parsed_template: tree}
    assert {:ok, ["LIZ"]} = Solid.render(template, %{"name" => "Liz"})
    old = Map.take(template, [:__struct__, :parsed_template])
    assert {:ok, ["PAT"]} = Solid.render(old, %{"name" => "Pat"})
  end

  test "both file system callback contracts work with the same template" do
    page = Solid.parse!("{% include 'card' %}")

    for source <- ["{{ name | upcase }}", {:ok, "{{ name | upcase }}"}] do
      assert {:ok, result} =
               Solid.render(page, %{"name" => "Sue"},
                 file_system: {Files, %{"card.liquid" => source}}
               )

      assert IO.iodata_to_binary(result) == "SUE"
    end
  end

  test "MG counters preserve initialization, strict errors and partial scope" do
    source = "{% decrement i %}|{{ i }}|{% increment j %}|{{ j }}"
    template = Solid.parse!(source)
    assert {:ok, output} = Solid.render(template, %{})
    assert IO.iodata_to_binary(output) == "-1|-2|0|1"

    assert {:error, [%{variable: ["i"]}, %{variable: ["j"]}], ^output} =
             Solid.render(template, %{}, strict_variables: true)

    assert {:ok, text, []} = Solid.render_with_errors(template, %{}, strict_variables: true)
    assert IO.iodata_to_binary(text) == "-1|-1|0|1"
    files = %{"row.liquid" => source}
    page = Solid.parse!("{% render 'row' %}")

    for sources <- [files, Solid.FileSystem.prepare(files)] do
      opts = [file_system: {Files, sources}]
      assert {:ok, nested} = Solid.render(page, %{}, opts)
      assert IO.iodata_to_binary(nested) == "-1|-2|0|1"
    end
  end

  test "MG conditional filters and repeated pipes are accepted" do
    source = "{% if a | upcase == 'YES' %}{{ a | | upcase }}{% endif %}"
    assert {:ok, output} = Solid.render(Solid.parse!(source), %{"a" => "yes"})
    assert IO.iodata_to_binary(output) == "YES"

    assert {:error, %Solid.TemplateError{}} =
             Solid.parse(source, filters_in_conditional_tags: false)
  end

  test "dynamic render names use the same grammar and file-system options as static tags" do
    page = Solid.parse!("{% render path, name: user, 123a: 1 %}")
    data = %{"path" => "row", "user" => "Jo"}
    source = "{% ifchanged %}{{ name }}{% endifchanged %}"

    for file <- [source, {:ok, source}] do
      assert {:ok, output} =
               Solid.render(page, data, file_system: {Files, %{"row.liquid" => file}})

      assert IO.iodata_to_binary(output) == "Jo"
    end

    assert {:error, %Solid.TemplateError{}} =
             Solid.parse("{% render path %}",
               tags: Map.delete(Solid.Tag.default_tags(), "render")
             )

    assert {:error, [%Solid.ArgumentError{}], _} = Solid.render(page, %{})
  end

  defmodule Person do
    defstruct [:name]

    defimpl Solid.Matcher do
      def match(person, ["name"], opts), do: {:ok, Keyword.fetch!(opts, :prefix) <> person.name}
      def match(person, [], _), do: {:ok, person}
      def match(_, _, _), do: {:error, :not_found}
    end
  end

  test "Liquid property filters and MG fallbacks pass render options to custom matchers" do
    people = [%Person{name: "Z"}, %Person{name: "A"}, %Person{name: "Z"}]

    source = """
    {{ people | sort: 'name' | compact: 'name' | uniq: 'name' | map: 'name' | join: ',' }}
    {{ people | sort_natural: 'name' | where: 'name', 'Hi Z' | size }}
    {{ people | reject: 'name', 'Hi Z' | has: 'name', 'Hi A' }}
    {{ people | find_index: 'name', 'Hi A' }}
    {% assign p = people | find: 'name', 'Hi A' %}{{ p.name }}
    """

    page = Solid.parse!(source)

    for opts <- [[prefix: "Hi "], [prefix: "Hi ", strict_variables: true]] do
      assert {:ok, result} = Solid.render(page, %{"people" => people}, opts)
      assert IO.iodata_to_binary(result) == "Hi A,Hi Z\n3\ntrue\n1\nHi A\n"

      assert {:ok, result, []} = Solid.render_with_errors(page, %{"people" => people}, opts)
      assert IO.iodata_to_binary(result) == "Hi A,Hi Z\n2\ntrue\n1\nHi A\n"
    end
  end

  test "MG where uses the struct's own keys and preserves errors before size" do
    data = %{"people" => [%Person{name: "Z"}, %Person{name: "A"}, %Person{name: "Z"}]}
    opts = [prefix: "Hi ", strict_filters: true]

    page =
      Solid.parse!(
        "{{ people | where: 'name' }}|{{ people | where: 'name' | size }}|" <>
          "{{ people | where: 'name', 'Hi Z' | size }}|{{ people | where: 'name', nil | size }}"
      )

    assert {:error,
            [
              %Solid.UndefinedFilterError{filter: "where"},
              %Solid.UndefinedFilterError{filter: "where"}
            ], result} = Solid.render(page, data, opts)

    assert IO.iodata_to_binary(result) == "|0|3|3"
  end

  defmodule CountingParser do
    def parse(source) do
      send(self(), {:parsed, source})
      Solid.Parser.parse(source)
    end
  end

  test "prepared files only share templates between equivalent grammars" do
    files = %{"greeting.liquid" => "Hello"}
    page = Solid.parse!("{% include 'greeting' %}{% include 'greeting' %}")
    opts = [parser: CountingParser]
    prepared = Solid.FileSystem.prepare(files, opts)
    assert_received {:parsed, "Hello"}
    assert {:ok, text} = Solid.render(page, %{}, [file_system: {Files, prepared}] ++ opts)
    assert IO.iodata_to_binary(text) == "HelloHello"
    refute_received {:parsed, _}

    restricted =
      Solid.FileSystem.prepare(%{"greeting.liquid" => "{% raw %}hi{% endraw %}"}, parser: Parser)

    assert {:ok, output} = Solid.render(page, %{}, file_system: {Files, restricted})
    assert IO.iodata_to_binary(output) == "hihi"
  end

  test "an MG block cannot enable an excluded upstream tag through its standalone grammar" do
    tags = Map.delete(Solid.Tag.default_tags(), "render")
    source = "{% frame heading %}{% render 'private' %}{% endframe %}"
    assert {:error, %Solid.TemplateError{}} = Solid.parse(source, parser: Parser, tags: tags)
  end

  test "cached templates from both previous MG versions ignore incompatible plans" do
    assert {:ok, tree, "", _, _, _} = Solid.Parser.parse("Hi {{ x }}")
    legacy = %{__struct__: Solid.Template, parsed_template: tree, plan: [:old_instruction]}
    assert {:ok, [["Hi "], "Sue"]} = Solid.render(legacy, %{"x" => "Sue"})
  end
end
