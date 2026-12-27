//! Synthetic fuel-overhead measurement for the per-instruction vs per-block
//! fuel decision recorded in `docs/slop/architecture.md`.
//!
//! The interpreter's dispatch loop executes validated instructions one at a
//! time and, before each dispatch, checks `fuel == 0` and decrements `fuel`.
//! This benchmark runs a simulated hot loop with the same shape (a `switch`
//! over a small op sequence that ends in `br_if`) twice: once with the fuel
//! check and decrement before every simulated instruction, and once without.
//! Both variants run the same `Inst` array for the same iteration count, so
//! the ns/op difference is the cost of the per-instruction fuel bookkeeping.
//!
//! Method: one warmup pass per variant, then `trials * 4` short paired
//! samples. Each sample times both variants back to back over the same chunk
//! of work, alternating which variant goes first, and records the paired
//! overhead `(with - without) / without`. The reported overhead is the median
//! of those paired samples with the min and max printed as the spread.
//! Chunking into short samples keeps drift and thermal changes inside the
//! pairing instead of between trials, and the alternating order keeps any
//! residual drift from loading one variant.
//!
//! Before timing, a verification pass proves both variants retire exactly
//! `code.len * iterations` instructions and end in identical state (checksum,
//! locals, stack, counter), and that a half-size fuel budget stops the counted
//! run early, which proves the decrement and check are live in the compiled
//! loop rather than optimized out of the timed body.
//!
//! The architecture threshold is 10% of loop wall time: keep per-instruction
//! fuel if the overhead is at most that, otherwise move to per-block costs.

const std = @import("std");

pub const overhead_limit_percent: f64 = 10.0;

/// Simulated instructions per timed run: 250,000 loop iterations of a
/// 10-instruction body. One run is roughly 5 ms, so the two runs of a paired
/// sample are close enough in time that frequency drift lands inside the pair
/// and cancels, instead of biasing whole pairs.
pub const default_ops_per_sample: u64 = 2_500_000;

/// Roughly how many symmetric groups each body takes, split across the trials
/// parameter: `groups_per_trial = target_groups / trials`. Each group is four
/// timed runs (`with`, `without`, `without`, `with` or the mirror image), so
/// about 50 groups is 200 runs per body, 500,000,000 simulated instructions in
/// total per body, and roughly two seconds of wall time for both bodies.
const target_groups: usize = 50;

/// Slack added to the counted run's budget so it never stops early on fuel.
const fuel_slack: u64 = 64;

const max_trials = 64;
const max_samples = target_groups + max_trials;

const Op = enum(u8) {
    local_get,
    local_set,
    i32_const,
    i32_add,
    i32_mul,
    br_if,
};

const Inst = struct {
    op: Op,
    imm: u8 = 0,
};

/// `local.get 0; local.get 1; i32.add; local.set 0` plus an increment of
/// local 1 and an always-taken `br_if` back to the start: 10 instructions.
const add_body = [_]Inst{
    .{ .op = .local_get, .imm = 0 },
    .{ .op = .local_get, .imm = 1 },
    .{ .op = .i32_add },
    .{ .op = .local_set, .imm = 0 },
    .{ .op = .local_get, .imm = 1 },
    .{ .op = .i32_const, .imm = 1 },
    .{ .op = .i32_add },
    .{ .op = .local_set, .imm = 1 },
    .{ .op = .i32_const, .imm = 1 },
    .{ .op = .br_if },
};

/// The multiply-heavy variant of the same shape: 10 instructions, two `i32.mul`.
const mul_body = [_]Inst{
    .{ .op = .local_get, .imm = 0 },
    .{ .op = .local_get, .imm = 1 },
    .{ .op = .i32_mul },
    .{ .op = .local_set, .imm = 0 },
    .{ .op = .local_get, .imm = 0 },
    .{ .op = .i32_const, .imm = 3 },
    .{ .op = .i32_mul },
    .{ .op = .local_set, .imm = 0 },
    .{ .op = .i32_const, .imm = 1 },
    .{ .op = .br_if },
};

const State = struct {
    locals: [4]u32 = .{ 1, 1, 0, 0 },
    stack: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    sp: u32 = 0,
    counter: u64 = 0,
};

const LoopResult = struct {
    checksum: u64,
    /// Fuel left after the run. For the counted variant this is `fuel - ops`.
    fuel_left: u64,
    /// `counter` reaches zero exactly when the body ran `iterations` times.
    counter: u64,
    locals: [4]u32,
    stack: [8]u32,
};

