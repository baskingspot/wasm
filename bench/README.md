# Interpreter benchmarks

`zig build bench` (also `just bench`) builds `bench/bench.zig` and the `wasm`
module it imports in fast mode, runs the suite through
[`testingx`](https://github.com/baskingspot/testingx)'s Go-style benchmark
engine, and prints Go benchmark text (the `benchfmt` format, compatible with
`benchstat`). The suite covers the interpreter over fixed fixtures, the compile
and spawn costs, and the synthetic per-instruction fuel-overhead bodies.

The numbers are local measurements for iterating on the interpreter, not
claims. One machine, no confidence intervals, and the interpreter changes week
to week. The recorded run is
[`docs/slop/results/bench-20261226.md`](../docs/slop/results/bench-20261226.md).

## Files

- `bench/bench.zig`: the testingx benchmark suite. Fixtures are embedded with
  `@embedFile`, so the binary reads no files at run time.
- `bench/fuel.zig`: the synthetic fuel-overhead bodies behind the
  per-instruction vs per-block fuel decision in `docs/slop/architecture.md`,
  with the verification self-check and unit tests.
- `bench/fixtures/*.wat` and `bench/fixtures/*.wasm`: the fixtures and their
  binaries. The `.wat` is the source; both files are committed.
- `docs/slop/results/bench-20261226.md`: one recorded run with `uname -a`, the
  Zig version, the exact output, and the reading of it.

## Running it

```sh
just bench                                       # default: 1s per benchmark
just bench --benchtime=250ms --filter=Numeric     # one fixture, short
just bench-smoke                                  # smoke: every benchmark, 8 iterations each
just bench -- --benchtime=8x --count=1           # smoke: 8 iterations each
zig build bench -- --benchtime=8x --count=1
```

Flags are testingx's benchmark flags:

- `--benchtime D` run each benchmark for duration `D` (default `1s`), or `Nx`
  for exactly `N` iterations. `ns`, `us`, `ms`, `s`, `m`, and `h` are accepted.
- `--count N` run each benchmark `N` times, one result row each. Feed the rows
  to `benchstat` to compare builds; a single run has no confidence interval.
- `--filter P` comma-separated patterns matched against the printed name
  (`BenchmarkNumericLoop`): plain text is a substring, `^` anchors the start,
  `$` anchors the end, and `*` matches any bytes.
- `--benchmem` print `B/op` and `allocs/op` for every benchmark, not only the
  ones that call `b.reportAllocs()`. `--jsonl` emits one JSON object per record.
- `--no-env` suppresses the `target`/`cpu`/`mode` header lines.
- `--cycles` adds hardware counter columns on Linux when the PMU allows it.

`just bench` forwards its variadic arguments after a literal `--`, so
`just bench -- --benchtime=8x` runs `zig build bench -- -- --benchtime=8x`.
testingx accepts a lone `--` as a no-op, so both spellings work.

`build.zig` builds the `wasm` module for the bench with `.optimize = .fast`
and testingx builds the suite fast too, so `-Doptimize` does not change what is
measured. The suite header prints `target`, `cpu`, and `mode: fast`, so a row
records the build mode it came from.

## Fixtures

Each fixture exports one `(param i64) (result i64)` function that runs a loop
`count` times and returns a checksum. Every interpreter benchmark calls it with
`count = 200_000`. Retired instruction counts are exact, and the recorded run's
counts are these.

| fixture         | what it exercises                                   | instructions per iteration | fixed per call | retired for 200,000 | checksum             |
| --------------- | --------------------------------------------------- | -------------------------: | -------------: | ------------------: | -------------------- |
| `numeric_loop`  | i64 add, mul, shr_u, xor on locals                  |                         27 |             12 |           5,400,012 | `0xfd12f039be575e59` |
| `call_loop`     | a direct call to a leaf helper per iteration        |                         21 |             10 |           4,200,010 | `0x360e8e76f23d6a41` |
| `memory_loop`   | i64 and i32 load/store into linear memory           |                         36 |             10 |           7,200,010 | `0x4ae3ec59ddfb3415` |
| `dispatch_loop` | `br_table` with four arms plus a default            |                         26 |             10 |           5,200,010 | `0xbf305aa713a5b011` |
| `bulk_loop`     | `memory.fill` and `memory.copy` over 16-byte ranges |                         38 |             10 |           7,600,010 | `0x224b0e7f0269c705` |
| `empty`         | `i32.const 0`, used only for compile and spawn cost |                        n/a |            n/a |     not benchmarked | n/a                  |

The fixed per-call count covers the prologue (consts into locals, the `block`
and `loop` entries, the initial `br_if` test) and the epilogue. The
per-iteration and fixed counts were checked against the interpreter with
`--iterations=0`, `1`, and `1000` in the earlier harness: retired counts are
`fixed + per_iteration * iterations` exactly, for example `numeric_loop`
retires 12, 39, and 27,012.

Checksums are asserted against a Python reference of the `.wat` arithmetic.
They are named `expected_checksum` and `expected_instr` on each fixture in
`bench/bench.zig`.

## Regenerating the fixtures

The `.wat` files are the source. Regenerate a binary with `wasm-tools`:

```sh
cd bench/fixtures
wasm-tools parse numeric_loop.wat -o numeric_loop.wasm
wasm-tools parse call_loop.wat -o call_loop.wasm
wasm-tools parse memory_loop.wat -o memory_loop.wasm
wasm-tools parse dispatch_loop.wat -o dispatch_loop.wasm
wasm-tools parse bulk_loop.wat -o bulk_loop.wasm
wasm-tools parse empty.wat -o empty.wasm
```

Every `.wat` parses byte-identically to its committed `.wasm` with
`wasm-tools` 1.264.0, so `git status` stays clean after regenerating. If you
change a fixture's arithmetic, update `expected_checksum` and `expected_instr`
in `bench/bench.zig` and check the checksum against an independent reference of
the new `.wat` arithmetic, not against the interpreter's own output.

## Method

### Interpreter benchmarks

- The module is compiled once per benchmark, before the timed loop. The
  instance used for timing is spawned once with effectively unlimited fuel
  (`Limits{ .fuel = std.math.maxInt(u64) }`) and reused across iterations, so
  spawn and teardown stay out of the timed region and the instance's memory is
  warm.
- Setup runs off the clock: `b.loop()` resets the timer on entry. Before
  timing, one fresh instance spawned with `Limits{ .fuel = 1_000_000_000 }`
  calls the export once and checks both the returned checksum and
  `start_fuel - inst.fuel()` against `expected_checksum` and `expected_instr`.
  Any mismatch marks the benchmark failed instead of printing a row.
- Each `b.loop()` iteration is one export call with `count = 200_000`. The
  returned i64 is checked against `expected_checksum` on every iteration and
  kept alive with `b.keepAlive`, so nothing in the call can be optimized away.
- Retired instruction count comes from fuel accounting: every instruction
  costs 1 in v1, so `start_fuel - inst.fuel()` is exact. Nothing is estimated.

Columns:

- The row name is `Benchmark` plus the suite name (`NumericLoop`, `CallLoop`,
  `MemoryLoop`, `DispatchLoop`, `BulkLoop`). The number after the name is the
  number of `b.loop()` iterations (`n`); `ns/op` is total time divided by `n`.
- `ns/op`: mean wall time in nanoseconds of one export call, that is of one
  full 200,000-iteration guest loop, not nanoseconds per guest iteration or
  per instruction. The `op` in the name is the one guest export call being
  timed.
- `wasm_instr/op`: exact retired instruction count of that one call, from fuel
  accounting (`5,400,012` for `numeric_loop`, and so on).
- Derived, not printed: MIPS = `wasm_instr/op * 1000 / ns/op` (million retired
  instructions per second), and ns/instr = `ns/op / wasm_instr/op`.

### Compile and spawn cost

- `BenchmarkCompile` calls `Module.compile` and `deinit` on `empty.wasm` (38
  bytes) once per `b.loop()` iteration. `b.setBytes(38)` adds `MB/s`, and
  `b.reportAllocs()` adds `B/op` and `allocs/op`. `b.allocator` is testingx's
  counting allocator, so the allocation accounting (one arena allocation per
  compile here) is included; read the timing as same-order-of-magnitude, not
  allocation-free speed.
- `BenchmarkSpawn` compiles `empty.wasm` once outside the loop, then calls
  `Instance.spawn` and `deinit` with default `Limits` once per iteration, with
  `b.reportAllocs()`. On the recorded machine spawn is about two orders of
  magnitude slower than compile (roughly 95 us against roughly 0.65 us), which
  fits: spawn allocates and zero-fills the instance's memory, tables, and value
  stack, while compile is a decode and validate pass over 38 bytes.

### Fuel overhead (synthetic)

`bench/fuel.zig` measures what per-instruction fuel bookkeeping costs. The
decision it feeds is written in `docs/slop/architecture.md`: keep
per-instruction fuel while the overhead is at most 10% of loop wall time, and
otherwise give each basic block a `cost` and check fuel per block.

- Two bodies of 10 simulated instructions each, an `add` shape and a `mul`
  shape, run through a comptime-specialized dispatch loop with the
  interpreter's shape: a `switch` over an `Inst` array ending in an
  always-taken `br_if`.
- The `with fuel` variant checks `remaining == 0` and decrements `remaining`
  before every simulated instruction, exactly as the interpreter does before
  each dispatch. The `without` variant runs the identical instruction stream
  with no fuel bookkeeping. `comptime fuel_checks` makes them two distinct
  compiled loops.
- Four benchmarks expose them: `BenchmarkFuelAddWith`,
  `BenchmarkFuelAddWithout`, `BenchmarkFuelMulWith`, and
  `BenchmarkFuelMulWithout`. Each `b.loop()` iteration runs one full body of
  2,500,000 simulated instructions (250,000 iterations of the 10-instruction
  body, about 5 ms), reports `sim_instr/op = 2500000`, and checks the checksum
  against `0x0003d09146a710c8` (`add`) or `0x000000011e1e1140` (`mul`).
- Before timing, `fuel_bench.verify` proves both variants retire exactly
  `code.len * iterations` instructions and end in identical state (checksum,
  locals, stack, loop counter), and that a half-size fuel budget stops the
  counted run early, which proves the decrement and check are live in the
  compiled loop rather than optimized out of the timed body.
- The overhead is `(with - without) / without`: compare `BenchmarkFuelAddWith`
  against `BenchmarkFuelAddWithout`, and `BenchmarkFuelMulWith` against
  `BenchmarkFuelMulWithout`. The two rows are separate benchmarks, not paired
  samples in one timed loop, so a single run is noisy: use `--count=N` and
  `benchstat`, or read the sign and magnitude rather than a precise percent.
- The threshold is the maximum of the two bodies' measured overhead against
  the 10% limit. On the recorded machine a single run's medians came out
  negative (under the threshold) for both bodies; the separate-benchmark
  method's run-to-run spread is comparable to the effect, so confirm with
  `--count` before concluding a change crossed the threshold.
- Caveat on scale: the synthetic loop's dispatch costs about 2.0 ns per
  simulated instruction on the recorded machine, against about 2.9 to 3.3
  ns/instr for the real interpreter from the same run. Fuel bookkeeping is a
  fixed cost per instruction, so a cheaper dispatch makes its relative cost
  look worse than it is in the real interpreter. The synthetic number is an
  upper bound on the relative cost, not a forecast.
- If the measured overhead ever clears 10% consistently, the next step is
  measuring the real interpreter with a temporary local fuel-off build (the
  check compiled out, not committed) on the same fixtures and the same
  machine, before adding per-block costs, because the synthetic minimal loop
  understates the interpreter's dispatch work and so overstates the share of
  loop time fuel bookkeeping takes.

### What the numbers are not

- Not claims about other machines, CPUs, or compilers, and not a comparison
  against any other WebAssembly implementation. The recorded run is one
  aarch64 machine with Zig 0.17.1.
- Not statistically rigorous: one run per row by default, no confidence
  intervals. Use `--count=N` and `benchstat` for a distribution, and treat
  differences under about 5% between runs as noise.
- Not comparable across commits unless both are rerun on the same machine in
  the same session.
- Not a predictor for real guests: the fixtures are small, branch-light loops
  that fit in cache. Real guests hit decoding, memory size effects, and the
  WASI boundary.
