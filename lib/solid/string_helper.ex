defmodule Solid.StringHelper do
  @moduledoc false

  import Bitwise, only: [band: 2, bor: 2, bxor: 2, bsr: 2]

  def grapheme_length(string) do
    if ascii?(string), do: byte_size(string), else: String.length(string)
  end

  def slice(string, offset, length) do
    size = byte_size(string)
    # Check one byte past the slice. A combining mark after the last ASCII
    # character would otherwise be cut off. Negative offsets count from the end.
    prefix =
      if offset >= 0 and offset + length < size,
        do: binary_part(string, 0, offset + length + 1),
        else: string

    if ascii?(prefix) do
      start = if offset < 0, do: max(0, size + offset), else: min(size, offset)
      binary_part(string, start, min(length, size - start))
    else
      String.slice(string, offset, length)
    end
  end

  @high_bits 0x80_80_80_80_80_80_80
  @ones 0x01_01_01_01_01_01_01

  def upcase(value) do
    ascii_case(value, (128 - ?a) * @ones, (127 - ?z) * @ones, <<>>) || String.upcase(value)
  end

  def downcase(value) do
    ascii_case(value, (128 - ?A) * @ones, (127 - ?Z) * @ones, <<>>) || String.downcase(value)
  end

  # Adding (128 - low) sets each high bit at the first letter. Adding
  # (127 - high) does the same just after the last letter. The XOR marks
  # only letters in that range. No byte carries into its neighbour on ASCII.
  @compile {:inline, toggle: 3}
  defp toggle(word, start, stop) do
    letters = band(bxor(word + start, word + stop), @high_bits)
    bxor(word, bsr(letters, 2))
  end

  defp ascii_case(<<a::56, b::56, rest::binary>>, start, stop, acc)
       when band(bor(a, b), @high_bits) == 0 do
    ascii_case(
      rest,
      start,
      stop,
      <<acc::binary, toggle(a, start, stop)::56, toggle(b, start, stop)::56>>
    )
  end

  defp ascii_case(<<word::56, rest::binary>>, start, stop, acc) when band(word, @high_bits) == 0,
    do: ascii_case(rest, start, stop, <<acc::binary, toggle(word, start, stop)::56>>)

  defp ascii_case(<<>>, _, _, acc), do: acc

  # A fixed-width match keeps the last partial word in a register.
  for bits <- [8, 16, 24, 32, 40, 48] do
    defp ascii_case(<<word::size(unquote(bits))>>, start, stop, acc)
         when band(word, @high_bits) == 0,
         do: <<acc::binary, toggle(word, start, stop)::size(unquote(bits))>>
  end

  defp ascii_case(_, _, _, _), do: nil

  def capitalize(<<head, tail::binary>> = string) when head < 128 do
    if lowercase_ascii?(tail) do
      if head in ?a..?z, do: <<head - 32, tail::binary>>, else: string
    else
      String.capitalize(string)
    end
  end

  def capitalize(string), do: String.capitalize(string)

  @spaces 0x20_20_20_20_20_20_20
  @lower_a 0x61_61_61_61_61_61_61

  defp lowercase_ascii?(<<chunk::56, rest::binary>>)
       when band(bor(chunk, chunk - @lower_a), @high_bits) == 0,
       do: lowercase_ascii?(rest)

  defp lowercase_ascii?(<<c, rest::binary>>) when c < 128 and c not in ?A..?Z,
    do: lowercase_ascii?(rest)

  defp lowercase_ascii?(<<>>), do: true
  defp lowercase_ascii?(_), do: false

  # Check seven bytes at a time (a small integer on the BEAM). The high bits
  # detect non-ASCII bytes, and subtracting a space sets a high bit for any
  # control byte. Check controls individually because CRLF is one grapheme.
  defp ascii?(<<a::56, b::56, rest::binary>>)
       when band(bor(bor(a, a - @spaces), bor(b, b - @spaces)), @high_bits) == 0,
       do: ascii?(rest)

  defp ascii?(<<chunk::56, rest::binary>>)
       when band(bor(chunk, chunk - @spaces), @high_bits) == 0,
       do: ascii?(rest)

  defp ascii?(<<c, rest::binary>>) when c < 128 and c != ?\r, do: ascii?(rest)
  defp ascii?(<<>>), do: true
  defp ascii?(_), do: false
end
