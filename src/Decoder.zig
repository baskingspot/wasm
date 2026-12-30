// ziglint-ignore: Z040
//! Section-level decoder for the WebAssembly core 2.0 binary format.
//!
//! Decoding stops at section granularity: function bodies stay as borrowed
//! byte spans and constant expressions as raw spans, so the validator can
//! decode and type-check every body once. Every slice in a `RawModule` points
//! into the input bytes; only arrays of structs and scalar index lists are
//! allocated from the caller's allocator.

const std = @import("std");
const maxInt = std.math.maxInt;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const stdx = @import("stdx");

const raw_mod = @import("RawModule.zig");
const CodeEntry = raw_mod.CodeEntry;
const ConstExpr = raw_mod.ConstExpr;
const DataSegment = raw_mod.DataSegment;
const ElemMode = raw_mod.ElemMode;
const ElemSegment = raw_mod.ElemSegment;
const ExportEntry = raw_mod.ExportEntry;
const ExternalKind = raw_mod.ExternalKind;
const GlobalDef = raw_mod.GlobalDef;
const GlobalType = raw_mod.GlobalType;
const ImportDesc = raw_mod.ImportDesc;
const ImportEntry = raw_mod.ImportEntry;
const LocalDecl = raw_mod.LocalDecl;
const MemoryType = raw_mod.MemoryType;
const RawModule = raw_mod.RawModule;
const ResizableLimits = raw_mod.ResizableLimits;
const SectionOffsets = raw_mod.SectionOffsets;
const TableType = raw_mod.TableType;
const Value = @import("Value.zig");
const Diagnostics = Value.Diagnostics;
const FuncType = Value.FuncType;
const Valtype = Value.Valtype;

pub const DecodeError = error{
    UnexpectedEnd,
    BadMagic,
    BadVersion,
    ComponentUnsupported,
    BadSectionOrder,
    DuplicateSection,
    SectionTooLarge,
    BadLeb128,
    BadValtype,
    BadFuncType,
    BadLimits,
    BadRefType,
    BadUtf8,
    BadElemKind,
    BadDataKind,
    BadOpcode,
    BadConstExpr,
    CodeSizeMismatch,
    TrailingBytes,
    TooManyLocals,
    SimdUnsupported,
    AtomicsUnsupported,
    ThreadsUnsupported,
    GcUnsupported,
    ExceptionsUnsupported,
    TailCallUnsupported,
    Memory64Unsupported,
    UnsupportedExternRef,
    DataCountMismatch,
    DataCountRequired,
    OutOfMemory,
};

/// A section may only contain the one trailing `end` opcode after its locals.
const end_opcode: u8 = 0x0B;

const SectionId = enum(u8) {
    custom = 0,
    type = 1,
    import = 2,
    function = 3,
    table = 4,
    memory = 5,
    global = 6,
    @"export" = 7,
    start = 8,
    element = 9,
    code = 10,
    data = 11,
    data_count = 12,
};

/// Spec section order, with the data count section between element and code.
fn sectionRank(id: SectionId) u8 {
    return switch (id) {
        .data_count => 10,
        .code => 11,
        .data => 12,
        .custom => unreachable,
        else => @backingInt(id),
    };
}

/// Bounded reader over the module bytes. `pos` and `end` are absolute module
/// offsets, so spans and diagnostics record module offsets directly.
///
/// The LEB readers below stay custom rather than `stdx.wire.Reader.readLeb128`
/// because stdx accepts a redundant zero-padded tail past the width of the
/// type, while the Wasm binary format rejects any encoding over the per-width
/// byte cap (5 bytes for u32 and s33, 10 for u64). Keeping them here also keeps
/// `BadLeb128` distinct from `UnexpectedEnd` so diagnostics point at the fatal
/// byte.
const Cursor = struct {
    bytes: []const u8,
    pos: u32,
    end: u32,

    fn atEnd(self: *const Cursor) bool {
        return self.pos >= self.end;
    }

    fn remaining(self: *const Cursor) u32 {
        return self.end - self.pos;
    }

    fn byte(self: *Cursor) DecodeError!u8 {
        if (self.pos >= self.end) {
            @branchHint(.cold);
            return error.UnexpectedEnd;
        }
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    fn take(self: *Cursor, len: u32) DecodeError![]const u8 {
        if (len > self.end - self.pos) {
            @branchHint(.cold);
            return error.UnexpectedEnd;
        }
        const start = self.pos;
        self.pos += len;
        return self.bytes[start..self.pos];
    }

    /// Unsigned 32-bit LEB128: at most five bytes, unused bits in the fifth
    /// byte zero. Non-minimal encodings within the byte limit are accepted;
    /// the five-byte cap is Wasm's, so stdx's reader cannot be used here.
    fn readU32(self: *Cursor) DecodeError!u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        for (0..4) |_| {
            const b = try self.byte();
            result |= @as(u32, b & 0x7F) << shift;
            if (b & 0x80 == 0) return result;
            shift += 7;
        }
        const last = try self.byte();
        if (last > 0x0F) {
            @branchHint(.cold);
            return error.BadLeb128;
        }
        return result | (@as(u32, last) << 28);
    }

    /// Unsigned 64-bit LEB128: at most ten bytes. Same Wasm cap rule as
    /// `readU32`.
    fn readU64(self: *Cursor) DecodeError!u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        for (0..9) |_| {
            const b = try self.byte();
            result |= @as(u64, b & 0x7F) << shift;
            if (b & 0x80 == 0) return result;
            shift += 7;
        }
        const last = try self.byte();
        if (last > 0x01) {
            @branchHint(.cold);
            return error.BadLeb128;
        }
        return result | (@as(u64, last) << 63);
    }

    fn readI32(self: *Cursor) DecodeError!i32 {
        return @truncate(try self.readSigned(32, 5));
    }

    fn readI64(self: *Cursor) DecodeError!i64 {
        return self.readSigned(64, 10);
    }

    fn readS33(self: *Cursor) DecodeError!i64 {
        return self.readSigned(33, 5);
    }

    /// Reads a `bits`-wide signed LEB128, sign-extended to `i64`. The final
    /// allowed byte must carry the sign extension of its own sign bit and no
    /// continuation bit.
    fn readSigned(self: *Cursor, comptime bits: u8, comptime max_bytes: u8) DecodeError!i64 {
        var result: u64 = 0;
        var i: u8 = 0;
        while (i < max_bytes) : (i += 1) {
            const b = try self.byte();
            const shift: u6 = @intCast(@as(u16, i) * 7);
            if (i == max_bytes - 1) {
                const payload_bits: u8 = bits - 7 * (max_bytes - 1);
                const payload_mask: u8 = (@as(u8, 1) << @intCast(payload_bits)) - 1;
                const sign_bit: u8 = @as(u8, 1) << @intCast(payload_bits - 1);
                const ext_mask: u8 = 0x7F & ~payload_mask;
                const ext: u8 = if (b & sign_bit != 0) ext_mask else 0;
                if (b & 0x80 != 0 or (b & ext_mask) != ext) {
                    @branchHint(.cold);
                    return error.BadLeb128;
                }
                result |= @as(u64, b & payload_mask) << shift;
                if (b & sign_bit != 0 and bits < 64) result |= ~@as(u64, 0) << @intCast(bits);
                return @bitCast(result);
            }
            result |= @as(u64, b & 0x7F) << shift;
            if (b & 0x80 == 0) {
                if (b & 0x40 != 0) {
                    const fill: u6 = shift + 7;
                    result |= ~@as(u64, 0) << fill;
                }
                return @bitCast(result);
            }
        }
        unreachable;
    }
};

/// Decodes a complete module. All slices in the result borrow `bytes`. On
/// error, a caller-supplied `diag` records the offset, error name, and a null
/// function index.
pub fn decode(gpa: Allocator, bytes: []const u8, diag: ?*Diagnostics) DecodeError!RawModule {
    if (bytes.len > maxInt(u32)) {
        @branchHint(.cold);
        return error.SectionTooLarge;
    }
    var cur: Cursor = .{ .bytes = bytes, .pos = 0, .end = @intCast(bytes.len) };
    return decodeModule(gpa, &cur) catch |err| {
        if (diag) |d| {
            d.instance = null;
            d.offset = cur.pos;
            d.function = null;
            d.detail = @errorName(err);
        }
        return err;
    };
}

