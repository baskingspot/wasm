//! Runtime instance: linked imports, index spaces, linear memory, tables,
//! globals, and the shared value and frame stacks the interpreter runs on.
//!
//! An instance borrows its `Module` for its lifetime and owns every allocation
//! made from the spawn `gpa`; `deinit` releases them. Imported memories,
//! tables, and globals stay owned by the embedder.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Call = @import("Call.zig");
const Global = @import("Global.zig");
const Import = @import("Import.zig");
const HostFn = Import.HostFn;
const SpawnOptions = Import.SpawnOptions;
const Instr = @import("Instr.zig");
const Interpreter = @import("interpreter.zig");
const Memory = @import("Memory.zig");
const Module = @import("Module.zig");
const numeric = @import("numeric.zig");
const raw_mod = @import("RawModule.zig");
const ExportEntry = raw_mod.ExportEntry;
const ExternalKind = raw_mod.ExternalKind;
const ImportDesc = raw_mod.ImportDesc;
const ImportEntry = raw_mod.ImportEntry;
const RawModule = raw_mod.RawModule;
const Table = @import("Table.zig");
const Trap = @import("Trap.zig").Trap;
const TrapInfo = @import("Trap.zig").TrapInfo;
const Validated = @import("Validated.zig");
const ConstOp = Validated.ConstOp;
const ElemExpr = Validated.ElemExpr;
const ValidatedFn = Validated.ValidatedFn;
const ValidatedModule = Validated.ValidatedModule;
const value_mod = @import("Value.zig");
const Diagnostics = value_mod.Diagnostics;
const FuncRef = value_mod.FuncRef;
const FuncType = value_mod.FuncType;
const GlobalType = value_mod.GlobalType;
const Limits = value_mod.Limits;
const max_results = value_mod.max_results;
const MemoryType = value_mod.MemoryType;
const Results = value_mod.Results;
const TableType = value_mod.TableType;
const Valtype = value_mod.Valtype;
const Value = value_mod.Value;

/// WebAssembly 2.0 caps linear memory at 65536 64 KiB pages.
const max_memory_pages: u32 = 65_536;

pub const Instance = @This();

pub const LinkError = error{
    UnknownImport,
    DuplicateImport,
    InvalidImportBinding,
    ImportKindMismatch,
    ImportTypeMismatch,
    MemoryLimitExceeded,
    TableLimitExceeded,
};

pub const SpawnError = LinkError || Trap || error{OutOfMemory};

pub const CallError = Trap || error{
    UnknownExport,
    ExportNotFunction,
    ArgumentCountMismatch,
    ArgumentTypeMismatch,
    TooManyResults,
    Exit,
};

/// Host-function binding stored in the function index space. `type_index`
/// names the module's declared `FuncType` for the import.
pub const HostBinding = struct {
    function: HostFn,
    context: ?*anyopaque,
    type_index: u32,
};

pub const FuncEntry = union(enum) {
    host: HostBinding,
    /// Index into `ValidatedModule.funcs`.
    wasm: u32,
};

/// Active call frame. `func` is an instance function index; `base` is the
/// frame's slot 0 and `local_count` covers params and declared locals.
pub const Frame = struct {
    func: u32,
    pc: u32,
    base: u32,
    local_count: u32,
};

gpa: Allocator,
module: *const Module,
limits: Limits,
memory_ptr: ?*Memory,
tables: []*Table,
globals: []*Global,
funcs: []FuncEntry,
data_dropped: []bool,
elem_dropped: []bool,
values: []u64,
sp: u32,
frames: []Frame,
fp: u32,
fuel_remaining: u64,
trap_info: TrapInfo,
exit_code: ?u32,

pub fn spawn(gpa: Allocator, module: *const Module, options: SpawnOptions) SpawnError!Instance {
    const raw = &module.raw;
    const limits = options.limits;
    const diagnostics = options.diagnostics;

    const funcs = try gpa.alloc(FuncEntry, totalFuncs(raw));
    errdefer gpa.free(funcs);
    fillDefinedFuncs(funcs, raw);

    const tables = try gpa.alloc(*Table, totalItems(raw, .table, raw.tables.len));
    errdefer gpa.free(tables);
    const globals = try gpa.alloc(*Global, totalItems(raw, .global, raw.globals.len));
    errdefer gpa.free(globals);

    var inst: Instance = .{
        .gpa = gpa,
        .module = module,
        .limits = limits,
        .memory_ptr = null,
        .tables = tables,
        .globals = globals,
        .funcs = funcs,
        .data_dropped = &.{},
        .elem_dropped = &.{},
        .values = &.{},
        .sp = 0,
        .frames = &.{},
        .fp = 0,
        .fuel_remaining = limits.fuel,
        .trap_info = .{},
        .exit_code = null,
    };

    try inst.linkImports(raw, options);
    try inst.initDefinedGlobals(raw);
    errdefer inst.destroyDefinedGlobals();
    try inst.initDefinedMemory(raw, limits, diagnostics);
    errdefer inst.destroyDefinedMemory();
    try inst.initDefinedTables(raw, limits, diagnostics);
    errdefer inst.destroyDefinedTables();

    const data_dropped = try gpa.alloc(bool, raw.data.len);
    errdefer gpa.free(data_dropped);
    @memset(data_dropped, false);
    inst.data_dropped = data_dropped;

    const elem_dropped = try gpa.alloc(bool, raw.elements.len);
    errdefer gpa.free(elem_dropped);
    @memset(elem_dropped, false);
    inst.elem_dropped = elem_dropped;

    try inst.initSegments(raw, diagnostics);

    const values_buf = try gpa.alloc(u64, limits.max_values);
    errdefer gpa.free(values_buf);
    @memset(values_buf, 0);
    inst.values = values_buf;

    const frame_buf = try gpa.alloc(Frame, limits.max_call_depth);
    errdefer gpa.free(frame_buf);
    inst.frames = frame_buf;

    if (raw.start) |start_index| {
        _ = inst.callFunc(start_index, &.{}) catch |err| switch (err) {
            // The start function may request exit; the instance is ready and
            // the embedder observes `exitCode()`.
            error.Exit => return inst,
            error.UnknownExport,
            error.ExportNotFunction,
            error.ArgumentCountMismatch,
            error.ArgumentTypeMismatch,
            error.TooManyResults,
            => unreachable,
            else => |spawn_trap| {
                const info = inst.trap_info;
                setDiagnostics(diagnostics, info.offset, start_index, @errorName(spawn_trap));
                return spawn_trap;
            },
        };
    }
    return inst;
}

