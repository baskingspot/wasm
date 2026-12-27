//! Interpreter benchmarks over fixed `.wasm` fixtures in `bench/fixtures/`.
//!
//! Each fixture exports one `(param i64) (result i64)` function that runs a
//! loop `count` times. The module is compiled once, then every warmup and
//! trial spawns a fresh instance, calls the export, and reads the retired
//! instruction count from fuel accounting (`start_fuel - inst.fuel()`).
//!
//! These are local numbers for iterating, not claims. See `bench/README.md`
//! for the method and `docs/slop/results/bench-20261226.md` for a recorded run.

const std = @import("std");

const wasm = @import("wasm");

const fuel_bench = @import("fuel.zig");

const max_module_bytes = 1 << 20;

/// Large enough that no benchmark run exhausts fuel; the retired instruction
/// count is `start_fuel - inst.fuel()`.
const bench_limits: wasm.Limits = .{ .fuel = 1_000_000_000 };

/// Compile and spawn measurement iterations for the `empty` fixture.
const compile_spawn_iters: usize = 20_000;

const Benchmark = struct {
    /// Stripped `.wasm`/`.wat` name under `bench/fixtures/` and export name.
    name: []const u8,
    export_name: []const u8,
    default_iterations: u64,
    /// Expected checksum for `default_iterations`, verified against a Python
    /// reference of the WAT arithmetic before this file was committed.
    expected_checksum: i64,
};

const benchmarks = [_]Benchmark{
    .{
        .name = "numeric_loop",
        .export_name = "numeric_loop",
        .default_iterations = 200_000,
        .expected_checksum = -210842101735793063,
    },
    .{
        .name = "call_loop",
        .export_name = "call_loop",
        .default_iterations = 200_000,
        .expected_checksum = 3895207369243454017,
    },
    .{
        .name = "memory_loop",
        .export_name = "memory_loop",
        .default_iterations = 200_000,
        .expected_checksum = 5396416649240458261,
    },
    .{
        .name = "dispatch_loop",
        .export_name = "dispatch_loop",
        .default_iterations = 200_000,
        .expected_checksum = -4670133139947540463,
    },
    .{
        .name = "bulk_loop",
        .export_name = "bulk_loop",
        .default_iterations = 200_000,
        .expected_checksum = 2471084759206971141,
    },
};

const Options = struct {
    iterations: ?u64 = null,
    trials: usize = 5,
    filter: ?[]const u8 = null,
};

const Row = struct {
    name: []const u8,
    iterations: u64,
    instr: u64,
    median_ns: f64,
    min_ns: f64,
    checksum: i64,
};

fn readFixture(gpa: std.mem.Allocator, io: std.Io, name: []const u8) ![]u8 {
    var path_buf: [128]u8 = undefined;
    const path = try std.mem.print(&path_buf, "bench/fixtures/{s}.wasm", .{name});
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_module_bytes));
}

fn parseUnsigned(text: []const u8) !u64 {
    return std.fmt.parseUnsigned(u64, text, 10);
}

fn parseArgs(args: []const []const u8) !Options {
    var options: Options = .{};
    // `just bench -- --filter=x` forwards the literal `--` as a passthrough
    // argument, so the binary sees `--` before its real flags. Skip exactly
    // one leading `--` so both spellings work.
    var i: usize = 1;
    if (args.len > 1 and std.mem.eql(u8, args[1], "--")) i = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        }
        const flag_value = struct {
            fn get(all: []const []const u8, index: *usize) ?[]const u8 {
                const current = all[index.*];
                if (std.mem.findScalar(u8, current, '=')) |eq| {
                    return current[eq + 1 ..];
                }
                if (index.* + 1 < all.len) {
                    index.* += 1;
                    return all[index.*];
                }
                return null;
            }
        }.get;

        if (std.mem.eql(u8, arg, "--iterations") or
            std.mem.startsWith(u8, arg, "--iterations="))
        {
            const value = flag_value(args, &i) orelse return error.MissingFlagValue;
            const parsed = try parseUnsigned(value);
            if (parsed > std.math.maxInt(i64)) return error.IterationsTooLarge;
            options.iterations = parsed;
        } else if (std.mem.eql(u8, arg, "--trials") or
            std.mem.startsWith(u8, arg, "--trials="))
        {
            const value = flag_value(args, &i) orelse return error.MissingFlagValue;
            const parsed = try parseUnsigned(value);
            if (parsed == 0 or parsed > 64) return error.BadTrials;
            options.trials = @intCast(parsed);
        } else if (std.mem.eql(u8, arg, "--filter") or
            std.mem.startsWith(u8, arg, "--filter="))
        {
            options.filter = flag_value(args, &i) orelse return error.MissingFlagValue;
        } else {
            std.debug.print("bench: unknown argument `{s}`\n", .{arg});
            return error.UnknownArgument;
        }
    }
    return options;
}

