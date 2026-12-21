defmodule Solid.DateFormat do
  @moduledoc false

  # The OS may check the local time zone on every conversion. Share each
  # numeric field for exactly one second, including across request workers.
  # Each atomic word has a Unix second in the upper bits and a one-based
  # field value in the low 16 bits. A zero slot is always a miss.
  @clock_key {__MODULE__, :local_fields}
  @fields [year: "%Y", month: "%m", day: "%d", hour: "%H", minute: "%M", second: "%S"]
  @formats Keyword.values(@fields)
  defguard numeric_format?(format) when format in @formats

  @on_load :init_clock
  defp init_clock do
    if :persistent_term.get(@clock_key, nil) == nil,
      do: :persistent_term.put(@clock_key, :atomics.new(length(@fields), []))

    :ok
  end

  @compile {:inline, local_value: 2, two_digits: 1}
  defp local_value(slot, second) do
    clock = :persistent_term.get(@clock_key)
    stamp = Bitwise.bsl(second, 16)

    case :atomics.get(clock, slot) - stamp do
      n when n in 1..10_000 -> n - 1
      _ -> load_field(clock, slot, second, stamp)
    end
  end

  defp load_field(clock, slot, second, stamp) do
    {{y, m, d}, {h, min, s}} = :calendar.system_time_to_local_time(second, :second)
    value = elem({y, m, d, h, min, s}, slot - 1)
    :atomics.put(clock, slot, stamp + value + 1)
    value
  end

  def local_field("%Y", second) do
    year = local_value(1, second)

    if year >= 1000,
      do: Integer.to_string(year),
      else: String.pad_leading(Integer.to_string(year), 4, "0")
  end

  for {{_, format}, slot} <- Enum.with_index(tl(@fields), 2) do
    def local_field(unquote(format), second), do: two_digits(local_value(unquote(slot), second))
  end

  defp two_digits(n), do: <<?0 + div(n, 10), ?0 + rem(n, 10)>>

  # A single numeric field needs no formatter options or directive parsing.
  def strftime(%{year: year}, "%Y") when year in 1000..9999, do: Integer.to_string(year)

  for {field, format} <- tl(@fields) do
    def strftime(%{unquote(field) => n}, unquote(format)) when n in 0..99, do: two_digits(n)
  end

  def strftime(date, format) do
    Calendar.strftime(date, format)
  end

  # Ordinary strftime directives have neither a width nor a Liquid
  # extension. Skip both regular expressions for those formats. Route
  # every flag, digit and unknown directive through the full checks.
  def calendar_format?(<<"%", c, rest::binary>>) when c in ~c"%aAbBcdDeFhHIjmMpPrRsStuUwWxXyYzZ",
    do: calendar_format?(rest)

  def calendar_format?(<<"%", _::binary>>), do: false
  def calendar_format?(<<_, rest::binary>>), do: calendar_format?(rest)
  def calendar_format?(<<>>), do: true

  # `Calendar.strftime/2` pads a directive such as `%10d` to whatever width it is given, one
  # character at a time, so a huge width takes seconds and gigabytes. A width has no leading
  # zero (`0` is a flag), so more than 4 digits is always too large. `%%` is a literal `%`, so
  # digits after it are text.
  @date_max_width 1000

  def width_too_large?(format) do
    ~r/%%|%[-_0^#]*(\d+)/
    |> Regex.scan(format, capture: :all_but_first)
    |> Enum.any?(fn
      [width] -> byte_size(width) > 4 or String.to_integer(width) > @date_max_width
      [] -> false
    end)
  end
end
