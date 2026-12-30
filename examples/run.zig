//! A small WebAssembly runner and function-call CLI built on `wasm`,
//! `wasm-wasi`, and `baskingspot/cli`.
//!
//! `run` executes a `wasm32-wasi` command module under a WASI preview1 host
//! with explicit capabilities: guest argv, environment entries, and read+write
//! preopened directories. `call` instantiates a module with one host import
//! (`env.log`) and invokes an exported function with parsed arguments.
//!
//! Usage:
//!   wasm-run run [flags] <module.wasm> [-- guest args...]
//!   wasm-run call [flags] <module.wasm> <export> [-- args...]
//!
//! Every preopen `--dir PATH` is opened relative to the host's working
//! directory and exposed to the guest under the same path string.

const std = @import("std");
const Io = std.Io;

const cli = @import("cli");
const wasm = @import("wasm");
const wasi = @import("wasm-wasi");

const max_module_bytes = 64 * 1024 * 1024;

const usage =
    \\usage: wasm-run <command> [flags] ...
    \\  wasm-run run [flags] <module.wasm> [-- guest args...]
    \\  wasm-run call [flags] <module.wasm> <export> [-- args...]
    \\
    \\common flags:
    \\  -h, --help                show this help
    \\  --fuel N                  guest instructions (default 100000000)
    \\  --max-pages N             linear memory cap in 64 KiB pages (default 4096)
    \\  --max-call-depth N        call frames (default 512)
    \\  --max-values N            value slots (default 65536)
    \\  --max-table-elements N    table elements per table (default 65536)
    \\
    \\run-only flags:
    \\  -d, --dir PATH            preopen PATH read+write; the guest sees PATH as given
    \\  -e, --env K=V             set a guest environment entry
    \\
;

const Command = enum { run, call };

const Options = struct {
    command: Command = undefined,
    limits: wasm.Limits = .{
        .fuel = 100_000_000,
        .max_pages = 4096,
        .max_call_depth = 512,
        .max_values = 65_536,
        .max_table_elements = 65_536,
    },
    dirs: std.ArrayList([]const u8) = .empty,
    env: std.ArrayList([]const u8) = .empty,
    positionals: std.ArrayList([]const u8) = .empty,
};

const Ctx = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    args: *cli.Args,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    prog: []const u8,
};

const Printer = struct {
    out: *Io.Writer,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file: Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buf);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};

    var stderr_buf: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .initStreaming(.stderr(), init.io, &stderr_buf);
    const stderr = &stderr_file.interface;
    defer stderr.flush() catch {};

    var args = cli.Args.initAllocator(init.minimal.args, arena) catch |err| {
        try stderr.print("wasm-run: cannot read arguments: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer args.deinit();

    const prog = if (args.program_name.len > 0)
        Io.Dir.path.basename(args.program_name)
    else
        "wasm-run";

    var ctx: Ctx = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .args = &args,
        .stdout = stdout,
        .stderr = stderr,
        .prog = prog,
    };
    return run(&ctx);
}

fn run(ctx: *Ctx) !u8 {
    var opts = parseOptions(ctx) catch |err| switch (err) {
        error.Help => {
            try ctx.stdout.writeAll(usage);
            return 0;
        },
        error.Usage => {
            try ctx.stderr.writeAll(usage);
            return 2;
        },
        else => return err,
    };

    switch (opts.command) {
        .run => {
            if (opts.positionals.items.len == 0) {
                return usageError(ctx, "run needs <module.wasm>", .{});
            }
            return runModule(ctx, &opts);
        },
        .call => {
            if (opts.positionals.items.len < 2) {
                return usageError(ctx, "call needs <module.wasm> <export>", .{});
            }
            return callExport(ctx, &opts);
        },
    }
}

const ParseError = error{ Help, Usage };

