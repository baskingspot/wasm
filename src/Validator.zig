// ziglint-ignore: Z040
//! WebAssembly module and function-body validator.
//!
//! Decodes every function body once and checks it against the core 2.0 typing
//! rules plus the in-scope proposals (sign extension, nontrapping float-to-int,
//! multi-value, mutable globals, extended const, bulk memory, reference types).
//! The result is a `ValidatedModule` with decoded instructions and resolved
//! branch-target side tables for the interpreter.

const std = @import("std");
const ArrayList = std.ArrayList;
const math = std.math;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const StringHashMapUnmanaged = std.StringHashMapUnmanaged;
const testing = std.testing;

const Instr = @import("Instr.zig");
const BlockSig = Instr.BlockSig;
const Imm = Instr.Imm;
const MemArg = Instr.MemArg;
const Op = Instr.Op;
const RawModule = @import("RawModule.zig");
const Validated = @import("Validated.zig");
const ConstOp = Validated.ConstOp;
const ElemExpr = Validated.ElemExpr;
const Target = Validated.Target;
const ValidatedFn = Validated.ValidatedFn;
const ValidatedModule = Validated.ValidatedModule;
const Value = @import("Value.zig");
const Diagnostics = Value.Diagnostics;
const FuncType = Value.FuncType;
const GlobalType = Value.GlobalType;
const MemoryType = Value.MemoryType;
const TableType = Value.TableType;
const Valtype = Value.Valtype;

const ConstOps = []const ConstOp;
const ElemExprs = []const ElemExpr;

pub const ValidateError = error{
    TypeMismatch,
    StackUnderflow,
    StackNotEmpty,
    UnknownType,
    UnknownFunc,
    UnknownTable,
    UnknownMemory,
    UnknownGlobal,
    UnknownLocal,
    UnknownLabel,
    DataCountRequired,
    UnknownDataSegment,
    UnknownElemSegment,
    ImmutableGlobal,
    BadAlignment,
    BadMemArg,
    BadBlockType,
    BadConstExpr,
    ConstantOutOfRange,
    MultipleMemories,
    ExternRefUnsupported,
    NestingTooDeep,
    BadOpcode,
    BadLeb128,
    UnexpectedEnd,
    BadValtype,
    TooManyLocals,
    BadLimits,
    SimdUnsupported,
    AtomicsUnsupported,
    TailCallUnsupported,
    GcUnsupported,
    ExceptionsUnsupported,
    Memory64Unsupported,
    BadMemoryIndex,
    BadTableIndex,
    MultiTableUnsupported,
    OutOfMemory,
};

/// Maximum control-frame nesting, function frame included.
const nesting_limit: u32 = 4096;
/// Core 2.0 linear-memory page limit (4 GiB at 64 KiB pages).
const max_memory_pages: u32 = 65_536;

pub fn validate(
    arena: Allocator,
    raw: *const RawModule.RawModule,
    diag: ?*Diagnostics,
) ValidateError!ValidatedModule {
    var ctx: Context = .{ .arena = arena, .raw = raw, .ec = .{ .diag = diag } };
    return ctx.run();
}

const ErrCtx = struct {
    diag: ?*Diagnostics = null,
    function: ?u32 = null,

    fn fail(self: ErrCtx, err: ValidateError, offset: u32, detail: []const u8) ValidateError {
        if (self.diag) |d| d.* = .{
            .instance = null,
            .offset = offset,
            .function = self.function,
            .detail = detail,
        };
        return err;
    }
};

/// Little-endian byte reader over module bytes, with absolute offsets for
/// diagnostics and spec-sized LEB128 decoding (overlong forms within the
/// maximum byte count are accepted, anything wider is rejected).
const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,
    base: u32,
    ec: ErrCtx,

    fn abs(self: *const Cursor) u32 {
        return self.base + @as(u32, @intCast(self.pos));
    }

    fn byte(self: *Cursor) ValidateError!u8 {
        if (self.pos >= self.bytes.len)
            return self.ec.fail(error.UnexpectedEnd, self.abs(), "unexpected end");
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    fn u32Leb(self: *Cursor) ValidateError!u32 {
        const start = self.abs();
        var result: u32 = 0;
        var i: usize = 0;
        while (i < 5) : (i += 1) {
            if (self.pos >= self.bytes.len) return self.ec.fail(
                error.UnexpectedEnd,
                start,
                "unexpected end",
            );
            const b = self.bytes[self.pos];
            self.pos += 1;
            if (i == 4) {
                if ((b & 0x80) != 0) return self.ec.fail(
                    error.BadLeb128,
                    start,
                    "integer representation too long",
                );
                if ((b & 0x70) != 0) return self.ec.fail(
                    error.BadLeb128,
                    start,
                    "integer too large",
                );
                result |= @as(u32, b) << 28;
                return result;
            }
            const shift: u5 = @intCast(i * 7);
            result |= @as(u32, b & 0x7F) << shift;
            if ((b & 0x80) == 0) return result;
        }
        return self.ec.fail(error.BadLeb128, start, "integer representation too long");
    }

    fn s32Leb(self: *Cursor) ValidateError!i32 {
        const start = self.abs();
        var result: u32 = 0;
        var i: usize = 0;
        while (i < 5) : (i += 1) {
            if (self.pos >= self.bytes.len) return self.ec.fail(
                error.UnexpectedEnd,
                start,
                "unexpected end",
            );
            const b = self.bytes[self.pos];
            self.pos += 1;
            if (i == 4) {
                if ((b & 0x80) != 0) return self.ec.fail(
                    error.BadLeb128,
                    start,
                    "integer representation too long",
                );
                const sign: u8 = (b >> 3) & 1;
                const high: u8 = (b >> 4) & 0x07;
                const bad = if (sign == 0) high != 0 else high != 0x07;
                if (bad) return self.ec.fail(error.BadLeb128, start, "integer too large");
                result |= @as(u32, b & 0x0F) << 28;
                return @bitCast(result);
            }
            const shift: u5 = @intCast(i * 7);
            result |= @as(u32, b & 0x7F) << shift;
            if ((b & 0x80) == 0) {
                const used: u5 = @intCast((i + 1) * 7);
                if ((b & 0x40) != 0) result |= @as(u32, 0xFFFF_FFFF) << used;
                return @bitCast(result);
            }
        }
        return self.ec.fail(error.BadLeb128, start, "integer representation too long");
    }

    fn s64Leb(self: *Cursor) ValidateError!i64 {
        const start = self.abs();
        var result: u64 = 0;
        var i: usize = 0;
        while (i < 10) : (i += 1) {
            if (self.pos >= self.bytes.len) return self.ec.fail(
                error.UnexpectedEnd,
                start,
                "unexpected end",
            );
            const b = self.bytes[self.pos];
            self.pos += 1;
            if (i == 9) {
                if ((b & 0x80) != 0) return self.ec.fail(
                    error.BadLeb128,
                    start,
                    "integer representation too long",
                );
                const sign: u8 = b & 1;
                const high: u8 = (b >> 1) & 0x3F;
                const bad = if (sign == 0) high != 0 else high != 0x3F;
                if (bad) return self.ec.fail(error.BadLeb128, start, "integer too large");
                result |= @as(u64, b & 0x01) << 63;
                return @bitCast(result);
            }
            const shift: u6 = @intCast(i * 7);
            result |= @as(u64, b & 0x7F) << shift;
            if ((b & 0x80) == 0) {
                const used: u6 = @intCast((i + 1) * 7);
                if ((b & 0x40) != 0) result |= @as(u64, 0xFFFF_FFFF_FFFF_FFFF) << used;
                return @bitCast(result);
            }
        }
        return self.ec.fail(error.BadLeb128, start, "integer representation too long");
    }

    fn s33Leb(self: *Cursor) ValidateError!i64 {
        const start = self.abs();
        var result: u64 = 0;
        var i: usize = 0;
        while (i < 5) : (i += 1) {
            if (self.pos >= self.bytes.len) return self.ec.fail(
                error.UnexpectedEnd,
                start,
                "unexpected end",
            );
            const b = self.bytes[self.pos];
            self.pos += 1;
            if (i == 4) {
                if ((b & 0x80) != 0) return self.ec.fail(
                    error.BadLeb128,
                    start,
                    "integer representation too long",
                );
                const sign: u8 = (b >> 4) & 1;
                const high: u8 = (b >> 5) & 0x03;
                const bad = if (sign == 0) high != 0 else high != 0x03;
                if (bad) return self.ec.fail(error.BadLeb128, start, "integer too large");
                result |= @as(u64, b & 0x1F) << 28;
                if (sign != 0) result |= @as(u64, 0xFFFF_FFFF_FFFF_FFFF) << 33;
                return @bitCast(result);
            }
            const shift: u6 = @intCast(i * 7);
            result |= @as(u64, b & 0x7F) << shift;
            if ((b & 0x80) == 0) {
                const used: u6 = @intCast((i + 1) * 7);
                if ((b & 0x40) != 0) result |= @as(u64, 0xFFFF_FFFF_FFFF_FFFF) << used;
                return @bitCast(result);
            }
        }
        return self.ec.fail(error.BadLeb128, start, "integer representation too long");
    }

    fn fixedU32(self: *Cursor) ValidateError!u32 {
        if (self.bytes.len - self.pos < 4)
            return self.ec.fail(error.UnexpectedEnd, self.abs(), "unexpected end");
        var v: u32 = 0;
        inline for (0..4) |k| {
            const shift: u5 = @intCast(k * 8);
            v |= @as(u32, self.bytes[self.pos + k]) << shift;
        }
        self.pos += 4;
        return v;
    }

    fn fixedU64(self: *Cursor) ValidateError!u64 {
        if (self.bytes.len - self.pos < 8)
            return self.ec.fail(error.UnexpectedEnd, self.abs(), "unexpected end");
        var v: u64 = 0;
        inline for (0..8) |k| {
            const shift: u6 = @intCast(k * 8);
            v |= @as(u64, self.bytes[self.pos + k]) << shift;
        }
        self.pos += 8;
        return v;
    }
};

const no_types: []const Valtype = &.{};

const valtype_arrays = struct {
    const arr_i32 = [_]Valtype{.i32};
    const arr_i64 = [_]Valtype{.i64};
    const arr_f32 = [_]Valtype{.f32};
    const arr_f64 = [_]Valtype{.f64};
    const arr_funcref = [_]Valtype{.funcref};
};

fn singleSlice(v: Valtype) []const Valtype {
    return switch (v) {
        .i32 => &valtype_arrays.arr_i32,
        .i64 => &valtype_arrays.arr_i64,
        .f32 => &valtype_arrays.arr_f32,
        .f64 => &valtype_arrays.arr_f64,
        .funcref => &valtype_arrays.arr_funcref,
    };
}

fn countOf(types: []const Valtype) u32 {
    return @intCast(types.len);
}

fn valtypeFromByte(b: u8, ec: ErrCtx, off: u32) ValidateError!Valtype {
    return switch (b) {
        0x7F => .i32,
        0x7E => .i64,
        0x7D => .f32,
        0x7C => .f64,
        0x70 => .funcref,
        0x6F => ec.fail(error.ExternRefUnsupported, off, "externref unsupported"),
        0x7B => ec.fail(error.SimdUnsupported, off, "simd unsupported"),
        else => ec.fail(error.BadValtype, off, "invalid value type"),
    };
}

/// Core numeric opcodes 0x45..0xC4, in order.
const numeric_ops = [128]Op{
    .i32_eqz,             .i32_eq,              .i32_ne,              .i32_lt_s,
    .i32_lt_u,            .i32_gt_s,            .i32_gt_u,            .i32_le_s,
    .i32_le_u,            .i32_ge_s,            .i32_ge_u,            .i64_eqz,
    .i64_eq,              .i64_ne,              .i64_lt_s,            .i64_lt_u,
    .i64_gt_s,            .i64_gt_u,            .i64_le_s,            .i64_le_u,
    .i64_ge_s,            .i64_ge_u,            .f32_eq,              .f32_ne,
    .f32_lt,              .f32_gt,              .f32_le,              .f32_ge,
    .f64_eq,              .f64_ne,              .f64_lt,              .f64_gt,
    .f64_le,              .f64_ge,              .i32_clz,             .i32_ctz,
    .i32_popcnt,          .i32_add,             .i32_sub,             .i32_mul,
    .i32_div_s,           .i32_div_u,           .i32_rem_s,           .i32_rem_u,
    .i32_and,             .i32_or,              .i32_xor,             .i32_shl,
    .i32_shr_s,           .i32_shr_u,           .i32_rotl,            .i32_rotr,
    .i64_clz,             .i64_ctz,             .i64_popcnt,          .i64_add,
    .i64_sub,             .i64_mul,             .i64_div_s,           .i64_div_u,
    .i64_rem_s,           .i64_rem_u,           .i64_and,             .i64_or,
    .i64_xor,             .i64_shl,             .i64_shr_s,           .i64_shr_u,
    .i64_rotl,            .i64_rotr,            .f32_abs,             .f32_neg,
    .f32_ceil,            .f32_floor,           .f32_trunc,           .f32_nearest,
    .f32_sqrt,            .f32_add,             .f32_sub,             .f32_mul,
    .f32_div,             .f32_min,             .f32_max,             .f32_copysign,
    .f64_abs,             .f64_neg,             .f64_ceil,            .f64_floor,
    .f64_trunc,           .f64_nearest,         .f64_sqrt,            .f64_add,
    .f64_sub,             .f64_mul,             .f64_div,             .f64_min,
    .f64_max,             .f64_copysign,        .i32_wrap_i64,        .i32_trunc_f32_s,
    .i32_trunc_f32_u,     .i32_trunc_f64_s,     .i32_trunc_f64_u,     .i64_extend_i32_s,
    .i64_extend_i32_u,    .i64_trunc_f32_s,     .i64_trunc_f32_u,     .i64_trunc_f64_s,
    .i64_trunc_f64_u,     .f32_convert_i32_s,   .f32_convert_i32_u,   .f32_convert_i64_s,
    .f32_convert_i64_u,   .f32_demote_f64,      .f64_convert_i32_s,   .f64_convert_i32_u,
    .f64_convert_i64_s,   .f64_convert_i64_u,   .f64_promote_f32,     .i32_reinterpret_f32,
    .i64_reinterpret_f64, .f32_reinterpret_i32, .f64_reinterpret_i64, .i32_extend8_s,
    .i32_extend16_s,      .i64_extend8_s,       .i64_extend16_s,      .i64_extend32_s,
};

const trunc_sat_ops = [8]Op{
    .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u, .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u,
    .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u,
};

const MemSpec = struct { op: Op, natural: u32, store: bool, vtype: Valtype };

/// Memory opcodes 0x28..0x3E in order. `vtype` is the loaded or stored type.
const mem_ops = [23]MemSpec{
    .{ .op = .i32_load, .natural = 2, .store = false, .vtype = .i32 },
    .{ .op = .i64_load, .natural = 3, .store = false, .vtype = .i64 },
    .{ .op = .f32_load, .natural = 2, .store = false, .vtype = .f32 },
    .{ .op = .f64_load, .natural = 3, .store = false, .vtype = .f64 },
    .{ .op = .i32_load8_s, .natural = 0, .store = false, .vtype = .i32 },
    .{ .op = .i32_load8_u, .natural = 0, .store = false, .vtype = .i32 },
    .{ .op = .i32_load16_s, .natural = 1, .store = false, .vtype = .i32 },
    .{ .op = .i32_load16_u, .natural = 1, .store = false, .vtype = .i32 },
    .{ .op = .i64_load8_s, .natural = 0, .store = false, .vtype = .i64 },
    .{ .op = .i64_load8_u, .natural = 0, .store = false, .vtype = .i64 },
    .{ .op = .i64_load16_s, .natural = 1, .store = false, .vtype = .i64 },
    .{ .op = .i64_load16_u, .natural = 1, .store = false, .vtype = .i64 },
    .{ .op = .i64_load32_s, .natural = 2, .store = false, .vtype = .i64 },
    .{ .op = .i64_load32_u, .natural = 2, .store = false, .vtype = .i64 },
    .{ .op = .i32_store, .natural = 2, .store = true, .vtype = .i32 },
    .{ .op = .i64_store, .natural = 3, .store = true, .vtype = .i64 },
    .{ .op = .f32_store, .natural = 2, .store = true, .vtype = .f32 },
    .{ .op = .f64_store, .natural = 3, .store = true, .vtype = .f64 },
    .{ .op = .i32_store8, .natural = 0, .store = true, .vtype = .i32 },
    .{ .op = .i32_store16, .natural = 1, .store = true, .vtype = .i32 },
    .{ .op = .i64_store8, .natural = 0, .store = true, .vtype = .i64 },
    .{ .op = .i64_store16, .natural = 1, .store = true, .vtype = .i64 },
    .{ .op = .i64_store32, .natural = 2, .store = true, .vtype = .i64 },
};

