# Benchmarks

```sh
mix run bench/run.exs
```

Each fixture in `bench/fixtures/` becomes one Benchee job for `Solid.parse/2`
and one for `Solid.render/3` on the already-parsed entry template.
The runner first checks that the current build can render every selected
fixture without errors. See the comment at the top of `bench/run.exs` for the environment
variables that narrow the run (`ONLY`) or adjust timings (`WARMUP`, `TIME`,
`MEMORY`).

## Measuring partials

Fixtures `001` and `006` exercise both `include` and `render`. Use `PARTIALS`
to choose how the benchmark loads their templates. The entry template is
always parsed before timing renders.

| Mode | Source lookup during rendering | Partial parsing |
| --- | --- | --- |
| `disk` (default) | Read the file on every call | On first use per render |
| `memory` | Look up the source in a map | On first use per render |
| `prepared` | Look up a prepared value in a map | Once when building the map |
| `cached` | Look up the source in the same kind of map | Reuse parsed partials through `Solid.Caching` |

The memory modes load each fixture's `.liquid` files into a separate map
before timing. The map accepts names with or without the extension and
never falls back to disk. The `cached` adapter is local to the benchmark VM
and is warmed before timing. In `prepared` mode Benchee reports the cost of
`Solid.FileSystem.prepare/1` for each selected folder as a separate job.
All modes call the file system and evaluate the current data on every use.

Run Benchee without file reads during rendering with
`ONLY=001,006 PARTIALS=memory mix run bench/run.exs`.

To isolate the cost of file access or preparation, compare two modes on
the **same build**.

```sh
ONLY=001,006 BASELINE_PARTIALS=disk PARTIALS=memory mix run bench/run.exs
ONLY=001,006 BASELINE_PARTIALS=memory PARTIALS=prepared mix run bench/run.exs
ONLY=001,006 BASELINE_PARTIALS=memory PARTIALS=cached mix run bench/run.exs
```

### Timing just the includes

`ONLY=include` selects six small entry templates using the original fixture
partials and data. `header`, `footer`, `snippet` and `post` each include one
partial. `loop_include` calls `include` inside a 50-row loop. `include_for`
passes the same 50 posts to one `include … for` tag. The posts cycle through
the fixture's original list. Individual job names also work with `ONLY`.

To compare with the last revision before the partial optimizations, keep
both builds on in-memory file systems. The first run uses raw source maps
on both sides. The second prepares the current build's map before rendering.

```sh
baseline=$(mktemp -d)
git archive 9632fb5 | tar -xf - -C "$baseline"
(cd "$baseline" && mix deps.get && mix compile)
ONLY=include,001,006 BASELINE="$baseline/_build/dev" PARTIALS=memory mix run bench/run.exs
ONLY=include,001,006 BASELINE="$baseline/_build/dev" BASELINE_PARTIALS=memory PARTIALS=prepared mix run bench/run.exs
ONLY=include PARTIALS=prepared mix run bench/run.exs
```

## Comparing render speed across revisions

Build the baseline and the working tree with the same Elixir and Erlang/OTP
versions. Run these commands from the repository root, replacing `main` with
the desired baseline revision if needed.

```sh
baseline=$(mktemp -d)
git archive main | tar -xf - -C "$baseline"
(cd "$baseline" && mix deps.get && mix compile)
mix deps.get
BASELINE="$baseline/_build/dev" mix run bench/run.exs
```

The comparison loads each build in a separate local BEAM with one scheduler.
It checks that both return identical rendered bytes and errors, warms up each build,
then alternates which one runs first over 21 paired rounds. Only repeated
calls to `Solid.render!/3` on an already parsed template are timed.

For MG builds, each worker installs and consolidates the bundled matchers
as an application would. The v0.19.0-mg baseline uses the custom tag in
`legacy_include.exs` for fixtures that use `include`. That tag does not
support the later `include ... for` syntax. The runner reports unsupported
fixtures separately.

The two times are median microseconds per render for each build. The speedup
is the median of the 21 ratios, so it can differ from the ratio of the two
displayed times. Use `ONLY` to select fixtures. Leave both `BASELINE` and
`BASELINE_PARTIALS` unset for the regular Benchee measurements of parsing,
rendering and memory use.

`PARTIALS` applies to both builds unless you set `BASELINE_PARTIALS`.
Use the same mode on both sides to isolate renderer changes.

When the baseline cannot parse a fixture, the runner prints the current time
and the baseline's parse error. This happens for `001` and `006` with versions
that predate `include`.

To compare the renderer on those two pages as well, the following commands
add just the new tag, its registration and the shared partial helper to
the original `62cc1cf` source. Report these results separately as a modified
baseline. The three files come from the version before the partial optimizations.

```sh
baseline=$(mktemp -d)
git archive 62cc1cf | tar -xf - -C "$baseline"
git archive 9632fb5 lib/solid/tag.ex lib/solid/partial.ex lib/solid/tags/include_tag.ex | tar -xf - -C "$baseline"
(cd "$baseline" && mix deps.get && mix compile)
ONLY=001,006 PARTIALS=memory BASELINE="$baseline/_build/dev" mix run bench/run.exs
```

## Fixtures

`bench/fixtures/` is vendored verbatim from golden-liquid's
[`benchmark_fixtures`](https://github.com/jg-rp/golden-liquid/tree/main/benchmark_fixtures)
directory, taken at commit
[`65c2f76`](https://github.com/jg-rp/golden-liquid/commit/65c2f76ea64ef20647c295b000df5fcd9fc471cd)
(2026-06-18). [golden-liquid](https://github.com/jg-rp/golden-liquid) is a
cross-implementation test suite for the Liquid template language, MIT licensed.

Using the upstream fixtures unchanged means our numbers stay comparable with
other Liquid implementations that benchmark against the same set. Each fixture
is a directory:

- `data.json` — the render context.
- `templates/index.liquid` — the entry-point template, which may pull in the
  other templates in `templates/` via `{% include %}` or `{% render %}`.
- `expected_result.txt` — the output the reference implementation produces.

The numbering skips `003` upstream, so the five directories here (`001`, `002`,
`004`, `005`, `006`) are the complete set.

`mix test test/solid/benchmark_fixtures_test.exs` checks the complete output
of each fixture against the upstream snapshots. For `001` and `002`, the test
accounts for the live copyright year and the extra final newline in the
snapshots.

### Updating

Re-copy the upstream directory as-is and bump the commit reference above — keep
the fixtures unmodified so the comparison with other implementations holds.
