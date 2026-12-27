# Architecture

Status: settled 2026-12-26. This is the internal contract that lets the decoder,
validator, instance, interpreter, embedding surface, WASI host, and WAST
runner be built in parallel. Where this file and the code disagree, the code is
wrong until this file changes on purpose. Scope and layering come from
[design.md](design.md); this file settles its open decisions.

## Decisions at a glance

- Public names: `Module`, `Instance`, `Limits`, `Imports`, `Call`, `Value`,
  `Results`, `Trap`, `TrapInfo`, `Diagnostics`, `Error`, `FuncType`, `Valtype`.
- Instruction representation: validator lowers each body to a decoded
  `[]const Instr` plus branch-target side tables, not raw bytecode.
- Stack: one shared untyped `[]u64` value/locals stack per instance; local
  slots first, then operand stack; frames are an explicit `[]Frame`.
- NaN: every NaN-producing float op canonicalizes to canonical NaN; bitwise
  ops (`abs`, `neg`, `copysign`) preserve payload; loads/stores/consts keep
  bits. Deterministic across hosts.
- Host imports: untyped `HostFn(*Call) Trap!void` + runtime signature from the
  module's import type; no per-import comptime shims.
- Fuel: per instruction in v1; switch to per-basic-block only if the benchmark
  in `bench/fuel.zig` shows >10% loop overhead.
- `std.Io` convenience for WASI ships in v1 (`Capabilities.initIo`/`bindIo`).
- Name section: function-name subsection parsed at compile; trap info itself
  stays `(function index, byte offset)`.

## Files and dependency direction

```
src/Trap.zig, Value.zig, Import.zig, Call.zig   (root contract types)
src/RawModule.zig, Decoder.zig                   -> RawModule (borrows bytes)
src/Instr.zig, Validated.zig, Validator.zig      -> ValidatedFn (owns Instr[])
src/Memory.zig, Table.zig, Global.zig            -> store objects
src/interpreter.zig, numeric.zig                 -> executes on *Instance
src/Instance.zig, Module.zig, root.zig           -> public surface
src/wasi/{root,Capabilities,Fd,Preview1}.zig     -> wasm-wasi module
test/wast/*, test/acceptance/*, bench/*        -> developer only
```

`wasm` never imports `wasm-wasi`. The decoder is section-level only and does not
decode function bodies; validator decodes and type-checks bodies once; the
interpreter never parses wasm binary bytes.

## Public API (module `wasm`, `src/root.zig`)

```zig
pub const Valtype = enum(u8) { i32, i64, f32, f64, funcref }; // 0x7F..0x70
pub const FuncType = struct { params: []const Valtype, results: []const Valtype };
pub const FuncRef = u32; // index in the instance function index space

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
Module.imports(self: *const Module) []const ImportDesc // module/name/kind/type
Instance.spawn(gpa: Allocator, module: *const Module, options: SpawnOptions) SpawnError!Instance
Instance.deinit(self: *Instance) void
Instance.call(self: *Instance, name: []const u8, args: anytype) CallError!Results
Instance.callValues(self: *Instance, name: []const u8, args: []const Value) CallError!Results
Instance.callFunc(self: *Instance, func_index: u32, args: []const Value) CallError!Results
Instance.funcIndex(self: *Instance, name: []const u8) ?u32
Instance.exportMemory(self: *Instance, name: []const u8) ?*Memory
Instance.exportGlobal(self: *Instance, name: []const u8) ?*Global
Instance.exportTable(self: *Instance, name: []const u8) ?*Table
Instance.memory(self: *Instance) ?*Memory // memory 0, exported or not
Instance.exitCode(self: *Instance) ?u32
Instance.trap(self: *const Instance) TrapInfo
Instance.fuel(self: *const Instance) u64
```

`Value.funcref` carries `?FuncRef`; `null` is `ref.null func`. It exists for
WAST `assert_return`/arguments and funcref globals; WASI and normal plugins use
the numeric tags. Externref is rejected by the validator.