pub fn deinit(self: *Instance) void {
    const gpa = self.gpa;
    self.destroyDefinedGlobals();
    self.destroyDefinedMemory();
    self.destroyDefinedTables();
    gpa.free(self.funcs);
    gpa.free(self.tables);
    gpa.free(self.globals);
    gpa.free(self.data_dropped);
    gpa.free(self.elem_dropped);
    gpa.free(self.values);
    gpa.free(self.frames);
    self.* = undefined;
}

/// Calls the exported function `name` with a tuple of literals or `Value`s,
/// or a `[]const Value` slice. Comptime literals convert per the contract in
/// `docs/slop/architecture.md`.
pub fn call(self: *Instance, name: []const u8, args: anytype) CallError!Results {
    const T = @TypeOf(args);
    if (comptime isValueSlice(T)) return self.callValues(name, args);
    if (comptime sequenceLen(T)) |len| {
        const items = if (comptime @typeInfo(T) == .pointer) args.* else args;
        var buf: [len]Value = undefined;
        inline for (0..len) |i| buf[i] = toValue(items[i]);
        return self.callValues(name, &buf);
    }
    const single = [_]Value{toValue(args)};
    return self.callValues(name, &single);
}

pub fn callValues(self: *Instance, name: []const u8, args: []const Value) CallError!Results {
    self.trap_info = .{};
    const entry = self.findExport(name) orelse return error.UnknownExport;
    if (entry.kind != .func) return error.ExportNotFunction;
    return self.callFunc(entry.index, args);
}

pub fn callFunc(self: *Instance, func_index: u32, args: []const Value) CallError!Results {
    self.trap_info = .{};
    self.exit_code = null;

    const validated = &self.module.validated;
    const index: usize = func_index;
    if (index >= validated.func_types.len) return error.UnknownExport;
    const ftype = validated.func_types[index];
    if (args.len != ftype.params.len) return error.ArgumentCountMismatch;
    for (args, ftype.params) |arg, param_type| {
        if (arg.valtype() != param_type) return error.ArgumentTypeMismatch;
    }
    if (ftype.results.len > max_results) return error.TooManyResults;
    assert(self.sp == 0);
    assert(self.fp == 0);
    if (args.len > self.values.len or ftype.results.len > self.values.len) {
        return error.OperandStackExhausted;
    }

    for (args, 0..) |arg, i| self.values[i] = arg.encode();
    self.sp = @intCast(args.len);

    const results = self.callEntry(func_index, ftype) catch |err| {
        self.abort();
        return err;
    };
    self.abort();
    return results;
}

pub fn funcIndex(self: *Instance, name: []const u8) ?u32 {
    const entry = self.findExport(name) orelse return null;
    if (entry.kind != .func) return null;
    return entry.index;
}

pub fn exportMemory(self: *Instance, name: []const u8) ?*Memory {
    const entry = self.findExport(name) orelse return null;
    if (entry.kind != .memory) return null;
    return self.memory_ptr;
}

pub fn exportGlobal(self: *Instance, name: []const u8) ?*Global {
    const entry = self.findExport(name) orelse return null;
    if (entry.kind != .global) return null;
    const index: usize = entry.index;
    if (index >= self.globals.len) return null;
    return self.globals[index];
}

pub fn exportTable(self: *Instance, name: []const u8) ?*Table {
    const entry = self.findExport(name) orelse return null;
    if (entry.kind != .table) return null;
    const index: usize = entry.index;
    if (index >= self.tables.len) return null;
    return self.tables[index];
}

pub fn memory(self: *Instance) ?*Memory {
    return self.memory_ptr;
}

pub fn exitCode(self: *Instance) ?u32 {
    return self.exit_code;
}

pub fn trap(self: *const Instance) TrapInfo {
    return self.trap_info;
}

pub fn fuel(self: *const Instance) u64 {
    return self.fuel_remaining;
}

