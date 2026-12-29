//! Deterministic mutation fuzzer for the decoder, validator, linker, and
//! interpreter.
//!
//! Each iteration mutates a small in-code corpus of valid modules (plus pure
//! random buffers and truncated prefixes) with a fixed-seed PRNG, then runs
//! compile -> spawn -> call under restrictive limits. Only error/trap returns
//! are acceptable outcomes; leaks, non-deterministic outcomes, and harness
//! failures are reported with the seed, iteration, and input bytes.
//!
//! Usage: `zig build fuzz -- [--iterations N] [--seed N] [--verbose] [--no-leaks]`

const std = @import("std");

const wasm = @import("wasm");

const magic = "\x00asm\x01\x00\x00\x00";
const max_module_bytes = 64 * 1024;
const default_iterations: u64 = 2000;
const default_seed: u64 = 0x5EED_1234_ABCD_9876;
const max_results = 32;
const max_ops: usize = 8;
const interesting_bytes = [_]u8{ 0x00, 0x7F, 0x80, 0xFB, 0xFC, 0xFD, 0xFE, 0xFF };
const fuzz_limits: wasm.Limits = .{
    .fuel = 100_000,
    .max_pages = 16,
    .max_call_depth = 64,
    .max_values = 4096,
    .max_table_elements = 1024,
};

const Seed = struct {
    name: []const u8,
    bytes: []const u8,
};

const Corpus = struct {
    seeds: []Seed,
    valid: []Seed,
};

// ---- Wasm seed builder ----

const Builder = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *Builder) void {
        self.bytes.deinit(self.gpa);
        self.* = undefined;
    }

    fn raw(self: *Builder, data: []const u8) !void {
        try self.bytes.appendSlice(self.gpa, data);
    }

    fn byte(self: *Builder, value: u8) !void {
        try self.bytes.append(self.gpa, value);
    }

    fn leb(self: *Builder, value: u32) !void {
        var rest = value;
        while (rest >= 0x80) : (rest >>= 7) {
            try self.byte(@as(u8, @truncate(rest)) | 0x80);
        }
        try self.byte(@truncate(rest));
    }

    fn name(self: *Builder, text: []const u8) !void {
        try self.leb(@intCast(text.len));
        try self.raw(text);
    }

    fn section(self: *Builder, id: u8, payload: []const u8) !void {
        try self.byte(id);
        try self.leb(@intCast(payload.len));
        try self.raw(payload);
    }

    fn header(self: *Builder) !void {
        try self.raw(magic);
    }

    fn exportFunc(self: *Builder, text: []const u8, index: u32) !void {
        try self.name(text);
        try self.byte(0x00);
        try self.leb(index);
    }

    fn exportMemory(self: *Builder, text: []const u8, index: u32) !void {
        try self.name(text);
        try self.byte(0x02);
        try self.leb(index);
    }

    fn exportCount(self: *Builder, count: u32) !void {
        try self.leb(count);
    }

    fn codeSection(self: *Builder, bodies: []const []const u8) !void {
        var payload: Builder = .{ .gpa = self.gpa };
        defer payload.deinit();
        try payload.leb(@intCast(bodies.len));
        for (bodies) |body| {
            try payload.leb(@intCast(body.len));
            try payload.raw(body);
        }
        try self.section(10, payload.bytes.items);
    }

    fn owned(self: *Builder) ![]u8 {
        return self.gpa.dupe(u8, self.bytes.items);
    }
};

fn buildMinimal(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    return b.owned();
}

fn buildAnswer(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{ 0x01, 0x60, 0x00, 0x01, 0x7F });
    try b.section(3, &.{ 0x01, 0x00 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(1);
    try exports.exportFunc("answer", 0);
    try b.section(7, exports.bytes.items);
    try b.codeSection(&.{&.{ 0x00, 0x41, 0x2A, 0x0B }});
    return b.owned();
}

/// Types: 0 = () -> i32, 1 = (i32, i32) -> i32. Functions: "arith",
/// "memglob", "control". A memory, a mutable global, locals, and control flow.
fn buildArith(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02, 0x60, 0x00, 0x01, 0x7F,
        0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F,
    });
    try b.section(3, &.{ 0x03, 0x01, 0x00, 0x00 });
    try b.section(5, &.{ 0x01, 0x00, 0x01 });
    try b.section(6, &.{ 0x01, 0x7F, 0x01, 0x41, 0x05, 0x0B });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(3);
    try exports.exportFunc("arith", 0);
    try exports.exportFunc("memglob", 1);
    try exports.exportFunc("control", 2);
    try b.section(7, exports.bytes.items);

    // arith(a, b): local t = (a + b) * 7; if (t + 3) != 0 { t / 2 } else { t - 1 }
    const arith_body = [_]u8{
        0x01, 0x01, 0x7F,
        0x20, 0x00, 0x20,
        0x01, 0x6A, 0x41,
        0x07, 0x6C, 0x22,
        0x02, 0x41, 0x03,
        0x6A, 0x04, 0x7F,
        0x20, 0x02, 0x41,
        0x02, 0x6D, 0x05,
        0x20, 0x02, 0x41,
        0x01, 0x6B, 0x0B,
        0x0B,
    };
    // memglob(): store 42 at 0, bump global, return load(0) + global.
    const memglob_body = [_]u8{
        0x00,
        0x41,
        0x00,
        0x41,
        0x2A,
        0x36,
        0x02,
        0x00,
        0x23,
        0x00,
        0x41,
        0x01,
        0x6A,
        0x24,
        0x00,
        0x41,
        0x00,
        0x28,
        0x02,
        0x00,
        0x23,
        0x00,
        0x6A,
        0x0B,
    };
    // control(): sum 0..4 in a loop inside a block, then select the result.
    const control_body = [_]u8{
        0x01, 0x02, 0x7F,
        0x41, 0x00, 0x21,
        0x00, 0x41, 0x00,
        0x21, 0x01, 0x02,
        0x7F, 0x03, 0x40,
        0x20, 0x00, 0x41,
        0x05, 0x48, 0x04,
        0x40, 0x20, 0x01,
        0x20, 0x00, 0x6A,
        0x21, 0x01, 0x20,
        0x00, 0x41, 0x01,
        0x6A, 0x21, 0x00,
        0x0C, 0x01, 0x0B,
        0x0B, 0x20, 0x01,
        0x41, 0x07, 0x20,
        0x00, 0x41, 0x05,
        0x46, 0x1B, 0x0B,
        0x0B,
    };
    try b.codeSection(&.{ &arith_body, &memglob_body, &control_body });
    return b.owned();
}

