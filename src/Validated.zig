// ziglint-ignore: Z040
//! Validated module representation: decoded function bodies, resolved branch
//! targets, constant expressions, and the merged index spaces the interpreter
//! executes against.

const Instr = @import("Instr.zig");
const Value = @import("Value.zig");
const FuncType = Value.FuncType;
const GlobalType = Value.GlobalType;
const MemoryType = Value.MemoryType;
const TableType = Value.TableType;
const Valtype = Value.Valtype;

/// Resolved branch target. `height` is the operand-stack height relative to
/// the frame's operand base; `arity` is the number of values copied down on
/// the branch.
pub const Target = struct {
    pc: u32,
    height: u32,
    arity: u32,
};

pub const ValidatedFn = struct {
    code: []const Instr.Instr,
    targets: []const Target,
    /// Flattened arm target indices referenced by `br_table` instructions.
    br_table: []const u32,
    /// Params plus declared locals.
    local_count: u32,
    /// Peak operand stack height above locals.
    max_stack: u32,
    /// Module byte offset of the first body opcode.
    body_offset: u32,
    param_count: u32,
    result_count: u32,
};

/// Constant expression operation, restricted to the in-scope constant
/// instructions and extended-const arithmetic.
pub const ConstOp = union(enum) {
    i32: i32,
    i64: i64,
    f32: f32,
    f64: f64,
    global_get: u32,
    i32_add,
    i32_sub,
    i32_mul,
    i64_add,
    i64_sub,
    i64_mul,
    ref_null,
    ref_func: u32,
};

/// Element segment initializer expression.
pub const ElemExpr = union(enum) {
    null_ref,
    func: u32,
    global_get: u32,
};

pub const ValidatedGlobal = struct {
    type: GlobalType,
    init: []const ConstOp,
};

pub const ValidatedModule = struct {
    funcs: []const ValidatedFn,
    /// Defined globals only.
    globals: []const ValidatedGlobal,
    /// Active element offsets; null for passive/declarative segments.
    elem_offsets: []const ?[]const ConstOp,
    /// Active data offsets; null for passive segments.
    data_offsets: []const ?[]const ConstOp,
    /// Per element segment initializer expressions.
    elem_inits: []const []const ElemExpr,
    /// All globals, imports first.
    global_types: []const GlobalType,
    /// All functions, imports first.
    func_types: []const FuncType,
    table_types: []const TableType,
    memory_types: []const MemoryType,
    elem_types: []const Valtype,
    data_count: u32,
    import_func_count: u32,
    has_memory: bool,
    has_table: bool,
};
