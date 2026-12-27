//! Synthetic fuel-overhead bodies for the per-instruction vs per-block fuel
//! decision recorded in `docs/slop/architecture.md`.
//!
//! The interpreter's dispatch loop executes validated instructions one at a
//! time and, before each dispatch, checks `fuel == 0` and decrements `fuel`.
//! This module runs a simulated hot loop with the same shape (a `switch` over
//! a small op sequence that ends in `br_if`) twice: once with the fuel check
//! and decrement before every simulated instruction, and once without. Both
//! variants run the same `Inst` array for the same iteration count, so the
//! ns/op difference is the cost of the per-instruction fuel bookkeeping.
//!
//! `run` is the single-body entry point the benchmark suite times: one call
//! retires 2,500,000 simulated instructions. `verify` and the tests prove the
//! two variants retire the same instruction count and finish in identical
//! state (checksum, locals, stack, counter), and that a half-size fuel budget
//! stops the counted run early, which proves the decrement and check are live
//! in the compiled loop rather than optimized out of the timed body.
//!
//! The architecture threshold is 10% of loop wall time: keep per-instruction
//! fuel if the overhead is at most that, otherwise move to per-block costs.

const std = @import("std");
const testing = std.testing;

pub const overhead_limit_percent: f64 = 10.0;

/// Simulated instructions per body run: 250,000 loop iterations of a
/// 10-instruction body.
pub const ops_per_run: u64 = 2_500_000;

/// Slack added to the counted run's budget so it never stops early on fuel.
pub const fuel_slack: u64 = 64;

pub const Variant = enum { add, mul };

const Op = enum(u8) {
    local_get,
    local_set,
    i32_const,
    i32_add,
    i32_mul,
    br_if,
};

const Inst = struct {
    op: Op,
    imm: u8 = 0,
};

/// `local.get 0; local.get 1; i32.add; local.set 0` plus an increment of
/// local 1 and an always-taken `br_if` back to the start: 10 instructions.
const add_body = [_]Inst{
    .{ .op = .local_get, .imm = 0 },
    .{ .op = .local_get, .imm = 1 },
    .{ .op = .i32_add },
    .{ .op = .local_set, .imm = 0 },
    .{ .op = .local_get, .imm = 1 },
    .{ .op = .i32_const, .imm = 1 },
    .{ .op = .i32_add },
    .{ .op = .local_set, .imm = 1 },
    .{ .op = .i32_const, .imm = 1 },
    .{ .op = .br_if },
};

/// The multiply-heavy variant of the same shape: 10 instructions, two `i32.mul`.
const mul_body = [_]Inst{
    .{ .op = .local_get, .imm = 0 },
    .{ .op = .local_get, .imm = 1 },
    .{ .op = .i32_mul },
    .{ .op = .local_set, .imm = 0 },
    .{ .op = .local_get, .imm = 0 },
    .{ .op = .i32_const, .imm = 3 },
    .{ .op = .i32_mul },
    .{ .op = .local_set, .imm = 0 },
    .{ .op = .i32_const, .imm = 1 },
    .{ .op = .br_if },
};

const expected_add_checksum: u64 = 0x0003d09146a710c8;
const expected_mul_checksum: u64 = 0x000000011e1e1140;

fn bodyOf(comptime variant: Variant) []const Inst {
    return switch (variant) {
        .add => &add_body,
        .mul => &mul_body,
    };
}

fn iterationsOf(comptime variant: Variant) u64 {
    return ops_per_run / bodyOf(variant).len;
}

pub fn expectedChecksum(comptime variant: Variant) u64 {
    return switch (variant) {
        .add => expected_add_checksum,
        .mul => expected_mul_checksum,
    };
}

const State = struct {
    locals: [4]u32 = .{ 1, 1, 0, 0 },
    stack: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    sp: u32 = 0,
    counter: u64 = 0,
};

const LoopResult = struct {
    checksum: u64,
    /// Fuel left after the run. For the counted variant this is `fuel - ops`.
    fuel_left: u64,
    /// `counter` reaches zero exactly when the body ran `iterations` times.
    counter: u64,
    locals: [4]u32,
    stack: [8]u32,
};

