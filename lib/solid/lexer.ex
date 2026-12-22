defmodule Solid.Lexer do
  @moduledoc """
  Lexer module for Solid. It is responsible for tokenizing the input text inside an object or a tag.
  """

  alias Solid.ParserContext

  @type operator :: :== | :!= | :> | :>= | :< | :<= | :<> | :contains
  @type special ::
          :dot
          | :pipe
          | :open_round
          | :close_round
          | :open_square
          | :close_square
          | :colon
          | :comma
          | :assignment
  @type line :: pos_integer
  @type column :: pos_integer
  @type token ::
          {:string, loc, binary, ?' | ?"}
          | {:integer, loc, integer}
          | {:float, loc, float | Decimal.t() | %Solid.Literal.Float{}}
          | {special, loc}
          | {:comparison, loc, operator}
          | {:identifier, loc, binary}
          | {:end, loc}
  @type tokens :: [token]
  @type loc :: %{line: line, column: column}

  # Whitespace as bytes (integers): matching a byte and comparing against
  # integers is much cheaper than extracting a binary-size(1) sub-binary and
  # comparing it against a list of strings.
  @whitespace_bytes ~c" \f\r\t\v"
  @whitespace_nl_bytes ~c" \f\r\t\v\n"

  @compile {:inline, drop_trim_marker: 2, build_loc: 2, object_end: 5, tag_end: 5}

  # Assignment targets and loop sources allow numeric prefixes in MG.
  # Keep the original bytes until their role is known.
  defp syntax(context, role), do: if(context.opts[:mg_syntax], do: role, else: :liquid)

  @doc "Tokenize the input text inside an object"
  @spec tokenize_object(ParserContext.t()) ::
          {:ok, tokens, ParserContext.t()}
          | {:error, reason :: binary, rest :: binary, loc}
  def tokenize_object(%ParserContext{rest: "{{" <> text, line: line, column: column} = context) do
    {text, column} = drop_trim_marker(text, column + 2)

    with {:ok, tokens, text, line, column} <-
           tokenize(text, line, column, [], syntax(context, :object)) do
      object_end(text, line, column, tokens, context)
    end
  end

  @doc false
  @spec tokenize_object(binary, line, column) ::
          {:ok, tokens, binary, line, column} | {:error, binary, binary, loc}
  def tokenize_object(text, line, column) do
    context = %ParserContext{rest: text, line: line, column: column, mode: :normal}

    with {:ok, tokens, context} <- tokenize_object(context) do
      {:ok, tokens, context.rest, context.line, context.column}
    end
  end

  @doc "Tokenize the tag name for a tag"
  @spec tokenize_tag_start(ParserContext.t(), keyword) ::
          {:ok, tag_name :: binary, ParserContext.t()}
          | {:liquid_tag, ParserContext.t()}
          | {:end_liquid_tag, ParserContext.t()}
          | {:error, reason :: binary, rest :: binary, loc}
          | {:error, :not_expected_tag}
  def tokenize_tag_start(context, opts \\ []) do
    allowed_tag_names = Keyword.get(opts, :allowed_tag_names, [])

    if context.mode == :liquid_tag do
      do_tokenize_liquid_tag_entry_start(context, allowed_tag_names)
    else
      do_tokenize_tag_start(context, allowed_tag_names)
    end
  end

  defp do_tokenize_liquid_tag_entry_start(context, allowed_tag_names) do
    {text, line, column} = drop_all_whitespace(context.rest, context.line, context.column)

    case text do
      <<"-%}", rest::binary>> ->
        {rest, line, column} = drop_all_whitespace(rest, line, column + 3)
        {:end_liquid_tag, %{context | rest: rest, line: line, column: column}}

      <<"%}", rest::binary>> ->
        {:end_liquid_tag, %{context | mode: :normal, rest: rest, line: line, column: column + 2}}

      _ ->
        with {:ok, tag_name, text, line, column} <-
               tag_name_for_liquid_tag(text, line, column, []),
             true <- validate_tag_name(tag_name, allowed_tag_names) do
          {:ok, tag_name, %{context | rest: text, line: line, column: column}}
        else
          # Different tag name found
          false -> {:error, :not_expected_tag}
          error -> error
        end
    end
  end

  defp do_tokenize_tag_start(
         %ParserContext{rest: "{%" <> text, line: line, column: column} = context,
         allowed_tag_names
       ) do
    # The actual whitespace control is handled elsewhere
    {text, column} = drop_trim_marker(text, column + 2)
    {text, line, column} = drop_all_whitespace(text, line, column)

    with {:ok, tag_name, text, line, column} <-
           tag_name(text, line, column, allowed_tag_names, context),
         true <- validate_tag_name(tag_name, allowed_tag_names) do
      if tag_name == "liquid" do
        {:liquid_tag, %{context | rest: text, line: line, column: column}}
      else
        {:ok, tag_name, %{context | rest: text, line: line, column: column}}
      end
    else
      # Different tag name found
      false -> {:error, :not_expected_tag}
      error -> error
    end
  end

  defp do_tokenize_tag_start(_, _), do: {:error, :not_found}

  @doc "Tokenize the rest of the tag after the tag name"
  @spec tokenize_tag_end(ParserContext.t(), :tag | :assign | :for) ::
          {:ok, tokens, ParserContext.t()} | {:error, reason :: binary, rest :: binary, loc}
  def tokenize_tag_end(context, tag \\ :tag) do
    if context.mode == :liquid_tag do
      with {:ok, tokens, text, line, column} <-
             tokenize_for_liquid_tag(context.rest, context.line, context.column, []) do
        {:ok, tokens, %{context | rest: text, line: line, column: column}}
      end
    else
      with {:ok, tokens, text, line, column} <-
             tokenize(context.rest, context.line, context.column, [], syntax(context, tag)) do
        tag_end(text, line, column, tokens, context)
      end
    end
  end

  @doc "Tokenize the input text as a complete tag"
  @spec tokenize_tag(ParserContext.t(), keyword) ::
          {:ok, tag_name :: binary, tokens, ParserContext.t()}
          | {:liquid_tag, ParserContext.t()}
          | {:end_liquid_tag, ParserContext.t()}
          | {:error, reason :: binary, rest :: binary, loc}
          | {:error, :not_expected_tag}
  def tokenize_tag(context, opts \\ []) do
    with {:ok, tag_name, context} <- tokenize_tag_start(context, opts),
         {:ok, tokens, context} <- tokenize_tag_end(context) do
      {:ok, tag_name, tokens, context}
    end
  end

  defp validate_tag_name(_tag_name, []), do: true

  defp validate_tag_name(tag_name, allowed_tag_names) do
    Enum.member?(allowed_tag_names, tag_name)
  end

  # Inline comments allow arbitrary text immediately after the #.
  defp tag_name("#" <> text, line, column, _, _), do: {:ok, "#", text, line, column + 1}

  defp tag_name(text, line, column, allowed, context) do
    case tag_name_end(text, 0) do
      0 ->
        {:error, "Empty tag name", text, build_loc(line, column)}

      len ->
        name = block_name(binary_part(text, 0, len), allowed, context)
        size = byte_size(name)
        rest = binary_part(text, size, byte_size(text) - size)
        {:ok, name, rest, line, column + size}
    end
  end

  # Branch delimiters are recognized by the enclosing block, before
  # ordinary tag dispatch. Never split the name of a registered tag.
  defp block_name(name, [], _), do: name

  for branch <- ["elsif", "when"] do
    defp block_name(unquote(branch) <> tail = name, allowed, context) when tail != "" do
      if context.opts[:mg_syntax] && unquote(branch) in allowed &&
           !Map.has_key?(context.tags || Solid.Tag.default_tags(), name),
         do: unquote(branch),
         else: name
    end
  end

  defp block_name(name, _, _), do: name

  # A tag name is a contiguous slice ending at `%}`/`}}` (optionally with a
  # leading `-` whitespace-control marker) or the first whitespace byte, so we
  # just count its byte length and let the caller slice it out with binary_part/3.
  defp tag_name_end(text, len) do
    case text do
      <<c, ?}, _::binary>> when c in [?}, ?%] ->
        len

      <<"-", c, ?}, _::binary>> when c in [?}, ?%] ->
        len

      <<char, rest::binary>> when char not in @whitespace_nl_bytes ->
        tag_name_end(rest, len + 1)

      _ ->
        len
    end
  end

  # Special case for inline comment. Only tag that does not enforce a space
  # after the tag name
  # {% #### valid inline comment %}
  defp tag_name_for_liquid_tag("#" <> text, line, column, []),
    do: {:ok, "#", text, line, column + 1}

  defp tag_name_for_liquid_tag(text, line, column, []) do
    case liquid_tag_name_end(text, 0) do
      0 ->
        case text do
          <<"\n", rest::binary>> -> {:error, "Empty tag name", rest, build_loc(line + 1, 1)}
          _ -> {:error, "Empty tag name", text, build_loc(line, column)}
        end

      len ->
        rest = binary_part(text, len, byte_size(text) - len)
        {:ok, binary_part(text, 0, len), rest, line, column + len}
    end
  end

  # Inside a `{% liquid %}` tag the terminators are `%}` or a newline (which ends
  # the individual sub-tag); otherwise the same contiguous-slice logic applies.
  defp liquid_tag_name_end(text, len) do
    case text do
      <<"%}", _::binary>> ->
        len

      <<"\n", _::binary>> ->
        len

      <<char, rest::binary>> when char not in @whitespace_bytes ->
        liquid_tag_name_end(rest, len + 1)

      _ ->
        len
    end
  end

  # Match punctuation as bytes. Extracting a binary to test a guard would
  # allocate even on the much more common identifier and whitespace paths.
  @comparison_operators (for op <- [:==, :!=, :<>, :<=, :>=], into: %{} do
                           <<bytes::16>> = Atom.to_string(op)
                           {bytes, op}
                         end)

  @special_mapping %{
    ?. => :dot,
    ?| => :pipe,
    ?[ => :open_square,
    ?] => :close_square,
    ?( => :open_round,
    ?) => :close_round,
    ?: => :colon,
    ?, => :comma,
    ?= => :assignment
  }

  defp tokenize(text, line, column, acc, syntax) do
    case text do
      # End of object or tag
      <<c, ?}, _::binary>> when c in [?}, ?%] ->
        acc = [{:end, build_loc(line, column)} | acc]
        {:ok, Enum.reverse(acc), text, line, column}

      # End of object or tag with a possible whitespace control marker
      <<"-", c, ?}, _::binary>> when c in [?}, ?%] ->
        {acc, text, column} = trailing_dash(acc, text, line, column, syntax)
        {:ok, Enum.reverse([{:end, build_loc(line, column)} | acc]), text, line, column}

      # Whitespace
      <<c, rest::binary>> when c in @whitespace_bytes ->
        tokenize(rest, line, column + 1, acc, syntax)

      # Newline
      <<"\n", rest::binary>> ->
        tokenize(rest, line + 1, 1, acc, syntax)

      # Comparison operators (two characters)
      <<operator::16, rest::binary>> when is_map_key(@comparison_operators, operator) ->
        acc = [
          {:comparison, build_loc(line, column), Map.fetch!(@comparison_operators, operator)}
          | acc
        ]

        tokenize(rest, line, column + 2, acc, syntax)

      # MG reads a.0 as the string key "0", not the list index [0].
      # Keep the original digits (including leading zeroes) and leave
      # both dots of a range delimiter for the range parser.
      <<".", digit, tail::binary>>
      when syntax != :liquid and (digit in ?0..?9 or digit == ?-) and
             elem(hd(acc), 0) in [:identifier, :close_square] ->
        len = field_length(tail, acc, syntax)
        field = binary_part(text, 1, len)
        rest = binary_part(text, len + 1, byte_size(text) - len - 1)
        dot = {:dot, build_loc(line, column)}
        key = {:identifier, build_loc(line, column + 1), field}
        tokenize(rest, line, column + len + 1, [key, dot | acc], syntax)

      # Special single-character tokens
      <<special, rest::binary>> when is_map_key(@special_mapping, special) ->
        acc = [{Map.fetch!(@special_mapping, special), build_loc(line, column)} | acc]
        tokenize(rest, line, column + 1, acc, syntax)

      # Comparison operators (single character)
      <<operator, rest::binary>> when operator in ~c"<>" ->
        acc = [{:comparison, build_loc(line, column), comparison_operator(operator)} | acc]
        tokenize(rest, line, column + 1, acc, syntax)

      # Single or double quotes
      <<quote_char, _::binary>> when quote_char in [?', ?"] ->
        with {:string, string_value, quotes, rest, end_line, end_column} <-
               tokenize_string(text, line, column) do
          acc = [{:string, build_loc(line, column), string_value, quotes} | acc]
          tokenize(rest, end_line, end_column, acc, syntax)
        end

      # Numbers
      <<"-", digit, after_digit::binary>> when digit in ?0..?9 ->
        tokenize_number(text, after_digit, 2, line, column, acc, syntax)

      <<digit, after_digit::binary>> when digit in ?0..?9 ->
        tokenize_number(text, after_digit, 1, line, column, acc, syntax)

      # Identifiers (special case for contains)
      <<letter, tail::binary>> when letter in ?a..?z or letter in ?A..?Z or letter == ?_ ->
        len = identifier_end(tail, 1)
        identifier = binary_part(text, 0, len)
        rest = binary_part(text, len, byte_size(text) - len)

        identifier_or_contains =
          case identifier do
            "contains" when syntax == :liquid -> {:comparison, build_loc(line, column), :contains}
            _ -> {:identifier, build_loc(line, column), identifier}
          end

        tokenize(rest, line, column + len, [identifier_or_contains | acc], syntax)

      # Empty string (end of input)
      "" ->
        {:error, "Tag or Object not properly terminated", "", %{line: line, column: column}}

      # Unexpected character
      _ ->
        {:error, "Unexpected character '#{String.first(text)}'", text,
         %{line: line, column: column}}
    end
  end

  defp tokenize_for_liquid_tag(text, line, column, acc) do
    case text do
      # End of liquid tag
      <<"%}", _rest::binary>> ->
        acc = [{:end, build_loc(line, column)} | acc]
        {:ok, Enum.reverse(acc), text, line, column}

      # End of liquid tag with whitespace control
      <<"-%}", _rest::binary>> ->
        acc = [{:end, build_loc(line, column)} | acc]
        {:ok, Enum.reverse(acc), text, line, column}

      # Whitespace
      <<c, rest::binary>> when c in @whitespace_bytes ->
        tokenize_for_liquid_tag(rest, line, column + 1, acc)

      # Newline means end of a tag when inside a liquid tag
      <<"\n", rest::binary>> ->
        acc = [{:end, build_loc(line, column)} | acc]
        {:ok, Enum.reverse(acc), rest, line + 1, 1}

      # Comparison operators (two characters)
      <<operator::16, rest::binary>> when is_map_key(@comparison_operators, operator) ->
        acc = [
          {:comparison, build_loc(line, column), Map.fetch!(@comparison_operators, operator)}
          | acc
        ]

        tokenize_for_liquid_tag(rest, line, column + 2, acc)

      # Special single-character tokens
      <<special, rest::binary>> when is_map_key(@special_mapping, special) ->
        acc = [{Map.fetch!(@special_mapping, special), build_loc(line, column)} | acc]
        tokenize_for_liquid_tag(rest, line, column + 1, acc)

      # Comparison operators (single character)
      <<operator, rest::binary>> when operator in ~c"<>" ->
        acc = [{:comparison, build_loc(line, column), comparison_operator(operator)} | acc]
        tokenize_for_liquid_tag(rest, line, column + 1, acc)

      # Single or double quotes
      <<quote_char, _::binary>> when quote_char in [?', ?"] ->
        with {:string, string_value, quotes, rest, end_line, end_column} <-
               tokenize_string(text, line, column) do
          acc = [{:string, build_loc(line, column), string_value, quotes} | acc]
          tokenize_for_liquid_tag(rest, end_line, end_column, acc)
        end

      # Numbers
      <<"-", digit, after_digit::binary>> when digit in ?0..?9 ->
        {type, len} = number_end(after_digit, 2)
        number = binary_part(text, 0, len)
        rest = binary_part(text, len, byte_size(text) - len)
        acc = [number_token(type, build_loc(line, column), number) | acc]
        tokenize_for_liquid_tag(rest, line, column + len, acc)

      <<digit, after_digit::binary>> when digit in ?0..?9 ->
        {type, len} = number_end(after_digit, 1)
        number = binary_part(text, 0, len)
        rest = binary_part(text, len, byte_size(text) - len)
        acc = [number_token(type, build_loc(line, column), number) | acc]
        tokenize_for_liquid_tag(rest, line, column + len, acc)

      # Identifiers (special case for contains)
      <<letter, tail::binary>> when letter in ?a..?z or letter in ?A..?Z or letter == ?_ ->
        len = identifier_end(tail, 1)
        identifier = binary_part(text, 0, len)
        rest = binary_part(text, len, byte_size(text) - len)

        identifier_or_contains =
          case identifier do
            "contains" -> {:comparison, build_loc(line, column), :contains}
            _ -> {:identifier, build_loc(line, column), identifier}
          end

        tokenize_for_liquid_tag(rest, line, column + len, [identifier_or_contains | acc])

      # Empty string (end of input)
      "" ->
        {:error, "Tag or Object not properly terminated", "", %{line: line, column: column}}

      # Unexpected character
      _ ->
        {:error, "Unexpected character '#{String.first(text)}'", text,
         %{line: line, column: column}}
    end
  end

  defp comparison_operator(?<), do: :<
  defp comparison_operator(?>), do: :>

  # Length-only tokens for interpolated partials. Reuse the ordinary
  # lexer rules without allocating a token or copying the remaining text.
  @doc false
  def identifier_size(<<c, rest::binary>>) when c in ?a..?z or c in ?A..?Z or c == ?_,
    do: identifier_end(rest, 1)

  def identifier_size(_), do: nil

  @doc false
  def quoted_size(<<quote, rest::binary>>) do
    case string_end(rest, quote, 1, 1, 0) do
      {:ok, len, 1, _} -> len
      _ -> nil
    end
  end

  # Count the byte length of the identifier at the front of the input. An
  # identifier is always a contiguous slice, so the caller grabs it with a single
  # `binary_part/3` instead of accumulating and reversing a byte buffer. `rest`
  # consumes a common run of four lowercase letters or underscores at once.
  defguardp lower_or_underscore(c) when c in ?a..?z or c == ?_

  defp identifier_end(<<a, b, c, d, rest::binary>>, len)
       when lower_or_underscore(a) and lower_or_underscore(b) and lower_or_underscore(c) and
              lower_or_underscore(d),
       do: identifier_end(rest, len + 4)

  defp identifier_end(rest, len) do
    case rest do
      <<char, rest::binary>>
      when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char == ?_ ->
        identifier_end(rest, len + 1)

      # Checking if the dash belongs to the whitespace control or the identifier
      <<"-", c, ?}, _::binary>> when c in [?}, ?%] ->
        len

      <<"-", rest::binary>> ->
        identifier_end(rest, len + 1)

      # A trailing `?` is part of the identifier
      <<"?", _::binary>> ->
        len + 1

      _ ->
        len
    end
  end

  # A number is a contiguous slice, so we count its byte length (noting whether a
  # `.digit` made it a float) and let the caller slice it out with binary_part/3.
  # `len` starts at the bytes the caller already matched (1 for a bare digit, 2
  # for a leading `-`).
  defp number_end(text, len, syntax \\ :liquid)

  defp number_end(<<digit, rest::binary>>, len, syntax) when digit in ?0..?9,
    do: number_end(rest, len + 1, syntax)

  # Only a digit after the dot makes it a float. Leave a range delimiter
  # or a field access for the surrounding expression.
  defp number_end(<<".0", digit, rest::binary>>, len, syntax)
       when syntax != :liquid and digit in ?0..?9,
       do: {:mg_float, number_end_float(rest, len + 3, true)}

  defp number_end(<<".", digit, rest::binary>>, len, syntax) when digit in ?0..?9,
    do: {:float, number_end_float(rest, len + 2, syntax != :liquid)}

  defp number_end(_text, len, _), do: {:integer, len}

  defp number_end_float(<<digit, rest::binary>>, len, exponent?) when digit in ?0..?9,
    do: number_end_float(rest, len + 1, exponent?)

  # MG accepted one optional exponent after the fractional part.
  defp number_end_float(<<e, sign, d, rest::binary>>, len, true)
       when e in [?e, ?E] and sign in [?+, ?-] and d in ?0..?9,
       do: number_end_float(rest, len + 3, false)

  defp number_end_float(<<e, d, rest::binary>>, len, true)
       when e in [?e, ?E] and d in ?0..?9,
       do: number_end_float(rest, len + 2, false)

  defp number_end_float(_text, len, _), do: len

  # In an MG condition, "contains1.2e+3" looks like a field path until
  # the parser splits off the operator. Keep the whole fractional token,
  # including a possible + in the exponent, for that decision.
  defp field_length(tail, [{:identifier, _, name}, previous | _], :tag)
       when elem(previous, 0) in [:identifier, :string, :integer, :float, :close_square] do
    len = identifier_end(tail, 1)
    if numeric_operator?(name), do: max(len, number_end_float(tail, 1, true)), else: len
  end

  defp field_length(tail, _, _), do: identifier_end(tail, 1)

  for op <- ["and", "or", "contains"] do
    defp numeric_operator?(unquote(op) <> n), do: match?({_, ""}, Integer.parse(n))
  end

  defp numeric_operator?(_), do: false

  # MG fields consume an adjacent dash as part of the name. A filter
  # name or a quoted/bracketed value leaves it for whitespace control.
  defp trailing_dash(
         [{:identifier, %{line: line, column: start} = loc, name} | rest] = acc,
         "-" <> tail = text,
         line,
         column,
         syntax
       )
       when syntax != :liquid and start + byte_size(name) == column do
    if field_end?(name, rest, syntax),
      do: {[{:identifier, loc, name <> "-"} | rest], tail, column + 1},
      else: {acc, text, column}
  end

  defp trailing_dash(acc, text, _, column, _), do: {acc, text, column}

  defp field_end?(_, [{:pipe, _} | _], _), do: false
  defp field_end?("reversed", _, :for), do: false

  defp field_end?(name, [previous | _], :tag)
       when elem(previous, 0) in [:identifier, :string, :integer, :float, :close_square],
       do: not numeric_operator?(name)

  defp field_end?(fraction, [{:dot, _}, {:identifier, _, name}, previous | _], :tag)
       when elem(previous, 0) in [:identifier, :string, :integer, :float, :close_square],
       do: not (numeric_operator?(name) and match?({_, ""}, Float.parse("0." <> fraction)))

  defp field_end?(_, _, _), do: true

  # Assignment targets and MG loop sources are field paths. Keep the
  # original digits of each key, including paths such as 01.2.3.
  defp tokenize_number(text, tail, prefix, line, column, acc, syntax) do
    {type, size} =
      if name_position?(syntax, acc),
        do: {:identifier, identifier_end(tail, prefix)},
        else: number_end(tail, prefix, syntax)

    <<number::binary-size(^size), rest::binary>> = text
    token = number_token(type, build_loc(line, column), number, syntax)
    tokenize(rest, line, column + size, [token | acc], syntax)
  end

  defp name_position?(:assign, []), do: true
  defp name_position?(:for, [{:identifier, _, "in"} | _]), do: true
  defp name_position?(_, _), do: false

  defp number_token(type, loc, text, syntax \\ :liquid)
  defp number_token(:identifier, loc, name, _), do: {:identifier, loc, name}
  defp number_token(:integer, loc, number, _), do: {:integer, loc, String.to_integer(number)}

  # Most floats have the same value in both modes. Only a negative zero
  # integer part or a leading fractional zero needs a second conversion.
  defp number_token(:float, loc, "-0" <> _ = number, syntax) when syntax != :liquid,
    do: number_token(:mg_float, loc, number, syntax)

  defp number_token(:float, loc, number, _), do: {:float, loc, to_float(number)}

  defp number_token(:mg_float, loc, number, _),
    do: {:float, loc, mg_float(number, to_float(number))}

  # MG parsed each side of the dot as an integer before joining them.
  # Strip zeroes as bytes so long fractions never need a bignum conversion.
  @doc false
  def mg_float(number, liquid) do
    [whole, fraction] = :binary.split(number, ".")

    integer =
      case whole do
        "-" <> digits -> if String.trim_leading(digits, "0") == "", do: "0", else: whole
        _ -> whole
      end

    decimal =
      case String.trim_leading(fraction, "0") do
        "" -> "0"
        <<e, _::binary>> = exponent when e in [?e, ?E] -> "0" <> exponent
        digits -> digits
      end

    if integer == whole and decimal == fraction do
      liquid
    else
      %Solid.Literal.Float{mg: to_float(integer <> "." <> decimal), liquid: liquid}
    end
  end

  defp to_float(number) do
    String.to_float(number)
  rescue
    ArgumentError ->
      sign = if String.starts_with?(number, "-"), do: -1, else: 1
      %Decimal{sign: sign, coef: :inf}
  end

  defp tokenize_string(<<quotes, rest::binary>> = text, line, column) do
    case string_end(rest, quotes, line, column + 1, 0) do
      {:ok, len, end_line, end_column} ->
        value = binary_part(rest, 0, len)
        # Drop the content and the closing quote from the remaining input.
        new_rest = binary_part(rest, len + 1, byte_size(rest) - len - 1)
        {:string, value, quotes, new_rest, end_line, end_column}

      {:error, reason} ->
        {:error, reason, text, %{line: line, column: column}}
    end
  end

  # String contents are copied verbatim (no escaping), so the value is a
  # contiguous slice between the quotes. Count its byte length while tracking
  # line/column for the location metadata.
  defp string_end(<<a, b, c, d, rest::binary>>, quotes, line, column, len)
       when a != quotes and b != quotes and c != quotes and d != quotes and
              a != ?\n and b != ?\n and c != ?\n and d != ?\n,
       do: string_end(rest, quotes, line, column + 4, len + 4)

  defp string_end(text, quotes, line, column, len) do
    case text do
      "" ->
        {:error, "String with #{[quotes]} not terminated"}

      <<"\n", rest::binary>> ->
        string_end(rest, quotes, line + 1, column, len + 1)

      <<^quotes, _rest::binary>> ->
        {:ok, len, line, column + 1}

      <<_c, rest::binary>> ->
        string_end(rest, quotes, line, column + 1, len + 1)
    end
  end

  defp tag_end(text, line, column, tokens, context) do
    case text do
      <<"-%}", rest::binary>> ->
        {:ok, tokens, trim_output(rest, line, column + 3, context)}

      <<"%}", rest::binary>> ->
        {:ok, tokens, %{context | rest: rest, line: line, column: column + 2}}

      _ ->
        {:error, "Tag not properly terminated", text, %{line: line, column: column}}
    end
  end

  defp object_end(text, line, column, tokens, context) do
    case text do
      <<"-}}", rest::binary>> ->
        {:ok, tokens, trim_output(rest, line, column + 3, context)}

      <<"}}", rest::binary>> ->
        {:ok, tokens, %{context | rest: rest, line: line, column: column + 2}}

      _ ->
        {:error, "Object not properly terminated", text, %{line: line, column: column}}
    end
  end

  # Both grammars trim these four bytes. At a vertical tab or form feed,
  # leave the additional Liquid-only trim for the next text or raw node.
  defp trim_output(<<"\n", rest::binary>>, line, _, context),
    do: trim_output(rest, line + 1, 1, context)

  defp trim_output(<<c, rest::binary>>, line, column, context) when c in ~c" \r\t",
    do: trim_output(rest, line, column + 1, context)

  defp trim_output(<<c, _::binary>> = text, line, column, context) when c in [?\v, ?\f] do
    {rest, end_line, end_column} = drop_all_whitespace(text, line, column)

    if context.opts[:mg_syntax] do
      %{
        context
        | rest: text,
          line: line,
          column: column,
          liquid_trim: byte_size(text) - byte_size(rest)
      }
    else
      %{context | rest: rest, line: end_line, column: end_column}
    end
  end

  defp trim_output(rest, line, column, context),
    do: %{context | rest: rest, line: line, column: column}

  defp build_loc(line, column), do: %{line: line, column: column}

  defp drop_trim_marker(<<"-", rest::binary>>, column), do: {rest, column + 1}
  defp drop_trim_marker(text, column), do: {text, column}

  defp drop_all_whitespace(<<"\n", rest::binary>>, line, _column) do
    drop_all_whitespace(rest, line + 1, 1)
  end

  defp drop_all_whitespace(<<c, rest::binary>>, line, column)
       when c in @whitespace_bytes do
    drop_all_whitespace(rest, line, column + 1)
  end

  defp drop_all_whitespace(rest, line, column), do: {rest, line, column}
end