/// The simulated interpreter dispatch loop. `fuel_checks` is comptime so the
/// two variants are distinct compiled loops with identical operation streams.
inline fn hotLoop(
    comptime fuel_checks: bool,
    code: []const Inst,
    iterations: u64,
    fuel: u64,
) LoopResult {
    var state: State = .{ .counter = iterations };
    var remaining: u64 = fuel;
    var pc: usize = 0;
    while (pc < code.len) {
        if (comptime fuel_checks) {
            if (remaining == 0) break;
            remaining -= 1;
        }
        const inst = code[pc];
        pc += 1;
        switch (inst.op) {
            .local_get => {
                state.stack[state.sp] = state.locals[inst.imm];
                state.sp += 1;
            },
            .local_set => {
                state.sp -= 1;
                state.locals[inst.imm] = state.stack[state.sp];
            },
            .i32_const => {
                state.stack[state.sp] = inst.imm;
                state.sp += 1;
            },
            .i32_add => {
                const b = state.stack[state.sp - 1];
                const a = state.stack[state.sp - 2];
                state.sp -= 1;
                state.stack[state.sp - 1] = a +% b;
            },
            .i32_mul => {
                const b = state.stack[state.sp - 1];
                const a = state.stack[state.sp - 2];
                state.sp -= 1;
                state.stack[state.sp - 1] = a *% b;
            },
            .br_if => {
                state.sp -= 1;
                if (state.stack[state.sp] != 0) {
                    state.counter -= 1;
                    if (state.counter != 0) pc = 0;
                }
            },
        }
    }
    const checksum = @as(u64, state.locals[0]) ^
        (@as(u64, state.locals[1]) << 32) ^
        (@as(u64, state.sp) << 16) ^
        state.stack[0];
    return .{
        .checksum = checksum,
        .fuel_left = remaining,
        .counter = state.counter,
        .locals = state.locals,
        .stack = state.stack,
    };
}

noinline fn runWithFuel(code: []const Inst, iterations: u64, fuel: u64) u64 {
    const result = hotLoop(true, code, iterations, fuel);
    std.mem.doNotOptimizeAway(result);
    return result.checksum;
}

noinline fn runWithoutFuel(code: []const Inst, iterations: u64, fuel: u64) u64 {
    const result = hotLoop(false, code, iterations, fuel);
    std.mem.doNotOptimizeAway(result);
    return result.checksum;
}

const Timed = struct {
    ns: i96,
    checksum: u64,
};

/// Times one run of one variant. The timed region covers only the simulated
/// dispatch loop, and the returned checksum lets the caller check every timed
/// run against the verified reference.
noinline fn timeRun(
    comptime with_fuel: bool,
    io: std.Io,
    code: []const Inst,
    iterations: u64,
    fuel: u64,
) Timed {
    const start: std.Io.Timestamp = .now(io, .awake);
    const checksum = if (comptime with_fuel)
        runWithFuel(code, iterations, fuel)
    else
        runWithoutFuel(code, iterations, fuel);
    const end: std.Io.Timestamp = .now(io, .awake);
    std.mem.doNotOptimizeAway(checksum);
    return .{ .ns = start.durationTo(end).nanoseconds, .checksum = checksum };
}

/// Proves the two variants of a body retire the same instruction count and end
/// in the same machine state, so a timing difference cannot come from one of
/// them doing less work, and that the fuel check is live in the compiled loop.
fn verifyPair(code: []const Inst, iterations: u64) void {
    const ops = @as(u64, code.len) * iterations;
    const with = hotLoop(true, code, iterations, ops + fuel_slack);
    const without = hotLoop(false, code, iterations, 0);
    std.debug.assert(with.fuel_left == fuel_slack);
    std.debug.assert(with.counter == 0);
    std.debug.assert(without.counter == 0);
    std.debug.assert(with.checksum == without.checksum);
    std.debug.assert(std.mem.eql(u32, &with.locals, &without.locals));
    std.debug.assert(std.mem.eql(u32, &with.stack, &without.stack));

    // A half-size budget stops the counted run early at exactly that count,
    // which proves the fuel decrement and check are live in the compiled loop
    // rather than optimized out of the timed body.
    const half = ops / 2;
    const truncated = hotLoop(true, code, iterations, half);
    std.debug.assert(truncated.fuel_left == 0);
    std.debug.assert(truncated.counter != 0);
}

