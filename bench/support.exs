defmodule Bench.FileSystem do
  @moduledoc false
  @behaviour Solid.FileSystem
  @compile {:no_warn_undefined, {Solid.FileSystem, :prepare, 1}}

  def options(root, mode) do
    sources =
      Path.wildcard(Path.join(root, "*.liquid"))
      |> List.delete(Path.join(root, "index.liquid"))
      |> Map.new(&{Path.basename(&1), File.read!(&1)})

    files =
      case mode do
        "memory" -> sources
        "prepared" -> Solid.FileSystem.prepare(sources)
      end

    [file_system: {__MODULE__, files}]
  end

  @impl true
  def read_template_file(name, files) do
    key = if String.ends_with?(name, ".liquid"), do: name, else: name <> ".liquid"
    Map.fetch!(files, key)
  end
end

defmodule Bench.Compare do
  @moduledoc false

  # Isolate each build (including its own opt-in matchers) in its own local
  # BEAM. Alternate the order so changes in host load affect both builds.
  def run(fixtures, {baseline, before_mode}, {candidate, current_mode}) do
    before = start(baseline)
    current = start(candidate)

    try do
      for {name, source, data, root} <- fixtures do
        {new_output, sample_current} =
          case warmup(current, source, data, root, current_mode) do
            {:ok, {:ok, _} = output, sample} -> {output, sample}
            {:ok, result, _} -> raise "failed to render #{name}: #{inspect(result)}"
            {:error, error} -> raise "failed to parse #{name}: #{Exception.message(error)}"
          end

        case warmup(before, source, data, root, before_mode) do
          {:ok, ^new_output, sample_before} ->
            compare(name, sample_before, sample_current)

          {:ok, _, _} ->
            raise("different render results for #{name}")

          {:error, error} ->
            # Some revisions predate include. Keep measuring the current
            # renderer, without claiming a speedup for missing functionality.
            samples = for _ <- 1..21, do: sample_current.()
            reason = error |> Exception.message() |> String.split("\n", parts: 2) |> hd()
            IO.puts("#{name}   #{median(samples)} µs/render   (no baseline: #{reason})")
        end
      end
    after
      :peer.stop(before)
      :peer.stop(current)
    end
  end

  defp compare(name, sample_before, sample_current) do
    pairs =
      for round <- 1..21 do
        if rem(round, 2) == 1 do
          {sample_before.(), sample_current.()}
        else
          new = sample_current.()
          {sample_before.(), new}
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
      |> Enum.map(&to_charlist/1)

    args = [~c"+S", ~c"1:1", ~c"+sbwt", ~c"none", ~c"-pa" | paths]
    {:ok, peer, _} = :peer.start_link(%{connection: :standard_io, args: args})
    # Inherited ERL_FLAGS can override the command-line scheduler count.
    :peer.call(peer, :erlang, :system_flag, [:schedulers_online, 1])
    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:solid])
    :peer.call(peer, Code, :require_file, [__ENV__.file], :infinity)

    :peer.call(
      peer,
      Code,
      :eval_string,
      ["defmodule Bench.Matchers do use Solid, delegates: false end"],
      :infinity
    )

    peer
  end

  defp warmup(peer, source, data, root, mode) do
    # Prepare each map with that worker's version of Solid before timing.
    opts = :peer.call(peer, Bench.FileSystem, :options, [root, mode], :infinity)

    opts =
      if String.contains?(source, "{% include ") and
           not :peer.call(peer, Code, :ensure_loaded?, [Solid.Tag.Include]) do
        unless :peer.call(peer, Code, :ensure_loaded?, [Bench.LegacyParser]) do
          :peer.call(
            peer,
            Code,
            :require_file,
            [Path.join(__DIR__, "legacy_include.exs")],
            :infinity
          )
        end

        IO.puts("Using the legacy custom include on this build.")
        Keyword.put(opts, :parser, Bench.LegacyParser)
      else
        opts
      end

    fixture = {source, data, opts}

    with {:ok, output, _} <- :peer.call(peer, __MODULE__, :batch, [fixture, 100], :infinity) do
      time = sample(peer, fixture, 200)
      n = max(1, round(20_000 / time))
      {:ok, output, fn -> sample(peer, fixture, n) end}
    end
  end

  defp sample(peer, fixture, n) do
    {:ok, _, time} = :peer.call(peer, __MODULE__, :batch, [fixture, n], :infinity)
    time
  end

  defp median(values),
    do: values |> Enum.sort() |> Enum.at(div(length(values), 2)) |> Float.round(2)

  # Entry template parsing, result verification and IPC are outside the timer.
  # Any work to load and parse partials is included in each render.
  def batch({source, data, opts}, n) do
    with {:ok, template} <- Solid.parse(source, opts) do
      output = Solid.render(template, data, opts)
      :erlang.garbage_collect()
      start = System.monotonic_time(:nanosecond)
      render(template, data, opts, n)
      elapsed = System.monotonic_time(:nanosecond) - start
      {:ok, output, elapsed / n / 1_000}
    end
  end

  defp render(_, _, _, 0), do: :ok

  defp render(template, data, opts, n) do
    Solid.render!(template, data, opts)
    render(template, data, opts, n - 1)
  end
end