`Instance.call` accepts a tuple of literals or `Value`s, or a `[]const Value`.
Comptime conversion: `Value` as-is, `comptime_int` -> `.i32` (compile error if
out of i32 range; write `@as(i64, x)` for i64), `comptime_float` -> `.f64`,
typed `i32/i64/f32/f64` -> matching tag, `FuncRef`/`?FuncRef` -> `.funcref`.
It then routes to `callValues`. Argument count/type mismatches return
`ArgumentCountMismatch`/`ArgumentTypeMismatch`; functions with >`max_results`
results return `TooManyResults`.

## Errors, diagnostics, traps

`CompileError = DecodeError || ValidateError || error{ OutOfMemory }`.
`SpawnError = LinkError || Trap || error{ OutOfMemory }`.
`CallError = Trap || error{ UnknownExport, ExportNotFunction,
ArgumentCountMismatch, ArgumentTypeMismatch, TooManyResults, Exit }`.

- `DecodeError`: `UnexpectedEnd, BadMagic, BadVersion, ComponentUnsupported,
  BadSectionOrder, DuplicateSection, SectionTooLarge, BadLeb128, BadValtype,
  BadFuncType, BadLimits, BadRefType, BadUtf8, BadElemKind, BadDataKind,
  BadOpcode, BadConstExpr, CodeSizeMismatch, TrailingBytes, TooManyLocals,
  SimdUnsupported, AtomicsUnsupported, ThreadsUnsupported, GcUnsupported,
  ExceptionsUnsupported, TailCallUnsupported, Memory64Unsupported`.
- `ValidateError`: `TypeMismatch, StackUnderflow, StackNotEmpty, UnknownType,
  UnknownFunc, UnknownTable, UnknownMemory, UnknownGlobal, UnknownLocal,
  UnknownLabel, UnknownDataSegment, UnknownElemSegment, ImmutableGlobal,
  BadAlignment, BadBlockType, BadConstExpr, ConstantOutOfRange,
  MultipleMemories, ExternRefUnsupported, NestingTooDeep`.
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
error; `ThreadsUnsupported` covers shared-memory limits and atomics.

`Diagnostics = struct { offset: u32 = 0, function: ?u32 = null, detail: ?[]const u8 = null }`.
`offset` is an absolute byte offset in the module bytes (0 when not applicable);
`function` is the module function index (imports counted) for body errors and
start traps; `detail` is a static string, never allocated. `Module.compile`
and `Instance.spawn` fill the caller-supplied `Diagnostics` on error.

`TrapInfo = struct { function: u32 = 0, offset: u32 = 0 }`. `offset` is the
absolute byte offset in the module bytes of the trapping `Instr`; a host trap
reports the `call` instruction's offset in the calling function. `Instance`
clears and sets `trap()` at every `call`/spawn. `CallError.Exit` is not a trap:
it means `requestExit` was called; `exitCode()` carries the code. If the start
function exits during `spawn`, spawn returns the initialized `Instance` with
`exitCode()` set and no further execution.

## Decoded module (`RawModule.zig`, `Decoder.zig`)

