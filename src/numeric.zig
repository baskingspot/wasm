//! Pure bit-level WebAssembly numeric semantics.
//!
//! Integer operations take and return two's-complement bit patterns; float
//! operations take and return IEEE-754 bit patterns. NaN-producing float ops
//! canonicalize their output to `canonical_nan_f32` or `canonical_nan_f64`;
//! only `abs`, `neg`, and `copysign` preserve payload bits. The interpreter
//! calls these functions on raw stack slots, and they are tested here without
//! an instance.

const std = @import("std");
const math = std.math;
const maxInt = math.maxInt;
const minInt = math.minInt;
const testing = std.testing;

pub const Error = error{
    IntegerDivideByZero,
    IntegerOverflow,
    InvalidConversionToInteger,
};

pub const canonical_nan_f32: u32 = 0x7fc0_0000;
pub const canonical_nan_f64: u64 = 0x7ff8_0000_0000_0000;

const f32_sign_mask: u32 = 0x8000_0000;
const f32_magnitude_mask: u32 = 0x7fff_ffff;
const f32_infinity_magnitude: u32 = 0x7f80_0000;
const f64_sign_mask: u64 = 0x8000_0000_0000_0000;
const f64_magnitude_mask: u64 = 0x7fff_ffff_ffff_ffff;
const f64_infinity_magnitude: u64 = 0x7ff0_0000_0000_0000;

fn asI32(bits: u32) i32 {
    return @bitCast(bits);
}

fn asU32(value: i32) u32 {
    return @bitCast(value);
}

fn asI64(bits: u64) i64 {
    return @bitCast(bits);
}

fn asU64(value: i64) u64 {
    return @bitCast(value);
}

fn asF32(bits: u32) f32 {
    return @bitCast(bits);
}

fn asF32Bits(value: f32) u32 {
    return @bitCast(value);
}

fn asF64(bits: u64) f64 {
    return @bitCast(bits);
}

fn asF64Bits(value: f64) u64 {
    return @bitCast(value);
}

fn trap(err: Error) Error {
    @branchHint(.cold);
    return err;
}

fn isNanF32(bits: u32) bool {
    return (bits & f32_magnitude_mask) > f32_infinity_magnitude;
}

fn isNanF64(bits: u64) bool {
    return (bits & f64_magnitude_mask) > f64_infinity_magnitude;
}

fn canonicalizeF32(bits: u32) u32 {
    return if (isNanF32(bits)) canonical_nan_f32 else bits;
}

fn canonicalizeF64(bits: u64) u64 {
    return if (isNanF64(bits)) canonical_nan_f64 else bits;
}

// ---- i32 comparisons ----

pub fn i32Eqz(a: u32) bool {
    return a == 0;
}

pub fn i32Eq(a: u32, b: u32) bool {
    return a == b;
}

pub fn i32Ne(a: u32, b: u32) bool {
    return a != b;
}

pub fn i32LtS(a: u32, b: u32) bool {
    return asI32(a) < asI32(b);
}

pub fn i32LtU(a: u32, b: u32) bool {
    return a < b;
}

pub fn i32GtS(a: u32, b: u32) bool {
    return asI32(a) > asI32(b);
}

pub fn i32GtU(a: u32, b: u32) bool {
    return a > b;
}

pub fn i32LeS(a: u32, b: u32) bool {
    return asI32(a) <= asI32(b);
}

pub fn i32LeU(a: u32, b: u32) bool {
    return a <= b;
}

pub fn i32GeS(a: u32, b: u32) bool {
    return asI32(a) >= asI32(b);
}

pub fn i32GeU(a: u32, b: u32) bool {
    return a >= b;
}

// ---- i32 integer operations ----

pub fn i32Clz(a: u32) u32 {
    return @clz(a);
}

pub fn i32Ctz(a: u32) u32 {
    return @ctz(a);
}

pub fn i32Popcnt(a: u32) u32 {
    return @popCount(a);
}

pub fn i32Add(a: u32, b: u32) u32 {
    return a +% b;
}

pub fn i32Sub(a: u32, b: u32) u32 {
    return a -% b;
}

pub fn i32Mul(a: u32, b: u32) u32 {
    return a *% b;
}

pub fn i32DivS(a: u32, b: u32) Error!u32 {
    const x = asI32(a);
    const y = asI32(b);
    if (y == 0) return trap(error.IntegerDivideByZero);
    if (x == minInt(i32) and y == -1) return trap(error.IntegerOverflow);
    return asU32(@divTrunc(x, y));
}

pub fn i32DivU(a: u32, b: u32) Error!u32 {
    if (b == 0) return trap(error.IntegerDivideByZero);
    return a / b;
}

pub fn i32RemS(a: u32, b: u32) Error!u32 {
    const x = asI32(a);
    const y = asI32(b);
    if (y == 0) return trap(error.IntegerDivideByZero);
    // MIN % -1 is 0; @rem would trap on a signed overflow that cannot occur.
    if (x == minInt(i32) and y == -1) return 0;
    return asU32(@rem(x, y));
}

pub fn i32RemU(a: u32, b: u32) Error!u32 {
    if (b == 0) return trap(error.IntegerDivideByZero);
    return a % b;
}

pub fn i32And(a: u32, b: u32) u32 {
    return a & b;
}

pub fn i32Or(a: u32, b: u32) u32 {
    return a | b;
}

pub fn i32Xor(a: u32, b: u32) u32 {
    return a ^ b;
}

pub fn i32Shl(a: u32, b: u32) u32 {
    const s: u5 = @truncate(b);
    return a << s;
}

pub fn i32ShrS(a: u32, b: u32) u32 {
    const s: u5 = @truncate(b);
    return asU32(asI32(a) >> s);
}

pub fn i32ShrU(a: u32, b: u32) u32 {
    const s: u5 = @truncate(b);
    return a >> s;
}

pub fn i32Rotl(a: u32, b: u32) u32 {
    const s: u5 = @truncate(b);
    // 0 -% s wraps to 32 - s, and to 0 when s is 0, so no shift-by-32 case.
    const inv: u5 = 0 -% s;
    return (a << s) | (a >> inv);
}

pub fn i32Rotr(a: u32, b: u32) u32 {
    const s: u5 = @truncate(b);
    const inv: u5 = 0 -% s;
    return (a >> s) | (a << inv);
}

pub fn i32Extend8S(a: u32) u32 {
    const byte: i8 = @bitCast(@as(u8, @truncate(a)));
    return asU32(byte);
}

pub fn i32Extend16S(a: u32) u32 {
    const half: i16 = @bitCast(@as(u16, @truncate(a)));
    return asU32(half);
}

// ---- i64 comparisons ----

pub fn i64Eqz(a: u64) bool {
    return a == 0;
}

pub fn i64Eq(a: u64, b: u64) bool {
    return a == b;
}

pub fn i64Ne(a: u64, b: u64) bool {
    return a != b;
}

pub fn i64LtS(a: u64, b: u64) bool {
    return asI64(a) < asI64(b);
}

pub fn i64LtU(a: u64, b: u64) bool {
    return a < b;
}

pub fn i64GtS(a: u64, b: u64) bool {
    return asI64(a) > asI64(b);
}

pub fn i64GtU(a: u64, b: u64) bool {
    return a > b;
}

pub fn i64LeS(a: u64, b: u64) bool {
    return asI64(a) <= asI64(b);
}

pub fn i64LeU(a: u64, b: u64) bool {
    return a <= b;
}

pub fn i64GeS(a: u64, b: u64) bool {
    return asI64(a) >= asI64(b);
}

pub fn i64GeU(a: u64, b: u64) bool {
    return a >= b;
}

// ---- i64 integer operations ----

pub fn i64Clz(a: u64) u64 {
    return @clz(a);
}

pub fn i64Ctz(a: u64) u64 {
    return @ctz(a);
}

pub fn i64Popcnt(a: u64) u64 {
    return @popCount(a);
}

pub fn i64Add(a: u64, b: u64) u64 {
    return a +% b;
}

pub fn i64Sub(a: u64, b: u64) u64 {
    return a -% b;
}

pub fn i64Mul(a: u64, b: u64) u64 {
    return a *% b;
}

pub fn i64DivS(a: u64, b: u64) Error!u64 {
    const x = asI64(a);
    const y = asI64(b);
    if (y == 0) return trap(error.IntegerDivideByZero);
    if (x == minInt(i64) and y == -1) return trap(error.IntegerOverflow);
    return asU64(@divTrunc(x, y));
}

pub fn i64DivU(a: u64, b: u64) Error!u64 {
    if (b == 0) return trap(error.IntegerDivideByZero);
    return a / b;
}

pub fn i64RemS(a: u64, b: u64) Error!u64 {
    const x = asI64(a);
    const y = asI64(b);
    if (y == 0) return trap(error.IntegerDivideByZero);
    // MIN % -1 is 0; @rem would trap on a signed overflow that cannot occur.
    if (x == minInt(i64) and y == -1) return 0;
    return asU64(@rem(x, y));
}

pub fn i64RemU(a: u64, b: u64) Error!u64 {
    if (b == 0) return trap(error.IntegerDivideByZero);
    return a % b;
}

pub fn i64And(a: u64, b: u64) u64 {
    return a & b;
}

pub fn i64Or(a: u64, b: u64) u64 {
    return a | b;
}

pub fn i64Xor(a: u64, b: u64) u64 {
    return a ^ b;
}

pub fn i64Shl(a: u64, b: u64) u64 {
    const s: u6 = @truncate(b);
    return a << s;
}

pub fn i64ShrS(a: u64, b: u64) u64 {
    const s: u6 = @truncate(b);
    return asU64(asI64(a) >> s);
}

pub fn i64ShrU(a: u64, b: u64) u64 {
    const s: u6 = @truncate(b);
    return a >> s;
}

pub fn i64Rotl(a: u64, b: u64) u64 {
    const s: u6 = @truncate(b);
    const inv: u6 = 0 -% s;
    return (a << s) | (a >> inv);
}

