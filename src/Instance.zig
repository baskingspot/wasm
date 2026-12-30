//! Runtime instance: linked imports, index spaces, linear memory, tables,
//! globals, and the shared value and frame stacks the interpreter runs on.
//!
//! An instance retains its Module's immutable compiled backing and owns every
//! allocation made from the spawn `gpa`; `deinit` releases them without
//! allocating. Imported memories, tables, and globals stay owned by the
//! embedder.

const std = @import("std");
const atomic = std.atomic;
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const Thread = std.Thread;
const builtin = @import("builtin");

const Call = @import("Call.zig");
const Funcref = @import("Funcref.zig");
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
const Trap = @import("trap.zig").Trap;
const TrapInfo = @import("trap.zig").TrapInfo;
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
pub const max_memory_pages: u32 = 65_536;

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
    /// A host function called the instance that is running it.
    ReentrantCall,
    Exit,
};

/// Host-function binding stored in the function index space. `type_index`
/// names the module's declared `FuncType` for the import. `offset` names its
/// declaration for a trap on a direct host call.
pub const HostBinding = struct {
    function: HostFn,
    context: ?*anyopaque,
    type_index: u32,
    offset: u32,
};

/// Import of a function exported by another instance. A `FuncRef` names the
/// defining instance, so `core` holds the host binding or wasm function itself.
pub const Foreign = struct {
    core: *Core,
    func_index: u32,
};

pub const FuncEntry = union(enum) {
    host: HostBinding,
    /// Index into `ValidatedModule.funcs`.
    wasm: u32,
    foreign: Foreign,
};

/// Result of resolving a function index through any `.foreign` imports.
pub const Resolved = union(enum) {
    host: HostResolved,
    wasm: WasmResolved,
};

pub const HostResolved = struct {
    core: *Core,
    func_index: u32,
    binding: HostBinding,
    func_type: FuncType,
};

pub const WasmResolved = struct {
    core: *Core,
    func_index: u32,
    validated_index: u32,
    func_type: FuncType,
};

var next_instance_id: atomic.Value(u64) = .init(1);

// Core graphs are confined to one host thread. Independent threads have
// independent collector state, so unrelated instances never race here.
threadlocal var live_cores: ?*Core = null;
threadlocal var in_gc: bool = false;
threadlocal var execution_depth: u32 = 0;
/// Collector passes on this thread. Tests assert which releases scan.
threadlocal var test_collections: u32 = 0;

/// Guest stack slots hold uncounted references, so a Core that reaches zero
/// references during a call is left for the collector at the outermost exit.
fn enterExecution() void {
    Funcref.hold();
    execution_depth += 1;
}

fn leaveExecution() void {
    assert(execution_depth > 0);
    execution_depth -= 1;
    Funcref.unhold();
}

/// Requests a collection. The collector's own releases never need another:
/// every survivor was marked through a path that avoids the swept Cores.
fn scheduleCollection() void {
    if (in_gc) return;
    Funcref.schedule(&collectUnreachable);
}

fn freshInstanceId() u64 {
    const fresh = next_instance_id.fetchAdd(1, .monotonic);
    if (fresh == 0) @panic("wasm instance ID space exhausted");
    return fresh;
}

fn registerCore(core: *Core) void {
    core.gc_prev = null;
    core.gc_next = live_cores;
    if (live_cores) |head| head.gc_prev = core;
    live_cores = core;
}

fn unregisterCore(core: *Core) void {
    if (core.gc_prev) |prev| prev.gc_next = core.gc_next else live_cores = core.gc_next;
    if (core.gc_next) |next| next.gc_prev = core.gc_prev;
    core.gc_prev = null;
    core.gc_next = null;
}

fn handleOwnerCore(handle: u64) ?*Core {
    const owner_ptr = Funcref.owner(handle) orelse return null;
    return @ptrCast(@alignCast(owner_ptr));
}

/// Marks `core` and pushes it on the stack of Cores whose edges are unread.
fn gcPush(pending: *?*Core, core: *Core) void {
    if (core.destroying or core.gc_mark) return;
    core.gc_mark = true;
    core.gc_pending_next = pending.*;
    pending.* = core;
}

fn gcPushEdges(pending: *?*Core, core: *Core) void {
    for (core.retained_imports.items) |target| gcPush(pending, target);
    const raw = &core.module.raw;
    const tstart: usize = @intCast(importCount(raw, .table));
    for (0..raw.tables.len) |i| {
        const table = core.tables[tstart + i];
        for (table.entries) |handle| {
            if (handleOwnerCore(handle)) |target| gcPush(pending, target);
        }
    }
    const gstart: usize = @intCast(importCount(raw, .global));
    for (0..raw.globals.len) |i| {
        const global = core.globals[gstart + i];
        if (global.valtype != .funcref) continue;
        if (handleOwnerCore(global.getSlot())) |target| gcPush(pending, target);
    }
}

/// Sweeps unreachable internal Core cycles. Roots are Cores with at least one
/// external reference (a live Instance or a host-owned table/global handle).
/// Runs only outside every `Funcref.hold` scope, so each slot it reads is
/// current and no Core is partly destroyed.
fn collectUnreachable() void {
    assert(execution_depth == 0);
    assert(!in_gc);
    in_gc = true;
    defer in_gc = false;
    if (builtin.is_test) test_collections += 1;

    var core = live_cores;
    while (core) |current| : (core = current.gc_next) current.gc_mark = false;

    var pending: ?*Core = null;
    core = live_cores;
    while (core) |current| : (core = current.gc_next) {
        if (current.external_refs > 0) gcPush(&pending, current);
    }
    while (pending) |current| {
        pending = current.gc_pending_next;
        current.gc_pending_next = null;
        gcPushEdges(&pending, current);
    }

    var has_collect = false;
    core = live_cores;
    while (core) |current| : (core = current.gc_next) {
        if (!current.gc_mark) {
            current.gc_collecting = true;
            has_collect = true;
        }
    }
    if (!has_collect) return;

    // Remove edges between collected Cores before any is freed so neither
    // their table/global deinits nor retained import lists touch dead memory.
    core = live_cores;
    while (core) |current| : (core = current.gc_next) {
        if (!current.gc_collecting) continue;
        var kept: usize = 0;
        for (current.retained_imports.items) |target| {
            if (!target.gc_collecting) {
                current.retained_imports.items[kept] = target;
                kept += 1;
            }
        }
        current.retained_imports.shrinkRetainingCapacity(kept);
        const raw = &current.module.raw;
        const tstart: usize = @intCast(importCount(raw, .table));
        for (0..raw.tables.len) |i| {
            const table = current.tables[tstart + i];
            for (table.entries) |*entry| {
                if (handleOwnerCore(entry.*)) |target| {
                    if (target.gc_collecting) entry.* = 0;
                }
            }
        }
        const gstart: usize = @intCast(importCount(raw, .global));
        for (0..raw.globals.len) |i| {
            const global = current.globals[gstart + i];
            if (global.valtype != .funcref) continue;
            if (handleOwnerCore(global.getSlot())) |target| {
                if (target.gc_collecting) global.slot = 0;
            }
        }
    }

    core = live_cores;
    while (core) |current| {
        const next = current.gc_next;
        if (current.gc_collecting) current.destroy();
        core = next;
    }
}

const core_ops: Funcref.Ops = .{ .retain = &coreRetainOpaque, .release = &coreReleaseOpaque };

fn coreRetainOpaque(context: *anyopaque, external: bool) void {
    const core: *Core = @ptrCast(@alignCast(context));
    if (external) core.retainExternal() else core.retainRef();
}

fn coreReleaseOpaque(context: *anyopaque, external: bool) void {
    const core: *Core = @ptrCast(@alignCast(context));
    if (external) core.releaseExternal() else core.releaseRef();
}

/// Stable per-instance link state shared with owned funcref handles.
///
/// `Instance` values are returned and stored by value, so their address moves.
/// Owned handles point at this heap block instead, which stays put for the
/// lifetime of the instance. The Core is reference counted: the owning
/// Instance holds one reference, and tables/globals holding this Core's owned
/// handles hold additional references. When the last reference drops,
/// `destroy` frees every runtime resource and releases the compiled backing.
pub const Core = struct {
    id: u64,
    module: Module,
    gpa: Allocator,
    limits: Limits,
    fuel_remaining: u64,
    memory_ptr: ?*Memory,
    tables: []*Table,
    globals: []*Global,
    funcs: []FuncEntry,
    funcrefs: []Funcref.Obj,
    data_dropped: []bool,
    elem_dropped: []bool,
    /// Provider Cores retained for imported tables/globals/memories and
    /// wasm-function bindings. Released in `destroy` after own resources.
    retained_imports: std.ArrayList(*Core),
    refs: u32,
    /// References rooted outside the Core graph: the Instance and host-owned
    /// tables/globals. A Core with `external_refs == 0` is only reachable
    /// through internal edges and may be collected when in a cycle.
    external_refs: u32,
    destroying: bool,
    gc_prev: ?*Core,
    gc_next: ?*Core,
    gc_mark: bool,
    gc_pending_next: ?*Core,
    gc_collecting: bool,

    pub fn init(
        module: *const Module,
        gpa: Allocator,
        limits: Limits,
        tables: []*Table,
        globals: []*Global,
        funcs: []FuncEntry,
        funcrefs: []Funcref.Obj,
    ) Core {
        return .{
            .id = freshInstanceId(),
            .module = module.retain(),
            .gpa = gpa,
            .limits = limits,
            .fuel_remaining = limits.fuel,
            .memory_ptr = null,
            .tables = tables,
            .globals = globals,
            .funcs = funcs,
            .funcrefs = funcrefs,
            .data_dropped = &.{},
            .elem_dropped = &.{},
            .retained_imports = .empty,
            .refs = 1,
            .external_refs = 1,
            .destroying = false,
            .gc_prev = null,
            .gc_next = null,
            .gc_mark = false,
            .gc_pending_next = null,
            .gc_collecting = false,
        };
    }

    pub fn retainRef(self: *Core) void {
        if (self.destroying) return;
        self.refs += 1;
    }

    pub fn retainExternal(self: *Core) void {
        if (self.destroying) return;
        self.refs += 1;
        self.external_refs += 1;
    }

    pub fn releaseRef(self: *Core) void {
        if (self.destroying) return;
        assert(self.refs > 0);
        self.refs -= 1;
        self.settle();
    }

    pub fn releaseExternal(self: *Core) void {
        if (self.destroying) return;
        assert(self.refs > 0);
        assert(self.external_refs > 0);
        self.refs -= 1;
        self.external_refs -= 1;
        self.settle();
    }

    /// Handles a dropped reference. An external root is reachable. Without
    /// one, the last reference destroys the Core, and any other reference may
    /// come from a cycle that this release cut off.
    fn settle(self: *Core) void {
        if (self.external_refs != 0) return;
        if (self.refs == 0 and execution_depth == 0) return self.destroy();
        scheduleCollection();
    }

    fn destroy(self: *Core) void {
        if (self.destroying) return;
        self.destroying = true;
        // Collect only after this Core is unregistered and freed.
        Funcref.hold();
        defer Funcref.unhold();
        const gpa = self.gpa;
        const raw = &self.module.raw;

        // Owned globals and tables first: their deinits release handles from
        // other Cores. Handles owned by this Core are skipped by the owner
        // check, so they never self-retain.
        const gstart: usize = @intCast(importCount(raw, .global));
        for (0..raw.globals.len) |i| {
            const global = self.globals[gstart + i];
            global.deinit();
            gpa.destroy(global);
        }
        if (raw.memories.len > 0) {
            if (self.memory_ptr) |linear| {
                linear.deinit();
                gpa.destroy(linear);
            }
            self.memory_ptr = null;
        }
        const tstart: usize = @intCast(importCount(raw, .table));
        for (0..raw.tables.len) |i| {
            const table = self.tables[tstart + i];
            table.deinit();
            gpa.destroy(table);
        }
        for (self.retained_imports.items) |target| target.releaseRef();
        self.retained_imports.deinit(gpa);
        gpa.free(self.funcs);
        gpa.free(self.tables);
        gpa.free(self.globals);
        gpa.free(self.funcrefs);
        gpa.free(self.data_dropped);
        gpa.free(self.elem_dropped);
        self.module.deinit();
        unregisterCore(self);
        gpa.destroy(self);
    }

    /// Resolves a function index through any `.foreign` imports to the
    /// ultimate host binding or wasm function. Chains are acyclic by
    /// construction; the iteration cap keeps a corrupt chain from looping.
    pub fn resolveFunc(start_core: *Core, start_index: u32) ?Resolved {
        const max_chain: usize = 1024;
        var core = start_core;
        var index = start_index;
        var steps: usize = 0;
        while (steps < max_chain) : (steps += 1) {
            if (index >= core.funcs.len) return null;
            if (index >= core.module.validated.func_types.len) return null;
            const ftype = core.module.validated.func_types[index];
            switch (core.funcs[index]) {
                .host => |binding| return .{ .host = .{
                    .core = core,
                    .func_index = index,
                    .binding = binding,
                    .func_type = ftype,
                } },
                .wasm => |validated_index| {
                    if (validated_index >= core.module.validated.funcs.len) return null;
                    return .{ .wasm = .{
                        .core = core,
                        .func_index = index,
                        .validated_index = validated_index,
                        .func_type = ftype,
                    } };
                },
                .foreign => |foreign| {
                    core = foreign.core;
                    index = foreign.func_index;
                },
            }
        }
        return null;
    }

    /// The Core that owns the function behind `ref`.
    pub fn of(ref: FuncRef) *Core {
        return @ptrCast(@alignCast(ref.instance));
    }

    /// Reference to function `index`, or null when out of range. An imported
    /// wasm function yields its provider's reference, so one function has one
    /// identity in every instance.
    pub fn funcRef(self: *Core, index: u32) ?FuncRef {
        if (index >= self.funcs.len) return null;
        return switch (self.funcs[index]) {
            .foreign => |foreign| &foreign.core.funcrefs[foreign.func_index],
            .host, .wasm => &self.funcrefs[index],
        };
    }

    /// Evaluates an element-segment initializer.
    pub fn elemRef(self: *Core, expr: ElemExpr) ?FuncRef {
        return switch (expr) {
            .null_ref => null,
            .func => |func_index| self.funcRef(func_index) orelse unreachable,
            .global_get => |index| Funcref.fromHandle(self.globals[index].getSlot()),
        };
    }
};

