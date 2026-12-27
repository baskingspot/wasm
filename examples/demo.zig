//! Native driver for `zig build demo`: runs the CLI showcase
//! (`examples/run.zig`) over the demo guests and checks the expected output.
//!
//! Takes the artifact paths as positional arguments, in the order build.zig
//! passes them:
//!
//!   demo <run> <hello-wasm> <args-env-file-wasm> <escape-wasm> <plugin-wasm>
//!
//! Each case runs in a fresh sandbox under `/tmp` with a `scratch/` preopen,
//! an `outside/secret.txt` neighbor, and a `scratch/link -> ../outside`
//! symlink, then prints the command, the child output, and `PASS` or `FAIL`.

const std = @import("std");
const Io = std.Io;

const env_name = "WASM_ACCEPT_ENV";
const env_value = "beta";
const secret_contents = "classified-payload\n";

const usage =
    \\usage: demo <run-exe> <hello-wasm> <args-env-file-wasm> <escape-wasm> <plugin-wasm>
    \\
;

const Paths = struct {
    run: []const u8,
    hello: []const u8,
    args_env_file: []const u8,
    escape: []const u8,
    plugin: []const u8,
};

const Compare = struct {
    success: bool = true,
    stdout_contains: []const []const u8 = &.{},
    stdout_excludes: []const []const u8 = &.{},
    stderr_contains: []const []const u8 = &.{},
    combined_contains: []const []const u8 = &.{},
};

const Case = struct {
    label: []const u8,
    title: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    compare: Compare,
};

const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    env: *const std.process.Environ.Map,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var out_file: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};

    const raw_args = try init.minimal.args.toSlice(arena);
    if (raw_args.len != 6) {
        std.debug.print("{s}", .{usage});
        return 2;
    }

    const cwd = try std.process.currentPathAlloc(io, arena);
    const paths: Paths = .{
        .run = try absolutePath(arena, cwd, raw_args[1]),
        .hello = try absolutePath(arena, cwd, raw_args[2]),
        .args_env_file = try absolutePath(arena, cwd, raw_args[3]),
        .escape = try absolutePath(arena, cwd, raw_args[4]),
        .plugin = try absolutePath(arena, cwd, raw_args[5]),
    };

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put(env_name, env_value);

    var tmp: Io.Dir = try .openDirAbsolute(io, "/tmp", .{});
    defer tmp.close(io);

    var nonce_bytes: [8]u8 = undefined;
    io.random(&nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);

    const root_rel = try arena.print("wasm-demo-{x}", .{nonce});
    errdefer tmp.deleteTree(io, root_rel) catch {};

    const root_abs = try Io.Dir.path.join(arena, &.{ "/tmp", root_rel });
    const scratch_rel = try Io.Dir.path.join(arena, &.{ root_rel, "scratch" });
    const outside_rel = try Io.Dir.path.join(arena, &.{ root_rel, "outside" });
    try tmp.createDirPath(io, scratch_rel);
    try tmp.createDirPath(io, outside_rel);

    const secret_rel = try Io.Dir.path.join(arena, &.{ outside_rel, "secret.txt" });
    try tmp.writeFile(io, .{ .sub_path = secret_rel, .data = secret_contents });

    // `../outside` is relative to the link's directory, `scratch/`.
    const link_rel = try Io.Dir.path.join(arena, &.{ scratch_rel, "link" });
    try tmp.symLink(io, "../outside", link_rel, .{ .is_directory = true });

    defer tmp.deleteTree(io, root_rel) catch |err| {
        std.debug.print("demo: failed to remove {s}: {s}\n", .{ root_abs, @errorName(err) });
    };

    var ctx: Context = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .out = out,
        .env = &env,
    };

    const cases = [_]Case{
        .{
            .label = "A",
            .title = "run hello.wasm",
            .argv = &.{ paths.run, "run", paths.hello },
            .cwd = root_abs,
            .compare = .{
                .combined_contains = &.{"hello, world"},
            },
        },
        .{
            .label = "B",
            .title = "run args_env_file.wasm with preopen, env, and guest args",
            .argv = &.{
                paths.run,
                "run",
                "--dir",
                "scratch",
                "--env",
                "WASM_ACCEPT_ENV=beta",
                paths.args_env_file,
                "--",
                "alpha",
            },
            .cwd = root_abs,
            .compare = .{
                .stdout_contains = &.{"file=arg=alpha env=beta"},
            },
        },
        .{
            .label = "C",
            .title = "run escape.wasm inside the sandbox",
            .argv = &.{ paths.run, "run", "--dir", "scratch", paths.escape },
            .cwd = root_abs,
            .compare = .{
                .stdout_contains = &.{
                    "blocked ../outside/secret.txt",
                    "blocked link/secret.txt",
                },
                // The blocked paths name `secret.txt`; the file's contents are
                // the secret that must not appear.
                .stdout_excludes = &.{ "LEAK", "classified-payload" },
            },
        },
        .{
            .label = "D",
            .title = "call add 2 3 in plugin.wasm",
            .argv = &.{ paths.run, "call", paths.plugin, "add", "2", "3" },
            .cwd = root_abs,
            .compare = .{
                .stdout_contains = &.{ "[guest] hello from wasm", "result: i64 5" },
            },
        },
        .{
            .label = "E",
            .title = "call spin with a 500-instruction fuel budget",
            .argv = &.{ paths.run, "call", "--fuel", "500", paths.plugin, "spin" },
            .cwd = root_abs,
            .compare = .{
                .success = false,
                .stderr_contains = &.{"trap: FuelExhausted"},
            },
        },
    };

    const total = cases.len;
    var passed: usize = 0;
    for (cases) |case| {
        if (try runCase(&ctx, case)) passed += 1;
    }

    try out.print("demo: {d}/{d} passed\n", .{ passed, total });
    return if (passed == total) 0 else 1;
}