`Decoder.decode(gpa, bytes) DecodeError!RawModule` borrows `bytes` for all
slices and allocates only arrays of structs (in the caller's arena). Every
length/count is checked against remaining bytes with overflow-safe arithmetic
before slicing. No recursion on input-controlled structures. `RawModule`:

```zig
types: []const FuncType,                 // params/results slices borrow bytes
imports: []const ImportEntry,            // module/name slices borrow bytes; kind + desc
func_type_indices: []const u32,          // defined funcs only
tables: []const TableType,               // defined: element type + ResizableLimits
memories: []const MemoryType,            // defined: ResizableLimits
globals: []const GlobalDef,              // defined: GlobalType + ConstExpr
exports: []const ExportEntry,            // name borrows bytes, kind, index
start: ?u32,
elements: []const ElemSegment,           // mode active/passive/declarative, table, offset, init
codes: []const CodeEntry,                // body: []const u8 borrow, locals: []const LocalDecl
data: []const DataSegment,               // mode active/passive, memory, offset, bytes borrow
data_count: ?u32,
import_func_count: u32,
section_offsets: SectionOffsets,         // byte offset per section, for diagnostics
```

`ResizableLimits = struct { min: u32, max: ?u32 }`. `ConstExpr = struct { offset: u32, bytes: []const u8 }`
(borrowed). `ElemSegment` stores entry expressions as `[]const ConstExpr` plus
kind; `ExportEntry` records `offset: u32` for diagnostics. `Module` copies the
input blob into its arena once at compile, so all borrowing slices point into
`Module`-owned bytes and the caller may free `bytes` immediately after compile.

Size safety: all offsets are `u32` with explicit range checks; a module larger
than `maxInt(u32)` is `SectionTooLarge`; `code` body lengths must equal the
function section count and match the declared body size.

## Validated module (`Instr.zig`, `Validated.zig`, `Validator.zig`)

`Validator.validate(arena, raw) ValidateError!ValidatedModule`. Iterative with
explicit control/operand-type stacks; depth cap `Limits.max_call_depth`?
No module-level constant: nesting cap 4096 (`NestingTooDeep`). Output:

```zig
pub const ValidatedModule = struct {
    funcs: []const ValidatedFn,
    globals: []const ValidatedGlobal,   // defined: type + init []const ConstOp
    elem_offsets: []const ?[]const ConstOp, // active segments only; null otherwise
    data_offsets: []const ?[]const ConstOp,
    elem_inits: []const []const ElemExpr,   // per segment: null_ref | func(i) | global_get
};

pub const ValidatedFn = struct {
    code: []const Instr,
    targets: []const Target,     // branch targets referenced by index
    br_table: []const u32,       // flattened target indices
    local_count: u32,            // params + declared locals
    max_stack: u32,              // peak operand height above locals
    body_offset: u32,            // module byte offset of first body opcode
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
pub const MemArg = struct { offset: u32, align: u32 }; // align is log2, validated <= natural
```

`Target.height` is operand-stack height relative to the frame's operand base
(`frame.base + frame.local_count + height`); `arity` is the label's value count
copied down on the branch. A branch to the outermost function label uses
`pc = fn.code.len`, `height = 0`, `arity = result_count`; the interpreter
returns when `pc >= fn.code.len`. Target `pc` values are instruction indices;
a block/if label lands on the instruction after its matching `end`, and a loop
label lands on its first body instruction with `height` equal to the stack
height before its params. `br`/`br_if`/`if`/`else` carry a `target` index;
`if`'s target is the false path (else body or after `end`), `else`'s target is
after its `end`, `loop`'s branch target pc is the body start with `height` =
loop base and `arity` = loop params. `br_table` stores its entries in
`br_table[start..start+count]` plus a `default` target index. `return` needs no
target: it copies the function's result count down to `frame.base`. `block`,
`loop`, `nop`, and `end` are `none` immediates executed as no-ops (they cost
fuel). `call`'s `idx` is the instance function index space (imports first).
Locals: params occupy `[0, param_count)`, declared locals follow grouped by
type; runtime zero-fills `[param_count, local_count)`.

Validation includes: type stack and control stack per spec 2.0, block types
(empty, single valtype, or type index), multi-value, `select` typed/untyped,
`br_table` label type agreement, `call_indirect` type index and table index,
memarg alignment and offset fit `u32`, local/global/table/memory/data/elem
bounds, constant expression restrictions (const, `global.get` of imported
immutable global, extended-const add/sub/mul for i32/i64, `ref.null func`,
`ref.func`), limits min<=max, at most one memory (`MultipleMemories`), funcref
only (`ExternRefUnsupported`), and rejection of every out-of-scope opcode from
the decoder's prefix table. `call_indirect` overlong table/type LEB encodings
are accepted (unsigned LEB up to the spec max byte count) and normalized.

`ConstOp = union(enum) { i32: i32, i64: i64, f32: f32, f64: f64,
global_get: u32, i32_add, i32_sub, i32_mul, i64_add, i64_sub, i64_mul,
ref_null, ref_func: u32 }`; `ElemExpr = union(enum) { null_ref, func: u32, global_get: u32 }`.
`Module` owns `arena` (all raw/validated arrays), `bytes`, `raw`, `validated`,
and `func_names: []const ?[]const u8` from the name section's function-name
subsection (duplicate/invalid subsections are ignored, never fatal).

## Instance and runtime (`Instance.zig`, `interpreter.zig`, `numeric.zig`)

`Instance` owns everything it allocates from the spawn `gpa`; `deinit` frees
it. It borrows `module` for its lifetime (documented: instance must not outlive
module). Fields visible to the interpreter:

```zig
gpa: Allocator, module: *const Module, limits: Limits,
memory: ?*Memory,                // defined or imported; cap = min(decl, limits.max_pages)
tables: []*Table,                // defined allocated in instance arena, imported borrowed
globals: []*Global,              // defined in arena, imported borrowed
funcs: []FuncEntry,              // instance function index space
data_dropped: []bool, elem_dropped: []bool,
values: []u64, sp: u32,          // unified locals + operand stack, len == limits.max_values
frames: []Frame, fp: u32,        // len == limits.max_call_depth
fuel: u64, trap_info: TrapInfo, exit_code: ?u32,
```

`FuncEntry = union(enum) { host: struct { function: HostFn, context: ?*anyopaque,
type_index: u32 }, wasm: u32 }` (`wasm` is index into `ValidatedModule.funcs`).
`Frame = struct { func: u32, pc: u32, base: u32, local_count: u32 }` (`func` is
an instance function index). Imported functions are entries `[0, import_func_count)`,
defined wasm functions follow.

Spawn order: resolve imports in module order with spec matching rules (exact
kind; func arity/types; global valtype+mutability; memory/table limits
compatible with declared min/max); build function/global/memory/table index
spaces; initialize defined globals in order; allocate memory at initial pages
(zeroed) and tables at initial size (zero entries); apply active element then
data segments (out-of-bounds -> `TableOutOfBounds`/`MemoryOutOfBounds` with
`Diagnostics`, free partial instance); mark active segments dropped; allocate
stack/frame arrays; run `start` if present. Limits: initial pages/elements
above the cap -> `MemoryLimitExceeded`/`TableLimitExceeded`. Imported memory or
table whose current size exceeds the instance cap is the same error.

Call convention (shared stack): `Instance.callFunc` pushes args at `values[sp
.. sp+argc)` after must-empty check; enters callee with `base = sp - argc`,
zero-fills extra locals, sets `sp = base + local_count`, pushes a `Frame`
(trap `CallDepthExhausted` if full; `OperandStackExhausted` if `sp >
values.len`). Return copies top `result_count` slots down to `frame.base`, pops
the frame, sets `sp = base + result_count`; at `fp == 0` the top-level returns
`values[0..result_count]` converted to `Results`. Branch execution uses
`Target`: copy top `arity` slots to `base + local_count + height`, set `sp`
accordingly, set `pc`. `else` uses its `Target` to jump past `end`.
`call_indirect` checks table index (`UndefinedElement`), null entry
(`UninitializedElement`), and type equality (`IndirectCallTypeMismatch`).

Slot encoding: `u64` untyped, types statically known from validation. i32/f32
are in the low 32 bits zero-extended; i64/f64 full width; funcref is encoded
`0 = null`, `func_index + 1` otherwise so zero-initialization is valid for
every type. Conversion to/from `Value` happens only at host/export boundaries
using the declared `FuncType`.

Fuel: before every `Instr` dispatch, if `fuel == 0` trap `FuelExhausted`, else
`fuel -= 1`. Every instruction costs 1, including control markers, and a host
call costs 1 (the `call`), not host work. Deterministic and observable through
`Instance.fuel()`. `bench/fuel.zig` runs a tight `loop/i32.add/br_if` body and
a multiply-heavy body in ReleaseFast with counting on and off; if per-instr
overhead exceeds 10% of loop wall time, add `cost: u32` per basic-block entry
in `ValidatedFn` and decrement/check per block instead (same determinism, trap
at block boundary) — record the measured numbers in the commit.

NaN and float semantics: all NaN-producing arithmetic, `sqrt`, `min`, `max`,
`nearest`, `ceil`, `floor`, `trunc`, `promote`, `demote` return canonical NaN
(f32 `0x7FC00000`, f64 `0x7FF8000000000000`). `abs`, `neg`, `copysign` operate
on raw bits and preserve payload; consts, loads, stores, locals, globals, and
`select` preserve bits. `min`/`max` implement spec NaN and -0/+0 rules
explicitly (not Zig `@min`/`@max`); `nearest` is ties-to-even (not `@round`);
comparisons follow IEEE (`ne` true on NaN). Trapping truncations trap
`InvalidConversionToInteger` on NaN or out-of-range; saturating variants
saturate. Integer div/rem precheck zero (`IntegerDivideByZero`) and
`INT_MIN / -1` (`IntegerOverflow`); shifts mask the count mod 32/64; arithmetic
wraps. Numeric ops live in `numeric.zig` as pure functions on bits so they are
tested without the interpreter.

A host trap records `TrapInfo{ function = current frame func, offset = call
instr offset }` and propagates. A host `requestExit` unwinds all frames without
running further guest code, sets `exit_code`, and returns `error.Exit`.

## Memory, Table, Global

```zig
Memory = struct { bytes: []u8, pages: u32, max_pages: u32, gpa: Allocator,
    pub fn sizePages(self) u32;
    pub fn read(self: *const Memory, offset: u32, len: u32) error{MemoryOutOfBounds}![]const u8;
    pub fn write(self: *Memory, offset: u32, data: []const u8) error{MemoryOutOfBounds}!void;
    pub fn grow(self: *Memory, delta: u32) i32; // returns old pages or -1
};
Table = struct { entries: []FuncRef, max_elements: u32, gpa: Allocator, /* size/grow/fill/copy */ };
Global = struct { valtype: Valtype, mutability: enum { constant, mutable }, slot: u64,
    pub fn init(valtype: Valtype, mutability: @TypeOf(mutability), value: Value) Global;
    pub fn getValue(self: *const Global) Value;
    pub fn setValue(self: *Global, value: Value) error{TypeMismatch, ImmutableGlobal}!void;
};
```

`Memory` starts at `pages` and grows only through `grow`: `new = pages + delta`
checked against `max_pages`, realloc via `gpa`, zero new pages; allocation
failure returns -1 and leaves memory intact. Bounds checks use `u64` math
before slicing. Slices returned by `read`/`write` are invalidated by a later
`grow` (documented). `read`/`write` return the same `MemoryOutOfBounds` name as
the trap. Tables grow the same way (`table.grow` returns -1 at cap), only
funcref entries, zero = null. A table belongs to one instance at a time because
entries encode that instance's function index space (documented v1 limit).
`memory.init`/`table.init` respect dropped flags; `data.drop`/`elem.drop` set
them; passive segment bytes come from `Module` raw data, element entries from
`ValidatedModule`.

## Host calls and imports

```zig
pub const HostFn = *const fn (call: *Call) Trap!void;
pub const Import = struct {
    module: []const u8, name: []const u8,
    func: ?HostFn = null, context: ?*anyopaque = null,
    global: ?*Global = null, memory: ?*Memory = null, table: ?*Table = null,
};
pub const Imports = []const Import;
Call = struct {
    pub fn arg(self: *const Call, i: u32) Value;   // typed from import signature
    pub fn args(self: *const Call) []const Value;
    pub fn paramCount(self) u32; pub fn paramType(self, i: u32) Valtype;
    pub fn resultCount(self) u32; pub fn resultType(self, i: u32) Valtype;
    pub fn setResult(self: *Call, i: u32, value: Value) void; // asserts tag == resultType
    pub fn memory(self: *const Call) ?*Memory;
    pub fn context(self: *const Call, comptime T: type) *T;
    pub fn requestExit(self: *Call, code: u32) void;
};
```

Exactly one binding field must be non-null (`InvalidImportBinding`); duplicate
bindings for one `(module, name)` are `DuplicateImport`; unused bindings are
ignored. Host import signatures are validated at spawn: params/results must
each be ≤ `max_results`, and `funcref` is allowed through `Call` (hosts that do
not expect it simply never see one). Host funcs run synchronously on the
interpreter's host stack; they may call another `Instance` (cross-instance
linking) but must not re-enter the same instance (documented; no enforcement in
v1). `Call.memory()` is null when the instance has no memory; WASI handles that
by returning `errno.FAULT`.