/// Active call frame. `inst` is the owning instance's stable core; `func` is
/// its function index, `vfn` is the validated body resolved when the frame was
/// pushed, `base` is the frame's slot 0 on the root stack, and `local_count`
/// covers params and declared locals.
pub const Frame = struct {
    inst: *Core,
    vfn: *const ValidatedFn,
    pc: u32,
    base: u32,
    local_count: u32,
    func: u32,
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
trap_info: TrapInfo,
exit_code: ?u32,
core: *Core,
funcrefs: []Funcref.Obj,
result_handles: [max_results]u64,
result_count: u8,
/// True while a call uses this instance's stacks.
running: bool,

/// Allocations owned by an in-progress `spawn`. On early errors
/// `cleanupSpawnFailure` frees them directly; once the Core is complete,
/// cleanup releases the spawn Instance's Core reference so tables/globals that
/// retained the Core keep it alive and destroy it on their last release.
const SpawnState = struct {
    gpa: Allocator,
    raw: *const RawModule,
    limits: Limits,
    funcs: ?[]FuncEntry = null,
    tables: ?[]*Table = null,
    globals: ?[]*Global = null,
    funcrefs: ?[]Funcref.Obj = null,
    core: ?*Core = null,
    data_dropped: ?[]bool = null,
    elem_dropped: ?[]bool = null,
    values: ?[]u64 = null,
    frames: ?[]Frame = null,
    globals_ready: bool = false,
    memory_owned: ?*Memory = null,
    tables_ready: bool = false,
    core_ready: bool = false,
};

fn cleanupSpawnFailure(state: *SpawnState, inst: *Instance) void {
    const gpa = state.gpa;
    const raw = state.raw;
    // Execution stacks belong to the root Instance, not the Core.
    if (state.frames) |buf| gpa.free(buf);
    if (state.values) |buf| gpa.free(buf);

    if (state.core_ready) {
        state.core.?.releaseExternal();
        return;
    }

    // Early failure: no handle escaped to an external table or global yet, so
    // free everything directly.
    if (state.elem_dropped) |buf| gpa.free(buf);
    if (state.data_dropped) |buf| gpa.free(buf);
    if (state.tables_ready) {
        const start: usize = @intCast(importCount(raw, .table));
        for (0..raw.tables.len) |i| {
            const table = inst.tables[start + i];
            table.deinit();
            gpa.destroy(table);
        }
    }
    if (state.memory_owned) |linear| {
        linear.deinit();
        gpa.destroy(linear);
    }
    if (state.globals_ready) {
        const start: usize = @intCast(importCount(raw, .global));
        for (0..raw.globals.len) |i| {
            const global = inst.globals[start + i];
            global.deinit();
            gpa.destroy(global);
        }
    }
    if (state.core) |core| {
        for (core.retained_imports.items) |target| target.releaseRef();
        core.retained_imports.deinit(core.gpa);
        core.module.deinit();
        gpa.destroy(core);
    }
    if (state.funcrefs) |buf| gpa.free(buf);
    if (state.globals) |buf| gpa.free(buf);
    if (state.tables) |buf| gpa.free(buf);
    if (state.funcs) |buf| gpa.free(buf);
}

pub fn spawn(gpa: Allocator, module: *const Module, options: SpawnOptions) SpawnError!Instance {
    const raw = &module.raw;
    const limits = options.limits;
    const diagnostics = options.diagnostics;

    // The collector cannot see this Core's edges until `registerCore`, and a
    // failed spawn releases them one by one.
    Funcref.hold();
    defer Funcref.unhold();

    var state: SpawnState = .{
        .gpa = gpa,
        .raw = raw,
        .limits = limits,
    };
    var inst: Instance = undefined;
    errdefer cleanupSpawnFailure(&state, &inst);

    const funcs = try gpa.alloc(FuncEntry, totalFuncs(raw));
    state.funcs = funcs;
    fillDefinedFuncs(funcs, raw);

    const tables = try gpa.alloc(*Table, totalItems(raw, .table, raw.tables.len));
    state.tables = tables;
    const globals = try gpa.alloc(*Global, totalItems(raw, .global, raw.globals.len));
    state.globals = globals;

    const funcrefs = try gpa.alloc(Funcref.Obj, funcs.len);
    state.funcrefs = funcrefs;

    const core = try gpa.create(Core);
    state.core = core;
    core.* = .init(module, gpa, limits, tables, globals, funcs, funcrefs);
    for (funcrefs, 0..) |*slot, i| {
        slot.* = .{
            .instance = @ptrCast(core),
            .func_index = @intCast(i),
            .ops = &core_ops,
        };
    }

    inst = .{
        .gpa = gpa,
        .module = &core.module,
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
        .trap_info = .zero,
        .exit_code = null,
        .core = core,
        .funcrefs = funcrefs,
        .result_handles = @splat(0),
        .result_count = 0,
        .running = false,
    };

    try inst.linkImports(raw, options);
    try inst.initDefinedGlobals(raw);
    state.globals_ready = true;
    try inst.initDefinedMemory(raw, limits, diagnostics);
    state.memory_owned = if (raw.memories.len > 0) inst.memory_ptr else null;
    try inst.initDefinedTables(raw, limits, diagnostics);
    state.tables_ready = true;

    const data_dropped = try gpa.alloc(bool, raw.data.len);
    @memset(data_dropped, false);
    inst.data_dropped = data_dropped;
    state.data_dropped = data_dropped;

    const elem_dropped = try gpa.alloc(bool, raw.elements.len);
    @memset(elem_dropped, false);
    inst.elem_dropped = elem_dropped;
    state.elem_dropped = elem_dropped;

    // Resource fields are fixed from here on; publish them to the stable core
    // before segments and the start function can hand out funcrefs.
    core.memory_ptr = inst.memory_ptr;
    core.data_dropped = data_dropped;
    core.elem_dropped = elem_dropped;
    state.core_ready = true;
    registerCore(core);

    try inst.initSegments(raw, diagnostics);

    const values_buf = try gpa.alloc(u64, limits.max_values);
    @memset(values_buf, 0);
    inst.values = values_buf;
    state.values = values_buf;

    const frame_buf = try gpa.alloc(Frame, limits.max_call_depth);
    inst.frames = frame_buf;
    state.frames = frame_buf;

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
            error.ReentrantCall,
            => unreachable,
            else => |spawn_trap| {
                const info = inst.trap_info;
                setDiagnostics(diagnostics, info.offset, info.function, @errorName(spawn_trap));
                if (diagnostics) |diag| diag.instance = info.instance;
                return spawn_trap;
            },
        };
    }
    return inst;
}

pub fn deinit(self: *Instance) void {
    assert(!self.running);
    const gpa = self.gpa;
    Funcref.hold();
    defer Funcref.unhold();
    self.releaseResults();
    gpa.free(self.values);
    gpa.free(self.frames);
    self.core.releaseExternal();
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
    if (self.running) return error.ReentrantCall;
    self.trap_info = .zero;
    const entry = self.findExport(name) orelse return error.UnknownExport;
    if (entry.kind != .func) return error.ExportNotFunction;
    return self.callFunc(entry.index, args);
}

pub fn callFunc(self: *Instance, func_index: u32, args: []const Value) CallError!Results {
    const ref = self.funcRef(func_index) orelse return error.UnknownExport;
    return self.callRef(ref, args);
}

