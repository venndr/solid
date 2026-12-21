Code.require_file("../../bench/support.exs", __DIR__)

defmodule Solid.BenchmarkFixturesTest do
  use ExUnit.Case, async: true

  for fixture <- ~w(001 002 005) do
    @fixture fixture

    test "benchmark fixture #{@fixture} renders the complete page" do
      dir = Path.expand("../../bench/fixtures/#{@fixture}", __DIR__)
      templates = Path.join(dir, "templates")
      data = dir |> Path.join("data.json") |> File.read!() |> Jason.decode!()
      page = templates |> Path.join("index.liquid") |> File.read!() |> Solid.parse!()
      options = Bench.FileSystem.options(templates, "memory")

      assert {:ok, output} = Solid.render(page, data, options)
      assert {:ok, ^output} = Solid.render(%{page | plan: nil}, data, options)

      assert {:ok, ^output} =
               Solid.render(page, data, Bench.FileSystem.options(templates, "prepared"))

      expected = File.read!(Path.join(dir, "expected_result.txt"))
      assert IO.iodata_to_binary(output) == reference(@fixture, expected)
    end
  end

  # The upstream HTML snapshots have a final newline absent from the source
  # and were recorded in 2025. The templates use "now" for the copyright year.
  defp reference(name, expected) when name in ["001", "002"] do
    expected
    |> String.replace("&copy; 2025 ", "&copy; #{Date.utc_today().year} ")
    |> String.replace_suffix("</html>\n", "</html>")
  end

  defp reference(_, expected), do: expected
end
