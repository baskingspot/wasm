//! Funcref table of opaque 64-bit handles. Entry 0 is the null funcref;
//! non-zero entries are `Funcref.Handle` values owned by the instance whose
//! function was stored.
//!
//! A table can be shared between instances through imports: entries carry the
//! owning instance inside owned handles, so any instance can `call_indirect`
//! through them correctly. Embedders see only opaque handles: `get`, `set`,
//! `fill`, and `grow` take and return `u64` handles, and table entries are not
//! interchangeable with `Value.funcref` indices.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const Table = @This();

pub const Error = error{TableOutOfBounds};

/// Owner-scoped object kept alive until the table is deinited. Used by a
/// failed instantiation whose owned funcref handles escaped into a shared
/// table: the zombie instance and its compiled module live here, and `deinit`
/// invokes `destroy(context)` so the table's lifetime controls theirs.
pub const Retained = struct {
    context: *anyopaque,
    destroy: *const fn (context: *anyopaque) void,
};

entries: []u64,
max_elements: u32,
retained: std.ArrayList(Retained) = .empty,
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
        .retained = .empty,
        .gpa = gpa,
    };
}

pub fn deinit(self: *Table) void {
    for (self.retained.items) |item| item.destroy(item.context);
    self.retained.deinit(self.gpa);
    self.gpa.free(self.entries);
    self.* = undefined;
}

/// Attaches an owner object to this table; `destroy` runs when the table is
/// deinited. Used for instances retained after a failed spawn.
pub fn retain(
    self: *Table,
    context: *anyopaque,
    destroy: *const fn (context: *anyopaque) void,
) error{OutOfMemory}!void {
    try self.retained.append(self.gpa, .{ .context = context, .destroy = destroy });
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
    self.entries[range.start] = val;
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
    @memset(self.entries[range.start..range.stop], val);
}

/// Copies within this table; overlapping ranges behave like memmove. Both
/// ranges are checked before any entry is written.
pub fn copy(self: *Table, dst: u32, src: u32, count: u32) Error!void {
    const src_range = self.checkedRange(src, count) orelse return error.TableOutOfBounds;
    const dst_range = self.checkedRange(dst, count) orelse return error.TableOutOfBounds;
    const source = self.entries[src_range.start..src_range.stop];
    const dest = self.entries[dst_range.start..dst_range.stop];
    @memmove(dest, source);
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

    // Any non-zero handle is stored verbatim; 0 stays the null funcref.
    try table.set(1, 0x1001);
    try testing.expectEqual(@as(u64, 0x1001), table.entries[1]);
    try testing.expectEqual(@as(u64, 0x1001), try table.get(1));

    try table.set(1, 0xDEAD_BEEF_0000_0002);
    try testing.expectEqual(@as(u64, 0xDEAD_BEEF_0000_0002), table.entries[1]);
    try table.set(1, 0);
    try testing.expectEqual(@as(u64, 0), try table.get(1));

    try testing.expectError(error.TableOutOfBounds, table.get(2));
    try testing.expectError(error.TableOutOfBounds, table.set(2, 1));
    try testing.expectError(error.TableOutOfBounds, table.get(0xFFFF_FFFF));
}

test "fill and copy respect bounds and overlap" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    for (0..4) |i| table.entries[i] = @intCast(i + 1);

    try table.fill(1, 7, 2);
    try testing.expectEqualSlices(u64, &.{ 1, 7, 7, 4 }, table.entries);
    try table.fill(0, 0, 4);
    try testing.expectEqualSlices(u64, &.{ 0, 0, 0, 0 }, table.entries);

    for (0..4) |i| table.entries[i] = @intCast(i + 1);
    try table.copy(1, 0, 3);
    try testing.expectEqualSlices(u64, &.{ 1, 1, 2, 3 }, table.entries);
    try table.copy(0, 1, 3);
    try testing.expectEqualSlices(u64, &.{ 1, 2, 3, 3 }, table.entries);

    try testing.expectError(error.TableOutOfBounds, table.fill(3, 1, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(3, 0, 2));
    try table.fill(4, 1, 0);
    try testing.expectEqualSlices(u64, &.{ 1, 2, 3, 3 }, table.entries);
    try testing.expectError(error.TableOutOfBounds, table.fill(5, 1, 0));
    try testing.expectError(error.TableOutOfBounds, table.fill(0xFFFF_FFFF, 1, 2));
}

test "copy checks bounds before mutating" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    for (0..4) |i| table.entries[i] = @intCast(i + 1);

    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4 }, table.entries);
}

test "grow returns old size, zeroes new entries, and caps at max" {
    var table: Table = try .init(testing.allocator, 2, 4);
    defer table.deinit();
    try table.set(0, 9);

    try testing.expectEqual(@as(i32, 2), table.grow(2));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(u64, 0), table.entries[2]);
    try testing.expectEqual(@as(u64, 0), table.entries[3]);
    try testing.expectEqual(@as(u64, 9), try table.get(0));

    try testing.expectEqual(@as(i32, -1), table.grow(1));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(i32, 4), table.grow(0));

    var grown: Table = try .init(testing.allocator, 0, 2);
    defer grown.deinit();
    try testing.expectEqual(@as(i32, 0), grown.grow(2));
    try testing.expectEqualSlices(u64, &.{ 0, 0 }, grown.entries);
}

const RetainProbe = struct {
    calls: u32 = 0,
};

fn destroyProbe(context: *anyopaque) void {
    const probe: *RetainProbe = @ptrCast(@alignCast(context));
    probe.calls += 1;
}

test "retained owners are destroyed on deinit" {
    var probe: RetainProbe = .{};
    var first: Table = try .init(testing.allocator, 1, 1);
    try first.retain(&probe, &destroyProbe);
    try first.retain(&probe, &destroyProbe);
    try testing.expectEqual(@as(u32, 0), probe.calls);
    first.deinit();
    try testing.expectEqual(@as(u32, 2), probe.calls);

    var second: Table = try .init(testing.allocator, 0, 0);
    try second.retain(&probe, &destroyProbe);
    second.deinit();
    try testing.expectEqual(@as(u32, 3), probe.calls);
}