## WASI preview1 (`wasm-wasi`)

`Capabilities` owns args, env, fd table, preopen entries, the deterministic
default PRNG/clock seeds, and an optional bound `std.Io`. One `Capabilities`
per instance; `Preview1` is a thin import table referencing it.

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
after stdio 0/1/2, and path resolution rejects absolute paths and `..`
components. Unsupported sockets/scheduling return `ENOTSUP`/`SUCCESS`;
`poll_oneoff` implements clock subscriptions only (via `io.sleep` when bound,
else `NOSYS`). Guest memory access goes through `call.memory()`; an
out-of-bounds guest pointer traps `MemoryOutOfBounds` (core rule), while
syscall errors are returned as WASI `errno` written to guest memory.
`proc_exit` calls `call.requestExit(code)` and returns; the interpreter
unwinds and the embedder sees `CallError.Exit` / `exitCode()`.

## WAST runner and acceptance

- Runner lives at `test/wast/` (`main.zig` CLI, `Sexpr.zig`, `Script.zig`,
  `Runner.zig`) and is built as a dev-only executable by `zig build wast -- <paths...>`.
  It imports only `wasm` (no `wasm-wasi`, no std.Io in the library). It reads
  `.wast` files or directories, defaults to `test/testsuite/` when given no path,
  reads the skip list `docs/slop/wast-skip.txt` (one `path<TAB>reason` line per
  skipped file or `path:line` case), and exits nonzero on any unexpected
  failure, printing per-file pass/skip/fail counts.
