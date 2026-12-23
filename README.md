# Solid for MG

This fork of [Solid](https://github.com/edgurgel/solid) renders [Liquid](https://shopify.github.io/liquid/) templates in Elixir. It combines upstream's parser and standard filters with the MG extension APIs and render optimizations.

## Basic Usage

```elixir
iex> template = "My name is {{ user.name }}"
iex> {:ok, template} = Solid.parse(template)
iex> Solid.render!(template, %{ "user" => %{ "name" => "José" } }) |> to_string
"My name is José"
```

## Installation

Pin the MG release in your project's `mix.exs`.

```elixir
defp deps do
  [{:solid, github: "venndr/solid", tag: "v0.21.9-mg"}]
end
```

## Upgrading from v0.19.0-mg

- `Solid.render/3` returns `{:ok, output}` or `{:error, errors, partial_output}`. `Solid.render!/3` raises `Solid.RenderError` on errors. These functions retain MG's counter initialization, conditional evaluation and strict-variable handling. Use `IO.chardata_to_string(output)` to flatten output that may contain Unicode code points from a legacy `raw` block.
- `Solid.render_with_errors/3` provides upstream diagnostics and Liquid counter semantics. It returns `{:ok, iodata, errors}` for permissive rendering and `{:error, errors, partial_iodata}` on strict failures.
- `Solid.parse/2` accepts existing parser modules and the upstream `:tags` option. Filters in conditionals are enabled by default for MG. Pass `filters_in_conditional_tags: false` to disable them, including when rendering partials.
- For the upstream grammar, pass `mg_syntax: false` to `Solid.parse/2` and use the same setting when preparing or rendering partials. Pair it with `Solid.render_with_errors/3` for upstream rendering behavior.
- `Solid.Parser.parse/1` still returns a six-element NimbleParsec result. Use `Solid.Parser.parse_tree/2` for the upstream syntax tree. Treat the fields of `Solid.Template` as internal. Rebuild persistent caches when upgrading.
- Existing file systems can return source strings and raise on missing templates. Solid also accepts `{:ok, source}` and `{:error, exception}` callbacks.
- With a custom filter module, Solid tries the function with the render options appended, then the ordinary arity. The function can read per-request options without storing them globally.

MG rendering uses the v0.19 filter rules for text, collections, arithmetic and dates. For example, `{{ "x=" | split: "=" | size }}` returns `2`. A failed filter passes its input to the rest of the chain. With `strict_filters: true`, Solid also returns an error for an undefined filter. Diagnostics stay off the page.

MG orders every string above every number, so `"5" > 1000` is true. Integer ranges in `for` loops include both endpoints and count down when the first is larger. For example, `{% for i in (5..1) %}{{ i }}{% endfor %}` renders `54321`.

MG reads both parts of a decimal literal as integers. As in v0.19, `0.05` and `-0.5` both render as `0.5`, and `1.1e2` renders as `110.0`. Numbers supplied in the render data keep their values. In a `case` with single literal keys, the last matching `when` wins. Integer and float keys are distinct.

MG accepts `reversed` before or after `limit` and `offset` in a `for` loop. A literal `limit: 0` keeps every item after the offset. Numeric dot access such as `a.0` reads the string key `"0"`. Use `a[0]` for the first item of a list.

MG keeps whitespace-only branches, so a space inside `{% unless forloop.last %} {% endunless %}` separates items. As in v0.19, `forloop` remains visible after a nonempty loop. MG exposes seven loop fields and omits `parentloop` and `name`. Use `Solid.render_with_errors/3` for Liquid's nested loop metadata.

In MG, a dash next to a variable belongs to its name. Write `{{ a -}}` with a space to trim following whitespace. Trim markers preserve vertical tabs and form feeds. A `raw` block keeps the whitespace before `{%- endraw %}`. A standalone `{% echo 3 %}` inserts the byte `3` in the output. Use `{{ 3 }}` for the text `3`.

Use `Solid.render_with_errors/3` for upstream filter behavior, including Decimal arithmetic. Review any application-level dependency overrides when updating to Decimal 3.

## Custom tags

### MG parsers

Continue to register modules that implement `Solid.Tag.spec/1` and `render/3` with `Solid.Parser.Base`. The parser is reused when loading partials. Custom tags take precedence over a built-in tag of the same name.

```elixir
defmodule Greeting do
  @behaviour Solid.Tag

  @impl true
  def spec(_parser), do: Solid.Tag.basic("greeting")

  @impl true
  def render(_args, context, opts), do: {[text: Keyword.fetch!(opts, :greeting)], context}
end

defmodule MyParser do
  use Solid.Parser.Base, custom_tags: [Greeting], excluded_tags: [Solid.Tag.Raw]
end

template = Solid.parse!("{% greeting %}", parser: MyParser)
{:ok, output} = Solid.render(template, %{}, greeting: "Welcome")
IO.iodata_to_binary(output)
# => "Welcome"
```

### Upstream tags

For the upstream API, implement `Solid.Tag.parse/3` and return a struct that implements `Solid.Renderable`.

```elixir
defmodule CurrentYear do
  @enforce_keys [:loc]
  defstruct [:loc]

  @behaviour Solid.Tag

  @impl true
  def parse("get_current_year", loc, context) do
    with {:ok, [{:end, _}], context} <- Solid.Lexer.tokenize_tag_end(context) do
      {:ok, %__MODULE__{loc: loc}, context}
    end
  end

  defimpl Solid.Renderable do
    def render(_tag, context, _options) do
      {[to_string(Date.utc_today().year)], context}
    end
  end
end
```

Now to use it simply pass a `:tags` option to `Solid.parse/2` including your custom tag:

```elixir
tags = Map.put(Solid.Tag.default_tags(), "get_current_year", CurrentYear)
Solid.parse!("{% get_current_year %}", tags: tags)
```

One can also pass a subset of the default tags if a more restricted environment is necessary:

```elixir
# No comment tags allowed
tags = Map.delete(Solid.Tag.default_tags(), "comment")
Solid.parse!("{% comment %} {% endcomment %}", tags: tags)
```

An error will be presented as `comment` is not part of the allowed tags:

```elixir
** (Solid.TemplateError) Unexpected tag 'comment'
1: {% comment %} {% endcomment %}
   ^
Unexpected tag 'endcomment'
1: {% comment %} {% endcomment %}
                 ^
    (solid 1.0.0-rc1) lib/solid.ex:51: Solid.parse!/2
    iex:2: (file)
```

## Custom filters

While calling `Solid.render` one can pass a module with custom filters:

```elixir
defmodule MyCustomFilters do
  def add_one(x), do: x + 1
end

"{{ number | add_one }}"
|> Solid.parse!()
|> Solid.render!(%{ "number" => 41}, custom_filters: MyCustomFilters)
|> IO.puts()
# 42
```

Alternatively, you can pass a function to the `custom_filters` option. This allows
your filters to access predefined state. An example use-case could be to allow the
filters to render strings in the user's default locale (or to override it by
argument).

