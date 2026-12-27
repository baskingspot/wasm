//! Runs a `wasm32-wasi` command module under the `wasm` + `wasm-wasi`
//! modules with a minimal sandbox: one preopened `scratch` directory, argv
//! starting with `args_env_file`, and the host's `WASM_ACCEPT_ENV` forwarded.
//!
//! Usage: `run_wasm <module.wasm> [guest args...]`
//!
//! The preopen path `scratch` resolves relative to the process working
//! directory, so the caller runs this with a cwd that contains `scratch/`.

const std = @import("std");

const wasm = @import("wasm");
const wasi = @import("wasm-wasi");

const max_module_bytes = 64 * 1024 * 1024;
const guest_argv0 = "args_env_file";
const env_name = "WASM_ACCEPT_ENV";
const preopen_name = "scratch";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    const cli = try init.minimal.args.toSlice(arena);
    if (cli.len < 2) {
        std.debug.print("usage: run_wasm <module.wasm> [guest args...]\n", .{});
        return 2;
    }
    const module_path = cli[1];

    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        module_path,
        gpa,
        .limited(max_module_bytes),
    );
    defer gpa.free(bytes);

    var caps: wasi.Capabilities = try .initIo(gpa, io);
    defer caps.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, guest_argv0);
    for (cli[2..]) |arg| try argv.append(gpa, arg);
    try caps.setArgs(argv.items);

    if (init.environ_map.get(env_name)) |value| {
        const entry = try arena.print("{s}={s}", .{ env_name, value });
        try caps.setEnv(&.{entry});
    } else {
        try caps.setEnv(&.{});
    }

    try caps.addPreopen(preopen_name, .{ .read = true, .write = true });

    // `preview` borrows `caps`, and the import slice borrows `preview`; both
    // must outlive the instance that resolves the imports at spawn.
    var preview: wasi.Preview1 = .init(&caps);
    const imports = preview.imports();

    var module: wasm.Module = try .compile(gpa, bytes, .{});
    defer module.deinit();

    const limits: wasm.Limits = .{
        .fuel = 100_000_000,
        .max_pages = 4096,
        .max_call_depth = 512,
        .max_values = 65_536,
    };
    var inst: wasm.Instance = try .spawn(gpa, &module, .{
        .imports = imports,
        .limits = limits,
    });
    defer inst.deinit();

    // A start section that called `proc_exit` stops spawn before `_start`.
    if (inst.exitCode()) |code| return @truncate(code);

    const results = inst.callValues("_start", &.{}) catch |err| {
        switch (err) {
            error.Exit => return @truncate(inst.exitCode() orelse 0),
            error.UnknownExport,
            error.ExportNotFunction,
            error.ArgumentCountMismatch,
            error.ArgumentTypeMismatch,
            error.TooManyResults,
            => {
                std.debug.print("run_wasm: _start failed: {s}\n", .{@errorName(err)});
                return 1;
            },
            else => {
                reportTrap(&module, &inst, err);
                return 1;
            },
        }
    };
    _ = results;

    if (inst.exitCode()) |code| return @truncate(code);
    return 0;
}

fn reportTrap(module: *const wasm.Module, inst: *const wasm.Instance, err: anyerror) void {
    const info = inst.trap();
    if (module.functionName(info.function)) |name| {
        std.debug.print(
            "run_wasm: trap {s} in function {d} ({s}) at offset {d}\n",
            .{ @errorName(err), info.function, name, info.offset },
        );
        return;
    }
    std.debug.print(
        "run_wasm: trap {s} in function {d} at offset {d}\n",
        .{ @errorName(err), info.function, info.offset },
    );
}
