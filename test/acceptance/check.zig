//! Acceptance checker for the `wasm` + `wasm-wasi` modules.
//!
//! Takes the guest artifacts and the `examples/run.zig` executable as
//! arguments, either positionally in the order build.zig passes them:
//!
//!   check <hello-native> <args-env-file-native> <stdio-native>
//!         <hello-wasm> <args-env-file-wasm> <stdio-wasm>
//!         <freestanding-wasm> <run>
//!
//! or with flags (`--native-hello`, `--native-args`, `--native-stdio`,
//! `--wasm-hello`, `--wasm-args`, `--wasm-stdio`, `--freestanding`, `--run`).
//!
//! Compares the native and wasm runs of `hello`, `args_env_file`, and the
//! stdio modes (exit status, stdout, stderr), then exercises the freestanding
//! exports directly.

const std = @import("std");

const wasm = @import("wasm");

const max_module_bytes = 64 * 1024 * 1024;
const env_name = "WASM_ACCEPT_ENV";
const env_value = "beta";
const guest_arg = "alpha";
const stdio_echo_input =
    "stdin to stdout through File.Reader.init and File.Writer.init\nsecond line\n";
const vectors_input = "abc";

const usage =
    \\usage: check <hello-native> <args-native> <stdio-native> <hello-wasm>
    \\             <args-wasm> <stdio-wasm> <freestanding> <run>
    \\   or: check --native-hello P --native-args P --native-stdio P
    \\              --wasm-hello P --wasm-args P --wasm-stdio P
    \\              --freestanding P --run P
    \\
;

const Paths = struct {
    native_hello: []const u8,
    native_args: []const u8,
    native_stdio: []const u8,
    wasm_hello: []const u8,
    wasm_args: []const u8,
    wasm_stdio: []const u8,
    freestanding: []const u8,
    run: []const u8,
};

const Pending = struct {
    native_hello: ?[]const u8 = null,
    native_args: ?[]const u8 = null,
    native_stdio: ?[]const u8 = null,
    wasm_hello: ?[]const u8 = null,
    wasm_args: ?[]const u8 = null,
    wasm_stdio: ?[]const u8 = null,
    freestanding: ?[]const u8 = null,
    run: ?[]const u8 = null,
};

const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    tmp: std.Io.Dir,
    env: *const std.process.Environ.Map,
    paths: Paths,
    nonce: u64,
    counter: usize = 0,
};

const Sandbox = struct {
    rel: []const u8,
    abs: []const u8,

    fn destroy(self: Sandbox, ctx: *Context) void {
        ctx.tmp.deleteTree(ctx.io, self.rel) catch |err| {
            std.debug.print(
                "check: failed to remove {s}: {s}\n",
                .{ self.abs, @errorName(err) },
            );
        };
    }
};

const CallCheck = struct {
    label: []const u8,
    func: []const u8,
    args: []const wasm.Value,
    expected: i32,
};

fn i32Bits(bits: u32) i32 {
    return @bitCast(bits);
}

