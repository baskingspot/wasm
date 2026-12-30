# Design

Status: implemented, settled with Matt on 2026-12-26. The scope below is
unchanged; the internal contract lives in
[architecture.md](architecture.md). This file is the scope contract: the goal,
the cut, the layers, and the shape of the API. [recon.md](recon.md) records
the facts and commands behind it. Read both before changing the shape.

The decoder, validator, instance, interpreter, embedding surface, WASI preview1
host, WAST runner, acceptance guests, fuzz harness, and benchmarks are in the
repository.

## Goal

Embed WebAssembly in a Zig program. The caller supplies a module, validates it
once, instantiates it with the imports and limits it chooses, and calls
exported functions in-process. No C, no OS dependency in the core, no
allocation policy forced on the caller.

The model is Lua's embedding shape with wasm's guarantees: a `.wasm` blob as
the guest, host functions as the API, numbers across the call boundary, bytes
across the guest's linear memory.

Two guest kinds are in scope:

- A `wasm32-freestanding` module that imports only the host functions the
  embedder defines. This is the plugin case: user-supplied logic compiled from
  Zig (or Rust, or C), with no ambient capabilities.
- A `wasm32-wasi` program that imports `wasi_snapshot_preview1`. This is the
  whole-program case: argv, environment, stdio, and files under preopened
  directories the embedder chooses.

## Scope

One repository, `wasm`, with two modules: `wasm` (core) and `wasm-wasi` (the
WASI preview1 host). Interpreter only. No JIT in v1.

### In v1

- WebAssembly core 1.0 and the proposals default toolchains emit: sign
  extension, nontrapping float-to-int, multi-value, mutable globals, extended
  const, bulk memory, reference types limited to `funcref` and one table, and
  `call_indirect` overlong encodings.
- WASI preview1 (`wasi_snapshot_preview1`) host functions.
- Resource limits from the first line of the interpreter: fuel, max memory
  pages, call depth, table size cap.
- Deterministic execution: the same module, input, and fuel give the same
  result on every host.

### Out of v1

Compilation rejects a module that uses one of the WebAssembly features below and
reports the byte offset. The error does not always name the feature: an exception
tag section fails as `BadSectionOrder`, and a GC struct type as `BadFuncType`.

- `simd128`.
- Threads and atomics, shared memory, and `wasi.thread-spawn`.
- GC, exception handling, tail calls.
- `memory64` and multiple memories.
- `externref`, typed references, and multiple tables. Core 2.0 includes
  `externref` and multiple tables, so v1 is a subset of it.
- Components and WASI 0.2 or 0.3 (WIT, generated bindings).
- Emscripten `env.*` imports. Standalone Emscripten is a shim package on top
  if it is ever wanted; it is not core.
- Native code generation. A baseline compiler is a later backend over the same
  validated module, and only if a measured workload needs it.

Zig 0.17's default CPU for `wasm32-wasi` is `lime1`: bulk memory, multi-value,
sign extension, nontrapping float-to-int, mutable globals, extended const, and
`call_indirect` overlong. Zig output stays inside the cut. Clang and Rust
output adds reference types, which is why they are in.

## Layers

Start at the lowest primitive. A higher layer depends on the layer below it,
never the reverse. The module roots are `src/root.zig` for `wasm` and
`src/wasi/root.zig` for `wasm-wasi`. `wasm` never imports `wasm-wasi`.

1. Decoder (`wasm`): sections to a module. Types, imports, functions, tables,
   memories, globals, exports, elements, code, data, data count, custom
   sections. Slices borrow the input bytes where the format allows it.
2. Validator (`wasm`): the security boundary. Type-checks each function body:
   stack discipline, block types, branch targets, index bounds, limits,
   constant expressions. It produces the validated function bodies and the
   branch target side table the interpreter needs. After validation the
   interpreter trusts types, indices, and control flow.
3. Instance (`wasm`): resolves imports, allocates linear memory, tables,
   globals, operand and call stacks from a caller allocator, initializes
   element and data segments, runs `start`.
4. Interpreter (`wasm`): a frame holds locals and an operand stack. The
   instruction loop dispatches host calls, returns traps as Zig errors, and
   decrements fuel.
5. Embedding surface (`wasm`): compile and validate a module, instantiate with
   imports and limits, call an export by name, read and write guest memory
   through checked slices, report a trap with its function index and byte
   offset.
6. WASI preview1 host (`wasm-wasi`): the functions of `wasi_snapshot_preview1`
   over a capability object the embedder fills in: fd table with preopens,
   argv and environment, clock, random, exit. A `std.Io` backed convenience
   fills one in. It goes through the same host functions and has no privileged
   path.

Rules for the core:

- No I/O, no clock, no random, no allocator except at instantiation.
  `memory.grow` is the only allocation during execution, bounded by the page
  cap.
