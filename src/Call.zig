//! Host call view handed to a `HostFn`. Arguments and results travel as
//! instance stack slots; `Call` converts them using the import's `FuncType`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const Memory = @import("Memory.zig");
const values = @import("Value.zig");
const max_results = values.max_results;
const Valtype = values.Valtype;
const Value = values.Value;

pub const Call = @This();

params: []const Valtype,
results: []const Valtype,
arg_slots: []const u64,
result_slots: []u64,
arg_buf: [max_results]Value = undefined,
memory_ptr: ?*Memory = null,
context_ptr: ?*anyopaque = null,
exit_code: ?u32 = null,

/// Builds a call view and decodes `arg_slots` into `arg_buf` so `args()`
/// returns a contiguous slice. `arg` and `setResult` also work on a literal.
pub fn init(
    params: []const Valtype,
    results: []const Valtype,
    arg_slots: []const u64,
    result_slots: []u64,
    memory_ptr: ?*Memory,
    context_ptr: ?*anyopaque,
) Call {
    assert(params.len <= max_results);
    assert(results.len <= max_results);
    assert(arg_slots.len == params.len);
    assert(result_slots.len == results.len);

    var call: Call = .{
        .params = params,
        .results = results,
        .arg_slots = arg_slots,
        .result_slots = result_slots,
        .memory_ptr = memory_ptr,
        .context_ptr = context_ptr,
    };
    for (0..params.len) |i| {
        call.arg_buf[i] = call.arg(@intCast(i));
    }
    return call;
}

pub fn arg(self: *const Call, i: u32) Value {
    assert(i < self.params.len);
    return self.params[i].decode(self.arg_slots[i]);
}

pub fn args(self: *const Call) []const Value {
    return self.arg_buf[0..self.params.len];
}

pub fn paramCount(self: *const Call) u32 {
    return @intCast(self.params.len);
}

pub fn paramType(self: *const Call, i: u32) Valtype {
    assert(i < self.params.len);
    return self.params[i];
}

pub fn resultCount(self: *const Call) u32 {
    return @intCast(self.results.len);
}

pub fn resultType(self: *const Call, i: u32) Valtype {
    assert(i < self.results.len);
    return self.results[i];
}

/// Writes the encoded result straight to the interpreter's stack slot.
pub fn setResult(self: *Call, i: u32, value: Value) void {
    assert(i < self.results.len);
    assert(value.valtype() == self.results[i]);
    self.result_slots[i] = value.encode();
}

pub fn memory(self: *const Call) ?*Memory {
    return self.memory_ptr;
}

pub fn context(self: *const Call, comptime T: type) *T {
    const raw = self.context_ptr orelse @panic("Call.context: no context bound");
    const typed: *T = @ptrCast(@alignCast(raw));
    return typed;
}

pub fn requestExit(self: *Call, code: u32) void {
    self.exit_code = code;
}

test "arg conversion follows the import signature" {
    const params = [_]Valtype{ .i32, .i64, .f32, .f64, .funcref };
    const results = [_]Valtype{ .i32, .funcref };
    const arg_slots = [_]u64{
        (Value{ .i32 = -5 }).encode(),
        (Value{ .i64 = -9_000_000_000 }).encode(),
        (Value{ .f32 = 1.5 }).encode(),
        (Value{ .f64 = -2.25 }).encode(),
        0, // null funcref
    };
    var result_slots = [_]u64{ 0, 0 };

    var call: Call = .init(&params, &results, &arg_slots, &result_slots, null, null);

    try testing.expectEqual(@as(u32, 5), call.paramCount());
    try testing.expectEqual(Valtype.i32, call.paramType(0));
    try testing.expectEqual(Valtype.i64, call.paramType(1));
    try testing.expectEqual(Valtype.f32, call.paramType(2));
    try testing.expectEqual(Valtype.f64, call.paramType(3));
    try testing.expectEqual(Valtype.funcref, call.paramType(4));

    try testing.expectEqual(Valtype.i32, call.arg(0).valtype());
    try testing.expectEqual(@as(i32, -5), call.arg(0).i32);
    try testing.expectEqual(@as(i64, -9_000_000_000), call.arg(1).i64);
    try testing.expectEqual(@as(f32, 1.5), call.arg(2).f32);
    try testing.expectEqual(@as(f64, -2.25), call.arg(3).f64);
    try testing.expectEqual(@as(?u32, null), call.arg(4).funcref);

    const decoded = call.args();
    try testing.expectEqual(@as(usize, 5), decoded.len);
    try testing.expectEqual(@as(?u32, null), decoded[4].funcref);
    try testing.expectEqual(arg_slots[3], decoded[3].encode());

    try testing.expectEqual(@as(u32, 2), call.resultCount());
    try testing.expectEqual(Valtype.i32, call.resultType(0));
    try testing.expectEqual(Valtype.funcref, call.resultType(1));

    call.setResult(0, .{ .i32 = 42 });
    call.setResult(1, .{ .funcref = 7 });
    try testing.expectEqual(@as(u64, 42), result_slots[0]);
    try testing.expectEqual(@as(u64, 8), result_slots[1]);

    call.setResult(1, .{ .funcref = null });
    try testing.expectEqual(@as(u64, 0), result_slots[1]);
}

test "funcref argument slot decodes to its function index" {
    const params = [_]Valtype{.funcref};
    const arg_slots = [_]u64{(Value{ .funcref = 0 }).encode()};
    var no_results: [0]u64 = .{};

    const call: Call = .init(&params, &.{}, &arg_slots, &no_results, null, null);
    try testing.expectEqual(@as(?u32, 0), call.arg(0).funcref);
    try testing.expectEqual(@as(?u32, 0), call.args()[0].funcref);
}

test "memory context and exit state" {
    var storage: Memory = try .init(testing.allocator, 1, 1);
    defer storage.deinit();
    var context_value: u32 = 77;
    var result_slots = [_]u64{0};
    const params: []const Valtype = &.{};
    const results = [_]Valtype{.i32};

    var call: Call = .init(
        params,
        &results,
        &.{},
        &result_slots,
        &storage,
        &context_value,
    );
    try testing.expectEqual(&storage, call.memory().?);
    try testing.expectEqual(&context_value, call.context(u32));
    try testing.expectEqual(@as(?u32, null), call.exit_code);

    call.requestExit(3);
    try testing.expectEqual(@as(?u32, 3), call.exit_code);
    call.requestExit(0);
    try testing.expectEqual(@as(?u32, 0), call.exit_code);
}
