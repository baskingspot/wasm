# Interpreter benchmarks

`zig build bench` (also `just bench`) builds `bench/main.zig` and the `wasm`
module it imports in ReleaseFast, runs it over the fixed fixtures in
`bench/fixtures/`, and prints three tables: the interpreter benchmarks, the
compile and spawn costs, and a synthetic per-instruction fuel-overhead
measurement.

The numbers are local measurements for iterating on the interpreter, not
claims. One machine, five timed trials, no confidence intervals, and the
interpreter changes week to week. The recorded run is
[`docs/slop/results/bench-20261226.md`](../docs/slop/results/bench-20261226.md).

## Files

- `bench/main.zig`: the interpreter benchmarks and the compile/spawn costs.
- `bench/fuel.zig`: the synthetic fuel-overhead measurement behind the
  per-instruction vs per-block fuel decision in `docs/slop/architecture.md`.
- `bench/fixtures/*.wat` and `bench/fixtures/*.wasm`: the fixtures and their
  binaries. The `.wat` is the source; both files are committed.
- `docs/slop/results/bench-20261226.md`: one recorded run with `uname -a`, the
  Zig version, the exact output, and the reading of it.

## Running it

```sh
zig build bench                                   # per-fixture iterations, 5 trials
zig build bench -- --iterations=50000 --trials=7
zig build bench -- --filter=memory
```

`--iterations=N` overrides the loop count for every fixture (the expected
checksum check is skipped when `N` differs from the fixture's default, and the
instruction count is still checked for stability across trials). `--trials=R`
sets the number of timed trials per fixture (1..64, default 5) and splits the
fuel-overhead measurement into `R` batches of about `50 / R` paired samples per
body. `--filter=S` keeps only fixtures whose name contains `S` and skips the
compile/spawn and fuel-overhead sections, so a filtered run is quick.

`just bench` forwards its variadic arguments after a literal `--`, so
`just bench -- --filter=memory` runs `zig build bench -- -- --filter=memory`.
`bench` skips one leading `--` for that reason, and both
`just bench -- --filter=memory` and `zig build bench -- --filter=memory` work.

`build.zig` gives the bench step its own ReleaseFast `wasm` module and a
ReleaseFast bench executable, so `-Doptimize` does not change what is measured:
a `-Doptimize=Debug` run prints the same ns/instr within noise, which the
recorded run shows.

## Fixtures

Each fixture exports one `(param i64) (result i64)` function that runs a loop
`count` times and returns a checksum. Retired instruction counts are exact, and
the recorded run's counts are these.

| fixture         | what it exercises                                   | instructions per iteration | fixed per call | retired for 200,000 |
| --------------- | --------------------------------------------------- | -------------------------: | -------------: | ------------------: |
| `numeric_loop`  | i64 add, mul, shr_u, xor on locals                  |                         27 |             12 |           5,400,012 |
| `call_loop`     | a direct call to a leaf helper per iteration        |                         21 |             10 |           4,200,010 |
| `memory_loop`   | i64 and i32 load/store into linear memory           |                         36 |             10 |           7,200,010 |
| `dispatch_loop` | `br_table` with four arms plus a default            |                         26 |             10 |           5,200,010 |
| `bulk_loop`     | `memory.fill` and `memory.copy` over 16-byte ranges |                         38 |             10 |           7,600,010 |
| `empty`         | `i32.const 0`, used only for compile and spawn cost |                        n/a |            n/a |     not benchmarked |

The fixed per-call count covers the prologue (consts into locals, the `block`
and `loop` entries, the initial `br_if` test) and the epilogue. The
per-iteration and fixed counts were checked against the interpreter with
`--iterations=0`, `1`, and `1000`: retired counts are
`fixed + per_iteration * iterations` exactly, for example `numeric_loop`
retires 12, 39, and 27,012.

Optional checksums are asserted against a Python reference of the `.wat`
arithmetic. The recorded run's checksums are `0xfd12f039be575e59` (`numeric`),
`0x360e8e76f23d6a41` (`call`), `0x4ae3ec59ddfb3415` (`memory`),
`0xbf305aa713a5b011` (`dispatch`), and `0x224b0e7f0269c705` (`bulk`).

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
change a fixture's arithmetic, update `expected_checksum` in `bench/main.zig`
and check it against an independent reference of the new `.wat` arithmetic, not
against the interpreter's own output.

## Method

### Interpreter benchmarks

- The module is compiled once per fixture, outside the clock.
- Warmup: one full `Module.compile` → `Instance.spawn` → `call` pass with
  `Limits{ .fuel = 1_000_000_000 }`, checked against `expected_checksum`. A
  mismatch aborts the run instead of printing a row.
- Then `--trials` timed trials (default 5). Each trial spawns a fresh instance,
  clocks only `Instance.call`, and deinits, so spawn and teardown stay out of
  the timed region.
