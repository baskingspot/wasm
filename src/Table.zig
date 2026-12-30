//! Funcref table. `get`, `set`, and `fill` use the same `FuncRef` as
//! `Value.funcref`; `entries` stores each one as a `Funcref.Handle`.
//!
//! A table can be shared between instances through imports: a reference names
//! its owning instance, so any instance can `call_indirect` through it.
//!
//! Each stored handle whose owner differs from the table's `owner`
//! retains that Core; overwriting or deiniting releases it. Owned tables have
//! their creating Core as `owner` (so their own handles need no retain cycle);
//! host tables have a null owner and retain every stored handle's Core.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Funcref = @import("Funcref.zig");
const FuncRef = @import("Value.zig").FuncRef;

pub const Table = @This();

pub const Error = error{TableOutOfBounds};

entries: []u64,
/// Operational growth cap after applying the creating instance's Limits.
max_elements: u32,
/// Declared maximum used for import type matching, or null when unbounded.
declared_max: ?u32,
/// Creating Core for instance-defined tables; null for host-created tables and
/// preserved as-is when imported.
owner: ?*anyopaque = null,
gpa: Allocator,

const Range = struct {
    start: usize,
    stop: usize,
};

/// Allocates `initial_size` null entries. Requires `initial_size <=
/// max_elements`; growth stops at `max_elements`.
pub fn init(gpa: Allocator, initial_size: u32, max_elements: u32) error{OutOfMemory}!Table {
    assert(initial_size <= max_elements);
    const len: usize = initial_size;
    const entries = try gpa.alloc(u64, len);
    // Zero encodes the null funcref, so zero-initialization is valid.
    @memset(entries, 0);
    return .{
        .entries = entries,
        .max_elements = max_elements,
        .declared_max = max_elements,
        .owner = null,
        .gpa = gpa,
    };
}

pub fn deinit(self: *Table) void {
    Funcref.hold();
    defer Funcref.unhold();
    const external = self.owner == null;
    for (self.entries) |handle| {
        if (self.tracks(handle)) Funcref.release(handle, external);
    }
    self.gpa.free(self.entries);
    self.* = undefined;
}

/// True when the Core behind `handle` is not this table's owner, so the handle
/// needs a retain/release pair here.
fn tracks(self: *const Table, handle: u64) bool {
    const handle_owner = Funcref.owner(handle) orelse return false;
    return if (self.owner) |table_owner| handle_owner != table_owner else true;
}

pub fn size(self: *const Table) u32 {
    return @intCast(self.entries.len);
}

pub fn get(self: *const Table, i: u32) Error!?FuncRef {
    const range = self.checkedRange(i, 1) orelse return error.TableOutOfBounds;
    return Funcref.fromHandle(self.entries[range.start]);
}

pub fn set(self: *Table, i: u32, ref: ?FuncRef) Error!void {
    const range = self.checkedRange(i, 1) orelse return error.TableOutOfBounds;
    const external = self.owner == null;
    const val = Funcref.toHandle(ref);
    if (self.tracks(val)) Funcref.retain(val, external);
    const old = self.entries[range.start];
    self.entries[range.start] = val;
    if (self.tracks(old)) Funcref.release(old, external);
}

/// Returns the previous element count, or -1 at the cap or on allocation
/// failure. Existing entries are preserved and new ones are null.
pub fn grow(self: *Table, delta: u32) i32 {
    const old_size = self.entries.len;
    const old_i32: i32 = math.cast(i32, old_size) orelse return -1;
    const new_size_u64: u64 = @as(u64, old_size) + delta;
    if (new_size_u64 > self.max_elements) return -1;
    if (delta == 0) return old_i32;

    const new_size: usize = @intCast(new_size_u64);
    const new_entries = self.gpa.realloc(self.entries, new_size) catch return -1;
    @memset(new_entries[old_size..], 0);
    self.entries = new_entries;
    return old_i32;
}

