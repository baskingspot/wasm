//! Host import bindings and spawn options.

const std = @import("std");
const testing = std.testing;

const Call = @import("Call.zig");
const Global = @import("Global.zig");
const Memory = @import("Memory.zig");
const Table = @import("Table.zig");
const Trap = @import("Trap.zig").Trap;
const Value = @import("Value.zig");
const Diagnostics = Value.Diagnostics;
const Limits = Value.Limits;

pub const Import = @This();

pub const HostFn = *const fn (call: *Call) Trap!void;

pub const Imports = []const Import;

module: []const u8,
name: []const u8,
func: ?HostFn = null,
context: ?*anyopaque = null,
global: ?*Global = null,
memory: ?*Memory = null,
table: ?*Table = null,

pub const SpawnOptions = struct {
    limits: Limits = .{},
    imports: Imports = &.{},
    diagnostics: ?*Diagnostics = null,
};

test "spawn options default limits and empty imports" {
    const options: SpawnOptions = .{};
    try testing.expectEqual(@as(u64, 10_000_000), options.limits.fuel);
    try testing.expectEqual(@as(u32, 256), options.limits.max_pages);
    try testing.expectEqual(@as(usize, 0), options.imports.len);
    try testing.expectEqual(@as(?*Diagnostics, null), options.diagnostics);
}

test "import keeps one binding per field" {
    const entry: Import = .{
        .module = "env",
        .name = "log",
        .func = &hostLog,
    };
    try testing.expectEqualStrings("env", entry.module);
    try testing.expectEqualStrings("log", entry.name);
    try testing.expect(entry.func != null);
    try testing.expect(entry.context == null);
    try testing.expect(entry.global == null);
    try testing.expect(entry.memory == null);
    try testing.expect(entry.table == null);
}

fn hostLog(call: *Call) Trap!void {
    _ = call;
}