- Directives: `module` (text, binary, quote, named), `register`,
  `invoke`, `get`, `assert_return`, `assert_trap`, `assert_exhaustion`,
  `assert_invalid`, `assert_malformed`, `assert_unlinkable`,
  `assert_uninstantiable`. Expected return patterns include
  `nan:canonical`, `nan:arithmetic`, and `nan:0x...` bit patterns; runner
  compares raw f32/f64 bits. Trap strings map to our `Trap` names; invalid vs
  malformed uses `CompileError` category; unlinkable uses `LinkError`. Named
  module imports are linked by building `wasm.Import` entries from the
  registered instance's exported funcs (via `callFunc` shims), globals,
  memory, and tables. Skips are recorded, never deleted; the testsuite is a
  vendored corpus at `test/testsuite/` (see `THIRD_PARTY.md`) and is never edited.
- Zig acceptance: `test/acceptance/` holds two `wasm32-wasi` sources (hello
  world; args + env + preopen file + stdout) and one freestanding module with
  exported functions and zero imports. A dev-only step (`zig build acceptance`)
  cross-compiles them with the host Zig 0.17 (`wasm32-wasi`, default `lime1`),
  runs them under `wasm` + `wasm-wasi`, and compares output with the native
  build. WAST and acceptance are wired into `just wast` / `just acceptance` /
  `just ci` (CI uses the shared workflow's `just ci`).
- Test plan: unit tests colocated in each file (`zig build test`); decoder
  malformed fuzz corpus and every named error; validator per-feature tables
  including out-of-scope rejection offsets; Numeric bit-exact tests for NaN,
  min/max, nearest, trunc boundaries; interpreter memory/table/fuel/depth/
  traps; linking/import mismatch tests; WASI fd/args/env/exit tests. Fuzz:
  `test/fuzz/` (owned by embedding API) runs deterministic-PRNG mutation of
  seeds over decode -> validate -> spawn -> call with fixed limits and asserts
  only error/trap returns (no panic, no leak under `std.testing.allocator`),
  plus a same-input-twice determinism check; wire into `zig build test` as a
  bounded smoke loop and leave a `-ffuzz`-style entry point for longer runs.
  Benchmark: `zig build bench -Doptimize=ReleaseFast` runs `bench/fuel.zig`.

## Open-decision rationale (recorded)

- Decoded instructions over raw bytecode: validator already decodes every body;
  one decoder avoids divergence, gives direct `pc` and resolved targets, and
  removes per-execution LEB decoding. Trap offsets are preserved per `Instr`.
- Runtime-typed host ABI over comptime shims: imports are resolved at spawn
  from module bytes so signatures are not comptime-known; `Call` converts slots
  using the import's `FuncType`. WASI registers one uniform table.
- Shared untyped stack: fits wasm's static typing, zero-copies args into
  callee locals, and makes call depth/value caps simple bounded arrays.
- `std.Io` convenience in v1: files, stdio, clock, and random all need host
  I/O; keeping pure `Capabilities` separate preserves deterministic tests and
  embedder control while `initIo`/`bindIo` gives the one-line path.
- Name section in v1: function names are cheap to parse from owned bytes and
  make `Diagnostics`/trap reports useful; trap info stays index+offset so the
  parser cannot affect runtime behavior.

## Worker file ownership

Each worker owns these paths exclusively; no worker edits another's file. All
workers implement against the exact declarations above. First integration
artifacts (embedding API): `src/Trap.zig`, `src/Value.zig`, `src/Import.zig`,
`src/Call.zig`; other workers may write against this contract before those
land. Changes to this contract go through `docs/slop/architecture.md` first.

| Worker | Owns |
| --- | --- |
| decoder | `src/RawModule.zig`, `src/Decoder.zig` |
| validator | `src/Instr.zig`, `src/Validated.zig`, `src/Validator.zig` |
| instance | `src/Memory.zig`, `src/Table.zig`, `src/Global.zig`, `src/Instance.zig` |
| interpreter | `src/numeric.zig`, `src/interpreter.zig`, `bench/fuel.zig` |
| embedding API | `src/root.zig`, `src/Trap.zig`, `src/Value.zig`, `src/Import.zig`, `src/Call.zig`, `src/Module.zig`, `src/Name.zig`, `test/fuzz/`, `build.zig` |
| WASI host | `src/wasi/root.zig`, `src/wasi/Capabilities.zig`, `src/wasi/Fd.zig`, `src/wasi/Preview1.zig`, `test/acceptance/` |
| WAST runner | `test/wast/`, `docs/slop/wast-skip.txt`, `justfile`, `test/testsuite/` |

`build.zig` owns all dev steps: `test` (both modules, all file tests),
`wast` (runs `tests/wast/main.zig`), `acceptance` (builds/runs
`test/acceptance/`), `bench` (runs `bench/fuel.zig`). `zig build test` must
not depend on `test/testsuite/` being present; `wast` may fail with a clear message
if the corpus is missing. `wasm` module sources never import `test/`,
`std.Io` file APIs, or `wasm-wasi`.