fn parseOptions(ctx: *Ctx) !Options {
    const first = ctx.args.next() orelse return error.Usage;

    var opts: Options = .{};
    switch (first) {
        .positional => |name| {
            opts.command = std.meta.stringToEnum(Command, name) orelse
                return fail(ctx, "unknown command '{s}'", .{name});
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) return error.Help;
            return fail(ctx, "unknown option '{f}'", .{opt});
        },
    }

    while (ctx.args.next()) |tok| switch (tok) {
        .positional => |value| try opts.positionals.append(ctx.arena, value),
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                return error.Help;
            } else if (opt.is("fuel", null)) {
                opts.limits.fuel = try takeNumber(u64, ctx, opt);
            } else if (opt.is("max-pages", null)) {
                opts.limits.max_pages = try takeNumber(u32, ctx, opt);
            } else if (opt.is("max-call-depth", null)) {
                opts.limits.max_call_depth = try takeNumber(u32, ctx, opt);
            } else if (opt.is("max-values", null)) {
                opts.limits.max_values = try takeNumber(u32, ctx, opt);
            } else if (opt.is("max-table-elements", null)) {
                opts.limits.max_table_elements = try takeNumber(u32, ctx, opt);
            } else if (opt.is("dir", 'd')) {
                if (opts.command != .run) return fail(ctx, "{f} is run-only", .{opt});
                const value = ctx.args.takeValue(opt) orelse
                    return fail(ctx, "{f} needs a value", .{opt});
                try opts.dirs.append(ctx.arena, value);
            } else if (opt.is("env", 'e')) {
                if (opts.command != .run) return fail(ctx, "{f} is run-only", .{opt});
                const value = ctx.args.takeValue(opt) orelse
                    return fail(ctx, "{f} needs a value", .{opt});
                if (std.mem.findScalar(u8, value, '=') == null) {
                    return fail(ctx, "{f} expects K=V, got '{s}'", .{ opt, value });
                }
                try opts.env.append(ctx.arena, value);
            } else {
                return fail(ctx, "unknown option '{f}'", .{opt});
            }
        },
    };

    return opts;
}

fn fail(ctx: *Ctx, comptime fmt: []const u8, args: anytype) ParseError {
    // Best effort: the caller prints the usage text and exits 2 either way.
    ctx.stderr.print("{s}: " ++ fmt ++ "\n", .{ctx.prog} ++ args) catch
        return error.Usage;
    return error.Usage;
}

fn usageError(ctx: *Ctx, comptime fmt: []const u8, args: anytype) !u8 {
    try ctx.stderr.print("{s}: " ++ fmt ++ "\n", .{ctx.prog} ++ args);
    try ctx.stderr.writeAll(usage);
    return 2;
}

fn takeNumber(comptime T: type, ctx: *Ctx, opt: cli.Option) ParseError!T {
    const raw = ctx.args.takeValue(opt) orelse
        return fail(ctx, "{f} needs a value", .{opt});
    return cli.parse(T, raw) catch
        return fail(ctx, "{f}: invalid value '{s}'", .{ opt, raw });
}

fn readModuleFile(ctx: *Ctx, path: []const u8) !?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(
        ctx.io,
        path,
        ctx.gpa,
        .limited(max_module_bytes),
    ) catch |err| {
        try ctx.stderr.print("{s}: cannot read {s}: {s}\n", .{
            ctx.prog, path, @errorName(err),
        });
        return null;
    };
}

fn compileModule(ctx: *Ctx, bytes: []const u8) !?wasm.Module {
    var diag: wasm.Diagnostics = .empty;
    return wasm.Module.compile(ctx.gpa, bytes, .{ .diagnostics = &diag }) catch |err| {
        try printDiagnostic(ctx, "compile", err, &diag);
        return null;
    };
}

fn printDiagnostic(
    ctx: *Ctx,
    phase: []const u8,
    err: anyerror,
    diag: *const wasm.Diagnostics,
) !void {
    try ctx.stderr.print("{s}: {s} error: {s} (offset {d}", .{
        ctx.prog, phase, @errorName(err), diag.offset,
    });
    if (diag.function) |function| try ctx.stderr.print(", function {d}", .{function});
    if (diag.detail) |detail| {
        if (!std.mem.eql(u8, detail, @errorName(err))) {
            try ctx.stderr.print(", {s}", .{detail});
        }
    }
    try ctx.stderr.writeAll(")\n");
}

fn isTrap(err: anyerror) bool {
    return switch (err) {
        error.Unreachable,
        error.MemoryOutOfBounds,
        error.TableOutOfBounds,
        error.IntegerDivideByZero,
        error.IntegerOverflow,
        error.InvalidConversionToInteger,
        error.IndirectCallTypeMismatch,
        error.UndefinedElement,
        error.UninitializedElement,
        error.CallDepthExhausted,
        error.OperandStackExhausted,
        error.FuelExhausted,
        error.HostTrap,
        => true,
        else => false,
    };
}

fn reportSpawnError(
    ctx: *Ctx,
    module: *const wasm.Module,
    err: anyerror,
    diag: *const wasm.Diagnostics,
) !void {
    if (isTrap(err)) {
        const info: wasm.TrapInfo = .{
            .instance = diag.instance orelse 0,
            .function = diag.function orelse 0,
            .offset = diag.offset,
        };
        try printTrap(ctx.stderr, module, null, err, info);
        return;
    }
    try ctx.stderr.print("{s}: spawn error: {s}", .{ ctx.prog, @errorName(err) });
    if (diag.detail) |detail| {
        if (!std.mem.eql(u8, detail, @errorName(err))) {
            try ctx.stderr.print(" ({s})", .{detail});
        }
    }
    try ctx.stderr.print(" at offset {d}\n", .{diag.offset});
}