pub fn fill(self: *Table, start: u32, ref: ?FuncRef, count: u32) Error!void {
    const range = self.checkedRange(start, count) orelse return error.TableOutOfBounds;
    const slice = self.entries[range.start..range.stop];
    const external = self.owner == null;
    // Old entries stay in the table until the memset.
    Funcref.hold();
    defer Funcref.unhold();
    const val = Funcref.toHandle(ref);
    // Retain every new occurrence before releasing any old one so filling a
    // range with a handle already in it cannot drop the last reference.
    if (self.tracks(val)) {
        for (0..slice.len) |_| Funcref.retain(val, external);
    }
    for (slice) |old| {
        if (self.tracks(old)) Funcref.release(old, external);
    }
    @memset(slice, val);
}

/// Copies within this table; overlapping ranges behave like memmove. Both
/// ranges are checked before any entry is written, and source handles are
/// retained before old destination handles are released.
pub fn copy(self: *Table, dst: u32, src: u32, count: u32) Error!void {
    return self.copyFrom(self, dst, src, count);
}

/// Copies handles from `src` into `self`. Both ranges are checked first;
/// every source handle is retained before old destination handles are released
/// so overlapping or identical source/destination ranges are safe.
pub fn copyFrom(dest: *Table, src: *const Table, dst: u32, src_off: u32, count: u32) Error!void {
    const src_range = src.checkedRange(src_off, count) orelse return error.TableOutOfBounds;
    const dst_range = dest.checkedRange(dst, count) orelse return error.TableOutOfBounds;
    const source = src.entries[src_range.start..src_range.stop];
    const destination = dest.entries[dst_range.start..dst_range.stop];
    const external = dest.owner == null;
    // Old destination entries stay in the table until the memmove.
    Funcref.hold();
    defer Funcref.unhold();
    for (source) |handle| {
        if (dest.tracks(handle)) Funcref.retain(handle, external);
    }
    for (destination) |handle| {
        if (dest.tracks(handle)) Funcref.release(handle, external);
    }
    @memmove(destination, source);
}

fn checkedRange(self: *const Table, offset: u32, len: u64) ?Range {
    const end: u64 = @as(u64, offset) + len;
    if (end > self.entries.len) return null;
    return .{ .start = @intCast(offset), .stop = @intCast(end) };
}

fn ignoreRef(_: *anyopaque, _: bool) void {}

const ignore_ops: Funcref.Ops = .{ .retain = &ignoreRef, .release = &ignoreRef };
var test_owner: u8 = 0;

/// Distinct functions of one owner, for tests that only track identity.
const test_funcs = blk: {
    var funcs: [5]Funcref.Obj = undefined;
    for (&funcs, 0..) |*func, i| {
        func.* = .{ .instance = &test_owner, .func_index = i, .ops = &ignore_ops };
    }
    break :blk funcs;
};

fn setAll(table: *Table, indices: []const ?u32) !void {
    for (indices, 0..) |index, i| {
        try table.set(@intCast(i), if (index) |n| &test_funcs[n] else null);
    }
}

fn expectAll(table: *const Table, indices: []const ?u32) !void {
    try testing.expectEqual(indices.len, table.entries.len);
    for (indices, 0..) |index, i| {
        const expected: ?FuncRef = if (index) |n| &test_funcs[n] else null;
        try testing.expectEqual(expected, try table.get(@intCast(i)));
    }
}

test "init nulls entries and get/set keep funcref identity" {
    var table: Table = try .init(testing.allocator, 2, 3);
    defer table.deinit();

    try testing.expectEqual(@as(u32, 2), table.size());
    try expectAll(&table, &.{ null, null });
    try table.set(1, &test_funcs[0]);
    try expectAll(&table, &.{ null, 0 });
    try table.set(1, &test_funcs[4]);
    try expectAll(&table, &.{ null, 4 });
    try table.set(1, null);
    try expectAll(&table, &.{ null, null });

    try testing.expectError(error.TableOutOfBounds, table.get(2));
    try testing.expectError(error.TableOutOfBounds, table.set(2, null));
    try testing.expectError(error.TableOutOfBounds, table.get(0xFFFF_FFFF));
}

