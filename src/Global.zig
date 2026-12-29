//! Mutable or immutable wasm global, stored as one untyped 64-bit slot.
//!
//! A funcref global keeps the function's owning instance alive while it holds
//! the reference, so a host-created one must be released with `deinit`.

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

/// Creates a host global. A non-null funcref is retained until it is replaced
/// or the global is deinited.
pub fn init(valtype: Valtype, mutability: Mutability, value: Value) Global {
    assert(value.valtype() == valtype);
    return .initSlot(valtype, mutability, null, value.encode());
}

/// Creates a global from a raw slot with a known owner. Used for defined
/// globals: the slot may be a funcref handle from another Core, which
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

/// Releases a stored funcref handle and invalidates the global. Host
/// globals must call this before discarding the struct.
pub fn deinit(self: *Global) void {
    if (self.tracks(self.slot)) Funcref.release(self.slot, self.owner == null);
    self.* = undefined;
}

/// True when the Core behind `handle` is not this global's owner, so the
/// handle needs a retain/release pair here.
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
    return self.valtype.decode(self.slot);
}

/// Sets a value from the host. A non-null funcref is retained before the old
/// one is released.
pub fn setValue(self: *Global, value: Value) Error!void {
    if (self.mutability == .constant) return error.ImmutableGlobal;
    if (value.valtype() != self.valtype) return error.TypeMismatch;
    self.setSlot(value.encode());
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

test "a host global keeps funcref identity and its reference count" {
    var probe: RefProbe = .{};
    const object: Funcref.Obj = .{ .instance = &probe, .func_index = 7, .ops = &test_ops };
    const handle = Funcref.toHandle(&object);

    var global: Global = .init(.funcref, .mutable, .{ .funcref = null });
    try testing.expectEqual(@as(u64, 0), global.getSlot());
    global.setSlot(handle);
    try testing.expectEqual(handle, global.getSlot());
    try testing.expectEqual(@as(?FuncRef, &object), global.getValue().funcref);
    try testing.expectEqual(@as(u32, 1), probe.retains);
    try testing.expectEqual(@as(u32, 0), probe.releases);

    // Storing the same handle retains before releasing, keeping the count.
    global.setSlot(handle);
    try testing.expectEqual(@as(u32, 2), probe.retains);
    try testing.expectEqual(@as(u32, 1), probe.releases);

    try global.setValue(.{ .funcref = null });
    try testing.expectEqual(@as(?FuncRef, null), global.getValue().funcref);
    try testing.expectEqual(@as(u32, 2), probe.releases);

    try global.setValue(.{ .funcref = &object });
    try testing.expectEqual(handle, global.getSlot());
    global.deinit();
    try testing.expectEqual(@as(u32, 3), probe.retains);
    try testing.expectEqual(@as(u32, 3), probe.releases);

    // `init` takes a reference too, so `deinit` balances it.
    var seeded: Global = .init(.funcref, .constant, .{ .funcref = &object });
    try testing.expectEqual(@as(?FuncRef, &object), seeded.getValue().funcref);
    seeded.deinit();
    try testing.expectEqual(@as(u32, 4), probe.retains);
    try testing.expectEqual(@as(u32, 4), probe.releases);
}

test "owned globals skip retaining handles from their own owner" {
    var probe: RefProbe = .{};
    const object: Funcref.Obj = .{ .instance = &probe, .func_index = 2, .ops = &test_ops };
    const handle = Funcref.toHandle(&object);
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
