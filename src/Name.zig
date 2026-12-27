// ziglint-ignore: Z040
//! Custom `name` section parser for function names.
//!
//! This runs after decode and validate and never reports a format error: a
//! malformed custom section or subsection is ignored, so the name section
//! cannot make a module fail to compile.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const stdx = @import("stdx");

const header_size = 8;
const custom_section_id = 0;
const function_names_subsection_id = 1;

/// Allocate one name slot per module function (imports first) and fill it from
/// every well-formed `name` custom section. Slices borrow `bytes`; only
/// allocation can fail.
pub fn parse(
    gpa: Allocator,
    bytes: []const u8,
    func_count: u32,
) error{OutOfMemory}![]const ?[]const u8 {
    const names = try gpa.alloc(?[]const u8, func_count);
    @memset(names, null);
    if (bytes.len < header_size) return names;
    if (!mem.eql(u8, bytes[0..4], "\x00asm")) return names;

    var cursor: usize = header_size;
    while (cursor < bytes.len) {
        const section_id = bytes[cursor];
        cursor += 1;
        const size = readLebU32(bytes, &cursor) orelse break;
        const remaining = bytes.len - cursor;
        if (size > remaining) break;
        const payload = bytes[cursor .. cursor + size];
        cursor += size;
        if (section_id == custom_section_id) parseCustomSection(payload, names);
    }
    return names;
}

fn parseCustomSection(payload: []const u8, names: []?[]const u8) void {
    var cursor: usize = 0;
    const name_len = readLebU32(payload, &cursor) orelse return;
    if (name_len > payload.len - cursor) return;
    const section_name = payload[cursor .. cursor + name_len];
    cursor += name_len;
    if (!mem.eql(u8, section_name, "name")) return;

    while (cursor < payload.len) {
        const sub_id = payload[cursor];
        cursor += 1;
        const size = readLebU32(payload, &cursor) orelse return;
        if (size > payload.len - cursor) return;
        const sub_payload = payload[cursor .. cursor + size];
        cursor += size;
        // Module name (0), local names (2), and any other subsection are
        // skipped; only the function-name subsection is used.
        if (sub_id == function_names_subsection_id) parseFunctionNames(sub_payload, names);
    }
}

fn parseFunctionNames(payload: []const u8, names: []?[]const u8) void {
    var cursor: usize = 0;
    const count = readLebU32(payload, &cursor) orelse return;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const func_index = readLebU32(payload, &cursor) orelse return;
        const name_len = readLebU32(payload, &cursor) orelse return;
        if (name_len > payload.len - cursor) return;
        const name = payload[cursor .. cursor + name_len];
        cursor += name_len;
        if (func_index >= names.len) continue;
        // First well-formed name for an index wins; later duplicates and
        // invalid UTF-8 names are dropped.
        if (names[func_index] != null) continue;
        if (stdx.utf8.validUpTo(name) != name.len) continue;
        names[func_index] = name;
    }
}

/// Unsigned LEB128 limited to the 5-byte u32 encoding; null when truncated,
/// overlong, or with a high bit set in the fifth byte. Custom rather than
/// `stdx.wire.Reader.readLeb128`, which accepts zero-padded tails past the
/// width of `u32` that the Wasm binary format rejects.
fn readLebU32(bytes: []const u8, cursor: *usize) ?u32 {
    var result: u32 = 0;
    var byte_index: u5 = 0;
    while (byte_index < 5) : (byte_index += 1) {
        if (cursor.* >= bytes.len) return null;
        const byte = bytes[cursor.*];
        cursor.* += 1;
        if (byte_index == 4 and byte > 0x0F) return null;
        const shift: u5 = @intCast(byte_index * 7);
        result |= @as(u32, byte & 0x7F) << shift;
        if (byte & 0x80 == 0) return result;
    }
    return null;
}

fn appendLebU32(gpa: Allocator, list: *std.ArrayList(u8), value: u32) !void {
    var remaining = value;
    while (remaining >= 0x80) : (remaining >>= 7) {
        try list.append(gpa, @as(u8, @truncate(remaining)) | 0x80);
    }
    try list.append(gpa, @truncate(remaining));
}

fn appendSection(gpa: Allocator, list: *std.ArrayList(u8), id: u8, payload: []const u8) !void {
    try list.append(gpa, id);
    try appendLebU32(gpa, list, @intCast(payload.len));
    try list.appendSlice(gpa, payload);
}

fn appendName(gpa: Allocator, list: *std.ArrayList(u8), name: []const u8) !void {
    try appendLebU32(gpa, list, @intCast(name.len));
    try list.appendSlice(gpa, name);
}