const Sig = struct { a: Valtype, b: ?Valtype = null, r: Valtype };

fn numSig(op: Op) ?Sig {
    return switch (op) {
        .i32_eqz => .{ .a = .i32, .r = .i32 },
        .i64_eqz => .{ .a = .i64, .r = .i32 },
        .i32_eq,
        .i32_ne,
        .i32_lt_s,
        .i32_lt_u,
        .i32_gt_s,
        .i32_gt_u,
        .i32_le_s,
        .i32_le_u,
        .i32_ge_s,
        .i32_ge_u,
        .i32_add,
        .i32_sub,
        .i32_mul,
        .i32_div_s,
        .i32_div_u,
        .i32_rem_s,
        .i32_rem_u,
        .i32_and,
        .i32_or,
        .i32_xor,
        .i32_shl,
        .i32_shr_s,
        .i32_shr_u,
        .i32_rotl,
        .i32_rotr,
        => .{ .a = .i32, .b = .i32, .r = .i32 },
        .i32_clz,
        .i32_ctz,
        .i32_popcnt,
        .i32_extend8_s,
        .i32_extend16_s,
        => .{ .a = .i32, .r = .i32 },
        .i64_eq,
        .i64_ne,
        .i64_lt_s,
        .i64_lt_u,
        .i64_gt_s,
        .i64_gt_u,
        .i64_le_s,
        .i64_le_u,
        .i64_ge_s,
        .i64_ge_u,
        => .{ .a = .i64, .b = .i64, .r = .i32 },
        .i64_add,
        .i64_sub,
        .i64_mul,
        .i64_div_s,
        .i64_div_u,
        .i64_rem_s,
        .i64_rem_u,
        .i64_and,
        .i64_or,
        .i64_xor,
        .i64_shl,
        .i64_shr_s,
        .i64_shr_u,
        .i64_rotl,
        .i64_rotr,
        => .{ .a = .i64, .b = .i64, .r = .i64 },
        .i64_clz,
        .i64_ctz,
        .i64_popcnt,
        .i64_extend8_s,
        .i64_extend16_s,
        .i64_extend32_s,
        => .{ .a = .i64, .r = .i64 },
        .f32_eq,
        .f32_ne,
        .f32_lt,
        .f32_gt,
        .f32_le,
        .f32_ge,
        => .{ .a = .f32, .b = .f32, .r = .i32 },
        .f32_abs,
        .f32_neg,
        .f32_ceil,
        .f32_floor,
        .f32_trunc,
        .f32_nearest,
        .f32_sqrt,
        => .{ .a = .f32, .r = .f32 },
        .f32_add,
        .f32_sub,
        .f32_mul,
        .f32_div,
        .f32_min,
        .f32_max,
        .f32_copysign,
        => .{ .a = .f32, .b = .f32, .r = .f32 },
        .f64_eq,
        .f64_ne,
        .f64_lt,
        .f64_gt,
        .f64_le,
        .f64_ge,
        => .{ .a = .f64, .b = .f64, .r = .i32 },
        .f64_abs,
        .f64_neg,
        .f64_ceil,
        .f64_floor,
        .f64_trunc,
        .f64_nearest,
        .f64_sqrt,
        => .{ .a = .f64, .r = .f64 },
        .f64_add,
        .f64_sub,
        .f64_mul,
        .f64_div,
        .f64_min,
        .f64_max,
        .f64_copysign,
        => .{ .a = .f64, .b = .f64, .r = .f64 },
        .i32_wrap_i64,
        => .{ .a = .i64, .r = .i32 },
        .i32_trunc_f32_s,
        .i32_trunc_f32_u,
        .i32_trunc_sat_f32_s,
        .i32_trunc_sat_f32_u,
        => .{ .a = .f32, .r = .i32 },
        .i32_trunc_f64_s,
        .i32_trunc_f64_u,
        .i32_trunc_sat_f64_s,
        .i32_trunc_sat_f64_u,
        => .{ .a = .f64, .r = .i32 },
        .i64_extend_i32_s,
        .i64_extend_i32_u,
        => .{ .a = .i32, .r = .i64 },
        .i64_trunc_f32_s,
        .i64_trunc_f32_u,
        .i64_trunc_sat_f32_s,
        .i64_trunc_sat_f32_u,
        => .{ .a = .f32, .r = .i64 },
        .i64_trunc_f64_s,
        .i64_trunc_f64_u,
        .i64_trunc_sat_f64_s,
        .i64_trunc_sat_f64_u,
        => .{ .a = .f64, .r = .i64 },
        .f32_convert_i32_s,
        .f32_convert_i32_u,
        .f32_reinterpret_i32,
        => .{ .a = .i32, .r = .f32 },
        .f32_convert_i64_s,
        .f32_convert_i64_u,
        => .{ .a = .i64, .r = .f32 },
        .f32_demote_f64,
        => .{ .a = .f64, .r = .f32 },
        .f64_convert_i32_s,
        .f64_convert_i32_u,
        => .{ .a = .i32, .r = .f64 },
        .f64_convert_i64_s,
        .f64_convert_i64_u,
        .f64_reinterpret_i64,
        => .{ .a = .i64, .r = .f64 },
        .f64_promote_f32,
        => .{ .a = .f32, .r = .f64 },
        .i32_reinterpret_f32,
        => .{ .a = .f32, .r = .i32 },
        .i64_reinterpret_f64,
        => .{ .a = .f64, .r = .i64 },
        else => null,
    };
}

