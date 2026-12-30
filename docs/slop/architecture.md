# Architecture

Status: settled 2026-12-26; updated for the landed runtime (reference-counted
funcref Cores, cross-instance linking, build steps, `src/trap.zig` lowercase
rename), the stdx/testingx adoption (stdx UTF-8 name validation, testingx test
runner, testingx Go-style benchmarks), and the showcase CLI (`examples/run.zig`
over `baskingspot/cli` v0.4.0, shared by acceptance and `just demo`). This is
the internal contract for the decoder, validator, instance, interpreter,
embedding surface, WASI host, and WAST runner. Where this file and the code
disagree, the code is right only after this file changes on purpose. Scope and
layering come from [design.md](design.md); the conformance scope and counts
live in [wast-scope.md](wast-scope.md).

## Decisions at a glance

- Public names: `Module`, `Instance`, `Limits`, `Imports`, `Call`, `Value`,
  `Results`, `Trap`, `TrapInfo`, `Diagnostics`, `FuncType`, `Valtype`, `Global`,
  `Memory`, `Table`, and the named error sets.
- Instruction representation: the validator lowers each body to a decoded
  `[]const Instr` plus branch-target side tables, not raw bytecode.
- Stack: one shared untyped `[]u64` value/locals stack and one `[]Frame` frame
  stack per root instance. Frames carry their owning instance's `Core`, so a
  function imported from or reached through another instance runs on the
  caller's stack; each instruction charges `frame.inst.fuel_remaining`, so a
  cross-instance callee spends its own owner's fuel, and the callee's owner
  limits (`max_call_depth`, `max_values`) are checked as well as the root
  stack's capacity.
- Funcref values: `FuncRef` is `*const Funcref.Obj`, on the host and in the
  runtime. The `Obj{ instance, func_index, ops }` lives in the owning
  instance's `Core.funcrefs`, so a reference names one function of one instance
  wherever it travels. A table, global, or stack slot holds it as a 64-bit
  `Funcref.Handle`, with zero for `null`. A `Core` is reference counted;
  tables, globals, and imported providers retain its Core via `Funcref.retain`/`release` (and explicit
  `retainImportCore`), with an `external` flag separating roots (instances and
  host-owned tables/globals) from internal edges, and self-owned handles skip
  the reference to avoid cycles. Unreachable internal Core cycles are
  collected by a mark-and-sweep pass.
- NaN: every NaN-producing float op canonicalizes to canonical NaN; bitwise
  ops (`abs`, `neg`, `copysign`) preserve payload; loads/stores/consts keep
  bits. Deterministic across hosts.
- Host imports: untyped `HostFn(*Call) Trap!void` + runtime signature from the
  module's import type; no per-import comptime shims. A wasm-to-wasm function
  import uses `Import.wasm_func: ?FuncRef`, usually from `Instance.exportFunc`, so the call runs directly
  on the shared stack instead of through an `Instance.callFunc` re-entry.
- Fuel: one unit per instruction, charged on the executing frame's owning
  `Core.fuel_remaining`; the synthetic measurement in `bench/fuel.zig` (method
  in `bench/README.md`, recorded run in
  [results/bench-20261226.md](results/bench-20261226.md)) puts the overhead
  near zero (default run +0.75% to +0.98%, repeated `--count=5` medians -0.15%
  and -1.47%, the noise floor of comparing separate benchmark rows), well
  under the 10% threshold. Keep per-instruction fuel; revisit only if a
  median clears 10%.
- Core lifetime: `Core` is heap-allocated, stable across `Instance` moves, and
  reference counted (`refs` total, `external_refs` roots). It owns the spawn
  `gpa`, `limits`, remaining fuel, index-space arrays, `funcrefs`, dropped
  flags, `retained_imports`, and defined globals/tables/memory. It also owns a
  retained `Module` value over shared immutable compiled backing. The
  `Instance` owns only the value/frame stacks and one external Core reference.
  `Core.destroy` releases every resource without allocating. A mark-and-sweep
  pass collects unreachable Core cycles after the last external root drops.
- `std.Io` convenience for WASI ships in v1 (`Capabilities.initIo`/`bindIo`).
- Name section: function-name subsection parsed at compile. Trap info carries
  `(instance ID, function index, byte offset)`.

## Files and dependency direction

```
src/trap.zig, Value.zig, Funcref.zig, Import.zig, Call.zig (root contract types)
src/RawModule.zig, Decoder.zig             -> RawModule (borrows bytes)
src/Instr.zig, Validated.zig, Validator.zig -> ValidatedFn (owns Instr[])
src/Memory.zig, Table.zig, Global.zig      -> store objects and funcref handles
src/interpreter.zig, numeric.zig           -> executes frames on *Instance
src/Instance.zig, Module.zig, root.zig     -> public surface
src/wasi/{root,abi,Capabilities,Fd,Preview1}.zig -> wasm-wasi module
test/wast/{main,runner,Baseline,script,sexpr}.zig, test/acceptance/*, test/fuzz/*,
bench/{bench,fuel}.zig, bench/fixtures/*,
examples/{run,demo,plugin,escape}.zig          -> developer only
```

`wasm` never imports `wasm-wasi`, and `wasm-wasi` imports `wasm`. The `wasm`
module imports `baskingspot/stdx` v0.11.0 for UTF-8 name validation
(`stdx.utf8.validUpTo` in `Decoder.zig` and `Name.zig`); consumers resolve it
through the module. The decoder is section-level only and does
not decode function bodies; validator decodes and type-checks bodies once; the
interpreter never parses wasm binary bytes. `Funcref.zig` has no dependency on
`Instance.zig`: it defines handles, `Ops{retain(context, external),
release(context, external)}`, and opaque
`Obj{ instance: *anyopaque, func_index: u32, ops: *const Ops }` so the instance
layer can store and refcount its `Core` without a cycle. `Memory.zig`,
`Table.zig`, and `Global.zig` store an `owner: ?*anyopaque` (creating Core for
instance-defined objects, null for host-created objects) and retain/release
foreign owned handles through `Ops` instead of importing `Instance`.

## Public API (module `wasm`, `src/root.zig`)

```zig
pub const Valtype = enum(u8) { i32, i64, f32, f64, funcref }; // 0x7F..0x70
pub const FuncType = struct { params: []const Valtype, results: []const Valtype };
pub const FuncRef = *const Funcref.Obj; // one function of one instance; compare with ==

pub const Value = union(enum) {
    i32: i32, i64: i64, f32: f32, f64: f64, funcref: ?FuncRef,
};

pub const max_results = 32;
pub const Results = struct {
    len: u8,
    buf: [max_results]Value,
    pub fn slice(self: *const Results) []const Value;
    pub fn get(self: *const Results, i: usize) Value; // asserts i < len
    pub fn single(self: *const Results) Value;        // asserts len == 1
};

pub const Limits = struct {
    fuel: u64 = 10_000_000,             // guest instructions remaining
    max_pages: u32 = 256,               // linear memory cap, 64 KiB pages
    max_call_depth: u32 = 512,          // frames
    max_values: u32 = 65_536,           // u64 slots across locals + operands
    max_table_elements: u32 = 65_536,   // per table
};

pub const CompileOptions = struct { diagnostics: ?*Diagnostics = null };
pub const SpawnOptions = struct {
    limits: Limits = .{},
    imports: Imports = &.{},
    diagnostics: ?*Diagnostics = null,
};

Module.compile(gpa: Allocator, bytes: []const u8, options: CompileOptions) CompileError!Module
Module.deinit(self: *Module) void
Module.functionName(self: *const Module, func_index: u32) ?[]const u8
Module.imports(self: *const Module) []const ImportEntry // module/name/kind/type
Instance.spawn(gpa: Allocator, module: *const Module, options: SpawnOptions) SpawnError!Instance
Instance.deinit(self: *Instance) void
Instance.call(self: *Instance, name: []const u8, args: anytype) CallError!Results
Instance.callValues(self: *Instance, name: []const u8, args: []const Value) CallError!Results
Instance.callFunc(self: *Instance, func_index: u32, args: []const Value) CallError!Results
Instance.callRef(self: *Instance, ref: FuncRef, args: []const Value) CallError!Results
Instance.funcRef(self: *const Instance, index: u32) ?FuncRef
Instance.exportFunc(self: *Instance, name: []const u8) ?FuncRef
Instance.funcIndex(self: *Instance, name: []const u8) ?u32
Instance.exportMemory(self: *Instance, name: []const u8) ?*Memory
Instance.exportGlobal(self: *Instance, name: []const u8) ?*Global
Instance.exportTable(self: *Instance, name: []const u8) ?*Table
Instance.memory(self: *Instance) ?*Memory // memory 0, exported or not
Instance.exitCode(self: *Instance) ?u32
Instance.trap(self: *const Instance) TrapInfo
Instance.id(self: *const Instance) u64
Instance.fuel(self: *const Instance) u64
```