pub fn i64Rotr(a: u64, b: u64) u64 {
    const s: u6 = @truncate(b);
    const inv: u6 = 0 -% s;
    return (a >> s) | (a << inv);
}

pub fn i64Extend8S(a: u64) u64 {
    const byte: i8 = @bitCast(@as(u8, @truncate(a)));
    return asU64(byte);
}

pub fn i64Extend16S(a: u64) u64 {
    const half: i16 = @bitCast(@as(u16, @truncate(a)));
    return asU64(half);
}

pub fn i64Extend32S(a: u64) u64 {
    const word: i32 = @bitCast(@as(u32, @truncate(a)));
    return asU64(word);
}

// ---- f32 bitwise operations (preserve payload bits) ----

pub fn f32Abs(a: u32) u32 {
    return a & f32_magnitude_mask;
}

pub fn f32Neg(a: u32) u32 {
    return a ^ f32_sign_mask;
}

pub fn f32Copysign(a: u32, b: u32) u32 {
    return (a & f32_magnitude_mask) | (b & f32_sign_mask);
}

// ---- f32 rounding ----

pub fn f32Ceil(a: u32) u32 {
    return canonicalizeF32(asF32Bits(@ceil(asF32(a))));
}

pub fn f32Floor(a: u32) u32 {
    return canonicalizeF32(asF32Bits(@floor(asF32(a))));
}

pub fn f32Trunc(a: u32) u32 {
    return canonicalizeF32(asF32Bits(@trunc(asF32(a))));
}

pub fn f32Nearest(a: u32) u32 {
    if (isNanF32(a)) return canonical_nan_f32;
    const x = asF32(a);
    const rounded = @round(x);
    if (@abs(x - rounded) != 0.5) return asF32Bits(rounded);
    // @round breaks ties away from zero; move odd answers one step closer to
    // zero so the even neighbor wins, and keep the sign when the answer is 0.
    const r: i32 = @intFromFloat(rounded);
    if (@rem(r, 2) == 0) return asF32Bits(rounded);
    const adjusted: i32 = if (r > 0) r - 1 else r + 1;
    if (adjusted == 0) return a & f32_sign_mask;
    return asF32Bits(@floatFromInt(adjusted));
}

// ---- f32 arithmetic ----

pub fn f32Sqrt(a: u32) u32 {
    return canonicalizeF32(asF32Bits(@sqrt(asF32(a))));
}

pub fn f32Add(a: u32, b: u32) u32 {
    return canonicalizeF32(asF32Bits(asF32(a) + asF32(b)));
}

pub fn f32Sub(a: u32, b: u32) u32 {
    return canonicalizeF32(asF32Bits(asF32(a) - asF32(b)));
}

pub fn f32Mul(a: u32, b: u32) u32 {
    return canonicalizeF32(asF32Bits(asF32(a) * asF32(b)));
}

pub fn f32Div(a: u32, b: u32) u32 {
    return canonicalizeF32(asF32Bits(asF32(a) / asF32(b)));
}

pub fn f32Min(a: u32, b: u32) u32 {
    if (isNanF32(a) or isNanF32(b)) return canonical_nan_f32;
    const x = asF32(a);
    const y = asF32(b);
    // Both zeros compare equal; the sign bit decides, and negative wins.
    if (x == 0 and y == 0) return a | b;
    return if (x < y) a else b;
}

pub fn f32Max(a: u32, b: u32) u32 {
    if (isNanF32(a) or isNanF32(b)) return canonical_nan_f32;
    const x = asF32(a);
    const y = asF32(b);
    // Both zeros compare equal; the sign bit decides, and positive wins.
    if (x == 0 and y == 0) return a & b;
    return if (x > y) a else b;
}

// ---- f32 comparisons ----

pub fn f32Eq(a: u32, b: u32) bool {
    return asF32(a) == asF32(b);
}

pub fn f32Ne(a: u32, b: u32) bool {
    return asF32(a) != asF32(b);
}

pub fn f32Lt(a: u32, b: u32) bool {
    return asF32(a) < asF32(b);
}

pub fn f32Gt(a: u32, b: u32) bool {
    return asF32(a) > asF32(b);
}

pub fn f32Le(a: u32, b: u32) bool {
    return asF32(a) <= asF32(b);
}

pub fn f32Ge(a: u32, b: u32) bool {
    return asF32(a) >= asF32(b);
}

// ---- f64 bitwise operations (preserve payload bits) ----

pub fn f64Abs(a: u64) u64 {
    return a & f64_magnitude_mask;
}

pub fn f64Neg(a: u64) u64 {
    return a ^ f64_sign_mask;
}

pub fn f64Copysign(a: u64, b: u64) u64 {
    return (a & f64_magnitude_mask) | (b & f64_sign_mask);
}

// ---- f64 rounding ----

pub fn f64Ceil(a: u64) u64 {
    return canonicalizeF64(asF64Bits(@ceil(asF64(a))));
}

pub fn f64Floor(a: u64) u64 {
    return canonicalizeF64(asF64Bits(@floor(asF64(a))));
}

pub fn f64Trunc(a: u64) u64 {
    return canonicalizeF64(asF64Bits(@trunc(asF64(a))));
}

pub fn f64Nearest(a: u64) u64 {
    if (isNanF64(a)) return canonical_nan_f64;
    const x = asF64(a);
    const rounded = @round(x);
    if (@abs(x - rounded) != 0.5) return asF64Bits(rounded);
    // @round breaks ties away from zero; move odd answers one step closer to
    // zero so the even neighbor wins, and keep the sign when the answer is 0.
    const r: i64 = @intFromFloat(rounded);
    if (@rem(r, 2) == 0) return asF64Bits(rounded);
    const adjusted: i64 = if (r > 0) r - 1 else r + 1;
    if (adjusted == 0) return a & f64_sign_mask;
    return asF64Bits(@floatFromInt(adjusted));
}

// ---- f64 arithmetic ----

pub fn f64Sqrt(a: u64) u64 {
    return canonicalizeF64(asF64Bits(@sqrt(asF64(a))));
}

pub fn f64Add(a: u64, b: u64) u64 {
    return canonicalizeF64(asF64Bits(asF64(a) + asF64(b)));
}

pub fn f64Sub(a: u64, b: u64) u64 {
    return canonicalizeF64(asF64Bits(asF64(a) - asF64(b)));
}

pub fn f64Mul(a: u64, b: u64) u64 {
    return canonicalizeF64(asF64Bits(asF64(a) * asF64(b)));
}

pub fn f64Div(a: u64, b: u64) u64 {
    return canonicalizeF64(asF64Bits(asF64(a) / asF64(b)));
}

pub fn f64Min(a: u64, b: u64) u64 {
    if (isNanF64(a) or isNanF64(b)) return canonical_nan_f64;
    const x = asF64(a);
    const y = asF64(b);
    // Both zeros compare equal; the sign bit decides, and negative wins.
    if (x == 0 and y == 0) return a | b;
    return if (x < y) a else b;
}

pub fn f64Max(a: u64, b: u64) u64 {
    if (isNanF64(a) or isNanF64(b)) return canonical_nan_f64;
    const x = asF64(a);
    const y = asF64(b);
    // Both zeros compare equal; the sign bit decides, and positive wins.
    if (x == 0 and y == 0) return a & b;
    return if (x > y) a else b;
}

// ---- f64 comparisons ----

pub fn f64Eq(a: u64, b: u64) bool {
    return asF64(a) == asF64(b);
}

pub fn f64Ne(a: u64, b: u64) bool {
    return asF64(a) != asF64(b);
}

pub fn f64Lt(a: u64, b: u64) bool {
    return asF64(a) < asF64(b);
}

pub fn f64Gt(a: u64, b: u64) bool {
    return asF64(a) > asF64(b);
}

pub fn f64Le(a: u64, b: u64) bool {
    return asF64(a) <= asF64(b);
}

pub fn f64Ge(a: u64, b: u64) bool {
    return asF64(a) >= asF64(b);
}

// ---- integer conversions ----

pub fn i32WrapI64(a: u64) u32 {
    return @truncate(a);
}

pub fn i64ExtendI32S(a: u32) u64 {
    return asU64(asI32(a));
}

pub fn i64ExtendI32U(a: u32) u64 {
    return a;
}

// ---- trapping float-to-integer truncations ----

