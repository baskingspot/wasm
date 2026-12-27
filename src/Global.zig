//! Mutable or immutable wasm global, stored as one untyped 64-bit slot.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const values = @import("Value.zig");
const FuncRef = values.FuncRef;
const Valtype = values.Valtype;
const Value = values.Value;

pub const Global = @This();

pub const Mutability = enum { constant, mutable };
pub const Error = error{ TypeMismatch, ImmutableGlobal };

valtype: Valtype,
mutability: Mutability,
slot: u64,

pub fn init(valtype: Valtype, mutability: Mutability, value: Value) Global {
    assert(value.valtype() == valtype);
    return .{
        .valtype = valtype,
        .mutability = mutability,
        .slot = encodeValue(value),
    };
}

pub fn getValue(self: *const Global) Value {
    return decodeValue(self.valtype, self.slot);
}

pub fn setValue(self: *Global, value: Value) Error!void {
    if (self.mutability == .constant) return error.ImmutableGlobal;
    if (value.valtype() != self.valtype) return error.TypeMismatch;
    self.slot = encodeValue(value);
}

/// Encodes i32/f32 into the low 32 bits zero-extended, i64/f64 across all 64
/// bits, and funcref as 0 for null or `func_index + 1`.
pub fn encodeValue(value: Value) u64 {
    return switch (value) {
        .i32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .i64 => |v| @bitCast(v),
        .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        .funcref => |ref| if (ref) |index| @as(u64, index) + 1 else 0,
    };
}

pub fn decodeValue(valtype: Valtype, slot: u64) Value {
    return switch (valtype) {
        .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(slot))) },
        .i64 => .{ .i64 = @bitCast(slot) },
        .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(slot))) },
        .f64 => .{ .f64 = @bitCast(slot) },
        .funcref => .{ .funcref = if (slot == 0) null else @as(FuncRef, @truncate(slot - 1)) },
    };
}

test "init and getValue round-trip every type" {
    const narrow: Global = .init(.i32, .mutable, .{ .i32 = -7 });
    try testing.expectEqual(@as(u64, 0xFFFF_FFF9), narrow.slot);
    try testing.expectEqual(@as(i32, -7), narrow.getValue().i32);

    const wide: Global = .init(.i64, .constant, .{ .i64 = -9_000_000_000 });
    try testing.expectEqual(@as(i64, -9_000_000_000), wide.getValue().i64);

    const half: Global = .init(.f32, .constant, .{ .f32 = 1.5 });
    try testing.expectEqual(@as(u64, @as(u32, @bitCast(@as(f32, 1.5)))), half.slot);
    try testing.expectEqual(@as(f32, 1.5), half.getValue().f32);

    const double: Global = .init(.f64, .constant, .{ .f64 = -2.25 });
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, -2.25))), double.slot);
    try testing.expectEqual(@as(f64, -2.25), double.getValue().f64);
}

test "i32 and f32 slots zero-extend and keep float bits" {
    try testing.expectEqual(@as(u64, 0xFFFF_FFFF), encodeValue(.{ .i32 = -1 }));
    const f32_bits: u32 = 0xFFC0_1234;
    const slot = encodeValue(.{ .f32 = @bitCast(f32_bits) });
    try testing.expectEqual(@as(u64, f32_bits), slot);
    try testing.expectEqual(f32_bits, @as(u32, @bitCast(decodeValue(.f32, slot).f32)));

    const f64_bits: u64 = 0xFFF8_0000_0000_1234;
    try testing.expectEqual(f64_bits, encodeValue(.{ .f64 = @bitCast(f64_bits) }));
    try testing.expectEqual(f64_bits, @as(u64, @bitCast(decodeValue(.f64, f64_bits).f64)));
}

test "funcref encoding is null=0 and index+1 otherwise" {
    try testing.expectEqual(@as(u64, 0), encodeValue(.{ .funcref = null }));
    try testing.expectEqual(@as(u64, 1), encodeValue(.{ .funcref = 0 }));
    try testing.expectEqual(@as(u64, 6), encodeValue(.{ .funcref = 5 }));

    try testing.expectEqual(@as(?FuncRef, null), decodeValue(.funcref, 0).funcref);
    try testing.expectEqual(@as(?FuncRef, 0), decodeValue(.funcref, 1).funcref);
    try testing.expectEqual(@as(?FuncRef, 5), decodeValue(.funcref, 6).funcref);

    var global: Global = .init(.funcref, .mutable, .{ .funcref = 5 });
    try testing.expectEqual(@as(u64, 6), global.slot);
    try testing.expectEqual(@as(?FuncRef, 5), global.getValue().funcref);
    try global.setValue(.{ .funcref = null });
    try testing.expectEqual(@as(u64, 0), global.slot);
    try testing.expectEqual(@as(?FuncRef, null), global.getValue().funcref);
}

test "setValue rejects immutability and type mismatches" {
    var frozen: Global = .init(.i32, .constant, .{ .i32 = 1 });
    try testing.expectError(error.ImmutableGlobal, frozen.setValue(.{ .i32 = 2 }));
    try testing.expectError(error.ImmutableGlobal, frozen.setValue(.{ .f32 = 2 }));
    try testing.expectEqual(@as(i32, 1), frozen.getValue().i32);

    var global: Global = .init(.i32, .mutable, .{ .i32 = 1 });
    try testing.expectError(error.TypeMismatch, global.setValue(.{ .i64 = 2 }));
    try testing.expectError(error.TypeMismatch, global.setValue(.{ .f32 = 2 }));
    try testing.expectError(error.TypeMismatch, global.setValue(.{ .funcref = null }));
    try testing.expectEqual(@as(i32, 1), global.getValue().i32);

    try global.setValue(.{ .i32 = 2 });
    try testing.expectEqual(@as(i32, 2), global.getValue().i32);
}