pub const VariantReport = struct {
    name: []const u8,
    /// Simulated instructions per timed run. A sample is two runs per
    /// variant, so the reported ns/op divides the summed ns by twice this.
    ops_per_sample: u64,
    /// Paired samples behind the median and the spread.
    samples: usize,
    with_median_ns_per_op: f64,
    with_min_ns_per_op: f64,
    with_max_ns_per_op: f64,
    without_median_ns_per_op: f64,
    without_min_ns_per_op: f64,
    without_max_ns_per_op: f64,
    /// Median of the per-sample paired difference, in ns per instruction.
    median_delta_ns_per_op: f64,
    /// Median of the per-sample paired overhead, in percent of the no-fuel
    /// time.
    median_overhead_percent: f64,
    /// Quartiles of the paired overhead samples: the robust spread.
    p25_overhead_percent: f64,
    p75_overhead_percent: f64,
    min_overhead_percent: f64,
    max_overhead_percent: f64,
    checksum: u64,
};

pub const Report = struct {
    variants: [2]VariantReport,
    trials: usize,
    samples: usize,
    max_overhead_percent: f64,
    keep_per_instruction: bool,
};

fn medianSorted(samples: []i96) f64 {
    std.mem.sort(i96, samples, {}, std.sort.asc(i96));
    const mid = samples.len / 2;
    if (samples.len % 2 == 1) return @floatFromInt(samples[mid]);
    const sum: i96 = samples[mid - 1] + samples[mid];
    return @as(f64, @floatFromInt(sum)) / 2.0;
}

fn medianOf(samples: []const i96) f64 {
    var sorted: [max_samples]i96 = undefined;
    @memcpy(sorted[0..samples.len], samples);
    return medianSorted(sorted[0..samples.len]);
}

fn minOf(samples: []const i96) i96 {
    var min = samples[0];
    for (samples[1..]) |sample| min = @min(min, sample);
    return min;
}

/// Quartile of a sorted sample slice. Linear interpolation between the two
/// nearest order statistics.
fn percentileSorted(sorted: []const i96, numerator: usize) f64 {
    const last = sorted.len - 1;
    const low = (last * numerator) / 100;
    const high = @min(low + 1, last);
    const frac = @as(f64, @floatFromInt((last * numerator) % 100)) / 100.0;
    const low_f: f64 = @floatFromInt(sorted[low]);
    const high_f: f64 = @floatFromInt(sorted[high]);
    return low_f + (high_f - low_f) * frac;
}

fn maxOf(samples: []const i96) i96 {
    var max = samples[0];
    for (samples[1..]) |sample| max = @max(max, sample);
    return max;
}

/// Per-sample paired overhead in percent, scaled by 1000 and kept as an
/// integer so the median and the spread come from the same samples.
fn pairedOverheadMilliPercent(with_ns: i96, without_ns: i96) i96 {
    if (without_ns <= 0) return 0;
    const delta = with_ns - without_ns;
    return @divTrunc(delta * 100 * 1000, without_ns);
}

fn measureVariant(
    io: std.Io,
    name: []const u8,
    code: []const Inst,
    iterations: u64,
    trials: usize,
) VariantReport {
    const ops = @as(u64, code.len) * iterations;
    const groups = @max(@as(usize, 1), target_groups / trials);
    // Leave slack so the counted run never exhausts fuel; its `fuel_left`
    // proves the counted run retired exactly `ops` instructions.
    const fuel = ops + fuel_slack;

    verifyPair(code, iterations);
    const reference = hotLoop(true, code, iterations, fuel).checksum;

    const warmup_iters = @max(@as(u64, 1), iterations / 10);
    std.mem.doNotOptimizeAway(runWithFuel(code, warmup_iters, fuel));
    std.mem.doNotOptimizeAway(runWithoutFuel(code, warmup_iters, fuel));

    var with_ns: [max_samples]i96 = undefined;
    var without_ns: [max_samples]i96 = undefined;
    var overheads: [max_samples]i96 = undefined;
    var sample: usize = 0;

    for (0..trials) |_| {
        for (0..groups) |_| {
            // Each sample is a symmetric group of four runs, `with` then
            // `without` then `without` then `with` (or the mirror image, picked
            // by the parity of the group index's popcount). Mirroring on both
            // sides cancels a monotone rate change inside the group to first
            // order, so CPU frequency stepping biases neither variant. Summing
            // the two runs of each variant gives each the same two runs of
            // work, so the ratio of the sums is the paired overhead.
            const mirrored = @popCount(sample) % 2 == 1;
            var with_sum: i96 = 0;
            var without_sum: i96 = 0;
            for (0..4) |slot| {
                // Slots 0 and 3 are one variant and slots 1 and 2 the other;
                // mirroring swaps which variant that is.
                const is_with = (slot == 0 or slot == 3) != mirrored;
                if (is_with) {
                    const timed = timeRun(true, io, code, iterations, fuel);
                    std.debug.assert(timed.checksum == reference);
                    with_sum += timed.ns;
                } else {
                    const timed = timeRun(false, io, code, iterations, fuel);
                    std.debug.assert(timed.checksum == reference);
                    without_sum += timed.ns;
                }
            }
            with_ns[sample] = with_sum;
            without_ns[sample] = without_sum;
            overheads[sample] = pairedOverheadMilliPercent(with_sum, without_sum);
            sample += 1;
        }
    }

    std.debug.assert(sample <= max_samples);
    const ops_f: f64 = @floatFromInt(ops * 2);
    const with_median = medianOf(with_ns[0..sample]);
    const without_median = medianOf(without_ns[0..sample]);
    const overhead_median = medianOf(overheads[0..sample]);
    var overhead_sorted: [max_samples]i96 = undefined;
    @memcpy(overhead_sorted[0..sample], overheads[0..sample]);
    std.mem.sort(i96, overhead_sorted[0..sample], {}, std.sort.asc(i96));

    return .{
        .name = name,
        .ops_per_sample = ops,
        .samples = sample,
        .with_median_ns_per_op = with_median / ops_f,
        .with_min_ns_per_op = @as(f64, @floatFromInt(minOf(with_ns[0..sample]))) / ops_f,
        .with_max_ns_per_op = @as(f64, @floatFromInt(maxOf(with_ns[0..sample]))) / ops_f,
        .without_median_ns_per_op = without_median / ops_f,
        .without_min_ns_per_op = @as(f64, @floatFromInt(minOf(without_ns[0..sample]))) / ops_f,
        .without_max_ns_per_op = @as(f64, @floatFromInt(maxOf(without_ns[0..sample]))) / ops_f,
        .median_delta_ns_per_op = (with_median - without_median) / ops_f,
        .median_overhead_percent = overhead_median / 1000.0,
        .p25_overhead_percent = percentileSorted(overhead_sorted[0..sample], 25) / 1000.0,
        .p75_overhead_percent = percentileSorted(overhead_sorted[0..sample], 75) / 1000.0,
        .min_overhead_percent = @as(f64, @floatFromInt(overhead_sorted[0])) / 1000.0,
        .max_overhead_percent = @as(f64, @floatFromInt(overhead_sorted[sample - 1])) / 1000.0,
        .checksum = reference,
    };
}