`Value.funcref` carries `?FuncRef`; `null` is `ref.null func`. `Value.encode`
and `Valtype.decode` keep the pointer, so the owner survives results,
arguments, globals, tables, and host callbacks. For an imported wasm function,
`Core.funcRef` returns the provider's `Obj`, so one function has one identity
in every instance. A host function gets one identity per import binding.
`Funcref.retain(handle, external)` / `Funcref.release(handle, external)` are
no-ops for null and call the owning `Obj.ops` hooks
otherwise; `external` must match between the retain and release and marks
whether the holder is outside the Core graph (instance or host-owned
table/global) or a Core-owned internal edge. Externref is rejected by the
validator.

`Instance.call` accepts a tuple of literals or `Value`s, or a `[]const Value`.
Comptime conversion: `Value` as-is, `comptime_int` -> `.i32` (compile error if
out of i32 range; write `@as(i64, x)` for i64), `comptime_float` -> `.f64`,
typed `i32/i64/f32/f64` -> matching tag, `FuncRef`/`?FuncRef` -> `.funcref`
(unsigned ints are a compile error). It then routes to `callValues`.
Argument count/type mismatches return `ArgumentCountMismatch`/
`ArgumentTypeMismatch`; functions with >`max_results` results return
`TooManyResults`.

## Errors, diagnostics, traps

`CompileError = DecodeError || ValidateError || error{ OutOfMemory }`.
`SpawnError = LinkError || Trap || error{ OutOfMemory }`.
`CallError = Trap || error{ UnknownExport, ExportNotFunction,
ArgumentCountMismatch, ArgumentTypeMismatch, TooManyResults, ReentrantCall,
Exit }`.

- `DecodeError`: `UnexpectedEnd, BadMagic, BadVersion, ComponentUnsupported,
  BadSectionOrder, DuplicateSection, SectionTooLarge, BadLeb128, BadValtype,
  BadFuncType, BadLimits, BadRefType, BadUtf8, BadElemKind, BadDataKind,
  BadOpcode, BadConstExpr, CodeSizeMismatch, TrailingBytes, TooManyLocals,
  SimdUnsupported, AtomicsUnsupported, ThreadsUnsupported, GcUnsupported,
  ExceptionsUnsupported, TailCallUnsupported, Memory64Unsupported,
  UnsupportedExternRef, DataCountMismatch, DataCountRequired`.
- `ValidateError`: `TypeMismatch, StackUnderflow, StackNotEmpty, UnknownType,
  UnknownFunc, UnknownTable, UnknownMemory, UnknownGlobal, UnknownLocal,
  UnknownLabel, DataCountRequired, UnknownDataSegment, UnknownElemSegment,
  ImmutableGlobal, BadAlignment, BadBlockType, BadConstExpr,
  ConstantOutOfRange, MultipleMemories, ExternRefUnsupported, NestingTooDeep,
  BadOpcode, BadLeb128, UnexpectedEnd, BadValtype, TooManyLocals, BadLimits,
  SimdUnsupported, AtomicsUnsupported, TailCallUnsupported, GcUnsupported,
  ExceptionsUnsupported, Memory64Unsupported, BadMemoryIndex, BadTableIndex,
  MultiTableUnsupported`.
- `LinkError`: `UnknownImport, DuplicateImport, InvalidImportBinding,
  ImportKindMismatch, ImportTypeMismatch, MemoryLimitExceeded,
  TableLimitExceeded`. Emscripten `env.*` names are not special-cased; they
  fail linking as `UnknownImport` unless the embedder registers them.
- `Trap`: `Unreachable, MemoryOutOfBounds, TableOutOfBounds,
  IntegerDivideByZero, IntegerOverflow, InvalidConversionToInteger,
  IndirectCallTypeMismatch, UndefinedElement, UninitializedElement,
  CallDepthExhausted, OperandStackExhausted, FuelExhausted, HostTrap`.

Decoder and validator report the first error in module order. Out-of-scope
features get their named error at the point encountered; `ComponentUnsupported`
covers the 0.2/0.3 component header/version; `MultipleMemories` is a validation
error, `MultiTableUnsupported` rejects a second table; `ThreadsUnsupported`
covers shared-memory limits and atomics. `UnsupportedExternRef` is the
decoder's externref error; the validator reports `ExternRefUnsupported`.

`Diagnostics = struct { instance: ?u64, offset: u32, function: ?u32, detail: ?[]const u8 }`.
`Diagnostics.empty` sets `instance` and `function` to null, `offset` to zero,
and `detail` to null. `instance` carries the runtime trap owner's
`Instance.id`. Decode, validation, link, and segment errors leave it null.
`offset` is an absolute byte offset in the module bytes, or zero when not
applicable. `function` is the module function index, including imports. A
start trap copies all three location fields from `trap_info`. `detail` is a
static string that the runtime never allocates.

A failed root spawn returns no `Instance` with its new ID. The diagnostics
still locate the root module. A cross-instance start trap can carry the ID of
an existing provider.

`TrapInfo = struct { instance: u64, function: u32, offset: u32 }`.
`TrapInfo.zero` has zero values and means no recorded trap. `instance`
identifies the instance whose module contains `function` and `offset`.
`Instance.id` returns a nonzero process-wide ID that is never reused. A nested
host trap reports the `call` instruction in the calling function. A direct
host-import trap reports the import declaration offset. Initial frame-entry
exhaustion reports the callee's body offset. `Instance` clears and sets
`trap()` at every `call` and spawn.

`CallError.Exit` is not a trap. It means `requestExit` was called, and
`exitCode()` carries the code. If the start function exits during `spawn`,
spawn returns the initialized `Instance` with `exitCode()` set and no further
execution.

## Decoded module (`RawModule.zig`, `Decoder.zig`)

`Decoder.decode(gpa, bytes, diagnostics) DecodeError!RawModule` borrows `bytes`
for all slices and allocates only arrays of structs (in the caller's arena).
Every length/count is checked against remaining bytes with overflow-safe
arithmetic before slicing. No recursion on input-controlled structures.
`RawModule`:

```zig
types: []const FuncType,                 // params/results slices borrow bytes
imports: []const ImportEntry,            // module/name slices borrow bytes; kind + desc
func_type_indices: []const u32,          // defined funcs only
tables: []const TableType,               // defined: element type + ResizableLimits
memories: []const MemoryType,            // defined: ResizableLimits
globals: []const GlobalDef,              // defined: GlobalType + ConstExpr
exports: []const ExportEntry,            // name borrows bytes, kind, index, offset
start: ?u32,
elements: []const ElemSegment,           // mode active/passive/declarative, table, offset, init
codes: []const CodeEntry,                // body: []const u8 borrow, locals, offsets
data: []const DataSegment,               // mode active/passive, memory, offset, bytes borrow
data_count: ?u32,
import_func_count: u32,
section_offsets: SectionOffsets,         // byte offset per section, for diagnostics
```

`ResizableLimits = struct { min: u32, max: ?u32 }`. `ConstExpr = struct { offset: u32, bytes: []const u8 }`
(borrowed, including the terminating `0x0B`). `ElemSegment` stores
`init: ElemInit` (`funcs: []const u32` or `exprs: []const ConstExpr`),
`elem_type: Valtype`, `offset_bytes: u32` for diagnostics, and an optional
active offset expression. `DataSegment` records `offset_bytes`. `CodeEntry`
records `body_offset`, `size_offset`, and `end_offset` so diagnostics can point
at the body and its size field. `ExportEntry` and `ImportEntry` record `offset`
for diagnostics. `Module` copies the input blob into shared backing once at
compile. All borrowing slices point into that backing, and the caller can free
`bytes`
immediately after compile.

Size safety: all offsets are `u32` with explicit range checks; a module larger
than `maxInt(u32)` is `SectionTooLarge`; `code` body lengths must equal the
function section count and match the declared body size.

## Validated module (`Instr.zig`, `Validated.zig`, `Validator.zig`)

`Validator.validate(arena, raw, diagnostics) ValidateError!ValidatedModule`.
Iterative with explicit control/operand-type stacks; control nesting is capped
at 4096 (`NestingTooDeep`, function frame included). Output:

```zig
pub const ValidatedModule = struct {
    funcs: []const ValidatedFn,
    globals: []const ValidatedGlobal,       // defined: type + init []const ConstOp
    elem_offsets: []const ?[]const ConstOp, // active segments only; null otherwise
    data_offsets: []const ?[]const ConstOp, // active segments only; null otherwise
    elem_inits: []const []const ElemExpr,   // per segment: null_ref | func(i) | global_get
    global_types: []const GlobalType,       // all globals, imports first
    func_types: []const FuncType,           // all functions, imports first
    table_types: []const TableType,
    memory_types: []const MemoryType,
    elem_types: []const Valtype,
    data_count: u32,
    import_func_count: u32,
    has_memory: bool,
    has_table: bool,
};

pub const ValidatedFn = struct {
    code: []const Instr,
    targets: []const Target,     // branch targets referenced by index
    br_table: []const u32,       // flattened arm target indices
    local_count: u32,            // params + declared locals
    max_stack: u32,              // peak operand height above locals
    body_offset: u32,            // module byte offset of first body opcode
    param_count: u32,
    result_count: u32,
};

pub const Target = struct { pc: u32, height: u32, arity: u32 };
pub const Instr = struct { op: Op, offset: u32, imm: Imm };
pub const Imm = union(enum) {
    none, idx: u32, target: u32, block: BlockSig, memarg: MemArg,
    i32: i32, i64: i64, f32: u32, f64: u64, // float consts as raw bits
    br_table: struct { start: u32, count: u32, default: u32 },
    call_indirect: struct { type_index: u32, table_index: u32 },
    misc: struct { a: u32, b: u32 }, // memory.init/copy/fill, table.init/copy/grow/fill
};
pub const Op = enum(u16) { /* one tag per core + in-scope instr; misc 0xFC prefixed flattened */ };
pub const MemArg = struct { offset: u32, alignment: u32 }; // alignment is log2, validated <= natural
```

`Target.height` is operand-stack height relative to the frame's operand base
(`frame.base + frame.local_count + height`); `arity` is the label's value count
copied down on the branch. Every function starts with a function-label target:
`pc = fn.code.len`, `height = 0`, `arity = result_count`; the validator
initializes it at pc 0 and fills it in at the final `end` (the instruction
after `end` is `code.len`), and the interpreter returns when
`pc >= fn.code.len`. Target `pc` values are instruction indices. A block label
lands on the instruction after its matching `end` with `arity = block results`;
a loop label lands on its first body instruction with `height` equal to the
stack height before its params and `arity = loop params`. `br`/`br_if` carry a
`target` index; `br_table` stores arm target indices in
`br_table[start..start+count]` (each an index into `targets`) plus a `default`
target index. `if`'s `target` is the false path: the first instruction of the
else body, or the instruction after `end` when there is no else (the validator
creates a separate false-path target with `arity = block params` and a label
target with `arity = block results`); `else`'s `target` is after its matching
`end`. `return` needs no target: it copies `result_count` down to `frame.base`.
`block`, `loop`, `nop`, and `end` have `none` immediates and execute as no-ops
(they cost fuel). `call`'s `idx` is the instance function index space (imports
first).