/// Calls `ref` on this instance's stacks. The function may belong to another
/// instance; it runs with its owner's memory, globals, limits, and fuel.
/// Funcrefs in the returned `Results` stay valid until the next call on this
/// instance or its `deinit`, and that call may consume them.
pub fn callRef(self: *Instance, ref: FuncRef, args: []const Value) CallError!Results {
    // The running call owns the stacks and the outcome fields, so check first.
    if (self.running) return error.ReentrantCall;
    self.trap_info = .zero;
    self.exit_code = null;

    const resolved = Core.of(ref).resolveFunc(ref.func_index) orelse
        return error.UnknownExport;
    const ftype = switch (resolved) {
        inline else => |target| target.func_type,
    };
    if (args.len != ftype.params.len) return error.ArgumentCountMismatch;
    for (args, ftype.params) |arg, param_type| {
        if (arg.valtype() != param_type) return error.ArgumentTypeMismatch;
    }
    if (ftype.results.len > max_results) return error.TooManyResults;
    assert(self.sp == 0);
    assert(self.fp == 0);
    if (args.len > self.values.len or ftype.results.len > self.values.len) {
        self.trap_info = trapInfoForResolved(resolved);
        return error.OperandStackExhausted;
    }

    self.running = true;
    defer self.running = false;
    enterExecution();
    defer leaveExecution();
    // Cores released here stay allocated until the call ends, so `ref` and
    // `args` may come from the previous Results.
    self.releaseResults();
    for (args, 0..) |arg, i| self.values[i] = arg.encode();
    self.sp = @intCast(args.len);

    const results = self.callEntry(resolved, ftype) catch |err| {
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

/// Reference to the exported function `name`. Pass it as a funcref value, link
/// it with `Import.wasm_func`, or call it with `callRef`.
pub fn exportFunc(self: *Instance, name: []const u8) ?FuncRef {
    return self.funcRef(self.funcIndex(name) orelse return null);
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

/// Process-wide identity for attributing traps to this instance's module.
/// IDs are never reused.
pub fn id(self: *const Instance) u64 {
    return self.core.id;
}

pub fn fuel(self: *const Instance) u64 {
    return self.core.fuel_remaining;
}

/// Reference to function `index` in this instance's function index space, or
/// null when out of range.
pub fn funcRef(self: *const Instance, index: u32) ?FuncRef {
    return self.core.funcRef(index);
}

/// Performs a `call` instruction: the callee's arguments are the top slots
/// already on the stack. Used by the interpreter.
pub fn enterCall(self: *Instance, func_index: u32) Trap!void {
    return self.enterCallIn(self.core, func_index);
}

/// `call` for a target in `owner`'s function index space, executing on this
/// instance's stack. Foreign imports resolve to their ultimate owner before
/// dispatching.
pub fn enterCallIn(self: *Instance, owner: *Core, func_index: u32) Trap!void {
    const resolved = owner.resolveFunc(func_index) orelse return error.UndefinedElement;
    return self.enterCallResolved(resolved);
}

/// Dispatches an already-resolved function: host bindings run immediately,
/// wasm functions push a frame owned by the target instance's core.
pub fn enterCallResolved(self: *Instance, resolved: Resolved) Trap!void {
    switch (resolved) {
        .host => |h| {
            const param_count: u32 = @intCast(h.func_type.params.len);
            return self.invokeHostIn(h.core, h.binding, h.func_type, self.sp - param_count);
        },
        .wasm => |w| return self.pushResolvedWasmFrame(w),
    }
}

/// Pushes a frame for `func_index`. Arguments are the top `param_count` slots
/// already on the stack; declared locals are zero-filled.
pub fn pushWasmFrame(self: *Instance, func_index: u32) Trap!void {
    return self.pushWasmFrameIn(self.core, func_index);
}

/// Pushes a frame for `func_index` in `owner`'s index space onto this
/// instance's shared stack.
pub fn pushWasmFrameIn(self: *Instance, owner: *Core, func_index: u32) Trap!void {
    const resolved = owner.resolveFunc(func_index) orelse return error.UndefinedElement;
    return switch (resolved) {
        .wasm => |w| self.pushResolvedWasmFrame(w),
        .host => unreachable,
    };
}

fn pushResolvedWasmFrame(self: *Instance, resolved: WasmResolved) Trap!void {
    const owner = resolved.core;
    const validated = &owner.module.validated;
    const vfn = &validated.funcs[resolved.validated_index];
    const param_count: u32 = @intCast(resolved.func_type.params.len);
    const base = self.sp - param_count;
    const depth: usize = self.fp;
    if (depth >= self.frames.len) return error.CallDepthExhausted;
    if (depth >= owner.limits.max_call_depth) return error.CallDepthExhausted;
    const top: u64 = @as(u64, base) + vfn.local_count + vfn.max_stack;
    const capacity: u64 = self.values.len;
    if (top > capacity) return error.OperandStackExhausted;
    if (top > owner.limits.max_values) return error.OperandStackExhausted;

    const local_end = base + vfn.local_count;
    if (local_end > self.sp) @memset(self.values[self.sp..local_end], 0);
    self.sp = local_end;
    self.frames[depth] = .{
        .inst = owner,
        .vfn = vfn,
        .func = resolved.func_index,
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
    return self.invokeHostIn(self.core, entry, ftype, base);
}

/// Host call for a binding in `owner`, using `owner`'s memory and this
/// instance's stack and exit slot.
pub fn invokeHostIn(
    self: *Instance,
    owner: *Core,
    entry: HostBinding,
    ftype: FuncType,
    base: u32,
) Trap!void {
    const arg_values = self.decodeArgs(ftype, base);
    var view: Call = .init(
        &ftype,
        arg_values[0..ftype.params.len],
        owner.memory_ptr,
        entry.context,
        &self.exit_code,
    );
    try entry.function(&view);
    if (self.exit_code != null) {
        self.abort();
        return;
    }
    if (!view.complete()) return error.HostTrap;
    const result_values = view.results();
    for (result_values, 0..) |value, i| {
        self.values[@as(usize, base) + i] = value.encode();
    }
    self.sp = base + @as(u32, @intCast(result_values.len));
}

fn callEntry(self: *Instance, resolved: Resolved, ftype: FuncType) CallError!Results {
    switch (resolved) {
        .host => |h| {
            self.invokeTopLevelHost(h) catch |err| {
                self.trap_info = trapInfoForResolved(resolved);
                return err;
            };
            if (self.exit_code != null) return error.Exit;
        },
        .wasm => |w| {
            self.pushResolvedWasmFrame(w) catch |err| {
                self.trap_info = trapInfoForResolved(resolved);
                return err;
            };
            try Interpreter.run(self);
            if (self.exit_code != null) return error.Exit;
        },
    }
    return self.collectResults(ftype.results);
}

fn trapInfoForResolved(resolved: Resolved) TrapInfo {
    return switch (resolved) {
        .host => |h| .{
            .instance = h.core.id,
            .function = h.func_index,
            .offset = h.binding.offset,
        },
        .wasm => |w| .{
            .instance = w.core.id,
            .function = w.func_index,
            .offset = w.core.module.validated.funcs[w.validated_index].body_offset,
        },
    };
}

fn invokeTopLevelHost(self: *Instance, resolved: HostResolved) Trap!void {
    const ftype = resolved.func_type;
    const owner = resolved.core;
    const arg_values = self.decodeArgs(ftype, 0);
    var view: Call = .init(
        &ftype,
        arg_values[0..ftype.params.len],
        owner.memory_ptr,
        resolved.binding.context,
        &self.exit_code,
    );
    try resolved.binding.function(&view);
    if (self.exit_code != null) return;
    if (!view.complete()) return error.HostTrap;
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

fn collectResults(self: *Instance, result_types: []const Valtype) Results {
    var results: Results = .{ .len = @intCast(result_types.len), .buf = undefined };
    for (result_types, 0..) |valtype, i| {
        if (valtype == .funcref) {
            self.result_handles[i] = self.values[i];
            Funcref.retain(self.values[i], true);
        }
        results.buf[i] = valtype.decode(self.values[i]);
    }
    self.result_count = @intCast(result_types.len);
    return results;
}

fn releaseResults(self: *Instance) void {
    const handles = self.result_handles[0..self.result_count];
    for (handles) |handle| Funcref.release(handle, true);
    @memset(handles, 0);
    self.result_count = 0;
}

fn abort(self: *Instance) void {
    self.fp = 0;
    self.sp = 0;
}

fn retainImportCore(self: *Instance, target: *Core) SpawnError!void {
    if (target == self.core) return;
    try self.core.retained_imports.append(self.gpa, target);
    target.retainRef();
}

fn retainImportOwner(self: *Instance, owner: ?*anyopaque) SpawnError!void {
    const raw_owner = owner orelse return;
    const target: *Core = @ptrCast(@alignCast(raw_owner));
    return self.retainImportCore(target);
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
                if (binding.wasm_func) |ref| {
                    const target = Core.of(ref);
                    const declared = raw.types[type_index];
                    const actual = target.module.validated.func_types[ref.func_index];
                    if (!actual.eql(declared)) {
                        return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                    }
                    try self.retainImportCore(target);
                    self.funcs[func_i] = .{ .foreign = .{
                        .core = target,
                        .func_index = ref.func_index,
                    } };
                    func_i += 1;
                } else {
                    const function = binding.func orelse
                        return linkFail(entry, diagnostics, error.ImportKindMismatch);
                    const ftype = raw.types[type_index];
                    if (ftype.params.len > max_results or ftype.results.len > max_results) {
                        return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                    }
                    if (binding.func_type) |expected| {
                        if (!expected.eql(ftype)) {
                            return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                        }
                    }
                    self.funcs[func_i] = .{ .host = .{
                        .function = function,
                        .context = binding.context,
                        .type_index = type_index,
                        .offset = entry.offset,
                    } };
                    func_i += 1;
                }
            },
            .global => |declared| {
                const global = binding.global orelse
                    return linkFail(entry, diagnostics, error.ImportKindMismatch);
                const mutable = global.mutability == .mutable;
                if (global.valtype != declared.valtype or mutable != declared.mutable) {
                    return linkFail(entry, diagnostics, error.ImportTypeMismatch);
                }
                try self.retainImportOwner(global.owner);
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
                try self.retainImportOwner(table.owner);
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
                try self.retainImportOwner(provided.owner);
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
        // Store the raw slot with this Core as owner so funcrefs from
        // `ref.func` and imported funcref globals keep their owner alive.
        global.* = Global.initSlot(
            def.type.valtype,
            mutabilityOf(def.type),
            @ptrCast(self.core),
            slot,
        );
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
    owned.declared_max = declared.max;
    owned.owner = @ptrCast(self.core);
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
        table.declared_max = table_type.limits.max;
        table.owner = @ptrCast(self.core);
        self.tables[start + i] = table;
        built += 1;
    }
}

/// Applies segments in order and drops each one as it is applied, so a trap
/// leaves the trapping segment and every later one undropped.
fn initSegments(
    self: *Instance,
    raw: *const RawModule,
    diagnostics: ?*Diagnostics,
) SpawnError!void {
    const validated = &self.module.validated;
    for (raw.elements, 0..) |segment, i| {
        const offset_ops = validated.elem_offsets[i] orelse {
            if (segment.mode == .declarative) self.elem_dropped[i] = true;
            continue;
        };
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
            try table.set(start + @as(u32, @intCast(j)), self.core.elemRef(expr));
        }
        self.elem_dropped[i] = true;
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
        self.data_dropped[i] = true;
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
                stack[height] = self.globals[index].getSlot();
                height += 1;
            },
            .ref_null => {
                stack[height] = 0;
                height += 1;
            },
            .ref_func => |index| {
                stack[height] = Funcref.toHandle(self.funcRef(index) orelse unreachable);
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
        const actual_max = table.declared_max orelse return false;
        if (actual_max > max) return false;
    }
    return true;
}

fn memorySatisfies(declared: MemoryType, provided: *const Memory) bool {
    if (provided.sizePages() < declared.limits.min) return false;
    if (declared.limits.max) |max| {
        const actual_max = provided.declared_max orelse return false;
        if (actual_max > max) return false;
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
    diag.* = .{
        .instance = null,
        .offset = offset,
        .function = function,
        .detail = detail,
    };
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
    for (self.globals[start .. start + count]) |global| {
        global.deinit();
        self.gpa.destroy(global);
    }
}

fn destroyOwnedTables(self: *Instance, start: usize, count: usize) void {
    for (self.tables[start .. start + count]) |table| {
        table.deinit();
        self.gpa.destroy(table);
    }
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
    if (comptime T == FuncRef) return .{ .funcref = arg };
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
            .unsigned => @compileError("unsupported call argument type " ++ @typeName(T)),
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
    raw: RawModule,
    funcs: []const ValidatedFn,
    globals: []const Validated.ValidatedGlobal,
    elem_offsets: []const ?[]const ConstOp,
    data_offsets: []const ?[]const ConstOp,
    elem_inits: []const []const ElemExpr,
    func_types: []const FuncType,
    global_types: []const GlobalType,
    table_types: []const TableType,
    memory_types: []const MemoryType,
    elem_types: []const Valtype,

    pub const empty: TestHarness = .{
        .raw = emptyRaw(),
        .funcs = &.{},
        .globals = &.{},
        .elem_offsets = &.{},
        .data_offsets = &.{},
        .elem_inits = &.{},
        .func_types = &.{},
        .global_types = &.{},
        .table_types = &.{},
        .memory_types = &.{},
        .elem_types = &.{},
    };

    pub fn module(self: TestHarness) Module {
        const raw = self.raw;
        return .{
            .shared = null,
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
        .section_offsets = .empty,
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
    var harness: TestHarness = .empty;
    harness.raw = .{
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
        .section_offsets = .empty,
    };
    harness.funcs = &.{testFn(&code, 0, 1)};
    harness.func_types = &.{i32_type};
    var module = harness.module();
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
    var harness: TestHarness = .empty;
    harness.raw = .{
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
        .section_offsets = .empty,
    };
    harness.funcs = &.{testFn(&code, 1, 1)};
    harness.func_types = &.{identity_i32};
    var module = harness.module();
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

    var limited: Instance = try .spawn(gpa, &module, .{ .limits = .{ .max_values = 0 } });
    defer limited.deinit();
    try testing.expectError(error.OperandStackExhausted, limited.call("id", .{1}));
    const info = limited.trap();
    try testing.expectEqual(limited.id(), info.instance);
    try testing.expectEqual(@as(u32, 0), info.function);
    try testing.expectEqual(module.validated.funcs[0].body_offset, info.offset);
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
        .section_offsets = .empty,
    };
    const func_types = [_]FuncType{ void_type, void_type };
    var harness: TestHarness = .empty;
    harness.raw = raw;
    harness.func_types = &func_types;
    var module = harness.module();

    var diag: Diagnostics = .empty;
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
        .section_offsets = .empty,
    };
    const func_types = [_]FuncType{wide_type};
    var harness: TestHarness = .empty;
    harness.raw = raw;
    harness.func_types = &func_types;
    var module = harness.module();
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
        .section_offsets = .empty,
    };
    const func_types = [_]FuncType{void_type};
    var harness: TestHarness = .empty;
    harness.raw = raw;
    harness.func_types = &func_types;
    var module = harness.module();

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

fn failHost(view: *Call) Trap!void {
    _ = view;
    return error.HostTrap;
}

var dummy_global: Global = .init(.i32, .constant, .{ .i32 = 0 });
var dummy_memory: Memory = undefined;

// ---- Test-only wasm binary builder and cross-instance tests ----

const TestWasm = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,

    fn init(gpa: Allocator) TestWasm {
        var w: TestWasm = .{ .gpa = gpa };
        w.raw("\x00asm\x01\x00\x00\x00");
        return w;
    }

    fn deinit(self: *TestWasm) void {
        self.list.deinit(self.gpa);
        self.* = undefined;
    }

    fn byte(self: *TestWasm, b: u8) void {
        self.list.append(self.gpa, b) catch @panic("out of memory");
    }

    fn raw(self: *TestWasm, bytes: []const u8) void {
        self.list.appendSlice(self.gpa, bytes) catch @panic("out of memory");
    }

    fn leb(self: *TestWasm, value: u32) void {
        var remaining = value;
        while (remaining >= 0x80) : (remaining >>= 7) {
            self.byte(@as(u8, @truncate(remaining)) | 0x80);
        }
        self.byte(@truncate(remaining));
    }

    fn name(self: *TestWasm, text: []const u8) void {
        self.leb(@intCast(text.len));
        self.raw(text);
    }

    fn section(self: *TestWasm, section_id: u8, payload: []const u8) void {
        self.byte(section_id);
        self.leb(@intCast(payload.len));
        self.raw(payload);
    }

    fn typeSection(self: *TestWasm, types: []const []const u8) void {
        var p: TestWasm = .{ .gpa = self.gpa };
        defer p.deinit();
        p.leb(@intCast(types.len));
        for (types) |t| p.raw(t);
        self.section(1, p.list.items);
    }

    fn funcSection(self: *TestWasm, type_indices: []const u32) void {
        var p: TestWasm = .{ .gpa = self.gpa };
        defer p.deinit();
        p.leb(@intCast(type_indices.len));
        for (type_indices) |index| p.leb(index);
        self.section(3, p.list.items);
    }

    fn exportSection(self: *TestWasm, exports: []const TestExport) void {
        var p: TestWasm = .{ .gpa = self.gpa };
        defer p.deinit();
        p.leb(@intCast(exports.len));
        for (exports) |entry| {
            p.name(entry.name);
            p.byte(entry.kind);
            p.leb(entry.index);
        }
        self.section(7, p.list.items);
    }

    fn codeSection(self: *TestWasm, bodies: []const []const u8) void {
        var p: TestWasm = .{ .gpa = self.gpa };
        defer p.deinit();
        p.leb(@intCast(bodies.len));
        for (bodies) |body| {
            p.leb(@intCast(body.len));
            p.raw(body);
        }
        self.section(10, p.list.items);
    }

    fn tableImport(self: *TestWasm, module: []const u8, field: []const u8) void {
        var p: TestWasm = .{ .gpa = self.gpa };
        defer p.deinit();
        p.leb(1);
        p.name(module);
        p.name(field);
        p.byte(0x01);
        p.byte(0x70);
        p.byte(0x00);
        p.leb(1);
        self.section(2, p.list.items);
    }

    fn globalImport(self: *TestWasm, module: []const u8, field: []const u8) void {
        var p: TestWasm = .{ .gpa = self.gpa };
        defer p.deinit();
        p.leb(1);
        p.name(module);
        p.name(field);
        p.byte(0x03);
        p.byte(0x70);
        p.byte(0x00);
        self.section(2, p.list.items);
    }
};

const TestExport = struct { name: []const u8, kind: u8, index: u32 };

/// B imports the shared table, initializes entry 0 with `f` (returns
/// global 0x61 + memory[0] = 0xc3), and exports `store`, which writes `g`
/// (returns 77) into entry 0 at run time.
fn buildSharedTableWriter(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x00\x00" });
    w.tableImport("env", "tab");
    w.funcSection(&.{ 0, 0, 1 });
    // memory 1, global i32 0x61
    const memory_sec = [_]u8{ 0x01, 0x00, 0x01 };
    w.section(5, &memory_sec);
    // i32.const 0x61 in signed LEB128 is 0xe1 0x00.
    const global_sec = [_]u8{ 0x01, 0x7f, 0x00, 0x41, 0xe1, 0x00, 0x0b };
    w.section(6, &global_sec);
    w.exportSection(&.{.{ .name = "store", .kind = 0, .index = 2 }});
    // active elem at 0 with func 0; declarative elem marks func 1 declared.
    const elem_sec = [_]u8{
        0x02, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x00,
        0x03, 0x00, 0x01, 0x01,
    };
    w.section(9, &elem_sec);
    const f_body = [_]u8{ 0, 0x23, 0, 0x41, 0, 0x2d, 0, 0, 0x6a, 0x0b };
    // i32.const 77 in signed LEB128 is 0xcd 0x00.
    const g_body = [_]u8{ 0, 0x41, 0xcd, 0x00, 0x0b };
    const store_body = [_]u8{ 0, 0x41, 0, 0xd2, 1, 0x26, 0, 0x0b };
    w.codeSection(&.{ &f_body, &g_body, &store_body });
    const data_sec = [_]u8{ 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 'b' };
    w.section(11, &data_sec);
}

fn buildTableCaller(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x01\x7f\x01\x7f" });
    w.tableImport("env", "tab");
    w.funcSection(&.{1});
    w.exportSection(&.{.{ .name = "call", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x20, 0, 0x11, 0, 0, 0x0b };
    w.codeSection(&.{&body});
}

test "shared imported table: cross-instance call_indirect resolves owner and memory" {
    const gpa = testing.allocator;
    var table: Table = try .init(gpa, 1, 1);
    defer table.deinit();

    var writer_wire: TestWasm = undefined;
    defer writer_wire.deinit();
    buildSharedTableWriter(gpa, &writer_wire) catch unreachable;
    // `wasmTypes` and friends append sections; rebuild using an ArrayList-style
    // flow is not needed because each `t.* = ...init` starts fresh.
    var module_b: Module = try .compile(gpa, writer_wire.list.items, .{});
    defer module_b.deinit();
    const b_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &b_imports });
    defer b.deinit();

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    buildTableCaller(gpa, &caller_wire) catch unreachable;
    var module_a: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_a.deinit();
    const a_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &a_imports });
    defer a.deinit();

    // B's active elem wrote a reference to B's function into the table.
    try testing.expect(b.funcRef(0) != null);
    try testing.expectEqual(b.funcRef(0), try table.get(0));

    // A calls through the shared table: must run B's function with B's
    // globals and memory, not A's function index space.
    try testing.expectEqual(@as(i32, 0xc3), (try a.call("call", .{0})).single().i32);

    // B's runtime store writes g (index 1) into the shared table; A's next
    // call_indirect must invoke B's g.
    _ = try b.call("store", .{});
    try testing.expectEqual(@as(i32, 77), (try a.call("call", .{0})).single().i32);
}

/// B exports an immutable funcref global initialized with `ref.func $f`, where
/// f returns 42.
fn buildFuncrefGlobalProvider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.funcSection(&.{0});
    const global_sec = [_]u8{ 0x01, 0x70, 0x00, 0xd2, 0x00, 0x0b };
    w.section(6, &global_sec);
    w.exportSection(&.{.{ .name = "g", .kind = 3, .index = 0 }});
    const elem_sec = [_]u8{ 0x01, 0x03, 0x00, 0x01, 0x00 };
    w.section(9, &elem_sec);
    const body = [_]u8{ 0, 0x41, 42, 0x0b };
    w.codeSection(&.{&body});
}