/// Runs the fuel-overhead benchmark, prints its table and verdict, and
/// returns the numbers so callers can reuse them.
pub fn run(io: std.Io, w: anytype, trials: usize) !Report {
    const clamped = @min(@max(trials, 1), max_trials);
    const iterations = @max(@as(u64, 1), default_ops_per_sample / add_body.len);

    const add = measureVariant(io, "add", &add_body, iterations, clamped);
    const mul = measureVariant(io, "mul", &mul_body, iterations, clamped);
    const max_overhead = @max(add.median_overhead_percent, mul.median_overhead_percent);
    const keep = max_overhead <= overhead_limit_percent;
    const report: Report = .{
        .variants = .{ add, mul },
        .trials = clamped,
        .samples = add.samples,
        .max_overhead_percent = max_overhead,
        .keep_per_instruction = keep,
    };

    try w.print(
        "\nfuel overhead (synthetic dispatch loop, {d} paired samples per variant," ++
            " median; {d} simulated instructions per run)\n",
        .{ add.samples, add.ops_per_sample },
    );
    for (report.variants) |variant| {
        try w.print(
            "{s} ({d} instr per run, {d} paired samples, checksum 0x{x:0>16})\n" ++
                "  with fuel  ns/op: median {d:.4}  min {d:.4}  max {d:.4}\n" ++
                "  without    ns/op: median {d:.4}  min {d:.4}  max {d:.4}\n" ++
                "  paired delta: median {d:.4} ns/op\n" ++
                "  paired overhead: median {d:.2}%  p25 {d:.2}%  p75 {d:.2}%" ++
                "  min {d:.2}%  max {d:.2}%\n",
            .{
                variant.name,
                variant.ops_per_sample,
                variant.samples,
                variant.checksum,
                variant.with_median_ns_per_op,
                variant.with_min_ns_per_op,
                variant.with_max_ns_per_op,
                variant.without_median_ns_per_op,
                variant.without_min_ns_per_op,
                variant.without_max_ns_per_op,
                variant.median_delta_ns_per_op,
                variant.median_overhead_percent,
                variant.p25_overhead_percent,
                variant.p75_overhead_percent,
                variant.min_overhead_percent,
                variant.max_overhead_percent,
            },
        );
    }
    try w.print(
        "verdict: max median overhead {d:.2}% (threshold {d:.0}%) -> {s}\n",
        .{
            max_overhead,
            overhead_limit_percent,
            if (keep)
                "keep per-instruction fuel"
            else
                "switch to per-block fuel",
        },
    );
    return report;
}
