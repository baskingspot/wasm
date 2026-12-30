// ziglint-ignore: Z040
//! Core value, type, and limit descriptors shared across the module.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const Funcref = @import("Funcref.zig");

pub const Valtype = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
    funcref = 0x70,

    /// Decode a slot to a value of this type. i32/f32 live in the low 32 bits;
    /// a funcref slot decodes to the same reference it was encoded from.
    pub fn decode(self: Valtype, slot: u64) Value {
        return switch (self) {
            .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(slot))) },
            .i64 => .{ .i64 = @bitCast(slot) },
            .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(slot))) },
            .f64 => .{ .f64 = @bitCast(slot) },
            .funcref => .{ .funcref = Funcref.fromHandle(slot) },
        };
    }
};

pub const FuncType = struct {
    params: []const Valtype,
    results: []const Valtype,

    /// Structural equality: param and result valtype sequences match exactly.
    pub fn eql(a: FuncType, b: FuncType) bool {
        const same_params = mem.eql(Valtype, a.params, b.params);
        const same_results = mem.eql(Valtype, a.results, b.results);
        return same_params and same_results;
    }
};

/// Reference to one function of one instance. Two references are the same
/// function when the pointers are equal, whichever instance they came through.
///
/// A reference is borrowed: it is valid while the owning instance is alive, or
/// while a `Global` or `Table` holds it. Store it in a host-created `Global` or
/// `Table` to keep it longer. Like the instance, it belongs to one thread.
pub const FuncRef = *const Funcref.Obj;

pub const Value = union(enum) {
    i32: i32,
    i64: i64,
    f32: f32,
    f64: f64,
    funcref: ?FuncRef,

    pub fn valtype(self: Value) Valtype {
        return switch (self) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .funcref => .funcref,
        };
    }

    /// Encode to a slot: i32/f32 zero-extended to 64 bits, i64/f64 full width,
    /// and funcref as its handle, with null as 0.
    pub fn encode(self: Value) u64 {
        return switch (self) {
            .i32 => |v| @as(u64, @as(u32, @bitCast(v))),
            .i64 => |v| @bitCast(v),
            .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
            .f64 => |v| @bitCast(v),
            .funcref => |ref| Funcref.toHandle(ref),
        };
    }
};

pub const max_results = 32;

pub const Results = struct {
    len: u8,
    buf: [max_results]Value,

    pub const empty: Results = .{ .len = 0, .buf = undefined };

    pub fn slice(self: *const Results) []const Value {
        return self.buf[0..self.len];
    }

    pub fn get(self: *const Results, i: usize) Value {
        assert(i < self.len);
        return self.buf[i];
    }

    pub fn single(self: *const Results) Value {
        assert(self.len == 1);
        return self.buf[0];
    }
};

// ast-grep-ignore: public-struct-field-default -- options: runtime caps keep their defaults.
pub const Limits = struct {
    fuel: u64 = 10_000_000, // guest instructions remaining
    max_pages: u32 = 256, // linear memory cap, 64 KiB pages
    max_call_depth: u32 = 512, // frames
    max_values: u32 = 65_536, // u64 slots across locals + operands
    max_table_elements: u32 = 65_536, // per table
};

pub const CompileOptions = struct {
    diagnostics: ?*Diagnostics = null,
};

/// Filled by `Module.compile` and `Instance.spawn` on error. `offset` is an
/// absolute byte offset in the module bytes; `detail` is a static string.
/// `instance` identifies a runtime trap's owning instance when one exists.
pub const Diagnostics = struct {
    instance: ?u64,
    offset: u32,
    function: ?u32,
    detail: ?[]const u8,

    pub const empty: Diagnostics = .{
        .instance = null,
        .offset = 0,
        .function = null,
        .detail = null,
    };
};

/// Decoded resizable limits shared with the binary format layer.
pub const ResizableLimits = struct {
    min: u32,
    max: ?u32,
};

pub const TableType = struct {
    elem: Valtype,
    limits: ResizableLimits,
};

pub const MemoryType = struct {
    limits: ResizableLimits,
};

pub const GlobalType = struct {
    valtype: Valtype,
    mutable: bool,
};

