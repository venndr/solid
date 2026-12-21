defmodule Bench.FileSystem do
  @moduledoc """
  Reads partials verbatim from `<root>/<name>`.

  The fixtures reference partials by their full file name (e.g.
  `{% render "snippet.liquid" %}`), which `Solid.LocalFileSystem` rejects
  because of the dot in the name.
  """
  @behaviour Solid.FileSystem

  @impl true
  def read_template_file(name, root) do
    case File.read(Path.join(root, name)) do
      {:ok, contents} ->
        {:ok, contents}

      {:error, reason} ->
        {:error, %Solid.FileSystem.Error{reason: "#{name}: #{:file.format_error(reason)}"}}
    end
  end
end

defmodule Bench.Compare do
  @moduledoc false

  # Isolate each build (including consolidated protocols) in its own local
  # BEAM. Alternate the order so changes in host load affect both builds.
  def run(fixtures, baseline, candidate) do
    before = start(baseline)
    current = start(candidate)

    try do
      for {name, _, _, _} = fixture <- fixtures do
        {:ok, new_output, new_n} = warmup(current, fixture)

        case warmup(before, fixture) do
          {:ok, ^new_output, old_n} ->
            compare(name, fixture, before, current, old_n, new_n)

          {:ok, _, _} ->
            raise("different render results for #{name}")

          {:error, error} ->
            # Some revisions predate include. Keep measuring the current
            # renderer, without claiming a speedup for missing functionality.
            samples = for _ <- 1..21, do: sample(current, fixture, new_n)
            reason = error |> Exception.message() |> String.split("\n", parts: 2) |> hd()
            IO.puts("#{name}   #{median(samples)} µs/render   (no baseline: #{reason})")
        end
      end
    after
      :peer.stop(before)
      :peer.stop(current)
    end
  end

  defp compare(name, fixture, before, current, old_n, new_n) do
    pairs =
      for round <- 1..21 do
        if rem(round, 2) == 1 do
          {sample(before, fixture, old_n), sample(current, fixture, new_n)}
        else
          new = sample(current, fixture, new_n)
          {sample(before, fixture, old_n), new}
        end
      end

    {old, new} = Enum.unzip(pairs)
    ratios = Enum.map(pairs, fn {a, b} -> a / b end)
    IO.puts("#{name}   #{median(old)} → #{median(new)} µs/render   #{median(ratios)}×")
  end

  defp start(build) do
    build = Path.expand(build)

    unless File.regular?(Path.join(build, "lib/solid/ebin/solid.app")),
      do: raise("missing Solid build in #{build}")

    paths =
      [:elixir, :logger, :eex]
      |> Enum.map(&Path.join(:code.lib_dir(&1), "ebin"))
      |> Enum.concat(Path.wildcard(Path.join(build, "lib/*/ebin")))
      |> Enum.concat([Path.join(build, "lib/solid/consolidated")])
      |> Enum.map(&to_charlist/1)

    args = [~c"+S", ~c"1:1", ~c"+sbwt", ~c"none", ~c"-pa" | paths]
    {:ok, peer, _} = :peer.start_link(%{connection: :standard_io, args: args})
    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:solid])
    :peer.call(peer, Code, :require_file, [__ENV__.file])
    peer
  end

  defp warmup(peer, fixture) do
    with {:ok, output, _} <- :peer.call(peer, __MODULE__, :batch, [fixture, 100], :infinity) do
      time = sample(peer, fixture, 200)
      {:ok, output, max(1, round(20_000 / time))}
    end
  end

  defp sample(peer, fixture, n) do
    {:ok, _, time} = :peer.call(peer, __MODULE__, :batch, [fixture, n], :infinity)
    time
  end

  defp median(values),
    do: values |> Enum.sort() |> Enum.at(div(length(values), 2)) |> Float.round(2)

  # Runs on a worker. Parsing, result verification and IPC are outside the timer.
  def batch({_, source, data, opts}, n) do
    with {:ok, template} <- Solid.parse(source, opts) do
      output = Solid.render(template, data, opts)
      :erlang.garbage_collect()
      {time, _} = :timer.tc(fn -> render(template, data, opts, n) end, :nanosecond)
      {:ok, output, time / n / 1_000}
    end
  end

  defp render(_, _, _, 0), do: :ok

  defp render(template, data, opts, n) do
    Solid.render!(template, data, opts)
    render(template, data, opts, n - 1)
  end
end