fn decodeModule(gpa: Allocator, cur: *Cursor) DecodeError!RawModule {
    try parseHeader(cur);

    var types: std.ArrayList(FuncType) = .empty;
    errdefer types.deinit(gpa);
    errdefer freeFuncTypes(gpa, types.items);

    var imports: std.ArrayList(ImportEntry) = .empty;
    errdefer imports.deinit(gpa);

    var func_type_indices: std.ArrayList(u32) = .empty;
    errdefer func_type_indices.deinit(gpa);

    var tables: std.ArrayList(TableType) = .empty;
    errdefer tables.deinit(gpa);

    var memories: std.ArrayList(MemoryType) = .empty;
    errdefer memories.deinit(gpa);

    var globals: std.ArrayList(GlobalDef) = .empty;
    errdefer globals.deinit(gpa);

    var exports: std.ArrayList(ExportEntry) = .empty;
    errdefer exports.deinit(gpa);

    var elements: std.ArrayList(ElemSegment) = .empty;
    errdefer elements.deinit(gpa);
    errdefer freeElemSegments(gpa, elements.items);

    var codes: std.ArrayList(CodeEntry) = .empty;
    errdefer codes.deinit(gpa);
    errdefer freeCodeEntries(gpa, codes.items);

    var data: std.ArrayList(DataSegment) = .empty;
    errdefer data.deinit(gpa);

    var offsets: SectionOffsets = .empty;
    var start: ?u32 = null;
    var data_count: ?u32 = null;
    var last_rank: u8 = 0;

    while (!cur.atEnd()) {
        const id_offset = cur.pos;
        const raw_id = try cur.byte();
        if (raw_id > @backingInt(SectionId.data_count)) {
            @branchHint(.cold);
            cur.pos = id_offset;
            return error.BadSectionOrder;
        }
        const id: SectionId = @fromBackingInt(@intCast(raw_id));
        if (id != .custom) {
            const rank = sectionRank(id);
            if (rank <= last_rank) {
                @branchHint(.cold);
                cur.pos = id_offset;
                return if (rank == last_rank) error.DuplicateSection else error.BadSectionOrder;
            }
            last_rank = rank;
        }
        const size = try cur.readU32();
        const body_start = cur.pos;
        if (size > cur.end - body_start) {
            @branchHint(.cold);
            return error.UnexpectedEnd;
        }
        var sec: Cursor = .{ .bytes = cur.bytes, .pos = body_start, .end = body_start + size };

        const parsed: DecodeError!void = switch (id) {
            .custom => parseCustomSection(&sec),
            .type => blk: {
                offsets.type_sec = id_offset;
                break :blk parseTypeSection(gpa, &sec, &types);
            },
            .import => blk: {
                offsets.import_sec = id_offset;
                break :blk parseImportSection(gpa, &sec, &imports);
            },
            .function => blk: {
                offsets.function_sec = id_offset;
                break :blk parseFunctionSection(gpa, &sec, &func_type_indices);
            },
            .table => blk: {
                offsets.table_sec = id_offset;
                break :blk parseTableSection(gpa, &sec, &tables);
            },
            .memory => blk: {
                offsets.memory_sec = id_offset;
                break :blk parseMemorySection(gpa, &sec, &memories);
            },
            .global => blk: {
                offsets.global_sec = id_offset;
                break :blk parseGlobalSection(gpa, &sec, &globals);
            },
            .@"export" => blk: {
                offsets.export_sec = id_offset;
                break :blk parseExportSection(gpa, &sec, &exports);
            },
            .start => blk: {
                offsets.start_sec = id_offset;
                start = try sec.readU32();
                break :blk {};
            },
            .element => blk: {
                offsets.element_sec = id_offset;
                break :blk parseElementSection(gpa, &sec, &elements);
            },
            .code => blk: {
                offsets.code_sec = id_offset;
                break :blk parseCodeSection(gpa, &sec, &codes);
            },
            .data => blk: {
                offsets.data_sec = id_offset;
                break :blk parseDataSection(gpa, &sec, &data);
            },
            .data_count => blk: {
                offsets.data_count_sec = id_offset;
                data_count = try sec.readU32();
                break :blk {};
            },
        };
        cur.pos = sec.pos;
        try parsed;
        if (sec.pos != sec.end) {
            @branchHint(.cold);
            return error.TrailingBytes;
        }
        cur.pos = sec.end;
    }

    if (func_type_indices.items.len != codes.items.len) {
        @branchHint(.cold);
        return error.CodeSizeMismatch;
    }
    if (data_count) |count| {
        if (@as(u64, data.items.len) != count) {
            @branchHint(.cold);
            return error.DataCountMismatch;
        }
    }
    var import_func_count: u32 = 0;
    for (imports.items) |entry| {
        if (entry.desc == .func) import_func_count += 1;
    }

    const owned_types = try types.toOwnedSlice(gpa);
    errdefer gpa.free(owned_types);
    errdefer freeFuncTypes(gpa, owned_types);
    const owned_imports = try imports.toOwnedSlice(gpa);
    errdefer gpa.free(owned_imports);
    const owned_func_type_indices = try func_type_indices.toOwnedSlice(gpa);
    errdefer gpa.free(owned_func_type_indices);
    const owned_tables = try tables.toOwnedSlice(gpa);
    errdefer gpa.free(owned_tables);
    const owned_memories = try memories.toOwnedSlice(gpa);
    errdefer gpa.free(owned_memories);
    const owned_globals = try globals.toOwnedSlice(gpa);
    errdefer gpa.free(owned_globals);
    const owned_exports = try exports.toOwnedSlice(gpa);
    errdefer gpa.free(owned_exports);
    const owned_elements = try elements.toOwnedSlice(gpa);
    errdefer gpa.free(owned_elements);
    errdefer freeElemSegments(gpa, owned_elements);
    const owned_codes = try codes.toOwnedSlice(gpa);
    errdefer gpa.free(owned_codes);
    errdefer freeCodeEntries(gpa, owned_codes);
    const owned_data = try data.toOwnedSlice(gpa);
    errdefer gpa.free(owned_data);

    return .{
        .bytes = cur.bytes,
        .types = owned_types,
        .imports = owned_imports,
        .func_type_indices = owned_func_type_indices,
        .tables = owned_tables,
        .memories = owned_memories,
        .globals = owned_globals,
        .exports = owned_exports,
        .start = start,
        .elements = owned_elements,
        .codes = owned_codes,
        .data = owned_data,
        .data_count = data_count,
        .import_func_count = import_func_count,
        .section_offsets = offsets,
    };
}

fn parseHeader(cur: *Cursor) DecodeError!void {
    const magic = try cur.take(4);
    if (!mem.eql(u8, magic, "\x00asm")) {
        @branchHint(.cold);
        cur.pos = 0;
        return error.BadMagic;
    }
    const version = try cur.take(4);
    if (!mem.eql(u8, version, "\x01\x00\x00\x00")) {
        @branchHint(.cold);
        cur.pos = 4;
        // A 0x0d version field is the component model binary encoding.
        return if (version[0] == 0x0d) error.ComponentUnsupported else error.BadVersion;
    }
}

/// Custom sections carry a UTF-8 name and opaque payload; the payload is
/// skipped, never decoded.
fn parseCustomSection(cur: *Cursor) DecodeError!void {
    _ = try parseName(cur);
    cur.pos = cur.end;
}

fn parseTypeSection(gpa: Allocator, cur: *Cursor, out: *std.ArrayList(FuncType)) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| {
        if (try cur.byte() != 0x60) {
            @branchHint(.cold);
            return error.BadFuncType;
        }
        const params = try parseValtypes(gpa, cur);
        errdefer gpa.free(params);
        const results = try parseValtypes(gpa, cur);
        errdefer gpa.free(results);
        out.appendAssumeCapacity(.{ .params = params, .results = results });
    }
}

