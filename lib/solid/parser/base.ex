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

      defcombinator(:liquid_entry, repeat(choice([object, tags, text])))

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
end
