// ziglint-ignore: Z040
//! Section-level view of a decoded WebAssembly module.
//!
//! Every slice borrows the original module bytes; only arrays of structs and
//! scalar lists are allocated by the decoder. Function bodies are kept as raw
//! byte spans so the validator can decode them once.

const Value = @import("Value.zig");

pub const FuncType = Value.FuncType;
pub const GlobalType = Value.GlobalType;
pub const MemoryType = Value.MemoryType;
pub const ResizableLimits = Value.ResizableLimits;
pub const TableType = Value.TableType;
pub const Valtype = Value.Valtype;

/// Byte span of one constant expression: the instruction bytes including the
/// terminating `0x0B`, borrowed from the module.
pub const ConstExpr = struct { offset: u32, bytes: []const u8 };

pub const ImportDesc = union(enum) {
    func: u32,
    table: TableType,
    memory: MemoryType,
    global: GlobalType,
};

pub const ImportEntry = struct {
    module: []const u8,
    name: []const u8,
    desc: ImportDesc,
    offset: u32,
};

pub const ExternalKind = enum(u8) { func = 0, table = 1, memory = 2, global = 3 };

pub const ExportEntry = struct {
    name: []const u8,
    kind: ExternalKind,
    index: u32,
    offset: u32,
};

pub const GlobalDef = struct { type: GlobalType, init: ConstExpr };

pub const ElemMode = enum { active, passive, declarative };

pub const ElemInit = union(enum) {
    funcs: []const u32,
    exprs: []const ConstExpr,
};

pub const ElemSegment = struct {
    mode: ElemMode,
    table_index: u32,
    offset: ?ConstExpr,
    elem_type: Valtype,
    init: ElemInit,
    /// Byte offset of the active offset expression, 0 when passive or
    /// declarative.
    offset_bytes: u32,

    pub fn fromParts(mode: ElemMode, elem_type: Valtype, init_values: ElemInit) ElemSegment {
        return .{
            .mode = mode,
            .table_index = 0,
            .offset = null,
            .elem_type = elem_type,
            .init = init_values,
            .offset_bytes = 0,
        };
    }
};

pub const DataMode = enum { active, passive };

pub const DataSegment = struct {
    mode: DataMode,
    memory_index: u32,
    offset: ?ConstExpr,
    bytes: []const u8,
    /// Byte offset of the active offset expression, 0 when passive.
    offset_bytes: u32,

    pub fn init(mode: DataMode, bytes: []const u8) DataSegment {
        return .{
            .mode = mode,
            .memory_index = 0,
            .offset = null,
            .bytes = bytes,
            .offset_bytes = 0,
        };
    }
};

pub const LocalDecl = struct { count: u32, valtype: Valtype };

pub const CodeEntry = struct {
    locals: []const LocalDecl,
    body: []const u8,
    body_offset: u32,
    size_offset: u32,
    end_offset: u32,
};

/// Byte offset of each section's id byte in the module; 0 when absent.
pub const SectionOffsets = struct {
    type_sec: u32,
    import_sec: u32,
    function_sec: u32,
    table_sec: u32,
    memory_sec: u32,
    global_sec: u32,
    export_sec: u32,
    start_sec: u32,
    element_sec: u32,
    code_sec: u32,
    data_sec: u32,
    data_count_sec: u32,

    pub const empty: SectionOffsets = .{
        .type_sec = 0,
        .import_sec = 0,
        .function_sec = 0,
        .table_sec = 0,
        .memory_sec = 0,
        .global_sec = 0,
        .export_sec = 0,
        .start_sec = 0,
        .element_sec = 0,
        .code_sec = 0,
        .data_sec = 0,
        .data_count_sec = 0,
    };
};

pub const RawModule = struct {
    bytes: []const u8,
    types: []const FuncType,
    imports: []const ImportEntry,
    func_type_indices: []const u32,
    tables: []const TableType,
    memories: []const MemoryType,
    globals: []const GlobalDef,
    exports: []const ExportEntry,
    start: ?u32,
    elements: []const ElemSegment,
    codes: []const CodeEntry,
    data: []const DataSegment,
    data_count: ?u32,
    import_func_count: u32,
    section_offsets: SectionOffsets,
};
