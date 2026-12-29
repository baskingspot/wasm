//! Funcref table of opaque 64-bit handles. Entry 0 is the null funcref;
//! non-zero entries are `Funcref.Handle` values owned by the instance whose
//! function was stored.
//!
//! A table can be shared between instances through imports: entries carry the
//! owning instance inside owned handles, so any instance can `call_indirect`
//! through them correctly. Embedders see only opaque handles: `get`, `set`,
//! `fill`, and `grow` take and return `u64` handles, and table entries are not
//! interchangeable with `Value.funcref` indices.
//!
//! Each stored owned handle whose owner differs from the table's `owner`
//! retains that Core; overwriting or deiniting releases it. Owned tables have
//! their creating Core as `owner` (so their own handles need no retain cycle);
//! host tables have a null owner and retain every stored handle's Core.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Funcref = @import("Funcref.zig");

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
    const external = self.owner == null;
    for (self.entries) |handle| {
        if (self.tracks(handle)) Funcref.release(handle, external);
    }
    self.gpa.free(self.entries);
    self.* = undefined;
}

/// True when `handle` is an owned handle whose Core is not this table's owner,
/// so it needs a retain/release pair here.
fn tracks(self: *const Table, handle: u64) bool {
    const handle_owner = Funcref.owner(handle) orelse return false;
    return if (self.owner) |table_owner| handle_owner != table_owner else true;
}

pub fn size(self: *const Table) u32 {
    return @intCast(self.entries.len);
}

pub fn get(self: *const Table, i: u32) Error!u64 {
    const range = self.checkedRange(i, 1) orelse return error.TableOutOfBounds;
    return self.entries[range.start];
}

