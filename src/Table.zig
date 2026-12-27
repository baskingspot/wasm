//! Funcref table. Entries are encoded refs in the owning instance's function
//! index space: 0 is the null funcref, `func_index + 1` otherwise.
//!
//! A table belongs to one instance at a time because entries encode that
//! instance's function index space.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const FuncRef = @import("Value.zig").FuncRef;

pub const Table = @This();

pub const Error = error{TableOutOfBounds};

entries: []FuncRef,
max_elements: u32,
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
    const entries = try gpa.alloc(FuncRef, len);
    // Zero encodes the null funcref, so zero-initialization is valid.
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

pub fn get(self: *const Table, i: u32) Error!FuncRef {
    const range = self.checkedRange(i, 1) orelse return error.TableOutOfBounds;
    return self.entries[range.start];
}

pub fn set(self: *Table, i: u32, val: FuncRef) Error!void {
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

pub fn fill(self: *Table, start: u32, val: FuncRef, count: u32) Error!void {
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

test "init zeroes entries and get/set use encoded refs" {
    var table: Table = try .init(testing.allocator, 2, 3);
    defer table.deinit();

    try testing.expectEqual(@as(u32, 2), table.size());
    try testing.expectEqual(@as(FuncRef, 0), table.entries[0]);
    try testing.expectEqual(@as(FuncRef, 0), try table.get(0));

    // Function index 0 encodes to 1 so it stays distinct from null.
    try table.set(1, 1);
    try testing.expectEqual(@as(FuncRef, 1), table.entries[1]);
    try testing.expectEqual(@as(FuncRef, 1), try table.get(1));

    try table.set(1, 42);
    try testing.expectEqual(@as(FuncRef, 42), table.entries[1]);
    try table.set(1, 0);
    try testing.expectEqual(@as(FuncRef, 0), try table.get(1));

    try testing.expectError(error.TableOutOfBounds, table.get(2));
    try testing.expectError(error.TableOutOfBounds, table.set(2, 1));
    try testing.expectError(error.TableOutOfBounds, table.get(0xFFFF_FFFF));
}

test "fill and copy respect bounds and overlap" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    for (0..4) |i| table.entries[i] = @intCast(i + 1);

    try table.fill(1, 7, 2);
    try testing.expectEqualSlices(FuncRef, &.{ 1, 7, 7, 4 }, table.entries);
    try table.fill(0, 0, 4);
    try testing.expectEqualSlices(FuncRef, &.{ 0, 0, 0, 0 }, table.entries);

    for (0..4) |i| table.entries[i] = @intCast(i + 1);
    try table.copy(1, 0, 3);
    try testing.expectEqualSlices(FuncRef, &.{ 1, 1, 2, 3 }, table.entries);
    try table.copy(0, 1, 3);
    try testing.expectEqualSlices(FuncRef, &.{ 1, 2, 3, 3 }, table.entries);

    try testing.expectError(error.TableOutOfBounds, table.fill(3, 1, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectError(error.TableOutOfBounds, table.copy(3, 0, 2));
    try table.fill(4, 1, 0);
    try testing.expectEqualSlices(FuncRef, &.{ 1, 2, 3, 3 }, table.entries);
    try testing.expectError(error.TableOutOfBounds, table.fill(5, 1, 0));
    try testing.expectError(error.TableOutOfBounds, table.fill(0xFFFF_FFFF, 1, 2));
}

test "copy checks bounds before mutating" {
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    for (0..4) |i| table.entries[i] = @intCast(i + 1);

    try testing.expectError(error.TableOutOfBounds, table.copy(0, 3, 2));
    try testing.expectEqualSlices(FuncRef, &.{ 1, 2, 3, 4 }, table.entries);
}

test "grow returns old size, zeroes new entries, and caps at max" {
    var table: Table = try .init(testing.allocator, 2, 4);
    defer table.deinit();
    try table.set(0, 9);

    try testing.expectEqual(@as(i32, 2), table.grow(2));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(FuncRef, 0), table.entries[2]);
    try testing.expectEqual(@as(FuncRef, 0), table.entries[3]);
    try testing.expectEqual(@as(FuncRef, 9), try table.get(0));

    try testing.expectEqual(@as(i32, -1), table.grow(1));
    try testing.expectEqual(@as(u32, 4), table.size());
    try testing.expectEqual(@as(i32, 4), table.grow(0));

    var grown: Table = try .init(testing.allocator, 0, 2);
    defer grown.deinit();
    try testing.expectEqual(@as(i32, 0), grown.grow(2));
    try testing.expectEqualSlices(FuncRef, &.{ 0, 0 }, grown.entries);
}