fn parseImportSection(
    gpa: Allocator,
    cur: *Cursor,
    out: *std.ArrayList(ImportEntry),
) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| {
        const offset = cur.pos;
        const module = try parseName(cur);
        const name = try parseName(cur);
        const desc: ImportDesc = switch (try parseExternalKind(cur)) {
            .func => .{ .func = try cur.readU32() },
            .table => .{ .table = try parseTableType(cur) },
            .memory => .{ .memory = .{ .limits = try parseLimits(cur) } },
            .global => .{ .global = try parseGlobalType(cur) },
        };
        out.appendAssumeCapacity(.{
            .module = module,
            .name = name,
            .desc = desc,
            .offset = offset,
        });
    }
}

fn parseFunctionSection(gpa: Allocator, cur: *Cursor, out: *std.ArrayList(u32)) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| out.appendAssumeCapacity(try cur.readU32());
}

fn parseTableSection(
    gpa: Allocator,
    cur: *Cursor,
    out: *std.ArrayList(TableType),
) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| out.appendAssumeCapacity(try parseTableType(cur));
}

fn parseMemorySection(
    gpa: Allocator,
    cur: *Cursor,
    out: *std.ArrayList(MemoryType),
) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| out.appendAssumeCapacity(.{ .limits = try parseLimits(cur) });
}

fn parseGlobalSection(
    gpa: Allocator,
    cur: *Cursor,
    out: *std.ArrayList(GlobalDef),
) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| {
        const global_type = try parseGlobalType(cur);
        const init = try parseConstExpr(cur);
        out.appendAssumeCapacity(.{ .type = global_type, .init = init });
    }
}

fn parseExportSection(
    gpa: Allocator,
    cur: *Cursor,
    out: *std.ArrayList(ExportEntry),
) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| {
        const offset = cur.pos;
        const name = try parseName(cur);
        const kind = try parseExternalKind(cur);
        const index = try cur.readU32();
        out.appendAssumeCapacity(.{
            .name = name,
            .kind = kind,
            .index = index,
            .offset = offset,
        });
    }
}

fn parseElementSection(
    gpa: Allocator,
    cur: *Cursor,
    out: *std.ArrayList(ElemSegment),
) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| {
        const flags = try cur.readU32();
        if (flags > 7) {
            @branchHint(.cold);
            return error.BadElemKind;
        }
        const segment = if (flags < 4)
            try parseFuncElem(gpa, cur, flags)
        else
            try parseExprElem(gpa, cur, flags);
        out.appendAssumeCapacity(segment);
    }
}

/// Element flags 0..3: `funcref` segments initialised from a function index
/// vector.
fn parseFuncElem(gpa: Allocator, cur: *Cursor, flags: u32) DecodeError!ElemSegment {
    const mode: ElemMode = switch (flags) {
        0, 2 => .active,
        1 => .passive,
        3 => .declarative,
        else => unreachable,
    };
    if (flags == 2) try parseZeroTableIndex(cur);
    const offset: ?ConstExpr = if (mode == .active) try parseConstExpr(cur) else null;
    if (flags != 0) try parseElemKind(cur);
    const funcs = try parseFuncIndices(gpa, cur);
    return .{
        .mode = mode,
        .table_index = 0,
        .offset = offset,
        .elem_type = .funcref,
        .init = .{ .funcs = funcs },
        .offset_bytes = if (offset) |o| o.offset else 0,
    };
}

/// Element flags 4..7: segments initialised from a vector of constant
/// expressions.
fn parseExprElem(gpa: Allocator, cur: *Cursor, flags: u32) DecodeError!ElemSegment {
    const mode: ElemMode = switch (flags) {
        4, 6 => .active,
        5 => .passive,
        7 => .declarative,
        else => unreachable,
    };
    if (flags == 6) try parseZeroTableIndex(cur);
    const offset: ?ConstExpr = if (mode == .active) try parseConstExpr(cur) else null;
    const elem_type: Valtype = if (flags == 4) .funcref else try parseRefType(cur);
    const exprs = try parseExprs(gpa, cur);
    return .{
        .mode = mode,
        .table_index = 0,
        .offset = offset,
        .elem_type = elem_type,
        .init = .{ .exprs = exprs },
        .offset_bytes = if (offset) |o| o.offset else 0,
    };
}

fn parseCodeSection(gpa: Allocator, cur: *Cursor, out: *std.ArrayList(CodeEntry)) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| try parseCodeEntry(gpa, cur, out);
}

fn parseCodeEntry(gpa: Allocator, cur: *Cursor, out: *std.ArrayList(CodeEntry)) DecodeError!void {
    const size_offset = cur.pos;
    const size = try cur.readU32();
    if (size == 0 or size > cur.remaining()) {
        @branchHint(.cold);
        return if (size > cur.remaining()) error.UnexpectedEnd else error.CodeSizeMismatch;
    }
    const body_start = cur.pos;
    const body_end = body_start + size;
    cur.pos = body_end;
    if (cur.bytes[body_end - 1] != end_opcode) {
        @branchHint(.cold);
        return error.CodeSizeMismatch;
    }
    // Locals sit ahead of the instructions and the terminating `end` byte;
    // `body` is the instruction bytes the validator decodes.
    var locals_cur: Cursor = .{ .bytes = cur.bytes, .pos = body_start, .end = body_end - 1 };
    const locals = parseLocals(gpa, &locals_cur) catch |err| switch (err) {
        error.UnexpectedEnd => return error.CodeSizeMismatch,
        else => return err,
    };
    out.appendAssumeCapacity(.{
        .locals = locals,
        .body = cur.bytes[locals_cur.pos..body_end],
        .body_offset = locals_cur.pos,
        .size_offset = size_offset,
        .end_offset = body_end - 1,
    });
}

fn parseDataSection(
    gpa: Allocator,
    cur: *Cursor,
    out: *std.ArrayList(DataSegment),
) DecodeError!void {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    try out.ensureUnusedCapacity(gpa, count);
    for (0..count) |_| {
        const flags = try cur.readU32();
        switch (flags) {
            0 => {
                const offset = try parseConstExpr(cur);
                const bytes = try parseBytes(cur);
                out.appendAssumeCapacity(.{
                    .mode = .active,
                    .memory_index = 0,
                    .offset = offset,
                    .bytes = bytes,
                    .offset_bytes = offset.offset,
                });
            },
            1 => out.appendAssumeCapacity(.init(.passive, try parseBytes(cur))),
            2 => {
                const memory_index = try cur.readU32();
                const offset = try parseConstExpr(cur);
                const bytes = try parseBytes(cur);
                out.appendAssumeCapacity(.{
                    .mode = .active,
                    .memory_index = memory_index,
                    .offset = offset,
                    .bytes = bytes,
                    .offset_bytes = offset.offset,
                });
            },
            else => {
                @branchHint(.cold);
                return error.BadDataKind;
            },
        }
    }
}

fn parseTableType(cur: *Cursor) DecodeError!TableType {
    const elem = try parseRefType(cur);
    return .{ .elem = elem, .limits = try parseLimits(cur) };
}

fn parseLimits(cur: *Cursor) DecodeError!ResizableLimits {
    const flags = try cur.byte();
    if (flags & 0x02 != 0) {
        @branchHint(.cold);
        return error.ThreadsUnsupported;
    }
    if (flags & 0x04 != 0) {
        @branchHint(.cold);
        return error.Memory64Unsupported;
    }
    if (flags > 0x01) {
        @branchHint(.cold);
        return error.BadLimits;
    }
    const min = try cur.readU32();
    if (flags == 0x00) return .{ .min = min, .max = null };
    const max = try cur.readU32();
    if (min > max) {
        @branchHint(.cold);
        return error.BadLimits;
    }
    return .{ .min = min, .max = max };
}

fn parseGlobalType(cur: *Cursor) DecodeError!GlobalType {
    const valtype = try parseValtype(cur);
    const mutability = try cur.byte();
    if (mutability > @backingInt(Mutability.variable)) {
        @branchHint(.cold);
        return error.BadOpcode;
    }
    return .{
        .valtype = valtype,
        .mutable = mutability == @backingInt(Mutability.variable),
    };
}

const Mutability = enum(u8) { constant = 0x00, variable = 0x01 };

fn parseValtype(cur: *Cursor) DecodeError!Valtype {
    return switch (try cur.byte()) {
        0x7F => .i32,
        0x7E => .i64,
        0x7D => .f32,
        0x7C => .f64,
        0x70 => .funcref,
        0x7B => error.SimdUnsupported,
        0x6F => error.UnsupportedExternRef,
        else => {
            @branchHint(.cold);
            return error.BadValtype;
        },
    };
}

