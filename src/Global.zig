//! Mutable or immutable wasm global, stored as one untyped 64-bit slot.
//!
//! Inside an instance the slot holds owned funcref handles (or relative
//! handles set by the host). `getValue`/`setValue` are the host boundary:
//! funcref values convert to and from relative handles, so a funcref set by
//! the host is resolved relative to the instance that later reads it.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Funcref = @import("Funcref.zig");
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
/// Core pointer for instance-defined globals; null for host-created globals.
/// Handles whose owner differs from this value are retained while stored.
owner: ?*anyopaque = null,

pub fn init(valtype: Valtype, mutability: Mutability, value: Value) Global {
    assert(value.valtype() == valtype);
    return .{
        .valtype = valtype,
        .mutability = mutability,
        .slot = encodeValue(value),
        .owner = null,
    };
}

/// Creates a global from a raw slot with a known owner. Used for defined
/// globals: the slot may be an owned funcref handle from another Core, which
/// is retained before being stored.
pub fn initSlot(
    valtype: Valtype,
    mutability: Mutability,
    owner: ?*anyopaque,
    slot: u64,
) Global {
    var global: Global = .{
        .valtype = valtype,
        .mutability = mutability,
        .slot = 0,
        .owner = owner,
    };
    global.setSlot(slot);
    return global;
}

/// Releases a stored owned funcref handle and invalidates the global. Host
/// globals must call this before discarding the struct.
pub fn deinit(self: *Global) void {
    if (self.tracks(self.slot)) Funcref.release(self.slot, self.owner == null);
    self.* = undefined;
}

/// True when `handle` is an owned handle whose Core is not this global's
/// owner, so it needs a retain/release pair here.
fn tracks(self: *const Global, handle: u64) bool {
    if (self.valtype != .funcref) return false;
    const handle_owner = Funcref.owner(handle) orelse return false;
    return if (self.owner) |self_owner| handle_owner != self_owner else true;
}

/// Raw slot read for the interpreter. The slot is a handle for funcref
/// globals, so ownership survives `global.get`/`global.set`.
pub fn getSlot(self: *const Global) u64 {
    return self.slot;
}

/// Raw slot write for the interpreter. Validation guarantees the global is
/// mutable and the slot's type matches the declared valtype. The new handle
/// is retained before the old one is released so storing the same handle is
/// safe.
pub fn setSlot(self: *Global, slot: u64) void {
    const external = self.owner == null;
    if (self.tracks(slot)) Funcref.retain(slot, external);
    const old = self.slot;
    self.slot = slot;
    if (self.tracks(old)) Funcref.release(old, external);
}

pub fn getValue(self: *const Global) Value {
    return decodeValue(self.valtype, self.slot);
}

/// Sets a value from the host boundary. Funcref values encode as relative
/// handles and are resolved against whichever instance reads them next.
pub fn setValue(self: *Global, value: Value) Error!void {
    if (self.mutability == .constant) return error.ImmutableGlobal;
    if (value.valtype() != self.valtype) return error.TypeMismatch;
    self.setSlot(encodeValue(value));
}

/// Encodes i32/f32 into the low 32 bits zero-extended, i64/f64 across all 64
/// bits, and funcref as 0 for null or a relative handle otherwise.
pub fn encodeValue(value: Value) u64 {
    return switch (value) {
        .i32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .i64 => |v| @bitCast(v),
        .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        .funcref => |ref| if (ref) |index| Funcref.relative(index) else 0,
    };
}

pub fn decodeValue(valtype: Valtype, slot: u64) Value {
    return switch (valtype) {
        .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(slot))) },
        .i64 => .{ .i64 = @bitCast(slot) },
        .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(slot))) },
        .f64 => .{ .f64 = @bitCast(slot) },
        .funcref => .{ .funcref = Funcref.index(slot) },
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

test "funcref encoding is null=0 and relative handles otherwise" {
    try testing.expectEqual(@as(u64, 0), encodeValue(.{ .funcref = null }));
    try testing.expectEqual(Funcref.relative(0), encodeValue(.{ .funcref = 0 }));
    try testing.expectEqual(@as(u64, 1), encodeValue(.{ .funcref = 0 }));
    try testing.expectEqual(@as(u64, 11), encodeValue(.{ .funcref = 5 }));

    try testing.expectEqual(@as(?FuncRef, null), decodeValue(.funcref, 0).funcref);
    try testing.expectEqual(@as(?FuncRef, 0), decodeValue(.funcref, 1).funcref);
    try testing.expectEqual(@as(?FuncRef, 5), decodeValue(.funcref, 11).funcref);

    var global: Global = .init(.funcref, .mutable, .{ .funcref = 5 });
    try testing.expectEqual(@as(u64, 11), global.slot);
    try testing.expectEqual(@as(?FuncRef, 5), global.getValue().funcref);
    try global.setValue(.{ .funcref = null });
    try testing.expectEqual(@as(u64, 0), global.slot);
    try testing.expectEqual(@as(?FuncRef, null), global.getValue().funcref);
}

const RefProbe = struct {
    retains: u32 = 0,
    releases: u32 = 0,
};

fn probeRetain(context: *anyopaque, external: bool) void {
    _ = external;
    const probe: *RefProbe = @ptrCast(@alignCast(context));
    probe.retains += 1;
}

fn probeRelease(context: *anyopaque, external: bool) void {
    _ = external;
    const probe: *RefProbe = @ptrCast(@alignCast(context));
    probe.releases += 1;
}

const test_ops: Funcref.Ops = .{ .retain = &probeRetain, .release = &probeRelease };

test "raw slots preserve owned handles and getValue decodes them" {
    var probe: RefProbe = .{};
    var object: Funcref.Obj = .{ .instance = &probe, .func_index = 7, .ops = &test_ops };
    const handle = Funcref.owned(&object);

    var global: Global = .init(.funcref, .mutable, .{ .funcref = null });
    try testing.expectEqual(@as(u64, 0), global.getSlot());
    global.setSlot(handle);
    try testing.expectEqual(handle, global.getSlot());
    try testing.expectEqual(@as(?FuncRef, 7), global.getValue().funcref);
    try testing.expectEqual(@as(u32, 1), probe.retains);
    try testing.expectEqual(@as(u32, 0), probe.releases);

    // Storing the same handle retains before releasing, keeping the count.
    global.setSlot(handle);
    try testing.expectEqual(@as(u32, 2), probe.retains);
    try testing.expectEqual(@as(u32, 1), probe.releases);

    // Relative handles also decode, resolving in the reader's own space and
    // releasing the previous owned handle.
    global.setSlot(Funcref.relative(3));
    try testing.expectEqual(@as(?FuncRef, 3), global.getValue().funcref);
    try testing.expectEqual(@as(u32, 2), probe.releases);

    global.setSlot(handle);
    global.deinit();
    try testing.expectEqual(@as(u32, 3), probe.retains);
    try testing.expectEqual(@as(u32, 3), probe.releases);
}

test "owned globals skip retaining handles from their own owner" {
    var probe: RefProbe = .{};
    var object: Funcref.Obj = .{ .instance = &probe, .func_index = 2, .ops = &test_ops };
    const handle = Funcref.owned(&object);
    var global: Global = .initSlot(.funcref, .mutable, @ptrCast(&probe), handle);
    global.setSlot(handle);
    global.deinit();
    try testing.expectEqual(@as(u32, 0), probe.retains);
    try testing.expectEqual(@as(u32, 0), probe.releases);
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
