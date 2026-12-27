//! Mutable or immutable wasm global, stored as one untyped 64-bit slot.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const values = @import("Value.zig");
const Valtype = values.Valtype;
const Value = values.Value;

pub const Global = @This();

pub const Mutability = enum { constant, mutable };

valtype: Valtype,
mutability: Mutability,
slot: u64,

pub fn init(valtype: Valtype, mutability: Mutability, value: Value) Global {
    assert(value.valtype() == valtype);
    return .{
        .valtype = valtype,
        .mutability = mutability,
        .slot = value.encode(),
    };
}

pub fn getValue(self: *const Global) Value {
    return self.valtype.decode(self.slot);
}

pub fn setValue(self: *Global, value: Value) error{ TypeMismatch, ImmutableGlobal }!void {
    if (self.mutability == .constant) return error.ImmutableGlobal;
    if (value.valtype() != self.valtype) return error.TypeMismatch;
    self.slot = value.encode();
}

test "init and getValue round-trip every type" {
    const mutable: Global = .init(.i32, .mutable, .{ .i32 = -7 });
    try testing.expectEqual(@as(u64, 0xFFFF_FFF9), mutable.slot);
    try testing.expectEqual(@as(i32, -7), mutable.getValue().i32);

    const wide: Global = .init(.i64, .constant, .{ .i64 = -9_000_000_000 });
    try testing.expectEqual(@as(i64, -9_000_000_000), wide.getValue().i64);

    const half: Global = .init(.f32, .constant, .{ .f32 = 1.5 });
    try testing.expectEqual(@as(f32, 1.5), half.getValue().f32);

    const double: Global = .init(.f64, .constant, .{ .f64 = -2.25 });
    try testing.expectEqual(@as(f64, -2.25), double.getValue().f64);
}

test "funcref globals encode null as 0 and index+1 otherwise" {
    const null_ref: Global = .init(.funcref, .constant, .{ .funcref = null });
    try testing.expectEqual(@as(u64, 0), null_ref.slot);
    try testing.expectEqual(@as(?u32, null), null_ref.getValue().funcref);

    var zero_ref: Global = .init(.funcref, .mutable, .{ .funcref = 0 });
    try testing.expectEqual(@as(u64, 1), zero_ref.slot);
    try testing.expectEqual(@as(?u32, 0), zero_ref.getValue().funcref);

    try zero_ref.setValue(.{ .funcref = 5 });
    try testing.expectEqual(@as(u64, 6), zero_ref.slot);
    try testing.expectEqual(@as(?u32, 5), zero_ref.getValue().funcref);

    try zero_ref.setValue(.{ .funcref = null });
    try testing.expectEqual(@as(u64, 0), zero_ref.slot);
    try testing.expectEqual(@as(?u32, null), zero_ref.getValue().funcref);
}

test "setValue rejects immutability and type mismatches" {
    const constant: Global = .init(.i32, .constant, .{ .i32 = 1 });
    var frozen = constant;
    try testing.expectError(error.ImmutableGlobal, frozen.setValue(.{ .i32 = 2 }));
    try testing.expectEqual(@as(i32, 1), frozen.getValue().i32);

    var global: Global = .init(.i32, .mutable, .{ .i32 = 1 });
    try testing.expectError(error.TypeMismatch, global.setValue(.{ .i64 = 2 }));
    try testing.expectError(error.TypeMismatch, global.setValue(.{ .f32 = 2 }));
    try testing.expectError(error.TypeMismatch, global.setValue(.{ .funcref = null }));
    try testing.expectEqual(@as(i32, 1), global.getValue().i32);

    try global.setValue(.{ .i32 = 2 });
    try testing.expectEqual(@as(i32, 2), global.getValue().i32);
}