``` elixir
user_locale = "en"

"{{ number | format_number }}"
|> Solid.parse!()
|> Solid.render!(%{ "number" => 41}, custom_filters: fn
  "format_number", [num] ->
    {:ok, Cldr.Number.to_string(num, locale: user_locale)}

  "format_number", [num, locale] ->
    {:ok, Cldr.Number.to_string(num, locale: locale)}

  _, _ ->
    :error
end)
|> IO.puts()
```

The callback must return either `{:ok, value}` or `:error`.

When a custom filter raises `ArgumentError`, MG passes its input to the next filter.
With `strict_filters: true`, it also reports a `Solid.UndefinedFilterError`.
For example, if `broken` raises, `{{ "hello" | broken | upcase }}` still renders `HELLO`.

`Solid.render_with_errors/3` includes the upstream diagnostic in its output. The
exception message is unescaped, so avoid including untrusted input in that message.

## Strict rendering

If there are any missing variables/filters and `strict_variables: true` or `strict_filters: true` are passed as options `Solid.render/3` returns `{:error, errors, result}` where errors is the list of collected errors and `result` is the rendered template.

`Solid.render!/3` raises if `strict_variables: true` is passed and there are missing variables.
`Solid.render!/3` raises if `strict_filters: true` is passed and there are missing filters.

