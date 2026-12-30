//! Exercises stdin and stdout through `std.Io.File.Reader.init` and
//! `std.Io.File.Writer.init`, not `initStreaming`.
//!
//! Mode `echo` copies stdin to stdout until EOF. Mode `vectors` performs one
//! `readVec` across two caller buffers plus the reader's internal buffer, then
//! prints the count and the bytes that landed in the first buffer.
//!
//! Build with:
//!   zig build-exe test/acceptance/src/stdio.zig -target wasm32-wasi \
//!       -O ReleaseSmall -femit-bin=/tmp/wasm-accept/stdio.wasm

const std = @import("std");
const Io = std.Io;

const Mode = enum { echo, vectors };
const io_buffer_len = 16;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const mode: Mode = if (args.len > 1)
        std.meta.stringToEnum(Mode, args[1]) orelse return error.UnknownMode
    else
        .echo;

    var reader_buffer: [io_buffer_len]u8 = undefined;
    var reader: Io.File.Reader = .init(Io.File.stdin(), init.io, &reader_buffer);
    var writer_buffer: [io_buffer_len]u8 = undefined;
    var writer: Io.File.Writer = .init(Io.File.stdout(), init.io, &writer_buffer);
    const out = &writer.interface;

    switch (mode) {
        .echo => try echo(&reader.interface, out),
        .vectors => try vectors(&reader.interface, out),
    }
    try out.flush();
}

fn echo(reader: *Io.Reader, out: *Io.Writer) !void {
    var chunk: [256]u8 = undefined;
    while (true) {
        const n = try reader.readSliceShort(&chunk);
        if (n == 0) break;
        try out.writeAll(chunk[0..n]);
    }
}

fn vectors(reader: *Io.Reader, out: *Io.Writer) !void {
    var first: [3]u8 = undefined;
    var second: [8]u8 = undefined;
    var slices: [2][]u8 = .{ &first, &second };

    // The first positional read fails with SPIPE and switches the reader to
    // streaming mode without consuming bytes, so retry once.
    const first_try = try reader.readVec(&slices);
    const total = if (first_try == 0) try reader.readVec(&slices) else first_try;

    const shown = @min(total, first.len);
    try out.print("read={d} first={s}\n", .{ total, first[0..shown] });
}