- Host functions are the only way in or out. Values cross as i32, i64, f32,
  and f64. Bytes cross through guest linear memory by offset.
- A trap is a Zig error, not a panic. Out-of-bounds access, division by zero,
  `unreachable`, indirect call type mismatch, float-to-int range, stack
  exhaustion, and fuel exhaustion each name themselves.
- The decoder and validator accept only the in-scope feature set and reject
  everything else. No disabled instruction gets through silently.

## Resource limits

- Fuel: instruction budget. The interpreter decrements it in the loop and
  traps on exhaustion. The budget is observable and deterministic.
- Max pages: linear memory cap. `memory.grow` returns -1 at the cap. The
  caller sets the cap; it is never unlimited.
- Call depth and operand stack limit: traps instead of host stack overflow.
- Table cap: funcref table size limit.
- Module byte size: malformed input is an error, never a panic, whatever its
  size.

## API sketch

Names are open. The shape is the contract.

```zig
const wasm = @import("wasm");
const wasi = @import("wasm-wasi");

const module = try wasm.Module.compile(bytes); // decode and validate once

var inst = try wasm.Instance.spawn(gpa, module, .{
    .max_pages = 256,
    .fuel = 10_000_000,
    .imports = &.{
        .{ .module = "env", .name = "log", .func = &hostLog },
    },
});
defer inst.deinit();

const answer = try inst.call("transform", .{ 42, 7 });
const text = try inst.memory.read(answer);
```

```zig
fn hostLog(call: *wasm.Call) wasm.Trap!void {
    const ptr = call.arg(0).i32;
    const len = call.arg(1).i32;
    const msg = try call.memory().slice(ptr, len);
    std.debug.print("{s}\n", .{msg});
}
```

```zig
var caps = wasi.Capabilities.init(gpa);
try caps.addPreopen("/tmp/scratch", .{ .read = true, .write = true });
try caps.setArgs(&.{"tool", "--flag"});
const host = wasi.Preview1.init(&caps);
```

## Conformance and acceptance

- Core semantics: the official WebAssembly testsuite. `WebAssembly/spec`'s
  `test/core` has 260 `.wast` files plus proposal directories; the
  `WebAssembly/testsuite` mirror carries 297, including `proposals/` and
  `legacy/`. The files are s-expression scripts with `assert_return`,
  `assert_trap`, `assert_invalid`, `assert_malformed`, and `assert_unlinkable`.
  A small runner reads them. Proposals outside the cut go on a skip list in
  `docs/slop/`, recorded, not deleted.
- Zig acceptance in CI: compile two Zig 0.17 programs for `wasm32-wasi` and
  run them under `wasm` plus `wasm-wasi`, comparing output with the native
  build. One is hello world (31 KB, 28 preview1 imports). One reads argv and
  environment, opens a file under a preopen, and writes stdout. Also run a
  `wasm32-freestanding` module with exported functions and zero imports.
- Later: a runner usable as `zig test -target wasm32-wasi --test-cmd`.
- Fuzz the decoder, validator, and interpreter. Arbitrary bytes are an error
  or a trap, never a panic.

## Settled decisions

The implementation settled these. [architecture.md](architecture.md) holds
the full contract.

- Public names: `Module`, `Instance`, `Limits`, `Imports`, `Call`, `Value`,
  `Results`, `Diagnostics`, and the named error sets (`DecodeError`,
  `ValidateError`, `LinkError`, `CallError`, `Trap`).
- Stack: one shared untyped `[]u64` slot stack per instance. Frames carry their
  owning instance, so cross-instance calls run on the caller's stack. Funcref
  entries encode an owned handle through `src/Funcref.zig`, which lets a table
  be shared between instances.
- NaN: every NaN-producing float operation returns canonical NaN. `abs`,
  `neg`, and `copysign` preserve payload bits; constants, loads, stores,
  locals, and globals keep raw bits.
- Host imports: runtime-typed `HostFn(*Call)` with the import's `FuncType` and
  `Value`. No comptime shims.
- Fuel: per instruction. `bench/README.md` and
  [results/bench-20261226.md](results/bench-20261226.md) record the measurement;
  switch to per-block counting only if interpreter overhead exceeds 10%.
- `std.Io` convenience ships in v1 as `Capabilities.initIo` and
  `Capabilities.bindIo`.
- Name section: the function-name subsection is parsed at compile and exposed
  through `Module.functionName`. Trap info adds the owning instance ID to the
  function index and byte offset.
- Conformance: the official testsuite is vendored at `test/testsuite/`;
  recorded skips are in [wast-skip.txt](wast-skip.txt), and the scope summary
  is in [wast-scope.md](wast-scope.md). Run `just wast`.
