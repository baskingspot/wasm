//! Exercises argv, environment, and a file under a preopened directory, then
//! writes deterministic output to stdout.
//!
//! Build with:
//!   zig build-exe test/acceptance/src/args_env_file.zig -target wasm32-wasi \
//!       -O ReleaseSmall -femit-bin=/tmp/wasm-accept/args_env_file.wasm
//!
//! Host contract:
//!   - argv: `args_env_file [label]`; argv[0] is ignored in the output so the
//!     wasm and native runs agree, argv[1] is reported as `arg1`.
//!   - environment: `WASM_ACCEPT_ENV` if present, otherwise `(unset)`.
//!   - preopen: a directory named `scratch`; the program creates/truncates
//!     `scratch/note.txt`, writes `arg=<label> env=<value>\n`, reads it back,
//!     and prints it as `file=...`.
//!
//! On native builds the same directory is opened relative to the current
//! working directory.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const preopen_name = "scratch";
const file_name = "note.txt";
const env_name = "WASM_ACCEPT_ENV";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    const arg_text: []const u8 = if (args.len > 1) args[1] else "(none)";
    const env_text = init.environ_map.get(env_name) orelse "(unset)";

    const dir: Io.Dir = switch (builtin.os.tag) {
        .wasi => switch (init.preopens.get(preopen_name) orelse return error.MissingPreopen) {
            .dir => |d| d,
            .file => return error.PreopenIsNotDir,
        },
        else => try Io.Dir.cwd().openDir(io, preopen_name, .{}),
    };
    defer dir.close(io);

    const payload = try std.fmt.allocPrint(arena, "arg={s} env={s}\n", .{ arg_text, env_text });
    try dir.writeFile(io, .{ .sub_path = file_name, .data = payload });
    const contents = try dir.readFileAlloc(io, file_name, arena, .limited(4096));

    var stdout_buf: [512]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    const w = &stdout_writer.interface;

    try w.print("argc={d}\n", .{args.len});
    try w.print("arg1={s}\n", .{arg_text});
    try w.print("env={s}\n", .{env_text});
    try w.print("file={s}", .{contents});
    try w.flush();
}
