// ziglint-ignore: Z040
//! Decoded instruction representation produced by the validator.
//!
//! One `Op` tag per in-scope WebAssembly instruction: core 2.0 plus the
//! in-scope proposals (sign extension, nontrapping float-to-int, multi-value,
//! mutable globals, extended const, bulk memory, reference types). Prefixed
//! `0xFC` miscellaneous instructions are flattened into their own tags.

/// Operand of a memory load/store: `alignment` is the log2 alignment from the
/// encoding, validated against the natural alignment of the access.
pub const MemArg = struct {
    offset: u32,
    alignment: u32,
};

/// Resolved block type: the counts of params and results of a `block`, `loop`
/// or `if` type. Slices live in the validated module's func type table.
pub const BlockSig = struct {
    params_count: u32,
    results_count: u32,
};

pub const Imm = union(enum) {
    none,
    /// Type/function/local/global/table/memory/segment index or `ref.func`.
    idx: u32,
    /// Branch target index into `ValidatedFn.targets`.
    target: u32,
    /// Block signature for `block`, `loop`, `if`.
    block: BlockSig,
    memarg: MemArg,
    i32: i32,
    i64: i64,
    /// f32 const as raw bits.
    f32: u32,
    /// f64 const as raw bits.
    f64: u64,
    /// `br_table`: index of the first arm in `ValidatedFn.targets` (via the
    /// `br_table` flattened list), arm count, and default target index.
    br_table: struct { start: u32, count: u32, default: u32 },
    call_indirect: struct { type_index: u32, table_index: u32 },
    /// Bulk ops: memory.init/copy/fill, table.init/copy/grow/fill.
    misc: struct { a: u32, b: u32 },
};

pub const Instr = struct {
    op: Op,
    offset: u32,
    imm: Imm,
};

pub const Op = enum(u16) {
    // Control.
    unreachable_,
    nop,
    block,
    loop,
    if_x,
    else_x,
    end,
    br,
    br_if,
    br_table,
    return_x,
    call,
    call_indirect,

    // Parametric.
    drop,
    select,
    select_t,

    // Variable.
    local_get,
    local_set,
    local_tee,
    global_get,
    global_set,

    // Table.
    table_get,
    table_set,

    // Memory.
    i32_load,
    i64_load,
    f32_load,
    f64_load,
    i32_load8_s,
    i32_load8_u,
    i32_load16_s,
    i32_load16_u,
    i64_load8_s,
    i64_load8_u,
    i64_load16_s,
    i64_load16_u,
    i64_load32_s,
    i64_load32_u,
    i32_store,
    i64_store,
    f32_store,
    f64_store,
    i32_store8,
    i32_store16,
    i64_store8,
    i64_store16,
    i64_store32,
    memory_size,
    memory_grow,

    // Constants.
    i32_const,
    i64_const,
    f32_const,
    f64_const,

    // i32 comparisons.
    i32_eqz,
    i32_eq,
    i32_ne,
    i32_lt_s,
    i32_lt_u,
    i32_gt_s,
    i32_gt_u,
    i32_le_s,
    i32_le_u,
    i32_ge_s,
    i32_ge_u,

    // i64 comparisons.
    i64_eqz,
    i64_eq,
    i64_ne,
    i64_lt_s,
    i64_lt_u,
    i64_gt_s,
    i64_gt_u,
    i64_le_s,
    i64_le_u,
    i64_ge_s,
    i64_ge_u,

    // f32 comparisons.
    f32_eq,
    f32_ne,
    f32_lt,
    f32_gt,
    f32_le,
    f32_ge,

    // f64 comparisons.
    f64_eq,
    f64_ne,
    f64_lt,
    f64_gt,
    f64_le,
    f64_ge,

    // i32 arithmetic.
    i32_clz,
    i32_ctz,
    i32_popcnt,
    i32_add,
    i32_sub,
    i32_mul,
    i32_div_s,
    i32_div_u,
    i32_rem_s,
    i32_rem_u,
    i32_and,
    i32_or,
    i32_xor,
    i32_shl,
    i32_shr_s,
    i32_shr_u,
    i32_rotl,
    i32_rotr,

    // i64 arithmetic.
    i64_clz,
    i64_ctz,
    i64_popcnt,
    i64_add,
    i64_sub,
    i64_mul,
    i64_div_s,
    i64_div_u,
    i64_rem_s,
    i64_rem_u,
    i64_and,
    i64_or,
    i64_xor,
    i64_shl,
    i64_shr_s,
    i64_shr_u,
    i64_rotl,
    i64_rotr,

    // f32 arithmetic.
    f32_abs,
    f32_neg,
    f32_ceil,
    f32_floor,
    f32_trunc,
    f32_nearest,
    f32_sqrt,
    f32_add,
    f32_sub,
    f32_mul,
    f32_div,
    f32_min,
    f32_max,
    f32_copysign,

    // f64 arithmetic.
    f64_abs,
    f64_neg,
    f64_ceil,
    f64_floor,
    f64_trunc,
    f64_nearest,
    f64_sqrt,
    f64_add,
    f64_sub,
    f64_mul,
    f64_div,
    f64_min,
    f64_max,
    f64_copysign,

    // Conversions.
    i32_wrap_i64,
    i32_trunc_f32_s,
    i32_trunc_f32_u,
    i32_trunc_f64_s,
    i32_trunc_f64_u,
    i64_extend_i32_s,
    i64_extend_i32_u,
    i64_trunc_f32_s,
    i64_trunc_f32_u,
    i64_trunc_f64_s,
    i64_trunc_f64_u,
    f32_convert_i32_s,
    f32_convert_i32_u,
    f32_convert_i64_s,
    f32_convert_i64_u,
    f32_demote_f64,
    f64_convert_i32_s,
    f64_convert_i32_u,
    f64_convert_i64_s,
    f64_convert_i64_u,
    f64_promote_f32,
    i32_reinterpret_f32,
    i64_reinterpret_f64,
    f32_reinterpret_i32,
    f64_reinterpret_i64,

    // Sign extension.
    i32_extend8_s,
    i32_extend16_s,
    i64_extend8_s,
    i64_extend16_s,
    i64_extend32_s,

    // Reference types.
    ref_null,
    ref_is_null,
    ref_func,

    // Nontrapping float-to-int (0xFC 0..7).
    i32_trunc_sat_f32_s,
    i32_trunc_sat_f32_u,
    i32_trunc_sat_f64_s,
    i32_trunc_sat_f64_u,
    i64_trunc_sat_f32_s,
    i64_trunc_sat_f32_u,
    i64_trunc_sat_f64_s,
    i64_trunc_sat_f64_u,

    // Bulk memory and table (0xFC 8..17).
    memory_init,
    data_drop,
    memory_copy,
    memory_fill,
    table_init,
    elem_drop,
    table_copy,
    table_grow,
    table_size,
    table_fill,
};
