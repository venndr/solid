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
#   ONLY=include    isolate single and repeated includes using the fixture partials
#   PARTIALS=memory  use disk (default), memory, prepared, or cached partials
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

pages =
  root
  |> File.ls!()
  |> Enum.sort()
  |> Enum.filter(&File.dir?(Path.join(root, &1)))
  |> Enum.map(&{&1, &1, nil})

# Use the same partials as the full pages. Exercise a list passed to a single
# include separately from an include invoked on each iteration of a loop.
includes = [
  {"header", "001", "{% include 'header.liquid' %}"},
  {"footer", "001", "{% include 'footer.liquid' %}"},
  {"snippet", "006", "{% include 'snippet.liquid' %}"},
  {"post", "001", "{% include 'featured_content.liquid', featured_post: posts[0] %}"},
  {"loop_include", "001",
   "{% for post in posts %}{% include 'featured_content.liquid', featured_post: post %}{% endfor %}"},
  {"include_for", "001", "{% include 'featured_content.liquid' for posts as featured_post %}"}
]

selected =
  if only do
    Enum.filter(pages ++ includes, fn {name, _, source} ->
      name in only or ("include" in only and not is_nil(source))
    end)
  else
    pages
  end

fixtures =
  for {name, id, source} <- selected do
    dir = Path.join(root, id)
    template_dir = Path.join(dir, "templates")
    source = source || File.read!(Path.join(template_dir, "index.liquid"))
    data = dir |> Path.join("data.json") |> File.read!() |> Jason.decode!()

    data =
      if name in ["loop_include", "include_for"] do
        Map.update!(data, "posts", &Enum.take(Stream.cycle(&1), 50))
      else
        data
      end

    {name, source, data, template_dir}
  end

if fixtures == [], do: Mix.raise("no matching fixtures in #{root}")

if baseline || baseline_mode do
  before = baseline_mode || mode
  current = Mix.Project.build_path()
  IO.puts("Partials: #{before} → #{mode}")
  Bench.Compare.run(fixtures, {baseline || current, before}, {current, mode})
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

  directories = fixtures |> Enum.map(&elem(&1, 3)) |> Enum.uniq()
  options = Map.new(directories, &{&1, Bench.FileSystem.options(&1, mode)})

  fixtures =
    for {name, source, data, dir} <- fixtures do
      opts = Map.fetch!(options, dir)
      template = Solid.parse!(source, opts)
      # Solid.render!/3 can hide non-strict errors. Check the full result first.
      case Solid.render(template, data, opts) do
        {:ok, _, []} -> :ok
        result -> Mix.raise("failed to render #{name}: #{inspect(result)}")
      end

      {name, source, data, opts}
    end

  if mode == "prepared" do
    setup_jobs =
      directories
      |> Map.new(fn dir ->
        sources = Bench.FileSystem.sources(dir)
        {Path.basename(Path.dirname(dir)), fn -> Solid.FileSystem.prepare(sources) end}
      end)

    Benchee.run(setup_jobs, opts_for.("prepare partials"))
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