fn medianSorted(samples: []i96) f64 {
    std.mem.sort(i96, samples, {}, std.sort.asc(i96));
    const mid = samples.len / 2;
    if (samples.len % 2 == 1) return @floatFromInt(samples[mid]);
    const sum: i96 = samples[mid - 1] + samples[mid];
    return @as(f64, @floatFromInt(sum)) / 2.0;
}

fn runBenchmark(
    gpa: std.mem.Allocator,
    io: std.Io,
    bench: Benchmark,
    iterations: u64,
    trials: usize,
) !Row {
    const bytes = try readFixture(gpa, io, bench.name);
    defer gpa.free(bytes);

    var module: wasm.Module = try .compile(gpa, bytes, .{});
    defer module.deinit();

    const expected: ?i64 = if (iterations == bench.default_iterations)
        bench.expected_checksum
    else
        null;

    // Warmup: one full spawn and call, checked for the expected result.
    var warmup: wasm.Instance = try .spawn(gpa, &module, .{ .limits = bench_limits });
    defer warmup.deinit();
    const count: i64 = @intCast(iterations);
    const warmup_results = try warmup.call(bench.export_name, .{count});
    const warmup_checksum = warmup_results.single().i64;
    const warmup_instr = bench_limits.fuel - warmup.fuel();
    if (expected) |want| {
        if (warmup_checksum != want) {
            std.debug.print(
                "bench: {s} checksum mismatch: got {d} expected {d}\n",
                .{ bench.name, warmup_checksum, want },
            );
            return error.ChecksumMismatch;
        }
    }

    var samples: [64]i96 = undefined;
    var checksum = warmup_checksum;
    var instr = warmup_instr;
    for (0..trials) |trial| {
        var inst: wasm.Instance = try .spawn(gpa, &module, .{ .limits = bench_limits });
        defer inst.deinit();
        const start: std.Io.Timestamp = .now(io, .awake);
        const results = try inst.call(bench.export_name, .{count});
        const end: std.Io.Timestamp = .now(io, .awake);
        const got_checksum = results.single().i64;
        const got_instr = bench_limits.fuel - inst.fuel();
        if (got_checksum != checksum) {
            std.debug.print(
                "bench: {s} checksum changed between runs: {d} vs {d}\n",
                .{ bench.name, got_checksum, checksum },
            );
            return error.ChecksumMismatch;
        }
        if (got_instr != instr) {
            std.debug.print(
                "bench: {s} instruction count changed between runs: {d} vs {d}\n",
                .{ bench.name, got_instr, instr },
            );
            return error.UnstableInstructionCount;
        }
        checksum = got_checksum;
        instr = got_instr;
        samples[trial] = start.durationTo(end).nanoseconds;
    }

    const median_ns = medianSorted(samples[0..trials]);
    var min_ns: i96 = samples[0];
    for (samples[1..trials]) |sample| min_ns = @min(min_ns, sample);

    return .{
        .name = bench.name,
        .iterations = iterations,
        .instr = instr,
        .median_ns = median_ns,
        .min_ns = @floatFromInt(min_ns),
        .checksum = checksum,
    };
}