const Context = struct {
    arena: Allocator,
    raw: *const RawModule.RawModule,
    ec: ErrCtx,

    func_count: u32 = 0,
    global_count: u32 = 0,
    import_func_count: u32 = 0,
    import_global_count: u32 = 0,
    data_bound: u32 = 0,
    data_len: u32 = 0,
    declared: []bool = &.{},

    func_types: ArrayList(FuncType) = .empty,
    global_types: ArrayList(GlobalType) = .empty,
    table_types: ArrayList(TableType) = .empty,
    memory_types: ArrayList(MemoryType) = .empty,
    funcs: ArrayList(ValidatedFn) = .empty,
    globals: ArrayList(Validated.ValidatedGlobal) = .empty,
    elem_types: ArrayList(Valtype) = .empty,
    elem_offsets: ArrayList(?ConstOps) = .empty,
    elem_inits: ArrayList(ElemExprs) = .empty,
    data_offsets: ArrayList(?ConstOps) = .empty,

    fn run(self: *Context) ValidateError!ValidatedModule {
        try self.initIndexSpaces();
        try self.collectDeclared();
        try self.validateImports();
        try self.validateFuncs();
        try self.validateTables();
        try self.validateMemories();
        try self.validateGlobals();
        try self.validateExports();
        try self.validateStart();
        try self.validateElements();
        try self.validateBodies();
        try self.validateData();
        return .{
            .funcs = self.funcs.items,
            .globals = self.globals.items,
            .elem_offsets = self.elem_offsets.items,
            .data_offsets = self.data_offsets.items,
            .elem_inits = self.elem_inits.items,
            .global_types = self.global_types.items,
            .func_types = self.func_types.items,
            .table_types = self.table_types.items,
            .memory_types = self.memory_types.items,
            .elem_types = self.elem_types.items,
            .data_count = self.data_len,
            .import_func_count = self.import_func_count,
            .has_memory = self.memory_types.items.len != 0,
            .has_table = self.table_types.items.len != 0,
        };
    }

    fn sumCount(self: *Context, base: u32, extra: usize, detail: []const u8) ValidateError!u32 {
        if (extra > math.maxInt(u32) - base) return self.ec.fail(error.BadLimits, 0, detail);
        return base + @as(u32, @intCast(extra));
    }

    fn initIndexSpaces(self: *Context) ValidateError!void {
        var imported_funcs: u32 = 0;
        var imported_globals: u32 = 0;
        for (self.raw.imports) |imp| switch (imp.desc) {
            .func => imported_funcs += 1,
            .global => imported_globals += 1,
            .table, .memory => {},
        };
        self.import_func_count = imported_funcs;
        self.func_count = try self.sumCount(
            imported_funcs,
            self.raw.func_type_indices.len,
            "too many functions",
        );
        self.global_count = try self.sumCount(
            imported_globals,
            self.raw.globals.len,
            "too many globals",
        );
        self.data_len = try self.sumCount(0, self.raw.data.len, "too many data segments");
        self.data_bound = if (self.raw.data_count) |dc| @min(dc, self.data_len) else 0;
    }

    /// Functions referenced outside function bodies declare a `ref.func`
    /// target: exports of kind func, global initializers, and element segment
    /// initializers. The start function and imports do not.
    fn collectDeclared(self: *Context) ValidateError!void {
        self.declared = try self.arena.alloc(bool, self.func_count);
        @memset(self.declared, false);
        for (self.raw.exports) |e| {
            if (e.kind == .func and e.index < self.func_count) self.declared[e.index] = true;
        }
        for (self.raw.globals) |g| self.scanDeclared(g.init);
        for (self.raw.elements) |seg| switch (seg.init) {
            .funcs => |list| {
                for (list) |idx| {
                    if (idx < self.func_count) self.declared[idx] = true;
                }
            },
            .exprs => |list| {
                for (list) |expr| self.scanDeclared(expr);
            },
        };
    }

    fn scanDeclared(self: *Context, expr: RawModule.ConstExpr) void {
        const bytes = expr.bytes;
        var pos: usize = 0;
        while (pos < bytes.len) {
            const op = bytes[pos];
            pos += 1;
            switch (op) {
                0x0B => return,
                0x41, 0x23 => pos = skipLeb(bytes, pos, 5) orelse return,
                0x42 => pos = skipLeb(bytes, pos, 10) orelse return,
                0x43 => pos = skipBytes(bytes, pos, 4) orelse return,
                0x44 => pos = skipBytes(bytes, pos, 8) orelse return,
                0xD0 => pos = skipBytes(bytes, pos, 1) orelse return,
                0xD2 => {
                    const parsed = scanU32(bytes, pos) orelse return;
                    pos = parsed.next;
                    if (parsed.value < self.func_count) self.declared[parsed.value] = true;
                },
                0x6A, 0x6B, 0x6C, 0x7C, 0x7D, 0x7E => {},
                else => return,
            }
        }
    }

    fn checkTableType(self: *Context, tt: TableType, off: u32) ValidateError!void {
        if (tt.elem != .funcref) return self.ec.fail(
            error.ExternRefUnsupported,
            off,
            "externref unsupported",
        );
        try self.checkLimits(tt.limits, off);
    }

    fn checkMemoryType(self: *Context, mt: MemoryType, off: u32) ValidateError!void {
        const lim = mt.limits;
        if (lim.max) |max| {
            if (lim.min > max) return self.ec.fail(
                error.BadLimits,
                off,
                "size minimum must not be greater than maximum",
            );
            if (max > max_memory_pages) return self.ec.fail(
                error.BadLimits,
                off,
                "memory size must be at most 65536 pages",
            );
        }
        if (lim.min > max_memory_pages) return self.ec.fail(
            error.BadLimits,
            off,
            "memory size must be at most 65536 pages",
        );
    }

    fn checkLimits(self: *Context, lim: Value.ResizableLimits, off: u32) ValidateError!void {
        if (lim.max) |max| {
            if (lim.min > max) return self.ec.fail(
                error.BadLimits,
                off,
                "size minimum must not be greater than maximum",
            );
        }
    }

    fn validateImports(self: *Context) ValidateError!void {
        for (self.raw.imports) |imp| {
            const off = imp.offset;
            switch (imp.desc) {
                .func => |type_idx| {
                    if (type_idx >= self.raw.types.len) return self.ec.fail(
                        error.UnknownType,
                        off,
                        "unknown type",
                    );
                    try self.func_types.append(self.arena, self.raw.types[type_idx]);
                },
                .table => |tt| {
                    try self.checkTableType(tt, off);
                    if (self.table_types.items.len >= 1)
                        return self.ec.fail(error.MultiTableUnsupported, off, "multiple tables");
                    try self.table_types.append(self.arena, tt);
                },
                .memory => |mt| {
                    try self.checkMemoryType(mt, off);
                    if (self.memory_types.items.len >= 1)
                        return self.ec.fail(error.MultipleMemories, off, "multiple memories");
                    try self.memory_types.append(self.arena, mt);
                },
                .global => |gt| {
                    try self.global_types.append(self.arena, gt);
                },
            }
        }
        self.import_global_count = @intCast(self.global_types.items.len);
    }

    fn validateFuncs(self: *Context) ValidateError!void {
        for (self.raw.func_type_indices) |type_idx| {
            if (type_idx >= self.raw.types.len)
                return self.ec.fail(
                    error.UnknownType,
                    self.raw.section_offsets.function_sec,
                    "unknown type",
                );
            try self.func_types.append(self.arena, self.raw.types[type_idx]);
        }
    }

    fn validateTables(self: *Context) ValidateError!void {
        for (self.raw.tables) |tt| {
            const off = self.raw.section_offsets.table_sec;
            try self.checkTableType(tt, off);
            if (self.table_types.items.len >= 1)
                return self.ec.fail(error.MultiTableUnsupported, off, "multiple tables");
            try self.table_types.append(self.arena, tt);
        }
    }

    fn validateMemories(self: *Context) ValidateError!void {
        for (self.raw.memories) |mt| {
            const off = self.raw.section_offsets.memory_sec;
            try self.checkMemoryType(mt, off);
            if (self.memory_types.items.len >= 1)
                return self.ec.fail(error.MultipleMemories, off, "multiple memories");
            try self.memory_types.append(self.arena, mt);
        }
    }

    fn validateGlobals(self: *Context) ValidateError!void {
        for (self.raw.globals) |g| {
            try self.global_types.append(self.arena, g.type);
            const init = try self.constExpr(g.init, g.type.valtype);
            try self.globals.append(self.arena, .{ .type = g.type, .init = init });
        }
    }

    fn validateExports(self: *Context) ValidateError!void {
        var names: StringHashMapUnmanaged(void) = .empty;
        for (self.raw.exports) |e| {
            const off = e.offset;
            switch (e.kind) {
                .func => if (e.index >= self.func_count) return self.ec.fail(
                    error.UnknownFunc,
                    off,
                    "unknown function",
                ),
                .table => if (@as(usize, e.index) >= self.table_types.items.len)
                    return self.ec.fail(error.UnknownTable, off, "unknown table"),
                .memory => if (@as(usize, e.index) >= self.memory_types.items.len)
                    return self.ec.fail(error.UnknownMemory, off, "unknown memory"),
                .global => if (e.index >= self.global_count)
                    return self.ec.fail(error.UnknownGlobal, off, "unknown global"),
            }
            const gop = names.getOrPut(self.arena, e.name) catch return error.OutOfMemory;
            if (gop.found_existing) return self.ec.fail(
                error.TypeMismatch,
                off,
                "duplicate export name",
            );
        }
    }

    fn validateStart(self: *Context) ValidateError!void {
        const idx = self.raw.start orelse return;
        const off = self.raw.section_offsets.start_sec;
        if (idx >= self.func_count) return self.ec.fail(error.UnknownFunc, off, "unknown function");
        const ft = self.func_types.items[idx];
        if (ft.params.len != 0 or ft.results.len != 0)
            return self.ec.fail(error.TypeMismatch, off, "start function must have type [] -> []");
    }

    fn validateElements(self: *Context) ValidateError!void {
        for (self.raw.elements) |seg| {
            const sec_off = self.raw.section_offsets.element_sec;
            const seg_off = if (seg.offset_bytes != 0) seg.offset_bytes else sec_off;
            if (seg.elem_type != .funcref)
                return self.ec.fail(error.ExternRefUnsupported, seg_off, "externref unsupported");
            try self.elem_types.append(self.arena, seg.elem_type);
            var offset_ops: ?ConstOps = null;
            switch (seg.mode) {
                .active => {
                    if (@as(usize, seg.table_index) >= self.table_types.items.len)
                        return self.ec.fail(error.UnknownTable, seg_off, "unknown table");
                    const tt = self.table_types.items[seg.table_index];
                    if (tt.elem != seg.elem_type)
                        return self.ec.fail(error.TypeMismatch, seg_off, "element type mismatch");
                    const expr = seg.offset orelse
                        return self.ec.fail(error.BadConstExpr, seg_off, "missing element offset");
                    offset_ops = try self.constExpr(expr, .i32);
                },
                .passive, .declarative => {},
            }
            try self.elem_offsets.append(self.arena, offset_ops);
            const init: ElemExprs = switch (seg.init) {
                .funcs => |list| blk: {
                    const out = try self.arena.alloc(ElemExpr, list.len);
                    for (list, 0..) |idx, k| {
                        if (idx >= self.func_count) return self.ec.fail(
                            error.UnknownFunc,
                            seg_off,
                            "unknown function",
                        );
                        out[k] = .{ .func = idx };
                    }
                    break :blk out;
                },
                .exprs => |list| blk: {
                    const out = try self.arena.alloc(ElemExpr, list.len);
                    for (list, 0..) |expr, k| {
                        const ops = try self.constExpr(expr, .funcref);
                        out[k] = try self.elemExprFromOps(ops, expr.offset);
                    }
                    break :blk out;
                },
            };
            try self.elem_inits.append(self.arena, init);
        }
    }

    fn elemExprFromOps(self: *Context, ops: ConstOps, off: u32) ValidateError!ElemExpr {
        if (ops.len != 1) return self.ec.fail(
            error.BadConstExpr,
            off,
            "invalid element expression",
        );
        const result: ElemExpr = switch (ops[0]) {
            .ref_null => .null_ref,
            .ref_func => |idx| .{ .func = idx },
            .global_get => |idx| .{ .global_get = idx },
            else => return self.ec.fail(error.BadConstExpr, off, "invalid element expression"),
        };
        return result;
    }

    fn validateBodies(self: *Context) ValidateError!void {
        if (self.raw.codes.len != self.raw.func_type_indices.len)
            return self.ec.fail(
                error.BadOpcode,
                self.raw.section_offsets.code_sec,
                "function and code section have inconsistent lengths",
            );
        for (self.raw.func_type_indices, 0..) |type_idx, i| {
            const ft = self.raw.types[type_idx];
            const code = self.raw.codes[i];
            const module_index = self.import_func_count + @as(u32, @intCast(i));
            var total: u64 = @intCast(ft.params.len);
            for (code.locals) |ld| {
                total += ld.count;
                if (total > math.maxInt(u32))
                    return self.ec.fail(error.TooManyLocals, code.body_offset, "too many locals");
            }
            const ec: ErrCtx = .{ .diag = self.ec.diag, .function = module_index };
            var fv: FnValidator = .{
                .outer = self,
                .ec = ec,
                .arena = self.arena,
                .params = ft.params,
                .decls = code.locals,
                .results = ft.results,
                .cursor = .{ .bytes = code.body, .base = code.body_offset, .ec = ec },
                .local_count = @intCast(total),
            };
            const vf = try fv.compile();
            try self.funcs.append(self.arena, vf);
        }
    }

    fn validateData(self: *Context) ValidateError!void {
        for (self.raw.data) |seg| {
            const sec_off = self.raw.section_offsets.data_sec;
            const seg_off = if (seg.offset_bytes != 0) seg.offset_bytes else sec_off;
            var offset_ops: ?ConstOps = null;
            switch (seg.mode) {
                .active => {
                    if (@as(usize, seg.memory_index) >= self.memory_types.items.len)
                        return self.ec.fail(error.UnknownMemory, seg_off, "unknown memory");
                    const expr = seg.offset orelse
                        return self.ec.fail(error.BadConstExpr, seg_off, "missing data offset");
                    offset_ops = try self.constExpr(expr, .i32);
                },
                .passive => {},
            }
            try self.data_offsets.append(self.arena, offset_ops);
        }
    }

    fn constPop(
        self: *Context,
        stack: *ArrayList(Valtype),
        expected: Valtype,
        off: u32,
    ) ValidateError!void {
        const t = stack.pop() orelse
            return self.ec.fail(error.TypeMismatch, off, "type mismatch in constant expression");
        if (t != expected) return self.ec.fail(
            error.TypeMismatch,
            off,
            "type mismatch in constant expression",
        );
    }

    fn constExpr(
        self: *Context,
        expr: RawModule.ConstExpr,
        expected: Valtype,
    ) ValidateError!ConstOps {
        var c: Cursor = .{ .bytes = expr.bytes, .base = expr.offset, .ec = self.ec };
        var ops: ArrayList(ConstOp) = .empty;
        var stack: ArrayList(Valtype) = .empty;
        while (true) {
            if (c.pos >= c.bytes.len)
                return self.ec.fail(
                    error.UnexpectedEnd,
                    c.abs(),
                    "unexpected end of constant expression",
                );
            const off = c.abs();
            const b = try c.byte();
            switch (b) {
                0x0B => break,
                0x41 => {
                    const v = try c.s32Leb();
                    try ops.append(self.arena, .{ .i32 = v });
                    try stack.append(self.arena, .i32);
                },
                0x42 => {
                    const v = try c.s64Leb();
                    try ops.append(self.arena, .{ .i64 = v });
                    try stack.append(self.arena, .i64);
                },
                0x43 => {
                    const bits = try c.fixedU32();
                    try ops.append(self.arena, .{ .f32 = @bitCast(bits) });
                    try stack.append(self.arena, .f32);
                },
                0x44 => {
                    const bits = try c.fixedU64();
                    try ops.append(self.arena, .{ .f64 = @bitCast(bits) });
                    try stack.append(self.arena, .f64);
                },
                0x23 => {
                    const idx = try c.u32Leb();
                    if (idx >= self.import_global_count)
                        return self.ec.fail(error.UnknownGlobal, off, "unknown global");
                    const gt = self.global_types.items[idx];
                    if (gt.mutable)
                        return self.ec.fail(
                            error.ImmutableGlobal,
                            off,
                            "constant expression required: mutable global",
                        );
                    try ops.append(self.arena, .{ .global_get = idx });
                    try stack.append(self.arena, gt.valtype);
                },
                0xD0 => {
                    const rt = try c.byte();
                    switch (rt) {
                        0x70 => {},
                        0x6F => return self.ec.fail(
                            error.ExternRefUnsupported,
                            off,
                            "externref unsupported",
                        ),
                        else => return self.ec.fail(
                            error.BadValtype,
                            off,
                            "invalid reference type",
                        ),
                    }
                    try ops.append(self.arena, .ref_null);
                    try stack.append(self.arena, .funcref);
                },
                0xD2 => {
                    const idx = try c.u32Leb();
                    if (idx >= self.func_count) return self.ec.fail(
                        error.UnknownFunc,
                        off,
                        "unknown function",
                    );
                    if (!self.declared[idx])
                        return self.ec.fail(
                            error.TypeMismatch,
                            off,
                            "undeclared function reference",
                        );
                    try ops.append(self.arena, .{ .ref_func = idx });
                    try stack.append(self.arena, .funcref);
                },
                0x6A, 0x6B, 0x6C => {
                    try self.constPop(&stack, .i32, off);
                    try self.constPop(&stack, .i32, off);
                    try stack.append(self.arena, .i32);
                    const op: ConstOp = switch (b) {
                        0x6A => .i32_add,
                        0x6B => .i32_sub,
                        else => .i32_mul,
                    };
                    try ops.append(self.arena, op);
                },
                0x7C, 0x7D, 0x7E => {
                    try self.constPop(&stack, .i64, off);
                    try self.constPop(&stack, .i64, off);
                    try stack.append(self.arena, .i64);
                    const op: ConstOp = switch (b) {
                        0x7C => .i64_add,
                        0x7D => .i64_sub,
                        else => .i64_mul,
                    };
                    try ops.append(self.arena, op);
                },
                0xFB => return self.ec.fail(error.GcUnsupported, off, "gc unsupported"),
                0xFD => return self.ec.fail(error.SimdUnsupported, off, "simd unsupported"),
                0xFE => return self.ec.fail(error.AtomicsUnsupported, off, "atomics unsupported"),
                0x12, 0x13 => return self.ec.fail(
                    error.TailCallUnsupported,
                    off,
                    "tail calls unsupported",
                ),
                0x06, 0x07, 0x08, 0x09, 0x0A, 0x18, 0x19 => return self.ec.fail(
                    error.ExceptionsUnsupported,
                    off,
                    "exceptions unsupported",
                ),
                else => return self.ec.fail(
                    error.BadConstExpr,
                    off,
                    "constant expression required",
                ),
            }
        }
        if (c.pos != c.bytes.len)
            return self.ec.fail(
                error.BadConstExpr,
                c.abs(),
                "trailing bytes in constant expression",
            );
        if (stack.items.len != 1)
            return self.ec.fail(
                error.TypeMismatch,
                expr.offset,
                "constant expression must produce one value",
            );
        if (stack.items[0] != expected)
            return self.ec.fail(
                error.TypeMismatch,
                expr.offset,
                "type mismatch in constant expression",
            );
        return ops.items;
    }

    fn tableAt(self: *Context, idx: u32, ec: ErrCtx, off: u32) ValidateError!TableType {
        if (@as(usize, idx) >= self.table_types.items.len) {
            if (idx == 0) return ec.fail(error.UnknownTable, off, "unknown table");
            return ec.fail(error.BadTableIndex, off, "only table 0 is supported");
        }
        if (idx != 0) return ec.fail(error.BadTableIndex, off, "only table 0 is supported");
        const tt = self.table_types.items[idx];
        if (tt.elem != .funcref) return ec.fail(
            error.ExternRefUnsupported,
            off,
            "externref unsupported",
        );
        return tt;
    }

    fn memoryAt(self: *Context, idx: u32, ec: ErrCtx, off: u32) ValidateError!MemoryType {
        if (@as(usize, idx) >= self.memory_types.items.len) {
            if (idx == 0) return ec.fail(error.UnknownMemory, off, "unknown memory");
            return ec.fail(error.BadMemoryIndex, off, "only memory 0 is supported");
        }
        if (idx != 0) return ec.fail(error.BadMemoryIndex, off, "only memory 0 is supported");
        return self.memory_types.items[idx];
    }

    fn requireElem(self: *Context, idx: u32, ec: ErrCtx, off: u32) ValidateError!void {
        if (@as(usize, idx) >= self.raw.elements.len)
            return ec.fail(error.UnknownElemSegment, off, "unknown element segment");
    }

    fn requireData(self: *Context, idx: u32, ec: ErrCtx, off: u32) ValidateError!void {
        if (self.raw.data_count == null)
            return ec.fail(error.DataCountRequired, off, "data count section required");
        if (idx >= self.data_bound) return ec.fail(
            error.UnknownDataSegment,
            off,
            "unknown data segment",
        );
    }
};

const Val = enum { i32, i64, f32, f64, funcref, unknown };

fn valOf(t: Valtype) Val {
    return switch (t) {
        .i32 => .i32,
        .i64 => .i64,
        .f32 => .f32,
        .f64 => .f64,
        .funcref => .funcref,
    };
}

fn isNumber(v: Val) bool {
    return switch (v) {
        .i32, .i64, .f32, .f64 => true,
        else => false,
    };
}

const CtrlKind = enum { func, block, loop, if_x, else_x };

const Ctrl = struct {
    kind: CtrlKind,
    params: []const Valtype,
    results: []const Valtype,
    height: u32,
    unreachable_code: bool = false,
    target: u32,
    false_target: u32 = 0,
};

const BlockDef = struct {
    params: []const Valtype,
    results: []const Valtype,
};