Locals: params occupy `[0, param_count)`, declared locals follow grouped by
type; runtime zero-fills `[param_count, local_count)`.

Validation includes: type stack and control stack per spec 2.0, block types
(empty, single valtype, or type index), multi-value, `select` typed/untyped,
`br_table` label type agreement, `call_indirect` type index and table index,
memarg alignment and offset fit `u32` (Core 2.0 has no multi-memory flag;
flags 0x80 and up are `BadMemArg`), `memory.size`/`memory.grow` and the bulk
memory reserved memory-index bytes take a single zero byte (not a u32 LEB),
local/global/table/memory/data/elem bounds, constant expression restrictions
(const, `global.get` of imported
immutable global, extended-const add/sub/mul for i32/i64, `ref.null func`,
`ref.func`), limits min<=max, at most one memory (`MultipleMemories`), at most
one table (`MultiTableUnsupported`), funcref only (`ExternRefUnsupported`), and
rejection of every out-of-scope opcode from the decoder's prefix table.
`call_indirect` overlong table/type LEB encodings and table indices in
`table.*` are accepted (unsigned LEB up to the spec max byte count) and
normalized. `memory.init`, `memory.copy`, and `memory.fill` reserved
memory-index bytes are literal 0x00 bytes, so an overlong zero is rejected.

`ConstOp = union(enum) { i32: i32, i64: i64, f32: f32, f64: f64,
global_get: u32, i32_add, i32_sub, i32_mul, i64_add, i64_sub, i64_mul,
ref_null, ref_func: u32 }`; `ElemExpr = union(enum) { null_ref, func: u32, global_get: u32 }`.
`Module.compile` allocates shared immutable backing for the arena and an atomic
reference count. Each `Module` value exposes `bytes`, `raw`, `validated`, and
`func_names` views into that backing. The name section supplies `func_names`;
duplicate or invalid subsections are ignored. `Module.deinit` releases the
backing after the last Module or Core reference drops.

## Instance and runtime (`Instance.zig`, `interpreter.zig`, `numeric.zig`)

`Instance` retains its Module's compiled backing and owns only the execution
stacks (`values`, `frames`), caller-visible state (`trap_info`, `exit_code`),
and a reference to a heap-allocated, stable `Core`. The Core owns a `Module`
value and every other runtime resource: `gpa`, `limits`,
`refs`/`external_refs`, `fuel_remaining`, the function/global/table index-space
arrays, `funcrefs`, `data_dropped`, `elem_dropped`, `retained_imports`, and the
defined memory/tables/globals.
`Instance` values are returned and stored by value, so owned funcref handles
point at the stable `Core` and its `funcrefs` slice, not at the `Instance`:

```zig
pub const Core = struct {
    id: u64,       // nonzero process-wide instance identity
    module: Module, // retains shared immutable compiled backing
    gpa: Allocator,
    limits: Limits,
    fuel_remaining: u64,
    memory_ptr: ?*Memory,
    tables: []*Table,
    globals: []*Global,
    funcs: []FuncEntry,
    funcrefs: []Funcref.Obj,       // one Obj per function index; handles point here
    data_dropped: []bool,
    elem_dropped: []bool,
    retained_imports: std.ArrayList(*Core) = .empty, // imported provider Cores
    refs: u32 = 1,                 // total references (internal + external)
    external_refs: u32 = 1,        // roots: the Instance plus host-owned tables/globals
    destroying: bool = false,      // ignore retain/release during teardown
    // GC bookkeeping: gc_prev/gc_next live-core list, gc_mark, gc_pending_next, gc_collecting
    pub fn retainRef(self: *Core) void;      // internal edge: refs += 1 (no-op if destroying)
    pub fn retainExternal(self: *Core) void; // root: refs += 1, external_refs += 1
    pub fn releaseRef(self: *Core) void;     // internal release; destroy at refs == 0
    pub fn releaseExternal(self: *Core) void; // root release; may run cycle collection
    pub fn resolveFunc(self: *Core, index: u32) ?Resolved;
    pub fn of(ref: FuncRef) *Core;
    pub fn funcRef(self: *Core, index: u32) ?FuncRef;
    pub fn elemRef(self: *Core, expr: ElemExpr) ?FuncRef;
    // destroy() (private) frees defined resources, retained imports, arrays,
    // funcrefs, releases the Module, unregisters from live_cores, then self
};
```

`Core` is reference counted from the initial spawn reference plus one
reference for every table or global (owned by another Core, or host-created)
that stores one of its owned handles, and one for every imported provider Core
in `retained_imports`. The initial Instance reference starts as an external
root (`refs = 1`, `external_refs = 1`); a host-created table or global stores
handles with `external = true`, while a Core-owned table/global or an imported
provider uses `external = false`. `retainRef`/`releaseRef` and
`retainExternal`/`releaseExternal` are wired into `Funcref.Ops` as `core_ops`
(`coreRetainOpaque`/`coreReleaseOpaque`), which each `Funcref.Obj` points at;
retain/release are no-ops once `destroying` is set. `retained_imports` holds
provider Cores retained during `linkImports` for imported tables, globals, and
memories whose `owner` is non-null and not this Core, and for `wasm_func`
targets. `destroy` sets `destroying`, deinits and destroys defined globals,
memory, and tables (their deinits release handles from other Cores), releases
each `retained_imports` entry with `releaseRef` and deinits the list, frees the
index-space arrays and dropped flags, frees `funcrefs`, releases its retained
`Module`, unregisters the Core from `live_cores`, then destroys the Core.
Execution stacks are not in the Core and are freed by `Instance.deinit`.
Spawn retains the Module's existing compiled backing. Teardown never compiles
or allocates, including when escaped handles keep a failed spawn alive.

Cycle collection: every completed Core is registered in the thread-local
`live_cores` list when spawn reaches `core_ready`. Independent instance graphs
can run on independent host threads. A linked Core graph and its runtime
memory, tables, and globals stay on one thread. One immutable Module can retain
and release its atomic backing references from concurrent spawns. A Core with
`external_refs > 0` is a root; reachability follows internal edges --
`retained_imports` and foreign owned handles stored in the Core's defined
tables and funcref globals. A release that leaves `refs` at 0 destroys the
Core, or defers that to the collector while guest code runs, because stack
slots hold uncounted references. A release that leaves `refs > 0` and
`external_refs == 0` schedules a collection: the dropped reference may be the
last edge into a cycle. A Core with a live Instance is a root, so releasing an
edge to it never scans. `Funcref.hold` and `unhold` defer a scheduled
collection to the outermost `unhold`, which runs it once. `Core.destroy`,
`Table.deinit`, `Table.fill`, `Table.copyFrom`, `Instance.deinit`, `spawn`, and
guest execution hold, so the collector never sees a stale table entry or a
partly destroyed Core. `collectUnreachable` has four steps: mark from all
`external_refs > 0` roots, mark unreachable Cores `gc_collecting`, clear edges
among collected Cores
(drop collected targets from `retained_imports`, zero table entries and
funcref global slots pointing at collected Cores) so teardown deinit never
touches freed memory, then call `destroy` on each collected Core. This
collects unreachable cycles such as two instances that import each other's
functions or shared tables while no external root (live Instance or host-owned
table/global handle) reaches either one.

