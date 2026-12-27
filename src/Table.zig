//! Funcref table. Entries store encoded refs: 0 is null, index+1 is a function
//! index in the owning instance's function index space. `get`/`set`/`fill`
//! translate; `read`/`write`/`copy` move encoded slots.
//!
//! A table belongs to one instance at a time because entries encode that
//! instance's function index space.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const values = @import("Value.zig");
const FuncRef = values.FuncRef;

pub const Table = @This();

entries: []FuncRef,
max_elements: u32,
gpa: Allocator,

const Range = struct {
    start: usize,
    stop: usize,
};

pub fn init(
    gpa: Allocator,
    initial_elements: u32,
    max_elements: u32,
) error{ OutOfMemory, TableLimitExceeded }!Table {
    if (initial_elements > max_elements) return error.TableLimitExceeded;
    const len: usize = initial_elements;
    const entries = try gpa.alloc(FuncRef, len);
    // Zero encodes null, so zero-initialization is valid for every entry.
    @memset(entries, 0);
    return .{ .entries = entries, .max_elements = max_elements, .gpa = gpa };
}

pub fn deinit(self: *Table) void {
    self.gpa.free(self.entries);
    self.* = undefined;
}

pub fn size(self: *const Table) u32 {
    return @intCast(self.entries.len);
}

/// Exposes encoded slots directly; 0 is null.
pub fn read(self: *const Table, offset: u32, len: u32) error{TableOutOfBounds}![]const FuncRef {
    const range = self.checkedRange(offset, len) orelse return error.TableOutOfBounds;
    return self.entries[range.start..range.stop];
}

pub fn write(self: *Table, offset: u32, items: []const FuncRef) error{TableOutOfBounds}!void {
    const range = self.checkedRange(offset, items.len) orelse return error.TableOutOfBounds;
    @memcpy(self.entries[range.start..range.stop], items);
}

pub fn get(self: *const Table, index: u32) error{TableOutOfBounds}!?FuncRef {
    const range = self.checkedRange(index, 1) orelse return error.TableOutOfBounds;
    return decodeRef(self.entries[range.start]);
}

pub fn set(self: *Table, index: u32, ref: ?FuncRef) error{TableOutOfBounds}!void {
    const range = self.checkedRange(index, 1) orelse return error.TableOutOfBounds;
    self.entries[range.start] = encodeRef(ref);
}

/// Returns the previous element count, or -1 at the cap or on allocation
/// failure. Existing entries are preserved and new ones are set to `value`.
pub fn grow(self: *Table, delta: u32, value: ?FuncRef) i32 {
    const old_size = self.entries.len;
    const old_i32: i32 = std.math.cast(i32, old_size) orelse return -1;
    const new_size_u64: u64 = @as(u64, old_size) + delta;
    if (new_size_u64 > self.max_elements) return -1;

    const new_size: usize = @intCast(new_size_u64);
    const new_entries = self.gpa.realloc(self.entries, new_size) catch return -1;
    @memset(new_entries[old_size..], encodeRef(value));
    self.entries = new_entries;
    return old_i32;
}

pub fn fill(self: *Table, start: u32, len: u32, ref: ?FuncRef) error{TableOutOfBounds}!void {
    const range = self.checkedRange(start, len) orelse return error.TableOutOfBounds;
    @memset(self.entries[range.start..range.stop], encodeRef(ref));
}

/// Copies within this table; overlapping ranges behave like memmove.
pub fn copy(self: *Table, dst: u32, src: u32, len: u32) error{TableOutOfBounds}!void {
    const src_range = self.checkedRange(src, len) orelse return error.TableOutOfBounds;
    const dst_range = self.checkedRange(dst, len) orelse return error.TableOutOfBounds;
    @memmove(
        self.entries[dst_range.start..dst_range.stop],
        self.entries[src_range.start..src_range.stop],
    );
}

/// Encode a decoded funcref as a slot: null is 0, index+1 otherwise.
pub fn encodeRef(ref: ?FuncRef) FuncRef {
    return if (ref) |index| blk: {
        assert(index < std.math.maxInt(FuncRef));
        break :blk index + 1;
    } else 0;
}

