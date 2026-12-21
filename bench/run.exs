# Benchee suite for Solid, driven by the template fixtures in `bench/fixtures`.
#
#     mix run bench/run.exs
#
# Each fixture becomes one Benchee job, measured twice: once for `Solid.parse/2`
# and once for `Solid.render/3` on the already-parsed template.
#
# Environment variables:
#
#   ONLY=004,005    only run the listed fixtures (default: all fixtures)
#   WARMUP=1        warmup seconds per job (default: 1)
#   TIME=3          measurement seconds per job (default: 3)
#   MEMORY=1        memory measurement seconds per job, 0 to skip (default: 1)
#   PARTIALS=memory  load sources from disk (default), memory, or cached (parsed)
#   BASELINE=path   compare renders against a second dev build (see README)
#   BASELINE_PARTIALS=disk   compare partial modes, using this build unless BASELINE is set

Code.require_file("support.exs", __DIR__)

root = Path.join(__DIR__, "fixtures")
mode = System.get_env("PARTIALS", "disk")
baseline = System.get_env("BASELINE")
baseline_mode = System.get_env("BASELINE_PARTIALS")

seconds = fn name, default ->
  name |> System.get_env(default) |> Float.parse() |> elem(0)
end

only =
  case System.get_env("ONLY") do
    nil -> nil
    csv -> String.split(csv, ",", trim: true)
  end

fixtures =
  root
  |> File.ls!()
  |> Enum.sort()
  |> Enum.filter(&File.dir?(Path.join(root, &1)))
  |> Enum.filter(fn name -> is_nil(only) or name in only end)
  |> Enum.map(fn name ->
    dir = Path.join(root, name)
    template_dir = Path.join(dir, "templates")
    opts = Bench.FileSystem.options(template_dir, mode)
    {file_system, instance} = opts[:file_system]
    {:ok, source} = file_system.read_template_file("index.liquid", instance)
    data = dir |> Path.join("data.json") |> File.read!() |> Jason.decode!()

    {name, source, data, opts}
  end)

if fixtures == [], do: Mix.raise("no matching fixtures in #{root}")

# Fail before timing if the current build has lost support for a fixture or
# one of its partials. Solid.render!/3 can otherwise hide non-strict errors.
Enum.each(fixtures, fn {name, source, data, opts} ->
  template = Solid.parse!(source, opts)

  case Solid.render(template, data, opts) do
    {:ok, _, []} -> :ok
    result -> Mix.raise("failed to render #{name}: #{inspect(result)}")
  end
end)

if baseline || baseline_mode do
  before = baseline_mode || mode
  current = Mix.Project.build_path()
  IO.puts("Partials: #{before} → #{mode}")

  pairs =
    for {name, source, data, opts} <- fixtures do
      old_opts =
        if before == mode do
          opts
        else
          Bench.FileSystem.options(Path.join([root, name, "templates"]), before)
        end

      {name, {source, data, old_opts}, {source, data, opts}}
    end

  Bench.Compare.run(pairs, baseline || current, current)
else
  IO.puts("Partials: #{mode}")

  opts_for = fn suite ->
    [
      title: suite,
      warmup: seconds.("WARMUP", "1"),
      time: seconds.("TIME", "3"),
      memory_time: seconds.("MEMORY", "1"),
      print: [fast_warning: false]
    ]
  end

  parse_jobs =
    Map.new(fixtures, fn {name, source, _data, opts} ->
      {name, fn -> Solid.parse!(source, opts) end}
    end)

  render_jobs =
    Map.new(fixtures, fn {name, source, data, opts} ->
      template = Solid.parse!(source, opts)
      {name, fn -> Solid.render!(template, data, opts) end}
    end)

  Benchee.run(parse_jobs, opts_for.("parse"))
  Benchee.run(render_jobs, opts_for.("render"))
end
