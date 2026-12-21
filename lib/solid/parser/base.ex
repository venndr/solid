defmodule Solid.Parser.Base do
  defmacro __using__(opts) do
    custom_tag_modules = Keyword.get(opts, :custom_tags, [])
    excluded_tags = Keyword.get(opts, :excluded_tags, [])

    quote location: :keep,
          bind_quoted: [custom_tag_modules: custom_tag_modules, excluded_tags: excluded_tags] do
      import NimbleParsec
      opening_object = string("{{")
      opening_tag = Solid.Parser.BaseTag.opening_tag()
      object = parsec({Solid.Parser.Output, :object})

      @excluded_tags Solid.Parser.Base.excluded(excluded_tags)
      @doc false
      def __solid_excluded__, do: @excluded_tags

      base_tags =
        [
          Solid.Tag.Break,
          Solid.Tag.Continue,
          Solid.Tag.Counter,
          Solid.Tag.Comment,
          Solid.Tag.Assign,
          Solid.Tag.Capture,
          Solid.Tag.If,
          Solid.Tag.Case,
          Solid.Tag.For,
          Solid.Tag.Raw,
          Solid.Tag.Cycle,
          Solid.Tag.Render,
          Solid.Tag.Echo
        ]
        |> Enum.reject(&(&1 in excluded_tags))
        |> Enum.map(fn tag ->
          tag(tag.spec(__MODULE__), tag)
        end)

      custom_tags =
        if custom_tag_modules != [] do
          custom_tag_modules
          |> Enum.uniq()
          |> Enum.map(fn module ->
            tag(module.spec(__MODULE__), module)
          end)
        end

      # Only the custom grammar is consulted by the upstream parser. The
      # full parsec below also supports callers using parse/1 directly.
      if custom_tags do
        custom =
          case custom_tags do
            [one] -> one
            many -> choice(many)
          end

        defparsec(:__solid_tag__, custom, doc: false)
      end

      # Existing MG applications often register their own include tag.
      # Keep their parser and rendering callbacks ahead of the bundled one.
      include =
        if Solid.Tag.Include in excluded_tags do
          []
        else
          [tag(Solid.Tag.Include.spec(__MODULE__), Solid.Tag.Include)]
        end

      all_tags = base_tags ++ (custom_tags || []) ++ include

      tags =
        choice(all_tags)
        |> tag(:tag)

      # Consume runs of text without trying every tag and whitespace prefix
      # at every codepoint. NimbleParsec still tracks the original line/offset.
      text =
        choice([
          utf8_string([not: ?{], min: 1),
          lookahead_not(choice([opening_object, opening_tag])) |> string("{")
        ])
        |> times(min: 1)
        |> post_traverse({Solid.Parser.Base, :text, []})

      body = post_traverse(empty(), {Solid.Parser.Base, :body, []})

      defcombinator(
        :liquid_entry,
        body |> repeat_while(choice([object, tags, text]), {Solid.Parser.Base, :standalone, []})
      )

      defparsec(:parse, parsec(:liquid_entry) |> eos())
    end
  end

  @doc false
  def text(rest, chunks, context, _line, _offset) do
    text =
      case chunks do
        [chunk] -> chunk
        _ -> chunks |> :lists.reverse() |> IO.iodata_to_binary()
      end

    text = Solid.Parser.Output.prefix(text, rest)
    if text == "", do: {rest, [], context}, else: {rest, [text: [text]], context}
  end

  @doc false
  def excluded(modules) do
    Enum.flat_map(modules, fn
      Solid.Tag.Counter -> ["increment", "decrement"]
      Solid.Tag.If -> ["if", "unless"]
      module -> [module |> Module.split() |> List.last() |> Macro.underscore()]
    end)
  end

  # When a block is embedded, an error in the host grammar must stop the
  # block. Trying the standalone grammar could enable a restricted tag.
  @doc false
  def standalone(_, %{solid: _} = state, _, _), do: {:halt, state}
  def standalone(_, state, _, _), do: {:cont, state}

  # Embedded block tags recurse through the same parser as the enclosing
  # template, so upstream tags work inside legacy NimbleParsec blocks.
  @doc false
  def body(rest, [], %{solid: parent} = state, _, _) do
    context = Solid.Parser.skip(parent, byte_size(parent.rest) - byte_size(rest))
    {entries, rest} = collect(context, [])
    {rest, entries, state}
  end

  def body(rest, [], state, _, _), do: {rest, [], state}

  defp collect(context, acc) do
    case Solid.Parser.parse_liquid_entry(context) do
      {:ok, entries, next} -> collect(next, entries ++ acc)
      _ -> {acc, context.rest}
    end
  end
end