fn absolutePath(arena: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
    if (Io.Dir.path.isAbsolute(path)) return path;
    return Io.Dir.path.resolveAlloc(arena, &.{ cwd, path });
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

fn runCase(ctx: *Context, case: Case) !bool {
    try ctx.out.print("== {s}: {s}\n", .{ case.label, case.title });
    try ctx.out.writeAll("$ ");
    for (case.argv, 0..) |arg, i| {
        if (i > 0) try ctx.out.writeByte(' ');
        try ctx.out.writeAll(arg);
    }
    try ctx.out.writeByte('\n');

    const run = std.process.run(ctx.gpa, ctx.io, .{
        .argv = case.argv,
        .cwd = .{ .path = case.cwd },
        .environ_map = ctx.env,
    }) catch |err| {
        try ctx.out.print("FAIL {s}: {s}: could not run: {s}\n", .{
            case.label, case.title, @errorName(err),
        });
        return false;
    };
    defer ctx.gpa.free(run.stdout);
    defer ctx.gpa.free(run.stderr);

    try writeChild(ctx.out, run.stdout);
    try writeChild(ctx.out, run.stderr);

    var failures: std.ArrayList([]const u8) = .empty;
    const term_ok = if (case.compare.success) run.term.success() else !run.term.success();
    if (!term_ok) {
        const message = try ctx.arena.print("unexpected status: {f}", .{run.term});
        try failures.append(ctx.arena, message);
    }
    for (case.compare.stdout_contains) |needle| {
        if (contains(run.stdout, needle)) continue;
        const message = try ctx.arena.print("stdout missing \"{s}\"", .{needle});
        try failures.append(ctx.arena, message);
    }
    for (case.compare.stdout_excludes) |needle| {
        if (!contains(run.stdout, needle)) continue;
        const message = try ctx.arena.print("stdout contains \"{s}\"", .{needle});
        try failures.append(ctx.arena, message);
    }
    for (case.compare.stderr_contains) |needle| {
        if (contains(run.stderr, needle)) continue;
        const message = try ctx.arena.print("stderr missing \"{s}\"", .{needle});
        try failures.append(ctx.arena, message);
    }
    for (case.compare.combined_contains) |needle| {
        if (contains(run.stdout, needle) or contains(run.stderr, needle)) continue;
        const message = try ctx.arena.print("output missing \"{s}\"", .{needle});
        try failures.append(ctx.arena, message);
    }

    if (failures.items.len == 0) {
        try ctx.out.print("PASS {s}: {s}\n\n", .{ case.label, case.title });
        return true;
    }
    try ctx.out.print("FAIL {s}: {s}\n", .{ case.label, case.title });
    for (failures.items) |message| {
        try ctx.out.print("  - {s}\n", .{message});
    }
    try ctx.out.writeByte('\n');
    return false;
}

fn writeChild(out: *Io.Writer, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    try out.writeAll(bytes);
    if (bytes[bytes.len - 1] != '\n') try out.writeByte('\n');
}