/// A imports the funcref global, stores it in its own table, and calls it.
fn buildFuncrefGlobalConsumer(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.globalImport("env", "g");
    w.funcSection(&.{0});
    const table_sec = [_]u8{ 0x01, 0x70, 0x00, 0x01 };
    w.section(4, &table_sec);
    w.exportSection(&.{.{ .name = "call", .kind = 0, .index = 0 }});
    const body = [_]u8{
        0, 0x41, 0, 0x23, 0, 0x26, 0, 0x41, 0, 0x11, 0, 0, 0x0b,
    };
    w.codeSection(&.{&body});
}

test "shared imported funcref global carries owning instance identity" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    buildFuncrefGlobalProvider(gpa, &provider_wire) catch unreachable;
    var module_b: Module = try .compile(gpa, provider_wire.list.items, .{});
    defer module_b.deinit();
    var b: Instance = try .spawn(gpa, &module_b, .{});
    defer b.deinit();

    const global = b.exportGlobal("g").?;
    try testing.expect(b.funcRef(0) != null);
    try testing.expectEqual(b.funcRef(0), global.getValue().funcref);

    var consumer_wire: TestWasm = undefined;
    defer consumer_wire.deinit();
    buildFuncrefGlobalConsumer(gpa, &consumer_wire) catch unreachable;
    var module_a: Module = try .compile(gpa, consumer_wire.list.items, .{});
    defer module_a.deinit();
    const a_imports = [_]Import{.{ .module = "env", .name = "g", .global = global }};
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &a_imports });
    defer a.deinit();

    try testing.expectEqual(@as(i32, 42), (try a.call("call", .{})).single().i32);
}

/// B imports a table and exports `invoke(i32) -> i32`, adding its own global
/// (1) to an indirect call through the shared table.
fn buildCallbackTarget(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x01\x7f\x01\x7f" });
    w.tableImport("env", "tab");
    w.funcSection(&.{1});
    const global_sec = [_]u8{ 0x01, 0x7f, 0x00, 0x41, 0x01, 0x0b };
    w.section(6, &global_sec);
    w.exportSection(&.{.{ .name = "invoke", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x23, 0, 0x20, 0, 0x11, 0, 0, 0x6a, 0x0b };
    w.codeSection(&.{&body});
}

/// A imports B's `invoke` as a wasm function binding and the shared table,
/// puts its own `g` in the table, and calls B; B calls back into A via the
/// table.
fn buildCallbackCaller(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x01\x7f\x01\x7f" });
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(2);
    imports.name("B");
    imports.name("invoke");
    imports.byte(0x00);
    imports.leb(1);
    imports.name("env");
    imports.name("tab");
    imports.byte(0x01);
    imports.byte(0x70);
    imports.byte(0x00);
    imports.leb(1);
    w.section(2, imports.list.items);
    w.funcSection(&.{ 0, 1 });
    w.exportSection(&.{.{ .name = "run", .kind = 0, .index = 2 }});
    const elem_sec = [_]u8{ 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x01 };
    w.section(9, &elem_sec);
    // i32.const 123 in signed LEB128 is 0xfb 0x00.
    const g_body = [_]u8{ 0, 0x41, 0xfb, 0x00, 0x0b };
    const run_body = [_]u8{ 0, 0x20, 0, 0x10, 0, 0x0b };
    w.codeSection(&.{ &g_body, &run_body });
}

test "imported wasm function pushes frames across instances without reentry" {
    const gpa = testing.allocator;
    var table: Table = try .init(gpa, 1, 1);
    defer table.deinit();

    var target_wire: TestWasm = undefined;
    defer target_wire.deinit();
    buildCallbackTarget(gpa, &target_wire) catch unreachable;
    var module_b: Module = try .compile(gpa, target_wire.list.items, .{});
    defer module_b.deinit();
    const b_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &b_imports });
    defer b.deinit();

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    buildCallbackCaller(gpa, &caller_wire) catch unreachable;
    var module_a: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_a.deinit();
    const a_imports = [_]Import{
        .{
            .module = "B",
            .name = "invoke",
            .wasm_func = b.funcRef(0),
        },
        .{ .module = "env", .name = "tab", .table = &table },
    };
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &a_imports });
    defer a.deinit();

    // A.run -> foreign B.invoke -> call_indirect through shared table ->
    // A.g (123), plus B's global 1.
    try testing.expectEqual(@as(i32, 124), (try a.call("run", .{0})).single().i32);
}

test "wasm_func import checks type" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    buildFuncrefGlobalProvider(gpa, &provider_wire) catch unreachable;
    var module_b: Module = try .compile(gpa, provider_wire.list.items, .{});
    defer module_b.deinit();
    var b: Instance = try .spawn(gpa, &module_b, .{});
    defer b.deinit();

    // Module importing one func of type (i32) -> i32 from "B" "f".
    var importer_wire: TestWasm = undefined;
    defer importer_wire.deinit();
    importer_wire = .init(gpa);
    importer_wire.typeSection(&.{"\x60\x01\x7f\x01\x7f"});
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("B");
    imports.name("f");
    imports.byte(0x00);
    imports.leb(0);
    importer_wire.section(2, imports.list.items);
    var module_a: Module = try .compile(gpa, importer_wire.list.items, .{});
    defer module_a.deinit();

    // Type mismatch: B's function 0 is () -> i32.
    const mismatch = [_]Import{.{
        .module = "B",
        .name = "f",
        .wasm_func = b.funcRef(0),
    }};
    try testing.expectError(
        error.ImportTypeMismatch,
        Instance.spawn(gpa, &module_a, .{ .imports = &mismatch }),
    );

    try testing.expectEqual(@as(?FuncRef, null), b.funcRef(9));
}

/// Failed module: writes `f` into an imported table, then traps during data
/// segment initialization (zero-page memory, data at offset 1).
fn buildFailedSpawnWriter(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.tableImport("env", "tab");
    w.funcSection(&.{0});
    const memory_sec = [_]u8{ 0x01, 0x00, 0x00 };
    w.section(5, &memory_sec);
    const elem_sec = [_]u8{ 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x00 };
    w.section(9, &elem_sec);
    const body = [_]u8{ 0, 0x41, 7, 0x0b };
    w.codeSection(&.{&body});
    const data_sec = [_]u8{ 0x01, 0x00, 0x41, 0x01, 0x0b, 0x01, 'd' };
    w.section(11, &data_sec);
}

/// Same failed shape, but the table is defined by the module itself, so no
/// handles escape and the failed spawn frees everything normally.
fn buildFailedSpawnOwnTable(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.funcSection(&.{0});
    const table_sec = [_]u8{ 0x01, 0x70, 0x00, 0x01 };
    w.section(4, &table_sec);
    const memory_sec = [_]u8{ 0x01, 0x00, 0x00 };
    w.section(5, &memory_sec);
    const elem_sec = [_]u8{ 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x00 };
    w.section(9, &elem_sec);
    const body = [_]u8{ 0, 0x41, 7, 0x0b };
    w.codeSection(&.{&body});
    const data_sec = [_]u8{ 0x01, 0x00, 0x41, 0x01, 0x0b, 0x01, 'd' };
    w.section(11, &data_sec);
}

test "failed spawn retains instance on imported table and frees on table deinit" {
    const gpa = testing.allocator;
    var table: Table = try .init(gpa, 1, 1);
    defer table.deinit();

    var writer_wire: TestWasm = undefined;
    defer writer_wire.deinit();
    try buildFailedSpawnWriter(gpa, &writer_wire);
    var module_b: Module = try .compile(gpa, writer_wire.list.items, .{});
    defer module_b.deinit();
    const b_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    try testing.expectError(
        error.MemoryOutOfBounds,
        Instance.spawn(gpa, &module_b, .{ .imports = &b_imports }),
    );

    // The table still holds the failed instance's function and it runs with
    // that instance's retained compiled backing after the original Module is gone.
    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildTableCaller(gpa, &caller_wire);
    var module_a: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_a.deinit();
    const a_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &a_imports });
    defer a.deinit();

    try testing.expectEqual(@as(i32, 7), (try a.call("call", .{0})).single().i32);
    // `table.deinit` runs last and destroys the retained writer Core.
}

test "failed spawn with only its own table frees normally" {
    const gpa = testing.allocator;
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildFailedSpawnOwnTable(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();
    try testing.expectError(
        error.MemoryOutOfBounds,
        Instance.spawn(gpa, &module, .{}),
    );
}

/// Module that imports a mutable funcref global and exports `set`, which
/// stores `ref.func $f` into it.
fn buildGlobalSetter(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x00\x00" });
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("g");
    imports.byte(0x03);
    imports.byte(0x70);
    imports.byte(0x01);
    w.section(2, imports.list.items);
    w.funcSection(&.{ 0, 1 });
    w.exportSection(&.{.{ .name = "set", .kind = 0, .index = 1 }});
    const elem_sec = [_]u8{ 0x01, 0x03, 0x00, 0x01, 0x00 };
    w.section(9, &elem_sec);
    const f_body = [_]u8{ 0, 0x41, 42, 0x0b };
    const set_body = [_]u8{ 0, 0xd2, 0x00, 0x24, 0x00, 0x0b };
    w.codeSection(&.{ &f_body, &set_body });
}

/// Module whose start function stores `ref.func $f` into an imported mutable
/// funcref global and then traps with `unreachable`.
fn buildFailedStartGlobalSetter(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x00\x00" });
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("g");
    imports.byte(0x03);
    imports.byte(0x70);
    imports.byte(0x01);
    w.section(2, imports.list.items);
    w.funcSection(&.{ 0, 1 });
    const start_sec = [_]u8{0x01};
    w.section(8, &start_sec);
    const elem_sec = [_]u8{ 0x01, 0x03, 0x00, 0x01, 0x00 };
    w.section(9, &elem_sec);
    const f_body = [_]u8{ 0, 0x41, 42, 0x0b };
    const start_body = [_]u8{ 0, 0xd2, 0x00, 0x24, 0x00, 0x00, 0x0b };
    w.codeSection(&.{ &f_body, &start_body });
}

/// Module exporting `f` of type () -> () with 40 i32 locals.
fn buildLocalsFunc(gpa: Allocator, w: *TestWasm, start: bool) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x00"});
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "f", .kind = 0, .index = 0 }});
    if (start) w.section(8, &.{0});
    const body = [_]u8{ 0x01, 40, 0x7f, 0x0b };
    w.codeSection(&.{&body});
}

/// Module exporting `spin`, an infinite `loop { br 0 }`.
fn buildSpinFunc(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x00"});
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "spin", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x03, 0x40, 0x0c, 0x00, 0x0b, 0x0b };
    w.codeSection(&.{&body});
}

/// Module importing a void function from `module`/`field` and exporting
/// `run` that calls it.
fn buildVoidImportCaller(
    gpa: Allocator,
    w: *TestWasm,
    module: []const u8,
    field: []const u8,
) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x00"});
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name(module);
    imports.name(field);
    imports.byte(0x00);
    imports.leb(0);
    w.section(2, imports.list.items);
    w.funcSection(&.{0});
    w.exportSection(&.{
        .{ .name = field, .kind = 0, .index = 0 },
        .{ .name = "run", .kind = 0, .index = 1 },
    });
    const body = [_]u8{ 0, 0x10, 0, 0x0b };
    w.codeSection(&.{&body});
}

/// Module importing a memory and exporting `grow(i32) -> i32`.
fn buildMemoryGrowConsumer(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x01\x7f\x01\x7f"});
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("mem");
    imports.byte(0x02);
    imports.byte(0x00);
    imports.leb(1);
    w.section(2, imports.list.items);
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "grow", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x20, 0, 0x40, 0, 0x0b };
    w.codeSection(&.{&body});
}

/// Module importing a table and exporting `grow(i32) -> i32`.
fn buildTableGrowConsumer(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x01\x7f\x01\x7f"});
    w.tableImport("env", "tab");
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "grow", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0xd0, 0x70, 0x20, 0x00, 0xfc, 0x0f, 0x00, 0x0b };
    w.codeSection(&.{&body});
}

/// Module importing an i32-returning host function `bad` and exporting `run`.
fn buildHostResultCaller(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("bad");
    imports.byte(0x00);
    imports.leb(0);
    w.section(2, imports.list.items);
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "run", .kind = 0, .index = 1 }});
    const body = [_]u8{ 0, 0x10, 0, 0x0b };
    w.codeSection(&.{&body});
}

