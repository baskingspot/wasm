//! Linear memory: host-visible bytes in 64 KiB pages with capped growth.
//!
//! Slices returned by `read` and `write` are invalidated by a later `grow`.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const Memory = @This();

pub const Error = error{MemoryOutOfBounds};
pub const page_size: u32 = 64 * 1024;

bytes: []u8,
pages: u32,
/// Operational growth cap after applying the creating instance's Limits.
max_pages: u32,
/// Declared maximum used for import type matching, or null when unbounded.
declared_max: ?u32,
/// Creating Core for instance-defined memories; null for host-created
/// memories and preserved as-is when imported.
owner: ?*anyopaque = null,
gpa: Allocator,

const Range = struct {
    start: usize,
    stop: usize,
};

/// Allocates zeroed bytes for `pages` pages. Requires `pages <= max_pages`;
/// growth stops at `max_pages`.
pub fn init(gpa: Allocator, pages: u32, max_pages: u32) error{OutOfMemory}!Memory {
    assert(pages <= max_pages);
    const byte_len = math.cast(usize, @as(u64, pages) * page_size) orelse
        return error.OutOfMemory;
    const bytes = try gpa.alloc(u8, byte_len);
    // Guest memory starts zeroed; the buffer never holds secrets.
    @memset(bytes, 0);
    return .{
        .bytes = bytes,
        .pages = pages,
        .max_pages = max_pages,
        .declared_max = max_pages,
        .owner = null,
        .gpa = gpa,
    };
}

pub fn deinit(self: *Memory) void {
    self.gpa.free(self.bytes);
    self.* = undefined;
}

pub fn sizePages(self: *const Memory) u32 {
    return self.pages;
}

pub fn read(self: *const Memory, offset: u32, len: u32) Error![]const u8 {
    const range = self.checkedRange(offset, len) orelse return error.MemoryOutOfBounds;
    return self.bytes[range.start..range.stop];
}

pub fn write(self: *Memory, offset: u32, data: []const u8) Error!void {
    const range = self.checkedRange(offset, data.len) orelse return error.MemoryOutOfBounds;
    @memcpy(self.bytes[range.start..range.stop], data);
}

/// Returns the previous page count, or -1 at the cap or on allocation
/// failure. Existing bytes are preserved and new pages are zeroed.
pub fn grow(self: *Memory, delta: u32) i32 {
    const old_pages = self.pages;
    const old_i32: i32 = math.cast(i32, old_pages) orelse return -1;
    const new_pages: u64 = @as(u64, old_pages) + delta;
    if (new_pages > self.max_pages) return -1;
    if (delta == 0) return old_i32;

    const new_len = math.cast(usize, new_pages * @as(u64, page_size)) orelse return -1;
    const old_len = self.bytes.len;
    const new_bytes = self.gpa.realloc(self.bytes, new_len) catch return -1;
    // New pages are zero; guest memory never holds secrets.
    @memset(new_bytes[old_len..], 0);
    self.bytes = new_bytes;
    self.pages = @intCast(new_pages);
    return old_i32;
}

fn checkedRange(self: *const Memory, offset: u32, len: u64) ?Range {
    const end: u64 = @as(u64, offset) + len;
    if (end > self.bytes.len) return null;
    return .{ .start = @intCast(offset), .stop = @intCast(end) };
}

test "init zeroes pages and reports size" {
    var memory: Memory = try .init(testing.allocator, 1, 2);
    defer memory.deinit();

    try testing.expectEqual(@as(u32, 1), memory.sizePages());
    try testing.expectEqual(@as(usize, page_size), memory.bytes.len);
    const page = try memory.read(0, page_size);
    try testing.expectEqual(@as(u8, 0), page[0]);
    try testing.expectEqual(@as(u8, 0), page[page_size - 1]);
}

test "zero pages init is growable" {
    var memory: Memory = try .init(testing.allocator, 0, 2);
    defer memory.deinit();

    try testing.expectEqual(@as(u32, 0), memory.sizePages());
    try testing.expectEqual(@as(usize, 0), memory.bytes.len);
    try testing.expectEqual(@as(i32, 0), memory.grow(0));

    try testing.expectEqual(@as(i32, 0), memory.grow(2));
    try testing.expectEqual(@as(u32, 2), memory.sizePages());
    try testing.expectEqual(@as(u8, 0), (try memory.read(0, page_size))[0]);
    try testing.expectEqual(@as(i32, -1), memory.grow(1));
}

test "read and write bounds" {
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();

    try memory.write(10, "hello");
    try testing.expectEqualStrings("hello", try memory.read(10, 5));
    try testing.expectEqual(@as(usize, 0), (try memory.read(page_size, 0)).len);

    try testing.expectError(error.MemoryOutOfBounds, memory.read(page_size - 2, 4));
    try testing.expectError(error.MemoryOutOfBounds, memory.read(0xFFFF_FFF0, 0x20));
    try testing.expectError(error.MemoryOutOfBounds, memory.write(page_size - 2, "abc"));
    try testing.expectError(error.MemoryOutOfBounds, memory.read(page_size + 1, 0));

    // A failed write leaves memory untouched.
    try testing.expectEqual(@as(u8, 0), (try memory.read(page_size - 2, 1))[0]);
    try testing.expectEqual(@as(u8, 0), (try memory.read(page_size - 1, 1))[0]);
}

test "grow returns old pages, zeroes new pages, and caps at max" {
    var memory: Memory = try .init(testing.allocator, 2, 3);
    defer memory.deinit();

    try memory.write(0, &.{ 0xAA, 0xBB });
    try testing.expectEqual(@as(i32, 2), memory.grow(1));
    try testing.expectEqual(@as(u32, 3), memory.sizePages());

    const fresh = try memory.read(2 * page_size, page_size);
    for (fresh) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB }, try memory.read(0, 2));

    try testing.expectEqual(@as(i32, -1), memory.grow(1));
    try testing.expectEqual(@as(u32, 3), memory.sizePages());
    try testing.expectEqual(@as(i32, 3), memory.grow(0));
    try testing.expectEqual(@as(u32, 3), memory.sizePages());
    try testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB }, try memory.read(0, 2));
}