/// Table element types, element segment reference types, and `ref.null`
/// heap types: only `funcref` is in scope.
fn parseRefType(cur: *Cursor) DecodeError!Valtype {
    return switch (try cur.byte()) {
        0x70 => .funcref,
        0x6F => error.UnsupportedExternRef,
        else => {
            @branchHint(.cold);
            return error.BadRefType;
        },
    };
}

fn parseExternalKind(cur: *Cursor) DecodeError!ExternalKind {
    const raw = try cur.byte();
    if (raw > @backingInt(ExternalKind.global)) {
        @branchHint(.cold);
        return error.BadElemKind;
    }
    return @fromBackingInt(@intCast(raw));
}

fn parseValtypes(gpa: Allocator, cur: *Cursor) DecodeError![]Valtype {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    const out = try gpa.alloc(Valtype, count);
    errdefer gpa.free(out);
    for (out) |*slot| slot.* = try parseValtype(cur);
    return out;
}

fn parseFuncIndices(gpa: Allocator, cur: *Cursor) DecodeError![]u32 {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    const out = try gpa.alloc(u32, count);
    errdefer gpa.free(out);
    for (out) |*slot| slot.* = try cur.readU32();
    return out;
}

fn parseExprs(gpa: Allocator, cur: *Cursor) DecodeError![]ConstExpr {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    const out = try gpa.alloc(ConstExpr, count);
    errdefer gpa.free(out);
    for (out) |*slot| slot.* = try parseConstExpr(cur);
    return out;
}

fn parseLocals(gpa: Allocator, cur: *Cursor) DecodeError![]LocalDecl {
    const count = try cur.readU32();
    if (count > cur.remaining()) return error.UnexpectedEnd;
    const out = try gpa.alloc(LocalDecl, count);
    errdefer gpa.free(out);
    var total: u64 = 0;
    for (out) |*slot| {
        const n = try cur.readU32();
        const valtype = try parseValtype(cur);
        total += n;
        if (total > maxInt(u32)) {
            @branchHint(.cold);
            return error.TooManyLocals;
        }
        slot.* = .{ .count = n, .valtype = valtype };
    }
    return out;
}

fn parseBytes(cur: *Cursor) DecodeError![]const u8 {
    const len = try cur.readU32();
    return cur.take(len);
}

fn parseName(cur: *Cursor) DecodeError![]const u8 {
    const name = try parseBytes(cur);
    if (stdx.utf8.validUpTo(name) < name.len) {
        @branchHint(.cold);
        return error.BadUtf8;
    }
    return name;
}

fn parseElemKind(cur: *Cursor) DecodeError!void {
    if (try cur.byte() != 0x00) {
        @branchHint(.cold);
        return error.BadElemKind;
    }
}

fn parseZeroTableIndex(cur: *Cursor) DecodeError!void {
    if (try cur.readU32() != 0) {
        @branchHint(.cold);
        return error.BadElemKind;
    }
}

/// Skips one constant expression, recording its raw bytes including the
/// terminating `end`. Only the core constant instructions, `ref.null` /
/// `ref.func`, and extended-const integer arithmetic are allowed.
fn parseConstExpr(cur: *Cursor) DecodeError!ConstExpr {
    const start = cur.pos;
    while (true) {
        switch (try cur.byte()) {
            end_opcode => break,
            0x23, 0xD2 => _ = try cur.readU32(), // global.get, ref.func
            0x41 => _ = try cur.readI32(),
            0x42 => _ = try cur.readI64(),
            0x43 => _ = try cur.take(4),
            0x44 => _ = try cur.take(8),
            0xD0 => _ = try parseRefType(cur),
            // Extended const: i32/i64 add, sub, mul carry no immediates.
            0x6A, 0x6B, 0x6C, 0x7C, 0x7D, 0x7E => {},
            else => {
                @branchHint(.cold);
                return error.BadConstExpr;
            },
        }
    }
    return .{ .offset = start, .bytes = cur.bytes[start..cur.pos] };
}

fn freeFuncTypes(gpa: Allocator, items: []const FuncType) void {
    for (items) |t| {
        gpa.free(t.params);
        gpa.free(t.results);
    }
}

fn freeElemSegments(gpa: Allocator, items: []const ElemSegment) void {
    for (items) |seg| switch (seg.init) {
        .funcs => |funcs| gpa.free(funcs),
        .exprs => |exprs| gpa.free(exprs),
    };
}

fn freeCodeEntries(gpa: Allocator, items: []const CodeEntry) void {
    for (items) |entry| gpa.free(entry.locals);
}

fn freeModule(gpa: Allocator, raw: RawModule) void {
    freeFuncTypes(gpa, raw.types);
    gpa.free(raw.types);
    gpa.free(raw.imports);
    gpa.free(raw.func_type_indices);
    gpa.free(raw.tables);
    gpa.free(raw.memories);
    gpa.free(raw.globals);
    gpa.free(raw.exports);
    freeElemSegments(gpa, raw.elements);
    gpa.free(raw.elements);
    freeCodeEntries(gpa, raw.codes);
    gpa.free(raw.codes);
    gpa.free(raw.data);
}

const header = "\x00asm\x01\x00\x00\x00";

fn expectError(expected: DecodeError, bytes: []const u8) !void {
    try testing.expectError(expected, decode(testing.allocator, bytes, null));
}

fn testCursor(bytes: []const u8) Cursor {
    return .{ .bytes = bytes, .pos = 0, .end = @intCast(bytes.len) };
}

test "empty module decodes to an empty raw module" {
    const raw = try decode(testing.allocator, header, null);
    defer freeModule(testing.allocator, raw);

    try testing.expectEqual(@as(usize, 0), raw.types.len);
    try testing.expectEqual(@as(usize, 0), raw.imports.len);
    try testing.expectEqual(@as(usize, 0), raw.func_type_indices.len);
    try testing.expectEqual(@as(usize, 0), raw.tables.len);
    try testing.expectEqual(@as(usize, 0), raw.memories.len);
    try testing.expectEqual(@as(usize, 0), raw.globals.len);
    try testing.expectEqual(@as(usize, 0), raw.exports.len);
    try testing.expectEqual(@as(?u32, null), raw.start);
    try testing.expectEqual(@as(usize, 0), raw.elements.len);
    try testing.expectEqual(@as(usize, 0), raw.codes.len);
    try testing.expectEqual(@as(usize, 0), raw.data.len);
    try testing.expectEqual(@as(?u32, null), raw.data_count);
    try testing.expectEqual(@as(u32, 0), raw.import_func_count);
    try testing.expectEqual(@as(usize, 8), raw.bytes.len);
    try testing.expectEqual(@as(u32, 0), raw.section_offsets.type_sec);
    try testing.expectEqual(@as(u32, 0), raw.section_offsets.data_sec);
}

test "header rejects truncated, malformed, and component encodings" {
    try expectError(error.UnexpectedEnd, "");
    try expectError(error.UnexpectedEnd, "\x00asm");
    try expectError(error.UnexpectedEnd, "\x00asm\x01\x00\x00");
    try expectError(error.BadMagic, "asm\x00\x01\x00\x00\x00");
    try expectError(error.BadVersion, "\x00asm\x02\x00\x00\x00");
    try expectError(error.BadVersion, "\x00asm\x00\x00\x00\x00");
    try expectError(error.ComponentUnsupported, "\x00asm\x0d\x00\x01\x00");
}