/// Performs a `call` instruction: the callee's arguments are the top slots
/// already on the stack. Used by the interpreter.
pub fn enterCall(self: *Instance, func_index: u32) Trap!void {
    switch (self.funcs[func_index]) {
        .host => |entry| {
            const ftype = self.module.validated.func_types[func_index];
            const param_count: u32 = @intCast(ftype.params.len);
            return self.invokeHost(entry, ftype, self.sp - param_count);
        },
        .wasm => return self.pushWasmFrame(func_index),
    }
}

/// Pushes a frame for `func_index`. Arguments are the top `param_count` slots
/// already on the stack; declared locals are zero-filled.
pub fn pushWasmFrame(self: *Instance, func_index: u32) Trap!void {
    const validated = &self.module.validated;
    const fn_index = switch (self.funcs[func_index]) {
        .wasm => |index| index,
        .host => unreachable,
    };
    const vfn = &validated.funcs[fn_index];
    const param_count: u32 = @intCast(validated.func_types[func_index].params.len);
    const base = self.sp - param_count;
    const depth: usize = self.fp;
    if (depth >= self.frames.len) return error.CallDepthExhausted;
    const top: u64 = @as(u64, base) + vfn.local_count + vfn.max_stack;
    const capacity: u64 = self.values.len;
    if (top > capacity) return error.OperandStackExhausted;

    const local_end = base + vfn.local_count;
    if (local_end > self.sp) @memset(self.values[self.sp..local_end], 0);
    self.sp = local_end;
    self.frames[depth] = .{
        .func = func_index,
        .pc = 0,
        .base = base,
        .local_count = vfn.local_count,
    };
    self.fp += 1;
}

/// Runs a host import from the interpreter. Arguments sit at
/// `values[base..base+param_count)` and results are written back at `base`.
/// A `requestExit` unwinds the instance and sets `exit_code`.
pub fn invokeHost(self: *Instance, entry: HostBinding, ftype: FuncType, base: u32) Trap!void {
    const arg_values = self.decodeArgs(ftype, base);
    var view: Call = .init(
        &ftype,
        arg_values[0..ftype.params.len],
        self.memory_ptr,
        entry.context,
        &self.exit_code,
    );
    try entry.function(&view);
    if (self.exit_code != null) {
        self.abort();
        return;
    }
    const result_values = view.results();
    for (result_values, 0..) |value, i| {
        self.values[@as(usize, base) + i] = value.encode();
    }
    self.sp = base + @as(u32, @intCast(result_values.len));
}

/// Evaluates an element-segment initializer to an encoded table slot: 0 is
/// null and `func_index + 1` otherwise. Shared with the interpreter for
/// `table.init`.
pub fn elemSlot(self: *const Instance, expr: ElemExpr) FuncRef {
    return switch (expr) {
        .null_ref => 0,
        .func => |func_index| func_index + 1,
        .global_get => |global_index| @truncate(self.globals[global_index].slot),
    };
}

fn callEntry(self: *Instance, func_index: u32, ftype: FuncType) CallError!Results {
    switch (self.funcs[func_index]) {
        .host => |entry| {
            try self.invokeTopLevelHost(entry, ftype);
            if (self.exit_code != null) return error.Exit;
        },
        .wasm => {
            try self.pushWasmFrame(func_index);
            try Interpreter.run(self);
            if (self.exit_code != null) return error.Exit;
        },
    }
    return self.collectResults(ftype.results);
}

fn invokeTopLevelHost(self: *Instance, entry: HostBinding, ftype: FuncType) Trap!void {
    const arg_values = self.decodeArgs(ftype, 0);
    var view: Call = .init(
        &ftype,
        arg_values[0..ftype.params.len],
        self.memory_ptr,
        entry.context,
        &self.exit_code,
    );
    try entry.function(&view);
    if (self.exit_code != null) return;
    const result_values = view.results();
    for (result_values, 0..) |value, i| self.values[i] = value.encode();
}

/// Decodes `ftype.params.len` argument slots starting at `start` into typed
/// values for a host call view.
fn decodeArgs(self: *const Instance, ftype: FuncType, start: usize) [max_results]Value {
    var decoded: [max_results]Value = undefined;
    for (ftype.params, 0..) |valtype, i| {
        decoded[i] = valtype.decode(self.values[start + i]);
    }
    return decoded;
}

fn collectResults(self: *const Instance, result_types: []const Valtype) Results {
    var results: Results = .{ .len = @intCast(result_types.len) };
    for (result_types, 0..) |valtype, i| {
        results.buf[i] = valtype.decode(self.values[i]);
    }
    return results;
}

fn abort(self: *Instance) void {
    self.fp = 0;
    self.sp = 0;
}

