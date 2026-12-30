//! WAST conformance runner CLI.
//!
//! Reads `.wast` files (or directories of them), drives each script command
//! against the `wasm` library through `runner.zig`, and reports per-file
//! pass/fail/skip counts. With no path arguments it runs the vendored testsuite
//! under `test/testsuite/`, the older spec scripts under `test/spec/`, and this
//! repository's own scripts under `test/wast/fixtures/`.
//!
//! A run also fails when it checks something other than what is recorded: a
//! script whose counts differ from `test/wast/expected.txt`, a recorded script
//! that did not run, a skip-list entry that skipped nothing, or a selection that
//! ran no script at all.
//!
//! Usage: `zig build wast -- [--filter=SUBSTR] [--verbose] [paths...]`
//! A single leading `--` is ignored so `just wast -- -- path` style
//! invocations still parse paths.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Baseline = @import("Baseline.zig");
const runner = @import("runner.zig");
const script = @import("script.zig");
const sexpr = @import("sexpr.zig");

const default_dirs = [_][]const u8{ "test/testsuite", "test/spec", "test/wast/fixtures" };
const skip_list_path = "docs/slop/wast-skip.txt";
const baseline_path = "test/wast/expected.txt";
const max_failures_per_file: usize = 20;
const max_list_bytes = 16 * 1024 * 1024;

const Options = struct {
    paths: std.ArrayList([]const u8) = .empty,
    filter: ?[]const u8 = null,
    verbose: bool = false,
};

fn parseArgs(gpa: Allocator, cli: []const [:0]const u8) !Options {
    var options: Options = .{};
    var i: usize = 1;
    // `zig build wast -- -- path` forwards the literal `--` as the first
    // argument; ignore one so the remaining arguments parse normally.
    if (i < cli.len and std.mem.eql(u8, cli[i], "--")) i += 1;
    while (i < cli.len) : (i += 1) {
        const arg = cli[i];
        if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "--filter")) {
            i += 1;
            if (i >= cli.len) return error.MissingFilterValue;
            options.filter = cli[i];
        } else if (std.mem.startsWith(u8, arg, "--filter=")) {
            options.filter = arg["--filter=".len..];
        } else if (arg.len > 0 and arg[0] == '-') {
            return error.UnknownFlag;
        } else {
            try options.paths.append(gpa, arg);
        }
    }
    return options;
}

fn printUsage() void {
    std.debug.print(
        "usage: wast [--filter=SUBSTR] [--verbose] [paths...]\n" ++
            "  paths are .wast files or directories searched for *.wast;\n" ++
            "  with no paths, runs the vendored and local spec scripts\n",
        .{},
    );
}

fn hasWastExtension(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".wast");
}

/// Appends every `.wast` file under `root` (or `root` itself when it is a
/// file) to `out`. Directory walks are recursive and include subdirectories
/// such as `proposals/` and `legacy/`.
fn collectWastFiles(
    gpa: Allocator,
    io: Io,
    root: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    const stat = try Io.Dir.cwd().statFile(io, root, .{});
    if (stat.kind != .directory) {
        const copy = try gpa.dupe(u8, root);
        errdefer gpa.free(copy);
        try out.append(gpa, copy);
        return;
    }
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    const trimmed = std.mem.trimEnd(u8, root, "/");
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!hasWastExtension(entry.path)) continue;
        const full = try gpa.print("{s}/{s}", .{ trimmed, entry.path });
        errdefer gpa.free(full);
        try out.append(gpa, full);
    }
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn readList(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_list_bytes));
}

/// Compares a finished script with its recorded counts. Returns false, after
/// printing the line that `expected.txt` would need, when they differ.
fn checkCounts(
    out: *Io.Writer,
    baseline: *Baseline,
    path: []const u8,
    outcome: runner.FileOutcome,
    require_record: bool,
) !bool {
    const counts: Baseline.Counts = .{ .passed = outcome.passed, .skipped = outcome.skipped };
    switch (baseline.check(path, counts)) {
        .match => return true,
        .mismatch => |want| try out.print(
            "  {s}: expected {d} passed, {d} skipped\n",
            .{ path, want.passed, want.skipped },
        ),
        .unrecorded => {
            if (!require_record) return true;
            try out.print("  {s}: not recorded\n", .{path});
        },
    }
    try out.print("  {s} line for this run: {s}\t{d}\t{d}\n", .{
        baseline_path, path, counts.passed, counts.skipped,
    });
    return false;
}