pub fn i32TruncF32S(a: u32) Error!u32 {
    if (isNanF32(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF32(a));
    if (t < -2147483648.0 or t >= 2147483648.0) return trap(error.IntegerOverflow);
    const r: i32 = @intFromFloat(t);
    return asU32(r);
}

pub fn i32TruncF32U(a: u32) Error!u32 {
    if (isNanF32(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF32(a));
    if (t < 0.0 or t >= 4294967296.0) return trap(error.IntegerOverflow);
    const r: u32 = @intFromFloat(t);
    return r;
}

pub fn i32TruncF64S(a: u64) Error!u32 {
    if (isNanF64(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF64(a));
    if (t < -2147483648.0 or t >= 2147483648.0) return trap(error.IntegerOverflow);
    const r: i32 = @intFromFloat(t);
    return asU32(r);
}

pub fn i32TruncF64U(a: u64) Error!u32 {
    if (isNanF64(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF64(a));
    if (t < 0.0 or t >= 4294967296.0) return trap(error.IntegerOverflow);
    const r: u32 = @intFromFloat(t);
    return r;
}

pub fn i64TruncF32S(a: u32) Error!u64 {
    if (isNanF32(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF32(a));
    const out_of_range = t < -9223372036854775808.0 or t >= 9223372036854775808.0;
    if (out_of_range) return trap(error.IntegerOverflow);
    const r: i64 = @intFromFloat(t);
    return asU64(r);
}

pub fn i64TruncF32U(a: u32) Error!u64 {
    if (isNanF32(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF32(a));
    if (t < 0.0 or t >= 18446744073709551616.0) return trap(error.IntegerOverflow);
    const r: u64 = @intFromFloat(t);
    return r;
}

pub fn i64TruncF64S(a: u64) Error!u64 {
    if (isNanF64(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF64(a));
    const out_of_range = t < -9223372036854775808.0 or t >= 9223372036854775808.0;
    if (out_of_range) return trap(error.IntegerOverflow);
    const r: i64 = @intFromFloat(t);
    return asU64(r);
}

pub fn i64TruncF64U(a: u64) Error!u64 {
    if (isNanF64(a)) return trap(error.InvalidConversionToInteger);
    const t = @trunc(asF64(a));
    if (t < 0.0 or t >= 18446744073709551616.0) return trap(error.IntegerOverflow);
    const r: u64 = @intFromFloat(t);
    return r;
}

// ---- saturating float-to-integer truncations ----

pub fn i32TruncSatF32S(a: u32) u32 {
    if (isNanF32(a)) return 0;
    const t = @trunc(asF32(a));
    if (t < -2147483648.0) return asU32(minInt(i32));
    if (t >= 2147483648.0) return asU32(maxInt(i32));
    const r: i32 = @intFromFloat(t);
    return asU32(r);
}

pub fn i32TruncSatF32U(a: u32) u32 {
    if (isNanF32(a)) return 0;
    const t = @trunc(asF32(a));
    if (t < 0.0) return 0;
    if (t >= 4294967296.0) return maxInt(u32);
    return @intFromFloat(t);
}

pub fn i32TruncSatF64S(a: u64) u32 {
    if (isNanF64(a)) return 0;
    const t = @trunc(asF64(a));
    if (t < -2147483648.0) return asU32(minInt(i32));
    if (t >= 2147483648.0) return asU32(maxInt(i32));
    const r: i32 = @intFromFloat(t);
    return asU32(r);
}

pub fn i32TruncSatF64U(a: u64) u32 {
    if (isNanF64(a)) return 0;
    const t = @trunc(asF64(a));
    if (t < 0.0) return 0;
    if (t >= 4294967296.0) return maxInt(u32);
    return @intFromFloat(t);
}

pub fn i64TruncSatF32S(a: u32) u64 {
    if (isNanF32(a)) return 0;
    const t = @trunc(asF32(a));
    if (t < -9223372036854775808.0) return asU64(minInt(i64));
    if (t >= 9223372036854775808.0) return asU64(maxInt(i64));
    const r: i64 = @intFromFloat(t);
    return asU64(r);
}

pub fn i64TruncSatF32U(a: u32) u64 {
    if (isNanF32(a)) return 0;
    const t = @trunc(asF32(a));
    if (t < 0.0) return 0;
    if (t >= 18446744073709551616.0) return maxInt(u64);
    return @intFromFloat(t);
}

pub fn i64TruncSatF64S(a: u64) u64 {
    if (isNanF64(a)) return 0;
    const t = @trunc(asF64(a));
    if (t < -9223372036854775808.0) return asU64(minInt(i64));
    if (t >= 9223372036854775808.0) return asU64(maxInt(i64));
    const r: i64 = @intFromFloat(t);
    return asU64(r);
}

pub fn i64TruncSatF64U(a: u64) u64 {
    if (isNanF64(a)) return 0;
    const t = @trunc(asF64(a));
    if (t < 0.0) return 0;
    if (t >= 18446744073709551616.0) return maxInt(u64);
    return @intFromFloat(t);
}

// ---- integer-to-float conversions ----

pub fn f32ConvertI32S(a: u32) u32 {
    const r: f32 = @floatFromInt(asI32(a));
    return asF32Bits(r);
}

pub fn f32ConvertI32U(a: u32) u32 {
    const r: f32 = @floatFromInt(a);
    return asF32Bits(r);
}

pub fn f32ConvertI64S(a: u64) u32 {
    const r: f32 = @floatFromInt(asI64(a));
    return asF32Bits(r);
}

pub fn f32ConvertI64U(a: u64) u32 {
    const r: f32 = @floatFromInt(a);
    return asF32Bits(r);
}

pub fn f64ConvertI32S(a: u32) u64 {
    const r: f64 = @floatFromInt(asI32(a));
    return asF64Bits(r);
}

pub fn f64ConvertI32U(a: u32) u64 {
    const r: f64 = @floatFromInt(a);
    return asF64Bits(r);
}

pub fn f64ConvertI64S(a: u64) u64 {
    const r: f64 = @floatFromInt(asI64(a));
    return asF64Bits(r);
}

pub fn f64ConvertI64U(a: u64) u64 {
    const r: f64 = @floatFromInt(a);
    return asF64Bits(r);
}

// ---- demote and promote ----

pub fn f32DemoteF64(a: u64) u32 {
    const r: f32 = @floatCast(asF64(a));
    return canonicalizeF32(asF32Bits(r));
}

pub fn f64PromoteF32(a: u32) u64 {
    const r: f64 = @floatCast(asF32(a));
    return canonicalizeF64(asF64Bits(r));
}

// ---- reinterpretations (bits unchanged) ----

pub fn i32ReinterpretF32(a: u32) u32 {
    return a;
}

pub fn i64ReinterpretF64(a: u64) u64 {
    return a;
}

pub fn f32ReinterpretI32(a: u32) u32 {
    return a;
}

pub fn f64ReinterpretI64(a: u64) u64 {
    return a;
}

// ---- tests ----

test "i32 comparisons cover signed and unsigned order" {
    try testing.expect(i32Eqz(0));
    try testing.expect(!i32Eqz(1));
    try testing.expect(!i32Eqz(0x8000_0000));

    try testing.expect(i32Eq(1, 1));
    try testing.expect(!i32Eq(1, 0xffff_ffff));
    try testing.expect(i32Ne(1, 0xffff_ffff));
    try testing.expect(!i32Ne(0, 0));

    // -1 is the signed minimum-ish ordering trap: less than 1 signed, greater unsigned.
    try testing.expect(i32LtS(0xffff_ffff, 1));
    try testing.expect(!i32LtU(0xffff_ffff, 1));
    try testing.expect(i32GtS(1, 0xffff_ffff));
    try testing.expect(i32GtU(0xffff_ffff, 1));
    try testing.expect(i32LtS(0x8000_0000, 0x7fff_ffff));
    try testing.expect(i32LtU(0x7fff_ffff, 0x8000_0000));
    try testing.expect(i32LeS(0x8000_0000, 0x8000_0000));
    try testing.expect(i32LeS(0x8000_0000, 0));
    try testing.expect(!i32LeS(0, 0x8000_0000));
    try testing.expect(i32GeS(0, 0x8000_0000));
    try testing.expect(i32GeS(0x7fff_ffff, 0x7fff_ffff));
    try testing.expect(i32LeU(0, 0xffff_ffff));
    try testing.expect(!i32LeU(0xffff_ffff, 0));
    try testing.expect(i32GeU(0xffff_ffff, 0x8000_0000));
    try testing.expect(!i32GeU(0x8000_0000, 0xffff_ffff));
}

test "i32 bit counting" {
    try testing.expectEqual(@as(u32, 32), i32Clz(0));
    try testing.expectEqual(@as(u32, 31), i32Clz(1));
    try testing.expectEqual(@as(u32, 15), i32Clz(0x0001_0000));
    try testing.expectEqual(@as(u32, 0), i32Clz(0x8000_0000));

    try testing.expectEqual(@as(u32, 32), i32Ctz(0));
    try testing.expectEqual(@as(u32, 0), i32Ctz(1));
    try testing.expectEqual(@as(u32, 8), i32Ctz(0x100));
    try testing.expectEqual(@as(u32, 31), i32Ctz(0x8000_0000));

    try testing.expectEqual(@as(u32, 0), i32Popcnt(0));
    try testing.expectEqual(@as(u32, 32), i32Popcnt(0xffff_ffff));
    try testing.expectEqual(@as(u32, 2), i32Popcnt(0x8000_0001));
    try testing.expectEqual(@as(u32, 31), i32Popcnt(0x7fff_ffff));
}

test "i32 arithmetic wraps" {
    try testing.expectEqual(@as(u32, 0x8000_0000), i32Add(0x7fff_ffff, 1));
    try testing.expectEqual(@as(u32, 0), i32Add(0xffff_ffff, 1));
    try testing.expectEqual(@as(u32, 0x7fff_ffff), i32Sub(0x8000_0000, 1));
    try testing.expectEqual(@as(u32, 0), i32Sub(0, 0));
    try testing.expectEqual(@as(u32, 0xffff_fffe), i32Mul(0xffff_ffff, 2));
    try testing.expectEqual(@as(u32, 0), i32Mul(0x8000_0000, 2));
    try testing.expectEqual(@as(u32, 6), i32Mul(2, 3));
}

test "i32 division and remainder traps and signs" {
    try testing.expectEqual(@as(u32, 3), try i32DivS(7, 2));
    try testing.expectEqual(@as(u32, 0xffff_fffd), try i32DivS(0xffff_fff9, 2));
    try testing.expectEqual(@as(u32, 0xffff_fffd), try i32DivS(7, 0xffff_fffe));
    try testing.expectEqual(@as(u32, 3), try i32DivS(0xffff_fff9, 0xffff_fffe));
    try testing.expectEqual(@as(u32, 0x8000_0000), try i32DivS(0x8000_0000, 1));
    try testing.expectEqual(@as(u32, 0x7fff_ffff), try i32DivU(0xffff_fffe, 2));
    try testing.expectEqual(@as(u32, 0xffff_ffff), try i32DivU(0xffff_ffff, 1));

    try testing.expectError(error.IntegerDivideByZero, i32DivS(1, 0));
    try testing.expectError(error.IntegerDivideByZero, i32DivU(1, 0));
    try testing.expectError(error.IntegerDivideByZero, i32RemS(1, 0));
    try testing.expectError(error.IntegerDivideByZero, i32RemU(1, 0));
    try testing.expectError(error.IntegerOverflow, i32DivS(0x8000_0000, 0xffff_ffff));

    try testing.expectEqual(@as(u32, 0), try i32RemS(0x8000_0000, 0xffff_ffff));
    try testing.expectEqual(@as(u32, 1), try i32RemS(7, 3));
    try testing.expectEqual(@as(u32, 0xffff_ffff), try i32RemS(0xffff_fff9, 3));
    try testing.expectEqual(@as(u32, 1), try i32RemS(7, 0xffff_fffd));
    try testing.expectEqual(@as(u32, 0xffff_ffff), try i32RemS(0xffff_fff9, 0xffff_fffd));
    try testing.expectEqual(@as(u32, 5), try i32RemU(0xffff_ffff, 10));
    try testing.expectEqual(@as(u32, 0), try i32RemU(0xffff_ffff, 1));
}

test "i32 bitwise, shifts mask counts, rotates" {
    try testing.expectEqual(@as(u32, 0x0000_0f0f), i32And(0x0f0f_ffff, 0x0000_0f0f));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32Or(0xf0f0_f0f0, 0x0f0f_0f0f));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32Xor(0xf0f0_f0f0, 0x0f0f_0f0f));

    try testing.expectEqual(@as(u32, 0x8000_0000), i32Shl(1, 31));
    try testing.expectEqual(@as(u32, 1), i32Shl(1, 32));
    try testing.expectEqual(@as(u32, 2), i32Shl(1, 33));
    try testing.expectEqual(@as(u32, 0), i32Shl(0x8000_0000, 1));

    try testing.expectEqual(@as(u32, 0xc000_0000), i32ShrS(0x8000_0000, 1));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32ShrS(0x8000_0000, 31));
    try testing.expectEqual(@as(u32, 0x8000_0000), i32ShrS(0x8000_0000, 32));
    try testing.expectEqual(@as(u32, 0xc000_0000), i32ShrS(0x8000_0000, 33));

    try testing.expectEqual(@as(u32, 0x4000_0000), i32ShrU(0x8000_0000, 1));
    try testing.expectEqual(@as(u32, 0x8000_0000), i32ShrU(0x8000_0000, 32));
    try testing.expectEqual(@as(u32, 0x4000_0000), i32ShrU(0x8000_0000, 33));

    try testing.expectEqual(@as(u32, 0x0000_0003), i32Rotl(0x8000_0001, 1));
    try testing.expectEqual(@as(u32, 0x3456_7812), i32Rotl(0x1234_5678, 8));
    try testing.expectEqual(@as(u32, 0x1234_5678), i32Rotl(0x1234_5678, 0));
    try testing.expectEqual(@as(u32, 0x1234_5678), i32Rotl(0x1234_5678, 32));
    try testing.expectEqual(@as(u32, 0x3456_7812), i32Rotl(0x1234_5678, 40));
    try testing.expectEqual(@as(u32, 0x091a_2b3c), i32Rotl(0x1234_5678, 0xffff_ffff));

    try testing.expectEqual(@as(u32, 0xc000_0000), i32Rotr(0x8000_0001, 1));
    try testing.expectEqual(@as(u32, 0x7812_3456), i32Rotr(0x1234_5678, 8));
    try testing.expectEqual(@as(u32, 0x1234_5678), i32Rotr(0x1234_5678, 0));
    try testing.expectEqual(@as(u32, 0x1234_5678), i32Rotr(0x1234_5678, 32));
    try testing.expectEqual(@as(u32, 0x3456_7812), i32Rotr(0x1234_5678, 0xffff_fff8));
}

test "i32 sign extension" {
    try testing.expectEqual(@as(u32, 0x0000_007f), i32Extend8S(0x7f));
    try testing.expectEqual(@as(u32, 0xffff_ff80), i32Extend8S(0x80));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32Extend8S(0xff));
    try testing.expectEqual(@as(u32, 0x0000_0000), i32Extend8S(0x100));
    try testing.expectEqual(@as(u32, 0x0000_7fff), i32Extend16S(0x7fff));
    try testing.expectEqual(@as(u32, 0xffff_8000), i32Extend16S(0x8000));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32Extend16S(0xffff));
    try testing.expectEqual(@as(u32, 0), i32Extend16S(0x0001_0000));
}

test "i64 comparisons cover signed and unsigned order" {
    try testing.expect(i64Eqz(0));
    try testing.expect(!i64Eqz(0x8000_0000_0000_0000));
    try testing.expect(i64Eq(1, 1));
    try testing.expect(!i64Eq(1, 0xffff_ffff_ffff_ffff));
    try testing.expect(i64Ne(1, 0xffff_ffff_ffff_ffff));
    try testing.expect(!i64Ne(0, 0));

    try testing.expect(i64LtS(0xffff_ffff_ffff_ffff, 1));
    try testing.expect(!i64LtU(0xffff_ffff_ffff_ffff, 1));
    try testing.expect(i64GtS(1, 0xffff_ffff_ffff_ffff));
    try testing.expect(i64GtU(0xffff_ffff_ffff_ffff, 1));
    try testing.expect(i64LtS(0x8000_0000_0000_0000, 0x7fff_ffff_ffff_ffff));
    try testing.expect(i64LtU(0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000));
    try testing.expect(i64LeS(0x8000_0000_0000_0000, 0));
    try testing.expect(!i64LeS(0, 0x8000_0000_0000_0000));
    try testing.expect(i64GeS(0, 0x8000_0000_0000_0000));
    try testing.expect(i64LeU(0, 0xffff_ffff_ffff_ffff));
    try testing.expect(!i64LeU(0xffff_ffff_ffff_ffff, 0));
    try testing.expect(i64GeU(0xffff_ffff_ffff_ffff, 0x8000_0000_0000_0000));
    try testing.expect(!i64GeU(0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff));
}

test "i64 bit counting" {
    try testing.expectEqual(@as(u64, 64), i64Clz(0));
    try testing.expectEqual(@as(u64, 63), i64Clz(1));
    try testing.expectEqual(@as(u64, 0), i64Clz(0x8000_0000_0000_0000));

    try testing.expectEqual(@as(u64, 64), i64Ctz(0));
    try testing.expectEqual(@as(u64, 0), i64Ctz(1));
    try testing.expectEqual(@as(u64, 63), i64Ctz(0x8000_0000_0000_0000));

    try testing.expectEqual(@as(u64, 0), i64Popcnt(0));
    try testing.expectEqual(@as(u64, 64), i64Popcnt(0xffff_ffff_ffff_ffff));
    try testing.expectEqual(@as(u64, 2), i64Popcnt(0x8000_0000_0000_0001));
}

test "i64 arithmetic wraps, divides, and traps" {
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), i64Add(0x7fff_ffff_ffff_ffff, 1));
    try testing.expectEqual(@as(u64, 0), i64Add(0xffff_ffff_ffff_ffff, 1));
    try testing.expectEqual(@as(u64, 0x7fff_ffff_ffff_ffff), i64Sub(0x8000_0000_0000_0000, 1));
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_fffe), i64Mul(0xffff_ffff_ffff_ffff, 2));
    try testing.expectEqual(@as(u64, 0), i64Mul(0x8000_0000_0000_0000, 2));
    try testing.expectEqual(@as(u64, 6), i64Mul(2, 3));

    try testing.expectEqual(@as(u64, 3), try i64DivS(7, 2));
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_fffd), try i64DivS(0xffff_ffff_ffff_fff9, 2));
    try testing.expectEqual(@as(u64, 3), try i64DivS(0xffff_ffff_ffff_fff9, 0xffff_ffff_ffff_fffe));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), try i64DivS(0x8000_0000_0000_0000, 1));
    try testing.expectEqual(@as(u64, 0x7fff_ffff_ffff_ffff), try i64DivU(0xffff_ffff_ffff_fffe, 2));

    try testing.expectError(error.IntegerDivideByZero, i64DivS(1, 0));
    try testing.expectError(error.IntegerDivideByZero, i64DivU(1, 0));
    try testing.expectError(error.IntegerDivideByZero, i64RemS(1, 0));
    try testing.expectError(error.IntegerDivideByZero, i64RemU(1, 0));
    try testing.expectError(
        error.IntegerOverflow,
        i64DivS(0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff),
    );

    try testing.expectEqual(@as(u64, 0), try i64RemS(0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff));
    try testing.expectEqual(@as(u64, 1), try i64RemS(7, 3));
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), try i64RemS(0xffff_ffff_ffff_fff9, 3));
    try testing.expectEqual(@as(u64, 1), try i64RemS(7, 0xffff_ffff_ffff_fffd));
    try testing.expectEqual(@as(u64, 5), try i64RemU(0xffff_ffff_ffff_ffff, 10));
}

