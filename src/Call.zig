//! Host call view handed to a `HostFn`: typed arguments, a fixed result
//! buffer, optional memory, host context, and the instance exit slot.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Funcref = @import("Funcref.zig");
const Memory = @import("Memory.zig").Memory;
const values = @import("Value.zig");
const FuncRef = values.FuncRef;
const FuncType = values.FuncType;
const max_results = values.max_results;
const Valtype = values.Valtype;
const Value = values.Value;

pub const Call = @This();

func_type: *const FuncType,
arg_values: []const Value,
result_values: [max_results]Value,
result_len: u8,
/// Bit i is set once `setResult(i, ...)` has been called.
written: u32,
mem: ?*Memory,
ctx: ?*anyopaque,
exit_slot: ?*?u32,

pub fn init(
    func_type: *const FuncType,
    args_slice: []const Value,
    mem: ?*Memory,
    ctx: ?*anyopaque,
    exit_slot: ?*?u32,
) Call {
    assert(func_type.params.len <= max_results);
    assert(func_type.results.len <= max_results);
    assert(args_slice.len == func_type.params.len);
    var call: Call = .{
        .func_type = func_type,
        .arg_values = args_slice,
        .result_values = undefined,
        .result_len = 0,
        .written = 0,
        .mem = mem,
        .ctx = ctx,
        .exit_slot = exit_slot,
    };
    // Seed result slots with type-correct defaults so a host that leaves a
    // slot unwritten can never expose an undefined Value tag.
    for (func_type.results, 0..) |valtype, i| {
        call.result_values[i] = switch (valtype) {
            .i32 => .{ .i32 = 0 },
            .i64 => .{ .i64 = 0 },
            .f32 => .{ .f32 = 0 },
            .f64 => .{ .f64 = 0 },
            .funcref => .{ .funcref = null },
        };
    }
    return call;
}

pub fn arg(self: *const Call, i: u32) Value {
    assert(i < self.paramCount());
    return self.arg_values[i];
}

pub fn args(self: *const Call) []const Value {
    return self.arg_values;
}

pub fn paramCount(self: *const Call) u32 {
    return @intCast(self.func_type.params.len);
}

pub fn paramType(self: *const Call, i: u32) Valtype {
    assert(i < self.paramCount());
    return self.func_type.params[i];
}

pub fn resultCount(self: *const Call) u32 {
    return @intCast(self.func_type.results.len);
}

pub fn resultType(self: *const Call, i: u32) Valtype {
    assert(i < self.resultCount());
    return self.func_type.results[i];
}

pub fn setResult(self: *Call, i: u32, value: Value) void {
    assert(i < self.resultCount());
    assert(value.valtype() == self.resultType(i));
    self.result_values[i] = value;
    self.written |= @as(u32, 1) << @intCast(i);
    self.result_len = @max(self.result_len, @as(u8, @intCast(i + 1)));
}

/// True once every declared result slot has been written via `setResult`.
pub fn complete(self: *const Call) bool {
    const count = self.resultCount();
    if (count == 0) return true;
    const mask: u32 = if (count >= 32)
        std.math.maxInt(u32)
    else
        (@as(u32, 1) << @intCast(count)) - 1;
    return (self.written & mask) == mask;
}

/// Returns the written prefix of the result buffer. Entries are seeded with
/// type-correct zero values in `init`, so any returned slice is always safe to
/// inspect; callers should check `complete()` before trusting all declared
/// results were provided.
pub fn results(self: *const Call) []const Value {
    return self.result_values[0..self.result_len];
}

pub fn memory(self: *const Call) ?*Memory {
    return self.mem;
}

pub fn context(self: *const Call, comptime T: type) *T {
    const raw = self.ctx orelse @panic("Call.context: no context bound");
    return @ptrCast(@alignCast(raw));
}

pub fn requestExit(self: *Call, code: u32) void {
    if (self.exit_slot) |slot| slot.* = code;
}

fn ignoreRef(_: *anyopaque, _: bool) void {}