fn runCompileSpawn(
    gpa: std.mem.Allocator,
    io: std.Io,
    w: anytype,
) !void {
    const bytes = try readFixture(gpa, io, "empty");
    defer gpa.free(bytes);

    // Compile + deinit cost.
    for (0..1000) |_| {
        var module: wasm.Module = try .compile(gpa, bytes, .{});
        module.deinit();
    }
    const compile_start: std.Io.Timestamp = .now(io, .awake);
    for (0..compile_spawn_iters) |_| {
        var module: wasm.Module = try .compile(gpa, bytes, .{});
        module.deinit();
    }
    const compile_end: std.Io.Timestamp = .now(io, .awake);
    const compile_ns = @as(f64, @floatFromInt(
        compile_start.durationTo(compile_end).nanoseconds,
    )) / @as(f64, compile_spawn_iters);

    var module: wasm.Module = try .compile(gpa, bytes, .{});
    defer module.deinit();

    // Spawn + deinit cost with default Limits.
    for (0..1000) |_| {
        var inst: wasm.Instance = try .spawn(gpa, &module, .{});
        inst.deinit();
    }
    const spawn_start: std.Io.Timestamp = .now(io, .awake);
    for (0..compile_spawn_iters) |_| {
        var inst: wasm.Instance = try .spawn(gpa, &module, .{});
        inst.deinit();
    }
    const spawn_end: std.Io.Timestamp = .now(io, .awake);
    const spawn_ns = @as(f64, @floatFromInt(
        spawn_start.durationTo(spawn_end).nanoseconds,
    )) / @as(f64, compile_spawn_iters);

    try w.print(
        "\ncompile + spawn (empty.wasm, {d} bytes, {d} iterations each, mean)\n",
        .{ bytes.len, compile_spawn_iters },
    );
    try w.print(
        "  compile+deinit: {d:.1} ns/module\n" ++
            "  spawn+deinit (default Limits): {d:.1} ns/instance\n",
        .{ compile_ns, spawn_ns },
    );
}

fn printHelp() void {
    std.debug.print(
        "usage: bench [--iterations=N] [--trials=R] [--filter=SUBSTR]\n" ++
            "  --iterations=N  loop count for every benchmark (default: per fixture)\n" ++
            "  --trials=R      timed trials per benchmark, 1..64 (default: 5)\n" ++
            "  --filter=S      only benchmarks whose name contains S\n",
        .{},
    );
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const cli = try init.minimal.args.toSlice(arena);

    const options = parseArgs(cli) catch |err| switch (err) {
        error.HelpRequested => {
            printHelp();
            return 0;
        },
        else => {
            printHelp();
            return 2;
        },
    };

    var stdout_buffer: [8192]u8 = undefined;
    var file_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const w = &file_writer.interface;

    try w.print(
        "wasm interpreter benchmarks (ReleaseFast, {d} trials)\n",
        .{options.trials},
    );
    try w.writeAll(
        "benchmark       iterations  instr       ns/op        MIPS  ns/instr  checksum\n",
    );

    var rows: [benchmarks.len]Row = undefined;
    var row_count: usize = 0;
    for (benchmarks) |bench| {
        if (options.filter) |filter| {
            if (std.mem.find(u8, bench.name, filter) == null) continue;
        }
        const iterations = options.iterations orelse bench.default_iterations;
        const row = try runBenchmark(gpa, io, bench, iterations, options.trials);
        rows[row_count] = row;
        row_count += 1;

        const median_ns = row.median_ns;
        const instr_f: f64 = @floatFromInt(row.instr);
        const mips = if (median_ns > 0) instr_f * 1000.0 / median_ns else 0.0;
        const ns_per_instr = if (row.instr > 0) median_ns / instr_f else 0.0;
        const checksum_bits: u64 = @bitCast(row.checksum);
        try w.print(
            "{s: <14} {d: >10}  {d: >9}  {d: >9.1}  {d: >8.2}  {d: >8.3}  0x{x:0>16}\n",
            .{
                row.name,
                row.iterations,
                row.instr,
                median_ns,
                mips,
                ns_per_instr,
                checksum_bits,
            },
        );
    }

    if (row_count == 0) {
        std.debug.print("bench: no benchmarks matched the filter\n", .{});
        return 1;
    }

    try w.writeAll("min ns/op (best trial):");
    for (rows[0..row_count]) |row| {
        try w.print("  {s} {d:.1}", .{ row.name, row.min_ns });
    }
    try w.writeAll("\n");

    if (options.filter == null) {
        try runCompileSpawn(gpa, io, w);
        _ = try fuel_bench.run(io, w, options.trials);
    }

    try file_writer.flush();
    return 0;
}