const FnValidator = struct {
    outer: *Context,
    ec: ErrCtx,
    arena: Allocator,
    params: []const Valtype,
    decls: []const RawModule.LocalDecl,
    results: []const Valtype,
    cursor: Cursor,
    local_count: u32,
    cur_offset: u32 = 0,
    max_stack: u32 = 0,
    code: ArrayList(Instr.Instr) = .empty,
    targets: ArrayList(Target) = .empty,
    br_table: ArrayList(u32) = .empty,
    vals: ArrayList(Val) = .empty,
    ctrls: ArrayList(Ctrl) = .empty,

    fn compile(self: *FnValidator) ValidateError!ValidatedFn {
        const func_target = try self.addTarget(.{
            .pc = 0,
            .height = 0,
            .arity = countOf(self.results),
        });
        try self.pushCtrl(.func, no_types, self.results, func_target, 0);
        while (true) {
            if (self.cursor.pos >= self.cursor.bytes.len)
                return self.ec.fail(
                    error.UnexpectedEnd,
                    self.cursor.abs(),
                    "unexpected end of function body",
                );
            const off = self.cursor.abs();
            self.cur_offset = off;
            const b = try self.cursor.byte();
            if (try self.step(b, off)) break;
        }
        if (self.cursor.pos != self.cursor.bytes.len)
            return self.ec.fail(
                error.BadOpcode,
                self.cursor.abs(),
                "trailing bytes after function end",
            );
        return .{
            .code = self.code.items,
            .targets = self.targets.items,
            .br_table = self.br_table.items,
            .local_count = self.local_count,
            .max_stack = self.max_stack,
            .body_offset = self.cursor.base,
            .param_count = countOf(self.params),
            .result_count = countOf(self.results),
        };
    }

    fn step(self: *FnValidator, b: u8, off: u32) ValidateError!bool {
        switch (b) {
            0x00 => {
                self.markUnreachable();
                try self.emit(.unreachable_, off, .none);
            },
            0x01 => try self.emit(.nop, off, .none),
            0x02 => try self.beginBlock(off, false),
            0x03 => try self.beginBlock(off, true),
            0x04 => try self.ifInstr(off),
            0x05 => try self.elseInstr(off),
            0x0B => return try self.endInstr(off),
            0x0C => try self.brInstr(off, false),
            0x0D => try self.brInstr(off, true),
            0x0E => try self.brTableInstr(off),
            0x0F => try self.returnInstr(off),
            0x10 => try self.callInstr(off),
            0x11 => try self.callIndirectInstr(off),
            0x1A => {
                _ = try self.popVal();
                try self.emit(.drop, off, .none);
            },
            0x1B => try self.selectInstr(off),
            0x1C => try self.selectTypedInstr(off),
            0x20 => try self.localGet(off),
            0x21 => try self.localSet(off, false),
            0x22 => try self.localSet(off, true),
            0x23 => try self.globalGet(off),
            0x24 => try self.globalSet(off),
            0x25 => try self.tableGet(off),
            0x26 => try self.tableSet(off),
            0x28...0x3E => try self.memoryInstr(off, b),
            0x3F => try self.memorySize(off),
            0x40 => try self.memoryGrow(off),
            0x41 => try self.i32Const(off),
            0x42 => try self.i64Const(off),
            0x43 => try self.f32Const(off),
            0x44 => try self.f64Const(off),
            0xD0 => try self.refNull(off),
            0xD1 => try self.refIsNull(off),
            0xD2 => try self.refFunc(off),
            0xFC => try self.miscInstr(off),
            0x06, 0x07, 0x08, 0x09, 0x0A, 0x18, 0x19 => return self.ec.fail(
                error.ExceptionsUnsupported,
                off,
                "exceptions unsupported",
            ),
            0x12, 0x13 => return self.ec.fail(
                error.TailCallUnsupported,
                off,
                "tail calls unsupported",
            ),
            0xFB => return self.ec.fail(error.GcUnsupported, off, "gc unsupported"),
            0xFD => return self.ec.fail(error.SimdUnsupported, off, "simd unsupported"),
            0xFE => return self.ec.fail(error.AtomicsUnsupported, off, "atomics unsupported"),
            else => {
                if (b >= 0x45 and b <= 0xC4) {
                    const op = numeric_ops[b - 0x45];
                    try self.applySig(op);
                    try self.emit(op, off, .none);
                } else {
                    return self.ec.fail(error.BadOpcode, off, "unknown opcode");
                }
            },
        }
        return false;
    }

    fn emit(self: *FnValidator, op: Op, off: u32, imm: Imm) ValidateError!void {
        try self.code.append(self.arena, .{ .op = op, .offset = off, .imm = imm });
    }

    fn addTarget(self: *FnValidator, target: Target) ValidateError!u32 {
        const idx = math.cast(u32, self.targets.items.len) orelse return error.OutOfMemory;
        try self.targets.append(self.arena, target);
        return idx;
    }

    fn pushVal(self: *FnValidator, v: Val) ValidateError!void {
        try self.vals.append(self.arena, v);
        const height = math.cast(u32, self.vals.items.len) orelse
            return self.ec.fail(error.OutOfMemory, self.cur_offset, "operand stack too deep");
        if (height > self.max_stack) self.max_stack = height;
    }

    fn pushVals(self: *FnValidator, types: []const Valtype) ValidateError!void {
        for (types) |t| try self.pushVal(valOf(t));
    }

    fn popVal(self: *FnValidator) ValidateError!Val {
        const frame = self.ctrls.items[self.ctrls.items.len - 1];
        if (self.vals.items.len == frame.height) {
            if (frame.unreachable_code) return .unknown;
            return self.ec.fail(error.StackUnderflow, self.cur_offset, "stack underflow");
        }
        return self.vals.pop() orelse
            return self.ec.fail(error.StackUnderflow, self.cur_offset, "stack underflow");
    }

    fn popExpect(self: *FnValidator, expected: Val) ValidateError!void {
        const actual = try self.popVal();
        if (actual != .unknown and actual != expected)
            return self.ec.fail(error.TypeMismatch, self.cur_offset, "type mismatch");
    }

    fn popExpectType(self: *FnValidator, t: Valtype) ValidateError!void {
        try self.popExpect(valOf(t));
    }

    /// Checks the top `types.len` operands against `types` without consuming
    /// them. Reads past the frame height in unreachable code yield `unknown`,
    /// which matches any type.
    fn checkTopVals(self: *FnValidator, types: []const Valtype) ValidateError!void {
        const frame = self.ctrls.items[self.ctrls.items.len - 1];
        const avail = self.vals.items.len - @as(usize, frame.height);
        var i: usize = 0;
        while (i < types.len) : (i += 1) {
            if (i >= avail) {
                if (frame.unreachable_code) continue;
                return self.ec.fail(error.StackUnderflow, self.cur_offset, "stack underflow");
            }
            const actual = self.vals.items[self.vals.items.len - 1 - i];
            if (actual != .unknown and actual != valOf(types[types.len - 1 - i]))
                return self.ec.fail(error.TypeMismatch, self.cur_offset, "type mismatch");
        }
    }

    fn popVals(self: *FnValidator, types: []const Valtype) ValidateError!void {
        var i = types.len;
        while (i > 0) {
            i -= 1;
            try self.popExpectType(types[i]);
        }
    }

    fn markUnreachable(self: *FnValidator) void {
        const frame = &self.ctrls.items[self.ctrls.items.len - 1];
        self.vals.shrinkRetainingCapacity(frame.height);
        frame.unreachable_code = true;
    }

    fn pushCtrl(
        self: *FnValidator,
        kind: CtrlKind,
        params: []const Valtype,
        results: []const Valtype,
        target: u32,
        false_target: u32,
    ) ValidateError!void {
        if (self.ctrls.items.len >= nesting_limit)
            return self.ec.fail(error.NestingTooDeep, self.cur_offset, "nesting too deep");
        try self.ctrls.append(self.arena, .{
            .kind = kind,
            .params = params,
            .results = results,
            .height = @intCast(self.vals.items.len),
            .target = target,
            .false_target = false_target,
        });
        try self.pushVals(params);
    }

    fn popCtrl(self: *FnValidator) ValidateError!Ctrl {
        const frame = self.ctrls.items[self.ctrls.items.len - 1];
        try self.popVals(frame.results);
        if (self.vals.items.len != frame.height)
            return self.ec.fail(
                error.StackNotEmpty,
                self.cur_offset,
                "type mismatch: values remaining on stack at end of block",
            );
        self.ctrls.items.len -= 1;
        return frame;
    }

    fn resolveLabel(self: *FnValidator, depth: u32) ValidateError!Ctrl {
        if (@as(usize, depth) >= self.ctrls.items.len)
            return self.ec.fail(error.UnknownLabel, self.cur_offset, "unknown label");
        return self.ctrls.items[self.ctrls.items.len - 1 - @as(usize, depth)];
    }

    fn labelTypes(frame: Ctrl) []const Valtype {
        return if (frame.kind == .loop) frame.params else frame.results;
    }

    fn applySig(self: *FnValidator, op: Op) ValidateError!void {
        const sig = numSig(op) orelse return self.ec.fail(
            error.BadOpcode,
            self.cur_offset,
            "unknown numeric op",
        );
        if (sig.b) |b| try self.popExpectType(b);
        try self.popExpectType(sig.a);
        try self.pushVal(valOf(sig.r));
    }

    fn decodeBlockType(self: *FnValidator) ValidateError!BlockDef {
        if (self.cursor.pos >= self.cursor.bytes.len)
            return self.ec.fail(error.UnexpectedEnd, self.cursor.abs(), "unexpected end");
        const b = self.cursor.bytes[self.cursor.pos];
        switch (b) {
            0x40 => {
                self.cursor.pos += 1;
                return .{ .params = no_types, .results = no_types };
            },
            0x7F, 0x7E, 0x7D, 0x7C, 0x70 => {
                self.cursor.pos += 1;
                const vt = try valtypeFromByte(b, self.ec, self.cur_offset);
                return .{ .params = no_types, .results = singleSlice(vt) };
            },
            0x6F => {
                self.cursor.pos += 1;
                return self.ec.fail(
                    error.ExternRefUnsupported,
                    self.cur_offset,
                    "externref unsupported",
                );
            },
            0x7B => {
                self.cursor.pos += 1;
                return self.ec.fail(error.SimdUnsupported, self.cur_offset, "simd unsupported");
            },
            else => {},
        }
        const idx = try self.cursor.s33Leb();
        if (idx < 0) return self.ec.fail(error.BadBlockType, self.cur_offset, "invalid block type");
        const type_index: u64 = @intCast(idx);
        if (type_index >= self.outer.raw.types.len)
            return self.ec.fail(error.UnknownType, self.cur_offset, "unknown type");
        const ft = self.outer.raw.types[@intCast(idx)];
        return .{ .params = ft.params, .results = ft.results };
    }

    fn beginBlock(self: *FnValidator, off: u32, is_loop: bool) ValidateError!void {
        const bt = try self.decodeBlockType();
        try self.popVals(bt.params);
        const height: u32 = @intCast(self.vals.items.len);
        const next_pc: u32 = @intCast(self.code.items.len + 1);
        const arity = countOf(if (is_loop) bt.params else bt.results);
        const target = try self.addTarget(.{
            .pc = if (is_loop) next_pc else 0,
            .height = height,
            .arity = arity,
        });
        try self.pushCtrl(if (is_loop) .loop else .block, bt.params, bt.results, target, 0);
        const sig: BlockSig = .{
            .params_count = countOf(bt.params),
            .results_count = countOf(bt.results),
        };
        try self.emit(if (is_loop) .loop else .block, off, .{ .block = sig });
    }

    fn ifInstr(self: *FnValidator, off: u32) ValidateError!void {
        const bt = try self.decodeBlockType();
        try self.popExpect(.i32);
        try self.popVals(bt.params);
        const height: u32 = @intCast(self.vals.items.len);
        // The false path receives the block params; the label yields results.
        const false_target = try self.addTarget(.{
            .pc = 0,
            .height = height,
            .arity = countOf(bt.params),
        });
        const label_target = try self.addTarget(.{
            .pc = 0,
            .height = height,
            .arity = countOf(bt.results),
        });
        try self.pushCtrl(.if_x, bt.params, bt.results, label_target, false_target);
        try self.emit(.if_x, off, .{ .target = false_target });
    }

    fn elseInstr(self: *FnValidator, off: u32) ValidateError!void {
        const top = self.ctrls.items[self.ctrls.items.len - 1];
        if (top.kind != .if_x) return self.ec.fail(error.BadOpcode, off, "unexpected else");
        const frame = try self.popCtrl();
        const else_pc: u32 = @intCast(self.code.items.len);
        self.targets.items[frame.false_target].pc = else_pc + 1;
        try self.emit(.else_x, off, .{ .target = frame.target });
        try self.pushCtrl(.else_x, frame.params, frame.results, frame.target, 0);
    }

    fn endInstr(self: *FnValidator, off: u32) ValidateError!bool {
        const top = self.ctrls.items[self.ctrls.items.len - 1];
        if (top.kind == .if_x and !mem.eql(Valtype, top.params, top.results))
            return self.ec.fail(
                error.TypeMismatch,
                off,
                "if without else must have matching params and results",
            );
        const frame = try self.popCtrl();
        const end_pc: u32 = @intCast(self.code.items.len);
        try self.emit(.end, off, .none);
        const after_pc = end_pc + 1;
        if (frame.kind != .loop) self.targets.items[frame.target].pc = after_pc;
        if (frame.kind == .if_x) self.targets.items[frame.false_target].pc = after_pc;
        try self.pushVals(frame.results);
        return frame.kind == .func;
    }

    fn brInstr(self: *FnValidator, off: u32, conditional: bool) ValidateError!void {
        const depth = try self.cursor.u32Leb();
        const frame = try self.resolveLabel(depth);
        const types = labelTypes(frame);
        if (conditional) {
            try self.popExpect(.i32);
            try self.popVals(types);
            try self.pushVals(types);
            try self.emit(.br_if, off, .{ .target = frame.target });
        } else {
            try self.popVals(types);
            self.markUnreachable();
            try self.emit(.br, off, .{ .target = frame.target });
        }
    }

    fn brTableInstr(self: *FnValidator, off: u32) ValidateError!void {
        const count = try self.cursor.u32Leb();
        const remaining = self.cursor.bytes.len - self.cursor.pos;
        if (@as(u64, count) > remaining)
            return self.ec.fail(error.UnexpectedEnd, self.cursor.abs(), "unexpected end");
        const arms_pos = self.cursor.pos;
        var k: u32 = 0;
        while (k < count) : (k += 1) _ = try self.cursor.u32Leb();
        const default_depth = try self.cursor.u32Leb();
        const default_frame = try self.resolveLabel(default_depth);
        const default_types = labelTypes(default_frame);
        const end_pos = self.cursor.pos;
        self.cursor.pos = arms_pos;
        const start = math.cast(u32, self.br_table.items.len) orelse return error.OutOfMemory;
        try self.popExpect(.i32);
        k = 0;
        while (k < count) : (k += 1) {
            const depth = try self.cursor.u32Leb();
            const frame = try self.resolveLabel(depth);
            const types = labelTypes(frame);
            // Every label must match the default label's arity; differing
            // value types are only rejected where the stack is concrete.
            if (types.len != default_types.len)
                return self.ec.fail(error.TypeMismatch, off, "br_table labels must agree");
            try self.checkTopVals(types);
            try self.br_table.append(self.arena, frame.target);
        }
        self.cursor.pos = end_pos;
        try self.popVals(default_types);
        self.markUnreachable();
        try self.emit(.br_table, off, .{ .br_table = .{
            .start = start,
            .count = count,
            .default = default_frame.target,
        } });
    }

    fn returnInstr(self: *FnValidator, off: u32) ValidateError!void {
        try self.popVals(self.results);
        self.markUnreachable();
        try self.emit(.return_x, off, .none);
    }

    fn callInstr(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        if (idx >= self.outer.func_count) return self.ec.fail(
            error.UnknownFunc,
            off,
            "unknown function",
        );
        const ft = self.outer.func_types.items[idx];
        try self.popVals(ft.params);
        try self.pushVals(ft.results);
        try self.emit(.call, off, .{ .idx = idx });
    }

    fn callIndirectInstr(self: *FnValidator, off: u32) ValidateError!void {
        const type_idx = try self.cursor.u32Leb();
        const table_idx = try self.cursor.u32Leb();
        if (type_idx >= self.outer.raw.types.len) return self.ec.fail(
            error.UnknownType,
            off,
            "unknown type",
        );
        _ = try self.outer.tableAt(table_idx, self.ec, off);
        const ft = self.outer.raw.types[type_idx];
        try self.popExpect(.i32);
        try self.popVals(ft.params);
        try self.pushVals(ft.results);
        try self.emit(.call_indirect, off, .{ .call_indirect = .{
            .type_index = type_idx,
            .table_index = table_idx,
        } });
    }

    fn selectInstr(self: *FnValidator, off: u32) ValidateError!void {
        try self.popExpect(.i32);
        const t1 = try self.popVal();
        const t2 = try self.popVal();
        if (t1 != .unknown and !isNumber(t1))
            return self.ec.fail(error.TypeMismatch, off, "type mismatch");
        if (t2 != .unknown and !isNumber(t2))
            return self.ec.fail(error.TypeMismatch, off, "type mismatch");
        if (t1 != .unknown and t2 != .unknown and t1 != t2)
            return self.ec.fail(error.TypeMismatch, off, "type mismatch");
        const result: Val = if (t1 != .unknown) t1 else t2;
        try self.pushVal(result);
        try self.emit(.select, off, .none);
    }

    fn selectTypedInstr(self: *FnValidator, off: u32) ValidateError!void {
        const count = try self.cursor.u32Leb();
        if (count != 1) return self.ec.fail(error.TypeMismatch, off, "invalid result arity");
        const tb = try self.cursor.byte();
        const vt = try valtypeFromByte(tb, self.ec, off);
        try self.popExpect(.i32);
        try self.popExpectType(vt);
        try self.popExpectType(vt);
        try self.pushVal(valOf(vt));
        try self.emit(.select_t, off, .none);
    }

    fn localType(self: *FnValidator, idx: u32) ?Valtype {
        const param_count = countOf(self.params);
        if (idx < param_count) return self.params[idx];
        var rem = idx - param_count;
        for (self.decls) |ld| {
            if (rem < ld.count) return ld.valtype;
            rem -= ld.count;
        }
        return null;
    }

    fn localGet(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        const t = self.localType(idx) orelse return self.ec.fail(
            error.UnknownLocal,
            off,
            "unknown local",
        );
        try self.pushVal(valOf(t));
        try self.emit(.local_get, off, .{ .idx = idx });
    }

    fn localSet(self: *FnValidator, off: u32, tee: bool) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        const t = self.localType(idx) orelse return self.ec.fail(
            error.UnknownLocal,
            off,
            "unknown local",
        );
        try self.popExpectType(t);
        if (tee) try self.pushVal(valOf(t));
        try self.emit(if (tee) .local_tee else .local_set, off, .{ .idx = idx });
    }

    fn globalGet(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        if (@as(usize, idx) >= self.outer.global_types.items.len)
            return self.ec.fail(error.UnknownGlobal, off, "unknown global");
        const gt = self.outer.global_types.items[idx];
        try self.pushVal(valOf(gt.valtype));
        try self.emit(.global_get, off, .{ .idx = idx });
    }

    fn globalSet(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        if (@as(usize, idx) >= self.outer.global_types.items.len)
            return self.ec.fail(error.UnknownGlobal, off, "unknown global");
        const gt = self.outer.global_types.items[idx];
        if (!gt.mutable) return self.ec.fail(error.ImmutableGlobal, off, "global is immutable");
        try self.popExpectType(gt.valtype);
        try self.emit(.global_set, off, .{ .idx = idx });
    }

    fn tableGet(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        _ = try self.outer.tableAt(idx, self.ec, off);
        try self.popExpectType(.i32);
        try self.pushVal(.funcref);
        try self.emit(.table_get, off, .{ .idx = idx });
    }

    fn tableSet(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        _ = try self.outer.tableAt(idx, self.ec, off);
        try self.popExpectType(.funcref);
        try self.popExpectType(.i32);
        try self.emit(.table_set, off, .{ .idx = idx });
    }

    fn decodeMemArg(self: *FnValidator) ValidateError!MemArg {
        // Core 2.0 memarg has no multi-memory flag: the first u32 is the
        // alignment. Flags 0x40..0x7F fail the natural-alignment check; 0x80
        // and up are malformed memop flags, as wasm-tools wasm2 reports.
        const alignment = try self.cursor.u32Leb();
        if (alignment >= 0x80) return self.ec.fail(
            error.BadMemArg,
            self.cur_offset,
            "reserved memarg flags",
        );
        const offset = try self.cursor.u32Leb();
        return .{ .offset = offset, .alignment = alignment };
    }

    fn memoryInstr(self: *FnValidator, off: u32, b: u8) ValidateError!void {
        const spec = mem_ops[b - 0x28];
        const ma = try self.decodeMemArg();
        _ = try self.outer.memoryAt(0, self.ec, off);
        if (ma.alignment > spec.natural)
            return self.ec.fail(
                error.BadAlignment,
                off,
                "alignment must not be larger than natural",
            );
        if (spec.store) {
            try self.popExpectType(spec.vtype);
            try self.popExpectType(.i32);
        } else {
            try self.popExpectType(.i32);
            try self.pushVal(valOf(spec.vtype));
        }
        try self.emit(spec.op, off, .{ .memarg = ma });
    }

    /// memory.size and memory.grow take a single reserved zero byte in Core
    /// 2.0, not a u32 LEB index. An overlong zero (80 00) is not zero.
    fn reservedZeroByte(self: *FnValidator, off: u32) ValidateError!void {
        if (try self.cursor.byte() != 0) return self.ec.fail(
            error.BadMemoryIndex,
            off,
            "zero byte expected",
        );
    }

    fn memorySize(self: *FnValidator, off: u32) ValidateError!void {
        try self.reservedZeroByte(off);
        _ = try self.outer.memoryAt(0, self.ec, off);
        try self.pushVal(.i32);
        try self.emit(.memory_size, off, .none);
    }

    fn memoryGrow(self: *FnValidator, off: u32) ValidateError!void {
        try self.reservedZeroByte(off);
        _ = try self.outer.memoryAt(0, self.ec, off);
        try self.popExpectType(.i32);
        try self.pushVal(.i32);
        try self.emit(.memory_grow, off, .none);
    }

    fn i32Const(self: *FnValidator, off: u32) ValidateError!void {
        const v = try self.cursor.s32Leb();
        try self.pushVal(.i32);
        try self.emit(.i32_const, off, .{ .i32 = v });
    }

    fn i64Const(self: *FnValidator, off: u32) ValidateError!void {
        const v = try self.cursor.s64Leb();
        try self.pushVal(.i64);
        try self.emit(.i64_const, off, .{ .i64 = v });
    }

    fn f32Const(self: *FnValidator, off: u32) ValidateError!void {
        const bits = try self.cursor.fixedU32();
        try self.pushVal(.f32);
        try self.emit(.f32_const, off, .{ .f32 = bits });
    }

    fn f64Const(self: *FnValidator, off: u32) ValidateError!void {
        const bits = try self.cursor.fixedU64();
        try self.pushVal(.f64);
        try self.emit(.f64_const, off, .{ .f64 = bits });
    }

    fn refNull(self: *FnValidator, off: u32) ValidateError!void {
        const rt = try self.cursor.byte();
        switch (rt) {
            0x70 => {},
            0x6F => return self.ec.fail(error.ExternRefUnsupported, off, "externref unsupported"),
            else => return self.ec.fail(error.BadValtype, off, "invalid reference type"),
        }
        try self.pushVal(.funcref);
        try self.emit(.ref_null, off, .none);
    }

    fn refIsNull(self: *FnValidator, off: u32) ValidateError!void {
        const v = try self.popVal();
        if (v != .unknown and v != .funcref) return self.ec.fail(
            error.TypeMismatch,
            off,
            "type mismatch",
        );
        try self.pushVal(.i32);
        try self.emit(.ref_is_null, off, .none);
    }

    fn refFunc(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        if (idx >= self.outer.func_count) return self.ec.fail(
            error.UnknownFunc,
            off,
            "unknown function",
        );
        if (!self.outer.declared[idx])
            return self.ec.fail(error.TypeMismatch, off, "undeclared function reference");
        try self.pushVal(.funcref);
        try self.emit(.ref_func, off, .{ .idx = idx });
    }

    fn miscInstr(self: *FnValidator, off: u32) ValidateError!void {
        const sub = try self.cursor.u32Leb();
        switch (sub) {
            0...7 => {
                const op = trunc_sat_ops[@intCast(sub)];
                try self.applySig(op);
                try self.emit(op, off, .none);
            },
            8 => try self.memoryInit(off),
            9 => try self.dataDrop(off),
            10 => try self.memoryCopy(off),
            11 => try self.memoryFill(off),
            12 => try self.tableInit(off),
            13 => try self.elemDrop(off),
            14 => try self.tableCopy(off),
            15 => try self.tableGrow(off),
            16 => try self.tableSize(off),
            17 => try self.tableFill(off),
            else => return self.ec.fail(error.BadOpcode, off, "unknown 0xFC opcode"),
        }
    }

    fn pop3i32(self: *FnValidator) ValidateError!void {
        try self.popExpectType(.i32);
        try self.popExpectType(.i32);
        try self.popExpectType(.i32);
    }

    fn memoryInit(self: *FnValidator, off: u32) ValidateError!void {
        const data_idx = try self.cursor.u32Leb();
        try self.reservedZeroByte(off);
        _ = try self.outer.memoryAt(0, self.ec, off);
        try self.outer.requireData(data_idx, self.ec, off);
        try self.pop3i32();
        try self.emit(.memory_init, off, .{ .misc = .{ .a = data_idx, .b = 0 } });
    }

    fn dataDrop(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        try self.outer.requireData(idx, self.ec, off);
        try self.emit(.data_drop, off, .{ .idx = idx });
    }

    fn memoryCopy(self: *FnValidator, off: u32) ValidateError!void {
        try self.reservedZeroByte(off);
        try self.reservedZeroByte(off);
        _ = try self.outer.memoryAt(0, self.ec, off);
        try self.pop3i32();
        try self.emit(.memory_copy, off, .{ .misc = .{ .a = 0, .b = 0 } });
    }

    fn memoryFill(self: *FnValidator, off: u32) ValidateError!void {
        try self.reservedZeroByte(off);
        _ = try self.outer.memoryAt(0, self.ec, off);
        try self.pop3i32();
        try self.emit(.memory_fill, off, .{ .misc = .{ .a = 0, .b = 0 } });
    }

    fn tableInit(self: *FnValidator, off: u32) ValidateError!void {
        const elem_idx = try self.cursor.u32Leb();
        const table_idx = try self.cursor.u32Leb();
        const tt = try self.outer.tableAt(table_idx, self.ec, off);
        try self.outer.requireElem(elem_idx, self.ec, off);
        const et = self.outer.elem_types.items[elem_idx];
        if (et != tt.elem) return self.ec.fail(error.TypeMismatch, off, "element type mismatch");
        try self.pop3i32();
        try self.emit(.table_init, off, .{ .misc = .{ .a = elem_idx, .b = table_idx } });
    }

    fn elemDrop(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        try self.outer.requireElem(idx, self.ec, off);
        try self.emit(.elem_drop, off, .{ .idx = idx });
    }

    fn tableCopy(self: *FnValidator, off: u32) ValidateError!void {
        const dst = try self.cursor.u32Leb();
        const src = try self.cursor.u32Leb();
        const dt = try self.outer.tableAt(dst, self.ec, off);
        const st = try self.outer.tableAt(src, self.ec, off);
        if (dt.elem != st.elem) return self.ec.fail(
            error.TypeMismatch,
            off,
            "element type mismatch",
        );
        try self.pop3i32();
        try self.emit(.table_copy, off, .{ .misc = .{ .a = dst, .b = src } });
    }

    fn tableGrow(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        _ = try self.outer.tableAt(idx, self.ec, off);
        try self.popExpectType(.i32);
        try self.popExpectType(.funcref);
        try self.pushVal(.i32);
        try self.emit(.table_grow, off, .{ .misc = .{ .a = idx, .b = 0 } });
    }

    fn tableSize(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        _ = try self.outer.tableAt(idx, self.ec, off);
        try self.pushVal(.i32);
        try self.emit(.table_size, off, .{ .idx = idx });
    }

    fn tableFill(self: *FnValidator, off: u32) ValidateError!void {
        const idx = try self.cursor.u32Leb();
        _ = try self.outer.tableAt(idx, self.ec, off);
        try self.popExpectType(.i32);
        try self.popExpectType(.funcref);
        try self.popExpectType(.i32);
        try self.emit(.table_fill, off, .{ .misc = .{ .a = idx, .b = 0 } });
    }
};