const call_checks = [_]CallCheck{
    .{
        .label = "add(2,3)",
        .func = "add",
        .args = &.{ .{ .i32 = 2 }, .{ .i32 = 3 } },
        .expected = 5,
    },
    .{
        .label = "add(maxInt(i32),1)",
        .func = "add",
        .args = &.{ .{ .i32 = std.math.maxInt(i32) }, .{ .i32 = 1 } },
        .expected = std.math.minInt(i32),
    },
    .{
        .label = "hash(0)",
        .func = "hash",
        .args = &.{.{ .i32 = i32Bits(0) }},
        .expected = i32Bits(0),
    },
    .{
        .label = "hash(1)",
        .func = "hash",
        .args = &.{.{ .i32 = i32Bits(1) }},
        .expected = i32Bits(1_753_845_952),
    },
    .{
        .label = "hash(42)",
        .func = "hash",
        .args = &.{.{ .i32 = i32Bits(42) }},
        .expected = i32Bits(388_445_122),
    },
    .{
        .label = "hash(4294967295)",
        .func = "hash",
        .args = &.{.{ .i32 = i32Bits(4_294_967_295) }},
        .expected = i32Bits(1_734_902_346),
    },
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var file_writer: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &file_writer.interface;
    defer out.flush() catch {};

    const cli = try init.minimal.args.toSlice(arena);
    const raw = parsePaths(cli) catch {
        std.debug.print("{s}", .{usage});
        return 2;
    };

    const cwd = try std.process.currentPathAlloc(io, arena);
    const paths: Paths = .{
        .native_hello = try absolutePath(arena, cwd, raw.native_hello),
        .native_args = try absolutePath(arena, cwd, raw.native_args),
        .native_stdio = try absolutePath(arena, cwd, raw.native_stdio),
        .wasm_hello = try absolutePath(arena, cwd, raw.wasm_hello),
        .wasm_args = try absolutePath(arena, cwd, raw.wasm_args),
        .wasm_stdio = try absolutePath(arena, cwd, raw.wasm_stdio),
        .freestanding = try absolutePath(arena, cwd, raw.freestanding),
        .run = try absolutePath(arena, cwd, raw.run),
    };

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put(env_name, env_value);

    var tmp: std.Io.Dir = try .openDirAbsolute(io, "/tmp", .{});
    defer tmp.close(io);

    var nonce_bytes: [8]u8 = undefined;
    io.random(&nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);

    var ctx: Context = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .out = out,
        .tmp = tmp,
        .env = &env,
        .paths = paths,
        .nonce = nonce,
    };

    const total = 5;
    var failed: usize = 0;

    const hello_run_argv = [_][]const u8{ paths.run, "run", paths.wasm_hello };
    // The guest environment and preopen are explicit CLI flags, so the host
    // environment of `run` does not need `WASM_ACCEPT_ENV`.
    const args_run_argv = [_][]const u8{
        paths.run,
        "run",
        "--dir",
        "scratch",
        "--env",
        "WASM_ACCEPT_ENV=beta",
        paths.wasm_args,
        "--",
        guest_arg,
    };

    if (!try checkOutputCase(&ctx, "hello", paths.native_hello, &.{}, &hello_run_argv)) {
        failed += 1;
    }
    if (!try checkOutputCase(
        &ctx,
        "args_env_file",
        paths.native_args,
        &.{guest_arg},
        &args_run_argv,
    )) {
        failed += 1;
    }
    if (!try checkStdioCase(
        &ctx,
        "stdio_echo",
        "echo",
        stdio_echo_input,
        .close,
    )) {
        failed += 1;
    }
    if (!try checkStdioCase(
        &ctx,
        "stdin_vectors",
        "vectors",
        vectors_input,
        .keep_open,
    )) {
        failed += 1;
    }
    if (!try checkFreestanding(&ctx)) failed += 1;

    try out.print("acceptance: {d}/{d} passed\n", .{ total - failed, total });
    return if (failed == 0) 0 else 1;
}

fn parsePaths(args: []const [:0]const u8) error{BadArgs}!Paths {
    if (args.len >= 2 and !std.mem.startsWith(u8, args[1], "--")) {
        if (args.len != 9) return error.BadArgs;
        return .{
            .native_hello = args[1],
            .native_args = args[2],
            .native_stdio = args[3],
            .wasm_hello = args[4],
            .wasm_args = args[5],
            .wasm_stdio = args[6],
            .freestanding = args[7],
            .run = args[8],
        };
    }

    var pending: Pending = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (i + 1 >= args.len) return error.BadArgs;
        const value = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, flag, "--native-hello")) {
            pending.native_hello = value;
        } else if (std.mem.eql(u8, flag, "--native-args")) {
            pending.native_args = value;
        } else if (std.mem.eql(u8, flag, "--native-stdio")) {
            pending.native_stdio = value;
        } else if (std.mem.eql(u8, flag, "--wasm-hello")) {
            pending.wasm_hello = value;
        } else if (std.mem.eql(u8, flag, "--wasm-args")) {
            pending.wasm_args = value;
        } else if (std.mem.eql(u8, flag, "--wasm-stdio")) {
            pending.wasm_stdio = value;
        } else if (std.mem.eql(u8, flag, "--freestanding")) {
            pending.freestanding = value;
        } else if (std.mem.eql(u8, flag, "--run")) {
            pending.run = value;
        } else {
            return error.BadArgs;
        }
    }

    return .{
        .native_hello = pending.native_hello orelse return error.BadArgs,
        .native_args = pending.native_args orelse return error.BadArgs,
        .native_stdio = pending.native_stdio orelse return error.BadArgs,
        .wasm_hello = pending.wasm_hello orelse return error.BadArgs,
        .wasm_args = pending.wasm_args orelse return error.BadArgs,
        .wasm_stdio = pending.wasm_stdio orelse return error.BadArgs,
        .freestanding = pending.freestanding orelse return error.BadArgs,
        .run = pending.run orelse return error.BadArgs,
    };
}

fn absolutePath(arena: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
    if (std.Io.Dir.path.isAbsolute(path)) return path;
    return std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, path });
}

fn createSandbox(ctx: *Context, label: []const u8) !Sandbox {
    ctx.counter += 1;
    const rel = try ctx.arena.print(
        "wasm-accept-{x}-{d}-{s}",
        .{ ctx.nonce, ctx.counter, label },
    );
    errdefer ctx.tmp.deleteTree(ctx.io, rel) catch {};
    const scratch = try std.Io.Dir.path.join(ctx.arena, &.{ rel, "scratch" });
    try ctx.tmp.createDirPath(ctx.io, scratch);
    const abs = try std.Io.Dir.path.join(ctx.arena, &.{ "/tmp", rel });
    return .{ .rel = rel, .abs = abs };
}

