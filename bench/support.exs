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
        {old_output, old_n} = warmup(before, fixture)
        {new_output, new_n} = warmup(current, fixture)
        if old_output !== new_output, do: raise("different render results for #{name}")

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
    after
      :peer.stop(before)
      :peer.stop(current)
    end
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
    {output, _} = :peer.call(peer, __MODULE__, :batch, [fixture, 100])
    time = sample(peer, fixture, 200)
    {output, max(1, round(20_000 / time))}
  end

  defp sample(peer, fixture, n) do
    {_, time} = :peer.call(peer, __MODULE__, :batch, [fixture, n], :infinity)
    time
  end

  defp median(values),
    do: values |> Enum.sort() |> Enum.at(div(length(values), 2)) |> Float.round(2)

  # Runs on a worker. Parsing, result verification and IPC are outside the timer.
  def batch({_, source, data, opts}, n) do
    template = Solid.parse!(source, opts)
    output = Solid.render(template, data, opts)
    :erlang.garbage_collect()
    {time, _} = :timer.tc(fn -> render(template, data, opts, n) end, :nanosecond)
    {output, time / n / 1_000}
  end

  defp render(_, _, _, 0), do: :ok

  defp render(template, data, opts, n) do
    Solid.render!(template, data, opts)
    render(template, data, opts, n - 1)
  end
end
