//! Compiled module: shares immutable module bytes and the decoded, validated,
//! and name-section views built over them with runtime instances.
//!
//! All slices in `raw`, `validated`, and `func_names` borrow `bytes`, which
//! lives in shared backing; the caller may free its input buffer after
//! `compile`, and may deinit the Module after spawn.

const std = @import("std");
const atomic = std.atomic;
const assert = std.debug.assert;
const Arena = std.heap.ArenaAllocator;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Decoder = @import("Decoder.zig");
const Name = @import("Name.zig");
const raw_mod = @import("RawModule.zig");
const ImportEntry = raw_mod.ImportEntry;
const RawModule = raw_mod.RawModule;
const Validated = @import("Validated.zig");
const ValidatedModule = Validated.ValidatedModule;
const Validator = @import("Validator.zig");
const values = @import("Value.zig");
const CompileOptions = values.CompileOptions;

pub const Module = @This();

pub const CompileError = Decoder.DecodeError || Validator.ValidateError || error{OutOfMemory};

const Shared = struct {
    gpa: Allocator,
    arena: Arena,
    refs: atomic.Value(u32),

    fn create(gpa: Allocator) error{OutOfMemory}!*Shared {
        const shared = try gpa.create(Shared);
        shared.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .refs = .init(1),
        };
        return shared;
    }

    fn retain(self: *Shared) void {
        const previous = self.refs.fetchAdd(1, .monotonic);
        assert(previous > 0);
    }

    fn release(self: *Shared) void {
        const previous = self.refs.fetchSub(1, .release);
        assert(previous > 0);
        if (previous != 1) return;
        _ = self.refs.load(.acquire);
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

shared: ?*Shared,
bytes: []const u8,
raw: RawModule,
validated: ValidatedModule,
func_names: []const ?[]const u8,

/// Copy `bytes` into the module arena, decode, validate, and parse function
/// names. On error the arena is released and the diagnostics pointer (if any)
/// is left as the decoder or validator set it.
pub fn compile(
    gpa: Allocator,
    bytes: []const u8,
    options: CompileOptions,
) CompileError!Module {
    if (bytes.len > std.math.maxInt(u32)) return error.SectionTooLarge;

    const shared = try Shared.create(gpa);
    errdefer shared.release();
    const arena_alloc = shared.arena.allocator();
    const owned = try arena_alloc.dupe(u8, bytes);

    var raw = try Decoder.decode(arena_alloc, owned, options.diagnostics);
    const validated = try Validator.validate(arena_alloc, &raw, options.diagnostics);

    const defined_count: u32 = @intCast(raw.func_type_indices.len);
    // Function names use the module function index space: imports first.
    if (raw.import_func_count > std.math.maxInt(u32) - defined_count) {
        return error.SectionTooLarge;
    }
    const func_count = raw.import_func_count + defined_count;
    const func_names = try Name.parse(arena_alloc, owned, func_count);

    return .{
        .shared = shared,
        .bytes = owned,
        .raw = raw,
        .validated = validated,
        .func_names = func_names,
    };
}

pub fn deinit(self: *Module) void {
    if (self.shared) |shared| shared.release();
    self.* = undefined;
}

/// Retains the immutable compiled backing for a runtime Core. Synthetic test
/// modules have no backing and borrow their test fixtures instead.
pub fn retain(self: *const Module) Module {
    if (self.shared) |shared| shared.retain();
    return self.*;
}

pub fn functionName(self: *const Module, func_index: u32) ?[]const u8 {
    const index: usize = func_index;
    if (index >= self.func_names.len) return null;
    return self.func_names[index];
}

pub fn imports(self: *const Module) []const ImportEntry {
    return self.raw.imports;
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

/// Minimal module exporting `answer() -> i32` returning 42, with a name
/// section naming function 0 `answer`.
fn buildAnswerModule(gpa: Allocator, list: *std.ArrayList(u8)) !void {
    try list.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");

    const type_payload = [_]u8{ 0x01, 0x60, 0x00, 0x01, 0x7F };
    try appendSection(gpa, list, 1, &type_payload);

    const func_payload = [_]u8{ 0x01, 0x00 };
    try appendSection(gpa, list, 3, &func_payload);

    var exports: std.ArrayList(u8) = .empty;
    defer exports.deinit(gpa);
    try appendLebU32(gpa, &exports, 1);
    try appendName(gpa, &exports, "answer");
    try exports.append(gpa, 0x00);
    try appendLebU32(gpa, &exports, 0);
    try appendSection(gpa, list, 7, exports.items);

    const code_payload = [_]u8{ 0x01, 0x04, 0x00, 0x41, 0x2A, 0x0B };
    try appendSection(gpa, list, 10, &code_payload);

    var name_body: std.ArrayList(u8) = .empty;
    defer name_body.deinit(gpa);
    try appendLebU32(gpa, &name_body, 1);
    try appendLebU32(gpa, &name_body, 0);
    try appendName(gpa, &name_body, "answer");
    var custom: std.ArrayList(u8) = .empty;
    defer custom.deinit(gpa);
    try appendName(gpa, &custom, "name");
    try custom.append(gpa, 1);
    try appendLebU32(gpa, &custom, @intCast(name_body.items.len));
    try custom.appendSlice(gpa, name_body.items);
    try appendSection(gpa, list, 0, custom.items);
}

test "compile exposes names and imports, and owns its bytes" {
    const gpa = testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try buildAnswerModule(gpa, &wire);

    var module: Module = try .compile(gpa, wire.items, .{});
    defer module.deinit();

    try testing.expectEqualStrings("answer", module.functionName(0).?);
    try testing.expectEqual(@as(?[]const u8, null), module.functionName(1));
    try testing.expectEqual(@as(usize, 0), module.imports().len);
    try testing.expectEqual(@as(usize, 1), module.raw.func_type_indices.len);
    try testing.expectEqual(@as(usize, 1), module.validated.funcs.len);

    // The input buffer may be freed or clobbered after compile.
    const input_copy = try gpa.dupe(u8, wire.items);
    defer gpa.free(input_copy);
    var second: Module = try .compile(gpa, input_copy, .{});
    @memset(input_copy, 0);
    defer second.deinit();
    try testing.expectEqualStrings("answer", second.functionName(0).?);
    try testing.expectEqual(@as(u8, 0x00), second.bytes[0]);
    try testing.expectEqual(@as(u8, 0x01), second.bytes[8]);
}

test "imports reports module, name, and descriptor" {
    const gpa = testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try wire.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");

    const type_payload = [_]u8{ 0x01, 0x60, 0x00, 0x00 };
    try appendSection(gpa, &wire, 1, &type_payload);

    var import_section: std.ArrayList(u8) = .empty;
    defer import_section.deinit(gpa);
    try appendLebU32(gpa, &import_section, 1);
    try appendName(gpa, &import_section, "env");
    try appendName(gpa, &import_section, "log");
    try import_section.append(gpa, 0x00); // func import
    try appendLebU32(gpa, &import_section, 0); // type index 0
    try appendSection(gpa, &wire, 2, import_section.items);

    var module: Module = try .compile(gpa, wire.items, .{});
    defer module.deinit();

    const entries = module.imports();
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("env", entries[0].module);
    try testing.expectEqualStrings("log", entries[0].name);
    try testing.expectEqual(@as(u32, 0), entries[0].desc.func);
    try testing.expectEqual(@as(?[]const u8, null), module.functionName(0));
    try testing.expectEqual(@as(usize, 0), module.validated.funcs.len);
}

test "compile reports decode errors and diagnostics without leaking" {
    const gpa = testing.allocator;
    var diag: values.Diagnostics = .empty;
    const bad = "\x00asx\x01\x00\x00\x00";
    try testing.expectError(
        error.BadMagic,
        Module.compile(gpa, bad, .{ .diagnostics = &diag }),
    );
    try testing.expect(diag.detail != null);
}

test "compile reports validation errors without leaking" {
    const gpa = testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try wire.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");

    // Export names function 0, but the module defines no functions.
    var exports: std.ArrayList(u8) = .empty;
    defer exports.deinit(gpa);
    try appendLebU32(gpa, &exports, 1);
    try appendName(gpa, &exports, "ghost");
    try exports.append(gpa, 0x00);
    try appendLebU32(gpa, &exports, 0);
    try appendSection(gpa, &wire, 7, exports.items);

    var diag: values.Diagnostics = .empty;
    try testing.expectError(
        error.UnknownFunc,
        Module.compile(gpa, wire.items, .{ .diagnostics = &diag }),
    );
    try testing.expect(diag.detail != null);
}