- Every trial must return the same checksum and retire the same instruction
  count as the warmup, or the run aborts with `ChecksumMismatch` or
  `UnstableInstructionCount`. Instruction counts are deterministic, so a
  change means interpreter behaviour changed and the numbers are not comparable.
- The reported time is the median of the trial wall times. The best trial is
  printed after the table as a crude spread indicator.
- Instruction count comes from fuel accounting: every instruction costs 1 in
  v1, so `start_fuel - inst.fuel()` is the exact count of retired instructions.
  Nothing is estimated.

Columns:

- `iterations`: loop count passed to the export.
- `instr`: retired instruction count for the whole call, from fuel accounting.
- `ns/op`: median wall time in nanoseconds of one export call, that is of one
  full `iterations` loop — not nanoseconds per instruction. The `op` in the
  name is the one guest operation being timed.
- `MIPS`: million retired instructions per second, `instr * 1000 / ns/op`
  (`instr / ns` is billions of instructions per second, so times 1000 is
  millions).
- `ns/instr`: `ns/op / instr`, the cost of one retired instruction.
- `checksum`: the returned i64 as hex.

### Compile and spawn cost

`empty.wasm`, 38 bytes, is compiled 20,000 times with `deinit` each time; then
one compiled module is spawned and deinited 20,000 times with default `Limits`.
Both loops are preceded by 1,000 warmup iterations, and both are reported as
the mean nanoseconds per operation (total time divided by 20,000). They are
means over a single pass, not medians, so read them as order of magnitude.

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
- Before timing, a verification pass proves both variants retire exactly
  `code.len * iterations` instructions and finish in identical state
  (checksum, locals, stack, loop counter). A third run with a half-size fuel
  budget stops early at exactly that count, which proves the decrement and the
  check are live in the compiled `with fuel` loop and were not optimized out.
- Warmup is one pass per variant at one tenth of the timed size.
- Each body takes 50 paired samples, split across `--trials` as
  `trials * max(1, 50 / trials)`. Each sample is a symmetric group of four
  timed runs over 2.5 million simulated instructions each (about 5 ms per
  run): `with`, `without`, `without`, `with`, or the mirror image, chosen by
  the parity of the sample index's popcount. Summing the two runs of each
  variant gives both variants two runs of work, so the sample's paired
  overhead is `(sum_with - sum_without) / sum_without` as a percentage.
  Mirroring on both sides cancels a monotone rate change inside the group to
  first order, which keeps CPU frequency stepping from loading one variant,
  and the symmetric ordering cannot lock onto a periodic dwell time the way a
  plain alternation can. Every timed run's checksum is asserted against the
  verified reference, so a run that did not do the expected work aborts.
- Printed: median, min and max ns/op for each variant, the median paired delta
  in ns/op, and the paired overhead as median, p25, p75, min and max.
- The verdict uses the maximum of the two bodies' **median** paired overhead
  against the 10% threshold. The quartiles and extremes are the spread. On the
  recorded machine the within-run median sits within 0.2% of zero, while
  individual samples scatter out to about 10% and some whole runs land about
  6% off in either direction (see below), so a verdict is only meaningful when
  the median clears the threshold and the sign is consistent across runs.
- Noise floor in practice: over 11 repeated runs of the same binary, the
  reported medians were -5.9% to +7.0%, most of them within 0.2% of zero, and
  the sign of the outliers was not consistent. The spread at the run level is
  larger than the effect being measured, so read the synthetic number as
  "under the threshold" rather than as a percentage.
- Caveat on scale: the synthetic loop's dispatch costs about 2.0 ns per
  simulated instruction on the recorded machine, against about 2.9 to 3.3
  ns/instr for the real interpreter from the same `zig build bench` run. Fuel
  bookkeeping is a fixed cost per instruction, so a cheaper dispatch makes its
  relative cost look worse than it is in the real interpreter. The synthetic
  number is an upper bound on the relative cost, not a forecast.
- If the median overhead ever clears 10%, the next step is measuring the real
  interpreter with a temporary local fuel-off build (the check compiled out,
  not committed) on the same fixtures and the same machine, before adding
  per-block costs, because the synthetic minimal loop understates the
  interpreter's dispatch work and so overstates the share of loop time fuel
  bookkeeping takes.

### What the numbers are not

- Not claims about other machines, CPUs, or compilers, and not a comparison
  against any other WebAssembly implementation. The recorded run is one
  aarch64 machine with Zig 0.17.1.
- Not statistically rigorous: 5 timed trials per fixture, median plus
  best-of, no confidence intervals.
- Not comparable across commits unless both are rerun on the same machine in
  the same session.
- Not a predictor for real guests: the fixtures are small, branch-light loops
  that fit in cache. Real guests hit decoding, memory size effects, and the
  WASI boundary.
