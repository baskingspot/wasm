//! A `wasm32-wasi` guest that tries to escape its preopened `scratch`
//! directory, once through `..` and once through a symlink.
//!
//! Build with:
//!   zig build-exe examples/escape.zig -target wasm32-wasi \
//!       -O ReleaseSmall -femit-bin=/tmp/escape.wasm
//!
//! The host preopens `scratch` read+write and places `outside/secret.txt`
//! next to it, with `scratch/link -> ../outside`. An open that fails prints
//! `blocked <path>: <error>`; one that succeeds prints `LEAK <path>` and
//! closes the file without reading it.

const std = @import("std");
const Io = std.Io;

const preopen_name = "scratch";

const paths = [_][]const u8{ "../outside/secret.txt", "link/secret.txt" };

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const dir: Io.Dir = switch (init.preopens.get(preopen_name) orelse
        return error.MissingPreopen) {
        .dir => |d| d,
        .file => return error.PreopenIsNotDir,
    };
    defer dir.close(io);

    var stdout_buf: [512]u8 = undefined;
    var stdout_file: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    const out = &stdout_file.interface;

    for (paths) |path| {
        if (dir.openFile(io, path, .{})) |file| {
            file.close(io);
            try out.print("LEAK {s}\n", .{path});
        } else |err| {
            try out.print("blocked {s}: {s}\n", .{ path, @errorName(err) });
        }
    }
    try out.flush();
}