test "fill and copy respect bounds and overlap" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();

    try setAll(&table, &.{ 0, 1, 2, 3 });
    try table.fill(1, &test_funcs[4], 2);
    try expectAll(&table, &.{ 0, 4, 4, 3 });
    try table.fill(0, null, 4);
    try expectAll(&table, &.{ null, null, null, null });

    try setAll(&table, &.{ 0, 1, 2, 3 });
    try table.copy(1, 0, 3);
    try expectAll(&table, &.{ 0, 0, 1, 2 });
    try table.copy(0, 1, 3);
    try expectAll(&table, &.{ 0, 1, 2, 2 });

    try testing.expectError(error.TableOutOfBounds, table.fill(3, null, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(3, 0, 2));
    try table.fill(4, null, 0);
    try expectAll(&table, &.{ 0, 1, 2, 2 });
    try testing.expectError(error.TableOutOfBounds, table.fill(5, null, 0));
    try testing.expectError(error.TableOutOfBounds, table.fill(0xFFFF_FFFF, null, 2));
}

test "copy checks bounds before mutating" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    try setAll(&table, &.{ 0, 1, 2, 3 });
    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try expectAll(&table, &.{ 0, 1, 2, 3 });
}

test "grow returns old size, nulls new entries, and caps at max" {
    var table: Table = try .init(testing.allocator, 2, 4);
    defer table.deinit();
    try table.set(0, &test_funcs[2]);

    try testing.expectEqual(@as(i32, 2), table.grow(2));
    try testing.expectEqual(@as(u32, 4), table.size());
    try expectAll(&table, &.{ 2, null, null, null });

    try testing.expectEqual(@as(i32, -1), table.grow(1));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(i32, 4), table.grow(0));

    var grown: Table = try .init(testing.allocator, 0, 2);
    defer grown.deinit();
    try testing.expectEqual(@as(i32, 0), grown.grow(2));
    try expectAll(&grown, &.{ null, null });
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

test "owned handles retain and release their Core across table operations" {
    var probe: RefProbe = .{};
    const object: Funcref.Obj = .{ .instance = &probe, .func_index = 1, .ops = &test_ops };

    var table: Table = try .init(testing.allocator, 3, 4);

    // Store retains; overwriting with the same handle balances internally.
    try table.set(0, &object);
    try testing.expectEqual(@as(u32, 1), probe.retains);
    try testing.expectEqual(@as(u32, 0), probe.releases);
    try table.set(0, &object);
    try testing.expectEqual(@as(u32, 2), probe.retains);
    try testing.expectEqual(@as(u32, 1), probe.releases);

    // Fill with an already stored handle: retain every new occurrence, then
    // release every old occurrence.
    try table.fill(0, &object, 3);
    try testing.expectEqual(@as(u32, 5), probe.retains);
    try testing.expectEqual(@as(u32, 2), probe.releases);

    // Overlapping copy to itself keeps the reference count exact.
    try table.copy(0, 1, 2);
    try testing.expectEqual(@as(u32, 7), probe.retains);
    try testing.expectEqual(@as(u32, 4), probe.releases);

    // Clearing releases the remaining entries.
    try table.fill(0, null, 3);
    try testing.expectEqual(@as(u32, 7), probe.retains);
    try testing.expectEqual(@as(u32, 7), probe.releases);

    // Deinit releases anything still stored.
    try table.set(1, &object);
    table.deinit();
    try testing.expectEqual(@as(u32, 8), probe.retains);
    try testing.expectEqual(@as(u32, 8), probe.releases);
}

test "table owned by a Core skips references to its own handles" {
    var probe: RefProbe = .{};
    const object: Funcref.Obj = .{ .instance = &probe, .func_index = 0, .ops = &test_ops };

    var table: Table = try .init(testing.allocator, 1, 1);
    table.owner = @ptrCast(&probe);
    try table.set(0, &object);
    try table.set(0, null);
    table.deinit();
    try testing.expectEqual(@as(u32, 0), probe.retains);
    try testing.expectEqual(@as(u32, 0), probe.releases);
}

test "copyFrom transfers handles between tables with correct references" {
    var probe: RefProbe = .{};
    const object: Funcref.Obj = .{ .instance = &probe, .func_index = 5, .ops = &test_ops };

    var src: Table = try .init(testing.allocator, 2, 2);
    defer src.deinit();
    var dst: Table = try .init(testing.allocator, 2, 2);
    defer dst.deinit();

    try src.set(0, &object);
    try testing.expectEqual(@as(u32, 1), probe.retains);
    try dst.copyFrom(&src, 1, 0, 1);
    try testing.expectEqual(@as(u32, 2), probe.retains);
    try testing.expectEqual(@as(?FuncRef, &object), try dst.get(1));
}