test "i64 bitwise, shifts mask counts, rotates, sign extension" {
    try testing.expectEqual(@as(u64, 0x0f0f), i64And(0x0f0f_ffff, 0x0f0f));
    try testing.expectEqual(
        @as(u64, 0xffff_ffff_ffff_ffff),
        i64Or(0xf0f0_f0f0_f0f0_f0f0, 0x0f0f_0f0f_0f0f_0f0f),
    );
    try testing.expectEqual(
        @as(u64, 0xffff_ffff_ffff_ffff),
        i64Xor(0xf0f0_f0f0_f0f0_f0f0, 0x0f0f_0f0f_0f0f_0f0f),
    );

    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), i64Shl(1, 63));
    try testing.expectEqual(@as(u64, 1), i64Shl(1, 64));
    try testing.expectEqual(@as(u64, 2), i64Shl(1, 65));
    try testing.expectEqual(@as(u64, 0), i64Shl(0x8000_0000_0000_0000, 1));

    try testing.expectEqual(@as(u64, 0xc000_0000_0000_0000), i64ShrS(0x8000_0000_0000_0000, 1));
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), i64ShrS(0x8000_0000_0000_0000, 63));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), i64ShrS(0x8000_0000_0000_0000, 64));
    try testing.expectEqual(@as(u64, 0xc000_0000_0000_0000), i64ShrS(0x8000_0000_0000_0000, 65));

    try testing.expectEqual(@as(u64, 0x4000_0000_0000_0000), i64ShrU(0x8000_0000_0000_0000, 1));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), i64ShrU(0x8000_0000_0000_0000, 64));
    try testing.expectEqual(@as(u64, 0x4000_0000_0000_0000), i64ShrU(0x8000_0000_0000_0000, 65));

    try testing.expectEqual(@as(u64, 0x0000_0000_0000_0003), i64Rotl(0x8000_0000_0000_0001, 1));
    try testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), i64Rotl(0x1234_5678_9abc_def0, 0));
    try testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), i64Rotl(0x1234_5678_9abc_def0, 64));
    try testing.expectEqual(@as(u64, 0x3456_789a_bcde_f012), i64Rotl(0x1234_5678_9abc_def0, 8));
    try testing.expectEqual(@as(u64, 0x3456_789a_bcde_f012), i64Rotl(0x1234_5678_9abc_def0, 72));
    try testing.expectEqual(@as(u64, 0xf012_3456_789a_bcde), i64Rotr(0x1234_5678_9abc_def0, 8));
    try testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), i64Rotr(0x1234_5678_9abc_def0, 64));

    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ff80), i64Extend8S(0x80));
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_8000), i64Extend16S(0x8000));
    try testing.expectEqual(@as(u64, 0xffff_ffff_8000_0000), i64Extend32S(0x8000_0000));
    try testing.expectEqual(@as(u64, 0x7fff_ffff), i64Extend32S(0x7fff_ffff));
    try testing.expectEqual(@as(u64, 0x0000_0000_0000_007f), i64Extend8S(0x7f));
}