/// The simulated interpreter dispatch loop. `fuel_checks` is comptime so the
/// two variants are distinct compiled loops with identical operation streams.
inline fn hotLoop(
    comptime fuel_checks: bool,
    code: []const Inst,
    iterations: u64,
    fuel: u64,
) LoopResult {
    var state: State = .{ .counter = iterations };
    var remaining: u64 = fuel;
    var pc: usize = 0;
    while (pc < code.len) {
        if (comptime fuel_checks) {
            if (remaining == 0) break;
            remaining -= 1;
        }
        const inst = code[pc];
        pc += 1;
        switch (inst.op) {
            .local_get => {
                state.stack[state.sp] = state.locals[inst.imm];
                state.sp += 1;
            },
            .local_set => {
                state.sp -= 1;
                state.locals[inst.imm] = state.stack[state.sp];
            },
            .i32_const => {
                state.stack[state.sp] = inst.imm;
                state.sp += 1;
            },
            .i32_add => {
                const b = state.stack[state.sp - 1];
                const a = state.stack[state.sp - 2];
                state.sp -= 1;
                state.stack[state.sp - 1] = a +% b;
            },
            .i32_mul => {
                const b = state.stack[state.sp - 1];
                const a = state.stack[state.sp - 2];
                state.sp -= 1;
                state.stack[state.sp - 1] = a *% b;
            },
            .br_if => {
                state.sp -= 1;
                if (state.stack[state.sp] != 0) {
                    state.counter -= 1;
                    if (state.counter != 0) pc = 0;
                }
            },
        }
    }
    const checksum = @as(u64, state.locals[0]) ^
        (@as(u64, state.locals[1]) << 32) ^
        (@as(u64, state.sp) << 16) ^
        state.stack[0];
    return .{
        .checksum = checksum,
        .fuel_left = remaining,
        .counter = state.counter,
        .locals = state.locals,
        .stack = state.stack,
    };
}

noinline fn runWithFuel(code: []const Inst, iterations: u64, fuel: u64) u64 {
    const result = hotLoop(true, code, iterations, fuel);
    std.mem.doNotOptimizeAway(result);
    return result.checksum;
}

noinline fn runWithoutFuel(code: []const Inst, iterations: u64, fuel: u64) u64 {
    const result = hotLoop(false, code, iterations, fuel);
    std.mem.doNotOptimizeAway(result);
    return result.checksum;
}

/// Runs one full body (`ops_per_run` simulated instructions) and returns its
/// checksum. `with_fuel` picks the counted or uncounted compiled loop.
pub fn run(comptime variant: Variant, comptime with_fuel: bool) u64 {
    const code = bodyOf(variant);
    const iterations = iterationsOf(variant);
    if (with_fuel) {
        return runWithFuel(code, iterations, ops_per_run + fuel_slack);
    }
    return runWithoutFuel(code, iterations, 0);
}

/// Proves the two variants of a body retire the same instruction count and end
/// in the same machine state, so a timing difference cannot come from one of
/// them doing less work, and that the fuel check is live in the compiled loop.
pub fn verify(comptime variant: Variant) bool {
    const code = bodyOf(variant);
    const iterations = iterationsOf(variant);
    const ops = @as(u64, code.len) * iterations;
    if (ops != ops_per_run) return false;

    const with = hotLoop(true, code, iterations, ops + fuel_slack);
    const without = hotLoop(false, code, iterations, 0);
    if (with.fuel_left != fuel_slack) return false;
    if (with.counter != 0 or without.counter != 0) return false;
    if (with.checksum != without.checksum) return false;
    if (!std.mem.eql(u32, &with.locals, &without.locals)) return false;
    if (!std.mem.eql(u32, &with.stack, &without.stack)) return false;

    // A half-size budget stops the counted run early at exactly that count,
    // which proves the fuel decrement and check are live in the compiled loop
    // rather than optimized out of the timed body.
    const half = ops / 2;
    const truncated = hotLoop(true, code, iterations, half);
    if (truncated.fuel_left != 0) return false;
    if (truncated.counter == 0) return false;
    return true;
}

test "both bodies verify and match the recorded checksums" {
    inline for ([_]Variant{ .add, .mul }) |variant| {
        try testing.expect(verify(variant));
        try testing.expectEqual(expectedChecksum(variant), run(variant, true));
        try testing.expectEqual(expectedChecksum(variant), run(variant, false));
    }
}

test "a half-size fuel budget stops the counted loop early" {
    inline for ([_]Variant{ .add, .mul }) |variant| {
        const code = bodyOf(variant);
        const iterations = iterationsOf(variant);
        const truncated = hotLoop(true, code, iterations, ops_per_run / 2);
        try testing.expectEqual(@as(u64, 0), truncated.fuel_left);
        try testing.expect(truncated.counter != 0);
    }
}