fn makeArgv(
    arena: std.mem.Allocator,
    prefix: []const []const u8,
    guest_args: []const []const u8,
) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, prefix);
    try list.appendSlice(arena, guest_args);
    return list.items;
}

fn checkOutputCase(
    ctx: *Context,
    label: []const u8,
    native_path: []const u8,
    native_args: []const []const u8,
    wasm_argv: []const []const u8,
) !bool {
    const native_sandbox = try createSandbox(ctx, "native");
    defer native_sandbox.destroy(ctx);
    const wasm_sandbox = try createSandbox(ctx, "wasm");
    defer wasm_sandbox.destroy(ctx);

    const native_argv = try makeArgv(ctx.arena, &.{native_path}, native_args);

    var wasm_env: std.process.Environ.Map = .init(ctx.gpa);
    defer wasm_env.deinit();

    const native = std.process.run(ctx.gpa, ctx.io, .{
        .argv = native_argv,
        .cwd = .{ .path = native_sandbox.abs },
        .environ_map = ctx.env,
    }) catch |err| {
        try ctx.out.print("FAIL {s}: native run failed: {s}\n", .{
            label,
            @errorName(err),
        });
        return false;
    };
    defer ctx.gpa.free(native.stdout);
    defer ctx.gpa.free(native.stderr);

    const wasm_run = std.process.run(ctx.gpa, ctx.io, .{
        .argv = wasm_argv,
        .cwd = .{ .path = wasm_sandbox.abs },
        .environ_map = &wasm_env,
    }) catch |err| {
        try ctx.out.print("FAIL {s}: wasm run failed: {s}\n", .{
            label,
            @errorName(err),
        });
        return false;
    };
    defer ctx.gpa.free(wasm_run.stdout);
    defer ctx.gpa.free(wasm_run.stderr);

    const native_ok = native.term.success();
    const wasm_ok = wasm_run.term.success();
    const stdout_ok = std.mem.eql(u8, native.stdout, wasm_run.stdout);
    const stderr_ok = std.mem.eql(u8, native.stderr, wasm_run.stderr);
    if (native_ok and wasm_ok and stdout_ok and stderr_ok) {
        try ctx.out.print("PASS {s}\n", .{label});
        return true;
    }

    try ctx.out.print("FAIL {s}\n", .{label});
    if (!native_ok or !wasm_ok) {
        try ctx.out.writeAll("  native term: ");
        try native.term.format(ctx.out);
        try ctx.out.writeByte('\n');
        try ctx.out.writeAll("  wasm term:   ");
        try wasm_run.term.format(ctx.out);
        try ctx.out.writeByte('\n');
    }
    if (!stdout_ok) {
        try ctx.out.writeAll("  stdout differs:\n");
        try printDiff(ctx.out, native.stdout, wasm_run.stdout);
    }
    if (!stderr_ok) {
        try ctx.out.writeAll("  stderr differs:\n");
        try printDiff(ctx.out, native.stderr, wasm_run.stderr);
    }
    return false;
}

const StdinMode = enum { close, keep_open };

const StdinRun = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

