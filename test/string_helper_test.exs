defmodule Solid.StringHelperTest do
  use ExUnit.Case, async: true

  alias Solid.StringHelper

  test "ASCII paths preserve String semantics at Unicode, invalid byte and CRLF boundaries" do
    for n <- 0..32, suffix <- ["", "abc", "\r\nend", "e\u0301x", "🇪🇸", "👩‍🚀", "áßİ", <<255, 0>>] do
      text = String.duplicate("x", n) <> suffix
      assert StringHelper.grapheme_length(text) == String.length(text)
      assert StringHelper.capitalize(text) == String.capitalize(text)
      assert StringHelper.upcase(text) == String.upcase(text)
      assert StringHelper.downcase(text) == String.downcase(text)

      for offset <- [-100, -2, -1, 0, n - 1, n, n + 1, 100], count <- [0, 1, 3, 100] do
        assert StringHelper.slice(text, offset, count) == String.slice(text, offset, count)
      end
    end
  end

  test "concat returns the same text below and above its size limit" do
    for a <- 0..70, b <- [0, 1, 32, 64, 65] do
      {a, b} = {String.duplicate("a", a), String.duplicate("\xFF", b)}
      assert StringHelper.concat(a, b) == a <> b
    end
  end

  test "case conversion respects word boundaries, spaces and every possible byte" do
    for offset <- 0..28, byte <- 0..255 do
      prefix = binary_part(String.duplicate("a-z 123", 4), 0, offset)
      text = prefix <> <<byte>>
      assert StringHelper.capitalize(text) == String.capitalize(text)
      assert StringHelper.upcase(text) == String.upcase(text)
      assert StringHelper.downcase(text) == String.downcase(text)
    end
  end
end