test "sections enforce order, uniqueness, and exact size" {
    try expectError(error.DuplicateSection, header ++ "\x01\x01\x00\x01\x01\x00");
    try expectError(error.BadSectionOrder, header ++ "\x03\x01\x00\x01\x01\x00");
    try expectError(error.BadSectionOrder, header ++ "\x0d\x01\x00");
    try expectError(error.TrailingBytes, header ++ "\x01\x02\x00\x00");
    try expectError(error.TrailingBytes, header ++ "\x08\x02\x00\x00");
    try expectError(error.UnexpectedEnd, header ++ "\x01\x02\x00");
    try expectError(error.BadSectionOrder, header ++ "\x0a\x01\x00\x0c\x01\x00");
    try expectError(error.BadSectionOrder, header ++ "\x0c\x01\x00\x09\x01\x00");
    try expectError(error.DuplicateSection, header ++ "\x0c\x01\x00\x0c\x01\x00");
    // The data count section fits between element and code.
    const raw = try decode(
        testing.allocator,
        header ++ "\x09\x01\x00\x0c\x01\x00\x0a\x01\x00",
        null,
    );
    defer freeModule(testing.allocator, raw);
    try testing.expectEqual(@as(?u32, 0), raw.data_count);
}

test "leb128 u32 boundaries and overlong rejection" {
    var cur = testCursor(&.{0x00});
    try testing.expectEqual(@as(u32, 0), try cur.readU32());

    cur = testCursor(&.{ 0x80, 0x00 });
    try testing.expectEqual(@as(u32, 0), try cur.readU32());

    cur = testCursor(&.{ 0xE5, 0x8E, 0x26 });
    try testing.expectEqual(@as(u32, 624485), try cur.readU32());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectEqual(@as(u32, 0), try cur.readU32());

    cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F });
    try testing.expectEqual(maxInt(u32), try cur.readU32());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x10 });
    try testing.expectError(error.BadLeb128, cur.readU32());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectError(error.BadLeb128, cur.readU32());

    cur = testCursor(&.{0x80});
    try testing.expectError(error.UnexpectedEnd, cur.readU32());
}

test "leb128 u64 boundaries and overlong rejection" {
    var cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F });
    try testing.expectEqual(@as(u64, 0xFFFF_FFFF), try cur.readU64());

    cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01 });
    try testing.expectEqual(maxInt(u64), try cur.readU64());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectEqual(@as(u64, 0), try cur.readU64());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02 });
    try testing.expectError(error.BadLeb128, cur.readU64());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectError(error.BadLeb128, cur.readU64());
}

test "leb128 i32 boundaries and overlong rejection" {
    var cur = testCursor(&.{0x7F});
    try testing.expectEqual(@as(i32, -1), try cur.readI32());

    cur = testCursor(&.{ 0xFF, 0x00 });
    try testing.expectEqual(@as(i32, 127), try cur.readI32());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x78 });
    try testing.expectEqual(@as(i32, -2147483648), try cur.readI32());

    cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x07 });
    try testing.expectEqual(@as(i32, 2147483647), try cur.readI32());

    cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x7F });
    try testing.expectEqual(@as(i32, -1), try cur.readI32());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x70 });
    try testing.expectError(error.BadLeb128, cur.readI32());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectError(error.BadLeb128, cur.readI32());
}

test "leb128 i64 boundaries and overlong rejection" {
    var cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F });
    try testing.expectEqual(@as(i64, -1), try cur.readI64());

    cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 });
    try testing.expectEqual(@as(i64, maxInt(i64)), try cur.readI64());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F });
    try testing.expectEqual(@as(i64, -9223372036854775808), try cur.readI64());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7E });
    try testing.expectError(error.BadLeb128, cur.readI64());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02 });
    try testing.expectError(error.BadLeb128, cur.readI64());

    cur = testCursor(&.{0x80});
    try testing.expectError(error.UnexpectedEnd, cur.readI64());
}

test "leb128 s33 boundaries and overlong rejection" {
    var cur = testCursor(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F });
    try testing.expectEqual(@as(i64, 4294967295), try cur.readS33());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x70 });
    try testing.expectEqual(@as(i64, -4294967296), try cur.readS33());

    cur = testCursor(&.{0x7F});
    try testing.expectEqual(@as(i64, -1), try cur.readS33());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x10 });
    try testing.expectError(error.BadLeb128, cur.readS33());

    cur = testCursor(&.{ 0x80, 0x80, 0x80, 0x80, 0x6F });
    try testing.expectError(error.BadLeb128, cur.readS33());
}

test "type section decodes function signatures" {
    const bytes = header ++ "\x01\x07\x01\x60\x02\x7F\x7C\x01\x7E";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);

    try testing.expectEqual(@as(usize, 1), raw.types.len);
    try testing.expectEqualSlices(Valtype, &.{ .i32, .f64 }, raw.types[0].params);
    try testing.expectEqualSlices(Valtype, &.{.i64}, raw.types[0].results);
    try testing.expectEqual(@as(u32, 8), raw.section_offsets.type_sec);
}

test "type section rejects malformed entries" {
    try expectError(error.BadFuncType, header ++ "\x01\x04\x01\x61\x00\x00");
    try expectError(error.SimdUnsupported, header ++ "\x01\x04\x01\x60\x01\x7B\x00");
    try expectError(error.UnsupportedExternRef, header ++ "\x01\x04\x01\x60\x01\x6F\x00");
    try expectError(error.BadValtype, header ++ "\x01\x04\x01\x60\x01\x7A\x00");
    try expectError(error.BadValtype, header ++ "\x01\x05\x01\x60\x00\x01\x7A");
    try expectError(error.UnexpectedEnd, header ++ "\x01\x05\x01\x60\x02\x7F");
}

test "table, memory, and global sections decode" {
    const bytes = header ++
        "\x04\x04\x01\x70\x00\x01" ++
        "\x05\x04\x01\x01\x01\x02" ++
        "\x06\x06\x01\x7F\x01\x41\x2A\x0B";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);

    try testing.expectEqual(@as(usize, 1), raw.tables.len);
    try testing.expectEqual(Valtype.funcref, raw.tables[0].elem);
    try testing.expectEqual(@as(u32, 1), raw.tables[0].limits.min);
    try testing.expectEqual(@as(?u32, null), raw.tables[0].limits.max);

    try testing.expectEqual(@as(usize, 1), raw.memories.len);
    try testing.expectEqual(@as(u32, 1), raw.memories[0].limits.min);
    try testing.expectEqual(@as(?u32, 2), raw.memories[0].limits.max);

    try testing.expectEqual(@as(usize, 1), raw.globals.len);
    try testing.expectEqual(Valtype.i32, raw.globals[0].type.valtype);
    try testing.expect(raw.globals[0].type.mutable);
    try testing.expectEqualStrings("\x41\x2A\x0B", raw.globals[0].init.bytes);
    try testing.expectEqual(@as(u32, 25), raw.globals[0].init.offset);
    try testing.expectEqual(@as(u32, 20), raw.section_offsets.global_sec);
}

test "type and limits reject out-of-scope and malformed encodings" {
    try expectError(error.UnsupportedExternRef, header ++ "\x04\x04\x01\x6F\x00\x01");
    try expectError(error.BadRefType, header ++ "\x04\x04\x01\x7F\x00\x01");
    try expectError(error.ThreadsUnsupported, header ++ "\x05\x03\x01\x02\x01");
    try expectError(error.ThreadsUnsupported, header ++ "\x05\x04\x01\x03\x01\x02");
    try expectError(error.Memory64Unsupported, header ++ "\x05\x03\x01\x04\x01");
    try expectError(error.BadLimits, header ++ "\x05\x03\x01\x08\x01");
    try expectError(error.BadLimits, header ++ "\x05\x04\x01\x01\x02\x01");
    try expectError(error.BadOpcode, header ++ "\x06\x06\x01\x7F\x02\x41\x07\x0B");
    try expectError(error.SimdUnsupported, header ++ "\x06\x04\x01\x7B\x00\x0B");
}

test "const expressions accept constants, refs, and extended arithmetic" {
    var bytes: []const u8 = header ++ "\x06\x06\x01\x70\x00\xD0\x70\x0B";
    var raw = try decode(testing.allocator, bytes, null);
    try testing.expectEqualStrings("\xD0\x70\x0B", raw.globals[0].init.bytes);
    freeModule(testing.allocator, raw);

    bytes = header ++ "\x06\x06\x01\x70\x00\xD2\x00\x0B";
    raw = try decode(testing.allocator, bytes, null);
    try testing.expectEqualStrings("\xD2\x00\x0B", raw.globals[0].init.bytes);
    freeModule(testing.allocator, raw);

    bytes = header ++ "\x06\x09\x01\x7F\x00\x23\x00\x41\x01\x6A\x0B";
    raw = try decode(testing.allocator, bytes, null);
    try testing.expectEqualStrings("\x23\x00\x41\x01\x6A\x0B", raw.globals[0].init.bytes);
    freeModule(testing.allocator, raw);

    bytes = header ++
        "\x06\x11\x01\x7E\x00\x42\x80\x80\x00\x44\x00\x00\x00\x00\x00\x00\x00\x00\x0B";
    raw = try decode(testing.allocator, bytes, null);
    try testing.expectEqualStrings(
        "\x42\x80\x80\x00\x44\x00\x00\x00\x00\x00\x00\x00\x00\x0B",
        raw.globals[0].init.bytes,
    );
    freeModule(testing.allocator, raw);
}

