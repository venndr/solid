# Run in MIX_ENV=test so applications can install their own protocol
# implementations and Jason is available to read the fixtures.
Code.require_file("support.exs", __DIR__)

baseline = System.get_env("BASELINE")
mode = System.get_env("PARTIALS", if(baseline, do: "memory", else: "prepared"))
before_mode = System.get_env("BASELINE_PARTIALS", "memory")
only = System.get_env("ONLY")
only = if only, do: String.split(only, ",", trim: true)

cases = [
  {"001", "001", nil},
  {"002", "002", nil},
  {"005", "005", nil},
  {"loop", "005", "{% for name in names %}Hello {{ name | upcase }}!{% endfor %}"},
  {"include", "001", "{% include 'header.liquid' %}"},
  {"include_loop", "001",
   "{% for post in posts %}{% include 'featured_content.liquid', featured_post: post %}{% endfor %}"},
  {"render_loop", "001",
   "{% for post in posts %}{% render 'featured_content.liquid', featured_post: post %}{% endfor %}"}
]

fixtures =
  for {name, id, source} <- cases, is_nil(only) or name in only do
    dir = Path.join([__DIR__, "fixtures", id])
    root = Path.join(dir, "templates")
    source = source || File.read!(Path.join(root, "index.liquid"))
    data = dir |> Path.join("data.json") |> File.read!() |> Jason.decode!()

    data =
      if name in ["include_loop", "render_loop"] do
        Map.update!(data, "posts", &Enum.take(Stream.cycle(&1), 50))
      else
        data
      end

    {name, source, data, root}
  end

if fixtures == [], do: Mix.raise("no matching fixtures")
IO.puts("Partials: #{before_mode} → #{mode}")
current = System.get_env("CANDIDATE", Mix.Project.build_path())
Bench.Compare.run(fixtures, {baseline || current, before_mode}, {current, mode})