Execution lifetime: stack slots and frames borrow their Cores. A thread-local
execution depth defers zero-reference destruction and cycle collection until
the outermost call finishes. The returning Instance retains each funcref in
Results. That Instance releases the previous generation after entering its
next call and during deinit. Execution deferral keeps those handles valid while
the next call consumes them through arguments, callbacks, or a trap. Calls on
unrelated Instances do not affect Results. Store a funcref in a Table or Global
for ownership beyond the returning Instance's next call or deinit. The exit
collection runs only if the call left a Core with no external reference.

The `Instance` fields visible to the interpreter:

```zig
gpa: Allocator, module: *const Module, limits: Limits,
memory_ptr: ?*Memory,            // defined or imported; cap = min(decl, limits.max_pages)
tables: []*Table,                // defined allocated and owned by Core, imported borrowed
globals: []*Global,              // defined allocated and owned by Core, imported borrowed
funcs: []FuncEntry,              // instance function index space
data_dropped: []bool, elem_dropped: []bool,
values: []u64, sp: u32,          // unified locals + operand stack, len == limits.max_values
frames: []Frame, fp: u32,        // len == limits.max_call_depth
trap_info: TrapInfo, exit_code: ?u32,
core: *Core, funcrefs: []Funcref.Obj,
```

`Instance.fuel()` returns `core.fuel_remaining`; fuel is not duplicated on the
`Instance`. `Instance` fields mirror the Core's resources for the interpreter,
but every cross-instance lookup uses the frame's `Core`.