fn skipLeb(bytes: []const u8, start: usize, max: usize) ?usize {
    var pos = start;
    var i: usize = 0;
    while (i < max) : (i += 1) {
        if (pos >= bytes.len) return null;
        const b = bytes[pos];
        pos += 1;
        if ((b & 0x80) == 0) return pos;
    }
    return null;
}

fn skipBytes(bytes: []const u8, start: usize, n: usize) ?usize {
    if (bytes.len - start < n) return null;
    return start + n;
}

const ScannedU32 = struct { value: u32, next: usize };

fn scanU32(bytes: []const u8, start: usize) ?ScannedU32 {
    var pos = start;
    var result: u32 = 0;
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        if (pos >= bytes.len) return null;
        const b = bytes[pos];
        pos += 1;
        if (i == 4) {
            if ((b & 0xF0) != 0) return null;
            result |= @as(u32, b) << 28;
            return .{ .value = result, .next = pos };
        }
        const shift: u5 = @intCast(i * 7);
        result |= @as(u32, b & 0x7F) << shift;
        if ((b & 0x80) == 0) return .{ .value = result, .next = pos };
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests

const Arena = std.heap.ArenaAllocator;
fn emptyRaw() RawModule.RawModule {
    return .{
        .bytes = &.{},
        .types = &.{},
        .imports = &.{},
        .func_type_indices = &.{},
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &.{},
        .data = &.{},
        .data_count = null,
        .import_func_count = 0,
        .section_offsets = .empty,
    };
}

fn testCode(body: []const u8) RawModule.CodeEntry {
    return .{ .locals = &.{}, .body = body, .body_offset = 0, .size_offset = 0, .end_offset = 0 };
}

fn codeWithLocals(body: []const u8, locals: []const RawModule.LocalDecl) RawModule.CodeEntry {
    return .{ .locals = locals, .body = body, .body_offset = 0, .size_offset = 0, .end_offset = 0 };
}

fn constExpr(bytes: []const u8) RawModule.ConstExpr {
    return .{ .offset = 0, .bytes = bytes };
}

fn expectBodyError(expected: ValidateError, ft: FuncType, body: []const u8) !void {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    var raw = emptyRaw();
    const types = [_]FuncType{ft};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{testCode(body)};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    try testing.expectError(expected, validate(arena_state.allocator(), &raw, null));
}

fn validateOne(arena: Allocator, ft: FuncType, body: []const u8) ValidateError!ValidatedModule {
    var raw = emptyRaw();
    const types = [_]FuncType{ft};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{testCode(body)};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    return validate(arena, &raw, null);
}

test "valid function decodes instructions with absolute offsets" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    var raw = emptyRaw();
    const types = [_]FuncType{.{ .params = &.{}, .results = &.{.i32} }};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{.{
        .locals = &.{},
        .body = "\x41\x2a\x0b",
        .body_offset = 10,
        .size_offset = 0,
        .end_offset = 12,
    }};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    const vm = try validate(arena_state.allocator(), &raw, null);
    try testing.expectEqual(@as(usize, 1), vm.funcs.len);
    const f = vm.funcs[0];
    try testing.expectEqual(@as(usize, 2), f.code.len);
    try testing.expectEqual(Op.i32_const, f.code[0].op);
    try testing.expectEqual(@as(u32, 10), f.code[0].offset);
    try testing.expectEqual(@as(i32, 42), f.code[0].imm.i32);
    try testing.expectEqual(Op.end, f.code[1].op);
    try testing.expectEqual(@as(u32, 12), f.code[1].offset);
    try testing.expectEqual(@as(u32, 0), f.local_count);
    try testing.expectEqual(@as(u32, 1), f.max_stack);
    try testing.expectEqual(@as(u32, 10), f.body_offset);
    try testing.expectEqual(@as(u32, 0), f.param_count);
    try testing.expectEqual(@as(u32, 1), f.result_count);
    try testing.expectEqual(@as(usize, 1), vm.func_types.len);
    try testing.expectEqual(@as(u32, 1), vm.funcs[0].targets[0].arity);
    try testing.expectEqual(@as(u32, 2), vm.funcs[0].targets[0].pc);
}

test "body type errors: mismatch, underflow, stack not empty" {
    const vi: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    try expectBodyError(error.TypeMismatch, vi, "\x42\x01\x0b");
    try expectBodyError(error.StackUnderflow, vv, "\x6a\x0b");
    try expectBodyError(error.StackNotEmpty, vi, "\x41\x01\x41\x02\x0b");
    try expectBodyError(error.UnexpectedEnd, vi, "\x41\x01");
}

test "unreachable polymorphism" {
    const vi: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const vm = try validateOne(arena_state.allocator(), vi, "\x00\x0b");
    try testing.expectEqual(@as(usize, 2), vm.funcs[0].code.len);
    try expectBodyError(error.TypeMismatch, vi, "\x00\x42\x00\x0b");
    try expectBodyError(error.TypeMismatch, vi, "\x00\x41\x01\x42\x02\x0b");
}

test "locals and local limits" {
    const vi: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try validateOne(arena, vi, "\x20\x00\x0b");
    try testing.expectEqual(@as(u32, 1), vm.funcs[0].local_count);
    try expectBodyError(error.UnknownLocal, vi, "\x20\x01\x0b");
    try expectBodyError(error.UnknownLabel, vi, "\x0c\x01\x0b");

    // 1 param + declared local of i64.
    var raw = emptyRaw();
    const types = [_]FuncType{vi};
    const funcs = [_]u32{0};
    const locals = [_]RawModule.LocalDecl{.{ .count = 1, .valtype = .i64 }};
    const codes = [_]RawModule.CodeEntry{codeWithLocals("\x20\x01\x1a\x20\x00\x0b", &locals)};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    const vm2 = try validate(arena, &raw, null);
    try testing.expectEqual(@as(u32, 2), vm2.funcs[0].local_count);
    try testing.expectEqual(Op.local_get, vm2.funcs[0].code[2].op);

    // Param plus 0xFFFFFFFF locals overflows the u32 local count.
    const too_many = [_]RawModule.LocalDecl{.{ .count = 0xFFFF_FFFF, .valtype = .i32 }};
    const codes2 = [_]RawModule.CodeEntry{codeWithLocals("\x0b", &too_many)};
    const vv: FuncType = .{ .params = &.{.i32}, .results = &.{} };
    const types2 = [_]FuncType{vv};
    raw.types = &types2;
    raw.codes = &codes2;
    try testing.expectError(error.TooManyLocals, validate(arena, &raw, null));
}