test "imported global retains writer core after instance deinit" {
    const gpa = testing.allocator;
    var global: Global = .init(.funcref, .mutable, .{ .funcref = null });

    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildGlobalSetter(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    const imports = [_]Import{.{ .module = "env", .name = "g", .global = &global }};
    var inst: Instance = try .spawn(gpa, &module, .{ .imports = &imports });
    _ = try inst.call("set", .{});
    const stored = inst.funcRef(0).?;
    inst.deinit();
    // The original Module is freed; the Core retains the compiled backing.
    module.deinit();

    try testing.expectEqual(@as(?FuncRef, stored), global.getValue().funcref);
    global.deinit();
}

test "failed spawn retains writer core via imported global" {
    const gpa = testing.allocator;
    var global: Global = .init(.funcref, .mutable, .{ .funcref = null });

    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildFailedStartGlobalSetter(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    const imports = [_]Import{.{ .module = "env", .name = "g", .global = &global }};
    try testing.expectError(
        error.Unreachable,
        Instance.spawn(gpa, &module, .{ .imports = &imports }),
    );
    module.deinit();

    try testing.expectEqual(@as(u32, 0), global.getValue().funcref.?.func_index);
    global.deinit();
}

test "shared table keeps writer core alive after instance deinit" {
    const gpa = testing.allocator;
    var table: Table = try .init(gpa, 1, 1);
    defer table.deinit();

    var writer_wire: TestWasm = undefined;
    defer writer_wire.deinit();
    try buildSharedTableWriter(gpa, &writer_wire);
    var module_b: Module = try .compile(gpa, writer_wire.list.items, .{});
    const b_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &b_imports });
    b.deinit();
    module_b.deinit();

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildTableCaller(gpa, &caller_wire);
    var module_a: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_a.deinit();
    const a_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &a_imports });
    defer a.deinit();

    try testing.expectEqual(@as(i32, 0xc3), (try a.call("call", .{0})).single().i32);
}

test "cross-instance call enforces callee max_values" {
    const gpa = testing.allocator;
    var locals_wire: TestWasm = undefined;
    defer locals_wire.deinit();
    try buildLocalsFunc(gpa, &locals_wire, false);
    var module_b: Module = try .compile(gpa, locals_wire.list.items, .{});
    defer module_b.deinit();
    var b: Instance = try .spawn(gpa, &module_b, .{ .limits = .{ .max_values = 16 } });
    defer b.deinit();

    try testing.expectError(error.OperandStackExhausted, b.call("f", .{}));
    const direct = b.trap();
    try testing.expectEqual(b.id(), direct.instance);
    try testing.expectEqual(@as(u32, 0), direct.function);
    try testing.expectEqual(module_b.validated.funcs[0].body_offset, direct.offset);

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildVoidImportCaller(gpa, &caller_wire, "B", "f");
    var module_a: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_a.deinit();
    const imports = [_]Import{.{
        .module = "B",
        .name = "f",
        .wasm_func = b.funcRef(0),
    }};
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &imports });
    defer a.deinit();

    try testing.expectError(error.OperandStackExhausted, a.call("f", .{}));
    const entered = a.trap();
    try testing.expectEqual(b.id(), entered.instance);
    try testing.expectEqual(@as(u32, 0), entered.function);
    try testing.expectEqual(module_b.validated.funcs[0].body_offset, entered.offset);

    try testing.expectError(error.OperandStackExhausted, a.call("run", .{}));
    const nested = a.trap();
    try testing.expectEqual(a.id(), nested.instance);
    try testing.expectEqual(@as(u32, 1), nested.function);
    try testing.expectEqual(module_a.validated.funcs[0].code[0].offset, nested.offset);
}

test "start stack exhaustion identifies the function body" {
    const gpa = testing.allocator;
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildLocalsFunc(gpa, &wire, true);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();

    var diag: Diagnostics = .empty;
    try testing.expectError(error.OperandStackExhausted, Instance.spawn(gpa, &module, .{
        .limits = .{ .max_values = 16 },
        .diagnostics = &diag,
    }));
    try testing.expect(diag.instance != null);
    try testing.expect(diag.instance.? != 0);
    try testing.expectEqual(@as(?u32, 0), diag.function);
    try testing.expectEqual(module.validated.funcs[0].body_offset, diag.offset);
}

test "cross-instance call charges callee fuel" {
    const gpa = testing.allocator;
    var spin_wire: TestWasm = undefined;
    defer spin_wire.deinit();
    try buildSpinFunc(gpa, &spin_wire);
    var module_b: Module = try .compile(gpa, spin_wire.list.items, .{});
    defer module_b.deinit();
    var b: Instance = try .spawn(gpa, &module_b, .{ .limits = .{ .fuel = 5 } });
    defer b.deinit();

    try testing.expectError(error.FuelExhausted, b.call("spin", .{}));
    try testing.expectEqual(b.id(), b.trap().instance);

    var b2: Instance = try .spawn(gpa, &module_b, .{ .limits = .{ .fuel = 5 } });
    defer b2.deinit();
    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildVoidImportCaller(gpa, &caller_wire, "B", "spin");
    var module_a: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_a.deinit();
    const imports = [_]Import{.{
        .module = "B",
        .name = "spin",
        .wasm_func = b2.funcRef(0),
    }};
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &imports });
    defer a.deinit();

    const before = a.fuel();
    try testing.expectError(error.FuelExhausted, a.call("run", .{}));
    try testing.expectEqual(b2.id(), a.trap().instance);
    try testing.expectEqual(@as(u32, 0), a.trap().function);
    try testing.expectEqual(@as(u64, 0), b2.fuel());
    try testing.expect(a.fuel() < before);
}

test "imported memory and table growth respect importing limits" {
    const gpa = testing.allocator;
    var host_memory: Memory = try .init(gpa, 1, 100);
    defer host_memory.deinit();

    var mem_wire: TestWasm = undefined;
    defer mem_wire.deinit();
    try buildMemoryGrowConsumer(gpa, &mem_wire);
    var module_m: Module = try .compile(gpa, mem_wire.list.items, .{});
    defer module_m.deinit();
    const mem_imports = [_]Import{.{ .module = "env", .name = "mem", .memory = &host_memory }};
    var mi: Instance = try .spawn(gpa, &module_m, .{
        .imports = &mem_imports,
        .limits = .{ .max_pages = 1 },
    });
    defer mi.deinit();

    try testing.expectEqual(@as(i32, -1), (try mi.call("grow", .{1})).single().i32);
    try testing.expectEqual(@as(u32, 1), host_memory.sizePages());
    try testing.expectEqual(@as(i32, 1), host_memory.grow(1));
    try testing.expectEqual(@as(i32, 2), (try mi.call("grow", .{0})).single().i32);
    try testing.expectEqual(@as(i32, -1), (try mi.call("grow", .{1})).single().i32);
    try testing.expectEqual(@as(u32, 2), host_memory.sizePages());
    try testing.expectError(
        error.MemoryLimitExceeded,
        Instance.spawn(gpa, &module_m, .{
            .imports = &mem_imports,
            .limits = .{ .max_pages = 0 },
        }),
    );

    var table: Table = try .init(gpa, 1, 100);
    defer table.deinit();

    var tab_wire: TestWasm = undefined;
    defer tab_wire.deinit();
    try buildTableGrowConsumer(gpa, &tab_wire);
    var module_t: Module = try .compile(gpa, tab_wire.list.items, .{});
    defer module_t.deinit();
    const tab_imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var ti: Instance = try .spawn(gpa, &module_t, .{
        .imports = &tab_imports,
        .limits = .{ .max_table_elements = 1 },
    });
    defer ti.deinit();

    try testing.expectEqual(@as(i32, -1), (try ti.call("grow", .{1})).single().i32);
    try testing.expectEqual(@as(u32, 1), table.size());
    try testing.expectEqual(@as(i32, 1), table.grow(1));
    try testing.expectEqual(@as(i32, 2), (try ti.call("grow", .{0})).single().i32);
    try testing.expectEqual(@as(i32, -1), (try ti.call("grow", .{1})).single().i32);
    try testing.expectEqual(@as(u32, 2), table.size());
    try testing.expectError(
        error.TableLimitExceeded,
        Instance.spawn(gpa, &module_t, .{
            .imports = &tab_imports,
            .limits = .{ .max_table_elements = 0 },
        }),
    );
}

test "host that leaves results unwritten traps with HostTrap" {
    const gpa = testing.allocator;
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildHostResultCaller(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();
    const imports = [_]Import{.{ .module = "env", .name = "bad", .func = &noopHost }};
    var inst: Instance = try .spawn(gpa, &module, .{ .imports = &imports });
    defer inst.deinit();
    try testing.expectError(error.HostTrap, inst.call("run", .{}));
}

test "direct host traps and start diagnostics identify the import" {
    const gpa = testing.allocator;
    const void_type: FuncType = .{ .params = &.{}, .results = &.{} };
    const raw_types = [_]FuncType{void_type};
    const func_types = [_]FuncType{ void_type, void_type };
    const import_entries = [_]ImportEntry{
        .{ .module = "env", .name = "first", .desc = .{ .func = 0 }, .offset = 11 },
        .{ .module = "env", .name = "boom", .desc = .{ .func = 0 }, .offset = 22 },
    };
    const export_entries = [_]ExportEntry{.{
        .name = "boom",
        .kind = .func,
        .index = 1,
        .offset = 0,
    }};
    const bindings = [_]Import{
        .{ .module = "env", .name = "first", .func = &noopHost },
        .{ .module = "env", .name = "boom", .func = &failHost },
    };

    var raw = emptyRaw();
    raw.types = &raw_types;
    raw.imports = &import_entries;
    raw.exports = &export_entries;
    raw.import_func_count = 2;
    var harness: TestHarness = .empty;
    harness.raw = raw;
    harness.func_types = &func_types;
    var call_module = harness.module();
    defer call_module.deinit();
    var inst: Instance = try .spawn(gpa, &call_module, .{ .imports = &bindings });
    defer inst.deinit();

    try testing.expectError(error.HostTrap, inst.call("boom", .{}));
    const info = inst.trap();
    try testing.expectEqual(inst.id(), info.instance);
    try testing.expectEqual(@as(u32, 1), info.function);
    try testing.expectEqual(@as(u32, 22), info.offset);

    raw.start = 1;
    harness.raw = raw;
    var start_module = harness.module();
    defer start_module.deinit();
    var diag: Diagnostics = .empty;
    try testing.expectError(error.HostTrap, Instance.spawn(gpa, &start_module, .{
        .imports = &bindings,
        .diagnostics = &diag,
    }));
    try testing.expect(diag.instance != null);
    try testing.expect(diag.instance.? != 0);
    try testing.expectEqual(@as(?u32, 1), diag.function);
    try testing.expectEqual(@as(u32, 22), diag.offset);
}

/// Module exporting `r`, which recursively calls itself.
fn buildRecursiveFunc(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x00"});
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "r", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x10, 0, 0x0b };
    w.codeSection(&.{&body});
}

test "cross-instance call enforces callee max_call_depth" {
    const gpa = testing.allocator;
    var rec_wire: TestWasm = undefined;
    defer rec_wire.deinit();
    try buildRecursiveFunc(gpa, &rec_wire);
    var module_b: Module = try .compile(gpa, rec_wire.list.items, .{});
    defer module_b.deinit();
    var b: Instance = try .spawn(gpa, &module_b, .{ .limits = .{ .max_call_depth = 2 } });
    defer b.deinit();
    try testing.expectError(error.CallDepthExhausted, b.call("r", .{}));

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildVoidImportCaller(gpa, &caller_wire, "B", "r");
    var module_a: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_a.deinit();
    const imports = [_]Import{.{
        .module = "B",
        .name = "r",
        .wasm_func = b.funcRef(0),
    }};
    var a: Instance = try .spawn(gpa, &module_a, .{ .imports = &imports });
    defer a.deinit();
    try testing.expectError(error.CallDepthExhausted, a.call("run", .{}));
}

/// Provider module defining an exported table of one function returning 55.
fn buildTableProvider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.funcSection(&.{0});
    const table_sec = [_]u8{ 0x01, 0x70, 0x00, 0x01 };
    w.section(4, &table_sec);
    w.exportSection(&.{.{ .name = "tab", .kind = 1, .index = 0 }});
    const elem_sec = [_]u8{ 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x00 };
    w.section(9, &elem_sec);
    const body = [_]u8{ 0, 0x41, 55, 0x0b };
    w.codeSection(&.{&body});
}

/// Provider module defining an exported memory with byte 'Z' at offset 0.
fn buildMemoryProvider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    const memory_sec = [_]u8{ 0x01, 0x00, 0x01 };
    w.section(5, &memory_sec);
    w.exportSection(&.{.{ .name = "mem", .kind = 2, .index = 0 }});
    const data_sec = [_]u8{ 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 'Z' };
    w.section(11, &data_sec);
}

/// Consumer module importing a memory and exporting `load()` returning byte 0.
fn buildMemoryLoadConsumer(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("mem");
    imports.byte(0x02);
    imports.byte(0x00);
    imports.leb(1);
    w.section(2, imports.list.items);
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "load", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x41, 0, 0x2d, 0, 0, 0x0b };
    w.codeSection(&.{&body});
}

/// Provider module exporting `f()` returning 33.
fn buildI32Provider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "f", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x41, 33, 0x0b };
    w.codeSection(&.{&body});
}

/// Consumer module importing an i32-returning function and exporting `run`
/// that calls it directly.
fn buildI32ImportCaller(
    gpa: Allocator,
    w: *TestWasm,
    module: []const u8,
    field: []const u8,
) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name(module);
    imports.name(field);
    imports.byte(0x00);
    imports.leb(0);
    w.section(2, imports.list.items);
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "run", .kind = 0, .index = 1 }});
    const body = [_]u8{ 0, 0x10, 0, 0x0b };
    w.codeSection(&.{&body});
}

/// Consumer importing a two-i32-result host function and exporting `run`.
fn buildPairResultCaller(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x02\x7f\x7f"});
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("pair");
    imports.byte(0x00);
    imports.leb(0);
    w.section(2, imports.list.items);
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "run", .kind = 0, .index = 1 }});
    const body = [_]u8{ 0, 0x10, 0, 0x0b };
    w.codeSection(&.{&body});
}

fn hostSetFirst(view: *Call) Trap!void {
    view.setResult(0, .{ .i32 = 1 });
}

fn hostSetSecond(view: *Call) Trap!void {
    view.setResult(1, .{ .i32 = 2 });
}

fn hostSetBoth(view: *Call) Trap!void {
    view.setResult(1, .{ .i32 = 2 });
    view.setResult(0, .{ .i32 = 1 });
}

test "imported defined table survives provider instance deinit" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildTableProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    var a: Instance = try .spawn(gpa, &module_a, .{});
    const shared_table = a.exportTable("tab").?;

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildTableCaller(gpa, &caller_wire);
    var module_b: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_b.deinit();
    const imports = [_]Import{.{ .module = "env", .name = "tab", .table = shared_table }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &imports });
    defer b.deinit();

    a.deinit();
    module_a.deinit();
    try testing.expectEqual(@as(i32, 55), (try b.call("call", .{0})).single().i32);
}