fn printTrap(
    stderr: *Io.Writer,
    module: *const wasm.Module,
    module_instance: ?u64,
    err: anyerror,
    info: wasm.TrapInfo,
) !void {
    if (module_instance) |id| {
        if (id == info.instance) {
            if (module.functionName(info.function)) |name| {
                try stderr.print("trap: {s} (function {d} ({s}), offset {d})\n", .{
                    @errorName(err), info.function, name, info.offset,
                });
                return;
            }
            try stderr.print("trap: {s} (function {d}, offset {d})\n", .{
                @errorName(err), info.function, info.offset,
            });
            return;
        }
    }
    try stderr.print("trap: {s} (instance {d}, function {d}, offset {d})\n", .{
        @errorName(err), info.instance, info.function, info.offset,
    });
}

fn reportTrap(
    ctx: *Ctx,
    module: *const wasm.Module,
    inst: *const wasm.Instance,
    err: anyerror,
) !void {
    try printTrap(ctx.stderr, module, inst.id(), err, inst.trap());
}

fn runModule(ctx: *Ctx, opts: *const Options) !u8 {
    const positionals = opts.positionals.items;
    const module_path = positionals[0];
    const guest_args = positionals[1..];

    const bytes = (try readModuleFile(ctx, module_path)) orelse return 1;
    defer ctx.gpa.free(bytes);

    var module = (try compileModule(ctx, bytes)) orelse return 1;
    defer module.deinit();

    var caps: wasi.Capabilities = try .initIo(ctx.gpa, ctx.io);
    defer caps.deinit();

    const base = Io.Dir.path.basename(module_path);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, if (base.len > 0) base else "wasm");
    try argv.appendSlice(ctx.arena, guest_args);
    try caps.setArgs(argv.items);

    try caps.setEnv(opts.env.items);
    for (opts.dirs.items) |dir| {
        try caps.addPreopen(dir, .{ .read = true, .write = true });
    }

    // `preview` borrows `caps`, and the import slice borrows `preview`; both
    // must outlive the instance that resolves the imports at spawn.
    var preview: wasi.Preview1 = .init(&caps);
    const imports = preview.imports();

    var diag: wasm.Diagnostics = .empty;
    var inst: wasm.Instance = wasm.Instance.spawn(ctx.gpa, &module, .{
        .imports = imports,
        .limits = opts.limits,
        .diagnostics = &diag,
    }) catch |err| {
        try reportSpawnError(ctx, &module, err, &diag);
        return 1;
    };
    defer inst.deinit();

    // A start section that called `proc_exit` stops spawn before `_start`.
    if (inst.exitCode()) |code| return @truncate(code);

    _ = inst.callValues("_start", &.{}) catch |err| {
        switch (err) {
            error.Exit => return @truncate(inst.exitCode() orelse 0),
            error.UnknownExport,
            error.ExportNotFunction,
            error.ArgumentCountMismatch,
            error.ArgumentTypeMismatch,
            error.TooManyResults,
            error.ReentrantCall,
            => {
                try ctx.stderr.print("{s}: _start failed: {s}\n", .{
                    ctx.prog, @errorName(err),
                });
                return 1;
            },
            else => {
                try reportTrap(ctx, &module, &inst, err);
                return 1;
            },
        }
    };

    if (inst.exitCode()) |code| return @truncate(code);
    return 0;
}