fn linkImports(self: *Instance, raw: *const RawModule, options: SpawnOptions) SpawnError!void {
    const diagnostics = options.diagnostics;
    var func_i: usize = 0;
    var global_i: usize = 0;
    var table_i: usize = 0;
    for (raw.imports) |entry| {
        const binding = try findBinding(options.imports, entry, diagnostics);
        switch (entry.desc) {
            .func => |type_index| {
                const function = binding.func orelse
                    return linkFail(entry, diagnostics, error.ImportKindMismatch);
                const ftype = raw.types[type_index];
                if (ftype.params.len > max_results or ftype.results.len > max_results) {
                    return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                }
                self.funcs[func_i] = .{ .host = .{
                    .function = function,
                    .context = binding.context,
                    .type_index = type_index,
                } };
                func_i += 1;
            },
            .global => |declared| {
                const global = binding.global orelse
                    return linkFail(entry, diagnostics, error.ImportKindMismatch);
                const mutable = global.mutability == .mutable;
                if (global.valtype != declared.valtype or mutable != declared.mutable) {
                    return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                }
                self.globals[global_i] = global;
                global_i += 1;
            },
            .table => |declared| {
                const table = binding.table orelse
                    return linkFail(entry, diagnostics, error.ImportKindMismatch);
                if (!tableSatisfies(declared, table)) {
                    return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                }
                if (table.size() > self.limits.max_table_elements) {
                    return linkFail(entry, diagnostics, error.TableLimitExceeded);
                }
                self.tables[table_i] = table;
                table_i += 1;
            },
            .memory => |declared| {
                const provided = binding.memory orelse
                    return linkFail(entry, diagnostics, error.ImportKindMismatch);
                if (!memorySatisfies(declared, provided)) {
                    return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                }
                if (provided.sizePages() > self.limits.max_pages) {
                    return linkFail(entry, diagnostics, error.MemoryLimitExceeded);
                }
                self.memory_ptr = provided;
            },
        }
    }
}

fn initDefinedGlobals(self: *Instance, raw: *const RawModule) SpawnError!void {
    const defs = self.module.validated.globals;
    const start: usize = @intCast(importCount(raw, .global));
    var built: usize = 0;
    errdefer self.destroyOwnedGlobals(start, built);
    for (defs, 0..) |def, i| {
        const slot = try self.evalConst(def.init);
        const global = try self.gpa.create(Global);
        const value = def.type.valtype.decode(slot);
        global.* = .init(def.type.valtype, mutabilityOf(def.type), value);
        self.globals[start + i] = global;
        built += 1;
    }
}

fn initDefinedMemory(
    self: *Instance,
    raw: *const RawModule,
    limits: Limits,
    diagnostics: ?*Diagnostics,
) SpawnError!void {
    if (raw.memories.len == 0) return;
    const declared = raw.memories[0].limits;
    const ceiling = declared.max orelse max_memory_pages;
    const cap = @min(@min(ceiling, limits.max_pages), max_memory_pages);
    if (declared.min > cap) {
        setDiagnostics(diagnostics, raw.section_offsets.memory_sec, null, "memory limit exceeded");
        return error.MemoryLimitExceeded;
    }
    const owned = try self.gpa.create(Memory);
    owned.* = Memory.init(self.gpa, declared.min, cap) catch |err| {
        self.gpa.destroy(owned);
        return err;
    };
    self.memory_ptr = owned;
}

fn initDefinedTables(
    self: *Instance,
    raw: *const RawModule,
    limits: Limits,
    diagnostics: ?*Diagnostics,
) SpawnError!void {
    const start: usize = @intCast(importCount(raw, .table));
    var built: usize = 0;
    errdefer self.destroyOwnedTables(start, built);
    for (raw.tables, 0..) |table_type, i| {
        const ceiling = table_type.limits.max orelse std.math.maxInt(u32);
        const cap = @min(ceiling, limits.max_table_elements);
        if (table_type.limits.min > cap) {
            const offset = raw.section_offsets.table_sec;
            setDiagnostics(diagnostics, offset, null, "table limit exceeded");
            return error.TableLimitExceeded;
        }
        const table = try self.gpa.create(Table);
        table.* = Table.init(self.gpa, table_type.limits.min, cap) catch |err| {
            self.gpa.destroy(table);
            return err;
        };
        self.tables[start + i] = table;
        built += 1;
    }
}

fn initSegments(
    self: *Instance,
    raw: *const RawModule,
    diagnostics: ?*Diagnostics,
) SpawnError!void {
    const validated = &self.module.validated;
    for (raw.elements, 0..) |segment, i| {
        const offset_ops = validated.elem_offsets[i] orelse continue;
        const start: u32 = @truncate(try self.evalConst(offset_ops));
        const table = self.tables[segment.table_index];
        const exprs = validated.elem_inits[i];
        const table_size: u64 = table.size();
        if (@as(u64, start) + exprs.len > table_size) {
            setDiagnostics(
                diagnostics,
                segment.offset_bytes,
                null,
                "element segment out of bounds",
            );
            return error.TableOutOfBounds;
        }
        for (exprs, 0..) |expr, j| {
            const slot = self.elemSlot(expr);
            try table.set(start + @as(u32, @intCast(j)), slot);
        }
    }
    for (raw.elements, 0..) |segment, i| {
        if (segment.mode != .passive) self.elem_dropped[i] = true;
    }
    for (raw.data, 0..) |segment, i| {
        const offset_ops = validated.data_offsets[i] orelse continue;
        const start: u32 = @truncate(try self.evalConst(offset_ops));
        const linear = self.memory_ptr orelse {
            setDiagnostics(diagnostics, segment.offset_bytes, null, "data segment without memory");
            return error.MemoryOutOfBounds;
        };
        linear.write(start, segment.bytes) catch {
            setDiagnostics(diagnostics, segment.offset_bytes, null, "data segment out of bounds");
            return error.MemoryOutOfBounds;
        };
    }
    for (raw.data, 0..) |segment, i| {
        if (segment.mode != .passive) self.data_dropped[i] = true;
    }
}