test "valtype encodings" {
    try testing.expectEqual(@as(u8, 0x7F), @backingInt(Valtype.i32));
    try testing.expectEqual(@as(u8, 0x7E), @backingInt(Valtype.i64));
    try testing.expectEqual(@as(u8, 0x7D), @backingInt(Valtype.f32));
    try testing.expectEqual(@as(u8, 0x7C), @backingInt(Valtype.f64));
    try testing.expectEqual(@as(u8, 0x70), @backingInt(Valtype.funcref));
}

fn ignoreRef(_: *anyopaque, _: bool) void {}

var test_owner: u8 = 0;
const test_ops: Funcref.Ops = .{ .retain = &ignoreRef, .release = &ignoreRef };
const test_func: Funcref.Obj = .{ .instance = &test_owner, .func_index = 3, .ops = &test_ops };

test "slot encode and decode round-trip" {
    const cases = [_]Value{
        .{ .i32 = -1 },
        .{ .i32 = 0 },
        .{ .i32 = 0x7FFF_FFFF },
        .{ .i64 = -9_000_000_000 },
        .{ .i64 = 0x7FFF_FFFF_FFFF_FFFF },
        .{ .f32 = 1.5 },
        .{ .f32 = -0.0 },
        .{ .f64 = -2.25 },
        .{ .f64 = 0.0 },
        .{ .funcref = null },
        .{ .funcref = &test_func },
    };
    for (cases) |value| {
        const slot = value.encode();
        const decoded = value.valtype().decode(slot);
        try testing.expectEqual(value.valtype(), decoded.valtype());
        try testing.expectEqual(slot, decoded.encode());
    }
}

test "i32 and f32 slots zero-extend, floats keep bits" {
    try testing.expectEqual(@as(u64, 0xFFFF_FFFF), (Value{ .i32 = -1 }).encode());
    const f32_bits: u32 = 0xFFC0_1234; // negative NaN payload
    const slot = (Value{ .f32 = @bitCast(f32_bits) }).encode();
    try testing.expectEqual(@as(u64, 0x0000_0000_FFC0_1234), slot);

    const f64_bits: u64 = 0xFFF8_0000_0000_1234;
    const wide = (Value{ .f64 = @bitCast(f64_bits) }).encode();
    try testing.expectEqual(f64_bits, wide);
    try testing.expectEqual(wide, Valtype.f64.decode(wide).encode());
}

test "funcref slots keep the reference and encode null as 0" {
    try testing.expectEqual(@as(u64, 0), (Value{ .funcref = null }).encode());
    try testing.expectEqual(@as(?FuncRef, null), Valtype.funcref.decode(0).funcref);

    const slot = (Value{ .funcref = &test_func }).encode();
    try testing.expect(slot != 0);
    try testing.expectEqual(@as(?FuncRef, &test_func), Valtype.funcref.decode(slot).funcref);
}

test "func type equality compares params and results" {
    const a: FuncType = .{ .params = &.{ .i32, .f64 }, .results = &.{.i32} };
    const b: FuncType = .{ .params = &.{ .i32, .f64 }, .results = &.{.i32} };
    try testing.expect(a.eql(b));

    const diff_params: FuncType = .{ .params = &.{ .i32, .i64 }, .results = &.{.i32} };
    try testing.expect(!a.eql(diff_params));

    const no_results: FuncType = .{ .params = &.{ .i32, .f64 }, .results = &.{} };
    try testing.expect(!a.eql(no_results));
}

test "results accessors" {
    var results: Results = .{ .len = 2, .buf = undefined };
    results.buf[0] = .{ .i32 = 7 };
    results.buf[1] = .{ .f64 = 1.25 };

    try testing.expectEqual(@as(usize, 2), results.slice().len);
    try testing.expectEqual(@as(i32, 7), results.get(0).i32);
    try testing.expectEqual(@as(f64, 1.25), results.get(1).f64);
    try testing.expectEqual(@as(u64, 7), results.slice()[0].encode());

    var single: Results = .{ .len = 1, .buf = undefined };
    single.buf[0] = .{ .funcref = &test_func };
    try testing.expectEqual(@as(?FuncRef, &test_func), single.single().funcref);
    try testing.expectEqual(@as(usize, 1), single.slice().len);
}