fn callExport(ctx: *Ctx, opts: *const Options) !u8 {
    const positionals = opts.positionals.items;
    const module_path = positionals[0];
    const export_name = positionals[1];
    const raw_args = positionals[2..];

    const bytes = (try readModuleFile(ctx, module_path)) orelse return 1;
    defer ctx.gpa.free(bytes);

    var module = (try compileModule(ctx, bytes)) orelse return 1;
    defer module.deinit();

    var export_index: ?u32 = null;
    var export_is_other: bool = false;
    for (module.raw.exports) |entry| {
        if (!std.mem.eql(u8, entry.name, export_name)) continue;
        if (entry.kind == .func) {
            export_index = entry.index;
        } else {
            export_is_other = true;
        }
    }
    const func_index = export_index orelse {
        if (export_is_other) {
            try ctx.stderr.print("{s}: export '{s}' is not a function\n", .{
                ctx.prog, export_name,
            });
        } else {
            try ctx.stderr.print("{s}: unknown export '{s}'\n", .{ ctx.prog, export_name });
        }
        return 1;
    };

    const func_type = module.validated.func_types[func_index];
    if (raw_args.len != func_type.params.len) {
        return usageError(ctx, "{s} expects {d} argument(s), got {d}", .{
            export_name, func_type.params.len, raw_args.len,
        });
    }

    var call_args: std.ArrayList(wasm.Value) = .empty;
    for (func_type.params, raw_args) |param_type, raw| {
        const value = parseArg(param_type, raw) catch |err| switch (err) {
            error.Unsupported => return usageError(
                ctx,
                "unsupported parameter type '{s}' for {s}",
                .{ @tagName(param_type), export_name },
            ),
            error.Invalid => return usageError(
                ctx,
                "invalid {s} argument '{s}' for {s}",
                .{ @tagName(param_type), raw, export_name },
            ),
        };
        try call_args.append(ctx.arena, value);
    }

    var printer: Printer = .{ .out = ctx.stdout };
    const imports = [_]wasm.Import{.{
        .module = "env",
        .name = "log",
        .func = &hostLog,
        .context = @ptrCast(&printer),
        .func_type = .{ .params = &.{ .i32, .i32 }, .results = &.{} },
    }};

    var diag: wasm.Diagnostics = .empty;
    var inst: wasm.Instance = wasm.Instance.spawn(ctx.gpa, &module, .{
        .imports = &imports,
        .limits = opts.limits,
        .diagnostics = &diag,
    }) catch |err| {
        try reportSpawnError(ctx, &module, err, &diag);
        return 1;
    };
    defer inst.deinit();

    if (inst.exitCode()) |code| return @truncate(code);

    const results = inst.callFunc(func_index, call_args.items) catch |err| {
        switch (err) {
            error.Exit => return @truncate(inst.exitCode() orelse 0),
            error.UnknownExport => {
                try ctx.stderr.print("{s}: unknown export '{s}'\n", .{
                    ctx.prog, export_name,
                });
                return 1;
            },
            error.ExportNotFunction => {
                try ctx.stderr.print("{s}: export '{s}' is not a function\n", .{
                    ctx.prog, export_name,
                });
                return 1;
            },
            error.ArgumentCountMismatch,
            error.ArgumentTypeMismatch,
            error.TooManyResults,
            error.ReentrantCall,
            => {
                try ctx.stderr.print("{s}: arguments do not match '{s}'\n", .{
                    ctx.prog, export_name,
                });
                return 1;
            },
            else => {
                try reportTrap(ctx, &module, &inst, err);
                return 1;
            },
        }
    };

    const result_values = results.slice();
    if (result_values.len == 1) {
        const value = result_values[0];
        try ctx.stdout.print("result: {s} ", .{@tagName(value.valtype())});
        try printValue(ctx.stdout, value);
        try ctx.stdout.writeByte('\n');
    } else {
        for (result_values, 0..) |value, i| {
            try ctx.stdout.print("result[{d}]: {s} ", .{ i, @tagName(value.valtype()) });
            try printValue(ctx.stdout, value);
            try ctx.stdout.writeByte('\n');
        }
    }
    return 0;
}

fn parseArg(valtype: wasm.Valtype, raw: []const u8) error{ Invalid, Unsupported }!wasm.Value {
    return switch (valtype) {
        .i32 => .{ .i32 = std.fmt.parseInt(i32, raw, 10) catch return error.Invalid },
        .i64 => .{ .i64 = std.fmt.parseInt(i64, raw, 10) catch return error.Invalid },
        .f32 => .{ .f32 = std.fmt.parseFloat(f32, raw) catch return error.Invalid },
        .f64 => .{ .f64 = std.fmt.parseFloat(f64, raw) catch return error.Invalid },
        .funcref => error.Unsupported,
    };
}

fn printValue(out: *Io.Writer, value: wasm.Value) !void {
    switch (value) {
        .i32 => |v| try out.print("{d}", .{v}),
        .i64 => |v| try out.print("{d}", .{v}),
        .f32 => |v| try out.print("{d}", .{v}),
        .f64 => |v| try out.print("{d}", .{v}),
        .funcref => |ref| if (ref) |func| {
            try out.print("{d}", .{func.func_index});
        } else {
            try out.writeAll("null");
        },
    }
}

fn hostLog(call: *wasm.Call) wasm.Trap!void {
    if (call.paramCount() != 2 or call.resultCount() != 0) return error.HostTrap;

    const offset: u32 = switch (call.arg(0)) {
        .i32 => |ptr| @bitCast(ptr),
        else => return error.HostTrap,
    };
    const len: u32 = switch (call.arg(1)) {
        .i32 => |size| @bitCast(size),
        else => return error.HostTrap,
    };

    const memory = call.memory() orelse return error.HostTrap;
    const bytes = try memory.read(offset, len);

    const printer = call.context(Printer);
    printer.out.writeAll("[guest] ") catch return error.HostTrap;
    printer.out.writeAll(bytes) catch return error.HostTrap;
    printer.out.writeByte('\n') catch return error.HostTrap;
}
