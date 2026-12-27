//! Interpreter benchmarks over fixed `.wasm` fixtures embedded from
//! `bench/fixtures/`.
//!
//! Each fixture exports one `(param i64) (result i64)` function that runs a
//! loop `count` times. The module is compiled once, then the timed loop spawns
//! an instance with effectively unlimited fuel, calls the export with 200,000
//! iterations per benchmarking iteration, and checks the returned checksum.
//! Retired instruction counts come from fuel accounting (`start_fuel -
//! inst.fuel()`), checked once before timing and reported as `wasm_instr/op`.
//!
//! The suite runs through testingx's Go-style benchmark engine, so output is
//! benchfmt text and benchstat-compatible. These are local numbers for
//! iterating, not claims. See `bench/README.md` for the method and
//! `docs/slop/results/bench-20261226.md` for a recorded run.

const std = @import("std");

const testingx = @import("testingx");
const wasm = @import("wasm");

const fuel_bench = @import("fuel.zig");

/// Loop count passed to each fixture export per benchmark iteration.
const bench_iterations: i64 = 200_000;

/// Large enough for the correctness check run to never run out of fuel.
const verify_fuel: u64 = 1_000_000_000;

/// Effectively unlimited fuel for the timed instance: the interpreter pays
/// one fuel unit per retired instruction, so a benchtime-long run must not
/// exhaust it. The retired count is measured on a separate short run.
const timed_fuel: u64 = std.math.maxInt(u64);

const Fixture = struct {
    export_name: []const u8,
    bytes: []const u8,
    /// Expected checksum for `bench_iterations`, verified against a Python
    /// reference of the WAT arithmetic before this file was committed.
    expected_checksum: i64,
    /// Exact retired instruction count for `bench_iterations`, from fuel
    /// accounting. Deterministic for a given module.
    expected_instr: u64,
};

const numeric_loop: Fixture = .{
    .export_name = "numeric_loop",
    .bytes = @embedFile("fixtures/numeric_loop.wasm"),
    .expected_checksum = -210842101735793063,
    .expected_instr = 5_400_012,
};

const call_loop: Fixture = .{
    .export_name = "call_loop",
    .bytes = @embedFile("fixtures/call_loop.wasm"),
    .expected_checksum = 3895207369243454017,
    .expected_instr = 4_200_010,
};

const memory_loop: Fixture = .{
    .export_name = "memory_loop",
    .bytes = @embedFile("fixtures/memory_loop.wasm"),
    .expected_checksum = 5396416649240458261,
    .expected_instr = 7_200_010,
};

const dispatch_loop: Fixture = .{
    .export_name = "dispatch_loop",
    .bytes = @embedFile("fixtures/dispatch_loop.wasm"),
    .expected_checksum = -4670133139947540463,
    .expected_instr = 5_200_010,
};

const bulk_loop: Fixture = .{
    .export_name = "bulk_loop",
    .bytes = @embedFile("fixtures/bulk_loop.wasm"),
    .expected_checksum = 2471084759206971141,
    .expected_instr = 7_600_010,
};

const empty_wasm = @embedFile("fixtures/empty.wasm");

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.add("NumericLoop", benchmarkNumericLoop);
    try b.add("CallLoop", benchmarkCallLoop);
    try b.add("MemoryLoop", benchmarkMemoryLoop);
    try b.add("DispatchLoop", benchmarkDispatchLoop);
    try b.add("BulkLoop", benchmarkBulkLoop);
    try b.add("Compile", benchmarkCompile);
    try b.add("Spawn", benchmarkSpawn);
    try b.add("FuelAddWith", benchmarkFuelAddWith);
    try b.add("FuelAddWithout", benchmarkFuelAddWithout);
    try b.add("FuelMulWith", benchmarkFuelMulWith);
    try b.add("FuelMulWithout", benchmarkFuelMulWithout);
}

pub fn benchmarkNumericLoop(b: *testingx.B) !void {
    try loopBench(b, numeric_loop);
}