/// Decode a slot back to a funcref: 0 is null, otherwise index = slot - 1.
pub fn decodeRef(slot: FuncRef) ?FuncRef {
    return if (slot == 0) null else slot - 1;
}

fn checkedRange(self: *const Table, offset: u32, len: u64) ?Range {
    const end = @as(u64, offset) + len;
    if (end > self.entries.len) return null;
    const start: usize = offset;
    return .{ .start = start, .stop = @intCast(end) };
}

test "init zeroes entries and get/set encode funcrefs" {
    var table: Table = try .init(testing.allocator, 2, 3);
    defer table.deinit();

    try testing.expectEqual(@as(u32, 2), table.size());
    try testing.expectEqual(@as(FuncRef, 0), table.entries[0]);
    try testing.expectEqual(@as(?FuncRef, null), try table.get(0));

    // Function index 0 encodes to 1 so it stays distinct from null.
    try table.set(1, 0);
    try testing.expectEqual(@as(FuncRef, 1), table.entries[1]);
    try testing.expectEqual(@as(?FuncRef, 0), try table.get(1));

    try table.set(1, 41);
    try testing.expectEqual(@as(FuncRef, 42), table.entries[1]);
    try testing.expectEqual(@as(?FuncRef, 41), try table.get(1));

    try table.set(1, null);
    try testing.expectEqual(@as(FuncRef, 0), table.entries[1]);

    try testing.expectError(error.TableOutOfBounds, table.get(2));
    try testing.expectError(error.TableOutOfBounds, table.set(2, 1));
}

test "init rejects initial size above max" {
    try testing.expectError(error.TableLimitExceeded, Table.init(testing.allocator, 5, 4));
}

test "read write fill and copy respect bounds and overlap" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    for (0..4) |i| table.entries[i] = @intCast(i + 1);

    try testing.expectEqualSlices(FuncRef, &.{ 1, 2 }, try table.read(0, 2));
    try table.write(1, &.{ 5, 6 });
    try testing.expectEqualSlices(FuncRef, &.{ 1, 5, 6, 4 }, table.entries);

    for (0..4) |i| table.entries[i] = @intCast(i + 1);
    try table.copy(1, 0, 3);
    try testing.expectEqualSlices(FuncRef, &.{ 1, 1, 2, 3 }, table.entries);
    try table.copy(0, 1, 3);
    try testing.expectEqualSlices(FuncRef, &.{ 1, 2, 3, 3 }, table.entries);

    try table.fill(1, 2, 7);
    try testing.expectEqualSlices(FuncRef, &.{ 1, 8, 8, 3 }, table.entries);
    try table.fill(0, 4, null);
    try testing.expectEqualSlices(FuncRef, &.{ 0, 0, 0, 0 }, table.entries);

    try testing.expectError(error.TableOutOfBounds, table.read(4, 1));
    try testing.expectError(error.TableOutOfBounds, table.write(3, &.{ 1, 2 }));
    try testing.expectError(error.TableOutOfBounds, table.fill(3, 2, null));
    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(3, 0, 2));
}

test "grow returns old size, initializes entries, and caps at max" {
    var table: Table = try .init(testing.allocator, 2, 4);
    defer table.deinit();
    try table.set(0, 9);

    try testing.expectEqual(@as(i32, 2), table.grow(2, 5));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(FuncRef, 6), table.entries[2]);
    try testing.expectEqual(@as(FuncRef, 6), table.entries[3]);
    try testing.expectEqual(@as(?FuncRef, 9), try table.get(0));

    try testing.expectEqual(@as(i32, -1), table.grow(1, null));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(i32, 4), table.grow(0, null));

    var grown: Table = try .init(testing.allocator, 0, 2);
    defer grown.deinit();
    try testing.expectEqual(@as(i32, 0), grown.grow(2, null));
    try testing.expectEqualSlices(FuncRef, &.{ 0, 0 }, grown.entries);
}