test "const expressions reject bad opcodes, truncation, and bad ref types" {
    try expectError(error.BadConstExpr, header ++ "\x06\x05\x01\x7F\x00\x45\x0B");
    try expectError(error.BadConstExpr, header ++ "\x06\x06\x01\x7F\x00\x41\x07\x00");
    try expectError(error.UnexpectedEnd, header ++ "\x06\x05\x01\x7F\x00\x41\x07");
    try expectError(error.UnexpectedEnd, header ++ "\x06\x04\x01\x7F\x00\x41");
    try expectError(error.BadLeb128, header ++ "\x06\x0A\x01\x7F\x00\x41\x80\x80\x80\x80\x70\x0B");
    try expectError(error.UnsupportedExternRef, header ++ "\x06\x06\x01\x70\x00\xD0\x6F\x0B");
    try expectError(error.BadRefType, header ++ "\x06\x06\x01\x70\x00\xD0\x7F\x0B");
}

test "import section decodes all kinds and counts function imports" {
    const bytes = header ++ "\x02\x15\x03" ++
        "\x01\x61\x01\x66\x00\x00" ++
        "\x01\x61\x01\x67\x00\x01" ++
        "\x01\x61\x01\x74\x01\x70\x00\x01";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);

    try testing.expectEqual(@as(usize, 3), raw.imports.len);
    try testing.expectEqualStrings("a", raw.imports[0].module);
    try testing.expectEqualStrings("f", raw.imports[0].name);
    try testing.expectEqual(@as(u32, 0), raw.imports[0].desc.func);
    try testing.expectEqual(@as(u32, 11), raw.imports[0].offset);
    try testing.expectEqualStrings("g", raw.imports[1].name);
    try testing.expectEqual(@as(u32, 1), raw.imports[1].desc.func);
    try testing.expectEqual(@as(u32, 17), raw.imports[1].offset);
    try testing.expectEqual(Valtype.funcref, raw.imports[2].desc.table.elem);
    try testing.expectEqual(@as(u32, 1), raw.imports[2].desc.table.limits.min);
    try testing.expectEqual(@as(u32, 2), raw.import_func_count);
    try testing.expectEqual(@as(u32, 8), raw.section_offsets.import_sec);
}

test "import section decodes memory and global descriptors" {
    var bytes: []const u8 = header ++ "\x02\x08\x01\x01\x6D\x01\x74\x02\x00\x01";
    var raw = try decode(testing.allocator, bytes, null);
    try testing.expectEqual(@as(u32, 1), raw.imports[0].desc.memory.limits.min);
    try testing.expectEqual(@as(?u32, null), raw.imports[0].desc.memory.limits.max);
    try testing.expectEqual(@as(u32, 0), raw.import_func_count);
    freeModule(testing.allocator, raw);

    bytes = header ++ "\x02\x08\x01\x01\x6D\x01\x74\x03\x7F\x00";
    raw = try decode(testing.allocator, bytes, null);
    try testing.expectEqual(Valtype.i32, raw.imports[0].desc.global.valtype);
    try testing.expect(!raw.imports[0].desc.global.mutable);
    freeModule(testing.allocator, raw);
}

test "import section rejects unknown kinds and invalid names" {
    try expectError(error.BadElemKind, header ++ "\x02\x06\x01\x01\x6D\x01\x74\x04");
    try expectError(error.BadUtf8, header ++ "\x02\x03\x01\x01\xFF");
    try expectError(error.BadUtf8, header ++ "\x02\x06\x01\x01\x6D\x01\xFF\x00\x00");
    // Invalid UTF-8 after a valid ASCII prefix is rejected too.
    try expectError(error.BadUtf8, header ++ "\x02\x08\x01\x03ok\xFF\x01f\x00");
    try expectError(error.ThreadsUnsupported, header ++ "\x02\x08\x01\x01\x6D\x01\x74\x02\x02\x01");
}

test "export section decodes names, kinds, indices, and offsets" {
    const bytes = header ++ "\x07\x09\x02\x01\x61\x00\x00\x01\x62\x01\x00";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);

    try testing.expectEqual(@as(usize, 2), raw.exports.len);
    try testing.expectEqualStrings("a", raw.exports[0].name);
    try testing.expectEqual(ExternalKind.func, raw.exports[0].kind);
    try testing.expectEqual(@as(u32, 0), raw.exports[0].index);
    try testing.expectEqual(@as(u32, 11), raw.exports[0].offset);
    try testing.expectEqualStrings("b", raw.exports[1].name);
    try testing.expectEqual(ExternalKind.table, raw.exports[1].kind);
    try testing.expectEqual(@as(u32, 15), raw.exports[1].offset);
    try testing.expectEqual(@as(u32, 8), raw.section_offsets.export_sec);
}

test "export section rejects unknown kinds and invalid names" {
    try expectError(error.BadElemKind, header ++ "\x07\x05\x01\x01\x66\x04\x00");
    try expectError(error.BadUtf8, header ++ "\x07\x03\x01\x01\xFF");
    try expectError(error.UnexpectedEnd, header ++ "\x07\x04\x01\x02\x61");
}

test "start section decodes one function index" {
    const bytes = header ++ "\x08\x01\x05";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);
    try testing.expectEqual(@as(?u32, 5), raw.start);
    try testing.expectEqual(@as(u32, 8), raw.section_offsets.start_sec);
    try expectError(error.UnexpectedEnd, header ++ "\x08\x01");
}

test "element encodings 0 through 3 decode function index lists" {
    // Flags 0: active, table 0, inline funcref.
    var raw = try decode(
        testing.allocator,
        header ++ "\x09\x08\x01\x00\x41\x00\x0B\x02\x00\x01",
        null,
    );
    try testing.expectEqual(ElemMode.active, raw.elements[0].mode);
    try testing.expectEqual(@as(u32, 0), raw.elements[0].table_index);
    try testing.expectEqual(Valtype.funcref, raw.elements[0].elem_type);
    try testing.expectEqual(@as(?u32, 12), raw.elements[0].offset.?.offset);
    try testing.expectEqual(@as(u32, 12), raw.elements[0].offset_bytes);
    try testing.expectEqualStrings("\x41\x00\x0B", raw.elements[0].offset.?.bytes);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, raw.elements[0].init.funcs);
    freeModule(testing.allocator, raw);

    // Flags 1: passive with elemkind.
    raw = try decode(testing.allocator, header ++ "\x09\x05\x01\x01\x00\x01\x02", null);
    try testing.expectEqual(ElemMode.passive, raw.elements[0].mode);
    try testing.expectEqual(@as(?ConstExpr, null), raw.elements[0].offset);
    try testing.expectEqual(@as(u32, 0), raw.elements[0].offset_bytes);
    try testing.expectEqualSlices(u32, &.{2}, raw.elements[0].init.funcs);
    freeModule(testing.allocator, raw);

    // Flags 2: active with explicit table index and elemkind.
    raw = try decode(
        testing.allocator,
        header ++ "\x09\x09\x01\x02\x00\x41\x00\x0B\x00\x01\x00",
        null,
    );
    try testing.expectEqual(ElemMode.active, raw.elements[0].mode);
    try testing.expectEqualSlices(u32, &.{0}, raw.elements[0].init.funcs);
    try testing.expectEqualStrings("\x41\x00\x0B", raw.elements[0].offset.?.bytes);
    freeModule(testing.allocator, raw);

    // Flags 3: declarative.
    raw = try decode(testing.allocator, header ++ "\x09\x05\x01\x03\x00\x01\x00", null);
    try testing.expectEqual(ElemMode.declarative, raw.elements[0].mode);
    try testing.expectEqual(@as(?ConstExpr, null), raw.elements[0].offset);
    freeModule(testing.allocator, raw);
}

