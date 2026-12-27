// ziglint-ignore: Z040
//! Funcref handles carry function identity across instances.
//!
//! A `Handle` is a `u64`; zero is the null funcref. Owned handles are aligned
//! pointers to `Obj` blocks stored in the owning instance's `funcrefs` slice
//! (low bit 0 because `Obj` is pointer-aligned). Relative handles have the low
//! bit set and encode `(index << 1) | 1`; they name a function index in the
//! index space of the instance that reads them and are used at host/global
//! boundaries where no instance is available.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

pub const Handle = u64;

pub const Obj = struct {
    instance: *anyopaque,
    func_index: u32,
};

/// Encodes an owned handle for `obj`. `obj` must be at least 2-byte aligned.
pub fn owned(object: *Obj) Handle {
    const address = @intFromPtr(object);
    assert(address & 1 == 0);
    return @intCast(address);
}

/// Returns the object behind an owned handle, or null for the null funcref and
/// relative handles.
pub fn obj(handle: Handle) ?*Obj {
    if (handle == 0 or handle & 1 != 0) return null;
    return @ptrFromInt(@as(usize, @intCast(handle)));
}

/// Encodes a relative handle for a function index in the reading instance's
/// index space.
pub fn relative(index_value: u32) Handle {
    return (@as(Handle, index_value) << 1) | 1;
}

/// Returns the function index named by a handle, or null for the null funcref.
/// Owned handles dereference `Obj.func_index`; relative handles shift the
/// encoded index back out.
pub fn index(handle: Handle) ?u32 {
    if (handle == 0) return null;
    if (handle & 1 != 0) return @intCast(handle >> 1);
    const object = obj(handle).?;
    return object.func_index;
}

/// True only for the null funcref handle.
pub fn isNull(handle: Handle) bool {
    return handle == 0;
}

test "null handle" {
    try testing.expect(isNull(0));
    try testing.expectEqual(@as(?*Obj, null), obj(0));
    try testing.expectEqual(@as(?u32, null), index(0));
    try testing.expect(!isNull(relative(0)));
    try testing.expect(!isNull(relative(7)));
}

test "owned handles point at objects" {
    var instance_slot: u32 = 99;
    var objects = [_]Obj{
        .{ .instance = &instance_slot, .func_index = 0 },
        .{ .instance = &instance_slot, .func_index = 5 },
    };
    const first = owned(&objects[0]);
    const second = owned(&objects[1]);

    try testing.expect(first != 0);
    try testing.expect(first & 1 == 0);
    try testing.expect(first != second);
    try testing.expectEqual(obj(first).?, &objects[0]);
    try testing.expectEqual(obj(second).?, &objects[1]);
    try testing.expectEqual(@as(?u32, 0), index(first));
    try testing.expectEqual(@as(?u32, 5), index(second));
    try testing.expectEqual(obj(first).?.instance, @as(*anyopaque, &instance_slot));
}

test "relative handles encode index with low bit set" {
    try testing.expectEqual(@as(Handle, 1), relative(0));
    try testing.expectEqual(@as(Handle, 5), relative(2));
    try testing.expectEqual(@as(Handle, 83), relative(41));
    try testing.expect(relative(0) & 1 == 1);

    try testing.expectEqual(@as(?*Obj, null), obj(relative(3)));
    try testing.expectEqual(@as(?u32, 0), index(relative(0)));
    try testing.expectEqual(@as(?u32, 2), index(relative(2)));
    try testing.expectEqual(@as(?u32, 41), index(relative(41)));
    try testing.expectEqual(@as(?u32, std.math.maxInt(u32)), index(relative(
        std.math.maxInt(u32),
    )));
}

test "owned and relative handles are disjoint" {
    var objects = [_]Obj{
        .{ .instance = undefined, .func_index = 3 },
    };
    const pointer_handle = owned(&objects[0]);
    try testing.expect(obj(pointer_handle) != null);
    try testing.expectEqual(@as(?u32, 3), index(pointer_handle));
    try testing.expectEqual(@as(?*Obj, null), obj(relative(3)));
    try testing.expect(pointer_handle != relative(3));
}