/// Table with two entries and an `indirect()` export using call_indirect.
fn buildTable(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x01, 0x7F,
    });
    try b.section(3, &.{ 0x03, 0x00, 0x00, 0x01 });
    try b.section(4, &.{ 0x01, 0x70, 0x00, 0x02 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(3);
    try exports.exportFunc("inc", 0);
    try exports.exportFunc("dbl", 1);
    try exports.exportFunc("indirect", 2);
    try b.section(7, exports.bytes.items);
    try b.section(9, &.{
        0x01, 0x00, 0x41, 0x00, 0x0B, 0x02, 0x00, 0x01,
    });
    const inc_body = [_]u8{ 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B };
    const dbl_body = [_]u8{ 0x00, 0x20, 0x00, 0x41, 0x02, 0x6C, 0x0B };
    const indirect_body = [_]u8{
        0x00,
        0x41,
        0x15,
        0x41,
        0x01,
        0x11,
        0x00,
        0x00,
        0x0B,
    };
    try b.codeSection(&.{ &inc_body, &dbl_body, &indirect_body });
    return b.owned();
}

/// Imports env.log (func), env.g (global), env.mem (memory), env.tbl (table).
fn buildImportsModule(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x01, 0x7F,
    });
    var imports: Builder = .{ .gpa = gpa };
    defer imports.deinit();
    try imports.leb(4);
    try imports.name("env");
    try imports.name("log");
    try imports.byte(0x00);
    try imports.leb(0);
    try imports.name("env");
    try imports.name("g");
    try imports.byte(0x03);
    try imports.raw(&.{ 0x7F, 0x01 });
    try imports.name("env");
    try imports.name("mem");
    try imports.byte(0x02);
    try imports.raw(&.{ 0x00, 0x01 });
    try imports.name("env");
    try imports.name("tbl");
    try imports.byte(0x01);
    try imports.raw(&.{ 0x70, 0x00, 0x01 });
    try b.section(2, imports.bytes.items);
    try b.section(3, &.{ 0x01, 0x01 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(1);
    try exports.exportFunc("call_log", 1);
    try b.section(7, exports.bytes.items);
    const body = [_]u8{
        0x00,
        0x23,
        0x00,
        0x41,
        0x01,
        0x6A,
        0x24,
        0x00,
        0x41,
        0x00,
        0x41,
        0x2A,
        0x36,
        0x02,
        0x00,
        0x41,
        0x00,
        0x28,
        0x02,
        0x00,
        0x10,
        0x00,
        0x23,
        0x00,
        0x6A,
        0x0B,
    };
    try b.codeSection(&.{&body});
    return b.owned();
}

/// Start function writes to memory, data segment initializes bytes, and
/// "wide" returns an i64 computation.
fn buildData(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02, 0x60, 0x00, 0x00,
        0x60, 0x00, 0x01, 0x7E,
    });
    try b.section(3, &.{ 0x02, 0x00, 0x01 });
    try b.section(5, &.{ 0x01, 0x00, 0x01 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(2);
    try exports.exportFunc("wide", 1);
    try exports.exportMemory("mem", 0);
    try b.section(7, exports.bytes.items);
    try b.section(8, &.{0x00});
    const start_body = [_]u8{
        0x00,
        0x41,
        0x04,
        0x41,
        0x2A,
        0x36,
        0x02,
        0x00,
        0x0B,
    };
    const wide_body = [_]u8{
        0x00,
        0x42,
        0xC0,
        0x84,
        0x3D,
        0x42,
        0x03,
        0x7E,
        0x42,
        0x01,
        0x7C,
        0x0B,
    };
    try b.codeSection(&.{ &start_body, &wide_body });
    try b.section(11, &.{
        0x01, 0x00, 0x41, 0x00, 0x0B, 0x02, 0x68, 0x69,
    });
    return b.owned();
}

/// Nested blocks with br_table, a counting loop, and an infinite loop.
fn buildBrtable(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02,
        0x60,
        0x01,
        0x7F,
        0x01,
        0x7F,
        0x60,
        0x00,
        0x01,
        0x7F,
    });
    try b.section(3, &.{ 0x03, 0x00, 0x01, 0x01 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(3);
    try exports.exportFunc("sum", 1);
    try exports.exportFunc("spin", 2);
    try exports.exportFunc("dispatch", 0);
    try b.section(7, exports.bytes.items);

    // dispatch(i): four nested blocks, br_table to three of them.
    const dispatch_body = [_]u8{
        0x01, 0x01, 0x7F,
        0x02, 0x40, 0x02,
        0x40, 0x02, 0x40,
        0x02, 0x40, 0x20,
        0x00, 0x0E, 0x02,
        0x00, 0x01, 0x02,
        0x0B, 0x41, 0x64,
        0x21, 0x01, 0x0C,
        0x02, 0x0B, 0x41,
        0xC8, 0x01, 0x21,
        0x01, 0x0C, 0x01,
        0x0B, 0x41, 0xAC,
        0x02, 0x21, 0x01,
        0x0B, 0x20, 0x01,
        0x0B,
    };
    // spin(): loops forever, so the fuel limit traps it.
    const spin_body = [_]u8{
        0x00,
        0x03,
        0x40,
        0x0C,
        0x00,
        0x0B,
        0x41,
        0x00,
        0x0B,
    };
    // sum(): loop 0..4 and accumulate.
    const sum_body = [_]u8{
        0x01, 0x02, 0x7F,
        0x41, 0x00, 0x21,
        0x00, 0x41, 0x00,
        0x21, 0x01, 0x03,
        0x40, 0x20, 0x00,
        0x41, 0x05, 0x48,
        0x04, 0x40, 0x20,
        0x01, 0x20, 0x00,
        0x6A, 0x21, 0x01,
        0x20, 0x00, 0x41,
        0x01, 0x6A, 0x21,
        0x00, 0x0C, 0x01,
        0x0B, 0x0B, 0x20,
        0x01, 0x0B,
    };
    try b.codeSection(&.{ &dispatch_body, &sum_body, &spin_body });
    return b.owned();
}

/// Memory load, store, size, and an out-of-bounds load that traps.
fn buildMemoryOps(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{ 0x01, 0x60, 0x00, 0x01, 0x7F });
    try b.section(3, &.{ 0x02, 0x00, 0x00 });
    try b.section(5, &.{ 0x01, 0x01, 0x01, 0x10 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(2);
    try exports.exportFunc("mem_ops", 0);
    try exports.exportFunc("oob", 1);
    try b.section(7, exports.bytes.items);
    const ops_body = [_]u8{
        0x00,
        0x41,
        0x00,
        0x41,
        0x07,
        0x36,
        0x02,
        0x00,
        0x41,
        0x00,
        0x28,
        0x02,
        0x00,
        0x3F,
        0x00,
        0x6A,
        0x0B,
    };
    const oob_body = [_]u8{
        0x00,
        0x41,
        0x00,
        0x28,
        0x02,
        0x80,
        0x80,
        0x04,
        0x0B,
    };
    try b.codeSection(&.{ &ops_body, &oob_body });
    return b.owned();
}

/// Passive data plus memory.init/copy/fill/grow/size and data.drop.
fn buildBulkMemory(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{ 0x01, 0x60, 0x00, 0x01, 0x7F });
    try b.section(3, &.{ 0x02, 0x00, 0x00 });
    try b.section(5, &.{ 0x01, 0x01, 0x01, 0x04 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(2);
    try exports.exportFunc("bulk", 0);
    try exports.exportFunc("init_again", 1);
    try b.section(7, exports.bytes.items);
    try b.section(12, &.{0x01});
    const bulk_body = [_]u8{
        0x00,
        0x41,
        0x00,
        0x41,
        0x00,
        0x41,
        0x03,
        0xFC,
        0x08,
        0x00,
        0x00,
        0xFC,
        0x09,
        0x00,
        0x41,
        0x08,
        0x41,
        0x00,
        0x41,
        0x03,
        0xFC,
        0x0A,
        0x00,
        0x00,
        0x41,
        0x00,
        0x41,
        0x41,
        0x41,
        0x02,
        0xFC,
        0x0B,
        0x00,
        0x41,
        0x01,
        0x40,
        0x00,
        0x3F,
        0x00,
        0x6A,
        0x0B,
    };
    const again_body = [_]u8{
        0x00,
        0x41,
        0x00,
        0x41,
        0x00,
        0x41,
        0x01,
        0xFC,
        0x08,
        0x00,
        0x00,
        0x41,
        0x00,
        0x28,
        0x02,
        0x00,
        0x0B,
    };
    try b.codeSection(&.{ &bulk_body, &again_body });
    try b.section(11, &.{ 0x01, 0x01, 0x03, 0x61, 0x62, 0x63 });
    return b.owned();
}

/// Immutable and mutable globals, extended-const initializers, and get/set.
fn buildGlobals(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02,
        0x60,
        0x00,
        0x01,
        0x7F,
        0x60,
        0x01,
        0x7F,
        0x01,
        0x7F,
    });
    try b.section(3, &.{ 0x02, 0x00, 0x01 });
    try b.section(6, &.{
        0x03,
        0x7F,
        0x00,
        0x41,
        0x0A,
        0x0B,
        0x7F,
        0x01,
        0x41,
        0x02,
        0x41,
        0x03,
        0x41,
        0x04,
        0x6C,
        0x6A,
        0x0B,
        0x7E,
        0x01,
        0x42,
        0x7F,
        0x0B,
    });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(2);
    try exports.exportFunc("bump", 0);
    try exports.exportFunc("peek", 1);
    try b.section(7, exports.bytes.items);
    const bump_body = [_]u8{
        0x00,
        0x23,
        0x01,
        0x41,
        0x01,
        0x6A,
        0x24,
        0x01,
        0x23,
        0x01,
        0x23,
        0x00,
        0x6A,
        0x0B,
    };
    const peek_body = [_]u8{
        0x00,
        0x23,
        0x00,
        0x20,
        0x00,
        0x6A,
        0x0B,
    };
    try b.codeSection(&.{ &bump_body, &peek_body });
    return b.owned();
}

/// Table get/set/grow/fill/size/init/copy, element segments, call_indirect.
fn buildTableOps(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02,
        0x60,
        0x00,
        0x01,
        0x7F,
        0x60,
        0x01,
        0x7F,
        0x01,
        0x7F,
    });
    try b.section(3, &.{ 0x03, 0x00, 0x01, 0x00 });
    try b.section(4, &.{ 0x01, 0x70, 0x01, 0x04, 0x08 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(2);
    try exports.exportFunc("table_ops", 0);
    try exports.exportFunc("indirect0", 2);
    try b.section(7, exports.bytes.items);
    try b.section(9, &.{
        0x03,
        0x00,
        0x41,
        0x00,
        0x0B,
        0x01,
        0x01,
        0x01,
        0x00,
        0x02,
        0x01,
        0x00,
        0x03,
        0x00,
        0x01,
        0x01,
    });
    const ops_body = [_]u8{
        0x00,
        0x41,
        0x02,
        0xD2,
        0x01,
        0x26,
        0x00,
        0xFC,
        0x10,
        0x00,
        0xD0,
        0x70,
        0x41,
        0x02,
        0xFC,
        0x0F,
        0x00,
        0x6A,
        0x41,
        0x01,
        0xD2,
        0x01,
        0x41,
        0x03,
        0xFC,
        0x11,
        0x00,
        0x41,
        0x00,
        0x41,
        0x00,
        0x41,
        0x02,
        0xFC,
        0x0C,
        0x01,
        0x00,
        0xFC,
        0x0D,
        0x01,
        0x41,
        0x02,
        0x41,
        0x00,
        0x41,
        0x01,
        0xFC,
        0x0E,
        0x00,
        0x00,
        0xFC,
        0x10,
        0x00,
        0x6A,
        0x0B,
    };
    const inc_body = [_]u8{ 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B };
    const indirect_body = [_]u8{
        0x00,
        0x41,
        0x07,
        0x41,
        0x00,
        0x11,
        0x01,
        0x00,
        0x0B,
    };
    try b.codeSection(&.{ &ops_body, &inc_body, &indirect_body });
    return b.owned();
}

/// Direct calls between definitions plus a recursive call that hits depth.
fn buildCalls(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x03,
        0x60,
        0x00,
        0x01,
        0x7F,
        0x60,
        0x01,
        0x7F,
        0x01,
        0x7F,
        0x60,
        0x02,
        0x7F,
        0x7F,
        0x01,
        0x7F,
    });
    try b.section(3, &.{ 0x04, 0x00, 0x02, 0x01, 0x00 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(2);
    try exports.exportFunc("main", 0);
    try exports.exportFunc("deep", 3);
    try b.section(7, exports.bytes.items);
    const main_body = [_]u8{
        0x00,
        0x41,
        0x14,
        0x41,
        0x16,
        0x10,
        0x01,
        0x10,
        0x02,
        0x0B,
    };
    const add_body = [_]u8{ 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const inc_body = [_]u8{ 0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B };
    const deep_body = [_]u8{ 0x00, 0x10, 0x03, 0x0B };
    try b.codeSection(&.{ &main_body, &add_body, &inc_body, &deep_body });
    return b.owned();
}

/// Functions that trap: divide by zero, unreachable, and out-of-bounds load.
fn buildTraps(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{ 0x01, 0x60, 0x00, 0x01, 0x7F });
    try b.section(3, &.{ 0x03, 0x00, 0x00, 0x00 });
    try b.section(5, &.{ 0x01, 0x00, 0x01 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(3);
    try exports.exportFunc("divzero", 0);
    try exports.exportFunc("unreach", 1);
    try exports.exportFunc("oob", 2);
    try b.section(7, exports.bytes.items);
    const div_body = [_]u8{
        0x00,
        0x41,
        0x01,
        0x41,
        0x00,
        0x6D,
        0x0B,
    };
    const unreach_body = [_]u8{ 0x00, 0x00, 0x0B };
    const oob_body = [_]u8{
        0x00,
        0x41,
        0x00,
        0x28,
        0x02,
        0x80,
        0x80,
        0x04,
        0x0B,
    };
    try b.codeSection(&.{ &div_body, &unreach_body, &oob_body });
    return b.owned();
}

/// Float constants and arithmetic in f32 and f64.
fn buildFloats(gpa: std.mem.Allocator) ![]u8 {
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    try b.header();
    try b.section(1, &.{
        0x02,
        0x60,
        0x00,
        0x01,
        0x7C,
        0x60,
        0x02,
        0x7D,
        0x7D,
        0x01,
        0x7D,
    });
    try b.section(3, &.{ 0x02, 0x00, 0x01 });
    var exports: Builder = .{ .gpa = gpa };
    defer exports.deinit();
    try exports.exportCount(2);
    try exports.exportFunc("float_ops", 0);
    try exports.exportFunc("f32_ops", 1);
    try b.section(7, exports.bytes.items);
    const f64_body = [_]u8{
        0x00,
        0x44,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x22,
        0x40,
        0x9F,
        0x44,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0xF8,
        0x3F,
        0xA0,
        0x44,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x40,
        0xA2,
        0x44,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x10,
        0x40,
        0xA1,
        0x0B,
    };
    const f32_body = [_]u8{
        0x00,
        0x20,
        0x00,
        0x20,
        0x01,
        0x92,
        0x43,
        0x00,
        0x00,
        0x00,
        0x40,
        0x94,
        0x0B,
    };
    try b.codeSection(&.{ &f64_body, &f32_body });
    return b.owned();
}

fn buildCorpus(arena: std.mem.Allocator, seed: u64) !Corpus {
    const built = [_]Seed{
        .{ .name = "minimal", .bytes = try buildMinimal(arena) },
        .{ .name = "answer", .bytes = try buildAnswer(arena) },
        .{ .name = "arith", .bytes = try buildArith(arena) },
        .{ .name = "table", .bytes = try buildTable(arena) },
        .{ .name = "imports", .bytes = try buildImportsModule(arena) },
        .{ .name = "data", .bytes = try buildData(arena) },
        .{ .name = "brtable", .bytes = try buildBrtable(arena) },
        .{ .name = "memory_ops", .bytes = try buildMemoryOps(arena) },
        .{ .name = "bulk_memory", .bytes = try buildBulkMemory(arena) },
        .{ .name = "globals", .bytes = try buildGlobals(arena) },
        .{ .name = "table_ops", .bytes = try buildTableOps(arena) },
        .{ .name = "calls", .bytes = try buildCalls(arena) },
        .{ .name = "traps", .bytes = try buildTraps(arena) },
        .{ .name = "floats", .bytes = try buildFloats(arena) },
    };
    var valid: std.ArrayList(Seed) = .empty;
    var seeds: std.ArrayList(Seed) = .empty;
    for (built) |entry| {
        try valid.append(arena, entry);
        try seeds.append(arena, entry);
    }
    for (built) |entry| {
        const len = entry.bytes.len;
        const cuts = [_]usize{ len / 2, if (len > 1) len - 1 else 0 };
        for (cuts) |cut| {
            if (cut == 0 or cut >= len) continue;
            const prefix = try arena.dupe(u8, entry.bytes[0..cut]);
            const name = try arena.print("{s}:prefix{d}", .{ entry.name, cut });
            try seeds.append(arena, .{ .name = name, .bytes = prefix });
        }
    }
    var prng: std.Random.DefaultPrng = .init(seed ^ 0xA5A5_5A5A_C3C3_3C3C);
    const rand = prng.random();
    const random_lengths = [_]usize{ 0, 1, 8, 13, 32, 64 };
    for (random_lengths, 0..) |len, i| {
        const buf = try arena.alloc(u8, len);
        for (buf) |*byte| byte.* = rand.int(u8);
        const name = try arena.print("random{d}", .{i});
        try seeds.append(arena, .{ .name = name, .bytes = buf });
    }
    return .{ .seeds = seeds.items, .valid = valid.items };
}

fn validateSeeds(gpa: std.mem.Allocator, valid: []const Seed) !bool {
    var all_ok = true;
    for (valid) |entry| {
        var diag: wasm.Diagnostics = .empty;
        const compiled = wasm.Module.compile(gpa, entry.bytes, .{ .diagnostics = &diag });
        if (compiled) |module_value| {
            var module = module_value;
            module.deinit();
        } else |err| {
            all_ok = false;
            std.debug.print(
                "fuzz: seed {s} does not compile: {s}\n",
                .{ entry.name, @errorName(err) },
            );
        }
    }
    return all_ok;
}

// ---- Mutation ----

const Op = enum {
    flip,
    set,
    add,
    interesting,
    copy,
    insert,
    delete,
    duplicate,
    truncate,
    splice,
    extend,
};

/// Relative pick weights per `Op`, in declaration order. In-place byte edits
/// dominate so mutations stay close to valid modules; length-changing edits
/// still get a share to exercise the structural decoder.
const op_weights = [_]u8{ 10, 10, 4, 4, 2, 2, 2, 1, 1, 1, 1 };

fn pickOp(rng: std.Random) Op {
    var total: u8 = 0;
    for (op_weights) |weight| total += weight;
    var roll = rng.uintLessThan(u8, total);
    for (op_weights, 0..) |weight, i| {
        if (roll < weight) return @fromBackingInt(@intCast(i));
        roll -= weight;
    }
    return .flip;
}

const Span = struct {
    start: usize,
    end: usize,
};

const max_sections = 32;
const max_bodies = 16;
const header_len = 8;

const SectionScan = struct {
    spans: [max_sections]Span = undefined,
    ids: [max_sections]u8 = undefined,
    count: usize = 0,
};

/// Reads an unsigned LEB128 at `pos` without crossing `limit`. Returns null on
/// a truncated or malformed encoding.
fn readLebU32(bytes: []const u8, pos: usize, limit: usize) ?struct { value: u32, next: usize } {
    var value: u32 = 0;
    var shift: u5 = 0;
    var index = pos;
    for (0..4) |_| {
        if (index >= limit) return null;
        const b = bytes[index];
        index += 1;
        value |= @as(u32, b & 0x7F) << shift;
        if (b & 0x80 == 0) return .{ .value = value, .next = index };
        shift += 7;
    }
    if (index >= limit) return null;
    const last = bytes[index];
    index += 1;
    if (last > 0x0F) return null;
    return .{ .value = value | (@as(u32, last) << 28), .next = index };
}

fn scanSections(bytes: []const u8, out: *SectionScan) void {
    out.count = 0;
    if (bytes.len < header_len or !std.mem.eql(u8, bytes[0..header_len], magic)) return;
    var pos: usize = header_len;
    while (pos < bytes.len and out.count < max_sections) {
        const id = bytes[pos];
        if (id > 12) break;
        pos += 1;
        const size = readLebU32(bytes, pos, bytes.len) orelse break;
        const start = size.next;
        const size_len: usize = size.value;
        if (size_len > bytes.len - start) break;
        out.spans[out.count] = .{ .start = start, .end = start + size_len };
        out.ids[out.count] = id;
        out.count += 1;
        pos = start + size_len;
    }
}

/// Finds the instruction spans of each function body in the code section.
fn scanBodies(bytes: []const u8, out: *[max_bodies]Span) usize {
    var sections: SectionScan = .{};
    scanSections(bytes, &sections);
    for (0..sections.count) |i| {
        if (sections.ids[i] != 10) continue;
        const section = sections.spans[i];
        const count_leb = readLebU32(bytes, section.start, section.end) orelse return 0;
        const wanted: usize = @min(@as(usize, count_leb.value), max_bodies);
        var pos = count_leb.next;
        var found: usize = 0;
        for (0..wanted) |_| {
            const size_leb = readLebU32(bytes, pos, section.end) orelse break;
            const body_start = size_leb.next;
            const body_size: usize = size_leb.value;
            if (body_size == 0 or body_size > section.end - body_start) break;
            out[found] = .{ .start = body_start, .end = body_start + body_size };
            found += 1;
            pos = body_start + body_size;
        }
        return found;
    }
    return 0;
}

const Mutator = struct {
    rng: std.Random,

    /// Mostly targets a code body or section payload, sometimes the post-header
    /// bytes, and rarely the whole module, so the header usually survives.
    fn pickTarget(self: *Mutator, bytes: []const u8) Span {
        if (bytes.len == 0) return .{ .start = 0, .end = 0 };
        const roll = self.rng.uintLessThan(u8, 100);
        if (roll < 35) {
            var bodies: [max_bodies]Span = undefined;
            const count = scanBodies(bytes, &bodies);
            if (count > 0) {
                const body = bodies[self.rng.uintLessThan(usize, count)];
                if (body.end > body.start) return body;
            }
        }
        if (roll < 60) {
            var sections: SectionScan = .{};
            scanSections(bytes, &sections);
            if (sections.count > 0) {
                const section = sections.spans[self.rng.uintLessThan(usize, sections.count)];
                if (section.end > section.start) return section;
            }
        }
        if (roll < 95 and bytes.len > header_len) {
            return .{ .start = header_len, .end = bytes.len };
        }
        return .{ .start = 0, .end = bytes.len };
    }

    /// Length-changing edits keep the 8-byte header intact 95% of the time.
    fn editFloor(self: *Mutator, len: usize) usize {
        if (len > header_len and self.rng.uintLessThan(u8, 20) != 0) return header_len;
        return 0;
    }

    fn pickByteOffset(self: *Mutator, bytes: []const u8) ?usize {
        const target = self.pickTarget(bytes);
        if (target.end <= target.start) return null;
        return target.start + self.rng.uintLessThan(usize, target.end - target.start);
    }

    /// `seeds[0..valid_count]` are valid modules; most of the time the base
    /// seed is drawn from those, and sometimes returned unmodified.
    fn mutate(
        self: *Mutator,
        gpa: std.mem.Allocator,
        seeds: []const Seed,
        valid_count: usize,
        out: *std.ArrayList(u8),
    ) !void {
        out.clearRetainingCapacity();
        const pick_valid = valid_count > 0 and self.rng.uintLessThan(u8, 10) < 7;
        const idx = if (pick_valid)
            self.rng.uintLessThan(usize, valid_count)
        else
            self.rng.uintLessThan(usize, seeds.len);
        try out.appendSlice(gpa, seeds[idx].bytes);
        if (pick_valid and self.rng.uintLessThan(u8, 100) < 20) return;
        const op_count = switch (self.rng.uintLessThan(u8, 100)) {
            0...34 => 1,
            35...64 => 2,
            65...84 => 3,
            85...94 => 4,
            else => 5 + self.rng.uintLessThan(usize, max_ops - 4),
        };
        for (0..op_count) |_| try self.applyOp(gpa, seeds, out);
    }

    fn applyOp(
        self: *Mutator,
        gpa: std.mem.Allocator,
        seeds: []const Seed,
        buf: *std.ArrayList(u8),
    ) !void {
        const len = buf.items.len;
        const op = pickOp(self.rng);
        switch (op) {
            .flip => if (self.pickByteOffset(buf.items)) |idx| {
                const bit: u3 = @intCast(self.rng.uintLessThan(u8, 8));
                buf.items[idx] ^= @as(u8, 1) << bit;
            },
            .set => if (self.pickByteOffset(buf.items)) |idx| {
                buf.items[idx] = self.rng.int(u8);
            },
            .add => if (self.pickByteOffset(buf.items)) |idx| {
                const delta = 1 + self.rng.uintLessThan(u8, 8);
                buf.items[idx] = if (self.rng.boolean())
                    buf.items[idx] +% delta
                else
                    buf.items[idx] -% delta;
            },
            .interesting => if (self.pickByteOffset(buf.items)) |idx| {
                const pool = interesting_bytes;
                buf.items[idx] = pool[self.rng.uintLessThan(usize, pool.len)];
            },
            .copy => {
                const target = self.pickTarget(buf.items);
                const target_len = target.end - target.start;
                if (target_len > 0) {
                    const dst = target.start + self.rng.uintLessThan(usize, target_len);
                    const src = target.start + self.rng.uintLessThan(usize, target_len);
                    buf.items[dst] = buf.items[src];
                }
            },
            .insert => if (len < max_module_bytes) {
                const floor = self.editFloor(len);
                const idx = floor + self.rng.uintLessThan(usize, len - floor + 1);
                try buf.insert(gpa, idx, self.rng.int(u8));
            },
            .delete => if (len > 0) {
                const floor = self.editFloor(len);
                if (len > floor) {
                    const idx = floor + self.rng.uintLessThan(usize, len - floor);
                    _ = buf.orderedRemove(idx);
                }
            },
            .duplicate => if (len > 0 and len < max_module_bytes) {
                const floor = self.editFloor(len);
                const span_len = len - floor;
                if (span_len > 0) {
                    const src = floor + self.rng.uintLessThan(usize, span_len);
                    const avail = @min(span_len - (src - floor), max_module_bytes - len);
                    if (avail > 0) {
                        const copy_len = 1 + self.rng.uintLessThan(usize, avail);
                        const copy = try gpa.alloc(u8, copy_len);
                        defer gpa.free(copy);
                        @memcpy(copy, buf.items[src .. src + copy_len]);
                        const dst = floor + self.rng.uintLessThan(usize, span_len + 1);
                        try buf.insertSlice(gpa, dst, copy);
                    }
                }
            },
            .truncate => if (len > 0) {
                const floor = self.editFloor(len);
                if (len > floor) {
                    const new_len = floor + self.rng.uintLessThan(usize, len - floor);
                    buf.shrinkRetainingCapacity(new_len);
                }
            },
            .splice => if (len < max_module_bytes) {
                const other = seeds[self.rng.uintLessThan(usize, seeds.len)];
                if (other.bytes.len > 0) {
                    const floor = self.editFloor(len);
                    const dst = floor + self.rng.uintLessThan(usize, len - floor + 1);
                    const src = self.rng.uintLessThan(usize, other.bytes.len);
                    const avail = @min(other.bytes.len - src, max_module_bytes - len);
                    if (avail > 0) {
                        const span = 1 + self.rng.uintLessThan(usize, avail);
                        try buf.insertSlice(gpa, dst, other.bytes[src .. src + span]);
                    }
                }
            },
            .extend => if (len < max_module_bytes) {
                const extra = 1 + self.rng.uintLessThan(usize, @min(32, max_module_bytes - len));
                try buf.resize(gpa, len + extra);
                for (buf.items[len..]) |*byte| byte.* = self.rng.int(u8);
            },
        }
    }
};

// ---- Execution pipeline ----

fn zeroValue(valtype: wasm.Valtype) wasm.Value {
    return switch (valtype) {
        .i32 => .{ .i32 = 0 },
        .i64 => .{ .i64 = 0 },
        .f32 => .{ .f32 = 0 },
        .f64 => .{ .f64 = 0 },
        .funcref => .{ .funcref = null },
    };
}

/// Host function that accepts any signature: reads every argument and writes a
/// zero value of the declared type for every result.
fn hostFn(call: *wasm.Call) wasm.Trap!void {
    var i: u32 = 0;
    while (i < call.paramCount()) : (i += 1) _ = call.arg(i);
    var r: u32 = 0;
    while (r < call.resultCount()) : (r += 1) {
        call.setResult(r, zeroValue(call.resultType(r)));
    }
}

fn mutabilityOf(mutable: bool) wasm.Global.Mutability {
    return if (mutable) .mutable else .constant;
}

const ImportBundle = struct {
    imports: []wasm.Import = &.{},
    globals: []*wasm.Global = &.{},
    memories: []*wasm.Memory = &.{},
    tables: []*wasm.Table = &.{},
    gpa: std.mem.Allocator,

    fn deinit(self: *ImportBundle) void {
        const gpa = self.gpa;
        for (self.globals) |global| {
            global.deinit();
            gpa.destroy(global);
        }
        for (self.memories) |memory| {
            memory.deinit();
            gpa.destroy(memory);
        }
        for (self.tables) |table| {
            table.deinit();
            gpa.destroy(table);
        }
        if (self.globals.len > 0) gpa.free(self.globals);
        if (self.memories.len > 0) gpa.free(self.memories);
        if (self.tables.len > 0) gpa.free(self.tables);
        if (self.imports.len > 0) gpa.free(self.imports);
        self.* = undefined;
    }
};

fn buildImports(gpa: std.mem.Allocator, module: *const wasm.Module) !ImportBundle {
    const entries = module.raw.imports;
    if (entries.len == 0) return .{ .gpa = gpa };

    var n_global: usize = 0;
    var n_memory: usize = 0;
    var n_table: usize = 0;
    for (entries) |entry| {
        switch (entry.desc) {
            .func => {},
            .global => n_global += 1,
            .memory => n_memory += 1,
            .table => n_table += 1,
        }
    }

    const imports = try gpa.alloc(wasm.Import, entries.len);
    errdefer gpa.free(imports);
    const globals = try gpa.alloc(*wasm.Global, n_global);
    errdefer gpa.free(globals);
    const memories = try gpa.alloc(*wasm.Memory, n_memory);
    errdefer gpa.free(memories);
    const tables = try gpa.alloc(*wasm.Table, n_table);
    errdefer gpa.free(tables);

    var gi: usize = 0;
    var mi: usize = 0;
    var ti: usize = 0;
    errdefer {
        for (globals[0..gi]) |global| {
            global.deinit();
            gpa.destroy(global);
        }
        for (memories[0..mi]) |memory| {
            memory.deinit();
            gpa.destroy(memory);
        }
        for (tables[0..ti]) |table| {
            table.deinit();
            gpa.destroy(table);
        }
    }

    for (entries, 0..) |entry, index| {
        var binding: wasm.Import = .{ .module = entry.module, .name = entry.name };
        switch (entry.desc) {
            .func => binding.func = &hostFn,
            .global => |declared| {
                const global = try gpa.create(wasm.Global);
                global.* = wasm.Global.init(
                    declared.valtype,
                    mutabilityOf(declared.mutable),
                    zeroValue(declared.valtype),
                );
                globals[gi] = global;
                gi += 1;
                binding.global = global;
            },
            .memory => {
                const memory = try gpa.create(wasm.Memory);
                memory.* = wasm.Memory.init(gpa, 1, 16) catch |err| {
                    gpa.destroy(memory);
                    return err;
                };
                memories[mi] = memory;
                mi += 1;
                binding.memory = memory;
            },
            .table => {
                const table = try gpa.create(wasm.Table);
                table.* = wasm.Table.init(gpa, 1, 1024) catch |err| {
                    gpa.destroy(table);
                    return err;
                };
                tables[ti] = table;
                ti += 1;
                binding.table = table;
            },
        }
        imports[index] = binding;
    }
    return .{
        .imports = imports,
        .globals = globals,
        .memories = memories,
        .tables = tables,
        .gpa = gpa,
    };
}

const Target = struct {
    name: []const u8,
    index: u32,
};

fn funcType(module: *const wasm.Module, index: u32) ?wasm.FuncType {
    const types = module.validated.func_types;
    if (index >= types.len) return null;
    return types[index];
}

fn alreadySelected(targets: *const [2]?Target, index: u32) bool {
    for (targets) |maybe_target| {
        const target = maybe_target orelse continue;
        if (target.index == index) return true;
    }
    return false;
}

/// Prefer zero-parameter function exports; fill any remaining slot with a
/// function export that takes parameters (built as zero values).
fn selectTargets(module: *const wasm.Module, targets: *[2]?Target) void {
    targets.* = .{ null, null };
    var count: usize = 0;
    for (module.raw.exports) |entry| {
        if (count == 2) break;
        if (entry.kind != .func) continue;
        const ftype = funcType(module, entry.index) orelse continue;
        if (ftype.params.len != 0 or ftype.results.len > max_results) continue;
        targets[count] = .{ .name = entry.name, .index = entry.index };
        count += 1;
    }
    if (count == 2) return;
    for (module.raw.exports) |entry| {
        if (count == 2) break;
        if (entry.kind != .func) continue;
        if (alreadySelected(targets, entry.index)) continue;
        const ftype = funcType(module, entry.index) orelse continue;
        if (ftype.params.len == 0 or ftype.params.len > max_results) continue;
        if (ftype.results.len > max_results) continue;
        targets[count] = .{ .name = entry.name, .index = entry.index };
        count += 1;
    }
}

const CallOutcome = struct {
    invoked: bool = false,
    ok: bool = false,
    err: ?anyerror = null,
    len: u8 = 0,
    bits: [max_results]u64 = @splat(0),
    kinds: [max_results]u8 = @splat(0),
};

const Outcome = struct {
    compile_ok: bool = false,
    compile_err: ?anyerror = null,
    spawn_ok: bool = false,
    spawn_err: ?anyerror = null,
    fuel_remaining: u64 = 0,
    exit_code: ?u32 = null,
    trap_function: u32 = 0,
    trap_offset: u32 = 0,
    calls: [2]CallOutcome = .{ .{}, .{} },
};

fn runOnce(gpa: std.mem.Allocator, bytes: []const u8) !Outcome {
    var outcome: Outcome = .{};
    var diag: wasm.Diagnostics = .empty;
    var module = wasm.Module.compile(gpa, bytes, .{ .diagnostics = &diag }) catch |err| {
        outcome.compile_err = err;
        return outcome;
    };
    defer module.deinit();
    outcome.compile_ok = true;

    var bundle = try buildImports(gpa, &module);
    defer bundle.deinit();

    var spawn_diag: wasm.Diagnostics = .empty;
    var instance = wasm.Instance.spawn(gpa, &module, .{
        .limits = fuzz_limits,
        .imports = bundle.imports,
        .diagnostics = &spawn_diag,
    }) catch |err| {
        outcome.spawn_err = err;
        return outcome;
    };
    defer instance.deinit();
    outcome.spawn_ok = true;

    var targets: [2]?Target = .{ null, null };
    selectTargets(&module, &targets);
    for (targets, 0..) |maybe_target, slot| {
        const target = maybe_target orelse continue;
        const ftype = funcType(&module, target.index) orelse continue;
        var args: [max_results]wasm.Value = undefined;
        for (args[0..ftype.params.len], ftype.params) |*arg, param| {
            arg.* = zeroValue(param);
        }
        const call_out = &outcome.calls[slot];
        call_out.invoked = true;
        const results = instance.callValues(target.name, args[0..ftype.params.len]) catch |err| {
            call_out.err = err;
            const info = instance.trap();
            outcome.trap_function = info.function;
            outcome.trap_offset = info.offset;
            continue;
        };
        call_out.ok = true;
        const slice = results.slice();
        call_out.len = @intCast(slice.len);
        for (slice, 0..) |value, i| {
            call_out.bits[i] = value.encode();
            call_out.kinds[i] = @backingInt(value.valtype());
        }
        const info = instance.trap();
        outcome.trap_function = info.function;
        outcome.trap_offset = info.offset;
    }
    outcome.fuel_remaining = instance.fuel();
    outcome.exit_code = instance.exitCode();
    return outcome;
}

fn isTrapError(err: anyerror) bool {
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

/// Zig 0.17.1's x86_64 Debug backend miscompiles `==` and `!=` on optional
/// error values: equal errors compare unequal, and two nulls can compare
/// unequal. Compare the integer code instead; 0 means no error.
fn errorCode(err: ?anyerror) u16 {
    if (err) |value| return @intFromError(value);
    return 0;
}

fn sameError(a: ?anyerror, b: ?anyerror) bool {
    return errorCode(a) == errorCode(b);
}

fn callOutcomesEqual(a: CallOutcome, b: CallOutcome) bool {
    if (a.invoked != b.invoked) return false;
    if (a.ok != b.ok) return false;
    if (!sameError(a.err, b.err)) return false;
    if (a.len != b.len) return false;
    if (!std.mem.eql(u8, a.kinds[0..a.len], b.kinds[0..b.len])) return false;
    if (!std.mem.eql(u64, a.bits[0..a.len], b.bits[0..b.len])) return false;
    return true;
}

fn outcomesEqual(a: Outcome, b: Outcome) bool {
    if (a.compile_ok != b.compile_ok) return false;
    if (!sameError(a.compile_err, b.compile_err)) return false;
    if (a.spawn_ok != b.spawn_ok) return false;
    if (!sameError(a.spawn_err, b.spawn_err)) return false;
    if (a.fuel_remaining != b.fuel_remaining) return false;
    if (a.exit_code != b.exit_code) return false;
    if (a.trap_function != b.trap_function) return false;
    if (a.trap_offset != b.trap_offset) return false;
    if (!callOutcomesEqual(a.calls[0], b.calls[0])) return false;
    if (!callOutcomesEqual(a.calls[1], b.calls[1])) return false;
    return true;
}

// ---- Stats and reporting ----

const Stats = struct {
    iterations: u64 = 0,
    compile_ok: u64 = 0,
    compile_err: u64 = 0,
    spawn_ok: u64 = 0,
    spawn_err: u64 = 0,
    calls_ok: u64 = 0,
    calls_trap: u64 = 0,
    calls_err: u64 = 0,
    leaks: u64 = 0,
    determinism_mismatches: u64 = 0,
    unexpected: u64 = 0,
    compile_errors: std.StringHashMap(u64),
    spawn_errors: std.StringHashMap(u64),
    traps: std.StringHashMap(u64),
};

fn bump(map: *std.StringHashMap(u64), key: []const u8) !void {
    const prev = map.get(key) orelse 0;
    try map.put(key, prev + 1);
}

fn recordOutcome(stats: *Stats, outcome: Outcome) !void {
    if (!outcome.compile_ok) {
        stats.compile_err += 1;
        if (outcome.compile_err) |err| try bump(&stats.compile_errors, @errorName(err));
        return;
    }
    stats.compile_ok += 1;
    if (!outcome.spawn_ok) {
        stats.spawn_err += 1;
        if (outcome.spawn_err) |err| try bump(&stats.spawn_errors, @errorName(err));
        return;
    }
    stats.spawn_ok += 1;
    for (outcome.calls) |call| {
        if (!call.invoked) continue;
        if (call.ok) {
            stats.calls_ok += 1;
            continue;
        }
        const err = call.err orelse continue;
        if (isTrapError(err)) {
            stats.calls_trap += 1;
            try bump(&stats.traps, @errorName(err));
        } else switch (err) {
            error.UnknownExport,
            error.ExportNotFunction,
            error.ArgumentCountMismatch,
            error.ArgumentTypeMismatch,
            error.TooManyResults,
            error.ReentrantCall,
            error.Exit,
            => stats.calls_err += 1,
            else => stats.unexpected += 1,
        }
    }
}

fn errorName(err: ?anyerror) []const u8 {
    return if (err) |value| @errorName(value) else "ok";
}

fn outcomeName(ok: bool, err: ?anyerror) []const u8 {
    return if (ok) "ok" else errorName(err);
}

fn printOutcomeSummary(outcome: Outcome) void {
    std.debug.print("  first-or-second: compile={s} spawn={s} fuel={d} exit={?d} trap={d}:{d}\n", .{
        outcomeName(outcome.compile_ok, outcome.compile_err),
        outcomeName(outcome.spawn_ok, outcome.spawn_err),
        outcome.fuel_remaining,
        outcome.exit_code,
        outcome.trap_function,
        outcome.trap_offset,
    });
    for (outcome.calls, 0..) |call, i| {
        if (!call.invoked) continue;
        std.debug.print("    call{d}: ok={} err={s} len={d}\n", .{
            i, call.ok, errorName(call.err), call.len,
        });
    }
}

fn reportFailure(
    iteration: u64,
    seed: u64,
    bytes: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    std.debug.print("fuzz failure: seed={d} iteration={d} len={d}: ", .{
        seed, iteration, bytes.len,
    });
    std.debug.print(fmt ++ "\n", args);
    std.debug.print("  bytes hex: ", .{});
    for (bytes) |byte| std.debug.print("{x:0>2}", .{byte});
    std.debug.print("\n", .{});
}

fn callStatus(call: CallOutcome) []const u8 {
    if (!call.invoked) return "skip";
    return outcomeName(call.ok, call.err);
}

fn printVerbose(iteration: u64, len: usize, outcome: Outcome) void {
    std.debug.print("iter {d}: len={d} compile={s}", .{
        iteration, len, outcomeName(outcome.compile_ok, outcome.compile_err),
    });
    if (outcome.spawn_ok) {
        std.debug.print(" spawn=ok call0={s} call1={s} fuel={d}\n", .{
            callStatus(outcome.calls[0]),
            callStatus(outcome.calls[1]),
            outcome.fuel_remaining,
        });
    } else {
        std.debug.print(" spawn={s}\n", .{
            outcomeName(outcome.spawn_ok, outcome.spawn_err),
        });
    }
}

fn checkCase(
    gpa: std.mem.Allocator,
    stats: *Stats,
    iteration: u64,
    seed: u64,
    bytes: []const u8,
    verbose: bool,
) void {
    const outcome = runOnce(gpa, bytes) catch |err| {
        stats.unexpected += 1;
        reportFailure(iteration, seed, bytes, "harness error: {s}", .{@errorName(err)});
        return;
    };
    recordOutcome(stats, outcome) catch |err| {
        stats.unexpected += 1;
        reportFailure(iteration, seed, bytes, "stats error: {s}", .{@errorName(err)});
        return;
    };
    if (verbose) printVerbose(iteration, bytes.len, outcome);

    const should_repeat = outcome.spawn_ok or iteration % 4 == 0;
    if (!should_repeat) return;
    const second = runOnce(gpa, bytes) catch |err| {
        stats.unexpected += 1;
        reportFailure(iteration, seed, bytes, "harness error on repeat: {s}", .{@errorName(err)});
        return;
    };
    if (outcomesEqual(outcome, second)) return;
    stats.determinism_mismatches += 1;
    reportFailure(iteration, seed, bytes, "determinism mismatch", .{});
    std.debug.print("  first:\n", .{});
    printOutcomeSummary(outcome);
    std.debug.print("  second:\n", .{});
    printOutcomeSummary(second);
}

const CountEntry = struct { name: []const u8, count: u64 };

fn lessCount(_: void, a: CountEntry, b: CountEntry) bool {
    return a.count > b.count;
}

fn printTopErrors(
    heading: []const u8,
    map: *const std.StringHashMap(u64),
    arena: std.mem.Allocator,
) !void {
    var items: std.ArrayList(CountEntry) = .empty;
    defer items.deinit(arena);
    var it = map.iterator();
    while (it.next()) |entry| {
        try items.append(arena, .{ .name = entry.key_ptr.*, .count = entry.value_ptr.* });
    }
    std.mem.sort(CountEntry, items.items, {}, lessCount);
    std.debug.print("  {s} ({d} distinct):\n", .{ heading, items.items.len });
    const top = @min(items.items.len, 10);
    for (items.items[0..top]) |item| {
        std.debug.print("    {s}: {d}\n", .{ item.name, item.count });
    }
}

fn printUsage() void {
    std.debug.print(
        "usage: zig build fuzz -- [--iterations N] [--seed N] [--verbose] [--no-leaks]\n",
        .{},
    );
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var iterations: u64 = default_iterations;
    var seed: u64 = default_seed;
    var verbose = false;
    var check_leaks = true;

    var arg_index: usize = 1;
    // `just fuzz -- --iterations 5` forwards a literal `--` before the flags.
    if (arg_index < args.len and std.mem.eql(u8, args[arg_index], "--")) arg_index += 1;
    while (arg_index < args.len) : (arg_index += 1) {
        const arg: []const u8 = args[arg_index];
        if (std.mem.eql(u8, arg, "--iterations")) {
            arg_index += 1;
            if (arg_index >= args.len) {
                std.debug.print("fuzz: --iterations needs a value\n", .{});
                return 2;
            }
            iterations = std.fmt.parseInt(u64, args[arg_index], 10) catch {
                std.debug.print("fuzz: bad --iterations: {s}\n", .{args[arg_index]});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--seed")) {
            arg_index += 1;
            if (arg_index >= args.len) {
                std.debug.print("fuzz: --seed needs a value\n", .{});
                return 2;
            }
            seed = std.fmt.parseInt(u64, args[arg_index], 10) catch {
                std.debug.print("fuzz: bad --seed: {s}\n", .{args[arg_index]});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            verbose = true;
        } else if (std.mem.eql(u8, arg, "--no-leaks")) {
            check_leaks = false;
        } else if (std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return 0;
        } else {
            std.debug.print("fuzz: unknown argument: {s}\n", .{arg});
            printUsage();
            return 2;
        }
    }

    const corpus = try buildCorpus(arena, seed);
    if (!try validateSeeds(init.gpa, corpus.valid)) {
        std.debug.print("fuzz: seed corpus failed to compile\n", .{});
        return 1;
    }
    const leak_label: []const u8 = if (check_leaks) "on" else "off";
    std.debug.print("fuzz: seed={d} iterations={d} corpus={d} leak-check={s}\n", .{
        seed, iterations, corpus.seeds.len, leak_label,
    });

    var stats: Stats = .{
        .compile_errors = .init(arena),
        .spawn_errors = .init(arena),
        .traps = .init(arena),
    };

    var prng: std.Random.DefaultPrng = .init(seed);
    var mutator: Mutator = .{ .rng = prng.random() };
    var snapshot: [max_module_bytes]u8 = undefined;

    var iter_index: u64 = 0;
    while (iter_index < iterations) : (iter_index += 1) {
        const iteration = iter_index;
        var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
        const gpa: std.mem.Allocator = if (check_leaks)
            safe.allocator()
        else
            std.heap.page_allocator;
        stats.iterations += 1;

        var work: std.ArrayList(u8) = .empty;
        var mutated = true;
        mutator.mutate(gpa, corpus.seeds, corpus.valid.len, &work) catch |err| {
            mutated = false;
            stats.unexpected += 1;
            reportFailure(iteration, seed, &.{}, "mutation error: {s}", .{@errorName(err)});
        };
        if (mutated) {
            checkCase(gpa, &stats, iteration, seed, work.items, verbose);
        }
        const snapshot_len = work.items.len;
        @memcpy(snapshot[0..snapshot_len], work.items);
        work.deinit(gpa);

        if (check_leaks) {
            const leaks = safe.deinit();
            if (leaks > 0) {
                stats.leaks += leaks;
                reportFailure(
                    iteration,
                    seed,
                    snapshot[0..snapshot_len],
                    "leaked {d} allocations",
                    .{leaks},
                );
            }
        }
    }

    std.debug.print("\nfuzz summary (seed={d}):\n", .{seed});
    std.debug.print("  iterations:   {d}\n", .{stats.iterations});
    std.debug.print("  compile:      ok={d} err={d}\n", .{ stats.compile_ok, stats.compile_err });
    std.debug.print("  spawn:        ok={d} err={d}\n", .{ stats.spawn_ok, stats.spawn_err });
    std.debug.print("  calls:        ok={d} trap={d} err={d}\n", .{
        stats.calls_ok, stats.calls_trap, stats.calls_err,
    });
    std.debug.print("  leaks:        {d}\n", .{stats.leaks});
    std.debug.print("  determinism:  mismatches={d}\n", .{stats.determinism_mismatches});
    std.debug.print("  unexpected:   {d}\n", .{stats.unexpected});
    try printTopErrors("top compile errors", &stats.compile_errors, arena);
    try printTopErrors("top spawn errors", &stats.spawn_errors, arena);
    try printTopErrors("traps by name", &stats.traps, arena);

    stats.compile_errors.deinit();
    stats.spawn_errors.deinit();
    stats.traps.deinit();

    if (stats.leaks > 0 or stats.determinism_mismatches > 0 or stats.unexpected > 0) return 1;
    return 0;
}

// ---- Smoke test ----

test "scanBodies finds function bodies" {
    const gpa = std.testing.allocator;
    const answer = try buildAnswer(gpa);
    defer gpa.free(answer);
    var bodies: [max_bodies]Span = undefined;
    try std.testing.expectEqual(@as(usize, 1), scanBodies(answer, &bodies));
    try std.testing.expect(bodies[0].end > bodies[0].start);
    const body = answer[bodies[0].start..bodies[0].end];
    try std.testing.expectEqual(@as(u8, 0x0B), body[body.len - 1]);
}

test "mutator produces bytes" {
    const gpa = std.testing.allocator;
    var seed_list: std.ArrayList(Seed) = .empty;
    defer seed_list.deinit(gpa);
    const answer = try buildAnswer(gpa);
    defer gpa.free(answer);
    try seed_list.append(gpa, .{ .name = "answer", .bytes = answer });
    const random = [_]u8{ 0x00, 0xFF, 0x7F, 0x80 };
    try seed_list.append(gpa, .{ .name = "random", .bytes = &random });

    var prng_a: std.Random.DefaultPrng = .init(0x1234);
    var mutator_a: Mutator = .{ .rng = prng_a.random() };
    var prng_b: std.Random.DefaultPrng = .init(0x1234);
    var mutator_b: Mutator = .{ .rng = prng_b.random() };
    var out_a: std.ArrayList(u8) = .empty;
    defer out_a.deinit(gpa);
    var out_b: std.ArrayList(u8) = .empty;
    defer out_b.deinit(gpa);
    var saw_bytes: usize = 0;
    for (0..32) |_| {
        try mutator_a.mutate(gpa, seed_list.items, 1, &out_a);
        try mutator_b.mutate(gpa, seed_list.items, 1, &out_b);
        try std.testing.expect(out_a.items.len <= max_module_bytes);
        try std.testing.expectEqualSlices(u8, out_a.items, out_b.items);
        saw_bytes += out_a.items.len;
    }
    try std.testing.expect(saw_bytes > 0);
}