test "globals: get, set, mutability, bounds" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vi: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };

    var raw = emptyRaw();
    const types = [_]FuncType{ vi, vv };
    const gtypes = [_]GlobalType{
        .{ .valtype = .i32, .mutable = false },
        .{ .valtype = .i32, .mutable = true },
    };
    const gdefs = [_]RawModule.GlobalDef{
        .{ .type = gtypes[0], .init = constExpr("\x41\x05\x0b") },
        .{ .type = gtypes[1], .init = constExpr("\x41\x06\x0b") },
    };
    const ftypes = [_]u32{ 0, 0 };
    const codes = [_]RawModule.CodeEntry{
        testCode("\x23\x00\x0b"),
        testCode("\x23\x01\x0b"),
    };
    raw.types = &types;
    raw.globals = &gdefs;
    raw.func_type_indices = &ftypes;
    raw.codes = &codes;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(@as(usize, 2), vm.global_types.len);
    try testing.expectEqual(@as(usize, 2), vm.globals.len);
    try testing.expectEqual(@as(i32, 5), vm.globals[0].init[0].i32);
    try testing.expectEqual(Op.global_get, vm.funcs[1].code[0].op);

    // Setting the immutable global fails; setting the mutable one requires
    // the value type on the stack.
    const ftypes_bad = [_]u32{0};
    raw.func_type_indices = &ftypes_bad;
    const codes_bad = [_]RawModule.CodeEntry{testCode("\x41\x01\x24\x00\x0b")};
    raw.codes = &codes_bad;
    try testing.expectError(error.ImmutableGlobal, validate(arena, &raw, null));
    const codes_mut = [_]RawModule.CodeEntry{testCode("\x41\x01\x24\x01\x41\x00\x0b")};
    raw.codes = &codes_mut;
    _ = try validate(arena, &raw, null);

    // Unknown global index.
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x23\x05\x0b")};
    try testing.expectError(error.UnknownGlobal, validate(arena, &raw, null));

    // Imported immutable global is readable from a constant expression.
    var raw2 = emptyRaw();
    const imports = [_]RawModule.ImportEntry{.{
        .module = "m",
        .name = "g",
        .desc = .{ .global = .{ .valtype = .i32, .mutable = false } },
        .offset = 0,
    }};
    const gdefs2 = [_]RawModule.GlobalDef{.{
        .type = .{ .valtype = .i32, .mutable = false },
        .init = constExpr("\x23\x00\x0b"),
    }};
    raw2.imports = &imports;
    raw2.globals = &gdefs2;
    const vm2 = try validate(arena, &raw2, null);
    try testing.expectEqual(@as(usize, 2), vm2.global_types.len);
    try testing.expect(vm2.globals[0].init[0] == .global_get);
    try testing.expectEqual(@as(u32, 0), vm2.globals[0].init[0].global_get);
}

test "constant expression restrictions and extended const" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Extended const i32 add/sub/mul.
    var raw = emptyRaw();
    const gdefs = [_]RawModule.GlobalDef{
        .{
            .type = .{ .valtype = .i32, .mutable = false },
            .init = constExpr("\x41\x02\x41\x03\x6a\x0b"),
        },
        .{
            .type = .{ .valtype = .i64, .mutable = false },
            .init = constExpr("\x42\x02\x42\x03\x7e\x0b"),
        },
        .{
            .type = .{ .valtype = .funcref, .mutable = false },
            .init = constExpr("\xd0\x70\x0b"),
        },
    };
    raw.globals = &gdefs;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(@as(usize, 3), vm.globals[0].init.len);
    try testing.expectEqual(@as(i32, 2), vm.globals[0].init[0].i32);
    try testing.expectEqual(@as(i32, 3), vm.globals[0].init[1].i32);
    try testing.expect(vm.globals[0].init[2] == .i32_add);
    try testing.expectEqual(@as(usize, 3), vm.globals[1].init.len);
    try testing.expect(vm.globals[1].init[2] == .i64_mul);
    try testing.expect(vm.globals[2].init[0] == .ref_null);
}

test "constant expression failures" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { bytes: []const u8, ty: Valtype, err: ValidateError }{
        .{ .bytes = "\x42\x01\x0b", .ty = .i32, .err = error.TypeMismatch },
        .{ .bytes = "\x45\x0b", .ty = .i32, .err = error.BadConstExpr },
        .{ .bytes = "\xd0\x6f\x0b", .ty = .funcref, .err = error.ExternRefUnsupported },
        .{ .bytes = "\xd2\x00\x0b", .ty = .funcref, .err = error.UnknownFunc },
        .{ .bytes = "\xd2\x09\x0b", .ty = .funcref, .err = error.UnknownFunc },
        .{ .bytes = "\x23\x00\x0b", .ty = .i32, .err = error.UnknownGlobal },
        .{ .bytes = "\x0b", .ty = .i32, .err = error.TypeMismatch },
        .{ .bytes = "\x41\x01\x41\x02\x0b", .ty = .i32, .err = error.TypeMismatch },
    };
    for (cases) |case| {
        var raw = emptyRaw();
        const gdefs = [_]RawModule.GlobalDef{.{
            .type = .{ .valtype = case.ty, .mutable = false },
            .init = constExpr(case.bytes),
        }};
        raw.globals = &gdefs;
        try testing.expectError(case.err, validate(arena, &raw, null));
    }
}

test "constant expression ref.func requires declaration and mutable import rejects" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Declared through an element segment.
    var raw = emptyRaw();
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    const types = [_]FuncType{vv};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{testCode("\x0b")};
    const elems = [_]RawModule.ElemSegment{.{
        .mode = .declarative,
        .table_index = 0,
        .offset = null,
        .elem_type = .funcref,
        .init = .{ .funcs = &.{0} },
        .offset_bytes = 0,
    }};
    const gdefs = [_]RawModule.GlobalDef{.{
        .type = .{ .valtype = .funcref, .mutable = false },
        .init = constExpr("\xd2\x00\x0b"),
    }};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    raw.elements = &elems;
    raw.globals = &gdefs;
    const vm = try validate(arena, &raw, null);
    try testing.expect(vm.globals[0].init[0] == .ref_func);
    try testing.expectEqual(@as(u32, 0), vm.globals[0].init[0].ref_func);
    try testing.expect(vm.elem_inits[0][0] == .func);
    try testing.expectEqual(@as(u32, 0), vm.elem_inits[0][0].func);

    // Mutable imported global cannot initialize a global.
    var raw2 = emptyRaw();
    const imports = [_]RawModule.ImportEntry{.{
        .module = "m",
        .name = "g",
        .desc = .{ .global = .{ .valtype = .i32, .mutable = true } },
        .offset = 0,
    }};
    const gdefs2 = [_]RawModule.GlobalDef{.{
        .type = .{ .valtype = .i32, .mutable = false },
        .init = constExpr("\x23\x00\x0b"),
    }};
    raw2.imports = &imports;
    raw2.globals = &gdefs2;
    try testing.expectError(error.ImmutableGlobal, validate(arena, &raw2, null));

    // A defined global is not in scope for constant expressions.
    var raw3 = emptyRaw();
    const gdefs3 = [_]RawModule.GlobalDef{
        .{ .type = .{ .valtype = .i32, .mutable = false }, .init = constExpr("\x41\x00\x0b") },
        .{ .type = .{ .valtype = .i32, .mutable = false }, .init = constExpr("\x23\x00\x0b") },
    };
    raw3.globals = &gdefs3;
    try testing.expectError(error.UnknownGlobal, validate(arena, &raw3, null));
}

test "limits, memories, and tables" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bad_limits = [_]RawModule.MemoryType{
        .{ .limits = .{ .min = 1, .max = 0 } },
        .{ .limits = .{ .min = 1, .max = 65537 } },
        .{ .limits = .{ .min = 65537, .max = null } },
    };
    for (bad_limits) |mt| {
        var raw = emptyRaw();
        const mems = [_]RawModule.MemoryType{mt};
        raw.memories = &mems;
        try testing.expectError(error.BadLimits, validate(arena, &raw, null));
    }

    // Valid memory and table.
    var raw = emptyRaw();
    const mems = [_]RawModule.MemoryType{.{ .limits = .{ .min = 1, .max = 2 } }};
    const tables = [_]TableType{.{ .elem = .funcref, .limits = .{ .min = 1, .max = 4 } }};
    raw.memories = &mems;
    raw.tables = &tables;
    const vm = try validate(arena, &raw, null);
    try testing.expect(vm.has_memory);
    try testing.expect(vm.has_table);

    // Multiple memories and multiple tables.
    const mems2 = [_]RawModule.MemoryType{
        .{ .limits = .{ .min = 0, .max = null } },
        .{ .limits = .{ .min = 0, .max = null } },
    };
    raw.memories = &mems2;
    try testing.expectError(error.MultipleMemories, validate(arena, &raw, null));

    raw.memories = &mems;
    const tables2 = [_]TableType{
        .{ .elem = .funcref, .limits = .{ .min = 0, .max = null } },
        .{ .elem = .funcref, .limits = .{ .min = 0, .max = null } },
    };
    raw.tables = &tables2;
    try testing.expectError(error.MultiTableUnsupported, validate(arena, &raw, null));

    raw.tables = &tables;
    const bad_table = [_]TableType{.{ .elem = .funcref, .limits = .{ .min = 2, .max = 1 } }};
    raw.tables = &bad_table;
    try testing.expectError(error.BadLimits, validate(arena, &raw, null));
}

test "exports, duplicate names, and start" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    const vp: FuncType = .{ .params = &.{.i32}, .results = &.{} };

    var raw = emptyRaw();
    const types = [_]FuncType{ vv, vp };
    const funcs = [_]u32{ 0, 1 };
    const codes = [_]RawModule.CodeEntry{ testCode("\x0b"), testCode("\x0b") };
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;

    const exports_ok = [_]RawModule.ExportEntry{
        .{ .name = "a", .kind = .func, .index = 0, .offset = 1 },
        .{ .name = "b", .kind = .func, .index = 1, .offset = 2 },
    };
    raw.exports = &exports_ok;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(@as(usize, 2), vm.funcs.len);

    const exports_dup = [_]RawModule.ExportEntry{
        .{ .name = "a", .kind = .func, .index = 0, .offset = 1 },
        .{ .name = "a", .kind = .func, .index = 1, .offset = 2 },
    };
    raw.exports = &exports_dup;
    try testing.expectError(error.TypeMismatch, validate(arena, &raw, null));

    const exports_oob = [_]RawModule.ExportEntry{.{
        .name = "a",
        .kind = .func,
        .index = 2,
        .offset = 1,
    }};
    raw.exports = &exports_oob;
    try testing.expectError(error.UnknownFunc, validate(arena, &raw, null));

    raw.exports = &.{};
    const exports_mem = [_]RawModule.ExportEntry{.{
        .name = "m",
        .kind = .memory,
        .index = 0,
        .offset = 1,
    }};
    raw.exports = &exports_mem;
    try testing.expectError(error.UnknownMemory, validate(arena, &raw, null));
    const exports_tab = [_]RawModule.ExportEntry{.{
        .name = "t",
        .kind = .table,
        .index = 0,
        .offset = 1,
    }};
    raw.exports = &exports_tab;
    try testing.expectError(error.UnknownTable, validate(arena, &raw, null));
    const exports_glob = [_]RawModule.ExportEntry{.{
        .name = "g",
        .kind = .global,
        .index = 0,
        .offset = 1,
    }};
    raw.exports = &exports_glob;
    try testing.expectError(error.UnknownGlobal, validate(arena, &raw, null));

    raw.exports = &.{};
    raw.start = 0;
    _ = try validate(arena, &raw, null);
    raw.start = 2;
    try testing.expectError(error.UnknownFunc, validate(arena, &raw, null));
    raw.start = 1;
    try testing.expectError(error.TypeMismatch, validate(arena, &raw, null));
}

test "element and data segments" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };

    var raw = emptyRaw();
    const types = [_]FuncType{vv};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{testCode("\x0b")};
    const tables = [_]TableType{.{ .elem = .funcref, .limits = .{ .min = 1, .max = 1 } }};
    const mems = [_]RawModule.MemoryType{.{ .limits = .{ .min = 1, .max = 1 } }};
    const elems = [_]RawModule.ElemSegment{.{
        .mode = .active,
        .table_index = 0,
        .offset = constExpr("\x41\x00\x0b"),
        .elem_type = .funcref,
        .init = .{ .funcs = &.{0} },
        .offset_bytes = 0,
    }};
    const data = [_]RawModule.DataSegment{.{
        .mode = .active,
        .memory_index = 0,
        .offset = constExpr("\x41\x00\x0b"),
        .bytes = "hi",
        .offset_bytes = 0,
    }};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    raw.tables = &tables;
    raw.memories = &mems;
    raw.elements = &elems;
    raw.data = &data;
    raw.data_count = 1;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(@as(usize, 1), vm.elem_offsets.len);
    try testing.expectEqual(@as(usize, 1), vm.elem_offsets[0].?.len);
    try testing.expectEqual(@as(usize, 1), vm.elem_inits[0].len);
    try testing.expect(vm.elem_inits[0][0] == .func);
    try testing.expectEqual(@as(u32, 0), vm.elem_inits[0][0].func);
    try testing.expectEqual(@as(usize, 1), vm.data_offsets.len);
    try testing.expectEqual(@as(u32, 1), vm.data_count);

    // Active offset must be i32.
    const elems_bad = [_]RawModule.ElemSegment{.{
        .mode = .active,
        .table_index = 0,
        .offset = constExpr("\x42\x00\x0b"),
        .elem_type = .funcref,
        .init = .{ .funcs = &.{0} },
        .offset_bytes = 0,
    }};
    raw.elements = &elems_bad;
    try testing.expectError(error.TypeMismatch, validate(arena, &raw, null));

    // Unknown table / memory index.
    const elems_tab = [_]RawModule.ElemSegment{.{
        .mode = .active,
        .table_index = 1,
        .offset = constExpr("\x41\x00\x0b"),
        .elem_type = .funcref,
        .init = .{ .funcs = &.{0} },
        .offset_bytes = 0,
    }};
    raw.elements = &elems_tab;
    try testing.expectError(error.UnknownTable, validate(arena, &raw, null));

    raw.elements = &elems;
    const data_mem = [_]RawModule.DataSegment{.{
        .mode = .active,
        .memory_index = 1,
        .offset = constExpr("\x41\x00\x0b"),
        .bytes = "hi",
        .offset_bytes = 0,
    }};
    raw.data = &data_mem;
    try testing.expectError(error.UnknownMemory, validate(arena, &raw, null));

    // Passive element segment: null offset, expression init.
    raw.data = &data;
    const exprs = [_]RawModule.ConstExpr{constExpr("\xd0\x70\x0b")};
    const elems_passive = [_]RawModule.ElemSegment{.{
        .mode = .passive,
        .table_index = 0,
        .offset = null,
        .elem_type = .funcref,
        .init = .{ .exprs = &exprs },
        .offset_bytes = 0,
    }};
    raw.elements = &elems_passive;
    const vm2 = try validate(arena, &raw, null);
    try testing.expect(vm2.elem_offsets[0] == null);
    try testing.expect(vm2.elem_inits[0][0] == .null_ref);

    // Unknown function in funcs list.
    const elems_bad_func = [_]RawModule.ElemSegment{.{
        .mode = .declarative,
        .table_index = 0,
        .offset = null,
        .elem_type = .funcref,
        .init = .{ .funcs = &.{7} },
        .offset_bytes = 0,
    }};
    raw.elements = &elems_bad_func;
    try testing.expectError(error.UnknownFunc, validate(arena, &raw, null));
}