test "imported defined global survives provider instance deinit" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildFuncrefGlobalProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    var a: Instance = try .spawn(gpa, &module_a, .{});
    const shared_global = a.exportGlobal("g").?;

    var consumer_wire: TestWasm = undefined;
    defer consumer_wire.deinit();
    try buildFuncrefGlobalConsumer(gpa, &consumer_wire);
    var module_b: Module = try .compile(gpa, consumer_wire.list.items, .{});
    defer module_b.deinit();
    const imports = [_]Import{.{ .module = "env", .name = "g", .global = shared_global }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &imports });
    defer b.deinit();

    a.deinit();
    module_a.deinit();
    try testing.expectEqual(@as(i32, 42), (try b.call("call", .{})).single().i32);
}

test "imported defined memory survives provider instance deinit" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildMemoryProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    var a: Instance = try .spawn(gpa, &module_a, .{});
    const shared_memory = a.exportMemory("mem").?;

    var consumer_wire: TestWasm = undefined;
    defer consumer_wire.deinit();
    try buildMemoryLoadConsumer(gpa, &consumer_wire);
    var module_b: Module = try .compile(gpa, consumer_wire.list.items, .{});
    defer module_b.deinit();
    const imports = [_]Import{.{ .module = "env", .name = "mem", .memory = shared_memory }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &imports });
    defer b.deinit();

    a.deinit();
    module_a.deinit();
    try testing.expectEqual(@as(i32, 'Z'), (try b.call("load", .{})).single().i32);
}

test "imported wasm function survives provider instance deinit" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildI32Provider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    var a: Instance = try .spawn(gpa, &module_a, .{});

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildI32ImportCaller(gpa, &caller_wire, "A", "f");
    var module_b: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_b.deinit();
    const imports = [_]Import{.{
        .module = "A",
        .name = "f",
        .wasm_func = a.funcRef(0),
    }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &imports });
    defer b.deinit();

    a.deinit();
    module_a.deinit();
    try testing.expectEqual(@as(i32, 33), (try b.call("run", .{})).single().i32);
}

