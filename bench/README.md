# MG rendering benchmarks

Run the benchmark from the repository root with `MIX_ENV=test`. This uses the
existing JSON dependency and lets each worker install MG's bundled matchers.

## Compare with the previous MG release

```sh
baseline=$(mktemp -d)
git archive v0.19.0-mg | tar -xf - -C "$baseline"
(cd "$baseline" && MIX_ENV=test mix deps.get && MIX_ENV=test mix compile)
MIX_ENV=test mix deps.get
MIX_ENV=test BASELINE="$baseline/_build/test" mix run bench/run.exs
```

Both builds use raw strings in memory by default. The callback still runs each
time a tag loads a partial. There is no disk I/O or template preparation in the
timed workload. Any parsing performed by a tag is included. Each timed render
starts with a fresh context. Entry template parsing, loading the file map,
warmup, result checks and inter-process communication are outside the timer.

The benchmark starts two local BEAM workers with one online scheduler each.
It checks exact equality of the rendered iolists, then measures 21 pairs of
batches, alternating which build runs first. It prints each build's median
microseconds per render and the median of the paired speedups. The ratio can
differ slightly from the ratio of the two medians.

`v0.19.0-mg` had no built-in `include`. For `001`, `include` and `include_loop`,
the baseline worker compiles [a legacy application tag](legacy_include.exs)
outside the timer. It exposes caller inputs as well as `parent` so the two builds
render the same HTML. All other cases run directly on the unmodified old release.

## Compare raw and prepared files

```sh
MIX_ENV=test ONLY=001,include,include_loop,render_loop mix run bench/run.exs
```

With no `BASELINE`, this compares raw strings and `Solid.FileSystem.prepare/1`
on the current build. `BASELINE_PARTIALS` and `PARTIALS` each accept `memory`
or `prepared`. Only use `prepared` with builds supporting that API. Set
`CANDIDATE` to another Mix build directory to override the current build.

## Workloads

| Name | What runs |
| --- | --- |
| `001` | A page with a header and footer loaded through `include` |
| `002`, `005` | Complete templates without partials |
| `loop` | A loop over names with an uppercase filter |
| `include` | One header loaded from the in-memory file map |
| `include_loop`, `render_loop` | The same partial with 50 different row bindings |

The three unmodified fixtures come from golden-liquid's MIT-licensed
[benchmark fixtures at 65c2f76](https://github.com/jg-rp/golden-liquid/tree/65c2f76ea64ef20647c295b000df5fcd9fc471cd/benchmark_fixtures).
MG's parser predates syntax used by `004` and `006`. The suite checks all three
supported fixtures against their full HTML snapshots with
`mix test test/solid/benchmark_fixtures_test.exs`.