/// After a run over every script: reports recorded scripts that did not run and
/// skip entries that skipped nothing. Returns the number of problems.
fn checkCoverage(
    out: *Io.Writer,
    baseline: *const Baseline,
    skips: []const runner.SkipEntry,
) !usize {
    var problems: usize = 0;
    var from: usize = 0;
    while (baseline.nextUnseen(&from)) |path| {
        try out.print("FAIL {s}: recorded in {s} but did not run\n", .{ path, baseline_path });
        problems += 1;
    }
    for (skips) |entry| {
        if (entry.used) continue;
        try out.print("FAIL {s}: unused entry {s}", .{ skip_list_path, entry.path });
        if (entry.line) |line| try out.print(":{d}", .{line});
        try out.writeByte('\n');
        problems += 1;
    }
    return problems;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const cli = try init.minimal.args.toSlice(arena);

    var options = parseArgs(arena, cli) catch |err| {
        printUsage();
        std.debug.print("wast: {s}\n", .{@errorName(err)});
        return 2;
    };
    const default_paths = options.paths.items.len == 0;
    if (default_paths) try options.paths.appendSlice(arena, &default_dirs);
    const full_run = default_paths and options.filter == null;

    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |path| gpa.free(path);
        files.deinit(gpa);
    }
    for (options.paths.items) |root| {
        collectWastFiles(gpa, io, root, &files) catch |err| {
            std.debug.print("wast: cannot collect {s}: {s}\n", .{ root, @errorName(err) });
            return 2;
        };
    }
    std.mem.sort([]const u8, files.items, {}, pathLessThan);

    if (files.items.len == 0) {
        std.debug.print("wast: no .wast files matched\n", .{});
        return 1;
    }

    const skip_text = readList(arena, io, skip_list_path) catch |err| {
        std.debug.print("wast: cannot read {s}: {s}\n", .{ skip_list_path, @errorName(err) });
        return 2;
    };
    const skips = try runner.parseSkipList(arena, skip_text);
    const baseline_text = readList(arena, io, baseline_path) catch |err| {
        std.debug.print("wast: cannot read {s}: {s}\n", .{ baseline_path, @errorName(err) });
        return 2;
    };
    var baseline = Baseline.parse(arena, baseline_text) catch |err| {
        std.debug.print("wast: cannot parse {s}: {s}\n", .{ baseline_path, @errorName(err) });
        return 2;
    };

    var assembler: runner.Assembler = try .init(gpa, io, init.environ_map);
    defer assembler.deinit();

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const out = &stdout_file.interface;

    var total_passed: usize = 0;
    var total_failed: usize = 0;
    var total_skipped: usize = 0;
    var files_run: usize = 0;
    var files_failed: usize = 0;
    var files_skipped: usize = 0;
    var problems: usize = 0;

    for (files.items) |path| {
        const rel = runner.skipRelativePath(path);
        if (options.filter) |needle| {
            if (std.mem.find(u8, rel, needle) == null and
                std.mem.find(u8, path, needle) == null)
            {
                continue;
            }
        }

        var sink: runner.FailureSink = .init(gpa);
        sink.limit = max_failures_per_file;
        defer sink.deinit();

        const outcome = runner.runFile(.{
            .gpa = gpa,
            .io = io,
            .assembler = &assembler,
            .verbose = options.verbose,
            .skips = skips,
            .failure_sink = &sink,
            .out = out,
        }, path, rel);

        if (outcome.skip_reason) |reason| {
            try out.print("SKIP {s} ({s})\n", .{ rel, reason });
            files_skipped += 1;
            total_skipped += outcome.skipped;
            continue;
        }

        files_run += 1;
        for (sink.items.items) |failure| {
            try out.print("  {s}:{d}: {s}\n", .{ failure.file, failure.line, failure.message });
        }
        if (sink.total > sink.items.items.len) {
            try out.print("  ... and {d} more failure(s)\n", .{
                sink.total - sink.items.items.len,
            });
        }

        const status = if (outcome.failed == 0) "PASS" else "FAIL";
        try out.print("{s} {s}: {d} passed, {d} failed, {d} skipped\n", .{
            status,
            rel,
            outcome.passed,
            outcome.failed,
            outcome.skipped,
        });

        total_passed += outcome.passed;
        total_failed += outcome.failed;
        total_skipped += outcome.skipped;
        if (outcome.failed > 0) {
            // The failures already explain why the counts are off.
            files_failed += 1;
        } else if (!try checkCounts(out, &baseline, rel, outcome, default_paths)) {
            problems += 1;
        }
    }

    // A failed script can stop before its skips, so coverage means something only
    // when every script passed.
    if (full_run and files_failed == 0) problems += try checkCoverage(out, &baseline, skips);
    if (files_run == 0) {
        try out.print("FAIL no script ran: {d} matched, and every match is skipped\n", .{
            files_skipped,
        });
        problems += 1;
    }

    try out.print(
        "total: {d} passed, {d} failed, {d} skipped across {d} files " ++
            "({d} failed files, {d} skipped files)\n",
        .{
            total_passed,
            total_failed,
            total_skipped,
            files_run + files_skipped,
            files_failed,
            files_skipped,
        },
    );
    if (problems > 0) try out.print("{d} coverage problem(s)\n", .{problems});
    try stdout_file.flush();

    return if (total_failed > 0 or problems > 0) 1 else 0;
}

