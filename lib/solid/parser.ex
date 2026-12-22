defmodule Solid.Parser do
  @moduledoc """
  This module contains functions to parse Liquid templates
  """

  alias Solid.Parser.Loc
  alias Solid.ParserContext
  alias Solid.{Object, Lexer, Tag, Text}

  # Preserve the original six-element parsec result for direct callers.
  defdelegate parse(text, opts \\ []), to: Solid.Parser.Legacy

  @type errors :: [{binary, Lexer.loc()}]
  @type entry :: Text.t() | Object.t() | Solid.Renderable.t()
  @type parse_tree :: [entry]

  @doc """
  Parse text

  It accepts a :tags option to specify a map of tags to use. See `Solid.Tag.default_tags/0`
  """
  @spec parse_tree(binary, keyword) :: {:ok, parse_tree} | {:error, errors}
  def parse_tree(text, opts \\ []) do
    parse(context(text, opts), [], [])
  end

  @doc false
  def parse_template(text, opts) do
    parse_tree(text, mg_options(opts))
  end

  defp mg_options([]), do: [mg_syntax: true, filters_in_conditional_tags: true]

  defp mg_options(opts) do
    opts = Keyword.put_new(opts, :mg_syntax, true)
    Keyword.put_new(opts, :filters_in_conditional_tags, opts[:mg_syntax])
  end

  defp context(text, opts) do
    %ParserContext{
      rest: text,
      line: 1,
      column: 1,
      mode: :normal,
      tags: Keyword.get(opts, :tags),
      opts: opts,
      patterns: :persistent_term.get({__MODULE__, :patterns})
    }
  end

  # Successful simple interpolations can be compiled with just a byte
  # offset. Compute line and column when an error needs a location or the
  # remaining source needs the full grammar.
  @doc false
  def filter_location({source, offset}) do
    {_, newlines} = :persistent_term.get({__MODULE__, :patterns})
    {line, column} = advance_text(1, 1, binary_part(source, 0, offset), offset, newlines)
    %Loc{line: line, column: column}
  end

  def filter_location(loc), do: loc

  @doc false
  def parse_remainder(source, rest) do
    source
    |> context(mg_options([]))
    |> skip(byte_size(source) - byte_size(rest))
    |> parse([], [])
  end

  defp parse(%ParserContext{rest: "", mode: :normal}, acc, errors) do
    case {acc, errors} do
      {acc, []} -> {:ok, Enum.reverse(acc)}
      {_, errors} -> {:error, Enum.reverse(errors)}
    end
  end

  defp parse(context, acc, errors) do
    case parse_entry(context, true) do
      {:ok, result, context} ->
        acc = result ++ acc
        parse(context, acc, errors)

      {:error, reason, loc, context} ->
        errors = [{reason, loc} | errors]
        parse(context, acc, errors)

      :ok ->
        case {acc, errors} do
          {acc, []} -> {:ok, Enum.reverse(acc)}
          {_, errors} -> {:error, Enum.reverse(errors)}
        end
    end
  end

  @doc """
  Parses a Liquid entry until one of the tags is found
  The main use case for this function is to parse nested liquid entries
  until one of the tags is found. For example an if block:

      {% if true % } Text {{ object }} {% endif %}

  using `parse_until(context, "endif", "Expected endif")` will parse every liquid entry
  until an `endif` tag is found, the end of the template is reached or a parsing error occurred.

  If one of the tags is found return what was parsed until such tag was found
  If none of the tags are found, returns the error tuple with the `reason`
  """
  @spec parse_until(ParserContext.t(), tags :: [binary] | binary, reason :: binary) ::
          {:ok, parse_tree, binary, Lexer.tokens(), ParserContext.t()}
          | {:error, binary, Lexer.loc()}
  def parse_until(context, tags, reason), do: parse_until(context, tags, reason, [], context.mode)

  defp parse_until(context, tags, reason, acc, expected_mode) do
    case maybe_tokenize_tag(tags, context) do
      {:tag, tag_name, tokens, context} ->
        # Must end on the same mode it started as a liquid tag cant
        # end a block started outside the liquid tag and vice-versa. Not allowed:
        #
        # {% if true %}
        # {% liquid
        #   endif
        # %}
        if context.mode != expected_mode do
          {:error, reason, %{line: context.line, column: context.column}}
        else
          {:ok, Enum.reverse(acc), tag_name, tokens, context}
        end

      _ ->
        case parse_liquid_entry(context) do
          :ok ->
            {:error, reason, %{line: context.line, column: context.column}}

          # A block opened inside a `{% liquid %}` tag must close before that
          # tag ends. Not allowed:
          #
          # {% liquid if true %}
          # {% liquid endif %}
          {:ok, _result, %ParserContext{mode: :normal} = context}
          when expected_mode == :liquid_tag ->
            {:error, reason, %{line: context.line, column: context.column}}

          {:ok, result, context} ->
            parse_until(context, tags, reason, result ++ acc, expected_mode)

          {:error, error, meta, _context} ->
            {:error, error, meta}
        end
    end
  end

  @doc """
  Parses a Liquid entry

  Returns :ok if there is nothing else to parse.
  """
  @spec parse_liquid_entry(ParserContext.t()) ::
          :ok
          | {:ok, [entry], ParserContext.t()}
          | {:error, binary, Lexer.loc(), ParserContext.t()}
  def parse_liquid_entry(context), do: parse_entry(context, false)

  defp parse_entry(%ParserContext{mode: :normal} = context, top_level) do
    case context.rest do
      "" ->
        :ok

      <<"{{", _::binary>> ->
        object(context)

      <<"{%", _::binary>> ->
        tag(context)

      _ ->
        {text, next} = text(context, top_level)
        {:ok, text_entries(text, context), next}
    end
  end

  defp parse_entry(%ParserContext{mode: :liquid_tag, line: line, column: column} = context, _) do
    case context.rest do
      "" ->
        {:error, "Liquid tag not terminated", %{line: context.line, column: context.column},
         %{context | mode: :normal}}

      _ ->
        case Lexer.tokenize_tag_start(context) do
          {:ok, "liquid", context} ->
            nested_liquid_tag(context)

          {:ok, tag_name, context} ->
            loc = %Loc{line: line, column: column}

            case Tag.parse(tag_name, loc, context) do
              {:ok, tag, context} ->
                {:ok, [tag], context}

              {:error, reason, loc} ->
                {:error, reason, loc, context}

              # The input ended inside the tag, so the liquid tag can't end either
              {:error, "Tag or Object not properly terminated" = reason, rest, loc} ->
                {:error, reason, loc,
                 %{context | rest: rest, line: loc[:line], column: loc[:column], mode: :normal}}

              {:error, reason, rest, loc} ->
                {:error, reason, loc,
                 %{context | rest: rest, line: loc[:line], column: loc[:column]}}
            end

          {:end_liquid_tag, context} ->
            {:ok, [], %{context | mode: :normal}}

          {:error, reason, rest, loc} ->
            {:error, reason, loc, %{context | rest: rest, line: loc[:line], column: loc[:column]}}
        end
    end
  end

  @line_whitespace ~c" \f\r\t\v"

  # A `liquid` line inside a `{% liquid %}` tag. Its body is the rest of the
  # line, so it holds at most one tag, and that tag must end on the same line:
  #
  #     {% liquid
  #       liquid echo 'a'
  #       liquid
  #     %}
  #
  # A block tag such as `liquid if true` can't be closed on its own line, so it
  # is an error.
  defp nested_liquid_tag(%ParserContext{line: line, column: column} = context) do
    loc = %{line: line, column: column - byte_size("liquid")}
    context = skip(context, leading_line_whitespace(context.rest, 0))

    case context.rest do
      # Bare `liquid`: nothing to parse
      <<"\n", _::binary>> ->
        {:ok, [], skip(context, 1)}

      # Bare `liquid` before the end of the outer tag, which the next entry handles
      <<"%}", _::binary>> ->
        {:ok, [], context}

      <<"-%}", _::binary>> ->
        {:ok, [], context}

      _ ->
        case parse_liquid_entry(context) do
          {:ok, entries, new_context} ->
            if ends_on_line?(new_context, line) do
              {:ok, entries, new_context}
            else
              {:error, "Tags inside a nested liquid tag must end on the same line", loc,
               new_context}
            end

          other ->
            other
        end
    end
  end

  defp leading_line_whitespace(<<c, rest::binary>>, count) when c in @line_whitespace,
    do: leading_line_whitespace(rest, count + 1)

  defp leading_line_whitespace(_rest, count), do: count

  # The tag stopped before the outer `%}` on the same line, or consumed the
  # newline that ends the line
  defp ends_on_line?(%ParserContext{line: line}, line), do: true
  defp ends_on_line?(%ParserContext{line: new_line, column: 1}, line), do: new_line == line + 1
  defp ends_on_line?(_context, _line), do: false

  # Entries are accumulated in reverse order. A trim can leave extra
  # whitespace in MG, which is already supported for blank blocks.
  defp text_entries({text, extra}, context) do
    entries = text_entries(text, context)

    if context.opts[:mg_syntax] do
      loc = %Loc{line: context.line, column: context.column}
      [%Text{loc: loc, text: extra, mg_only: true} | entries]
    else
      entries
    end
  end

  defp text_entries("", _), do: []

  defp text_entries(text, context) do
    [%Text{loc: %Loc{line: context.line, column: context.column}, text: text}]
  end

  defp text(%ParserContext{liquid_trim: size} = context, _) when size > 0 do
    next = skip(context, size)
    # This span consists entirely of whitespace and starts with a byte
    # that MG keeps. An adjacent left trim can still trim its other end.
    len =
      case next.rest do
        <<delim::binary-size(2), "-", _::binary>> when delim in ["{{", "{%"] ->
          mg_length(context.rest, size)

        _ ->
          size
      end

    {{"", binary_part(context.rest, 0, len)}, next}
  end

  # Consume plain text up to the next `{{`/`{%` delimiter (or end of input).
  #
  # Rather than walking one byte at a time, we locate the next delimiter with a
  # single `:binary.match/2` and slice the whole run out with `binary_part/3`.
  # Whitespace immediately before a left-trimming delimiter (`{%-`/`{{-`) is
  # stripped; before a plain delimiter or end of input it is kept.
  defp text(context, top_level) do
    {text, rest, line, column} =
      split_text(context.rest, context.line, context.column, patterns(context), top_level)

    {text, %{context | rest: rest, line: line, column: column}}
  end

  defp split_text(rest, line, column, {delimiter_pattern, newline_pattern}, top_level) do
    case :binary.match(rest, delimiter_pattern) do
      # Only nested parsing and callers of parse_liquid_entry/1 consume
      # the location after the last text node.
      :nomatch when top_level ->
        {rest, "", line, column}

      :nomatch ->
        {line, column} = advance_text(line, column, rest, byte_size(rest), newline_pattern)
        {rest, "", line, column}

      {pos, 2} ->
        chunk = binary_part(rest, 0, pos)
        new_rest = binary_part(rest, pos, byte_size(rest) - pos)

        text =
          case new_rest do
            <<_::binary-size(2), "-", _::binary>> -> rstrip_whitespace(chunk)
            _ -> chunk
          end

        {line, column} = advance_text(line, column, chunk, pos, newline_pattern)
        {text, new_rest, line, column}
    end
  end

  @doc false
  # Move the context past the first `size` bytes of its rest, keeping line and
  # column in sync. Used by tags that skip their body without parsing it
  @spec skip(ParserContext.t(), non_neg_integer) :: ParserContext.t()
  def skip(%ParserContext{rest: rest} = context, size) do
    {_delimiter_pattern, newline_pattern} = patterns(context)
    chunk = binary_part(rest, 0, size)
    new_rest = binary_part(rest, size, byte_size(rest) - size)
    {line, column} = advance_text(context.line, context.column, chunk, size, newline_pattern)
    %{context | rest: new_rest, line: line, column: column, liquid_trim: 0}
  end

  # Advance line/column past a fully-consumed `chunk` of `size` bytes. Every byte
  # counts as one column (matching the previous byte-at-a-time behaviour) and a
  # newline resets the column to 1.
  defp advance_text(line, column, chunk, size, newline_pattern) do
    case :binary.matches(chunk, newline_pattern) do
      [] ->
        {line, column + size}

      newlines ->
        {last, 1} = List.last(newlines)
        {line + length(newlines), size - last}
    end
  end

  # These patterns contain runtime references and cannot live in a module
  # attribute. Compile them once when the module loads, including for partials.
  @on_load :init_patterns
  defp init_patterns do
    key = {__MODULE__, :patterns}

    if :persistent_term.get(key, nil) == nil do
      patterns = {:binary.compile_pattern(["{{", "{%"]), :binary.compile_pattern("\n")}
      :persistent_term.put(key, patterns)
    end

    :ok
  end

  defp patterns(%ParserContext{patterns: nil}), do: :persistent_term.get({__MODULE__, :patterns})
  defp patterns(%ParserContext{patterns: patterns}), do: patterns

  defp rstrip_whitespace(bin) do
    len = mg_length(bin, byte_size(bin))

    if len > 0 and :binary.at(bin, len - 1) in [?\v, ?\f] do
      keep = liquid_length(bin, len - 1)
      {binary_part(bin, 0, keep), binary_part(bin, keep, len - keep)}
    else
      binary_part(bin, 0, len)
    end
  end

  for {name, bytes} <- [mg_length: ~c" \r\t\n", liquid_length: ~c" \f\r\t\v\n"] do
    defp unquote(name)(_, 0), do: 0

    defp unquote(name)(bin, len) do
      if :binary.at(bin, len - 1) in unquote(bytes),
        do: unquote(name)(bin, len - 1),
        else: len
    end
  end

  @doc "Grab the line and column meta information of the first token"
  @spec meta_head(nonempty_list(Lexer.token())) :: Lexer.loc()
  def meta_head([token | _]), do: elem(token, 1)

  @doc "Tries to tokenize a tag entry if the tag name is included in the `tag_names`"
  @spec maybe_tokenize_tag(binary | [binary], ParserContext.t()) ::
          {:tag, binary, Lexer.tokens(), ParserContext.t()} | {:not_found, ParserContext.t()}
  def maybe_tokenize_tag(tag_names, context) do
    opts = [allowed_tag_names: List.wrap(tag_names)]

    if context.mode == :normal and !match?(<<"{%", _::binary>>, context.rest) do
      {:not_found, context}
    else
      case Lexer.tokenize_tag(context, opts) do
        {:ok, tag_name, tokens, context} ->
          {:tag, tag_name, tokens, context}

        _ ->
          {:not_found, context}
      end
    end
  end

  @doc """
  Remove blank text when the entries account for a "blank body". Check `Solid.Block.blank?/1` protocol
  and the implementations
  """
  @spec remove_blank_text_if_blank_body(parse_tree) :: parse_tree
  def remove_blank_text_if_blank_body(entries) do
    if Solid.Block.blank?(entries) do
      remove_text(entries)
    else
      entries
    end
  end

  @doc """
  Remove every `Solid.Text` entry. Used by block tags once they know that all
  their bodies are blank (see `Solid.Block`)
  """
  @spec remove_text(parse_tree) :: parse_tree
  def remove_text(entries), do: Enum.reject(entries, &match?(%Solid.Text{}, &1))

  # A single template may be rendered in either mode. Delay Liquid's
  # suppression of whitespace-only blocks until the renderer knows the mode.
  @doc false
  def blank_body(entries, context) do
    # Liquid blocks and table rows have no MG equivalent. A blank
    # tablerow still emits its HTML wrappers.
    if context.opts[:mg_syntax] && context.mode != :liquid_tag &&
         !Enum.any?(entries, &match?(%Solid.Tags.TablerowTag{}, &1)) do
      Enum.map(entries, fn
        %Text{} = text -> %{text | mg_only: true}
        entry -> entry
      end)
    else
      remove_text(entries)
    end
  end

  defp object(context) do
    case Lexer.tokenize_object(context) do
      {:ok, tokens, context} ->
        case Object.parse(tokens) do
          {:ok, object, [{:end, _}]} ->
            {:ok, [object], context}

          {:error, reason, loc} ->
            {:error, reason, loc, context}
        end

      {:error, "Tag or Object not properly terminated" = reason, rest, loc} ->
        {:error, reason, %{line: context.line, column: context.column},
         %{context | rest: rest, line: loc[:line], column: loc[:column]}}

      {:error, reason, rest, loc} ->
        {:error, reason, loc, %{context | rest: rest, line: loc[:line], column: loc[:column]}}
    end
  end

  defp tag(%ParserContext{opts: opts} = context) do
    case Keyword.get(opts, :parser) do
      parser when parser in [nil, __MODULE__] ->
        standard_tag(context)

      parser ->
        with true <- function_exported?(parser, :__solid_tag__, 2),
             {:ok, [entry], rest, _, _, _} when byte_size(rest) < byte_size(context.rest) <-
               parser.__solid_tag__(context.rest, context: %{solid: context}),
             true <- use_custom_tag?(entry, context) do
          {:ok, [tag: [entry]], skip(context, byte_size(context.rest) - byte_size(rest))}
        else
          _ -> standard_tag(context)
        end
    end
  end

  # Some hosts registered the bundled MG include as a custom tag. With a
  # restricted tag set or the strict grammar, let normal dispatch check the
  # exact name and the include policy before trying any compact syntax.
  defp use_custom_tag?({Solid.Tag.Include, _}, context) do
    context.opts[:mg_syntax] == true and
      (is_nil(context.tags) or context.tags == Tag.default_tags()) and
      Tag.enabled?("include", Solid.Tags.IncludeTag, context)
  end

  defp use_custom_tag?(_, _), do: true

  defp standard_tag(%ParserContext{line: line, column: column} = original) do
    case Lexer.tokenize_tag_start(original) do
      {:ok, tag_name, context} ->
        loc = %Loc{line: line, column: column}

        case Tag.parse(tag_name, loc, context) do
          {:ok, tag, context} ->
            {:ok, [tag], context}

          {:error, reason, loc} when tag_name == "render" ->
            legacy_render(original, {:error, reason, loc, context})

          {:error, reason, loc} when tag_name == "include" ->
            legacy_include(original, {:error, reason, loc, context})

          {:error, reason, loc} when tag_name == "comment" ->
            legacy_comment(original, {:error, reason, loc, context})

          {:error, reason, loc} ->
            legacy_prefix(tag_name, original, {:error, reason, loc, context})

          {:error, "Tag or Object not properly terminated" = reason, rest, loc} ->
            {:error, reason, %{line: line, column: column},
             %{context | rest: rest, line: loc[:line], column: loc[:column]}}

          {:error, reason, rest, loc} ->
            {:error, reason, loc, %{context | rest: rest, line: loc[:line], column: loc[:column]}}
        end

      {:liquid_tag, context} ->
        {:ok, [], %{context | mode: :liquid_tag}}

      {:error, reason, rest, loc} ->
        {:error, reason, loc, %{original | rest: rest, line: loc[:line], column: loc[:column]}}
    end
  end

  # MG did not require a space between the keyword and its argument.
  # Retry only unknown names. A host tag or an exclusion must win, and
  # the nested body still goes through the host's parser.
  defp legacy_prefix("include" <> _ = name, original, error) do
    if Map.has_key?(original.tags || Tag.default_tags(), name),
      do: error,
      else: legacy_include(original, error)
  end

  defp legacy_prefix("render" <> _ = name, original, error) do
    if Map.has_key?(original.tags || Tag.default_tags(), name),
      do: error,
      else: legacy_render(original, error)
  end

  for {prefix, module} <- [
        {"if", Solid.Tags.IfTag},
        {"unless", Solid.Tags.IfTag},
        {"for", Solid.Tags.ForTag},
        {"assign", Solid.Tags.AssignTag},
        {"capture", Solid.Tags.CaptureTag},
        {"case", Solid.Tags.CaseTag},
        {"cycle", Solid.Tags.CycleTag},
        {"echo", Solid.Tags.EchoTag},
        {"increment", Solid.Tags.CounterTag},
        {"decrement", Solid.Tags.CounterTag}
      ] do
    defp legacy_prefix(unquote(prefix) <> suffix = name, original, {_, _, _, context} = error)
         when suffix != "" do
      with true <- original.opts[:mg_syntax],
           false <- Map.has_key?(original.tags || Tag.default_tags(), name),
           true <- Tag.enabled?(unquote(prefix), unquote(module), original),
           loc = %Loc{line: original.line, column: original.column},
           start = byte_size(original.rest) - byte_size(context.rest) - byte_size(suffix),
           {:ok, tag, next} <- unquote(module).parse(unquote(prefix), loc, skip(original, start)) do
        {:ok, [tag], next}
      else
        _ -> error
      end
    end
  end

  defp legacy_prefix(_, _, error), do: error

  # Prefer balanced comments and raw blocks. If a broken delimiter
  # swallowed endcomment, MG treats the comment body as opaque text.
  defp legacy_comment(context, error) do
    with true <- context.opts[:mg_syntax],
         true <- Tag.enabled?("comment", Solid.Tags.CommentTag, context),
         {:ok, _, rest, _, _, _} <- Solid.Parser.Legacy.comment(context.rest) do
      loc = %Loc{line: context.line, column: context.column}

      {:ok, [%Solid.Tags.CommentTag{loc: loc}],
       skip(context, byte_size(context.rest) - byte_size(rest))}
    else
      _ -> error
    end
  end

  # Older includes also allow compact bindings such as "withitem asrow".
  defp legacy_include(context, error) do
    with true <- context.opts[:mg_syntax],
         true <- Solid.Tag.enabled?("include", Solid.Tags.IncludeTag, context),
         {:ok, data, rest, _, _, _} <- Solid.Parser.Legacy.include(context.rest) do
      {:ok, [tag: [{Solid.Tag.Include, data}]],
       skip(context, byte_size(context.rest) - byte_size(rest))}
    else
      _ -> error
    end
  end

  # Older render tags accept dynamic names and named arguments such as
  # 123a. Only try the legacy grammar when the built-in tag is enabled.
  defp legacy_render(context, error) do
    with true <- context.opts[:mg_syntax],
         true <- Solid.Tag.enabled?("render", Solid.Tags.RenderTag, context),
         {:ok, data, rest, _, _, _} <- Solid.Parser.Legacy.render(context.rest) do
      loc = %Loc{line: context.line, column: context.column}
      tag = Solid.Tags.RenderTag.from_mg(loc, data)
      {:ok, [tag], skip(context, byte_size(context.rest) - byte_size(rest))}
    else
      _ -> error
    end
  end
end