test "f32 abs neg copysign preserve NaN payload bits" {
    const payload_nan: u32 = 0xffc0_0007;
    const signaling_nan: u32 = 0x7f80_0001;
    try testing.expectEqual(@as(u32, 0x7fc0_0007), f32Abs(payload_nan));
    try testing.expectEqual(@as(u32, 0xff80_0001), f32Neg(signaling_nan));
    try testing.expectEqual(@as(u32, 0xffc0_0007), f32Neg(0x7fc0_0007));
    try testing.expectEqual(@as(u32, 0xffc0_0007), f32Copysign(0x7fc0_0007, 0x8000_0000));
    try testing.expectEqual(@as(u32, 0x7f80_0001), f32Copysign(0xff80_0001, 0x7f80_0000));
    try testing.expectEqual(@as(u32, 0xbf80_0000), f32Copysign(0x3f80_0000, 0xbf80_0000));
    try testing.expectEqual(@as(u32, 0), f32Abs(0x8000_0000));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Neg(0x0000_0000));
}

test "f64 abs neg copysign preserve NaN payload bits" {
    const payload_nan: u64 = 0xfff8_0000_0000_0007;
    const signaling_nan: u64 = 0x7ff0_0000_0000_0001;
    try testing.expectEqual(@as(u64, 0x7ff8_0000_0000_0007), f64Abs(payload_nan));
    try testing.expectEqual(@as(u64, 0xfff0_0000_0000_0001), f64Neg(signaling_nan));
    try testing.expectEqual(
        @as(u64, 0xfff8_0000_0000_0007),
        f64Copysign(0x7ff8_0000_0000_0007, 0x8000_0000_0000_0000),
    );
    try testing.expectEqual(
        @as(u64, 0x7ff0_0000_0000_0001),
        f64Copysign(0xfff0_0000_0000_0001, 0x7ff0_0000_0000_0000),
    );
    try testing.expectEqual(@as(u64, 0), f64Abs(0x8000_0000_0000_0000));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Neg(0));
}