fn runWithStdin(
    ctx: *Context,
    argv: []const []const u8,
    input: []const u8,
    mode: StdinMode,
) !StdinRun {
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .environ_map = ctx.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(ctx.io);

    if (input.len != 0) try child.stdin.?.writeStreamingAll(ctx.io, input);
    if (mode == .close) {
        child.stdin.?.close(ctx.io);
        child.stdin = null;
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(
        ctx.gpa,
        ctx.io,
        multi_reader_buffer.toStreams(),
        &.{ child.stdout.?, child.stderr.? },
    );
    defer multi_reader.deinit();

    const timeout: std.Io.Timeout = .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } };
    while (multi_reader.fill(64, timeout)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return error.Timeout,
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(ctx.io);
    const stdout = try multi_reader.toOwnedSlice(0);
    errdefer ctx.gpa.free(stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    return .{ .term = term, .stdout = stdout, .stderr = stderr };
}

fn checkStdioCase(
    ctx: *Context,
    label: []const u8,
    mode: []const u8,
    input: []const u8,
    stdin_mode: StdinMode,
) !bool {
    const native_argv = [_][]const u8{ ctx.paths.native_stdio, mode };
    const wasm_argv = [_][]const u8{
        ctx.paths.run,
        "run",
        ctx.paths.wasm_stdio,
        "--",
        mode,
    };

    const native_run = runWithStdin(ctx, &native_argv, input, stdin_mode) catch |err| {
        try reportStdinFailure(ctx, label, "native", err);
        return false;
    };
    defer ctx.gpa.free(native_run.stdout);
    defer ctx.gpa.free(native_run.stderr);

    const wasm_run = runWithStdin(ctx, &wasm_argv, input, stdin_mode) catch |err| {
        try reportStdinFailure(ctx, label, "wasm", err);
        return false;
    };
    defer ctx.gpa.free(wasm_run.stdout);
    defer ctx.gpa.free(wasm_run.stderr);

    const native_ok = native_run.term.success();
    const wasm_ok = wasm_run.term.success();
    const stdout_ok = std.mem.eql(u8, native_run.stdout, wasm_run.stdout);
    const stderr_ok = std.mem.eql(u8, native_run.stderr, wasm_run.stderr);
    if (native_ok and wasm_ok and stdout_ok and stderr_ok) {
        try ctx.out.print("PASS {s}\n", .{label});
        return true;
    }

    try ctx.out.print("FAIL {s}\n", .{label});
    if (!native_ok or !wasm_ok) {
        try ctx.out.writeAll("  native term: ");
        try native_run.term.format(ctx.out);
        try ctx.out.writeByte('\n');
        try ctx.out.writeAll("  wasm term:   ");
        try wasm_run.term.format(ctx.out);
        try ctx.out.writeByte('\n');
    }
    if (!stdout_ok) {
        try ctx.out.writeAll("  stdout differs:\n");
        try printDiff(ctx.out, native_run.stdout, wasm_run.stdout);
    }
    if (!stderr_ok) {
        try ctx.out.writeAll("  stderr differs:\n");
        try printDiff(ctx.out, native_run.stderr, wasm_run.stderr);
    }
    return false;
}

fn reportStdinFailure(
    ctx: *Context,
    label: []const u8,
    which: []const u8,
    err: anyerror,
) !void {
    if (err == error.Timeout) {
        try ctx.out.print("FAIL {s}: {s} timed out waiting for output\n", .{
            label,
            which,
        });
        return;
    }
    try ctx.out.print("FAIL {s}: {s} run failed: {s}\n", .{
        label,
        which,
        @errorName(err),
    });
}

fn printDiff(out: *std.Io.Writer, native: []const u8, wasm_out: []const u8) !void {
    try out.writeAll("    native: ");
    try std.Io.Writer.printStringEscaped(out, native);
    try out.writeAll("\n    wasm:   ");
    try std.Io.Writer.printStringEscaped(out, wasm_out);
    try out.writeByte('\n');
}

fn checkFreestanding(ctx: *Context) !bool {
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        ctx.paths.freestanding,
        ctx.gpa,
        .limited(max_module_bytes),
    ) catch |err| {
        try ctx.out.print("FAIL freestanding: read {s}: {s}\n", .{
            ctx.paths.freestanding,
            @errorName(err),
        });
        return false;
    };
    defer ctx.gpa.free(bytes);

    var module: wasm.Module = wasm.Module.compile(ctx.gpa, bytes, .{}) catch |err| {
        try ctx.out.print("FAIL freestanding: compile: {s}\n", .{@errorName(err)});
        return false;
    };
    defer module.deinit();

    var inst: wasm.Instance = wasm.Instance.spawn(ctx.gpa, &module, .{}) catch |err| {
        try ctx.out.print("FAIL freestanding: spawn: {s}\n", .{@errorName(err)});
        return false;
    };
    defer inst.deinit();

    var failures: std.ArrayList([]const u8) = .empty;
    for (call_checks) |check| {
        const results = inst.callValues(check.func, check.args) catch |err| {
            const message = try ctx.arena.print("{s}: call failed: {s}", .{
                check.label,
                @errorName(err),
            });
            try failures.append(ctx.arena, message);
            continue;
        };
        if (results.len != 1) {
            const message = try ctx.arena.print("{s}: expected 1 result, got {d}", .{
                check.label,
                results.len,
            });
            try failures.append(ctx.arena, message);
            continue;
        }
        const got = results.single();
        switch (got) {
            .i32 => |value| {
                if (value == check.expected) continue;
                const message = try ctx.arena.print(
                    "{s}: expected {d}, got {d}",
                    .{ check.label, check.expected, value },
                );
                try failures.append(ctx.arena, message);
            },
            else => {
                const message = try ctx.arena.print("{s}: expected i32, got .{s}", .{
                    check.label,
                    @tagName(got),
                });
                try failures.append(ctx.arena, message);
            },
        }
    }

    if (failures.items.len == 0) {
        try ctx.out.writeAll("PASS freestanding\n");
        return true;
    }
    try ctx.out.writeAll("FAIL freestanding\n");
    for (failures.items) |message| {
        try ctx.out.print("  {s}\n", .{message});
    }
    return false;
}