test "branch targets for block, br, and function label" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vi: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    const vm = try validateOne(arena, vi, "\x02\x7f\x41\x07\x0c\x00\x0b\x0b");
    const f = vm.funcs[0];
    // code: 0 block, 1 i32.const, 2 br, 3 end(block), 4 end(func)
    try testing.expectEqual(@as(usize, 5), f.code.len);
    try testing.expectEqual(Op.block, f.code[0].op);
    try testing.expectEqual(@as(u32, 1), f.code[2].imm.target);
    try testing.expectEqual(Target{ .pc = 4, .height = 0, .arity = 1 }, f.targets[1]);
    try testing.expectEqual(Target{ .pc = 5, .height = 0, .arity = 1 }, f.targets[0]);
    try testing.expectEqual(@as(usize, 2), f.targets.len);

    // br to function label at the top of the body.
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    const vm2 = try validateOne(arena, vv, "\x0c\x00\x0b");
    const g = vm2.funcs[0];
    try testing.expectEqual(Op.br, g.code[0].op);
    try testing.expectEqual(@as(u32, 0), g.code[0].imm.target);
    try testing.expectEqual(Target{ .pc = 2, .height = 0, .arity = 0 }, g.targets[0]);

    try expectBodyError(error.StackUnderflow, vi, "\x0c\x00\x0b");
}

test "if/else target resolution" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ft: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    const vm = try validateOne(arena, ft, "\x20\x00\x04\x7f\x41\x01\x05\x41\x02\x0b\x0b");
    const f = vm.funcs[0];
    // code: 0 local.get, 1 if, 2 i32.const, 3 else, 4 i32.const, 5 end, 6 end
    try testing.expectEqual(@as(usize, 7), f.code.len);
    try testing.expectEqual(Op.if_x, f.code[1].op);
    const false_target = f.code[1].imm.target;
    try testing.expectEqual(Op.else_x, f.code[3].op);
    const else_target = f.code[3].imm.target;
    try testing.expectEqual(Target{ .pc = 4, .height = 0, .arity = 0 }, f.targets[false_target]);
    try testing.expectEqual(Target{ .pc = 6, .height = 0, .arity = 1 }, f.targets[else_target]);
    try testing.expectEqual(Target{ .pc = 7, .height = 0, .arity = 1 }, f.targets[0]);

    // if without else: results must equal params.
    const if_no_else: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    try expectBodyError(error.TypeMismatch, if_no_else, "\x41\x01\x04\x7f\x41\x02\x0b\x0b");
    // else without if.
    try expectBodyError(error.BadOpcode, .{ .params = &.{}, .results = &.{} }, "\x05\x0b");
    // if without else with matching types is valid.
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    const vm2 = try validateOne(arena, vv, "\x41\x01\x04\x40\x0b\x0b");
    const g = vm2.funcs[0];
    // code: 0 i32.const, 1 if, 2 end(if), 3 end(func)
    const ft_idx = g.code[1].imm.target;
    try testing.expectEqual(Target{ .pc = 3, .height = 0, .arity = 0 }, g.targets[ft_idx]);
}

test "loop target points at body start with param arity" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // type 0: (i32) -> (i32); type 1: () -> (i32).
    var raw = emptyRaw();
    const types = [_]FuncType{
        .{ .params = &.{.i32}, .results = &.{.i32} },
        .{ .params = &.{}, .results = &.{.i32} },
    };
    const funcs = [_]u32{1};
    const codes = [_]RawModule.CodeEntry{testCode("\x41\x07\x03\x00\x0b\x0b")};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    const vm = try validate(arena, &raw, null);
    const f = vm.funcs[0];
    // code: 0 i32.const, 1 loop, 2 end(loop), 3 end(func)
    try testing.expectEqual(@as(usize, 4), f.code.len);
    try testing.expectEqual(Op.loop, f.code[1].op);
    try testing.expectEqual(BlockSig{ .params_count = 1, .results_count = 1 }, f.code[1].imm.block);
    try testing.expectEqual(Target{ .pc = 2, .height = 0, .arity = 1 }, f.targets[1]);
    try testing.expectEqual(Target{ .pc = 4, .height = 0, .arity = 1 }, f.targets[0]);
    try testing.expectEqual(@as(u32, 1), f.max_stack);
}

test "br_if and br_table targets" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ft: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    const vm = try validateOne(arena, ft, "\x02\x7f\x41\x03\x20\x00\x0d\x00\x0b\x0b");
    const f = vm.funcs[0];
    // code: 0 block, 1 i32.const, 2 local.get, 3 br_if, 4 end, 5 end
    try testing.expectEqual(Op.br_if, f.code[3].op);
    const t = f.code[3].imm.target;
    try testing.expectEqual(Target{ .pc = 5, .height = 0, .arity = 1 }, f.targets[t]);

    // br_table arms and default.
    const vm2 = try validateOne(
        arena,
        ft,
        "\x02\x7f\x02\x7f\x41\x01\x20\x00\x0e\x01\x00\x01\x0b\x0b\x0b",
    );
    const g = vm2.funcs[0];
    // code: 0 block, 1 block, 2 i32.const, 3 local.get, 4 br_table, 5 end, 6 end, 7 end
    try testing.expectEqual(@as(usize, 8), g.code.len);
    try testing.expectEqual(Op.br_table, g.code[4].op);
    const imm = g.code[4].imm.br_table;
    try testing.expectEqual(@as(u32, 0), imm.start);
    try testing.expectEqual(@as(u32, 1), imm.count);
    try testing.expectEqual(@as(usize, 1), g.br_table.len);
    try testing.expectEqual(@as(u32, 2), g.br_table[0]);
    try testing.expectEqual(@as(u32, 1), imm.default);
    try testing.expectEqual(Target{ .pc = 6, .height = 0, .arity = 1 }, g.targets[2]);
    try testing.expectEqual(Target{ .pc = 7, .height = 0, .arity = 1 }, g.targets[1]);
    try testing.expectEqual(Target{ .pc = 8, .height = 0, .arity = 1 }, g.targets[0]);

    // Label type mismatch across br_table arms: the concrete f32 label value
    // does not match the i32 expected by arm 0.
    const vv: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    try expectBodyError(
        error.TypeMismatch,
        vv,
        "\x02\x7f\x02\x7e\x43\x00\x00\x00\x00\x41\x00\x0e\x01\x00\x01\x0b\x0b\x0b",
    );
}

test "br_table compares label types against the operand stack" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vf: FuncType = .{ .params = &.{}, .results = &.{} };

    // Differing label types are valid where the stack is polymorphic: both
    // blocks are targeted by an unreachable br_table.
    const vm = try validateOne(
        arena,
        vf,
        "\x02\x7c\x02\x7d\x00\x41\x01\x0e\x01\x00\x01\x0b\x1a" ++
            "\x44\x00\x00\x00\x00\x00\x00\x00\x00\x0b\x1a\x0b",
    );
    const f = vm.funcs[0];
    // code: 0 block(f64), 1 block(f32), 2 unreachable, 3 i32.const, 4 br_table
    try testing.expectEqual(Op.br_table, f.code[4].op);
    try testing.expectEqual(@as(u32, 2), f.br_table[0]);
    try testing.expectEqual(@as(u32, 1), f.code[4].imm.br_table.default);

    // Label arity must match the default label even on a polymorphic stack:
    // arm 0 targets a void block, the default an f32 block.
    try expectBodyError(
        error.TypeMismatch,
        vf,
        "\x02\x40\x02\x7d\x00\x41\x01\x0e\x02\x00\x01\x00\x0b\x1a\x0b\x0b",
    );
}

test "multi-value block and function results" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw = emptyRaw();
    const types = [_]FuncType{.{ .params = &.{}, .results = &.{ .i32, .i32 } }};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{testCode("\x02\x00\x41\x01\x41\x02\x0b\x0b")};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    const vm = try validate(arena, &raw, null);
    const f = vm.funcs[0];
    try testing.expectEqual(@as(u32, 2), f.result_count);
    try testing.expectEqual(@as(u32, 2), f.max_stack);
    try testing.expectEqual(BlockSig{ .params_count = 0, .results_count = 2 }, f.code[0].imm.block);
    try testing.expectEqual(Target{ .pc = 4, .height = 0, .arity = 2 }, f.targets[1]);
    try testing.expectEqual(Target{ .pc = 5, .height = 0, .arity = 2 }, f.targets[0]);
    try testing.expectEqual(@as(u32, 2), f.targets[0].arity);
}

test "select untyped and typed" {
    const num_sel: FuncType = .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} };
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try validateOne(arena, num_sel, "\x20\x00\x20\x01\x20\x02\x1b\x0b");
    try testing.expectEqual(Op.select, vm.funcs[0].code[3].op);

    const ref_sel: FuncType = .{
        .params = &.{ .funcref, .funcref, .i32 },
        .results = &.{.funcref},
    };
    try expectBodyError(error.TypeMismatch, ref_sel, "\x20\x00\x20\x01\x20\x02\x1b\x0b");
    const vm2 = try validateOne(arena, ref_sel, "\x20\x00\x20\x01\x20\x02\x1c\x01\x70\x0b");
    try testing.expectEqual(Op.select_t, vm2.funcs[0].code[3].op);

    try expectBodyError(error.TypeMismatch, num_sel, "\x20\x00\x20\x01\x20\x02\x1c\x00\x0b");
    try expectBodyError(
        error.TypeMismatch,
        num_sel,
        "\x20\x00\x20\x01\x20\x02\x1c\x02\x7f\x7f\x0b",
    );
    try expectBodyError(
        error.ExternRefUnsupported,
        ref_sel,
        "\x20\x00\x20\x01\x20\x02\x1c\x01\x6f\x0b",
    );

    const mixed: FuncType = .{ .params = &.{ .i32, .i64, .i32 }, .results = &.{.i32} };
    try expectBodyError(error.TypeMismatch, mixed, "\x20\x00\x20\x01\x20\x02\x1b\x0b");
}

test "memory loads, stores, size, grow, and memarg checks" {
    const vi: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw = emptyRaw();
    const types = [_]FuncType{vi};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{testCode("\x41\x00\x28\x02\x00\x0b")};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    try testing.expectError(error.UnknownMemory, validate(arena, &raw, null));

    const mems = [_]RawModule.MemoryType{.{ .limits = .{ .min = 1, .max = 1 } }};
    raw.memories = &mems;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(Op.i32_load, vm.funcs[0].code[1].op);
    try testing.expectEqual(MemArg{ .offset = 0, .alignment = 2 }, vm.funcs[0].code[1].imm.memarg);

    // Mutable body buffer for the invalid cases.
    var buf: [16]u8 = undefined;
    const cases = [_]struct { bytes: []const u8, err: ValidateError }{
        .{ .bytes = "\x41\x00\x28\x03\x00\x0b", .err = error.BadAlignment },
        .{ .bytes = "\x41\x00\x28\x02\x80\x80\x80\x80\x80\x00\x0b", .err = error.BadLeb128 },
        // Multi-memory memarg flag: bit 0x40 is not a memory index in Core 2.0.
        .{ .bytes = "\x41\x00\x28\x42\x00\x00\x0b", .err = error.BadAlignment },
        // Memop flags 0x80 and up are malformed, matching align.wast:967/986.
        .{ .bytes = "\x41\x00\x28\x80\x01\x00\x0b", .err = error.BadMemArg },
        .{ .bytes = "\x41\x00\x28\x80\x02\x00\x0b", .err = error.BadMemArg },
    };
    for (cases) |case| {
        @memcpy(buf[0..case.bytes.len], case.bytes);
        raw.codes = &[_]RawModule.CodeEntry{.{
            .locals = &.{},
            .body = buf[0..case.bytes.len],
            .body_offset = 0,
            .size_offset = 0,
            .end_offset = 0,
        }};
        try testing.expectError(case.err, validate(arena, &raw, null));
    }

    // Overlong accepted memarg encodings: alignment 2 and offset 0.
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x41\x00\x28\x02\x80\x00\x0b")};
    const vm2 = try validate(arena, &raw, null);
    try testing.expectEqual(MemArg{ .offset = 0, .alignment = 2 }, vm2.funcs[0].code[1].imm.memarg);
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x41\x00\x28\x82\x00\x00\x0b")};
    const vm3 = try validate(arena, &raw, null);
    try testing.expectEqual(MemArg{ .offset = 0, .alignment = 2 }, vm3.funcs[0].code[1].imm.memarg);

    // memory.size takes a single zero byte, so an overlong zero is invalid.
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x3f\x00\x0b")};
    _ = try validate(arena, &raw, null);
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x3f\x01\x0b")};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x3f\x80\x00\x0b")};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));

    // Store type checking.
    const st: FuncType = .{ .params = &.{ .i32, .i32 }, .results = &.{} };
    const types_st = [_]FuncType{st};
    raw.types = &types_st;
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\x20\x01\x36\x02\x00\x0b")};
    _ = try validate(arena, &raw, null);
    const bad_st: FuncType = .{ .params = &.{ .i32, .f32 }, .results = &.{} };
    const types_bad = [_]FuncType{bad_st};
    raw.types = &types_bad;
    try testing.expectError(error.TypeMismatch, validate(arena, &raw, null));

    // memory.grow: (i32) -> i32, same single reserved zero byte as memory.size.
    const grow_ft: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    raw.types = &[_]FuncType{grow_ft};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\x40\x00\x0b")};
    _ = try validate(arena, &raw, null);
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\x40\x01\x0b")};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\x40\x80\x00\x0b")};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
}

test "bulk memory instructions" {
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw = emptyRaw();
    const types = [_]FuncType{vv};
    const funcs = [_]u32{0};
    const mems = [_]RawModule.MemoryType{.{ .limits = .{ .min = 1, .max = 1 } }};
    const data = [_]RawModule.DataSegment{.{
        .mode = .passive,
        .memory_index = 0,
        .offset = null,
        .bytes = "abc",
        .offset_bytes = 0,
    }};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.memories = &mems;
    raw.data = &data;

    const init_body = "\x41\x00\x41\x00\x41\x00\xfc\x08\x00\x00\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(init_body)};
    raw.data_count = null;
    try testing.expectError(error.DataCountRequired, validate(arena, &raw, null));

    raw.data_count = 1;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(Op.memory_init, vm.funcs[0].code[3].op);
    try testing.expectEqual(@as(u32, 0), vm.funcs[0].code[3].imm.misc.a);
    try testing.expectEqual(@as(u32, 0), vm.funcs[0].code[3].imm.misc.b);

    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x09\x00\x0b")};
    const vm2 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.data_drop, vm2.funcs[0].code[0].op);
    try testing.expectEqual(@as(u32, 0), vm2.funcs[0].code[0].imm.idx);

    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x09\x01\x0b")};
    try testing.expectError(error.UnknownDataSegment, validate(arena, &raw, null));

    raw.codes = &[_]RawModule.CodeEntry{testCode("\x41\x00\x41\x00\x41\x00\xfc\x0a\x00\x00\x0b")};
    const vm3 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.memory_copy, vm3.funcs[0].code[3].op);
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x41\x00\x41\x00\x41\x00\xfc\x0b\x00\x0b")};
    const vm4 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.memory_fill, vm4.funcs[0].code[3].op);

    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x0a\x01\x00\x0b")};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));

    // memory.init/copy/fill reserved memory-index bytes are literal 0x00
    // bytes in Core 2.0; overlong zeros are rejected like memory.size/grow.
    // The dataidx before memory.init's reserved byte stays a u32 LEB.
    const init_data_overlong = "\x41\x00\x41\x00\x41\x00\xfc\x08\x80\x00\x00\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(init_data_overlong)};
    const vm5 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.memory_init, vm5.funcs[0].code[3].op);
    try testing.expectEqual(@as(u32, 0), vm5.funcs[0].code[3].imm.misc.a);
    try testing.expectEqual(@as(u32, 0), vm5.funcs[0].code[3].imm.misc.b);
    const init_bad_mem = "\x41\x00\x41\x00\x41\x00\xfc\x08\x00\x80\x00\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(init_bad_mem)};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
    const init_bad_nonzero = "\x41\x00\x41\x00\x41\x00\xfc\x08\x00\x01\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(init_bad_nonzero)};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));

    const copy_bad_dst = "\x41\x00\x41\x00\x41\x00\xfc\x0a\x80\x00\x00\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(copy_bad_dst)};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
    const copy_bad_src = "\x41\x00\x41\x00\x41\x00\xfc\x0a\x00\x80\x00\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(copy_bad_src)};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
    const copy_bad_nonzero = "\x41\x00\x41\x00\x41\x00\xfc\x0a\x00\x01\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(copy_bad_nonzero)};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));

    const fill_overlong = "\x41\x00\x41\x00\x41\x00\xfc\x0b\x80\x00\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(fill_overlong)};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
    const fill_bad_mem = "\x41\x00\x41\x00\x41\x00\xfc\x0b\x01\x0b";
    raw.codes = &[_]RawModule.CodeEntry{testCode(fill_bad_mem)};
    try testing.expectError(error.BadMemoryIndex, validate(arena, &raw, null));
}