## Partials

Use `render` for new templates. It renders a partial with the variables you
pass to it. Solid also supports the deprecated `include` tag for templates
that need access to the caller's data, assignments and loop variables.
Both tags use the configured `Solid.FileSystem`.

```liquid
{% render 'card', product: items[0] %}
{% include 'header' %}
{% include snippet_name, label: 'New' with items[0] as product %}
{% include 'card' for items as product %}
```

`include` accepts a quoted name or a variable. A `with` binding passes one
value and a `for` binding renders once per list item. Without `as`, the
binding uses the last component of the template name. If you implement
a custom file system, validate dynamic names before reading a partial.

Inside an include, loop variables take precedence over assignments, then
explicit arguments. Assignments made inside the partial stay local. The
built-in map matcher also inherits keys from the caller's input map.
With a custom map matcher or a `:matcher_module` implementing `match/3`, MG keeps the caller's
input under `parent` and lets the matcher decide how to look up missing
names. To pass an outer partial's `item` explicitly, use
`{% include 'inner', item: item %}` or read `{{ parent.item }}` in the inner partial.

The MG grammar also accepts compact forms such as `{% includetpl %}` and
`{% include 'card' withx asv %}`. To disable `include`, remove it from
`Solid.Tag.default_tags/0` and pass the resulting map as the `:tags` option
to `Solid.parse/2`.

### In-memory partials

Pass a map of Liquid source strings to your file system. Both `include`
and `render` accept raw sources. Solid reads each requested partial at
render time, so a new or changed template is visible immediately.

```elixir
defmodule MemoryFileSystem do
  @behaviour Solid.FileSystem

  @impl true
  def read_template_file(name, templates) do
    name = if String.ends_with?(name, ".liquid"), do: name, else: name <> ".liquid"

    case Map.fetch(templates, name) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, %Solid.FileSystem.Error{reason: "No such template '#{name}'"}}
    end
  end
end

sources = %{"header.liquid" => "<h1>{{ title }}</h1>"}
page = Solid.parse!("{% include 'header' %}")
opts = [file_system: {MemoryFileSystem, sources}]
Solid.render!(page, %{"title" => "Welcome"}, opts) |> IO.iodata_to_binary()
# => "<h1>Welcome</h1>"
```

For stable templates reused across requests, you can optionally pass
`Solid.FileSystem.prepare(sources)` instead. This map holds each source
and its parse result. For a custom grammar, pass the same parser options
to `Solid.FileSystem.prepare/2`. Rebuild the map when the templates change.
Solid reports syntax errors when a partial is used and parses the original
source if the caller changes the parser, tags or conditional filter setting.

## Caching

Both tags call `read_template_file/2` on every invocation. With default
settings, Solid can reuse the parse result of identical sources within one
render, including repeated calls in a loop. It retains up to 32 sources
and clears them at the end of the render. Set
`cache_module: Solid.Caching.NoCache` to skip this reuse for source strings.

With a `Solid.Parser.Base` extension, MG loops can also reuse raw partials
that contain only text and output expressions. Solid runs custom tag parsers
and standalone `parse/1` callbacks on each request for a raw source.

To share parsed templates across renders with an external cache, supply an
adapter implementing `Solid.Caching`. Solid looks up each source in that
cache even when the file system returns a prepared value.

