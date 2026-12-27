//! WAST conformance runner CLI.
//!
//! Reads `.wast` files (or directories of them), drives each script command
//! against the `wasm` library through `runner.zig`, and reports per-file
//! pass/fail/skip counts. With no path arguments it runs the whole vendored
//! testsuite under `test/testsuite/`.
//!
//! Usage: `zig build wast -- [--filter=SUBSTR] [--verbose] [paths...]`
//! A single leading `--` is ignored so `just wast -- -- path` style
//! invocations still parse paths.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const runner = @import("runner.zig");

const default_dir = "test/testsuite";
const skip_list_path = "docs/slop/wast-skip.txt";
const max_failures_per_file: usize = 20;
const max_skip_list_bytes = 16 * 1024 * 1024;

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
            "  with no paths, runs {s} recursively\n",
        .{default_dir},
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

/// Loads `docs/slop/wast-skip.txt`. The returned `SkipEntry` slices borrow the
/// contents of `text_out`, which the caller owns and must keep alive for as
/// long as the entries are used. A missing skip list yields no entries.
fn loadSkipList(
    gpa: Allocator,
    io: Io,
    text_out: *?[]u8,
) ![]runner.SkipEntry {
    const text = Io.Dir.cwd().readFileAlloc(
        io,
        skip_list_path,
        gpa,
        .limited(max_skip_list_bytes),
    ) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    errdefer gpa.free(text);
    const entries = try runner.parseSkipList(gpa, text);
    text_out.* = text;
    return entries;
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
    if (options.paths.items.len == 0) {
        try options.paths.append(arena, default_dir);
    }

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

    var skip_text: ?[]u8 = null;
    defer if (skip_text) |text| gpa.free(text);
    const skips = loadSkipList(gpa, io, &skip_text) catch |err| {
        std.debug.print("wast: cannot read {s}: {s}\n", .{ skip_list_path, @errorName(err) });
        return 2;
    };
    defer if (skips.len > 0) gpa.free(skips);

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
        if (outcome.failed > 0) files_failed += 1;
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
    try stdout_file.flush();

    return if (total_failed > 0) 1 else 0;
}

const testing = std.testing;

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