const testing = std.testing;

test {
    _ = Baseline;
    _ = runner;
    _ = script;
    _ = sexpr;
}

test "checkCounts fails on drift, and on unrecorded scripts of the default run" {
    const gpa = testing.allocator;
    var baseline: Baseline = try .parse(gpa, "a.wast\t3\t1\n");
    defer baseline.deinit(gpa);
    var buffer: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);

    const same: runner.FileOutcome = .{ .passed = 3, .skipped = 1 };
    const fewer: runner.FileOutcome = .{ .passed = 2, .skipped = 2 };
    try testing.expect(try checkCounts(&out, &baseline, "a.wast", same, true));
    try testing.expectEqual(@as(usize, 0), out.buffered().len);
    try testing.expect(!try checkCounts(&out, &baseline, "a.wast", fewer, true));
    try testing.expect(std.mem.find(u8, out.buffered(), "a.wast\t2\t2\n") != null);
    try testing.expect(!try checkCounts(&out, &baseline, "b.wast", same, true));
    try testing.expect(try checkCounts(&out, &baseline, "b.wast", same, false));
}

test "checkCoverage counts scripts that did not run and unused skips" {
    const gpa = testing.allocator;
    var baseline: Baseline = try .parse(gpa, "a.wast\t1\t0\nb.wast\t1\t0\n");
    defer baseline.deinit(gpa);
    _ = baseline.check("a.wast", .{ .passed = 1, .skipped = 0 });
    var buffer: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);

    const skips = [_]runner.SkipEntry{
        .{ .path = "a.wast", .line = 4 },
        .{ .path = "c.wast", .used = true },
    };
    try testing.expectEqual(@as(usize, 2), try checkCoverage(&out, &baseline, &skips));
    try testing.expect(std.mem.find(u8, out.buffered(), "b.wast") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "a.wast:4") != null);
}

test "parseArgs skips one leading separator and keeps flags and paths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const with_separator = [_][:0]const u8{
        "wast", "--", "--verbose", "a.wast", "--filter=foo",
    };
    const options = try parseArgs(arena, &with_separator);
    try testing.expect(options.verbose);
    try testing.expectEqualStrings("foo", options.filter.?);
    try testing.expectEqual(@as(usize, 1), options.paths.items.len);
    try testing.expectEqualStrings("a.wast", options.paths.items[0]);

    const plain = [_][:0]const u8{ "wast", "test/testsuite/i32.wast", "-v" };
    const plain_options = try parseArgs(arena, &plain);
    try testing.expect(plain_options.verbose);
    try testing.expect(plain_options.filter == null);
    try testing.expectEqual(@as(usize, 1), plain_options.paths.items.len);
    try testing.expectEqualStrings(
        "test/testsuite/i32.wast",
        plain_options.paths.items[0],
    );

    // Only a single leading `--` is ignored.
    const twice = [_][:0]const u8{ "wast", "--", "--", "a.wast" };
    try testing.expectError(error.UnknownFlag, parseArgs(arena, &twice));

    const missing = [_][:0]const u8{ "wast", "--filter" };
    try testing.expectError(error.MissingFilterValue, parseArgs(arena, &missing));
}