If you want to use for example [Cachex](https://github.com/whitfin/cachex) for that such implemention would look like:

```elixir
defmodule CachexCache do
  @behaviour Solid.Caching

  @impl true
  def get(key) do
    case Cachex.get(:your_cache_name, key) do
      {_, nil} -> {:error, :not_found}
      {:ok, value} -> {:ok, value}
      {:error, error_msg} -> {:error, error_msg}
    end
  end

  @impl true
  def put(key, value) do
    case Cachex.put(:my_cache, key, value) do
      {:ok, true} -> :ok
      {:error, error_msg} -> {:error, error_msg}
    end
  end
end

```

Pass `cache_module: CachexCache` to `Solid.render/3` to use the adapter.

## Using structs in context

Implement `Solid.Matcher.match/3` for your structs. The arguments are the current value, the remaining keys and the render options.

For applications that call the protocol directly, `use Solid` installs the bundled protocol implementations and delegates for parsing and rendering. Use `use Solid, delegates: false` for matchers alone, or `use Solid, nomatchers: true` for delegates alone. Register the implementations in one module, before protocol consolidation. If your application defines its own list and map matchers, use the following configuration.

```elixir
defmodule MyApp.Matchers do
  use Solid.Matcher.Builtins, except: [:list, :map]
end
```

For example:

```elixir
defmodule UserProfile do
  defstruct [:full_name]

  defimpl Solid.Matcher do
    def match(user_profile, ["full_name"], _opts), do: {:ok, user_profile.full_name}
  end
end

defmodule User do
  defstruct [:email]

  def load_profile(%User{} = _user) do
    # implementation omitted
    %UserProfile{full_name: "John Doe"}
  end

  defimpl Solid.Matcher do
    def match(user, ["email"], _opts), do: {:ok, user.email}
    def match(user, ["profile" | keys], opts), do: user |> User.load_profile() |> @protocol.match(keys, opts)
  end
end

template = ~s({{ user.email}}: {{ user.profile.full_name }})
context = %{
  "user" => %User{email: "test@example.com"}
}

template |> Solid.parse!() |> Solid.render!(context) |> to_string()
# => test@example.com: John Doe
```

If the `Solid.Matcher` protocol is not enough one can provide a module like this:

```elixir
defmodule MyMatcher do
  def match(_data, _keys, _opts), do: {:ok, 42}
end

# ...
Solid.render!(template, %{"number" => 4}, matcher_module: MyMatcher)
```

The matcher is called with a scope and the variable's full path, e.g.
`match(render_data, ["user", "email"], opts)` for `{{ user.email }}`. Solid looks a name up in `for`
loop variables, then `assign`ed variables, then the render data. In MG, a custom `match/3`
gets each scope in order until a match is found, even when the scope is empty.
Upstream `match/2` modules and `Solid.render_with_errors/3` skip missing names
in the loop and assignment scopes.

`Solid.Matcher` reads `size` and `first` on a map as its size and first entry.
Delegating an entire scope to it can resolve `{{ size }}` to `0` on the empty loop
scope before reaching an assignment named `size`. To avoid that, look the root
name up yourself and hand only the rest of the path to `Solid.Matcher`.

```elixir
defmodule RootLookupMatcher do
  def match(data, [root | keys], opts) when is_map(data) and not is_struct(data) do
    case Map.fetch(data, root) do
      {:ok, value} -> Solid.Matcher.match(value, keys, opts)
      :error -> {:error, :not_found}
    end
  end

  def match(data, keys, opts), do: Solid.Matcher.match(data, keys, opts)
end
```

## Sigil Support

Solid provides a `~LIQUID` sigil for validating and compiling templates at compile time:

```elixir
import Solid.Sigil

# Validates syntax at compile time
template = ~LIQUID"""
Hello, {{ name }}!
"""

# Use the compiled template
Solid.render!(template, %{"name" => "World"})
```

The sigil will raise helpful CompileError messages with line numbers and context when templates contain syntax errors.
Experimental VSCode syntax highlighting is available with the [Liquid Sigil](https://marketplace.visualstudio.com/items?itemName=JakubSkalecki.liquid-sigil) extension.

## Contributing

When adding new functionality or fixing bugs consider adding a new test case here inside `test/solid/integration/scenarios`. These scenarios are tested against the Ruby gem so we can try to stay as close as possible to the original implementation.

## Copyright and License

Copyright (c) 2016-2025 Eduardo Gurgel Pinho

This work is free. You can redistribute it and/or modify it under the
terms of the MIT License. See the [LICENSE.md](./LICENSE.md) file for more details.
