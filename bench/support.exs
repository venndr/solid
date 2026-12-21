defmodule Bench.PartialCache do
  @moduledoc false
  @behaviour Solid.Caching

  # The fixture set is fixed for the lifetime of this benchmark VM. Keep
  # parsed partials available to Benchee's separate memory measurement processes.
  @impl true
  def get(key), do: :persistent_term.get({__MODULE__, key}, {:error, :not_found})

  @impl true
  def put(key, template), do: :persistent_term.put({__MODULE__, key}, {:ok, template})
end

defmodule Bench.FileSystem do
  @moduledoc """
  Reads partials from a fixture directory or a preloaded map of sources.

  The fixtures reference partials by their full file name (e.g.
  `{% render "snippet.liquid" %}`), which `Solid.LocalFileSystem` rejects
  because of the dot in the name.
  """
  @behaviour Solid.FileSystem
  # The worker running an older baseline loads this module for its read callback.
  @compile {:no_warn_undefined, {Solid.FileSystem, :prepare, 1}}

  def options(root, "disk"), do: [file_system: {__MODULE__, root}]

  def options(root, "memory"), do: [file_system: {__MODULE__, sources(root)}]

  def options(root, "cached"),
    do: [cache_module: Bench.PartialCache, file_system: {__MODULE__, sources(root)}]

  def options(root, "prepared") do
    unless Code.ensure_loaded?(Solid.FileSystem) and
             function_exported?(Solid.FileSystem, :prepare, 1) do
      raise "this build cannot prepare partials, use BASELINE_PARTIALS=memory"
    end

    [file_system: {__MODULE__, Solid.FileSystem.prepare(sources(root))}]
  end

  def options(_, mode) do
    raise ArgumentError,
          "expected disk, memory, prepared or cached for partials, got #{inspect(mode)}"
  end

  def sources(root) do
    root
    |> Path.join("**/*.liquid")
    |> Path.wildcard()
    |> List.delete(Path.join(root, "index.liquid"))
    |> Map.new(fn path -> {Path.relative_to(path, root), File.read!(path)} end)
  end

  # Older MG file systems return bare sources. Each comparison peer
  # loads this module against its own version of Solid.
  @mg Code.ensure_loaded?(Solid.Parser.Base)
  defp file(source), do: if(@mg, do: source, else: {:ok, source})

  @impl true
  def read_template_file(name, files) when is_map(files) do
    name = if String.ends_with?(name, ".liquid"), do: name, else: name <> ".liquid"

    case Map.fetch(files, name) do
      {:ok, source} -> file(source)
      :error -> {:error, %Solid.FileSystem.Error{reason: "No such template '#{name}'"}}
    end
  end

  def read_template_file(name, root) do
    case File.read(Path.join(root, name)) do
      {:ok, contents} ->
        file(contents)

      {:error, reason} ->
        {:error, %Solid.FileSystem.Error{reason: "#{name}: #{:file.format_error(reason)}"}}
    end
  end
end

defmodule Bench.Compare do
  @moduledoc false

  # Isolate each build (including consolidated protocols) in its own local
  # BEAM. Alternate the order so changes in host load affect both builds.
  def run(fixtures, {baseline, before_mode}, {candidate, current_mode}) do
    before = start(baseline)
    current = start(candidate)

    try do
      for {name, source, data, root} <- fixtures do
        {new_output, sample_current} =
          case warmup(current, source, data, root, current_mode) do
            {:ok, {:ok, _, []} = output, sample} -> {output, sample}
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

    # The MG line leaves protocol implementations to the host app. A
    # dependency compiled by itself doesn't have those matchers yet.
    mg = File.regular?(Path.join(build, "lib/solid/ebin/Elixir.Solid.Parser.Base.beam"))
    consolidated = if mg, do: [], else: [Path.join(build, "lib/solid/consolidated")]

    paths =
      [:elixir, :logger, :eex]
      |> Enum.map(&Path.join(:code.lib_dir(&1), "ebin"))
      |> Enum.concat(Path.wildcard(Path.join(build, "lib/*/ebin")))
      |> Enum.concat(consolidated)
      |> Enum.map(&to_charlist/1)

    args = [~c"+S", ~c"1:1", ~c"+sbwt", ~c"none", ~c"-pa" | paths]
    {:ok, peer, _} = :peer.start_link(%{connection: :standard_io, args: args})
    # Inherited ERL_FLAGS can override the command-line scheduler count.
    :peer.call(peer, :erlang, :system_flag, [:schedulers_online, 1])
    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:solid])
    :peer.call(peer, Code, :require_file, [__ENV__.file], :infinity)

    if mg do
      :peer.call(
        peer,
        Code,
        :eval_string,
        [
          """
          defmodule Bench.Matchers do
            use Solid, delegates: false
          end

          {:ok, binary} = Protocol.consolidate(Solid.Matcher, [Any, Map, List, Atom, BitString, Tuple])
          {:module, Solid.Matcher} = :code.load_binary(Solid.Matcher, ~c"consolidated", binary)
          """
        ],
        :infinity
      )
    end

    peer
  end

  defp warmup(peer, source, data, root, mode) do
    # Prepare each map with that worker's version of Solid before timing.
    opts = :peer.call(peer, Bench.FileSystem, :options, [root, mode], :infinity)
    opts = legacy_parser(peer, source, opts)
    fixture = {source, data, opts}

    with {:ok, output, _} <- :peer.call(peer, __MODULE__, :batch, [fixture, 100], :infinity) do
      time = sample(peer, fixture, 200)
      n = max(1, round(20_000 / time))
      {:ok, output, fn -> sample(peer, fixture, n) end}
    end
  end

  # Only an MG build older than v0.20.0-mg needs an application include
  # tag. Upstream releases without include are reported as unsupported.
  defp legacy_parser(peer, source, opts) do
    if String.contains?(source, "{% include ") and
         :peer.call(peer, Code, :ensure_loaded?, [Solid.Parser.Base]) and
         not :peer.call(peer, Code, :ensure_loaded?, [Solid.Tag.Include]) do
      :peer.call(peer, Code, :require_file, [Path.join(__DIR__, "legacy_include.exs")], :infinity)
      Keyword.put(opts, :parser, Bench.LegacyParser)
    else
      opts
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
      output = normalize(Solid.render(template, data, opts))

      :erlang.garbage_collect()
      start = System.monotonic_time(:nanosecond)
      render(template, data, opts, n)
      elapsed = System.monotonic_time(:nanosecond) - start
      {:ok, output, elapsed / n / 1_000}
    end
  end

  # Workers can load either the upstream or the MG result contract.
  @doc false
  def normalize({:ok, text}), do: {:ok, IO.chardata_to_string(text), []}
  def normalize({:ok, text, errors}), do: {:ok, IO.iodata_to_binary(text), errors}
  def normalize(error), do: error

  defp render(_, _, _, 0), do: :ok

  defp render(template, data, opts, n) do
    Solid.render!(template, data, opts)
    render(template, data, opts, n - 1)
  end
end