test "args and results follow the function type" {
    const params = [_]Valtype{ .i32, .f64 };
    const result_types = [_]Valtype{ .i64, .funcref };
    const func_type: FuncType = .{ .params = &params, .results = &result_types };
    const arg_list = [_]Value{ .{ .i32 = -5 }, .{ .f64 = 1.5 } };

    var call: Call = .init(&func_type, &arg_list, null, null, null);
    try testing.expectEqual(@as(u32, 2), call.paramCount());
    try testing.expectEqual(Valtype.i32, call.paramType(0));
    try testing.expectEqual(Valtype.f64, call.paramType(1));
    try testing.expectEqual(@as(i32, -5), call.arg(0).i32);
    try testing.expectEqual(@as(f64, 1.5), call.arg(1).f64);
    try testing.expectEqual(@as(usize, 2), call.args().len);
    try testing.expectEqual(@as(i32, -5), call.args()[0].i32);

    try testing.expectEqual(@as(u32, 2), call.resultCount());
    try testing.expectEqual(Valtype.i64, call.resultType(0));
    try testing.expectEqual(Valtype.funcref, call.resultType(1));
    try testing.expectEqual(@as(u8, 0), call.result_len);

    // Writing a later slot raises `result_len`; writing an earlier slot leaves it.
    var owner: u8 = 0;
    const ops: Funcref.Ops = .{ .retain = &ignoreRef, .release = &ignoreRef };
    const object: Funcref.Obj = .{ .instance = &owner, .func_index = 3, .ops = &ops };
    call.setResult(1, .{ .funcref = &object });
    try testing.expectEqual(@as(u8, 2), call.result_len);
    call.setResult(0, .{ .i64 = -9 });
    try testing.expectEqual(@as(u8, 2), call.result_len);

    const out = call.results();
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqual(@as(i64, -9), out[0].i64);
    try testing.expectEqual(@as(?FuncRef, &object), out[1].funcref);

    // No result written yet: results() is empty rather than exposing slots.
    var fresh: Call = .init(&func_type, &arg_list, null, null, null);
    try testing.expectEqual(@as(usize, 0), fresh.results().len);
    try testing.expect(!fresh.complete());
    fresh.setResult(0, .{ .i64 = 5 });
    try testing.expectEqual(@as(usize, 1), fresh.results().len);
    try testing.expectEqual(@as(i64, 5), fresh.results()[0].i64);
    try testing.expect(!fresh.complete());

    // Writing a later slot without the earlier slot is still incomplete.
    var gap: Call = .init(&func_type, &arg_list, null, null, null);
    gap.setResult(1, .{ .funcref = null });
    try testing.expect(!gap.complete());
    try testing.expectEqual(@as(usize, 2), gap.results().len);
    try testing.expectEqual(@as(i64, 0), gap.results()[0].i64);
    gap.setResult(0, .{ .i64 = 1 });
    try testing.expect(gap.complete());
}

test "memory context and exit slot" {
    var storage: Memory = try .init(testing.allocator, 1, 2);
    defer storage.deinit();
    var host_state: u32 = 77;
    var exit_code: ?u32 = null;
    const params: [0]Valtype = .{};
    const result_types: [0]Valtype = .{};
    const func_type: FuncType = .{ .params = &params, .results = &result_types };

    var call: Call = .init(&func_type, &.{}, &storage, &host_state, &exit_code);
    try testing.expectEqual(&storage, call.memory().?);
    try testing.expectEqual(&host_state, call.context(u32));
    try testing.expectEqual(@as(?u32, null), exit_code);

    call.requestExit(42);
    try testing.expectEqual(@as(?u32, 42), exit_code);
    call.requestExit(0);
    try testing.expectEqual(@as(?u32, 0), exit_code);

    var no_slot: Call = .init(&func_type, &.{}, null, null, null);
    no_slot.requestExit(7);
    try testing.expectEqual(@as(?*Memory, null), no_slot.memory());
}