test "element encodings 4 through 7 decode expression lists" {
    // Flags 4: active table 0 with implicit funcref.
    var raw = try decode(
        testing.allocator,
        header ++ "\x09\x0C\x01\x04\x41\x00\x0B\x02\xD2\x00\x0B\xD0\x70\x0B",
        null,
    );
    try testing.expectEqual(ElemMode.active, raw.elements[0].mode);
    try testing.expectEqual(Valtype.funcref, raw.elements[0].elem_type);
    try testing.expectEqual(@as(usize, 2), raw.elements[0].init.exprs.len);
    try testing.expectEqualStrings("\xD2\x00\x0B", raw.elements[0].init.exprs[0].bytes);
    try testing.expectEqualStrings("\xD0\x70\x0B", raw.elements[0].init.exprs[1].bytes);
    try testing.expectEqual(@as(?u32, 12), raw.elements[0].offset.?.offset);
    freeModule(testing.allocator, raw);

    // Flags 5: passive with explicit funcref reftype.
    raw = try decode(testing.allocator, header ++ "\x09\x07\x01\x05\x70\x01\xD0\x70\x0B", null);
    try testing.expectEqual(ElemMode.passive, raw.elements[0].mode);
    try testing.expectEqual(Valtype.funcref, raw.elements[0].elem_type);
    try testing.expectEqual(@as(usize, 1), raw.elements[0].init.exprs.len);
    freeModule(testing.allocator, raw);

    // Flags 6: active with explicit table index and reftype.
    raw = try decode(
        testing.allocator,
        header ++ "\x09\x0B\x01\x06\x00\x41\x00\x0B\x70\x01\xD2\x01\x0B",
        null,
    );
    try testing.expectEqual(ElemMode.active, raw.elements[0].mode);
    try testing.expectEqualStrings("\xD2\x01\x0B", raw.elements[0].init.exprs[0].bytes);
    freeModule(testing.allocator, raw);

    // Flags 7: declarative with explicit reftype.
    raw = try decode(testing.allocator, header ++ "\x09\x07\x01\x07\x70\x01\xD2\x00\x0B", null);
    try testing.expectEqual(ElemMode.declarative, raw.elements[0].mode);
    try testing.expectEqual(Valtype.funcref, raw.elements[0].elem_type);
    freeModule(testing.allocator, raw);
}

test "element section rejects malformed flags, kinds, tables, and exprs" {
    try expectError(error.BadElemKind, header ++ "\x09\x02\x01\x08");
    try expectError(error.BadElemKind, header ++ "\x09\x03\x01\x01\x01");
    try expectError(error.BadElemKind, header ++ "\x09\x03\x01\x02\x01");
    try expectError(error.BadElemKind, header ++ "\x09\x03\x01\x06\x01");
    try expectError(error.UnsupportedExternRef, header ++ "\x09\x04\x01\x05\x6F\x00");
    try expectError(error.BadRefType, header ++ "\x09\x03\x01\x07\x7F");
    try expectError(error.BadConstExpr, header ++ "\x09\x08\x01\x04\x41\x00\x0B\x01\x45\x0B");
    try expectError(error.BadElemKind, header ++ "\x09\x03\x01\x03\x01");
    try expectError(error.BadConstExpr, header ++ "\x09\x03\x01\x04\x00");
}

test "data encodings 0 through 2 decode segments and bytes" {
    // Flags 0: active memory 0.
    var raw = try decode(
        testing.allocator,
        header ++ "\x0B\x09\x01\x00\x41\x00\x0B\x03\x68\x69\x21",
        null,
    );
    try testing.expectEqual(raw_mod.DataMode.active, raw.data[0].mode);
    try testing.expectEqual(@as(u32, 0), raw.data[0].memory_index);
    try testing.expectEqualStrings("\x41\x00\x0B", raw.data[0].offset.?.bytes);
    try testing.expectEqual(@as(?u32, 12), raw.data[0].offset.?.offset);
    try testing.expectEqual(@as(u32, 12), raw.data[0].offset_bytes);
    try testing.expectEqualStrings("hi!", raw.data[0].bytes);
    freeModule(testing.allocator, raw);

    // Flags 1: passive.
    raw = try decode(testing.allocator, header ++ "\x0B\x05\x01\x01\x02\x41\x42", null);
    try testing.expectEqual(raw_mod.DataMode.passive, raw.data[0].mode);
    try testing.expectEqual(@as(?ConstExpr, null), raw.data[0].offset);
    try testing.expectEqual(@as(u32, 0), raw.data[0].offset_bytes);
    try testing.expectEqualStrings("AB", raw.data[0].bytes);
    freeModule(testing.allocator, raw);

    // Flags 2: active with explicit memory index.
    raw = try decode(testing.allocator, header ++ "\x0B\x08\x01\x02\x01\x41\x00\x0B\x01\x7A", null);
    try testing.expectEqual(raw_mod.DataMode.active, raw.data[0].mode);
    try testing.expectEqual(@as(u32, 1), raw.data[0].memory_index);
    try testing.expectEqualStrings("z", raw.data[0].bytes);
    freeModule(testing.allocator, raw);

    try expectError(error.BadDataKind, header ++ "\x0B\x02\x01\x03");
    try expectError(error.UnexpectedEnd, header ++ "\x0B\x06\x01\x01\x04\x41");
}

test "code section decodes bodies, locals, and offsets" {
    const bytes = header ++
        "\x01\x04\x01\x60\x00\x00" ++
        "\x03\x02\x01\x00" ++
        "\x0A\x04\x01\x02\x00\x0B";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);

    try testing.expectEqual(@as(usize, 1), raw.func_type_indices.len);
    try testing.expectEqual(@as(u32, 0), raw.func_type_indices[0]);
    try testing.expectEqual(@as(usize, 1), raw.codes.len);
    const entry = raw.codes[0];
    try testing.expectEqual(@as(usize, 0), entry.locals.len);
    try testing.expectEqualStrings("\x0B", entry.body);
    try testing.expectEqual(@as(u32, 23), entry.body_offset);
    try testing.expectEqual(@as(u32, 21), entry.size_offset);
    try testing.expectEqual(@as(u32, 23), entry.end_offset);
    try testing.expectEqual(@as(u32, 18), raw.section_offsets.code_sec);
}

test "code section decodes local declarations" {
    const bytes = header ++
        "\x03\x02\x01\x00" ++
        "\x0A\x08\x01\x06\x02\x02\x7F\x01\x7E\x0B";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);

    const entry = raw.codes[0];
    try testing.expectEqual(@as(usize, 2), entry.locals.len);
    try testing.expectEqual(@as(u32, 2), entry.locals[0].count);
    try testing.expectEqual(Valtype.i32, entry.locals[0].valtype);
    try testing.expectEqual(@as(u32, 1), entry.locals[1].count);
    try testing.expectEqual(Valtype.i64, entry.locals[1].valtype);
    // `body` starts after the locals vector and includes the terminating end.
    try testing.expectEqualStrings("\x0B", entry.body);
    try testing.expectEqual(@as(u32, 21), entry.body_offset);
    try testing.expectEqual(@as(u32, 21), entry.end_offset);
}

test "code section rejects bad bodies, counts, and locals" {
    try expectError(error.CodeSizeMismatch, header ++ "\x03\x02\x01\x00\x0A\x04\x01\x02\x00\x00");
    try expectError(error.CodeSizeMismatch, header ++ "\x0A\x02\x01\x00");
    try expectError(error.UnexpectedEnd, header ++ "\x0A\x03\x01\x05");
    try expectError(error.CodeSizeMismatch, header ++ "\x03\x02\x01\x00\x0A\x01\x00");
    try expectError(error.CodeSizeMismatch, header ++ "\x0A\x04\x01\x02\x00\x0B");
    try expectError(
        error.TooManyLocals,
        header ++ "\x0A\x10\x01\x0E\x02\xFF\xFF\xFF\xFF\x0F\x7F\xFF\xFF\xFF\xFF\x0F\x7F\x0B",
    );
    try expectError(error.UnsupportedExternRef, header ++ "\x0A\x06\x01\x04\x01\x01\x6F\x0B");
    try expectError(error.SimdUnsupported, header ++ "\x0A\x06\x01\x04\x01\x01\x7B\x0B");
    try expectError(error.BadValtype, header ++ "\x0A\x06\x01\x04\x01\x01\x7A\x0B");
}