/// Evaluates a validated constant expression to an instance slot. The operand
/// stack is sized to the expression, so extended-const nesting needs no cap.
fn evalConst(self: *const Instance, ops: []const ConstOp) error{OutOfMemory}!u64 {
    var inline_stack: [32]u64 = undefined;
    const heap = ops.len > inline_stack.len;
    const stack: []u64 = if (heap) try self.gpa.alloc(u64, ops.len) else inline_stack[0..ops.len];
    defer if (heap) self.gpa.free(stack);

    var height: usize = 0;
    for (ops) |const_op| {
        switch (const_op) {
            .i32 => |value| {
                stack[height] = (Value{ .i32 = value }).encode();
                height += 1;
            },
            .i64 => |value| {
                stack[height] = (Value{ .i64 = value }).encode();
                height += 1;
            },
            .f32 => |value| {
                stack[height] = (Value{ .f32 = value }).encode();
                height += 1;
            },
            .f64 => |value| {
                stack[height] = (Value{ .f64 = value }).encode();
                height += 1;
            },
            .global_get => |index| {
                stack[height] = self.globals[index].slot;
                height += 1;
            },
            .ref_null => {
                stack[height] = 0;
                height += 1;
            },
            .ref_func => |index| {
                stack[height] = @as(u64, index) + 1;
                height += 1;
            },
            .i32_add, .i32_sub, .i32_mul => {
                const rhs: u32 = @truncate(stack[height - 1]);
                const lhs: u32 = @truncate(stack[height - 2]);
                const result = switch (const_op) {
                    .i32_add => numeric.i32Add(lhs, rhs),
                    .i32_sub => numeric.i32Sub(lhs, rhs),
                    .i32_mul => numeric.i32Mul(lhs, rhs),
                    else => unreachable,
                };
                stack[height - 2] = result;
                height -= 1;
            },
            .i64_add, .i64_sub, .i64_mul => {
                const rhs = stack[height - 1];
                const lhs = stack[height - 2];
                const result = switch (const_op) {
                    .i64_add => numeric.i64Add(lhs, rhs),
                    .i64_sub => numeric.i64Sub(lhs, rhs),
                    .i64_mul => numeric.i64Mul(lhs, rhs),
                    else => unreachable,
                };
                stack[height - 2] = result;
                height -= 1;
            },
        }
    }
    return if (height == 0) 0 else stack[height - 1];
}