pub fn benchmarkCallLoop(b: *testingx.B) !void {
    try loopBench(b, call_loop);
}

pub fn benchmarkMemoryLoop(b: *testingx.B) !void {
    try loopBench(b, memory_loop);
}

pub fn benchmarkDispatchLoop(b: *testingx.B) !void {
    try loopBench(b, dispatch_loop);
}

pub fn benchmarkBulkLoop(b: *testingx.B) !void {
    try loopBench(b, bulk_loop);
}

/// Compiles and validates one fixture function body per benchmarking
/// iteration, with the module compiled once and the instance reused.
fn loopBench(b: *testingx.B, fixture: Fixture) !void {
    const gpa = b.allocator;

    var module: wasm.Module = try .compile(gpa, fixture.bytes, .{});
    defer module.deinit();

    // Correctness check off the clock: one fresh instance proves both the
    // checksum and the retired instruction count before any timing.
    {
        var check: wasm.Instance = try .spawn(
            gpa,
            &module,
            .{ .limits = .{ .fuel = verify_fuel } },
        );
        defer check.deinit();
        const results = try check.call(fixture.export_name, .{bench_iterations});
        const retired = verify_fuel - check.fuel();
        if (results.single().i64 != fixture.expected_checksum) return b.fail();
        if (retired != fixture.expected_instr) return b.fail();
    }

    var inst: wasm.Instance = try .spawn(
        gpa,
        &module,
        .{ .limits = .{ .fuel = timed_fuel } },
    );
    defer inst.deinit();

    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const results = try inst.call(fixture.export_name, .{bench_iterations});
        const checksum = results.single().i64;
        if (checksum != fixture.expected_checksum) return b.fail();
        sink = checksum;
    }
    try b.reportMetric(@floatFromInt(fixture.expected_instr), "wasm_instr/op");
}

/// Compile and deinit `empty.wasm` once per benchmarking iteration.
pub fn benchmarkCompile(b: *testingx.B) !void {
    const gpa = b.allocator;
    b.setBytes(@intCast(empty_wasm.len));
    b.reportAllocs();

    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var module: wasm.Module = try .compile(gpa, empty_wasm, .{});
        sink ^= module.bytes.len;
        module.deinit();
    }
}

/// Spawn and deinit an instance of one compiled `empty.wasm` per benchmarking
/// iteration, with default `Limits`.
pub fn benchmarkSpawn(b: *testingx.B) !void {
    const gpa = b.allocator;

    var module: wasm.Module = try .compile(gpa, empty_wasm, .{});
    defer module.deinit();
    b.reportAllocs();

    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var inst: wasm.Instance = try .spawn(gpa, &module, .{});
        sink ^= inst.fuel();
        inst.deinit();
    }
}

pub fn benchmarkFuelAddWith(b: *testingx.B) !void {
    try fuelBench(b, .add, true);
}

pub fn benchmarkFuelAddWithout(b: *testingx.B) !void {
    try fuelBench(b, .add, false);
}

pub fn benchmarkFuelMulWith(b: *testingx.B) !void {
    try fuelBench(b, .mul, true);
}

pub fn benchmarkFuelMulWithout(b: *testingx.B) !void {
    try fuelBench(b, .mul, false);
}

/// Runs one 2.5-million-simulated-instruction synthetic body per benchmark
/// iteration, with the fuel bookkeeping present or compiled out.
fn fuelBench(
    b: *testingx.B,
    comptime variant: fuel_bench.Variant,
    comptime with_fuel: bool,
) !void {
    // The verification pass proves both variants retire the same count and
    // state, and that the fuel check is live in the counted loop.
    if (!fuel_bench.verify(variant)) return b.fail();
    const expected = fuel_bench.expectedChecksum(variant);

    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const checksum = fuel_bench.run(variant, with_fuel);
        if (checksum != expected) return b.fail();
        sink = checksum;
    }
    try b.reportMetric(@floatFromInt(fuel_bench.ops_per_run), "sim_instr/op");
}
