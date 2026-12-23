# Run in an isolated VM so we can install a host matcher and then simulate
# a cold start with Solid's bundled matcher after protocol consolidation.
defmodule Files do
  def read_template_file(name, files), do: Map.fetch!(files, name)
end

files = %{"outer" => "{% include 'inner' %}", "inner" => "{{ item }}:{{ parent.item }}"}
page = Solid.parse!("{% assign size = 'v' %}{{ size }}|{% include 'outer', item: 'value' %}")

render = fn ->
  Solid.render!(page, %{}, file_system: {Files, files}) |> IO.iodata_to_binary()
end

"v|value:value" = render.()

# While nothing implements the protocol, Solid uses its own matchers
bare = fn ->
  values = %{"list" => [%{"y" => 1}, %{"y" => "z"}], "text" => "abc"}
  page = Solid.parse!("{{ list.size }}|{{ list.last.y }}|{{ text.size }}")

  for opts <- [[], [strict_filters: true]] do
    "2|z|3" = page |> Solid.render!(values, opts) |> IO.iodata_to_binary()
  end
end

bare.()

tree = Solid.parse!("{{ size }}").parsed_template
input = %Solid.Context{counter_vars: %{"a" => 1}}
{["1"], _} = Solid.render(tree, input, [])
{["1"], _} = Solid.render_with_errors(tree, input, [])

defimpl Solid.Matcher, for: Map do
  def match(map, keys, opts) do
    send(self(), {:asked, map, keys, Keyword.delete(opts, :scopes)})
    find(map, keys, opts)
  end

  defp find(map, ["size"], _), do: {:ok, map_size(map)}

  defp find(map, [key | rest], opts) when is_map_key(map, key),
    do: Solid.Matcher.Builtins.lookup(Map.fetch!(map, key), rest, opts)

  defp find(_, _, _), do: {:error, :not_found}
end

"0|:value" = render.()

defmodule Shop do
  defstruct [:title]

  defimpl Solid.Matcher do
    def match(shop, ["title"], _), do: {:ok, shop.title}
    def match(_, _, _), do: {:error, :not_found}
  end
end

# An implementation from before the options argument
defmodule OldShop do
  defstruct [:title]

  defimpl Solid.Matcher do
    def match(shop, ["title"]), do: {:ok, "old " <> shop.title}
    def match(_, _), do: {:error, :not_found}
  end
end

defmodule Questions do
  def take do
    receive do
      {:asked, map, keys, opts} -> [{map, keys, opts} | take()]
    after
      0 -> []
    end
  end
end

defmodule Shout do
  def match(map, [key], _) when is_map_key(map, key), do: {:ok, String.upcase(map[key])}
  def match(_, _, _), do: {:error, :not_found}
end

defmodule Change do
  def render({entries, module, options}, context, opts) do
    changed = %{context | matcher_module: module}
    {text, changed} = Solid.render(entries, changed, options ++ opts)
    {[text: text], %{changed | matcher_module: context.matcher_module}}
  end
end

files =
  Map.merge(files, %{
    "row" => "{{ i.index }}{{ a }}{{ parent.x.y }}{% include 'cell', c: a, b: b %}",
    "cell" => "{{ c }}{{ b.size }}{{ title }}{% assign a = 'inner' %}{{ a }}"
  })

data = %{
  "x" => %{"y" => "v"},
  "a" => "root",
  "b" => "root",
  "key" => "y",
  "list" => [%{"y" => 1}, nil, false, %{}]
}

# A render that names the default scopes takes the general way to look up a
# variable. The short one must ask the host the same and find the same.
for source <- [
      "{% assign a = nothing %}{% assign b = false %}{{ a }}|{{ b }}|{{ nothing }}|{{ x.nothing.y }}",
      "{% assign n = nothing %}{{ n }}{% for i in list %}{{ i }}{% endfor %}{% for a in list %}{{ a }}{% endfor %}",
      "{{ size }}|{{ x.size }}|{{ first }}|{{ x.first }}|{{ list.first }}|{{ list.last.y }}|{{ x }}",
      "{% for i in list %}{{ i.y }}{{ a }}{% include 'row', i: forloop, a: i.y %}{% endfor %}{{ i }}",
      "{% if a and nothing or x.y == 'v' %}{{ x[key] }}{% endif %}{% if nothing.y or b %}{{ ['a'] }}{% endif %}",
      "{% assign x = 'v' %}{{ x.y }}|{{ x | append: key | append: nothing }}|{{ title }}{{ title.size }}"
    ],
    data <- [
      data,
      struct!(Shop, title: "shop"),
      struct!(OldShop, title: "old"),
      %Solid.Context{
        counter_vars: data,
        vars: struct!(Shop, title: "local"),
        iteration_vars: %{"a" => nil}
      },
      %Solid.Context{
        counter_vars: struct!(Shop, title: "shop"),
        vars: struct!(OldShop, title: "local")
      }
    ],
    opts <- [[], [strict_variables: true]] do
  page = Solid.parse!(source)
  opts = [file_system: {Files, files}] ++ opts
  Questions.take()
  short = {Solid.render(page, data, opts), Questions.take()}
  opts = [scopes: [:iteration_vars, :vars, :counter_vars]] ++ opts
  ^short = {Solid.render(page, data, opts), Questions.take()}
  {_, [_ | _]} = short
end

# A tag may change the options or the matcher for what it renders
entries = Solid.parse!("{% assign a = 'v' %}{{ a }}{{ nothing }}").parsed_template

changed = fn module, options ->
  tag = {:tag, [{Change, {entries, module, options}}]}
  Solid.render(%Solid.Template{parsed_template: [tag]}, data)
end

{:ok, same} = changed.(Solid.Matcher, [])
{:ok, shouted} = changed.(Shout, [])
options = [scopes: [:counter_vars], strict_variables: true]
{:error, [%{variable: ["nothing"]}], root} = changed.(Solid.Matcher, options)
["v", "V", "root"] = Enum.map([same, shouted, root], &IO.iodata_to_binary/1)

# So may the caller
page = %Solid.Template{parsed_template: entries}
"root" = Solid.render!(page, data, scopes: [:counter_vars]) |> IO.iodata_to_binary()

[dir] = System.argv()
Code.prepend_path(dir)
Code.compiler_options(ignore_module_conflict: true)
modules = Code.compile_string("defmodule Builtins do use Solid.Matcher.Builtins end")

for {module, beam} <- modules do
  File.write!(Path.join(dir, Atom.to_string(module) <> ".beam"), beam)
end

{:ok, none} = Protocol.consolidate(Solid.Matcher, [])
{:ok, binary} = Protocol.consolidate(Solid.Matcher, [Map, List, BitString, Tuple, Atom, Any])
{:module, Solid.Matcher} = :code.load_binary(Solid.Matcher, ~c"consolidated", binary)
:code.purge(Solid.Matcher.Map)
true = :code.delete(Solid.Matcher.Map)
:code.purge(Solid.Matcher.Map)
false = :erlang.module_loaded(Solid.Matcher.Map)
"v|value:value" = render.()
true = :erlang.module_loaded(Solid.Matcher.Map)
"v|value:value" = render.()

# Consolidated without implementations, the protocol finds none. At the start
# it still named the missing one for Any.
:code.purge(Solid.Matcher)
{:module, Solid.Matcher} = :code.load_binary(Solid.Matcher, ~c"consolidated", none)
nil = Solid.Matcher.impl_for([])
bare.()
