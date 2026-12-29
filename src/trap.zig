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

/// `function` is the instance function index space; `offset` is the absolute
/// byte offset in the module bytes of the trapping instruction.
pub const TrapInfo = struct {
    function: u32,
    offset: u32,

    pub const zero: TrapInfo = .{ .function = 0, .offset = 0 };
};

test "trap info defaults and trap membership" {
    const info: TrapInfo = .zero;
    try testing.expectEqual(@as(u32, 0), info.function);
    try testing.expectEqual(@as(u32, 0), info.offset);

    const trap: Trap = error.MemoryOutOfBounds;
    try testing.expect(trap == error.MemoryOutOfBounds);
    try testing.expect(trap != error.FuelExhausted);
}
