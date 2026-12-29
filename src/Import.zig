//! Host import bindings and spawn options.

const std = @import("std");
const testing = std.testing;

const Call = @import("Call.zig").Call;
const Global = @import("Global.zig").Global;
const Memory = @import("Memory.zig").Memory;
const Table = @import("Table.zig").Table;
const Trap = @import("trap.zig").Trap;
const values = @import("Value.zig");
const Diagnostics = values.Diagnostics;
const Limits = values.Limits;

pub const HostFn = *const fn (call: *Call) Trap!void;

pub const Imports = []const Import;

/// Binding for a wasm function exported by another live instance. `target`
/// points at that instance's stable `Instance.Core`; the importer resolves the
/// function when linking and calls it by pushing frames on the shared stack,
/// so cross-instance calls never re-enter `Instance.callFunc`.
pub const WasmFunc = struct {
    target: *anyopaque,
    func_index: u32,
};

pub const Import = @This();

module: []const u8,
name: []const u8,
func: ?HostFn = null,
context: ?*anyopaque = null,
wasm_func: ?WasmFunc = null,
global: ?*Global = null,
memory: ?*Memory = null,
table: ?*Table = null,

// ast-grep-ignore: public-struct-field-default -- options: spawn knobs keep their defaults.
pub const SpawnOptions = struct {
    limits: Limits = .{},
    imports: Imports = &.{},
    diagnostics: ?*Diagnostics = null,
};

/// Number of binding fields set; exactly one must be non-null for a valid
/// import. `context` is auxiliary and not counted.
pub fn bindingCount(self: Import) u8 {
    var count: u8 = 0;
    if (self.func != null) count += 1;
    if (self.wasm_func != null) count += 1;
    if (self.global != null) count += 1;
    if (self.memory != null) count += 1;
    if (self.table != null) count += 1;
    return count;
}

test "spawn options default limits and empty imports" {
    const options: SpawnOptions = .{};
    try testing.expectEqual(@as(u64, 10_000_000), options.limits.fuel);
    try testing.expectEqual(@as(u32, 256), options.limits.max_pages);
    try testing.expectEqual(@as(usize, 0), options.imports.len);
    try testing.expectEqual(@as(?*Diagnostics, null), options.diagnostics);
}

test "import binding count reflects non-null bindings" {
    const empty: Import = .{ .module = "env", .name = "missing" };
    try testing.expectEqual(@as(u8, 0), empty.bindingCount());

    const func_import: Import = .{ .module = "env", .name = "log", .func = &hostLog };
    try testing.expectEqual(@as(u8, 1), func_import.bindingCount());
    try testing.expect(func_import.func != null);
    try testing.expectEqualStrings("env", func_import.module);
    try testing.expectEqualStrings("log", func_import.name);

    var global: Global = .init(.i32, .mutable, .{ .i32 = 0 });
    const global_import: Import = .{ .module = "env", .name = "g", .global = &global };
    try testing.expectEqual(@as(u8, 1), global_import.bindingCount());

    var memory: Memory = try .init(testing.allocator, 0, 1);
    defer memory.deinit();
    const memory_import: Import = .{ .module = "env", .name = "mem", .memory = &memory };
    try testing.expectEqual(@as(u8, 1), memory_import.bindingCount());

    var table: Table = try .init(testing.allocator, 0, 1);
    defer table.deinit();
    const table_import: Import = .{ .module = "env", .name = "tbl", .table = &table };
    try testing.expectEqual(@as(u8, 1), table_import.bindingCount());

    const wasm_import: Import = .{
        .module = "env",
        .name = "wasm",
        .wasm_func = .{ .target = &memory, .func_index = 3 },
    };
    try testing.expectEqual(@as(u8, 1), wasm_import.bindingCount());
    try testing.expectEqual(@as(u32, 3), wasm_import.wasm_func.?.func_index);
    try testing.expectEqual(@as(*anyopaque, &memory), wasm_import.wasm_func.?.target);

    const both: Import = .{
        .module = "env",
        .name = "dup",
        .func = &hostLog,
        .memory = &memory,
    };
    try testing.expectEqual(@as(u8, 2), both.bindingCount());

    const func_and_wasm: Import = .{
        .module = "env",
        .name = "dup",
        .func = &hostLog,
        .wasm_func = .{ .target = &memory, .func_index = 0 },
    };
    try testing.expectEqual(@as(u8, 2), func_and_wasm.bindingCount());
}

fn hostLog(call: *Call) Trap!void {
    _ = call;
}