test "table instructions and ref instructions" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tables = [_]TableType{.{ .elem = .funcref, .limits = .{ .min = 4, .max = 4 } }};
    const exprs = [_]RawModule.ConstExpr{constExpr("\xd0\x70\x0b")};
    const elems = [_]RawModule.ElemSegment{.{
        .mode = .passive,
        .table_index = 0,
        .offset = null,
        .elem_type = .funcref,
        .init = .{ .exprs = &exprs },
        .offset_bytes = 0,
    }};
    const ref_null_ft: FuncType = .{ .params = &.{}, .results = &.{.funcref} };

    var raw = emptyRaw();
    raw.tables = &tables;
    raw.elements = &elems;
    const types = [_]FuncType{ref_null_ft};
    raw.types = &types;
    const funcs = [_]u32{0};
    raw.func_type_indices = &funcs;
    const codes = [_]RawModule.CodeEntry{testCode("\x41\x00\x25\x00\x0b")};
    raw.codes = &codes;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(Op.table_get, vm.funcs[0].code[1].op);
    try testing.expectEqual(@as(u32, 0), vm.funcs[0].code[1].imm.idx);

    // table.set (i32, funcref) -> ().
    raw.types = &[_]FuncType{.{ .params = &.{ .i32, .funcref }, .results = &.{} }};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\x20\x01\x26\x00\x0b")};
    _ = try validate(arena, &raw, null);

    // table.size () -> i32, with a u32 LEB table index (overlong zero valid).
    raw.types = &[_]FuncType{.{ .params = &.{}, .results = &.{.i32} }};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x10\x00\x0b")};
    const vm2 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.table_size, vm2.funcs[0].code[0].op);
    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x10\x80\x00\x0b")};
    _ = try validate(arena, &raw, null);

    // table.grow (funcref, i32) -> i32.
    raw.types = &[_]FuncType{.{ .params = &.{ .funcref, .i32 }, .results = &.{.i32} }};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\x20\x01\xfc\x0f\x00\x0b")};
    _ = try validate(arena, &raw, null);

    // table.fill (i32, funcref, i32) -> ().
    raw.types = &[_]FuncType{.{ .params = &.{ .i32, .funcref, .i32 }, .results = &.{} }};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\x20\x01\x20\x02\xfc\x11\x00\x0b")};
    _ = try validate(arena, &raw, null);

    // table.copy, table.init, elem.drop.
    raw.types = &[_]FuncType{.{ .params = &.{}, .results = &.{} }};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x41\x00\x41\x00\x41\x00\xfc\x0e\x00\x00\x0b")};
    const vm3 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.table_copy, vm3.funcs[0].code[3].op);
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x41\x00\x41\x00\x41\x00\xfc\x0c\x00\x00\x0b")};
    const vm4 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.table_init, vm4.funcs[0].code[3].op);
    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x0d\x00\x0b")};
    const vm5 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.elem_drop, vm5.funcs[0].code[0].op);

    raw.codes = &[_]RawModule.CodeEntry{testCode("\x41\x00\x25\x01\x0b")};
    try testing.expectError(error.BadTableIndex, validate(arena, &raw, null));
    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x0d\x01\x0b")};
    try testing.expectError(error.UnknownElemSegment, validate(arena, &raw, null));
    raw.codes = &[_]RawModule.CodeEntry{testCode("\xfc\x0c\x01\x00\x0b")};
    try testing.expectError(error.UnknownElemSegment, validate(arena, &raw, null));

    // ref.null / ref.is_null.
    raw.types = &[_]FuncType{.{ .params = &.{}, .results = &.{.i32} }};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\xd0\x70\xd1\x0b")};
    const vm6 = try validate(arena, &raw, null);
    try testing.expectEqual(Op.ref_null, vm6.funcs[0].code[0].op);
    try testing.expectEqual(Op.ref_is_null, vm6.funcs[0].code[1].op);

    // ref.is_null on i32 fails.
    raw.types = &[_]FuncType{.{ .params = &.{.i32}, .results = &.{.i32} }};
    raw.codes = &[_]RawModule.CodeEntry{testCode("\x20\x00\xd1\x0b")};
    try testing.expectError(error.TypeMismatch, validate(arena, &raw, null));

    // ref.func needs declaration.
    var raw2 = emptyRaw();
    const declare = [_]RawModule.ElemSegment{.{
        .mode = .declarative,
        .table_index = 0,
        .offset = null,
        .elem_type = .funcref,
        .init = .{ .funcs = &.{0} },
        .offset_bytes = 0,
    }};
    raw2.types = &[_]FuncType{.{ .params = &.{}, .results = &.{.funcref} }};
    raw2.func_type_indices = &funcs;
    raw2.codes = &[_]RawModule.CodeEntry{testCode("\xd2\x00\x0b")};
    try testing.expectError(error.TypeMismatch, validate(arena, &raw2, null));
    raw2.elements = &declare;
    const vm7 = try validate(arena, &raw2, null);
    try testing.expectEqual(Op.ref_func, vm7.funcs[0].code[0].op);
    try testing.expectEqual(@as(u32, 0), vm7.funcs[0].code[0].imm.idx);
}

test "call and call_indirect" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // type 0: () -> i32; type 1: () -> (); type 2: (i32) -> i32.
    const types = [_]FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{}, .results = &.{} },
        .{ .params = &.{.i32}, .results = &.{.i32} },
    };
    // func 0 type 1 calls func 1 (type 0) and drops result; func 1 returns 5.
    var raw = emptyRaw();
    const funcs = [_]u32{ 1, 0, 2 };
    const codes = [_]RawModule.CodeEntry{
        testCode("\x10\x01\x1a\x0b"),
        testCode("\x41\x05\x0b"),
        testCode("\x41\x07\x20\x00\x11\x02\x00\x0b"),
    };
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    const tables = [_]TableType{.{ .elem = .funcref, .limits = .{ .min = 1, .max = 1 } }};
    raw.tables = &tables;
    const vm = try validate(arena, &raw, null);
    try testing.expectEqual(Op.call, vm.funcs[0].code[0].op);
    try testing.expectEqual(@as(u32, 1), vm.funcs[0].code[0].imm.idx);
    try testing.expectEqual(Op.call_indirect, vm.funcs[2].code[2].op);
    try testing.expectEqual(@as(u32, 2), vm.funcs[2].code[2].imm.call_indirect.type_index);
    try testing.expectEqual(@as(u32, 0), vm.funcs[2].code[2].imm.call_indirect.table_index);
    try testing.expectEqual(Op.end, vm.funcs[0].code[2].op);

    // Overlong LEB encodings for call_indirect type and table indices.
    const codes_ov = [_]RawModule.CodeEntry{
        codes[0],
        codes[1],
        testCode("\x41\x07\x20\x00\x11\x82\x00\x80\x00\x0b"),
    };
    raw.codes = &codes_ov;
    const vm_ov = try validate(arena, &raw, null);
    try testing.expectEqual(@as(u32, 2), vm_ov.funcs[2].code[2].imm.call_indirect.type_index);
    try testing.expectEqual(@as(u32, 0), vm_ov.funcs[2].code[2].imm.call_indirect.table_index);

    // Unknown function / unknown type / missing table / bad table index.
    const codes_bad_func = [_]RawModule.CodeEntry{ testCode("\x10\x09\x0b"), codes[1], codes[2] };
    raw.codes = &codes_bad_func;
    try testing.expectError(error.UnknownFunc, validate(arena, &raw, null));
    const codes_bad_type = [_]RawModule.CodeEntry{
        codes[0],
        codes[1],
        testCode("\x41\x07\x20\x00\x11\x09\x00\x0b"),
    };
    raw.codes = &codes_bad_type;
    try testing.expectError(error.UnknownType, validate(arena, &raw, null));
    const codes_bad_table = [_]RawModule.CodeEntry{
        codes[0],
        codes[1],
        testCode("\x41\x07\x20\x00\x11\x02\x01\x0b"),
    };
    raw.codes = &codes_bad_table;
    try testing.expectError(error.BadTableIndex, validate(arena, &raw, null));
    raw.codes = &codes;
    raw.tables = &.{};
    try testing.expectError(error.UnknownTable, validate(arena, &raw, null));
}

test "numeric ops and conversions" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const i64add: FuncType = .{ .params = &.{ .i64, .i64 }, .results = &.{.i64} };
    const vm = try validateOne(arena, i64add, "\x20\x00\x20\x01\x7c\x0b");
    try testing.expectEqual(Op.i64_add, vm.funcs[0].code[2].op);

    const wrap: FuncType = .{ .params = &.{.i64}, .results = &.{.i32} };
    const vm2 = try validateOne(arena, wrap, "\x20\x00\xa7\x0b");
    try testing.expectEqual(Op.i32_wrap_i64, vm2.funcs[0].code[1].op);
    try expectBodyError(error.TypeMismatch, wrap, "\x20\x00\x41\x01\x7c\x0b");

    const sat: FuncType = .{ .params = &.{.f64}, .results = &.{.i32} };
    const vm3 = try validateOne(arena, sat, "\x20\x00\xfc\x02\x0b");
    try testing.expectEqual(Op.i32_trunc_sat_f64_s, vm3.funcs[0].code[1].op);
    try expectBodyError(error.TypeMismatch, sat, "\x20\x00\xfc\x00\x0b");

    const fcmp: FuncType = .{ .params = &.{ .f32, .f32 }, .results = &.{.i32} };
    const vm4 = try validateOne(arena, fcmp, "\x20\x00\x20\x01\x5d\x0b");
    try testing.expectEqual(Op.f32_lt, vm4.funcs[0].code[2].op);

    const i32eqz: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
    const vm5 = try validateOne(arena, i32eqz, "\x20\x00\x45\x0b");
    try testing.expectEqual(Op.i32_eqz, vm5.funcs[0].code[1].op);
}

test "out-of-scope opcodes get named errors" {
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    try expectBodyError(error.SimdUnsupported, vv, "\xfd\x00\x0b");
    try expectBodyError(error.AtomicsUnsupported, vv, "\xfe\x00\x0b");
    try expectBodyError(error.TailCallUnsupported, vv, "\x12\x00\x0b");
    try expectBodyError(error.GcUnsupported, vv, "\xfb\x00\x0b");
    try expectBodyError(error.ExceptionsUnsupported, vv, "\x06\x40\x0b");
    try expectBodyError(error.ExceptionsUnsupported, vv, "\x08\x00\x0b");
    try expectBodyError(error.BadOpcode, vv, "\xff\x0b");
    try expectBodyError(error.BadOpcode, vv, "\x14\x00\x0b");
}

test "LEB128 decoding: overlong accepted, wider rejected" {
    const vi: FuncType = .{ .params = &.{}, .results = &.{.i32} };
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try validateOne(arena, vi, "\x41\x80\x00\x0b");
    try testing.expectEqual(@as(i32, 0), vm.funcs[0].code[0].imm.i32);
    const vm_neg = try validateOne(arena, vi, "\x41\x7f\x0b");
    try testing.expectEqual(@as(i32, -1), vm_neg.funcs[0].code[0].imm.i32);

    try expectBodyError(error.BadLeb128, vi, "\x41\x80\x80\x80\x80\x10\x0b");
    try expectBodyError(error.BadLeb128, vi, "\x41\x80\x80\x80\x80\x80\x00\x0b");
    try expectBodyError(error.UnexpectedEnd, vi, "\x41\x80");

    // Overlong block-type index encoding normalizes to type 0.
    var raw = emptyRaw();
    const types = [_]FuncType{vi};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{testCode("\x02\x80\x00\x41\x01\x0b\x0b")};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    const vm2 = try validate(arena, &raw, null);
    try testing.expectEqual(
        BlockSig{ .params_count = 0, .results_count = 1 },
        vm2.funcs[0].code[0].imm.block,
    );
}

test "block type errors and nesting limit" {
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    try expectBodyError(error.BadBlockType, vv, "\x02\x41\x0b\x0b");
    try expectBodyError(error.UnknownType, vv, "\x02\x05\x0b\x0b");
    try expectBodyError(error.ExternRefUnsupported, vv, "\x02\x6f\x0b\x0b");
    try expectBodyError(error.SimdUnsupported, vv, "\x02\x7b\x0b\x0b");

    // 4100 nested blocks exceed the 4096-frame cap.
    var buf: [2 * 4100 + 1]u8 = undefined;
    var i: usize = 0;
    while (i < 4100) : (i += 1) {
        buf[2 * i] = 0x02;
        buf[2 * i + 1] = 0x40;
    }
    buf[2 * 4100] = 0x0b;
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    var raw = emptyRaw();
    const types = [_]FuncType{vv};
    const funcs = [_]u32{0};
    const codes = [_]RawModule.CodeEntry{.{
        .locals = &.{},
        .body = &buf,
        .body_offset = 0,
        .size_offset = 0,
        .end_offset = 0,
    }};
    raw.types = &types;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    try testing.expectError(error.NestingTooDeep, validate(arena_state.allocator(), &raw, null));
}

test "trailing bytes after function end" {
    const vv: FuncType = .{ .params = &.{}, .results = &.{} };
    try expectBodyError(error.BadOpcode, vv, "\x0b\x0b");
}

test "diagnostics record offset, function index, and detail" {
    var arena_state: Arena = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Imported function shifts the reported module function index.
    var raw = emptyRaw();
    const types = [_]FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{}, .results = &.{.i64} },
    };
    const imports = [_]RawModule.ImportEntry{.{
        .module = "m",
        .name = "f",
        .desc = .{ .func = 0 },
        .offset = 0,
    }};
    const funcs = [_]u32{1};
    const codes = [_]RawModule.CodeEntry{.{
        .locals = &.{},
        .body = "\x41\x01\x0b",
        .body_offset = 20,
        .size_offset = 0,
        .end_offset = 22,
    }};
    raw.types = &types;
    raw.imports = &imports;
    raw.func_type_indices = &funcs;
    raw.codes = &codes;
    var diag: Diagnostics = .empty;
    try testing.expectError(error.TypeMismatch, validate(arena, &raw, &diag));
    try testing.expectEqual(@as(?u32, 1), diag.function);
    try testing.expectEqual(@as(u32, 22), diag.offset);
    try testing.expect(diag.detail != null);

    // Module-level export bounds error has no function.
    var raw2 = emptyRaw();
    const exports = [_]RawModule.ExportEntry{.{
        .name = "a",
        .kind = .func,
        .index = 0,
        .offset = 7,
    }};
    raw2.exports = &exports;
    var diag2: Diagnostics = .empty;
    try testing.expectError(error.UnknownFunc, validate(arena, &raw2, &diag2));
    try testing.expectEqual(@as(?u32, null), diag2.function);
    try testing.expectEqual(@as(u32, 7), diag2.offset);
    try testing.expect(diag2.detail != null);

    // Out-of-scope opcode reports its absolute byte offset.
    var raw3 = emptyRaw();
    const types3 = [_]FuncType{.{ .params = &.{}, .results = &.{} }};
    const funcs3 = [_]u32{0};
    const codes3 = [_]RawModule.CodeEntry{.{
        .locals = &.{},
        .body = "\x00\xfd\x00\x0b",
        .body_offset = 5,
        .size_offset = 0,
        .end_offset = 8,
    }};
    raw3.types = &types3;
    raw3.func_type_indices = &funcs3;
    raw3.codes = &codes3;
    var diag3: Diagnostics = .empty;
    try testing.expectError(error.SimdUnsupported, validate(arena, &raw3, &diag3));
    try testing.expectEqual(@as(?u32, 0), diag3.function);
    try testing.expectEqual(@as(u32, 6), diag3.offset);
    try testing.expect(diag3.detail != null);
}