test "code section accepts a local total of u32 max" {
    const bytes = header ++
        "\x03\x02\x01\x00" ++
        "\x0A\x0A\x01\x08\x01\xFF\xFF\xFF\xFF\x0F\x7F\x0B";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);
    try testing.expectEqual(@as(u32, maxInt(u32)), raw.codes[0].locals[0].count);
}

test "data count section must match the data section" {
    const ok_bytes = header ++ "\x0C\x01\x01\x0B\x05\x01\x01\x02\x41\x42";
    const raw = try decode(testing.allocator, ok_bytes, null);
    defer freeModule(testing.allocator, raw);
    try testing.expectEqual(@as(?u32, 1), raw.data_count);
    try testing.expectEqual(@as(usize, 1), raw.data.len);

    try expectError(
        error.DataCountMismatch,
        header ++ "\x0C\x01\x02\x0B\x05\x01\x01\x02\x41\x42",
    );
    try expectError(error.DataCountMismatch, header ++ "\x0C\x01\x01");
    const zero = try decode(testing.allocator, header ++ "\x0C\x01\x00", null);
    defer freeModule(testing.allocator, zero);
    try testing.expectEqual(@as(?u32, 0), zero.data_count);
}

test "custom sections are skipped and may appear anywhere" {
    const bytes = header ++
        "\x00\x03\x01\x78\x7A" ++
        "\x01\x01\x00" ++
        "\x00\x02\x01\x61";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);
    try testing.expectEqual(@as(usize, 0), raw.types.len);
    try testing.expectEqual(@as(u32, 13), raw.section_offsets.type_sec);

    try expectError(error.BadUtf8, header ++ "\x00\x02\x01\xFF");
    try expectError(error.UnexpectedEnd, header ++ "\x00\x00");
}

test "diagnostics record the failing offset and error name" {
    var diag: Diagnostics = .{ .instance = null, .offset = 7, .function = 3, .detail = null };
    const bytes = header ++ "\x01\x02\x00\x00";
    try testing.expectError(error.TrailingBytes, decode(testing.allocator, bytes, &diag));
    try testing.expectEqual(@as(u32, 11), diag.offset);
    try testing.expectEqual(@as(?u32, null), diag.function);
    try testing.expectEqualStrings("TrailingBytes", diag.detail.?);

    try testing.expectError(
        error.BadMagic,
        decode(testing.allocator, "asm\x00\x01\x00\x00\x00", &diag),
    );
    try testing.expectEqual(@as(u32, 0), diag.offset);
    try testing.expectEqualStrings("BadMagic", diag.detail.?);

    try testing.expectError(
        error.BadVersion,
        decode(testing.allocator, "\x00asm\x02\x00\x00\x00", &diag),
    );
    try testing.expectEqual(@as(u32, 4), diag.offset);
    try testing.expectEqualStrings("BadVersion", diag.detail.?);
}

test "module with every section decodes end to end" {
    const bytes = header ++
        "\x01\x04\x01\x60\x00\x00" ++
        "\x02\x07\x01\x01\x65\x01\x66\x00\x00" ++
        "\x03\x02\x01\x00" ++
        "\x04\x04\x01\x70\x00\x01" ++
        "\x05\x03\x01\x00\x01" ++
        "\x06\x06\x01\x7F\x01\x41\x2A\x0B" ++
        "\x07\x0D\x03\x01\x66\x00\x01\x01\x6D\x02\x00\x01\x67\x03\x00" ++
        "\x08\x01\x01" ++
        "\x09\x08\x01\x00\x41\x00\x0B\x02\x00\x01" ++
        "\x0C\x01\x01" ++
        "\x0A\x04\x01\x02\x00\x0B" ++
        "\x0B\x09\x01\x00\x41\x00\x0B\x03\x68\x69\x21" ++
        "\x00\x03\x01\x78\x7A";
    const raw = try decode(testing.allocator, bytes, null);
    defer freeModule(testing.allocator, raw);

    try testing.expectEqual(@as(usize, 99), raw.bytes.len);
    try testing.expectEqual(@as(usize, 1), raw.types.len);
    try testing.expectEqual(@as(usize, 1), raw.imports.len);
    try testing.expectEqual(@as(u32, 1), raw.import_func_count);
    try testing.expectEqual(@as(usize, 1), raw.func_type_indices.len);
    try testing.expectEqual(@as(usize, 1), raw.tables.len);
    try testing.expectEqual(@as(usize, 1), raw.memories.len);
    try testing.expectEqual(@as(usize, 1), raw.globals.len);
    try testing.expectEqual(@as(usize, 3), raw.exports.len);
    try testing.expectEqual(@as(?u32, 1), raw.start);
    try testing.expectEqual(@as(usize, 1), raw.elements.len);
    try testing.expectEqual(@as(usize, 1), raw.codes.len);
    try testing.expectEqual(@as(usize, 1), raw.data.len);
    try testing.expectEqual(@as(?u32, 1), raw.data_count);

    try testing.expectEqualStrings("e", raw.imports[0].module);
    try testing.expectEqualStrings("f", raw.imports[0].name);
    try testing.expectEqual(@as(u32, 17), raw.imports[0].offset);

    try testing.expectEqualStrings("f", raw.exports[0].name);
    try testing.expectEqual(ExternalKind.func, raw.exports[0].kind);
    try testing.expectEqual(@as(u32, 1), raw.exports[0].index);
    try testing.expectEqual(@as(u32, 49), raw.exports[0].offset);
    try testing.expectEqualStrings("m", raw.exports[1].name);
    try testing.expectEqual(ExternalKind.memory, raw.exports[1].kind);
    try testing.expectEqualStrings("g", raw.exports[2].name);
    try testing.expectEqual(ExternalKind.global, raw.exports[2].kind);

    try testing.expect(raw.globals[0].type.mutable);
    try testing.expectEqual(@as(u32, 43), raw.globals[0].init.offset);
    try testing.expectEqualStrings("\x41\x2A\x0B", raw.globals[0].init.bytes);

    try testing.expectEqualStrings("\x41\x00\x0B", raw.elements[0].offset.?.bytes);
    try testing.expectEqual(@as(u32, 68), raw.elements[0].offset_bytes);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, raw.elements[0].init.funcs);

    try testing.expectEqual(@as(u32, 87), raw.data[0].offset.?.offset);
    try testing.expectEqual(@as(u32, 87), raw.data[0].offset_bytes);
    try testing.expectEqualStrings("hi!", raw.data[0].bytes);

    const code = raw.codes[0];
    try testing.expectEqualStrings("\x0B", code.body);
    try testing.expectEqual(@as(u32, 80), code.size_offset);
    try testing.expectEqual(@as(u32, 82), code.body_offset);
    try testing.expectEqual(@as(u32, 82), code.end_offset);

    try testing.expectEqual(@as(u32, 8), raw.section_offsets.type_sec);
    try testing.expectEqual(@as(u32, 14), raw.section_offsets.import_sec);
    try testing.expectEqual(@as(u32, 23), raw.section_offsets.function_sec);
    try testing.expectEqual(@as(u32, 27), raw.section_offsets.table_sec);
    try testing.expectEqual(@as(u32, 33), raw.section_offsets.memory_sec);
    try testing.expectEqual(@as(u32, 38), raw.section_offsets.global_sec);
    try testing.expectEqual(@as(u32, 46), raw.section_offsets.export_sec);
    try testing.expectEqual(@as(u32, 61), raw.section_offsets.start_sec);
    try testing.expectEqual(@as(u32, 64), raw.section_offsets.element_sec);
    try testing.expectEqual(@as(u32, 74), raw.section_offsets.data_count_sec);
    try testing.expectEqual(@as(u32, 77), raw.section_offsets.code_sec);
    try testing.expectEqual(@as(u32, 83), raw.section_offsets.data_sec);
}