pub fn set(self: *Table, i: u32, val: u64) Error!void {
    const range = self.checkedRange(i, 1) orelse return error.TableOutOfBounds;
    const external = self.owner == null;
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

pub fn fill(self: *Table, start: u32, val: u64, count: u32) Error!void {
    const range = self.checkedRange(start, count) orelse return error.TableOutOfBounds;
    const slice = self.entries[range.start..range.stop];
    const external = self.owner == null;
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

test "init zeroes entries and get/set store opaque handles" {
    var table: Table = try .init(testing.allocator, 2, 3);
    defer table.deinit();

    try testing.expectEqual(@as(u32, 2), table.size());
    try testing.expectEqual(@as(u64, 0), table.entries[0]);
    try testing.expectEqual(@as(u64, 0), try table.get(0));

    // Relative handles are stored verbatim and need no owner references.
    try table.set(1, Funcref.relative(0));
    try testing.expectEqual(Funcref.relative(0), table.entries[1]);
    try testing.expectEqual(Funcref.relative(0), try table.get(1));

    try table.set(1, Funcref.relative(77));
    try testing.expectEqual(Funcref.relative(77), table.entries[1]);
    try table.set(1, 0);
    try testing.expectEqual(@as(u64, 0), try table.get(1));

    try testing.expectError(error.TableOutOfBounds, table.get(2));
    try testing.expectError(error.TableOutOfBounds, table.set(2, 1));
    try testing.expectError(error.TableOutOfBounds, table.get(0xFFFF_FFFF));
}

test "fill and copy respect bounds and overlap" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    for (0..4) |i| table.entries[i] = Funcref.relative(@intCast(i + 1));

    const seven = Funcref.relative(7);
    try table.fill(1, seven, 2);
    try testing.expectEqualSlices(
        u64,
        &.{ Funcref.relative(1), seven, seven, Funcref.relative(4) },
        table.entries,
    );
    try table.fill(0, 0, 4);
    try testing.expectEqualSlices(u64, &.{ 0, 0, 0, 0 }, table.entries);

    for (0..4) |i| table.entries[i] = Funcref.relative(@intCast(i + 1));
    try table.copy(1, 0, 3);
    try testing.expectEqualSlices(u64, &.{
        Funcref.relative(1),
        Funcref.relative(1),
        Funcref.relative(2),
        Funcref.relative(3),
    }, table.entries);
    try table.copy(0, 1, 3);
    try testing.expectEqualSlices(u64, &.{
        Funcref.relative(1),
        Funcref.relative(2),
        Funcref.relative(3),
        Funcref.relative(3),
    }, table.entries);

    try testing.expectError(error.TableOutOfBounds, table.fill(3, 1, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(3, 0, 2));
    try table.fill(4, 1, 0);
    try testing.expectEqualSlices(u64, &.{
        Funcref.relative(1),
        Funcref.relative(2),
        Funcref.relative(3),
        Funcref.relative(3),
    }, table.entries);
    try testing.expectError(error.TableOutOfBounds, table.fill(5, 1, 0));
    try testing.expectError(error.TableOutOfBounds, table.fill(0xFFFF_FFFF, 1, 2));
}

test "copy checks bounds before mutating" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    for (0..4) |i| table.entries[i] = Funcref.relative(@intCast(i + 1));

    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectEqualSlices(u64, &.{
        Funcref.relative(1),
        Funcref.relative(2),
        Funcref.relative(3),
        Funcref.relative(4),
    }, table.entries);
}

test "grow returns old size, zeroes new entries, and caps at max" {
    var table: Table = try .init(testing.allocator, 2, 4);
    defer table.deinit();
    try table.set(0, Funcref.relative(9));

    try testing.expectEqual(@as(i32, 2), table.grow(2));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(u64, 0), table.entries[2]);
    try testing.expectEqual(@as(u64, 0), table.entries[3]);
    try testing.expectEqual(Funcref.relative(9), try table.get(0));

    try testing.expectEqual(@as(i32, -1), table.grow(1));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(i32, 4), table.grow(0));

    var grown: Table = try .init(testing.allocator, 0, 2);
    defer grown.deinit();
    try testing.expectEqual(@as(i32, 0), grown.grow(2));
    try testing.expectEqualSlices(u64, &.{ 0, 0 }, grown.entries);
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
    var object: Funcref.Obj = .{ .instance = &probe, .func_index = 1, .ops = &test_ops };
    const handle = Funcref.owned(&object);

    var table: Table = try .init(testing.allocator, 3, 4);

    // Store retains; overwriting with the same handle balances internally.
    try table.set(0, handle);
    try testing.expectEqual(@as(u32, 1), probe.retains);
    try testing.expectEqual(@as(u32, 0), probe.releases);
    try table.set(0, handle);
    try testing.expectEqual(@as(u32, 2), probe.retains);
    try testing.expectEqual(@as(u32, 1), probe.releases);

    // Fill with an already stored handle: retain every new occurrence, then
    // release every old occurrence.
    try table.fill(0, handle, 3);
    try testing.expectEqual(@as(u32, 5), probe.retains);
    try testing.expectEqual(@as(u32, 2), probe.releases);

    // Overlapping copy to itself keeps the reference count exact.
    try table.copy(0, 1, 2);
    try testing.expectEqual(@as(u32, 7), probe.retains);
    try testing.expectEqual(@as(u32, 4), probe.releases);

    // Clearing releases the remaining entries.
    try table.fill(0, 0, 3);
    try testing.expectEqual(@as(u32, 7), probe.retains);
    try testing.expectEqual(@as(u32, 7), probe.releases);

    // Deinit releases anything still stored.
    try table.set(1, handle);
    table.deinit();
    try testing.expectEqual(@as(u32, 8), probe.retains);
    try testing.expectEqual(@as(u32, 8), probe.releases);
}

test "table owned by a Core skips references to its own handles" {
    var probe: RefProbe = .{};
    var object: Funcref.Obj = .{ .instance = &probe, .func_index = 0, .ops = &test_ops };
    const handle = Funcref.owned(&object);

    var table: Table = try .init(testing.allocator, 1, 1);
    table.owner = @ptrCast(&probe);
    try table.set(0, handle);
    try table.set(0, 0);
    table.deinit();
    try testing.expectEqual(@as(u32, 0), probe.retains);
    try testing.expectEqual(@as(u32, 0), probe.releases);
}

test "copyFrom transfers handles between tables with correct references" {
    var probe: RefProbe = .{};
    var object: Funcref.Obj = .{ .instance = &probe, .func_index = 5, .ops = &test_ops };
    const handle = Funcref.owned(&object);

    var src: Table = try .init(testing.allocator, 2, 2);
    defer src.deinit();
    var dst: Table = try .init(testing.allocator, 2, 2);
    defer dst.deinit();

    try src.set(0, handle);
    try testing.expectEqual(@as(u32, 1), probe.retains);
    try dst.copyFrom(&src, 1, 0, 1);
    try testing.expectEqual(@as(u32, 2), probe.retains);
    try testing.expectEqual(handle, try dst.get(1));
}