test "host must write every result slot" {
    const gpa = testing.allocator;
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildPairResultCaller(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();

    const first = [_]Import{.{ .module = "env", .name = "pair", .func = &hostSetFirst }};
    var a: Instance = try .spawn(gpa, &module, .{ .imports = &first });
    defer a.deinit();
    try testing.expectError(error.HostTrap, a.call("run", .{}));

    const second = [_]Import{.{ .module = "env", .name = "pair", .func = &hostSetSecond }};
    var b: Instance = try .spawn(gpa, &module, .{ .imports = &second });
    defer b.deinit();
    try testing.expectError(error.HostTrap, b.call("run", .{}));

    const both = [_]Import{.{ .module = "env", .name = "pair", .func = &hostSetBoth }};
    var c: Instance = try .spawn(gpa, &module, .{ .imports = &both });
    defer c.deinit();
    const results = try c.call("run", .{});
    try testing.expectEqual(@as(usize, 2), results.slice().len);
    try testing.expectEqual(@as(i32, 1), results.get(0).i32);
    try testing.expectEqual(@as(i32, 2), results.get(1).i32);
}

fn armAllocationFailure(view: *Call) Trap!void {
    const failing = view.context(testing.FailingAllocator);
    failing.fail_index = failing.alloc_index;
}

/// The start function arms allocation failure, stores `f` in an imported
/// global, then traps. Failed-spawn cleanup therefore runs with the next
/// allocation disabled after a handle escaped.
fn buildFailedStartArmedGlobalSetter(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x00\x00" });
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(2);
    imports.name("env");
    imports.name("arm");
    imports.byte(0x00);
    imports.leb(1);
    imports.name("env");
    imports.name("g");
    imports.byte(0x03);
    imports.byte(0x70);
    imports.byte(0x01);
    w.section(2, imports.list.items);
    w.funcSection(&.{ 0, 1 });
    w.section(8, &.{2});
    const elem_sec = [_]u8{ 0x01, 0x03, 0x00, 0x01, 0x01 };
    w.section(9, &elem_sec);
    const f_body = [_]u8{ 0, 0x41, 42, 0x0b };
    const start_body = [_]u8{ 0, 0x10, 0, 0xd2, 1, 0x24, 0, 0x00, 0x0b };
    w.codeSection(&.{ &f_body, &start_body });
}

test "retained core teardown is allocation-free after instance deinit" {
    const gpa = testing.allocator;
    var global: Global = .init(.funcref, .mutable, .{ .funcref = null });
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildGlobalSetter(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    const imports = [_]Import{.{ .module = "env", .name = "g", .global = &global }};
    var inst: Instance = try .spawn(failing.allocator(), &module, .{ .imports = &imports });
    _ = try inst.call("set", .{});

    failing.fail_index = failing.alloc_index;
    const allocations = failing.allocations;
    inst.deinit();
    module.deinit();
    global.mutability = .constant;

    var consumer_wire: TestWasm = undefined;
    defer consumer_wire.deinit();
    try buildFuncrefGlobalConsumer(gpa, &consumer_wire);
    var consumer_module: Module = try .compile(gpa, consumer_wire.list.items, .{});
    defer consumer_module.deinit();
    var consumer: Instance = try .spawn(gpa, &consumer_module, .{ .imports = &imports });
    try testing.expectEqual(@as(i32, 42), (try consumer.call("call", .{})).single().i32);
    consumer.deinit();
    global.deinit();

    try testing.expectEqual(allocations, failing.allocations);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "failed spawn teardown is allocation-free with a retained import" {
    const gpa = testing.allocator;
    var global: Global = .init(.funcref, .mutable, .{ .funcref = null });
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildFailedStartArmedGlobalSetter(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    const imports = [_]Import{
        .{ .module = "env", .name = "arm", .func = &armAllocationFailure, .context = &failing },
        .{ .module = "env", .name = "g", .global = &global },
    };
    try testing.expectError(
        error.Unreachable,
        Instance.spawn(failing.allocator(), &module, .{ .imports = &imports }),
    );
    const allocations = failing.allocations;
    module.deinit();
    global.mutability = .constant;

    const consumer_imports = [_]Import{.{ .module = "env", .name = "g", .global = &global }};
    var consumer_wire: TestWasm = undefined;
    defer consumer_wire.deinit();
    try buildFuncrefGlobalConsumer(gpa, &consumer_wire);
    var consumer_module: Module = try .compile(gpa, consumer_wire.list.items, .{});
    defer consumer_module.deinit();
    var consumer: Instance = try .spawn(gpa, &consumer_module, .{ .imports = &consumer_imports });
    try testing.expectEqual(@as(i32, 42), (try consumer.call("call", .{})).single().i32);
    consumer.deinit();
    global.deinit();

    try testing.expectEqual(allocations, failing.allocations);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "unreachable core cycles collect without teardown allocations" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildTableProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    var a: Instance = try .spawn(failing.allocator(), &module_a, .{});

    var writer_wire: TestWasm = undefined;
    defer writer_wire.deinit();
    try buildSharedTableWriter(gpa, &writer_wire);
    var module_b: Module = try .compile(gpa, writer_wire.list.items, .{});
    const imports = [_]Import{.{
        .module = "env",
        .name = "tab",
        .table = a.exportTable("tab").?,
    }};
    var b: Instance = try .spawn(failing.allocator(), &module_b, .{ .imports = &imports });

    failing.fail_index = failing.alloc_index;
    const allocations = failing.allocations;
    module_a.deinit();
    module_b.deinit();
    a.deinit();
    b.deinit();

    try testing.expectEqual(@as(?*Core, null), live_cores);
    try testing.expectEqual(allocations, failing.allocations);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

/// Spawns the module `build` writes. The Core keeps the compiled backing.
fn spawnBuilt(comptime build: anytype, imports: []const Import) !Instance {
    const gpa = testing.allocator;
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try build(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();
    return Instance.spawn(gpa, &module, .{ .imports = imports });
}

fn tableBinding(table: *Table) [1]Import {
    return .{.{ .module = "env", .name = "tab", .table = table }};
}

/// Checks the number of registered Cores. A failure sweeps stranded Cores so
/// they do not outlive this test's allocator.
fn expectLiveCores(expected: usize) !void {
    var count: usize = 0;
    var core = live_cores;
    while (core) |current| : (core = current.gc_next) count += 1;
    errdefer collectUnreachable();
    try testing.expectEqual(expected, count);
}

/// Two instances that hold each other: B imports A's table and stores its own
/// function, which returns 0xc3, in it.
const CorePair = struct {
    a: Instance,
    b: Instance,

    fn init() !CorePair {
        var a = try spawnBuilt(buildTableProvider, &.{});
        errdefer a.deinit();
        const imports = tableBinding(a.exportTable("tab").?);
        const b = try spawnBuilt(buildSharedTableWriter, &imports);
        return .{ .a = a, .b = b };
    }

    fn deinit(self: *CorePair) void {
        self.a.deinit();
        self.b.deinit();
        self.* = undefined;
    }
};

test "collection keeps a core that only another core reaches" {
    var a = try spawnBuilt(buildTableProvider, &.{});
    const table = a.exportTable("tab").?;
    const imports = tableBinding(table);
    var c = try spawnBuilt(buildTableCaller, &imports);
    var b = try spawnBuilt(buildI32Provider, &.{});
    try table.set(0, b.funcRef(0));

    // C is the only root. It reaches B through A's table.
    a.deinit();
    b.deinit();
    try expectLiveCores(3);
    try testing.expectEqual(@as(i32, 33), (try c.call("call", .{0})).single().i32);
    c.deinit();
    try expectLiveCores(0);
}

test "a core cycle collects when a third instance imported its table" {
    var pair: CorePair = try .init();
    const imports = tableBinding(pair.a.exportTable("tab").?);
    var c = try spawnBuilt(buildTableCaller, &imports);
    pair.deinit();

    try testing.expectEqual(@as(i32, 0xc3), (try c.call("call", .{0})).single().i32);
    try expectLiveCores(3);
    c.deinit();
    try expectLiveCores(0);
}

test "a core cycle collects when a third instance held its function" {
    var pair: CorePair = try .init();
    var c = try spawnBuilt(buildDefinedTableCaller, &.{});
    try c.exportTable("tab").?.set(0, pair.b.funcRef(0));
    pair.deinit();

    try testing.expectEqual(@as(i32, 0xc3), (try c.call("call", .{})).single().i32);
    try expectLiveCores(3);
    c.deinit();
    try expectLiveCores(0);
}

test "clearing the last edge into a core cycle collects it at once" {
    const Clear = enum { set, fill, copy, guest };
    for (std.enums.values(Clear)) |clear| {
        var empty: Table = try .init(testing.allocator, 1, 1);
        defer empty.deinit();
        var c = try spawnBuilt(buildDefinedTableCaller, &.{});
        defer c.deinit();
        const table = c.exportTable("tab").?;
        const imports = tableBinding(table);
        var clearer = try spawnBuilt(buildClearingProvider, &imports);
        defer clearer.deinit();

        var pair: CorePair = try .init();
        try table.set(0, pair.b.funcRef(0));
        pair.deinit();
        try expectLiveCores(4);

        switch (clear) {
            .set => try table.set(0, null),
            .fill => try table.fill(0, null, 1),
            .copy => try table.copyFrom(&empty, 0, 0, 1),
            .guest => {
                const results = try clearer.call("f", .{});
                try testing.expectEqual(@as(i32, 33), results.single().i32);
            },
        }
        try expectLiveCores(2);
        try testing.expectError(error.UninitializedElement, c.call("call", .{}));
    }
}

test "results keep a cleared core cycle until the next call ends" {
    var c = try spawnBuilt(buildDefinedTableCaller, &.{});
    defer c.deinit();
    var pair: CorePair = try .init();
    try c.exportTable("tab").?.set(0, pair.b.funcRef(0));
    pair.deinit();

    const f = (try c.call("clear", .{})).single().funcref.?;
    try expectLiveCores(3);
    try testing.expectEqual(@as(i32, 0xc3), (try c.callRef(f, &.{})).single().i32);
    try expectLiveCores(1);
}

test "a failed spawn that joins a retained core collects with it" {
    var a = try spawnBuilt(buildTableProvider, &.{});
    const imports = tableBinding(a.exportTable("tab").?);
    var c = try spawnBuilt(buildTableCaller, &imports);
    a.deinit();
    try testing.expectError(
        error.MemoryOutOfBounds,
        spawnBuilt(buildFailedSpawnWriter, &imports),
    );
    try testing.expectEqual(@as(i32, 7), (try c.call("call", .{0})).single().i32);
    c.deinit();
    try expectLiveCores(0);
}

/// Module exporting a three-entry table.
fn buildWideTable(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    const table_sec = [_]u8{ 0x01, 0x70, 0x00, 0x03 };
    w.section(4, &table_sec);
    w.exportSection(&.{.{ .name = "tab", .kind = 1, .index = 0 }});
}

test "a bulk table write that strands a cycle midway collects once at the end" {
    const Write = enum { fill, copy };
    for (std.enums.values(Write)) |write| {
        var owner = try spawnBuilt(buildWideTable, &.{});
        defer owner.deinit();
        const table = owner.exportTable("tab").?;
        var pair: CorePair = try .init();
        var single = try spawnBuilt(buildI32Provider, &.{});
        const f = single.funcRef(0).?;
        try table.set(0, pair.b.funcRef(0));
        try table.set(1, f);
        try table.set(2, if (write == .fill) f else null);
        pair.deinit();
        single.deinit();
        try expectLiveCores(4);

        const before = test_collections;
        switch (write) {
            .fill => {
                try table.fill(0, null, 3);
                try testing.expectEqual(before + 1, test_collections);
                try expectLiveCores(1);
            },
            .copy => {
                // Overlapping: entry 0 drops the cycle and takes entry 1.
                try table.copy(0, 1, 2);
                try testing.expectEqual(before + 1, test_collections);
                try expectLiveCores(2);
                try testing.expectEqual(@as(?FuncRef, f), try table.get(0));
                try testing.expectEqual(@as(?FuncRef, null), try table.get(1));
                const results = try owner.callRef(f, &.{});
                try testing.expectEqual(@as(i32, 33), results.single().i32);
            },
        }
    }
}

test "releases that cannot strand a core do not scan" {
    const before = test_collections;
    var a = try spawnBuilt(buildTableProvider, &.{});
    const table = a.exportTable("tab").?;
    const imports = tableBinding(table);
    var c = try spawnBuilt(buildTableCaller, &imports);
    var single = try spawnBuilt(buildI32Provider, &.{});

    // Edges to a Core whose Instance is live.
    for (0..4) |_| {
        try table.set(0, single.funcRef(0));
        try testing.expectEqual(@as(i32, 33), (try c.call("call", .{0})).single().i32);
        try table.fill(0, null, 1);
    }
    // Consumers go before the instances they import from.
    single.deinit();
    c.deinit();
    a.deinit();
    try testing.expectEqual(before, test_collections);
    try expectLiveCores(0);
}

/// Body that runs `op segment 0` (`table.init` or `memory.init`) for one item
/// at 0 and returns 1.
fn segmentInitBody(op: u8, segment: u8) [14]u8 {
    return .{ 0, 0x41, 0, 0x41, 0, 0x41, 1, 0xfc, op, segment, 0, 0x41, 1, 0x0b };
}

/// Segment 2 is out of bounds for a four-entry table. Function `i` runs
/// `table.init` from segment `i`; segment 0 stores all four functions.
fn buildElemTrap(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.tableImport("env", "tab");
    w.funcSection(&.{ 0, 0, 0, 0 });
    const elem_sec = [_]u8{
        0x04,
        0x00, 0x41, 0x00, 0x0b, 0x04, 0x00, 0x01, 0x02, 0x03, // active at 0
        0x03, 0x00, 0x01, 0x00, // declarative
        0x00, 0x41, 0x04, 0x0b, 0x01, 0x00, // active at 4
        0x03, 0x00, 0x01, 0x00, // declarative
    };
    w.section(9, &elem_sec);
    w.codeSection(&.{
        &segmentInitBody(0x0c, 0),
        &segmentInitBody(0x0c, 1),
        &segmentInitBody(0x0c, 2),
        &segmentInitBody(0x0c, 3),
    });
}

/// Data segment 1 starts one byte past a one-page memory. Function `i` runs
/// `memory.init` from segment `i`.
fn buildDataTrap(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.tableImport("env", "tab");
    w.funcSection(&.{ 0, 0 });
    const memory_sec = [_]u8{ 0x01, 0x00, 0x01 };
    w.section(5, &memory_sec);
    const elem_sec = [_]u8{ 0x01, 0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01 };
    w.section(9, &elem_sec);
    w.section(12, &.{2});
    w.codeSection(&.{ &segmentInitBody(0x08, 0), &segmentInitBody(0x08, 1) });
    // i32.const 65536 in signed LEB128 is 0x80 0x80 0x04.
    const data_sec = [_]u8{
        0x02,
        0x00, 0x41, 0x00, 0x0b, 0x01, 'a', // active at 0
        0x00, 0x41, 0x80, 0x80, 0x04, 0x0b, 0x01, 'b', // active at 65536
    };
    w.section(11, &data_sec);
}

test "a spawn trap drops only the segments applied before it" {
    var caller = try spawnBuilt(buildI32Provider, &.{});
    defer caller.deinit();
    var table: Table = try .init(testing.allocator, 4, 4);
    defer table.deinit();
    const imports = tableBinding(&table);

    try testing.expectError(error.TableOutOfBounds, spawnBuilt(buildElemTrap, &imports));
    var refs: [4]FuncRef = undefined;
    for (&refs, 0..) |*ref, i| ref.* = (try table.get(@intCast(i))).?;
    for (refs[0..2]) |ref| {
        try testing.expectError(error.TableOutOfBounds, caller.callRef(ref, &.{}));
    }
    for (refs[2..]) |ref| {
        try testing.expectEqual(@as(i32, 1), (try caller.callRef(ref, &.{})).single().i32);
    }

    try testing.expectError(error.MemoryOutOfBounds, spawnBuilt(buildDataTrap, &imports));
    const applied = (try table.get(0)).?;
    const trapped = (try table.get(1)).?;
    try testing.expectError(error.MemoryOutOfBounds, caller.callRef(applied, &.{}));
    try testing.expectEqual(@as(i32, 1), (try caller.callRef(trapped, &.{})).single().i32);
}

/// Provider whose function clears the imported table entry before returning.
fn buildClearingProvider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.tableImport("env", "tab");
    w.funcSection(&.{0});
    w.exportSection(&.{.{ .name = "f", .kind = 0, .index = 0 }});
    const body = [_]u8{ 0, 0x41, 0, 0xd0, 0x70, 0x26, 0, 0x41, 33, 0x0b };
    w.codeSection(&.{&body});
}

/// Defined-table caller, plus an export that returns a table funcref after
/// clearing its counted table reference.
fn buildDefinedTableCaller(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{ "\x60\x00\x01\x7f", "\x60\x00\x01\x70" });
    w.funcSection(&.{ 0, 1 });
    const table_sec = [_]u8{ 0x01, 0x70, 0x00, 0x01 };
    w.section(4, &table_sec);
    w.exportSection(&.{
        .{ .name = "call", .kind = 0, .index = 0 },
        .{ .name = "clear", .kind = 0, .index = 1 },
        .{ .name = "tab", .kind = 1, .index = 0 },
    });
    const call_body = [_]u8{ 0, 0x41, 0, 0x11, 0, 0, 0x0b };
    const clear_body = [_]u8{
        0x01, 0x01, 0x70,
        0x41, 0,    0x25,
        0,    0x21, 0,
        0x41, 0,    0xd0,
        0x70, 0x26, 0,
        0x20, 0,    0x0b,
    };
    w.codeSection(&.{ &call_body, &clear_body });
}

test "clearing a table cannot free the executing provider core" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildDefinedTableCaller(gpa, &caller_wire);
    var module_b: Module = try .compile(gpa, caller_wire.list.items, .{});
    var b: Instance = try .spawn(failing.allocator(), &module_b, .{});
    const table = b.exportTable("tab").?;

    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildClearingProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    const imports = [_]Import{.{ .module = "env", .name = "tab", .table = table }};
    var a: Instance = try .spawn(failing.allocator(), &module_a, .{ .imports = &imports });
    try table.set(0, a.funcRef(0));
    a.deinit();
    module_a.deinit();

    failing.fail_index = failing.alloc_index;
    const allocations = failing.allocations;
    try testing.expectEqual(@as(i32, 33), (try b.call("call", .{})).single().i32);
    b.deinit();
    module_b.deinit();

    try testing.expectEqual(@as(?*Core, null), live_cores);
    try testing.expectEqual(allocations, failing.allocations);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

fn checkUnrelatedCall(gpa: Allocator) !void {
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildI32Provider(testing.allocator, &wire);
    var module: Module = try .compile(testing.allocator, wire.list.items, .{});
    defer module.deinit();
    var inst: Instance = try .spawn(gpa, &module, .{});
    defer inst.deinit();
    try testing.expectEqual(@as(i32, 33), (try inst.call("f", .{})).single().i32);
}

fn expectRefCallable(gpa: Allocator, ref: FuncRef) !void {
    var table: Table = try .init(gpa, 1, 1);
    defer table.deinit();
    try table.set(0, ref);
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildTableCaller(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();
    const imports = [_]Import{.{ .module = "env", .name = "tab", .table = &table }};
    var inst: Instance = try .spawn(gpa, &module, .{ .imports = &imports });
    defer inst.deinit();
    try testing.expectEqual(@as(i32, 33), (try inst.call("call", .{0})).single().i32);
}

test "returned funcref roots its core until final teardown" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildDefinedTableCaller(gpa, &caller_wire);
    var module_b: Module = try .compile(gpa, caller_wire.list.items, .{});
    var b: Instance = try .spawn(failing.allocator(), &module_b, .{});
    const table = b.exportTable("tab").?;

    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildClearingProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    const imports = [_]Import{.{ .module = "env", .name = "tab", .table = table }};
    var a: Instance = try .spawn(failing.allocator(), &module_a, .{ .imports = &imports });
    const f = a.funcRef(0).?;
    try table.set(0, f);
    a.deinit();
    module_a.deinit();

    const result = try b.call("clear", .{});
    try testing.expectEqual(@as(?FuncRef, f), result.single().funcref);
    try checkUnrelatedCall(failing.allocator());
    try expectRefCallable(gpa, f);
    b.deinit();
    module_b.deinit();

    try testing.expectEqual(@as(?*Core, null), live_cores);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "next call trap releases the previous instance results safely" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildDefinedTableCaller(gpa, &caller_wire);
    var module_b: Module = try .compile(gpa, caller_wire.list.items, .{});
    var b: Instance = try .spawn(failing.allocator(), &module_b, .{});
    const table = b.exportTable("tab").?;

    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildClearingProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    const imports = [_]Import{.{ .module = "env", .name = "tab", .table = table }};
    var a: Instance = try .spawn(failing.allocator(), &module_a, .{ .imports = &imports });
    try table.set(0, a.funcRef(0));
    a.deinit();
    module_a.deinit();

    _ = try b.call("clear", .{});
    try testing.expectError(error.UninitializedElement, b.call("call", .{}));
    b.deinit();
    module_b.deinit();

    try testing.expectEqual(@as(?*Core, null), live_cores);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "storing a returned funcref in a host global retains its owner" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var root: Global = .init(.funcref, .mutable, .{ .funcref = null });
    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildDefinedTableCaller(gpa, &caller_wire);
    var module_b: Module = try .compile(gpa, caller_wire.list.items, .{});
    var b: Instance = try .spawn(failing.allocator(), &module_b, .{});
    const table = b.exportTable("tab").?;
    try root.setValue(.{ .funcref = b.funcRef(0) });

    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildClearingProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    const imports = [_]Import{.{ .module = "env", .name = "tab", .table = table }};
    var a: Instance = try .spawn(failing.allocator(), &module_a, .{ .imports = &imports });
    const f = a.funcRef(0).?;
    try table.set(0, f);
    a.deinit();
    module_a.deinit();

    _ = try b.call("clear", .{});
    try root.setValue(.{ .funcref = f });
    b.deinit();
    module_b.deinit();
    try testing.expectEqual(@as(?FuncRef, f), root.getValue().funcref);
    root.deinit();

    try testing.expectEqual(@as(?*Core, null), live_cores);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

fn buildBoundedMemoryProvider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    const memory_sec = [_]u8{ 0x01, 0x01, 0x01, 0x04 };
    w.section(5, &memory_sec);
    w.exportSection(&.{.{ .name = "mem", .kind = 2, .index = 0 }});
}

fn buildBoundedTableProvider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    const table_sec = [_]u8{ 0x01, 0x70, 0x01, 0x01, 0x04 };
    w.section(4, &table_sec);
    w.exportSection(&.{.{ .name = "tab", .kind = 1, .index = 0 }});
}

fn buildMemoryMaxConsumer(gpa: Allocator, w: *TestWasm, max: u32) !void {
    w.* = .init(gpa);
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("mem");
    imports.byte(0x02);
    imports.byte(0x01);
    imports.leb(1);
    imports.leb(max);
    w.section(2, imports.list.items);
}

fn buildTableMaxConsumer(gpa: Allocator, w: *TestWasm, max: u32) !void {
    w.* = .init(gpa);
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(1);
    imports.name("env");
    imports.name("tab");
    imports.byte(0x01);
    imports.byte(0x70);
    imports.byte(0x01);
    imports.leb(1);
    imports.leb(max);
    w.section(2, imports.list.items);
}

test "memory import matching uses declared maximum instead of operational cap" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildBoundedMemoryProvider(gpa, &provider_wire);
    var provider_module: Module = try .compile(gpa, provider_wire.list.items, .{});
    defer provider_module.deinit();
    var provider: Instance = try .spawn(gpa, &provider_module, .{
        .limits = .{ .max_pages = 1 },
    });
    defer provider.deinit();
    const provided = provider.exportMemory("mem").?;
    try testing.expectEqual(@as(u32, 1), provided.max_pages);
    try testing.expectEqual(@as(?u32, 4), provided.declared_max);
    const imports = [_]Import{.{ .module = "env", .name = "mem", .memory = provided }};

    var reject_wire: TestWasm = undefined;
    defer reject_wire.deinit();
    try buildMemoryMaxConsumer(gpa, &reject_wire, 2);
    var reject_module: Module = try .compile(gpa, reject_wire.list.items, .{});
    defer reject_module.deinit();
    try testing.expectError(
        error.ImportTypeMismatch,
        Instance.spawn(gpa, &reject_module, .{ .imports = &imports }),
    );

    var accept_wire: TestWasm = undefined;
    defer accept_wire.deinit();
    try buildMemoryMaxConsumer(gpa, &accept_wire, 4);
    var accept_module: Module = try .compile(gpa, accept_wire.list.items, .{});
    defer accept_module.deinit();
    var accepted: Instance = try .spawn(gpa, &accept_module, .{ .imports = &imports });
    accepted.deinit();
}

test "table import matching uses declared maximum instead of operational cap" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildBoundedTableProvider(gpa, &provider_wire);
    var provider_module: Module = try .compile(gpa, provider_wire.list.items, .{});
    defer provider_module.deinit();
    var provider: Instance = try .spawn(gpa, &provider_module, .{
        .limits = .{ .max_table_elements = 1 },
    });
    defer provider.deinit();
    const provided = provider.exportTable("tab").?;
    try testing.expectEqual(@as(u32, 1), provided.max_elements);
    try testing.expectEqual(@as(?u32, 4), provided.declared_max);
    const imports = [_]Import{.{ .module = "env", .name = "tab", .table = provided }};

    var reject_wire: TestWasm = undefined;
    defer reject_wire.deinit();
    try buildTableMaxConsumer(gpa, &reject_wire, 2);
    var reject_module: Module = try .compile(gpa, reject_wire.list.items, .{});
    defer reject_module.deinit();
    try testing.expectError(
        error.ImportTypeMismatch,
        Instance.spawn(gpa, &reject_module, .{ .imports = &imports }),
    );

    var accept_wire: TestWasm = undefined;
    defer accept_wire.deinit();
    try buildTableMaxConsumer(gpa, &accept_wire, 4);
    var accept_module: Module = try .compile(gpa, accept_wire.list.items, .{});
    defer accept_module.deinit();
    var accepted: Instance = try .spawn(gpa, &accept_module, .{ .imports = &imports });
    accepted.deinit();
}

const IndependentSpawn = struct {
    gpa: Allocator,
    module: *const Module,
    ready: *atomic.Value(u32),
    start: *atomic.Value(bool),
    failure: ?anyerror = null,

    fn run(self: *IndependentSpawn) void {
        _ = self.ready.fetchAdd(1, .release);
        while (!self.start.load(.acquire)) atomic.spinLoopHint();
        self.runSpawn() catch |err| {
            self.failure = err;
        };
    }

    fn runSpawn(self: *IndependentSpawn) !void {
        var inst: Instance = try .spawn(self.gpa, self.module, .{});
        const result = inst.call("f", .{}) catch |err| {
            inst.deinit();
            return err;
        };
        if (result.single().i32 != 33) {
            inst.deinit();
            return error.UnexpectedResult;
        }
        inst.deinit();
        if (live_cores != null) return error.CollectorStateLeaked;
    }
};

fn checkIndependentThreadSpawns(gpa: Allocator) !void {
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildI32Provider(testing.allocator, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();

    var ready: atomic.Value(u32) = .init(0);
    var start: atomic.Value(bool) = .init(false);
    var first_context: IndependentSpawn = .{
        .gpa = gpa,
        .module = &module,
        .ready = &ready,
        .start = &start,
    };
    var second_context = first_context;
    const first: Thread = try .spawn(.{}, IndependentSpawn.run, .{&first_context});
    const second = Thread.spawn(.{}, IndependentSpawn.run, .{&second_context}) catch |err| {
        start.store(true, .release);
        first.join();
        return err;
    };
    while (ready.load(.acquire) != 2) atomic.spinLoopHint();
    start.store(true, .release);
    first.join();
    second.join();
    if (first_context.failure) |err| return err;
    if (second_context.failure) |err| return err;
}

test "independent threads spawn from one immutable module" {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    checkIndependentThreadSpawns(safe.allocator()) catch |err| {
        _ = safe.deinit();
        return err;
    };
    try testing.expectEqual(@as(usize, 0), safe.deinit());
}

/// Provider: function 0 returns 1, and function 1, exported as `f`, returns 42.
fn buildRefProvider(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{"\x60\x00\x01\x7f"});
    w.funcSection(&.{ 0, 0 });
    w.exportSection(&.{.{ .name = "f", .kind = 0, .index = 1 }});
    const decoy = [_]u8{ 0, 0x41, 1, 0x0b };
    const f = [_]u8{ 0, 0x41, 42, 0x0b };
    w.codeSection(&.{ &decoy, &f });
}

/// Relay whose own function 1 returns 7, the index `buildRefProvider` gives
/// `f`, so an index that loses its owner runs the wrong function. `get` reads
/// the imported global, `run` calls its argument through a table, and `pass`
/// sends its argument through the host callback.
fn buildRefRelay(gpa: Allocator, w: *TestWasm) !void {
    w.* = .init(gpa);
    w.typeSection(&.{
        "\x60\x00\x01\x7f", // () -> i32
        "\x60\x00\x01\x70", // () -> funcref
        "\x60\x01\x70\x01\x7f", // (funcref) -> i32
        "\x60\x01\x70\x01\x70", // (funcref) -> funcref
    });
    var imports: TestWasm = .{ .gpa = gpa };
    defer imports.deinit();
    imports.leb(2);
    imports.name("env");
    imports.name("cb");
    imports.byte(0x00);
    imports.leb(3);
    imports.name("env");
    imports.name("g");
    imports.byte(0x03);
    imports.byte(0x70);
    imports.byte(0x01);
    w.section(2, imports.list.items);
    w.funcSection(&.{ 0, 1, 2, 3 });
    const table_sec = [_]u8{ 0x01, 0x70, 0x00, 0x01 };
    w.section(4, &table_sec);
    w.exportSection(&.{
        .{ .name = "own", .kind = 0, .index = 1 },
        .{ .name = "get", .kind = 0, .index = 2 },
        .{ .name = "run", .kind = 0, .index = 3 },
        .{ .name = "pass", .kind = 0, .index = 4 },
    });
    const own = [_]u8{ 0, 0x41, 7, 0x0b };
    const get = [_]u8{ 0, 0x23, 0, 0x0b };
    const run = [_]u8{ 0, 0x41, 0, 0x20, 0, 0x26, 0, 0x41, 0, 0x11, 0, 0, 0x0b };
    const pass = [_]u8{ 0, 0x20, 0, 0x10, 0, 0x0b };
    w.codeSection(&.{ &own, &get, &run, &pass });
}

/// Records its argument and answers with `reply`, or the argument when null.
const RefCallback = struct {
    seen: ?FuncRef = null,
    reply: ?FuncRef = null,

    fn call(view: *Call) Trap!void {
        const self = view.context(RefCallback);
        self.seen = view.arg(0).funcref;
        view.setResult(0, .{ .funcref = self.reply orelse self.seen });
    }
};

test "funcref keeps its owner through results, arguments, globals, and callbacks" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildRefProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    defer module_a.deinit();
    var a: Instance = try .spawn(gpa, &module_a, .{});
    defer a.deinit();
    const f = a.exportFunc("f").?;

    var global: Global = .init(.funcref, .mutable, .{ .funcref = f });
    defer global.deinit();
    var callback: RefCallback = .{ .reply = f };
    var relay_wire: TestWasm = undefined;
    defer relay_wire.deinit();
    try buildRefRelay(gpa, &relay_wire);
    var module_b: Module = try .compile(gpa, relay_wire.list.items, .{});
    defer module_b.deinit();
    const imports = [_]Import{
        .{ .module = "env", .name = "cb", .func = &RefCallback.call, .context = &callback },
        .{ .module = "env", .name = "g", .global = &global },
    };
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &imports });
    defer b.deinit();
    const own = b.exportFunc("own").?;
    try testing.expectEqual(f.func_index, own.func_index);
    try testing.expect(f != own);

    // B returns A's function, and the host passes it back to B.
    const returned = (try b.call("get", .{})).single().funcref.?;
    try testing.expectEqual(f, returned);
    try testing.expectEqual(@as(i32, 42), (try b.call("run", .{returned})).single().i32);
    try testing.expectEqual(@as(i32, 7), (try b.call("run", .{own})).single().i32);

    // The host calls either function on B's stack.
    try testing.expectEqual(@as(i32, 42), (try b.callRef(returned, &.{})).single().i32);
    try testing.expectEqual(@as(i32, 7), (try b.callRef(own, &.{})).single().i32);
    try testing.expectError(
        error.ArgumentCountMismatch,
        b.callRef(returned, &.{.{ .i32 = 1 }}),
    );

    // A callback sees B's function and answers with A's.
    const passed = (try b.call("pass", .{own})).single().funcref;
    try testing.expectEqual(@as(?FuncRef, own), callback.seen);
    try testing.expectEqual(@as(?FuncRef, f), passed);

    try global.setValue(.{ .funcref = own });
    try testing.expectEqual(@as(?FuncRef, own), (try b.call("get", .{})).single().funcref);
    try global.setValue(.{ .funcref = null });
    try testing.expectEqual(@as(?FuncRef, null), (try b.call("get", .{})).single().funcref);
}