test "f32 rounding preserves signed zero and canonicalizes NaN" {
    const inf: u32 = 0x7f80_0000;
    try testing.expectEqual(asF32Bits(2.0), f32Ceil(asF32Bits(1.2)));
    try testing.expectEqual(asF32Bits(-1.0), f32Ceil(asF32Bits(-1.2)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Ceil(asF32Bits(-0.5)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Ceil(0x8000_0000));
    try testing.expectEqual(@as(u32, 0), f32Ceil(0));
    try testing.expectEqual(inf, f32Ceil(inf));
    try testing.expectEqual(canonical_nan_f32, f32Ceil(0x7fc0_0001));

    try testing.expectEqual(asF32Bits(1.0), f32Floor(asF32Bits(1.8)));
    try testing.expectEqual(asF32Bits(-2.0), f32Floor(asF32Bits(-1.2)));
    try testing.expectEqual(@as(u32, 0), f32Floor(asF32Bits(0.5)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Floor(0x8000_0000));
    try testing.expectEqual(canonical_nan_f32, f32Floor(0x7f80_0001));

    try testing.expectEqual(asF32Bits(1.0), f32Trunc(asF32Bits(1.9)));
    try testing.expectEqual(asF32Bits(-1.0), f32Trunc(asF32Bits(-1.9)));
    try testing.expectEqual(@as(u32, 0), f32Trunc(asF32Bits(0.5)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Trunc(asF32Bits(-0.5)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Trunc(0x8000_0000));
    try testing.expectEqual(canonical_nan_f32, f32Trunc(0x7fc0_0001));
}

test "f64 rounding preserves signed zero and canonicalizes NaN" {
    try testing.expectEqual(asF64Bits(3.0), f64Ceil(asF64Bits(2.1)));
    try testing.expectEqual(asF64Bits(-2.0), f64Ceil(asF64Bits(-2.1)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Ceil(asF64Bits(-0.5)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Ceil(0x8000_0000_0000_0000));
    try testing.expectEqual(@as(u64, 0x7ff0_0000_0000_0000), f64Ceil(0x7ff0_0000_0000_0000));
    try testing.expectEqual(canonical_nan_f64, f64Ceil(0x7ff8_0000_0000_0001));

    try testing.expectEqual(asF64Bits(-3.0), f64Floor(asF64Bits(-2.1)));
    try testing.expectEqual(asF64Bits(2.0), f64Floor(asF64Bits(2.9)));
    try testing.expectEqual(@as(u64, 0), f64Floor(asF64Bits(0.5)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Floor(0x8000_0000_0000_0000));
    try testing.expectEqual(canonical_nan_f64, f64Floor(0x7ff0_0000_0000_0001));

    try testing.expectEqual(asF64Bits(-2.0), f64Trunc(asF64Bits(-2.9)));
    try testing.expectEqual(asF64Bits(2.0), f64Trunc(asF64Bits(2.9)));
    try testing.expectEqual(@as(u64, 0), f64Trunc(asF64Bits(0.5)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Trunc(asF64Bits(-0.5)));
    try testing.expectEqual(canonical_nan_f64, f64Trunc(0x7ff8_0000_0000_0001));
}

test "f32 nearest ties to even" {
    try testing.expectEqual(@as(u32, 0), f32Nearest(asF32Bits(0.5)));
    try testing.expectEqual(asF32Bits(2.0), f32Nearest(asF32Bits(1.5)));
    try testing.expectEqual(asF32Bits(2.0), f32Nearest(asF32Bits(2.5)));
    try testing.expectEqual(asF32Bits(4.0), f32Nearest(asF32Bits(3.5)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Nearest(asF32Bits(-0.5)));
    try testing.expectEqual(asF32Bits(-2.0), f32Nearest(asF32Bits(-1.5)));
    try testing.expectEqual(asF32Bits(-2.0), f32Nearest(asF32Bits(-2.5)));
    try testing.expectEqual(asF32Bits(-4.0), f32Nearest(asF32Bits(-3.5)));
    try testing.expectEqual(@as(u32, 0), f32Nearest(asF32Bits(0.4)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Nearest(asF32Bits(-0.4)));
    try testing.expectEqual(asF32Bits(1.0), f32Nearest(asF32Bits(1.4)));
    try testing.expectEqual(asF32Bits(3.0), f32Nearest(asF32Bits(2.6)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Nearest(0x8000_0000));
    try testing.expectEqual(asF32Bits(2.0), f32Nearest(asF32Bits(2.0)));
    try testing.expectEqual(asF32Bits(8388608.0), f32Nearest(asF32Bits(8388608.0)));
    try testing.expectEqual(@as(u32, 0x7f80_0000), f32Nearest(0x7f80_0000));
    try testing.expectEqual(@as(u32, 0xff80_0000), f32Nearest(0xff80_0000));
    try testing.expectEqual(canonical_nan_f32, f32Nearest(0x7fc0_0001));
}

test "f64 nearest ties to even" {
    try testing.expectEqual(@as(u64, 0), f64Nearest(asF64Bits(0.5)));
    try testing.expectEqual(asF64Bits(2.0), f64Nearest(asF64Bits(1.5)));
    try testing.expectEqual(asF64Bits(2.0), f64Nearest(asF64Bits(2.5)));
    try testing.expectEqual(asF64Bits(4.0), f64Nearest(asF64Bits(3.5)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Nearest(asF64Bits(-0.5)));
    try testing.expectEqual(asF64Bits(-2.0), f64Nearest(asF64Bits(-1.5)));
    try testing.expectEqual(asF64Bits(-2.0), f64Nearest(asF64Bits(-2.5)));
    try testing.expectEqual(
        asF64Bits(4503599627370496.0),
        f64Nearest(asF64Bits(4503599627370495.5)),
    );
    try testing.expectEqual(
        asF64Bits(-4503599627370496.0),
        f64Nearest(asF64Bits(-4503599627370495.5)),
    );
    try testing.expectEqual(@as(u64, 0), f64Nearest(asF64Bits(0.4)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Nearest(asF64Bits(-0.4)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Nearest(0x8000_0000_0000_0000));
    try testing.expectEqual(@as(u64, 0x7ff0_0000_0000_0000), f64Nearest(0x7ff0_0000_0000_0000));
    try testing.expectEqual(canonical_nan_f64, f64Nearest(0x7ff8_0000_0000_0001));
}

test "f32 arithmetic canonicalizes NaN output" {
    const one = asF32Bits(1.0);
    const inf: u32 = 0x7f80_0000;
    const ninf: u32 = 0xff80_0000;
    try testing.expectEqual(asF32Bits(4.0), f32Add(asF32Bits(1.5), asF32Bits(2.5)));
    try testing.expectEqual(@as(u32, 0), f32Sub(one, one));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Add(0x8000_0000, 0x8000_0000));
    try testing.expectEqual(@as(u32, 0), f32Add(0x8000_0000, 0));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Mul(asF32Bits(-1.0), 0));
    try testing.expectEqual(asF32Bits(-6.0), f32Mul(asF32Bits(-2.0), asF32Bits(3.0)));
    try testing.expectEqual(inf, f32Div(one, 0));
    try testing.expectEqual(ninf, f32Div(asF32Bits(-1.0), 0));
    try testing.expectEqual(asF32Bits(2.0), f32Sqrt(asF32Bits(4.0)));
    try testing.expectEqual(asF32Bits(0.5), f32Sqrt(asF32Bits(0.25)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32Sqrt(0x8000_0000));

    try testing.expectEqual(canonical_nan_f32, f32Div(0, 0));
    try testing.expectEqual(canonical_nan_f32, f32Sub(inf, inf));
    try testing.expectEqual(canonical_nan_f32, f32Mul(0, inf));
    try testing.expectEqual(canonical_nan_f32, f32Add(0x7fc0_0001, one));
    try testing.expectEqual(canonical_nan_f32, f32Sqrt(asF32Bits(-1.0)));
    try testing.expectEqual(canonical_nan_f32, f32Div(0x7f80_0001, one));
}

test "f64 arithmetic canonicalizes NaN output" {
    const one = asF64Bits(1.0);
    const inf: u64 = 0x7ff0_0000_0000_0000;
    const ninf: u64 = 0xfff0_0000_0000_0000;
    try testing.expectEqual(asF64Bits(4.0), f64Add(asF64Bits(1.5), asF64Bits(2.5)));
    try testing.expectEqual(@as(u64, 0), f64Sub(one, one));
    try testing.expectEqual(
        @as(u64, 0x8000_0000_0000_0000),
        f64Add(0x8000_0000_0000_0000, 0x8000_0000_0000_0000),
    );
    try testing.expectEqual(asF64Bits(-6.0), f64Mul(asF64Bits(-2.0), asF64Bits(3.0)));
    try testing.expectEqual(inf, f64Div(one, 0));
    try testing.expectEqual(ninf, f64Div(asF64Bits(-1.0), 0));
    try testing.expectEqual(asF64Bits(2.0), f64Sqrt(asF64Bits(4.0)));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64Sqrt(0x8000_0000_0000_0000));
    try testing.expectEqual(canonical_nan_f64, f64Div(0, 0));
    try testing.expectEqual(canonical_nan_f64, f64Sub(inf, inf));
    try testing.expectEqual(canonical_nan_f64, f64Mul(0, inf));
    try testing.expectEqual(canonical_nan_f64, f64Add(0x7ff8_0000_0000_0001, one));
    try testing.expectEqual(canonical_nan_f64, f64Sub(0x7ff0_0000_0000_0001, one));
    try testing.expectEqual(canonical_nan_f64, f64Sqrt(asF64Bits(-1.0)));
}

test "f32 min and max follow spec NaN and zero rules" {
    const one = asF32Bits(1.0);
    const two = asF32Bits(2.0);
    const pzero: u32 = 0;
    const nzero: u32 = 0x8000_0000;
    try testing.expectEqual(one, f32Min(one, two));
    try testing.expectEqual(one, f32Min(two, one));
    try testing.expectEqual(two, f32Max(one, two));
    try testing.expectEqual(two, f32Max(two, one));
    try testing.expectEqual(nzero, f32Min(nzero, pzero));
    try testing.expectEqual(nzero, f32Min(pzero, nzero));
    try testing.expectEqual(nzero, f32Min(nzero, nzero));
    try testing.expectEqual(pzero, f32Min(pzero, pzero));
    try testing.expectEqual(pzero, f32Max(nzero, pzero));
    try testing.expectEqual(pzero, f32Max(pzero, nzero));
    try testing.expectEqual(nzero, f32Max(nzero, nzero));
    try testing.expectEqual(pzero, f32Max(pzero, pzero));
    try testing.expectEqual(canonical_nan_f32, f32Min(0x7fc0_0001, one));
    try testing.expectEqual(canonical_nan_f32, f32Min(one, 0x7fc0_0001));
    try testing.expectEqual(canonical_nan_f32, f32Max(0x7f80_0001, one));
    try testing.expectEqual(canonical_nan_f32, f32Max(one, 0x7f80_0001));
    try testing.expectEqual(canonical_nan_f32, f32Min(0x7fc0_0001, 0x7fc0_0002));
    try testing.expectEqual(canonical_nan_f32, f32Max(0x7fc0_0001, 0x7fc0_0002));
    try testing.expectEqual(asF32Bits(-2.0), f32Min(asF32Bits(-2.0), asF32Bits(-1.0)));
    try testing.expectEqual(asF32Bits(-1.0), f32Max(asF32Bits(-2.0), asF32Bits(-1.0)));
}

test "f64 min and max follow spec NaN and zero rules" {
    const one = asF64Bits(1.0);
    const two = asF64Bits(2.0);
    const pzero: u64 = 0;
    const nzero: u64 = 0x8000_0000_0000_0000;
    try testing.expectEqual(one, f64Min(one, two));
    try testing.expectEqual(one, f64Min(two, one));
    try testing.expectEqual(two, f64Max(one, two));
    try testing.expectEqual(two, f64Max(two, one));
    try testing.expectEqual(nzero, f64Min(nzero, pzero));
    try testing.expectEqual(nzero, f64Min(pzero, nzero));
    try testing.expectEqual(nzero, f64Min(nzero, nzero));
    try testing.expectEqual(pzero, f64Min(pzero, pzero));
    try testing.expectEqual(pzero, f64Max(nzero, pzero));
    try testing.expectEqual(pzero, f64Max(pzero, nzero));
    try testing.expectEqual(nzero, f64Max(nzero, nzero));
    try testing.expectEqual(pzero, f64Max(pzero, pzero));
    try testing.expectEqual(canonical_nan_f64, f64Min(0x7ff8_0000_0000_0001, one));
    try testing.expectEqual(canonical_nan_f64, f64Min(one, 0x7ff0_0000_0000_0001));
    try testing.expectEqual(canonical_nan_f64, f64Max(0x7ff8_0000_0000_0001, one));
    try testing.expectEqual(canonical_nan_f64, f64Max(one, 0x7ff0_0000_0000_0001));
    try testing.expectEqual(asF64Bits(-2.0), f64Min(asF64Bits(-2.0), asF64Bits(-1.0)));
    try testing.expectEqual(asF64Bits(-1.0), f64Max(asF64Bits(-2.0), asF64Bits(-1.0)));
}

test "f32 comparisons follow IEEE NaN rules" {
    const one = asF32Bits(1.0);
    const two = asF32Bits(2.0);
    const nan_payload: u32 = 0x7fc0_0001;
    const pzero: u32 = 0;
    const nzero: u32 = 0x8000_0000;
    const inf: u32 = 0x7f80_0000;
    const ninf: u32 = 0xff80_0000;

    try testing.expect(f32Eq(one, one));
    try testing.expect(!f32Eq(one, two));
    try testing.expect(f32Eq(pzero, nzero));
    try testing.expect(!f32Eq(nan_payload, nan_payload));
    try testing.expect(!f32Eq(nan_payload, one));
    try testing.expect(f32Ne(nan_payload, nan_payload));
    try testing.expect(f32Ne(nan_payload, one));
    try testing.expect(!f32Ne(one, one));
    try testing.expect(!f32Lt(nan_payload, one));
    try testing.expect(!f32Lt(one, nan_payload));
    try testing.expect(!f32Lt(0x7f80_0001, one));
    try testing.expect(!f32Gt(one, nan_payload));
    try testing.expect(!f32Gt(nan_payload, nan_payload));
    try testing.expect(!f32Le(nan_payload, nan_payload));
    try testing.expect(!f32Le(one, nan_payload));
    try testing.expect(!f32Ge(nan_payload, one));
    try testing.expect(!f32Ge(nan_payload, nan_payload));
    try testing.expect(f32Lt(asF32Bits(-1.0), one));
    try testing.expect(f32Gt(two, one));
    try testing.expect(f32Le(one, one));
    try testing.expect(f32Le(one, two));
    try testing.expect(!f32Le(two, one));
    try testing.expect(f32Ge(one, one));
    try testing.expect(f32Ge(two, one));
    try testing.expect(!f32Ge(one, two));
    try testing.expect(!f32Lt(pzero, nzero));
    try testing.expect(f32Le(pzero, nzero));
    try testing.expect(f32Le(nzero, pzero));
    try testing.expect(f32Ge(pzero, nzero));
    try testing.expect(!f32Gt(pzero, nzero));
    try testing.expect(f32Lt(ninf, one));
    try testing.expect(f32Gt(inf, one));
    try testing.expect(!f32Lt(inf, inf));
    try testing.expect(f32Le(inf, inf));
    try testing.expect(f32Ge(ninf, ninf));
}

test "f64 comparisons follow IEEE NaN rules" {
    const one = asF64Bits(1.0);
    const two = asF64Bits(2.0);
    const nan_payload: u64 = 0x7ff8_0000_0000_0001;
    const pzero: u64 = 0;
    const nzero: u64 = 0x8000_0000_0000_0000;
    const inf: u64 = 0x7ff0_0000_0000_0000;
    const ninf: u64 = 0xfff0_0000_0000_0000;

    try testing.expect(f64Eq(one, one));
    try testing.expect(!f64Eq(one, two));
    try testing.expect(f64Eq(pzero, nzero));
    try testing.expect(!f64Eq(nan_payload, nan_payload));
    try testing.expect(f64Ne(nan_payload, nan_payload));
    try testing.expect(f64Ne(nan_payload, one));
    try testing.expect(!f64Ne(one, one));
    try testing.expect(!f64Lt(nan_payload, one));
    try testing.expect(!f64Gt(one, nan_payload));
    try testing.expect(!f64Le(one, nan_payload));
    try testing.expect(!f64Ge(nan_payload, one));
    try testing.expect(!f64Le(nan_payload, nan_payload));
    try testing.expect(!f64Ge(nan_payload, nan_payload));
    try testing.expect(f64Lt(asF64Bits(-1.0), one));
    try testing.expect(f64Gt(two, one));
    try testing.expect(f64Le(one, one));
    try testing.expect(f64Le(one, two));
    try testing.expect(!f64Le(two, one));
    try testing.expect(f64Ge(two, one));
    try testing.expect(!f64Ge(one, two));
    try testing.expect(!f64Lt(pzero, nzero));
    try testing.expect(f64Le(pzero, nzero));
    try testing.expect(f64Le(nzero, pzero));
    try testing.expect(f64Ge(pzero, nzero));
    try testing.expect(f64Lt(ninf, one));
    try testing.expect(f64Gt(inf, one));
    try testing.expect(!f64Lt(inf, inf));
    try testing.expect(f64Le(inf, inf));
    try testing.expect(f64Ge(ninf, ninf));
}

test "i32 trunc from f32 checks range and NaN" {
    try testing.expectEqual(@as(u32, 1), try i32TruncF32S(asF32Bits(1.9)));
    try testing.expectEqual(@as(u32, 0xffff_ffff), try i32TruncF32S(asF32Bits(-1.9)));
    try testing.expectEqual(@as(u32, 2147483520), try i32TruncF32S(asF32Bits(2147483520.0)));
    try testing.expectEqual(@as(u32, 0x8000_0000), try i32TruncF32S(asF32Bits(-2147483648.0)));
    try testing.expectError(error.IntegerOverflow, i32TruncF32S(asF32Bits(2147483648.0)));
    try testing.expectError(error.IntegerOverflow, i32TruncF32S(asF32Bits(-2147483904.0)));
    // NaN traps with invalid conversion; infinities overflow.
    try testing.expectError(error.InvalidConversionToInteger, i32TruncF32S(0x7fc0_0001));
    try testing.expectError(error.InvalidConversionToInteger, i32TruncF32S(0xffc0_0001));
    try testing.expectError(error.IntegerOverflow, i32TruncF32S(0x7f80_0000));
    try testing.expectError(error.IntegerOverflow, i32TruncF32S(0xff80_0000));

    try testing.expectEqual(@as(u32, 0), try i32TruncF32U(asF32Bits(-0.9)));
    try testing.expectEqual(@as(u32, 1), try i32TruncF32U(asF32Bits(1.9)));
    try testing.expectEqual(@as(u32, 4294967040), try i32TruncF32U(asF32Bits(4294967040.0)));
    try testing.expectError(error.IntegerOverflow, i32TruncF32U(asF32Bits(-1.0)));
    try testing.expectError(error.IntegerOverflow, i32TruncF32U(asF32Bits(4294967296.0)));
    try testing.expectError(error.InvalidConversionToInteger, i32TruncF32U(0x7f80_0001));
    try testing.expectError(error.IntegerOverflow, i32TruncF32U(0x7f80_0000));
    try testing.expectError(error.IntegerOverflow, i32TruncF32U(0xff80_0000));
}

test "i32 trunc from f64 checks fractional boundaries" {
    try testing.expectEqual(@as(u32, 2147483647), try i32TruncF64S(asF64Bits(2147483647.9)));
    try testing.expectEqual(@as(u32, 0x8000_0000), try i32TruncF64S(asF64Bits(-2147483648.9)));
    try testing.expectError(error.IntegerOverflow, i32TruncF64S(asF64Bits(2147483648.0)));
    try testing.expectError(error.IntegerOverflow, i32TruncF64S(asF64Bits(-2147483649.0)));
    try testing.expectError(error.InvalidConversionToInteger, i32TruncF64S(0x7ff8_0000_0000_0001));
    try testing.expectError(error.IntegerOverflow, i32TruncF64S(0x7ff0_0000_0000_0000));
    try testing.expectError(error.IntegerOverflow, i32TruncF64S(0xfff0_0000_0000_0000));

    try testing.expectEqual(@as(u32, 4294967295), try i32TruncF64U(asF64Bits(4294967295.9)));
    try testing.expectEqual(@as(u32, 0), try i32TruncF64U(asF64Bits(-0.9)));
    try testing.expectError(error.IntegerOverflow, i32TruncF64U(asF64Bits(4294967296.0)));
    try testing.expectError(error.IntegerOverflow, i32TruncF64U(asF64Bits(-1.0)));
    try testing.expectError(error.InvalidConversionToInteger, i32TruncF64U(0x7ff8_0000_0000_0001));
    try testing.expectError(error.IntegerOverflow, i32TruncF64U(0xfff0_0000_0000_0000));
}

test "i64 trunc from f32 checks range and NaN" {
    try testing.expectEqual(
        @as(u64, 9223371487098961920),
        try i64TruncF32S(asF32Bits(9223371487098961920.0)),
    );
    try testing.expectEqual(
        @as(u64, 0x8000_0000_0000_0000),
        try i64TruncF32S(asF32Bits(-9223372036854775808.0)),
    );
    try testing.expectEqual(@as(u64, 1), try i64TruncF32S(asF32Bits(1.9)));
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), try i64TruncF32S(asF32Bits(-1.9)));
    try testing.expectError(
        error.IntegerOverflow,
        i64TruncF32S(asF32Bits(9223372036854775808.0)),
    );
    try testing.expectError(
        error.IntegerOverflow,
        i64TruncF32S(asF32Bits(-9223373136366403584.0)),
    );
    try testing.expectError(error.InvalidConversionToInteger, i64TruncF32S(0x7fc0_0001));
    try testing.expectError(error.IntegerOverflow, i64TruncF32S(0x7f80_0000));
    try testing.expectError(error.IntegerOverflow, i64TruncF32S(0xff80_0000));

    try testing.expectEqual(
        @as(u64, 18446742974197923840),
        try i64TruncF32U(asF32Bits(18446742974197923840.0)),
    );
    try testing.expectEqual(@as(u64, 0), try i64TruncF32U(asF32Bits(-0.9)));
    try testing.expectError(
        error.IntegerOverflow,
        i64TruncF32U(asF32Bits(18446744073709551616.0)),
    );
    try testing.expectError(error.IntegerOverflow, i64TruncF32U(asF32Bits(-1.0)));
    try testing.expectError(error.InvalidConversionToInteger, i64TruncF32U(0x7fc0_0001));
    try testing.expectError(error.IntegerOverflow, i64TruncF32U(0x7f80_0000));
}

test "i64 trunc from f64 checks range and NaN" {
    try testing.expectEqual(
        @as(u64, 9223372036854774784),
        try i64TruncF64S(asF64Bits(9223372036854774784.0)),
    );
    try testing.expectEqual(
        @as(u64, 0x8000_0000_0000_0000),
        try i64TruncF64S(asF64Bits(-9223372036854775808.0)),
    );
    try testing.expectEqual(@as(u64, 1), try i64TruncF64S(asF64Bits(1.9)));
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), try i64TruncF64S(asF64Bits(-1.9)));
    try testing.expectError(
        error.IntegerOverflow,
        i64TruncF64S(asF64Bits(9223372036854775808.0)),
    );
    try testing.expectError(
        error.IntegerOverflow,
        i64TruncF64S(asF64Bits(-9223372036854777856.0)),
    );
    try testing.expectError(error.InvalidConversionToInteger, i64TruncF64S(0x7ff0_0000_0000_0001));
    try testing.expectError(error.IntegerOverflow, i64TruncF64S(0x7ff0_0000_0000_0000));
    try testing.expectError(error.IntegerOverflow, i64TruncF64S(0xfff0_0000_0000_0000));

    try testing.expectEqual(
        @as(u64, 18446744073709549568),
        try i64TruncF64U(asF64Bits(18446744073709549568.0)),
    );
    try testing.expectEqual(@as(u64, 0), try i64TruncF64U(asF64Bits(-0.9)));
    try testing.expectError(
        error.IntegerOverflow,
        i64TruncF64U(asF64Bits(18446744073709551616.0)),
    );
    try testing.expectError(error.IntegerOverflow, i64TruncF64U(asF64Bits(-1.0)));
    try testing.expectError(error.InvalidConversionToInteger, i64TruncF64U(0x7ff0_0000_0000_0001));
    try testing.expectError(error.IntegerOverflow, i64TruncF64U(0x7ff0_0000_0000_0000));
    try testing.expectError(error.IntegerOverflow, i64TruncF64U(0xfff0_0000_0000_0000));
}

test "i32 saturating truncations" {
    try testing.expectEqual(@as(u32, 0), i32TruncSatF32S(0x7fc0_0001));
    try testing.expectEqual(@as(u32, 0), i32TruncSatF32S(0x8000_0000));
    try testing.expectEqual(@as(u32, 0x7fff_ffff), i32TruncSatF32S(0x7f80_0000));
    try testing.expectEqual(@as(u32, 0x8000_0000), i32TruncSatF32S(0xff80_0000));
    try testing.expectEqual(@as(u32, 0x7fff_ffff), i32TruncSatF32S(asF32Bits(2147483648.0)));
    try testing.expectEqual(@as(u32, 0x8000_0000), i32TruncSatF32S(asF32Bits(-2147483904.0)));
    try testing.expectEqual(@as(u32, 1), i32TruncSatF32S(asF32Bits(1.9)));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32TruncSatF32S(asF32Bits(-1.9)));

    try testing.expectEqual(@as(u32, 0), i32TruncSatF32U(0x7fc0_0001));
    try testing.expectEqual(@as(u32, 0), i32TruncSatF32U(asF32Bits(-1.0)));
    try testing.expectEqual(@as(u32, 0), i32TruncSatF32U(0xff80_0000));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32TruncSatF32U(asF32Bits(4294967296.0)));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32TruncSatF32U(0x7f80_0000));
    try testing.expectEqual(@as(u32, 1), i32TruncSatF32U(asF32Bits(1.9)));

    try testing.expectEqual(@as(u32, 0), i32TruncSatF64S(asF64Bits(-0.9)));
    try testing.expectEqual(@as(u32, 0x7fff_ffff), i32TruncSatF64S(asF64Bits(2147483648.0)));
    try testing.expectEqual(@as(u32, 0x8000_0000), i32TruncSatF64S(asF64Bits(-2147483649.0)));
    try testing.expectEqual(@as(u32, 0), i32TruncSatF64S(0x7ff8_0000_0000_0001));
    try testing.expectEqual(@as(u32, 2147483647), i32TruncSatF64S(asF64Bits(2147483647.9)));

    try testing.expectEqual(@as(u32, 0), i32TruncSatF64U(asF64Bits(-1.0)));
    try testing.expectEqual(@as(u32, 0xffff_ffff), i32TruncSatF64U(asF64Bits(4294967296.0)));
    try testing.expectEqual(@as(u32, 4294967295), i32TruncSatF64U(asF64Bits(4294967295.9)));
    try testing.expectEqual(@as(u32, 0), i32TruncSatF64U(0x7ff8_0000_0000_0001));
}

test "i64 saturating truncations" {
    try testing.expectEqual(@as(u64, 0), i64TruncSatF32S(0x7fc0_0001));
    try testing.expectEqual(@as(u64, 0x7fff_ffff_ffff_ffff), i64TruncSatF32S(0x7f80_0000));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), i64TruncSatF32S(0xff80_0000));
    try testing.expectEqual(
        @as(u64, 0x7fff_ffff_ffff_ffff),
        i64TruncSatF32S(asF32Bits(9223372036854775808.0)),
    );
    try testing.expectEqual(
        @as(u64, 0x8000_0000_0000_0000),
        i64TruncSatF32S(asF32Bits(-9223373136366403584.0)),
    );
    try testing.expectEqual(@as(u64, 1), i64TruncSatF32S(asF32Bits(1.9)));

    try testing.expectEqual(@as(u64, 0), i64TruncSatF32U(0x7fc0_0001));
    try testing.expectEqual(@as(u64, 0), i64TruncSatF32U(asF32Bits(-1.0)));
    try testing.expectEqual(
        @as(u64, 0xffff_ffff_ffff_ffff),
        i64TruncSatF32U(asF32Bits(18446744073709551616.0)),
    );
    try testing.expectEqual(@as(u64, 1), i64TruncSatF32U(asF32Bits(1.9)));

    try testing.expectEqual(
        @as(u64, 0x7fff_ffff_ffff_ffff),
        i64TruncSatF64S(asF64Bits(9223372036854775808.0)),
    );
    try testing.expectEqual(
        @as(u64, 0x8000_0000_0000_0000),
        i64TruncSatF64S(asF64Bits(-9223372036854777856.0)),
    );
    try testing.expectEqual(@as(u64, 0), i64TruncSatF64S(0x7ff8_0000_0000_0001));
    try testing.expectEqual(
        @as(u64, 0x8000_0000_0000_0000),
        i64TruncSatF64S(0xfff0_0000_0000_0000),
    );

    try testing.expectEqual(@as(u64, 0), i64TruncSatF64U(0x7ff8_0000_0000_0001));
    try testing.expectEqual(@as(u64, 0), i64TruncSatF64U(asF64Bits(-1.0)));
    try testing.expectEqual(
        @as(u64, 0xffff_ffff_ffff_ffff),
        i64TruncSatF64U(asF64Bits(18446744073709551616.0)),
    );
    try testing.expectEqual(
        @as(u64, 0xffff_ffff_ffff_ffff),
        i64TruncSatF64U(0x7ff0_0000_0000_0000),
    );
}

test "integer to float conversions round to nearest even" {
    try testing.expectEqual(asF32Bits(1.0), f32ConvertI32S(1));
    try testing.expectEqual(asF32Bits(-1.0), f32ConvertI32S(0xffff_ffff));
    try testing.expectEqual(@as(u32, 0xcf00_0000), f32ConvertI32S(0x8000_0000));
    try testing.expectEqual(@as(u32, 0x4f00_0000), f32ConvertI32S(0x7fff_ffff));
    try testing.expectEqual(@as(u32, 0x4b80_0000), f32ConvertI32S(0x0100_0001));
    try testing.expectEqual(asF32Bits(4294967296.0), f32ConvertI32U(0xffff_ffff));
    try testing.expectEqual(asF32Bits(0.0), f32ConvertI32U(0));
    try testing.expectEqual(@as(u32, 0xdf00_0000), f32ConvertI64S(0x8000_0000_0000_0000));
    try testing.expectEqual(@as(u32, 0x5f80_0000), f32ConvertI64U(0xffff_ffff_ffff_ffff));
    try testing.expectEqual(@as(u32, 0x4b80_0000), f32ConvertI64U(0x0100_0001));

    try testing.expectEqual(asF64Bits(1.0), f64ConvertI32S(1));
    try testing.expectEqual(asF64Bits(-1.0), f64ConvertI32S(0xffff_ffff));
    try testing.expectEqual(asF64Bits(4294967295.0), f64ConvertI32U(0xffff_ffff));
    try testing.expectEqual(@as(u64, 0x43e0_0000_0000_0000), f64ConvertI64S(0x7fff_ffff_ffff_ffff));
    try testing.expectEqual(@as(u64, 0xc3e0_0000_0000_0000), f64ConvertI64S(0x8000_0000_0000_0000));
    try testing.expectEqual(@as(u64, 0x43f0_0000_0000_0000), f64ConvertI64U(0xffff_ffff_ffff_ffff));
    try testing.expectEqual(@as(u64, 0x4340_0000_0000_0000), f64ConvertI64S(9007199254740993));
}

test "demote and promote canonicalize NaN and preserve values" {
    try testing.expectEqual(@as(u32, 0x3fc0_0000), f32DemoteF64(asF64Bits(1.5)));
    try testing.expectEqual(@as(u64, 0x3ff8_0000_0000_0000), f64PromoteF32(asF32Bits(1.5)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32DemoteF64(0x8000_0000_0000_0000));
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64PromoteF32(0x8000_0000));
    try testing.expectEqual(@as(u32, 0x7f80_0000), f32DemoteF64(asF64Bits(1e300)));
    try testing.expectEqual(@as(u32, 0xff80_0000), f32DemoteF64(asF64Bits(-1e300)));
    try testing.expectEqual(@as(u32, 0), f32DemoteF64(asF64Bits(1e-300)));
    try testing.expectEqual(@as(u32, 0x8000_0000), f32DemoteF64(asF64Bits(-1e-300)));
    try testing.expectEqual(@as(u64, 0x7ff0_0000_0000_0000), f64PromoteF32(0x7f80_0000));
    try testing.expectEqual(@as(u64, 0xfff0_0000_0000_0000), f64PromoteF32(0xff80_0000));
    try testing.expectEqual(canonical_nan_f32, f32DemoteF64(0x7ff8_0000_0000_0001));
    try testing.expectEqual(canonical_nan_f32, f32DemoteF64(0x7ff0_0000_0000_0001));
    try testing.expectEqual(canonical_nan_f64, f64PromoteF32(0x7fc0_0001));
    try testing.expectEqual(canonical_nan_f64, f64PromoteF32(0x7f80_0001));
    try testing.expectEqual(canonical_nan_f64, f64PromoteF32(0xffc0_0001));
    try testing.expectEqual(@as(u32, 0x7f80_0000), f32DemoteF64(0x7ff0_0000_0000_0000));
    try testing.expectEqual(@as(u32, 0xff80_0000), f32DemoteF64(0xfff0_0000_0000_0000));
}

test "wrap extend reinterpret preserve bits" {
    try testing.expectEqual(@as(u32, 0x9abc_def0), i32WrapI64(0x1234_5678_9abc_def0));
    try testing.expectEqual(@as(u64, 0xffff_ffff_8000_0000), i64ExtendI32S(0x8000_0000));
    try testing.expectEqual(@as(u64, 0x0000_0000_8000_0000), i64ExtendI32U(0x8000_0000));
    try testing.expectEqual(@as(u64, 0x0000_0000_7fff_ffff), i64ExtendI32S(0x7fff_ffff));
    try testing.expectEqual(@as(u64, 0x0000_0000_ffff_ffff), i64ExtendI32U(0xffff_ffff));

    try testing.expectEqual(@as(u32, 0xdead_beef), i32ReinterpretF32(0xdead_beef));
    try testing.expectEqual(@as(u32, 0xdead_beef), f32ReinterpretI32(0xdead_beef));
    try testing.expectEqual(
        @as(u64, 0xdead_beef_cafe_babe),
        i64ReinterpretF64(0xdead_beef_cafe_babe),
    );
    try testing.expectEqual(
        @as(u64, 0xdead_beef_cafe_babe),
        f64ReinterpretI64(0xdead_beef_cafe_babe),
    );
    try testing.expectEqual(@as(u32, 0x7fc0_0007), f32ReinterpretI32(0x7fc0_0007));
    try testing.expectEqual(
        @as(u64, 0x7ff8_0000_0000_0007),
        f64ReinterpretI64(0x7ff8_0000_0000_0007),
    );
}
