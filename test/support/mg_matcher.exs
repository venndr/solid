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

tree = Solid.parse!("{{ size }}").parsed_template
input = %Solid.Context{counter_vars: %{"a" => 1}}
{["1"], _} = Solid.render(tree, input, [])
{["1"], _} = Solid.render_with_errors(tree, input, [])

defimpl Solid.Matcher, for: Map do
  def match(map, ["size"], _), do: {:ok, map_size(map)}

  def match(map, [key | rest], opts) when is_map_key(map, key),
    do: Solid.Matcher.Builtins.lookup(Map.fetch!(map, key), rest, opts)

  def match(_, _, _), do: {:error, :not_found}
end

"0|:value" = render.()

[dir] = System.argv()
Code.prepend_path(dir)
Code.compiler_options(ignore_module_conflict: true)
modules = Code.compile_string("defmodule Builtins do use Solid.Matcher.Builtins end")

for {module, beam} <- modules do
  File.write!(Path.join(dir, Atom.to_string(module) <> ".beam"), beam)
end

{:ok, binary} = Protocol.consolidate(Solid.Matcher, [Map, List, BitString, Tuple, Atom, Any])
{:module, Solid.Matcher} = :code.load_binary(Solid.Matcher, ~c"consolidated", binary)
:code.purge(Solid.Matcher.Map)
true = :code.delete(Solid.Matcher.Map)
:code.purge(Solid.Matcher.Map)
false = :erlang.module_loaded(Solid.Matcher.Map)
"v|value:value" = render.()
true = :erlang.module_loaded(Solid.Matcher.Map)
"v|value:value" = render.()