test "a host global keeps a funcref callable after its instance deinit" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildRefProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    var a: Instance = try .spawn(gpa, &module_a, .{});
    var global: Global = .init(.funcref, .constant, .{ .funcref = a.exportFunc("f") });
    defer global.deinit();
    a.deinit();
    module_a.deinit();

    var other_wire: TestWasm = undefined;
    defer other_wire.deinit();
    try buildI32Provider(gpa, &other_wire);
    var module_b: Module = try .compile(gpa, other_wire.list.items, .{});
    defer module_b.deinit();
    var b: Instance = try .spawn(gpa, &module_b, .{});
    defer b.deinit();
    const f = global.getValue().funcref.?;
    try testing.expectEqual(@as(i32, 42), (try b.callRef(f, &.{})).single().i32);
}

test "an imported wasm function has its provider's identity" {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildRefProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    defer module_a.deinit();
    var a: Instance = try .spawn(gpa, &module_a, .{});
    defer a.deinit();
    const f = a.exportFunc("f").?;

    var caller_wire: TestWasm = undefined;
    defer caller_wire.deinit();
    try buildI32ImportCaller(gpa, &caller_wire, "A", "f");
    var module_b: Module = try .compile(gpa, caller_wire.list.items, .{});
    defer module_b.deinit();
    const from_a = [_]Import{.{ .module = "A", .name = "f", .wasm_func = f }};
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &from_a });
    defer b.deinit();
    try testing.expectEqual(@as(?FuncRef, f), b.funcRef(0));

    // Linking through B's import reaches the same function.
    const from_b = [_]Import{.{ .module = "A", .name = "f", .wasm_func = b.funcRef(0) }};
    var c: Instance = try .spawn(gpa, &module_b, .{ .imports = &from_b });
    defer c.deinit();
    try testing.expectEqual(@as(?FuncRef, f), c.funcRef(0));
    try testing.expectEqual(@as(i32, 42), (try c.call("run", .{})).single().i32);
}

const ResultUse = enum { callee, argument, callback };

/// Leaves B's Results as the only holder of A's function, then uses it in B's
/// next call, the one that releases those Results.
fn checkResultUse(use: ResultUse) !void {
    const gpa = testing.allocator;
    var provider_wire: TestWasm = undefined;
    defer provider_wire.deinit();
    try buildRefProvider(gpa, &provider_wire);
    var module_a: Module = try .compile(gpa, provider_wire.list.items, .{});
    var a: Instance = try .spawn(gpa, &module_a, .{});
    var global: Global = .init(.funcref, .mutable, .{ .funcref = a.exportFunc("f") });
    defer global.deinit();
    a.deinit();
    module_a.deinit();

    var callback: RefCallback = .{};
    var relay_wire: TestWasm = undefined;
    defer relay_wire.deinit();
    try buildRefRelay(gpa, &relay_wire);
    var module_b: Module = try .compile(gpa, relay_wire.list.items, .{});
    defer module_b.deinit();
    const imports = [_]Import{
        .{ .module = "env", .name = "cb", .func = &RefCallback.call, .context = &callback },
        .{ .module = "env", .name = "g", .global = &global },
    };
    var b: Instance = try .spawn(gpa, &module_b, .{ .imports = &imports });
    defer b.deinit();

    const f = (try b.call("get", .{})).single().funcref.?;
    const owner = Core.of(f);
    try global.setValue(.{ .funcref = null });
    try testing.expectEqual(@as(u32, 1), owner.refs);

    switch (use) {
        .callee => {
            const results = try b.callRef(f, &.{});
            try testing.expectEqual(@as(i32, 42), results.single().i32);
        },
        .argument => {
            const results = try b.call("run", .{f});
            try testing.expectEqual(@as(i32, 42), results.single().i32);
        },
        .callback => {
            const passed = (try b.call("pass", .{f})).single().funcref;
            try testing.expectEqual(@as(?FuncRef, f), callback.seen);
            try testing.expectEqual(@as(?FuncRef, f), passed);
            // The new Results hold it now.
            try testing.expectEqual(@as(u32, 1), owner.refs);
            try testing.expectEqual(@as(i32, 42), (try b.callRef(f, &.{})).single().i32);
        },
    }
}

test "the next call can consume a funcref only the previous results hold" {
    for (std.enums.values(ResultUse)) |use| try checkResultUse(use);
}

const ReentrantCallback = struct {
    inst: ?*Instance = null,
    outcomes: [3]?CallError = @splat(null),

    fn call(view: *Call) Trap!void {
        const self = view.context(ReentrantCallback);
        const inst = self.inst.?;
        const own = inst.exportFunc("own").?;
        self.outcomes = .{
            failure(inst.call("own", .{})),
            failure(inst.callFunc(own.func_index, &.{})),
            failure(inst.callRef(own, &.{})),
        };
        view.setResult(0, view.arg(0));
    }

    fn failure(result: CallError!Results) ?CallError {
        return if (result) |_| null else |err| err;
    }
};

test "a host function cannot reenter the instance that is running it" {
    const gpa = testing.allocator;
    var global: Global = .init(.funcref, .mutable, .{ .funcref = null });
    defer global.deinit();
    var callback: ReentrantCallback = .{};
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildRefRelay(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();
    const imports = [_]Import{
        .{ .module = "env", .name = "cb", .func = &ReentrantCallback.call, .context = &callback },
        .{ .module = "env", .name = "g", .global = &global },
    };
    var inst: Instance = try .spawn(gpa, &module, .{ .imports = &imports });
    defer inst.deinit();
    callback.inst = &inst;
    const own = inst.exportFunc("own").?;
    const rejected: [3]?CallError = @splat(error.ReentrantCall);

    // From a wasm frame, and from a host function called directly, which has
    // no frame. The outer call keeps its argument and result either way.
    const passed = (try inst.call("pass", .{own})).single().funcref;
    try testing.expectEqual(rejected, callback.outcomes);
    try testing.expectEqual(@as(?FuncRef, own), passed);

    callback.outcomes = @splat(null);
    const direct = (try inst.callFunc(0, &.{.{ .funcref = own }})).single().funcref;
    try testing.expectEqual(rejected, callback.outcomes);
    try testing.expectEqual(@as(?FuncRef, own), direct);

    try testing.expectEqual(@as(i32, 7), (try inst.call("own", .{})).single().i32);
}

test "host import func_type rejects mismatched signatures at link time" {
    const gpa = testing.allocator;
    var wire: TestWasm = undefined;
    defer wire.deinit();
    try buildPairResultCaller(gpa, &wire);
    var module: Module = try .compile(gpa, wire.list.items, .{});
    defer module.deinit();

    const wrong_params = [_]Import{.{
        .module = "env",
        .name = "pair",
        .func = &hostSetBoth,
        .func_type = .{ .params = &.{.i32}, .results = &.{ .i32, .i32 } },
    }};
    try testing.expectError(
        error.ImportTypeMismatch,
        Instance.spawn(gpa, &module, .{ .imports = &wrong_params }),
    );

    const wrong_results = [_]Import{.{
        .module = "env",
        .name = "pair",
        .func = &hostSetBoth,
        .func_type = .{ .params = &.{}, .results = &.{.i32} },
    }};
    try testing.expectError(
        error.ImportTypeMismatch,
        Instance.spawn(gpa, &module, .{ .imports = &wrong_results }),
    );

    const exact = [_]Import{.{
        .module = "env",
        .name = "pair",
        .func = &hostSetBoth,
        .func_type = .{ .params = &.{}, .results = &.{ .i32, .i32 } },
    }};
    var inst: Instance = try .spawn(gpa, &module, .{ .imports = &exact });
    defer inst.deinit();
    const results = try inst.call("run", .{});
    try testing.expectEqual(@as(i32, 1), results.get(0).i32);
    try testing.expectEqual(@as(i32, 2), results.get(1).i32);
}