fn findExport(self: *const Instance, name: []const u8) ?ExportEntry {
    for (self.module.raw.exports) |entry| {
        if (mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn findBinding(
    bindings: []const Import,
    entry: ImportEntry,
    diagnostics: ?*Diagnostics,
) LinkError!Import {
    var match: ?Import = null;
    var matches: u32 = 0;
    for (bindings) |binding| {
        if (!mem.eql(u8, binding.module, entry.module)) continue;
        if (!mem.eql(u8, binding.name, entry.name)) continue;
        match = binding;
        matches += 1;
    }
    if (matches == 0) return linkFail(entry, diagnostics, error.UnknownImport);
    if (matches > 1) return linkFail(entry, diagnostics, error.DuplicateImport);
    const binding = match.?;
    if (binding.bindingCount() != 1) {
        return linkFail(entry, diagnostics, error.InvalidImportBinding);
    }
    return binding;
}

fn tableSatisfies(declared: TableType, table: *const Table) bool {
    if (table.size() < declared.limits.min) return false;
    if (declared.limits.max) |max| {
        if (table.max_elements > max) return false;
    }
    return true;
}

fn memorySatisfies(declared: MemoryType, provided: *const Memory) bool {
    if (provided.sizePages() < declared.limits.min) return false;
    if (declared.limits.max) |max| {
        if (provided.max_pages > max) return false;
    }
    return true;
}

fn linkFail(
    entry: ImportEntry,
    diagnostics: ?*Diagnostics,
    err: LinkError,
) LinkError {
    @branchHint(.cold);
    setDiagnostics(diagnostics, entry.offset, null, @errorName(err));
    return err;
}

fn setDiagnostics(
    diagnostics: ?*Diagnostics,
    offset: u32,
    function: ?u32,
    detail: []const u8,
) void {
    const diag = diagnostics orelse return;
    diag.* = .{ .offset = offset, .function = function, .detail = detail };
}

fn importCount(raw: *const RawModule, kind: ExternalKind) u32 {
    var count: u32 = 0;
    for (raw.imports) |entry| {
        if (importKind(entry.desc) == kind) count += 1;
    }
    return count;
}

fn importKind(desc: ImportDesc) ExternalKind {
    return switch (desc) {
        .func => .func,
        .table => .table,
        .memory => .memory,
        .global => .global,
    };
}

fn totalFuncs(raw: *const RawModule) usize {
    return raw.import_func_count + raw.func_type_indices.len;
}

fn totalItems(raw: *const RawModule, kind: ExternalKind, defined: usize) usize {
    return importCount(raw, kind) + defined;
}

fn fillDefinedFuncs(funcs: []FuncEntry, raw: *const RawModule) void {
    const imported: usize = raw.import_func_count;
    for (0..raw.func_type_indices.len) |i| {
        funcs[imported + i] = .{ .wasm = @intCast(i) };
    }
}

fn mutabilityOf(global_type: GlobalType) Global.Mutability {
    return if (global_type.mutable) .mutable else .constant;
}

fn destroyOwnedGlobals(self: *Instance, start: usize, count: usize) void {
    for (self.globals[start .. start + count]) |global| self.gpa.destroy(global);
}

fn destroyDefinedGlobals(self: *Instance) void {
    const start: usize = @intCast(importCount(&self.module.raw, .global));
    self.destroyOwnedGlobals(start, self.module.raw.globals.len);
}

fn destroyOwnedTables(self: *Instance, start: usize, count: usize) void {
    for (self.tables[start .. start + count]) |table| {
        table.deinit();
        self.gpa.destroy(table);
    }
}

fn destroyDefinedTables(self: *Instance) void {
    const start: usize = @intCast(importCount(&self.module.raw, .table));
    self.destroyOwnedTables(start, self.module.raw.tables.len);
}

fn destroyDefinedMemory(self: *Instance) void {
    if (self.module.raw.memories.len == 0) return;
    const owned = self.memory_ptr orelse return;
    owned.deinit();
    self.gpa.destroy(owned);
    self.memory_ptr = null;
}

// ---- Comptime argument conversion for `Instance.call` ----

fn isValueSlice(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .pointer and info.pointer.size == .slice and info.pointer.child == Value;
}

/// Length of a tuple, array, or pointer-to-either argument list; null when
/// `args` is a single argument.
fn sequenceLen(comptime T: type) ?usize {
    const info = @typeInfo(T);
    return switch (info) {
        .array => |array| array.len,
        .@"struct" => |s| if (s.is_tuple) s.field_names.len else null,
        .pointer => |pointer| if (pointer.size == .one) sequenceLen(pointer.child) else null,
        else => null,
    };
}

fn toValue(arg: anytype) Value {
    const T = @TypeOf(arg);
    if (comptime T == Value) return arg;
    return switch (@typeInfo(T)) {
        .comptime_int => blk: {
            if (comptime arg < std.math.minInt(i32) or arg > std.math.maxInt(i32)) {
                @compileError("call argument out of i32 range; annotate as i64 to widen");
            } else {
                break :blk .{ .i32 = @intCast(arg) };
            }
        },
        .comptime_float => .{ .f64 = @floatCast(arg) },
        .int => |info| switch (info.signedness) {
            .signed => switch (info.bits) {
                32 => .{ .i32 = @intCast(arg) },
                64 => .{ .i64 = @intCast(arg) },
                else => @compileError("unsupported call argument type " ++ @typeName(T)),
            },
            // FuncRef is u32; slots encode index+1 so null stays 0.
            .unsigned => switch (info.bits) {
                32 => .{ .funcref = @intCast(arg) },
                else => @compileError("unsupported call argument type " ++ @typeName(T)),
            },
        },
        .float => |info| switch (info.bits) {
            32 => .{ .f32 = @floatCast(arg) },
            64 => .{ .f64 = @floatCast(arg) },
            else => @compileError("unsupported call argument type " ++ @typeName(T)),
        },
        .optional => |optional| blk: {
            if (comptime optional.child == FuncRef) {
                break :blk .{ .funcref = arg };
            } else {
                @compileError("optional call argument must be ?FuncRef");
            }
        },
        .@"struct" => |s| blk: {
            if (comptime s.field_names.len == 1) {
                const name = s.field_names[0];
                if (comptime mem.eql(u8, name, "i32")) {
                    break :blk .{ .i32 = @intCast(@field(arg, "i32")) };
                } else if (comptime mem.eql(u8, name, "i64")) {
                    break :blk .{ .i64 = @intCast(@field(arg, "i64")) };
                } else if (comptime mem.eql(u8, name, "f32")) {
                    break :blk .{ .f32 = @floatCast(@field(arg, "f32")) };
                } else if (comptime mem.eql(u8, name, "f64")) {
                    break :blk .{ .f64 = @floatCast(@field(arg, "f64")) };
                } else if (comptime mem.eql(u8, name, "funcref")) {
                    break :blk .{ .funcref = @field(arg, "funcref") };
                }
            }
            @compileError("unsupported call argument type " ++ @typeName(T));
        },
        else => @compileError("unsupported call argument type " ++ @typeName(T)),
    };
}

// ---- Test-only module builder ----

/// Test-only helper: builds a `Module` literal around hand-written raw and
/// validated views so instance and interpreter tests need no wasm bytes.
pub const TestHarness = struct {
    raw: RawModule = emptyRaw(),
    funcs: []const ValidatedFn = &.{},
    globals: []const Validated.ValidatedGlobal = &.{},
    elem_offsets: []const ?[]const ConstOp = &.{},
    data_offsets: []const ?[]const ConstOp = &.{},
    elem_inits: []const []const ElemExpr = &.{},
    func_types: []const FuncType = &.{},
    global_types: []const GlobalType = &.{},
    table_types: []const TableType = &.{},
    memory_types: []const MemoryType = &.{},
    elem_types: []const Valtype = &.{},

    pub fn module(self: TestHarness) Module {
        const raw = self.raw;
        return .{
            .arena = .init(testing.allocator),
            .bytes = raw.bytes,
            .raw = raw,
            .validated = .{
                .funcs = self.funcs,
                .globals = self.globals,
                .elem_offsets = self.elem_offsets,
                .data_offsets = self.data_offsets,
                .elem_inits = self.elem_inits,
                .global_types = self.global_types,
                .func_types = self.func_types,
                .table_types = self.table_types,
                .memory_types = self.memory_types,
                .elem_types = self.elem_types,
                .data_count = @intCast(raw.data.len),
                .import_func_count = raw.import_func_count,
                .has_memory = self.memory_types.len > 0,
                .has_table = self.table_types.len > 0,
            },
            .func_names = &.{},
        };
    }
};

fn emptyRaw() RawModule {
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
        .section_offsets = .{},
    };
}

// ---- Tests ----

fn testFn(
    code: []const Instr.Instr,
    param_count: u32,
    result_count: u32,
) ValidatedFn {
    return .{
        .code = code,
        .targets = &.{},
        .br_table = &.{},
        .local_count = param_count,
        .max_stack = 4,
        .body_offset = 0,
        .param_count = param_count,
        .result_count = result_count,
    };
}

fn withImm(code: Instr.Op, imm: Instr.Imm) Instr.Instr {
    return .{ .op = code, .offset = 0, .imm = imm };
}

const i32_type: FuncType = .{ .params = &.{}, .results = &.{.i32} };
const identity_i32: FuncType = .{ .params = &.{.i32}, .results = &.{.i32} };
const const_i32: Instr.Instr = .{ .op = .i32_const, .offset = 0, .imm = .{ .i32 = 42 } };
const end_instr: Instr.Instr = .{ .op = .end, .offset = 0, .imm = .none };

test "spawn runs a minimal exported function and returns results" {
    const code = [_]Instr.Instr{ const_i32, end_instr };
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{i32_type},
            .imports = &.{},
            .func_type_indices = &.{0},
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{.{
                .name = "answer",
                .kind = .func,
                .index = 0,
                .offset = 0,
            }},
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &.{testFn(&code, 0, 1)},
        .func_types = &.{i32_type},
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    try testing.expectEqual(@as(?u32, 0), inst.funcIndex("answer"));
    try testing.expectEqual(@as(?u32, null), inst.funcIndex("missing"));
    try testing.expectEqual(@as(?*Memory, null), inst.exportMemory("answer"));
    try testing.expectEqual(@as(?*Global, null), inst.exportGlobal("answer"));
    try testing.expectEqual(@as(?*Table, null), inst.exportTable("answer"));

    const results = try inst.call("answer", .{});
    try testing.expectEqual(@as(usize, 1), results.slice().len);
    try testing.expectEqual(@as(i32, 42), results.single().i32);

    try testing.expectEqual(@as(?u32, null), inst.exitCode());
    try testing.expectEqual(@as(u32, 0), inst.trap().function);
    try testing.expectEqual(@as(u32, 0), inst.trap().offset);
}

test "call errors: unknown export, not a function, arity and types" {
    const code = [_]Instr.Instr{
        withImm(.local_get, .{ .idx = 0 }),
        end_instr,
    };
    var module = (TestHarness{
        .raw = .{
            .bytes = &.{},
            .types = &.{identity_i32},
            .imports = &.{},
            .func_type_indices = &.{0},
            .tables = &.{},
            .memories = &.{},
            .globals = &.{},
            .exports = &.{
                .{ .name = "id", .kind = .func, .index = 0, .offset = 0 },
                .{ .name = "mem", .kind = .memory, .index = 0, .offset = 0 },
            },
            .start = null,
            .elements = &.{},
            .codes = &.{},
            .data = &.{},
            .data_count = null,
            .import_func_count = 0,
            .section_offsets = .{},
        },
        .funcs = &.{testFn(&code, 1, 1)},
        .func_types = &.{identity_i32},
    }).module();
    var inst: Instance = try .spawn(testing.allocator, &module, .{});
    defer inst.deinit();

    const gpa = testing.allocator;
    try testing.expectError(error.UnknownExport, inst.call("nope", .{}));
    try testing.expectError(error.ExportNotFunction, inst.call("mem", .{}));
    try testing.expectError(error.ArgumentCountMismatch, inst.call("id", .{}));
    try testing.expectError(error.ArgumentCountMismatch, inst.call("id", .{ 1, 2 }));
    try testing.expectError(error.ArgumentTypeMismatch, inst.call("id", .{@as(i64, 1)}));
    try testing.expectError(error.ArgumentTypeMismatch, inst.call("id", .{1.5}));
    try testing.expectError(error.ArgumentTypeMismatch, inst.call("id", .{@as(f32, 1.0)}));

    const results = try inst.call("id", .{7});
    try testing.expectEqual(@as(i32, 7), results.single().i32);
    const from_slice = try inst.callValues("id", &.{.{ .i32 = -3 }});
    try testing.expectEqual(@as(i32, -3), from_slice.single().i32);
    const from_tuple = try inst.call("id", .{.{ .i32 = 9 }});
    try testing.expectEqual(@as(i32, 9), from_tuple.single().i32);
    _ = gpa;
}

test "link errors: missing, duplicate, invalid, kind and type mismatch" {
    const gpa = testing.allocator;
    const import_entry: ImportEntry = .{
        .module = "env",
        .name = "log",
        .desc = .{ .func = 0 },
        .offset = 12,
    };
    const void_type: FuncType = .{ .params = &.{}, .results = &.{} };
    const raw: RawModule = .{
        .bytes = &.{},
        .types = &.{void_type},
        .imports = &.{import_entry},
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
        .import_func_count = 1,
        .section_offsets = .{},
    };
    const func_types = [_]FuncType{ void_type, void_type };
    var harness: TestHarness = .{
        .raw = raw,
        .funcs = &.{},
        .func_types = &func_types,
    };
    var module = harness.module();

    var diag: Diagnostics = .{};
    try testing.expectError(
        error.UnknownImport,
        Instance.spawn(gpa, &module, .{ .diagnostics = &diag }),
    );
    try testing.expectEqual(@as(u32, 12), diag.offset);
    try testing.expect(diag.detail != null);

    // A binding with two fields set is invalid.
    const bad_binding = [_]Import{.{
        .module = "env",
        .name = "log",
        .func = &noopHost,
        .global = &dummy_global,
    }};
    try testing.expectError(
        error.InvalidImportBinding,
        Instance.spawn(gpa, &module, .{ .imports = &bad_binding }),
    );

    // Two bindings for one name are duplicates.
    const duplicate = [_]Import{
        .{ .module = "env", .name = "log", .func = &noopHost },
        .{ .module = "env", .name = "log", .func = &noopHost },
    };
    try testing.expectError(
        error.DuplicateImport,
        Instance.spawn(gpa, &module, .{ .imports = &duplicate }),
    );

    // The declared import is a function; a global binding is a kind mismatch.
    const wrong_kind = [_]Import{.{
        .module = "env",
        .name = "log",
        .global = &dummy_global,
    }};
    try testing.expectError(
        error.ImportKindMismatch,
        Instance.spawn(gpa, &module, .{ .imports = &wrong_kind }),
    );

    // Unused bindings are ignored.
    const extra = [_]Import{
        .{ .module = "env", .name = "log", .func = &noopHost },
        .{ .module = "other", .name = "unused", .memory = &dummy_memory },
    };
    var inst: Instance = try .spawn(gpa, &module, .{ .imports = &extra });
    inst.deinit();
}

test "link errors: import type mismatch when the host signature exceeds max_results" {
    const gpa = testing.allocator;
    const wide_params: [max_results + 1]Valtype = comptime blk: {
        var items: [max_results + 1]Valtype = undefined;
        for (&items) |*item| item.* = .i32;
        break :blk items;
    };
    const wide_type: FuncType = .{ .params = &wide_params, .results = &.{} };
    const raw: RawModule = .{
        .bytes = &.{},
        .types = &.{wide_type},
        .imports = &.{.{
            .module = "env",
            .name = "wide",
            .desc = .{ .func = 0 },
            .offset = 4,
        }},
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
        .import_func_count = 1,
        .section_offsets = .{},
    };
    const func_types = [_]FuncType{wide_type};
    var module = (TestHarness{ .raw = raw, .func_types = &func_types }).module();
    const bindings = [_]Import{.{ .module = "env", .name = "wide", .func = &noopHost }};
    try testing.expectError(
        error.ImportTypeMismatch,
        Instance.spawn(gpa, &module, .{ .imports = &bindings }),
    );
}

test "host import binding and export accessors" {
    const gpa = testing.allocator;
    const void_type: FuncType = .{ .params = &.{}, .results = &.{} };
    const raw: RawModule = .{
        .bytes = &.{},
        .types = &.{void_type},
        .imports = &.{.{
            .module = "env",
            .name = "log",
            .desc = .{ .func = 0 },
            .offset = 0,
        }},
        .func_type_indices = &.{},
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .exports = &.{.{ .name = "log", .kind = .func, .index = 0, .offset = 0 }},
        .start = null,
        .elements = &.{},
        .codes = &.{},
        .data = &.{},
        .data_count = null,
        .import_func_count = 1,
        .section_offsets = .{},
    };
    const func_types = [_]FuncType{void_type};
    var module = (TestHarness{ .raw = raw, .func_types = &func_types }).module();

    const bindings = [_]Import{.{ .module = "env", .name = "log", .func = &noopHost }};
    var inst: Instance = try .spawn(gpa, &module, .{ .imports = &bindings });
    defer inst.deinit();

    try testing.expectEqual(@as(?u32, 0), inst.funcIndex("log"));
    const results = try inst.call("log", .{});
    try testing.expectEqual(@as(usize, 0), results.slice().len);
}

fn noopHost(view: *Call) Trap!void {
    _ = view;
}

var dummy_global: Global = .init(.i32, .constant, .{ .i32 = 0 });
var dummy_memory: Memory = undefined;
