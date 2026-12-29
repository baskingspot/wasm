//! Runtime traps and the source location of the trapping instruction.

const std = @import("std");
const testing = std.testing;

pub const Trap = error{
    Unreachable,
    MemoryOutOfBounds,
    TableOutOfBounds,
    IntegerDivideByZero,
    IntegerOverflow,
    InvalidConversionToInteger,
    IndirectCallTypeMismatch,
    UndefinedElement,
    UninitializedElement,
    CallDepthExhausted,
    OperandStackExhausted,
    FuelExhausted,
    HostTrap,
};

/// `instance` identifies the instance whose module contains `function` and
/// `offset`. Zero means no trap was recorded. `function` is that instance's
/// function index space. `offset` is the absolute module byte offset.
pub const TrapInfo = struct {
    instance: u64,
    function: u32,
    offset: u32,

    pub const zero: TrapInfo = .{ .instance = 0, .function = 0, .offset = 0 };
};

test "trap info defaults and trap membership" {
    const info: TrapInfo = .zero;
    try testing.expectEqual(@as(u64, 0), info.instance);
    try testing.expectEqual(@as(u32, 0), info.function);
    try testing.expectEqual(@as(u32, 0), info.offset);

    const trap: Trap = error.MemoryOutOfBounds;
    try testing.expect(trap == error.MemoryOutOfBounds);
    try testing.expect(trap != error.FuelExhausted);
}