test "function names are assigned by index" {
    const gpa = testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    // Module name subsection (id 0) is skipped.
    var module_name: std.ArrayList(u8) = .empty;
    defer module_name.deinit(gpa);
    try appendName(gpa, &module_name, "demo");
    try body.append(gpa, 0);
    try appendLebU32(gpa, &body, @intCast(module_name.items.len));
    try body.appendSlice(gpa, module_name.items);

    // Function names subsection (id 1): three entries, out of index order.
    var func_names: std.ArrayList(u8) = .empty;
    defer func_names.deinit(gpa);
    try appendLebU32(gpa, &func_names, 3);
    try appendLebU32(gpa, &func_names, 2);
    try appendName(gpa, &func_names, "gamma");
    try appendLebU32(gpa, &func_names, 0);
    try appendName(gpa, &func_names, "alpha");
    try appendLebU32(gpa, &func_names, 1);
    try appendName(gpa, &func_names, "beta");
    try body.append(gpa, 1);
    try appendLebU32(gpa, &body, @intCast(func_names.items.len));
    try body.appendSlice(gpa, func_names.items);

    var module: std.ArrayList(u8) = .empty;
    defer module.deinit(gpa);
    try module.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");
    // Custom section not named "name" is ignored even with a matching
    // subsection payload.
    var decoy: std.ArrayList(u8) = .empty;
    defer decoy.deinit(gpa);
    try appendName(gpa, &decoy, "other");
    try decoy.appendSlice(gpa, func_names.items);
    try appendSection(gpa, &module, 0, decoy.items);

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try appendName(gpa, &payload, "name");
    try payload.appendSlice(gpa, body.items);
    try appendSection(gpa, &module, 0, payload.items);

    const names = try parse(gpa, module.items, 3);
    defer gpa.free(names);
    try testing.expectEqualStrings("alpha", names[0].?);
    try testing.expectEqualStrings("beta", names[1].?);
    try testing.expectEqualStrings("gamma", names[2].?);
}

test "duplicate, out-of-range, and invalid entries are ignored" {
    const gpa = testing.allocator;
    var func_names: std.ArrayList(u8) = .empty;
    defer func_names.deinit(gpa);
    try appendLebU32(gpa, &func_names, 4);
    try appendLebU32(gpa, &func_names, 0);
    try appendName(gpa, &func_names, "first");
    try appendLebU32(gpa, &func_names, 0);
    try appendName(gpa, &func_names, "duplicate");
    try appendLebU32(gpa, &func_names, 9);
    try appendName(gpa, &func_names, "out-of-range");
    try appendLebU32(gpa, &func_names, 1);
    try appendName(gpa, &func_names, "ok\xFFtail");

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try appendName(gpa, &payload, "name");
    try payload.append(gpa, 1);
    try appendLebU32(gpa, &payload, @intCast(func_names.items.len));
    try payload.appendSlice(gpa, func_names.items);
    // Unknown subsection id 5 carries bytes that must not be parsed as names.
    try payload.appendSlice(gpa, &.{ 5, 3, 1, 0, 0 });

    var module: std.ArrayList(u8) = .empty;
    defer module.deinit(gpa);
    try module.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");
    try appendSection(gpa, &module, 0, payload.items);

    const names = try parse(gpa, module.items, 2);
    defer gpa.free(names);
    try testing.expectEqualStrings("first", names[0].?);
    try testing.expectEqual(@as(?[]const u8, null), names[1]);
}

test "malformed sections and subsections are never fatal" {
    const gpa = testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try appendName(gpa, &payload, "name");
    // Function names subsection with one good entry, then a truncated one.
    var func_names: std.ArrayList(u8) = .empty;
    defer func_names.deinit(gpa);
    try appendLebU32(gpa, &func_names, 2);
    try appendLebU32(gpa, &func_names, 0);
    try appendName(gpa, &func_names, "kept");
    try appendLebU32(gpa, &func_names, 1);
    try appendLebU32(gpa, &func_names, 40); // runs past subsection end
    try payload.append(gpa, 1);
    try appendLebU32(gpa, &payload, @intCast(func_names.items.len));
    try payload.appendSlice(gpa, func_names.items);
    // Subsection whose declared size runs past the section end.
    try payload.append(gpa, 1);
    try appendLebU32(gpa, &payload, 99);

    var module: std.ArrayList(u8) = .empty;
    defer module.deinit(gpa);
    try module.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");
    try appendSection(gpa, &module, 0, payload.items);
    // Truncated trailing section header and payload.
    try module.appendSlice(gpa, &.{ 0, 0x80, 0x80, 0x80, 0x80, 0x80 });

    const names = try parse(gpa, module.items, 2);
    defer gpa.free(names);
    try testing.expectEqualStrings("kept", names[0].?);
    try testing.expectEqual(@as(?[]const u8, null), names[1]);
}

test "no name section and empty function space" {
    const gpa = testing.allocator;
    const empty = try parse(gpa, "", 0);
    defer gpa.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);

    const header = "\x00asm\x01\x00\x00\x00";
    const names = try parse(gpa, header, 2);
    defer gpa.free(names);
    try testing.expectEqual(@as(?[]const u8, null), names[0]);
    try testing.expectEqual(@as(?[]const u8, null), names[1]);
}

test "leb decoder rejects overlong fifth byte" {
    var cursor: usize = 0;
    const overlong = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x10 };
    try testing.expectEqual(@as(?u32, null), readLebU32(&overlong, &cursor));
    cursor = 0;
    const max = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F };
    try testing.expectEqual(@as(?u32, 0xFFFF_FFFF), readLebU32(&max, &cursor));
}