`FuncEntry = union(enum) { host: HostBinding, wasm: u32, foreign: Foreign }`:
`HostBinding = struct { function: HostFn, context: ?*anyopaque, type_index: u32, offset: u32 }`.
`wasm` is an index into `ValidatedModule.funcs`. `Foreign = struct { core: *Core,
func_index: u32 }` is a function imported from another live instance (or from
its own provider's index space). Imported functions are entries
`[0, import_func_count)`, defined wasm functions follow.

`Core.resolveFunc(index)` follows `.foreign` chains to the ultimate
`.host` or `.wasm` entry (chain cap 1024, acyclic by construction) and returns
`Resolved = union(enum) { host: HostResolved, wasm: WasmResolved }` carrying
the owning `Core`, the `HostBinding` or validated indices, and the resolved
`FuncType`. `HostResolved` also carries the ultimate owner's function index.
`Frame = struct { inst: *Core, vfn: *const ValidatedFn, pc: u32,
base: u32, local_count: u32, func: u32 }`: `inst` is the owning instance's
core; `vfn` is the validated body resolved when the frame is pushed; `func` is
that core's function index, kept for `TrapInfo`. Every frame resolves memory,
tables, globals, functions, limits, and fuel through `frame.inst`, so a
cross-instance function or `call_indirect` callee runs with its own instance's
resources and limits on the caller's stack, and the interpreter fetches
`frame.vfn` without re-walking the `.foreign` chain on every instruction.

Spawn order: resolve imports in module order with spec matching rules (exact
kind; func arity/types; global valtype+mutability; memory/table limits
compatible with declared min/max); build function/global/memory/table index
spaces; allocate `funcrefs` (`Funcref.Obj{ instance = core, func_index = i,
ops = &core_ops }` for every function index); initialize defined globals with
`Global.initSlot(valtype, mutability, core, slot)` (raw slot so owned handles
from `ref.func` and imported funcref globals survive, and foreign handles are
retained); allocate defined memory at initial pages (zeroed) and defined
tables at initial size (zero handles), setting `memory.owner = core` and
`table.owner = core`; apply active
element then data segments (out-of-bounds -> `TableOutOfBounds`/
`MemoryOutOfBounds` with `Diagnostics`); drop each active or declarative segment as it is applied; allocate
`values`/`frames` stack buffers; run `start` if present. Limits: initial
pages/elements above the cap -> `MemoryLimitExceeded`/`TableLimitExceeded`.
Imported memory or table whose current size exceeds the instance cap is the
same error. Imported memory/tables/globals keep their existing `owner`;
host-created objects have `owner = null`. `linkImports` retains the provider
Core for an imported table, global, or memory whose `owner` is non-null and is
not this Core, and for a `wasm_func` target (`retainImportCore`; self is
skipped), appending it to `retained_imports`; those references are released
by `Core.destroy` or by early spawn-failure cleanup. A wasm function import is
checked at link time: its provider `Core` must be non-null and its
`func_types[func_index]` must equal the importer's declared type
(`ImportTypeMismatch` otherwise); host imports must fit `max_results` in
params and results.

Spawn failure and Core release: allocations made before spawn succeeds are
tracked in `SpawnState`. Early failures occur before `core_ready`, resource
publication, and Core registration. They free owned resources and release the
retained Module directly in `cleanupSpawnFailure`. No handle from this Core
can escape to an external table or global before that point. Later cleanup
frees the execution stacks and releases the spawn Instance's external Core
reference. Any escaped table, global, or provider reference keeps the Core and
its compiled backing alive. Final release or cycle collection destroys it.
There is no Zombie object, retained-table scan, or `Table.retain` hook.

`Instance.deinit` frees the value and frame stacks, then releases its external
Core reference. The caller can deinit its Module immediately after successful
or failed spawn. Neither path allocates or depends on caller Module storage.

Call convention (shared stack): `Instance.callFunc` looks up the `FuncRef` and
calls `Instance.callRef`. `callRef` resolves the function through its owning
Core, validates args against that `FuncType`, encodes them with `Value.encode`,
and pushes them at `values[0..argc)`
(asserts the stack is empty at entry). A wasm callee is entered via
`pushResolvedWasmFrame`: `base = sp - param_count`, traps
`CallDepthExhausted` if `fp >= frames.len` or `fp >= owner.limits.max_call_depth`,
traps `OperandStackExhausted` if
`base + local_count + max_stack > values.len` or
`> owner.limits.max_values`, zero-fills `[sp, base+local_count)`, sets
`sp = base + local_count`, pushes
`Frame{ inst = owner, vfn, func, pc = 0, base, local_count }`. The root's
stacks are sized by the root's `Limits.max_values`/`max_call_depth`, while a
cross-instance callee's own `Limits` are enforced on top of that capacity.
Host callees run via `invokeTopLevelHost` / `invokeHostIn` (below). Return
copies the top `result_count` slots down to `frame.base`, pops the frame, sets
`sp = base + result_count`; at `fp == 0` the root collects
`values[0..result_count]` into `Results` via `Valtype.decode`. The returning
Instance retains funcref result owners until its next call or deinit. After
any call or trap `abort()` resets `fp` and `sp` to zero. Branch execution uses
`Target`:
copy the top `arity` slots to `base + local_count + height`, set `sp`, set
`pc`. `else` jumps to its target past `end`. `call` uses `owner.resolveFunc`
and `enterCallResolved`; a `.host` resolved entry runs immediately and writes
results back at the argument base.

`call_indirect` (in the interpreter) reads the table index, pops the i32
element, traps `UndefinedElement` if out of bounds, `UninitializedElement` for
null, then takes the owner `Core` from `Obj.instance` and the index from
`Obj.func_index`. It resolves through `resolveFunc`, checks
`actual.eql(caller.module.raw.types[type_index])` and traps
`IndirectCallTypeMismatch` on mismatch, then `enterCallResolved` runs the
function (a wasm frame is owned by the table entry's instance, not the
caller). This is what lets a table be shared between instances. The caller's
`Table.get` returns a borrowed `FuncRef`; the table holds the reference count.

Slot encoding: `u64` untyped, types statically known from validation. i32/f32
live in the low 32 bits zero-extended; i64/f64 full width; funcref slots hold
`Funcref` handles. `0` is null so zero-initialization is valid for every type.
Conversion to/from `Value` happens only at host/export boundaries using the
declared `FuncType`.

Runtime growth caps: memory and table growth enforce the imported or defined
object's own cap together with the executing core's limits.
`memory.grow` computes `min(memory.max_pages, owner.limits.max_pages,
max_memory_pages)` before calling `Memory.grow`; `table.grow` computes
`min(table.max_elements, owner.limits.max_table_elements)` before calling
`Table.grow`, then fills the new entries with the init operand (retaining
handles through `Table.fill`). A cap check happens before any allocation;
growth returns -1 (i32) at the cap or on allocation failure. A zero delta
returns the current size without applying the executing core's cap. Another
instance can grow a shared object beyond that cap.

Fuel: `interpreter.run` checks `frame.inst.fuel_remaining == 0` before every
instruction and traps `FuelExhausted` with the current frame's function and
instruction offset; it otherwise decrements `frame.inst.fuel_remaining` by 1
before dispatch. Each frame spends its own owning Core's fuel, so a call into
another instance charges that instance's fuel on its own instructions and
leaves the caller's fuel for the caller's instructions. Every instruction
costs 1, including control markers; a host call costs 1 (the `call`), not host
work. Deterministic and observable through `Instance.fuel()`. The per-block
`cost` fallback in `ValidatedFn` is not implemented because the synthetic
measurement in `bench/fuel.zig` (method in `bench/README.md`, numbers in
[results/bench-20261226.md](results/bench-20261226.md)) stayed far below the
10% threshold (default run +0.75% to +0.98%, repeated `--count=5` medians
-0.15% and -1.47%). The testingx harness reports the `With` and `Without`
bodies as separate benchmarks rather than paired samples in one timed loop,
so a single run is noisy; use `--count=N` and `benchstat` before reading a
percent. The earlier ReleaseFast interpreter measurements in
[results/perf-20261226.md](results/perf-20261226.md) (300-347 MIPS,
2.88-3.33 ns/instr after caching `vfn` and passing `*const Instr`) are a
historical pre-testingx harness record and do not change that decision; the
current recorded run measured 285.57-324.79 MIPS, 3.079-3.502 ns/instr
([results/bench-20261226.md](results/bench-20261226.md)). Re-measure the real
interpreter on the same fixtures before adding per-block costs if a median
ever clears 10%.

NaN and float semantics: all NaN-producing arithmetic, `sqrt`, `min`, `max`,
`nearest`, `ceil`, `floor`, `trunc`, `promote`, `demote` return canonical NaN
(f32 `0x7FC00000`, f64 `0x7FF8000000000000`). `abs`, `neg`, `copysign` operate
on raw bits and preserve payload; consts, loads, stores, locals, globals, and
`select` preserve bits. `min`/`max` implement spec NaN and -0/+0 rules
explicitly (not Zig `@min`/`@max`); `nearest` is ties-to-even (not `@round`);
comparisons follow IEEE (`ne` true on NaN). Trapping truncations trap
`InvalidConversionToInteger` on NaN or out-of-range; saturating variants
saturate. Integer div/rem precheck zero (`IntegerDivideByZero`) and
`INT_MIN / -1` (`IntegerOverflow`); shifts mask the count mod 32/64;
arithmetic wraps. Numeric ops live in `numeric.zig` as pure functions on bits
so they are tested without the interpreter.

A nested host trap records the current frame's instance ID, function, and call
instruction offset. A direct host trap records the resolved import's instance
ID, function, and declaration offset. A host that leaves any declared result
slot unwritten (`!Call.complete()`, below) is `HostTrap` with the same trap
info. A host `requestExit` sets the root's `exit_code`; the interpreter stops
at the next loop check (unwinding all frames is done by `Instance.abort()`
after `run`), and `Instance.callFunc` returns `error.Exit`. A trap in the
start function during spawn propagates all `trap_info` fields into
`Diagnostics`.

## Memory, Table, Global

```zig
Memory = struct { bytes: []u8, pages: u32, max_pages: u32, owner: ?*anyopaque = null, gpa: Allocator,
    pub fn init(gpa, pages, max_pages) error{OutOfMemory}!Memory;
    pub fn deinit(self: *Memory) void;
    pub fn sizePages(self: *const Memory) u32;
    pub fn read(self: *const Memory, offset: u32, len: u32) error{MemoryOutOfBounds}![]const u8;
    pub fn write(self: *Memory, offset: u32, data: []const u8) error{MemoryOutOfBounds}!void;
    pub fn grow(self: *Memory, delta: u32) i32; // returns old pages or -1
};
Table = struct { entries: []u64, max_elements: u32, owner: ?*anyopaque = null, gpa: Allocator,
    pub fn init(gpa, initial_size, max_elements) error{OutOfMemory}!Table;
    pub fn deinit(self: *Table) void; // releases tracked handles
    pub fn size(self: *const Table) u32;
    pub fn get(self: *const Table, i: u32) error{TableOutOfBounds}!u64;
    pub fn set(self: *Table, i: u32, val: u64) error{TableOutOfBounds}!void;
    pub fn grow(self: *Table, delta: u32) i32;
    pub fn fill(self: *Table, start: u32, val: u64, count: u32) error{TableOutOfBounds}!void;
    pub fn copy(self: *Table, dst: u32, src: u32, count: u32) error{TableOutOfBounds}!void;
    pub fn copyFrom(dest: *Table, src: *const Table, dst: u32, src_off: u32, count: u32) error{TableOutOfBounds}!void;
};
Global = struct { valtype: Valtype, mutability: Mutability, slot: u64, owner: ?*anyopaque = null,
    pub fn init(valtype: Valtype, mutability: Mutability, value: Value) Global;
    pub fn initSlot(valtype: Valtype, mutability: Mutability, owner: ?*anyopaque, slot: u64) Global;
    pub fn deinit(self: *Global) void; // releases a tracked handle
    pub fn getSlot(self: *const Global) u64;
    pub fn setSlot(self: *Global, slot: u64) void; // retain new before release old
    pub fn getValue(self: *const Global) Value;
    pub fn setValue(self: *Global, value: Value) error{TypeMismatch, ImmutableGlobal}!void;
    // encodeValue/decodeValue helpers
};
```

`Memory` starts at `pages` and grows only through `grow`: `new = pages + delta`
checked against `max_pages`, realloc via `gpa`, zero new pages; allocation
failure returns -1 and leaves memory intact. `max_pages` is the operational
cap after applying Limits. `declared_max` preserves the module's declared
maximum for import matching. Host-created memory uses its init maximum for
both fields. Bounds checks use `u64` math
before slicing. Slices returned by `read`/`write` are invalidated by a later
`grow` (documented). `read`/`write` return the same `MemoryOutOfBounds` name as
the trap. `owner` is the creating `Core` for instance-defined memory, null for
host-created memory (`Memory.init`), and preserved as-is when imported; an
importer retains that provider Core through `retained_imports` (self skipped),
and `Core.destroy` deinits and destroys the defined memory. The interpreter
additionally caps `memory.grow` by the owning instance's `Limits.max_pages`
and the 2.0 maximum (see runtime growth caps).

`Table.entries` are `[]u64` `Funcref` handles: zero is null, non-zero entries
name their owning instance, so any instance can `call_indirect` through a shared
table. `get`, `set`, and `fill` take and return `?FuncRef`. `max_elements` is the
operational growth cap. `declared_max` preserves the declared import maximum
independently. `owner` is the creating `Core`
for instance-defined tables, is preserved when a table is imported, and is
null for host-created tables. `tracks(handle)` is true for a non-null
handle whose owning Core differs from `self.owner`, or for any non-null handle
when `owner` is null; only tracked handles are
retained/released, so a table never retains its own Core (no cycle). The
`external` flag passed to `Funcref.retain`/`release` is `self.owner == null`:
host-owned tables count as external roots, Core-owned tables retain internal
edges. Every mutation keeps the reference count exact:

- `set`: retain the new tracked handle first, store it, then release the old
  tracked handle (re-storing the same handle balances to zero net).
- `fill`: retain every new occurrence before releasing any old occurrence, so
  filling a range with a handle already in it cannot drop the last reference.
- `copy`/`copyFrom`: check both ranges first, retain every source handle
  (through the destination's tracking rule) before releasing any destination
  handle; `copyFrom` is used for cross-table `table.copy`, and overlapping or
  identical ranges are safe.
- `grow`: extends `entries` with nulls (no references); `deinit` releases every
  tracked handle still stored.
- `get` returns the `FuncRef` without touching references; the caller (e.g.
  `table.get`, `call_indirect`) reads within a live table.

`Global` stores one raw `u64` slot and has the same `owner`/tracking rules:
`init(valtype, mutability, value)` creates a host global (`owner = null`)
encoding `value` and retains a funcref in it; `initSlot(valtype, mutability, owner, slot)` creates a global
with a known owner and raw slot, retaining a foreign owned handle in that slot
(defined globals use this with their Core as owner). Its `external` flag is
`self.owner == null` (host globals are roots; defined globals are internal
edges). `setSlot` retains the new tracked handle before releasing the old one,
so storing the same handle is safe; `deinit` releases a still-stored tracked
handle and invalidates the global (host globals must call it; Core.destroy
calls it for defined globals).
The interpreter uses `getSlot`/`setSlot` without decoding, which preserves
owned funcref handles across `global.get`/`global.set` and lets an element
segment copy a global's handle via `Core.elemRef`. The host uses
`getValue`/`setValue`, which carry the same `FuncRef`: `getValue` returns it
borrowed, and `setValue` goes through `setSlot`. `setValue` rejects `ImmutableGlobal`
and `TypeMismatch`; `init` asserts the initial value's valtype matches.
`memory.init`/`table.init` respect dropped flags; `data.drop`/`elem.drop` set
them; passive segment bytes come from `Module` raw data, element entries from
`ValidatedModule`/`Core.elemRef`.

## Host calls and imports

```zig
pub const HostFn = *const fn (call: *Call) Trap!void;
pub const Import = struct {
    module: []const u8, name: []const u8,
    func: ?HostFn = null, context: ?*anyopaque = null, wasm_func: ?FuncRef = null,
    global: ?*Global = null, memory: ?*Memory = null, table: ?*Table = null,
};
pub const Imports = []const Import;
Call = struct {
    func_type: *const FuncType, arg_values: []const Value, result_values: [max_results]Value,
    result_len: u8, written: u32, mem: ?*Memory, ctx: ?*anyopaque, exit_slot: ?*?u32,
    pub fn init(func_type: *const FuncType, args_slice: []const Value,
        mem: ?*Memory, ctx: ?*anyopaque, exit_slot: ?*?u32) Call; // seeds zero/null results
    // arg/args/paramCount/paramType/resultCount/resultType
    pub fn setResult(self: *Call, i: u32, value: Value) void; // sets written bit i; raises result_len
    pub fn complete(self: *const Call) bool; // all declared result bits set (true for 0 results)
    pub fn results(self: *const Call) []const Value; // written prefix: result_values[0..result_len]
    pub fn memory(self: *const Call) ?*Memory;
    pub fn context(self: *const Call, comptime T: type) *T;
    pub fn requestExit(self: *Call, code: u32) void;
};
```

Exactly one binding field must be non-null (`InvalidImportBinding`); duplicate
bindings for one `(module, name)` are `DuplicateImport`; unused bindings are
ignored. `context` is auxiliary and does not count as a binding. For a
`.func` import, the binding is either `func` (a host function, checked against
`max_results`) or `wasm_func` (a `FuncRef` from the provider; the importer compares the
provider's actual `FuncType` with its declared type at link time and stores a
`.foreign` entry; the importer retains the provider Core in
`retained_imports` unless it is self). Imported tables, globals, and memories
likewise retain a non-self provider `owner` Core. `Call.init` takes the
resolved function type, the decoded argument `Value`s, the owner's memory, the
host context, and the root's `exit_slot` (`&inst.exit_code`). Host funcs run
synchronously on the interpreter's host stack. A host func may call another
`Instance` (cross-instance linking). A call to the instance that is running it
returns `error.ReentrantCall` before any state changes. `Call.memory()` is the provider's memory
(null when the instance has no memory); WASI handles that by returning
`errno.FAULT`. `Call.init` seeds the result buffer with type-correct
zero/null defaults so an unwritten slot never exposes an undefined `Value`
tag; `setResult(i, ...)` marks bit `i` in the 32-bit `written` mask and raises
`result_len` to cover the highest written slot; `results()` returns the
written prefix `result_values[0..result_len]`; `complete()` is true only when
every declared result bit is set (always true for zero results). After the
host returns, both `invokeHostIn` and `invokeTopLevelHost` check
`view.complete()` and return `HostTrap` when any declared result was left
unwritten (including a gap, even though seeded zero values make the slice safe
to inspect). Then results are written with `Value.encode` into the
caller's stack at `base`. A wasm
function import does not call `Instance.callFunc` at all: the interpreter
pushes a frame owned by the provider `Core` on the shared stack (see `call`
and `call_indirect` above).

## WASI preview1 (`wasm-wasi`)

`abi.zig` holds wasm32 snapshot-preview1 constants, guest-layout types, and
wire encoding helpers (all pointers/lengths fixed-width 32-bit, little-endian).
`Capabilities` owns args, env, fd table, preopen entries, the deterministic
default PRNG/clock seeds, and an optional bound `std.Io`. One `Capabilities` per
instance; `Preview1` is a thin import table referencing it.

```zig
Capabilities.init(gpa: Allocator) !Capabilities;              // pure, no host I/O
Capabilities.initIo(gpa: Allocator, io: std.Io) !Capabilities; // std.Io convenience
Capabilities.deinit(self: *Capabilities) void;
Capabilities.bindIo(self: *Capabilities, io: std.Io) void;
Capabilities.addPreopen(self: *Capabilities, path: []const u8, access: Access) !void;
Capabilities.setArgs(self: *Capabilities, argv: []const []const u8) !void;
Capabilities.setEnv(self: *Capabilities, env: []const []const u8) !void; // "K=V"
Capabilities.setRandomSeed(self: *Capabilities, seed: u64) void;
Capabilities.setClock(self: *Capabilities, ns: i64) void;
Capabilities.max_fds: usize = 4096; // descriptor-table and preopen cap
Access = struct { read: bool = false, write: bool = false };
Preview1.init(caps: *Capabilities) Preview1;
Preview1.imports(self: *Preview1) wasm.Imports; // all 45 wasi_snapshot_preview1 names
```

`imports()` returns a slice into `Preview1` (valid while `Preview1` lives),
each entry `.module = "wasi_snapshot_preview1"`, `.func = &fn`, `.context =
self`; host funcs reach caps via `call.context(*Preview1)`. Functions that
need host I/O (`fd_*`, `path_*`, stdio, `poll_oneoff` sleeping) require
`bindIo`/`initIo`; without it they return `errno.NOSYS` (arg/env/prestat/clock/
random work without Io). `initIo` uses `Io` for files/stdio/clock/random;
`init(gpa)` without IO uses the seeded PRNG and fixed/stepped clock for
determinism. `addPreopen` copies the path; preopens map to fds starting at 3
after stdio 0/1/2. The descriptor table is capped at `max_fds` (4096): `addPreopen`
and `allocFd` return `ProcessFdQuotaExceeded` (MFILE) past it, and
`renumberFd` rejects targets at/above the cap or overflowing `u32` with `BadFd`.
Guest path bytes are validated (non-empty, relative, no `..` components, no
embedded NUL) and resolved confined to the preopen root: intermediate
components are opened without following symlinks (`SymLinkLoop` on a symlink),
and a followed leaf symlink is expanded manually with its target required to
stay relative and inside the preopen (depth-capped at 40). Unsupported
sockets return `OPNOTSUPP`. `poll_oneoff` blocks until the earliest due clock
subscription via `io.sleep` (requires `bindIo`; else `NOSYS`); non-clock
subscriptions are reported immediately as `ENOTSUP` without sleeping, and only
already-due clocks are emitted. Guest memory access goes through
`call.memory()`; an
out-of-bounds guest pointer traps `MemoryOutOfBounds` (core rule), while
syscall errors are returned as WASI `errno` written to guest memory.
`proc_exit` calls `call.requestExit(code)` and returns; the interpreter sees
`exit_code` set, `Instance.callFunc` returns `CallError.Exit`, and the
embedder reads `exitCode()`.

## WAST runner and acceptance

- Runner lives at `test/wast/` and is a dev-only executable built by
  `zig build wast -- <paths...>` / `just wast`. Files: `main.zig` (CLI, file
  discovery, skip list loading, per-file PASS/FAIL/SKIP output and totals),
  `runner.zig` (script execution, `spectest` and registered-module linking,
  value/trap matching, `wasm-tools` assembly, failure sink, skip parsing and
  auto-skip predicates), `script.zig` (typed WAST command parser over
  `sexpr.zig`, standalone with no `wasm` import; `cleanFloatToken` validates
  underscore placement in one left-to-right pass with a single exponent-state
  flip, so long numeric tokens scan linearly), and `sexpr.zig` (S-expression
  parser: atoms, strings, line/block comments, byte spans, post-order nodes;
  lists nest at most `max_depth = 1024` levels and deeper input fails with
  `error.NestingTooDeep` instead of overflowing the stack). It imports only
  `wasm` (no `wasm-wasi`, no `std.Io` in the library).
- The runner reads `.wast` files or directories, defaults to `test/testsuite/`,
  `test/spec/`, and `test/wast/fixtures/` when given no path, reads the skip list `docs/slop/wast-skip.txt` (one
  `path<TAB>reason` line for a whole file or `path:line<TAB>reason` for one
  top-level case that starts on that line, relative to `test/testsuite/` or to
  the repository root for the other two directories), and exits nonzero on any
  failure, printing per-file and total pass/fail/skip counts. `main.zig` also
  accepts `--filter=SUBSTR` and `--verbose`, and ignores one leading `--`
  argument so `just wast -- test/...` / `zig build wast -- -- test/...` style
  invocations still parse paths.
- A run with no failures can still fail on coverage. `Baseline.zig` compares each
  script with its exact pass and skip counts in `test/wast/expected.txt`. A run
  over every script also rejects a recorded script that did not run and a skip
  entry that skipped nothing. Any run that executes no script fails, so a
  `--filter` with a typo is an error.
- Text modules are assembled to binary by invoking `wasm-tools parse` through
  `std.process.run` (executable from `WASM_TOOLS` or `wasm-tools` on PATH;
  temp files under `TMPDIR` or `.zig-cache`, cleaned up on exit). wasm-tools
  comes from the dev shell; it is a runner dependency only, never a library
  dependency. Raw bidirectional-control code points in text modules are
  rewritten to `\u{...}` escapes before parsing so wasm-tools' confusing-unicode
  lint accepts `names.wast` without changing the decoded string. Binary modules
  go straight to `Module.compile`. `(module quote ...)` and text-malformed cases
  are auto-skipped (`commandAutoSkip`), as are `(input ...)`/`(output ...)`
  directives; the skip list still records quote cases explicitly.
- Directives: `module` (text/binary/quote/named/definition forms), `register`,
  `invoke`, `get`, `assert_return`, `assert_trap`, `assert_exhaustion`,
  `assert_invalid`, `assert_malformed`, `assert_unlinkable`,
  `assert_uninstantiable`. Expected return patterns include `nan:canonical`,
  `nan:arithmetic`, and `nan:0x...` bit patterns (and either forms); the runner
  compares raw f32/f64 bits. Trap strings map to `Trap` names; invalid vs
  malformed uses `CompileError` category; uninstantiable uses the trap outcome.
  `assert_unlinkable` requires one error: `UnknownImport` for "unknown import",
  and for "incompatible import type" `ImportKindMismatch` when the provider
  exports another kind, else `ImportTypeMismatch`. The runner binds any export
  with the imported name, whatever its kind, and leaves the decision to
  `Instance.spawn`. `spectest` is a registered instance like any other, built
  from `test/wast/spectest.wat`, which exports host functions again so that the
  library checks their types; module-to-module function imports bind
  through `Import.wasm_func` with the provider's `Instance.exportFunc`, so
  `Instance.spawn` checks the signature and cross-instance calls run on the
  shared stack. Skips are recorded, never deleted; the testsuite is a vendored
  corpus at `test/testsuite/` (see `THIRD_PARTY.md`) and is never edited.
- Observed full run (2026-12-29, commit `1bf1505`, `wasm-tools` 1.264.0 from the dev
  shell): 26075 passed, 0 failed, 2930 skipped across 303 files; 89 files run
  plus 214 file-skipped files; 0 failed files. `just wast
  test/testsuite/i32.wast`, `just wast -- test/testsuite/i32.wast`, and
  `zig build wast -- test/testsuite/i32.wast` all run the selected file.
- Zig acceptance: `test/acceptance/` holds three `wasm32-wasi` sources
  (`hello.zig`: hello world; `args_env_file.zig`: args + env + preopen file +
  stdout; `stdio.zig`: stdin/stdout through `File.Reader.init` and
  `File.Writer.init`, with `echo` and multi-iovec `vectors` modes) and one
  freestanding module with exported functions and zero imports, plus
  `check.zig` (comparison against native builds). The host runner is the
  showcase CLI `examples/run.zig` built with the `wasm`, `wasm-wasi`, and
  `cli` modules (the earlier `test/acceptance/run_wasm.zig` is removed);
  `check.zig` takes eight artifact paths: `hello_native`,
  `args_env_file_native`, `stdio_native`, `hello_wasm`, `args_env_file_wasm`,
  `stdio_wasm`, `freestanding_wasm`, and `run`. `check.zig` runs hello and
  args_env_file with sandboxed preopens, runs stdio cases with a stdin pipe
  and a 5-second read timeout (`stdio_echo` closes stdin; `stdin_vectors`
  writes 3 bytes into the first iovec and keeps stdin open), and exercises
  the freestanding exports directly. `zig build acceptance` cross-compiles
  guests with `wasm32-wasi`/`wasm32-freestanding` at `lime1`
  `-O ReleaseSmall`, builds the native counterparts, runs all of them, and
  prints `acceptance: 5/5 passed`.
- Showcase CLI and demo: `examples/run.zig` is a `wasm-run` CLI with two
  subcommands. `run` opens a `wasm32-wasi` command module with
  `Capabilities.initIo`, guest argv `[basename(module), ...guest args]`, guest
  env from `--env K=V` (empty by default), a read+write preopen per `--dir
  PATH` (same path string, resolved from the host cwd), and the
  `--fuel`/`--max-pages`/`--max-call-depth`/`--max-values`/
  `--max-table-elements` limits (defaults 100,000,000 / 4096 / 512 / 65536 /
  65536), then calls `_start`; `proc_exit` sets the exit status, a normal
  return is 0, and a trap prints `trap: <Name> (function <idx>, offset <off>)`
  to stderr and exits 1. A named function adds `(<name>)` after the index; a
  trap in another instance prints `instance <id>` before the function index.
  `call` binds one host import, `env.log(i32, i32) -> void` (prints
  `[guest] <bytes>` to stdout), calls the named export with
  parsed i32/i64/f32/f64 arguments, and prints `result: <valtype> <value>` (or
  `result[i]: ...`). Usage errors print usage to stderr and exit 2.
  `examples/plugin.zig` is the `wasm32-freestanding` guest (`env.log` import;
  `greet`, `add`, `spin` exports, entry disabled, `-rdynamic`) and
  `examples/escape.zig` is the `wasm32-wasi` guest that tries to open
  `../outside/secret.txt` and a `link/secret.txt` symlink to `../outside`
  inside its `scratch` preopen. `examples/demo.zig` is the native driver behind
  `zig build demo` / `just demo`: it makes a fresh `/tmp` sandbox per run with
  `scratch/`, an `outside/secret.txt` neighbor, and `scratch/link ->
  ../outside`, runs five checked beats, prints each command and child output
  with `PASS`/`FAIL`, and ends with `demo: 5/5 passed`. The beats: A runs
  `hello.wasm` (`hello, world`); B runs `args_env_file.wasm` with `--dir
  scratch --env WASM_ACCEPT_ENV=beta -- alpha` (`file=arg=alpha env=beta`); C
  runs `escape.wasm` under `--dir scratch` and expects both opens blocked and
  no `LEAK` or `classified-payload`; D calls `plugin.wasm add 2 3` and expects
  `[guest] hello from wasm` and `result: i64 5`; E calls `plugin.wasm spin`
  under `--fuel 500` and expects a nonzero exit with `trap: FuelExhausted`.
- Test plan: unit tests colocated in each file (`zig build test`), both module
  test binaries and the `test/fuzz/main.zig` helper test binary running through
  `baskingspot/testingx` v0.6.0's simple test runner (`--allow-empty-filter`
  plus passthrough args); fuzz smoke in `test` (300 iterations, the built-in
  exe runner); full mutation fuzzing in
  `test/fuzz/` (fixed-seed PRNG over a seed corpus plus random/truncated
  buffers; decode -> validate -> spawn -> call under fixed limits; only
  error/trap returns are acceptable; leak-checked under
  `std.testing.allocator`, with same-input determinism checks and
  `--iterations N`, `--seed N`, `--verbose`, `--no-leaks`); benchmark in
  `bench/` through testingx's Go-style benchmark engine: `bench/bench.zig`
  registers 11 benchmarks (NumericLoop, CallLoop, MemoryLoop, DispatchLoop,
  BulkLoop, Compile, Spawn, FuelAddWith, FuelAddWithout, FuelMulWith,
  FuelMulWithout) over fixtures embedded with `@embedFile`, with metrics
  `wasm_instr/op` and `sim_instr/op`; `bench/fuel.zig` is a helper carrying
  the synthetic fuel bodies' single-body `run`/`verify` entry points; the old
  `bench/main.zig` driver is gone. Recorded run:
  [results/bench-20261226.md](results/bench-20261226.md) (benchfmt output,
  285.57-324.79 MIPS, fuel overhead under threshold);
  [results/perf-20261226.md](results/perf-20261226.md) is a historical record
  from the pre-testingx harness (H1/H2 kept: 300-347 MIPS, 2.88-3.33 ns/instr
  on the five fixtures).

## Dependencies and dev tooling (`build.zig.zon`)

- `baskingspot/stdx` v0.11.0: not lazy. The `wasm` module imports it for UTF-8
  name validation (`stdx.utf8.validUpTo` in `Decoder.zig` and `Name.zig`), and
  a consumer resolves it through the `wasm` module rather than declaring it
  directly. The core still does no I/O, reads no clock, and takes no allocator
  except at instantiation.
- `baskingspot/testingx` v0.6.0: `.lazy = true`, developer-only. Provides the
  simple test runner the three test binaries run through, and the Go-style
  benchmark engine behind `just bench` (`testingx.addBench`).
- `baskingspot/cli` v0.4.0: `.lazy = true`, developer-only. `examples/run.zig`
  imports it for argument parsing (`cli.Args`, `cli.Option.is`/`isSwitch`,
  `takeValue`, `parse`); it is used by the showcase CLI, the acceptance driver,
  and `just demo`, and a consumer returns from `build.zig` before any dev step,
  so it stays out of a consumer's fetch graph.
- LEB128 decoders stay custom (`Decoder.zig` `Cursor.readU32`/`readU64`/
  `readSigned`, `Name.zig` `readLebU32`) because `stdx.wire` does not enforce
  Wasm's per-width byte cap; see Open-decision rationale.

## Build and dev steps (`build.zig`, `justfile`)

`build.zig` exports two modules: `wasm` (`src/root.zig`, importing
`baskingspot/stdx` v0.11.0) and `wasm-wasi` (`src/wasi/root.zig`, importing
`wasm`). If `b.pkg_hash.len != 0` (a consumer fetching the package) it returns
before declaring any dev step, so dev dependencies stay out of a consumer's
fetch graph; `testingx` and `cli` are loaded with `b.dependencyLazy` (null on
the first configure pass, fetched by the build runner and the script rerun).
Every step that needs `cli` (`examples/run.zig`, the acceptance run, and the
demo) stays inside `if (cli_dep) |dep| { ... }`; unwraps outside that block
would panic on the first configure pass.

- `test`: both module test binaries (`b.addTest` on the exported modules) and
  the fuzz helper tests (`b.addTest` on `test/fuzz/main.zig`) run through
  testingx's simple runner (`.{ .path = dep.path("src/runner.zig"),
  .mode = .simple }`) with `--allow-empty-filter` and `addPassthruArgs()`, so
  one filter can be forwarded to all three suites (`zig build test --
  --filter=Decoder`; test output is plain text on stderr), plus a bounded fuzz
  smoke run of the fuzz executable with `--iterations 300`; `test_step`
  depends on all four. `zig build test --summary all` reports 218 unit tests
  (170 + 46 + 2) and the fuzz summary. The fuzz smoke stays a built-in runner
  executable, not testingx.
- `wast`: builds `test/wast/main.zig` against the shared `wasm` module, runs it
  with cwd at the repo root and passthrough args (`zig build wast -- <paths>`,
  `just wast <paths>`).
- `acceptance`: builds the four `test/acceptance/` guests for wasm targets
  and the three WASI guests natively, builds `run` (`examples/run.zig` against
  the `wasm`, `wasm-wasi`, and `cli` modules) and `check`, and runs `check`
  with all eight artifact paths (`run` among them). The showcase guests
  `examples/escape.zig` and `examples/plugin.zig` are built by the same
  `build.zig` but wired into the demo, not acceptance.
- `demo`: builds `examples/demo.zig` natively, runs it with cwd at the repo
  root, and passes the `run` binary followed by the four guest artifacts
  (`hello`, `args_env_file`, `escape`, `plugin`) as positional arguments, in
  that order. stdio is inherited so the driver's per-beat sections and `PASS`
  lines show up in `zig build demo` / `just demo` output.
- `bench`: guarded by `b.lazyImport(@This(), "testingx")`, calls
  `testingx.addBench` with root `bench/bench.zig` and a dedicated `bench_mod`
  over `src/root.zig` at `.optimize = .fast` (importing `stdx` too). testingx
  builds the suite fast and keeps each imported module's optimize mode, so
  `-Doptimize` does not change what is measured; sharing the `mod` would time
  safety-checked code against fast baselines. It runs with cwd at the repo
  root and passthrough args (`just bench --benchtime=250ms --filter=Numeric`,
  `zig build bench -- --benchtime=8x --count=1`), emitting benchfmt rows
  compatible with `benchstat` and the `wasm_instr/op` / `sim_instr/op`
  metrics.
- `fuzz`: builds `test/fuzz/main.zig` with the shared module and the standard
  `-Doptimize` (Debug by default, safety checks on), runs with passthrough args
  (`just fuzz --iterations 10000`). The helper tests in the same file run in
  `test`; `just fuzz-x86` runs the 300-iteration Debug smoke for
  `-Dtarget=x86_64-linux -fqemu`, the target CI runs natively, with
  `qemu-user` from the dev shell.

`justfile` is the command interface: `just test`, `just wast [paths...]`,
`just acceptance`, `just demo`, `just bench [args...]`, `just bench-smoke`
(every benchmark in a short 8x pass, without measuring), `just fuzz
[args...]`, `just fuzz-x86`, `just lint` (ziglint, ziglint fmt --check, nix fmt
--ci, oxfmt --check, actionlint, zizmor, just --fmt --check), `just fmt`, and
`just ci` (`test wast acceptance demo bench-smoke lint`). The variadic recipes
pass arguments through `-- {{ ARGS }}`.

## Open-decision rationale (recorded)

- Decoded instructions over raw bytecode: validator already decodes every body;
  one decoder avoids divergence, gives direct `pc` and resolved targets, and
  removes per-execution LEB decoding. Trap offsets are preserved per `Instr`.
- Runtime-typed host ABI over comptime shims: imports are resolved at spawn
  from module bytes so signatures are not comptime-known; `Call` converts slots
  using the import's `FuncType`. WASI registers one uniform table.
- Shared untyped stack with per-frame `Core`: fits wasm's static typing,
  zero-copies args into callee locals, makes call depth/value caps simple
  bounded arrays, and lets cross-instance calls (`call`, `call_indirect`, and
  `Import.wasm_func`) run without re-entering `Instance.callFunc` or copying
  values between stacks.
- Owned funcref handles instead of instance-relative indices in tables:
  `Instance` values move and a table may be shared via import, so a slot needs
  to carry its owning instance. An aligned pointer into the stable `Core`.
  `funcrefs` slice is O(1) to encode and keeps the table entry at one `u64`.
  Host-facing values carry the same pointer as `FuncRef`. An index alone loses
  the owner: B can return A's function, and the host can pass it back to B.
- Reference-counted `Core` with cycle collection for shared handles and failed
  instantiations: a failed spawn or deinited instance may still have owned
  handles in a table or global the embedder keeps, and instances can import
  each other's functions/tables/memories in a cycle. Every table, global, and
  imported provider retains its Core (`retained_imports` for imported
  providers); host-owned tables/globals and the live Instance count as
  external roots, Core-owned objects and imported providers as internal edges,
  and self-owned handles skip the retain so a Core never retains itself.
  Failed spawns and `Instance.deinit` share the same allocation-free release
  path. Spawn retains the existing immutable compiled backing, so escaped
  handles never depend on caller Module storage or a teardown recompile.
  When a release leaves a Core with internal references only,
  `collectUnreachable` mark-and-sweeps unreachable cycles, clearing edges among
  collected Cores before destroying them. Deferred execution destruction and
  Instance-owned Results protect borrowed frames, stack handles, and returned
  funcrefs without per-slot refcounting. This replaces the earlier
  zombie/retained-table scan design and keeps the common spawn path free of
  table scans.
- `std.Io` convenience in v1: files, stdio, clock, and random all need host
  I/O; keeping pure `Capabilities` separate preserves deterministic tests and
  embedder control while `initIo`/`bindIo` gives the one-line path.
- Name section in v1: function names are cheap to parse from owned bytes and
  make `Diagnostics`/trap reports useful; trap info stays index+offset so the
  parser cannot affect runtime behavior.
- Custom LEB128 readers: `stdx.wire.Reader.readLeb128` accepts a redundant
  zero-padded tail past the width of the type, while the Wasm binary format
  rejects any encoding over the per-width byte cap (5 bytes for u32/s33, 10 for
  u64). The `Cursor` readers in `Decoder.zig` and `readLebU32` in `Name.zig`
  enforce the cap themselves and keep `BadLeb128` distinct from
  `UnexpectedEnd`, so diagnostics record the fatal byte offset.

## Worker file ownership

Each worker owned these paths exclusively during the build-out; no worker edits
another's file. All workers implemented against the exact declarations above.
First integration artifacts (embedding API): `src/trap.zig`, `src/Value.zig`,
`src/Funcref.zig`, `src/Import.zig`, `src/Call.zig`; other workers could write
against this contract before those landed. Changes to this contract go through
`docs/slop/architecture.md` first.

| Worker        | Owns                                                                                                                                           |
| ------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| decoder       | `src/RawModule.zig`, `src/Decoder.zig`                                                                                                         |
| validator     | `src/Instr.zig`, `src/Validated.zig`, `src/Validator.zig`                                                                                      |
| instance      | `src/Memory.zig`, `src/Table.zig`, `src/Global.zig`, `src/Funcref.zig`, `src/Instance.zig`                                                     |
| interpreter   | `src/numeric.zig`, `src/interpreter.zig`, `bench/fuel.zig`                                                                                     |
| embedding API | `src/root.zig`, `src/trap.zig`, `src/Value.zig`, `src/Import.zig`, `src/Call.zig`, `src/Module.zig`, `src/Name.zig`, `test/fuzz/`, `build.zig` |
| WASI host     | `src/wasi/root.zig`, `src/wasi/abi.zig`, `src/wasi/Capabilities.zig`, `src/wasi/Fd.zig`, `src/wasi/Preview1.zig`, `test/acceptance/`           |
| WAST runner   | `test/wast/{main,runner,script,sexpr}.zig`, `docs/slop/wast-skip.txt`, `docs/slop/wast-scope.md`, `justfile`, `test/testsuite/`                |
| benchmarks    | `bench/bench.zig`, `bench/fuel.zig`, `bench/fixtures/`, `bench/README.md`, `docs/slop/results/{bench,perf}-20261226.md`                        |
| showcase CLI  | `examples/{run,demo,plugin,escape}.zig`, `examples/README.md`                                                                                  |

`build.zig` owns all dev steps (`test`, `wast`, `acceptance`, `demo`, `bench`,
`fuzz`) as described above. `zig build test` must not depend on
`test/testsuite/` being present; `wast` may fail with a clear message if the
corpus is missing. `wasm` module sources never import `test/`, `std.Io` file
APIs, or `wasm-wasi`.
