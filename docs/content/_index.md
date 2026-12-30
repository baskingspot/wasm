+++
title = "wasm"
+++

WebAssembly in Zig: a core validator and interpreter, and a WASI preview1 host.

wasm decodes, validates, and runs a WebAssembly core 2.0 subset: bulk memory, multi-value, sign extension, nontrapping float-to-int, mutable globals, extended const, and funcref tables. `Module.compile` copies the input with your allocator, `Instance.spawn` links imports and preallocates the runtime stacks, and `Instance.call` returns typed `Results`. The core has no C or OS dependency.

`memory.grow` and `table.grow` can reallocate after spawn, within `Limits`. The separate `wasm-wasi` module supplies 45 `wasi_snapshot_preview1` imports over explicit `Capabilities`.

- [Compile and instantiate](#compile-and-instantiate): `Module.compile` owns the input bytes and validates every function body, while `Diagnostics` reports byte offsets and function indices.
- [Call exports](#call-exports): `Instance.call` converts Zig values into `Value`, and `callRef` calls a `FuncRef`. `TrapInfo` attributes traps to an instance and module offset.
- [Host functions](#host-functions): `Import` binds a `HostFn` or another instance's `FuncRef`, and `func_type` checks a fixed host signature at spawn. `Call` carries typed arguments, results, exit requests, and guest memory.
- [Memory and lifetimes](#memory-and-lifetimes): `Memory.read` and `write` check guest bounds, `grow` returns -1 at its cap, and runtime objects have explicit owners.
- [Resource limits](#resource-limits): `Limits` caps fuel, memory pages, call depth, value slots, and table elements.
- [WASI preview1](#wasi-preview1): `Capabilities` holds args, environment, preopens, clocks, and random sources, and `Preview1.imports` binds the 45 preview1 names.
- [Limits](#limits): the core proposals, WASI operations, and execution backends that wasm does not implement.

The [API reference](api/) documents every public symbol.

# Getting started

## Install

Add the package to `build.zig.zon`:

```sh
zig fetch --save https://baskingspot.dev/wasm/v0.1.0.tar.gz
```

Then wire both modules in `build.zig`:

```zig
const wasm = b.dependency("wasm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("wasm", wasm.module("wasm"));
exe.root_module.addImport("wasm-wasi", wasm.module("wasm-wasi"));
```

`wasm-wasi` is tested on Linux hosts, and Windows host support is not claimed. wasm builds with Zig 0.17.1 or later in the 0.17 series.

## Import it

```zig
const wasm = @import("wasm");
const wasi = @import("wasm-wasi");
```

The core module has no I/O, clock, random source, or operating-system dependency. Import `wasm-wasi` only when the guest needs preview1.

## Name the bindings

The package name collides with `std.wasm`. Bind the package as `wasmx` when you use both namespaces:

```zig
const stdwasm = std.wasm;
const wasmx = @import("wasm");
```

## Read the examples

`docs/examples/` has its own `build.zig` and a path dependency on this package. Run `just doc-examples` to compile and run the guide's examples through that consumer boundary.

`examples/` contains the `wasm-run` CLI, a freestanding plugin, and a WASI guest that attempts to escape its preopen. Run `just demo` for the five checked beats.

# Compile and instantiate

## Compile once

`Module.compile` takes an allocator, a byte slice, and `CompileOptions`. It copies the bytes into its arena, decodes every section, validates every function body, and parses the function-name subsection. Free or overwrite the input after `compile` returns.

```zig
var diagnostics: wasm.Diagnostics = .empty;
var module: wasm.Module = try .compile(gpa, bytes, .{
    .diagnostics = &diagnostics,
});
defer module.deinit();
```

Compilation allocates. A failing allocator returns `error.OutOfMemory`; malformed or unsupported input returns a `DecodeError` or `ValidateError`.

`Diagnostics.offset` is an absolute byte offset in the module. `Diagnostics.function` is set for function-body errors, and `Diagnostics.detail` points to a static string. `Diagnostics.instance` is null for compile errors and for spawn errors without a runtime trap location. `Module.functionName` returns the name-section entry for a function index when one exists.

## Spawn an instance

`Instance.spawn` takes an allocator, a compiled module, and `SpawnOptions`. It resolves imports, allocates memory, tables, globals, value slots, and call frames, initializes segments, and runs the start function.

```zig
var inst: wasm.Instance = try .spawn(gpa, &module, .{
    .limits = .{
        .fuel = 1_000_000,
        .max_pages = 16,
        .max_call_depth = 64,
        .max_values = 4096,
        .max_table_elements = 256,
    },
    .diagnostics = &diagnostics,
});
defer inst.deinit();
```

A start-function trap returns the trap error and fills `Diagnostics`. A start function that calls `proc_exit` returns an instance with `exitCode()` set.

The instance retains the compiled backing at spawn. Call `module.deinit()` after a successful spawn, or after a failed spawn, without waiting for runtime objects to release it. Keep the usual `defer module.deinit()` when you do not need to release it early.

# Call exports

## Pass values and read results

`Instance.call` looks up an exported function by name. Pass a tuple of Zig values, one value, or a `[]const Value` slice. `callValues` takes a slice directly, and `callFunc` takes a function index from `funcIndex`.

```zig
const results = try inst.call("add", .{ 2, 3 });
try std.testing.expectEqual(@as(i32, 5), results.single().i32);
```

A comptime integer becomes `.i32`; write `@as(i64, value)` for an i64 parameter. Typed i32, i64, f32, f64, and `FuncRef` values keep their types. `Results.slice` returns every result, `get` checks the index, and `single` asserts that exactly one result exists. A function with more than 32 results returns `error.TooManyResults`.

Argument mismatches return `error.ArgumentCountMismatch` or `error.ArgumentTypeMismatch`. A missing or non-function export returns `error.UnknownExport` or `error.ExportNotFunction`.

## Reference functions directly

`Instance.exportFunc(name)` returns a `FuncRef` for an exported function. `Instance.funcRef(index)` looks one up in the instance's function index space. `Instance.callRef(ref, args)` calls the reference with a `[]const Value`.

```zig
const add = inst.exportFunc("add").?;
const args = [_]wasm.Value{ .{ .i32 = 2 }, .{ .i32 = 3 } };
const results = try inst.callRef(add, &args);
```

A `FuncRef` identifies one function of one instance. Pointer equality tells whether two references name the same function, including references reached through another instance.

`Import.wasm_func` links that function into another instance without a host shim:

```zig
const imports = [_]wasm.Import{.{
    .module = "env",
    .name = "double",
    .wasm_func = provider.exportFunc("run"),
}};
```

Spawn checks the declared function type. The callee runs with its owner's memory, globals, limits, and fuel on the caller's stacks. Keep linked instances on one thread.

## Keep funcrefs alive

A `FuncRef` is borrowed. It is valid while its owning instance is alive, or while a `Global`, `Table`, or returned `Results` keeps it alive.

A funcref in `Results` stays valid until the next call on the instance that returned it, or that instance's `deinit`. Pass it directly into that next call. Calls on other instances do not invalidate it.

Store a funcref in a host-created `Global` or `Table` for longer ownership. The container retains the function's instance until the entry is overwritten or the container is deinited. Deinitialize host-created containers when you finish with them.

## Handle traps and exits

A guest trap is a Zig error in `Trap`. These include `error.MemoryOutOfBounds`, `error.IntegerDivideByZero`, `error.CallDepthExhausted`, `error.OperandStackExhausted`, and `error.FuelExhausted`.

After a trap, `inst.trap()` returns a `TrapInfo`. Its `instance` field identifies the instance whose module contains `function` and `offset`. `Instance.id()` returns that nonzero, process-wide ID, and IDs are never reused. `TrapInfo.instance == 0` means no trap was recorded.

Resolve `function` through the module of the instance named by `TrapInfo.instance`. A cross-instance trap can use a different module from the root `Instance`. Each call clears the previous `TrapInfo`.

A nested host trap uses the wasm `call` instruction's offset. A direct host-import trap uses the import declaration offset. Initial argument or result capacity failures and frame-entry exhaustion use the resolved function's body offset.

Start-trap `Diagnostics` copies `instance`, `function`, and `offset`. `Diagnostics.instance` is null when no runtime attribution exists. A failed root spawn has no returned `Instance` to match, but a foreign provider ID can identify the module that trapped.

`error.Exit` means a host function called `requestExit`, including WASI `proc_exit`. Read the status with `inst.exitCode()`. It is not a trap.

# Host functions

## Bind an import

A host function has the type `HostFn`: it receives `*Call` and returns `wasm.Trap!void`. Bind it with an `Import` whose `module` and `name` match the guest import.

```zig
var multiplier: i32 = 3;
const imports = [_]wasm.Import{.{
    .module = "env",
    .name = "double",
    .func = &double,
    .context = @ptrCast(&multiplier),
    .func_type = .{ .params = &.{.i32}, .results = &.{.i32} },
}};
var inst: wasm.Instance = try .spawn(gpa, &module, .{
    .imports = &imports,
});
```

`wasm_func` links a function from another instance. `global`, `memory`, and `table` import host-owned objects. `context` and `func_type` are auxiliary and do not count as bindings. Spawn returns `error.InvalidImportBinding` for zero or multiple binding fields, `error.DuplicateImport` for a repeated module and name pair, and `error.UnknownImport` for an unbound guest import. Unused bindings are ignored.

Set `func_type` on a fixed-signature host import. Spawn compares it with the guest's declared `FuncType` and returns `error.ImportTypeMismatch` on a mismatch.

The runtime accepts at most 32 parameters and 32 results on a host import. A wider signature fails with `error.ImportTypeMismatch`.

Keep host functions, their contexts, and host-owned import objects alive for every call on the instance.

## Read arguments and write results

`Call.arg` returns a typed `Value`, and `Call.args` returns the whole argument slice. `paramCount`, `paramType`, `resultCount`, and `resultType` describe the resolved signature. `Call.context(T)` recovers the import's context pointer.

```zig
fn double(call: *wasm.Call) wasm.Trap!void {
    const multiplier = call.context(i32);
    call.setResult(0, .{ .i32 = call.arg(0).i32 *% multiplier.* });
}
```

Call `setResult` once for every declared result. The runtime returns `error.HostTrap` when a host function leaves a result unwritten. `requestExit(code)` stops execution and makes the outer call return `error.Exit`.

Calling the same `Instance` from a host function that it is running returns `error.ReentrantCall` and leaves the running call unchanged. A host function can call a different instance.

## Access guest memory

`Call.memory` returns memory 0 for the instance that owns the host binding, or null when that instance has no memory. `Memory.read` and `Memory.write` check the full range and return `error.MemoryOutOfBounds` on overflow or an out-of-bounds access.

```zig
fn firstByte(call: *wasm.Call) wasm.Trap!void {
    const memory = call.memory() orelse return error.HostTrap;
    const ptr: u32 = @bitCast(call.arg(0).i32);
    const len: u32 = @bitCast(call.arg(1).i32);
    const text = try memory.read(ptr, len);
    if (text.len == 0) return error.HostTrap;
    call.setResult(0, .{ .i32 = text[0] });
}
```

Wasm i32 addresses use the same 32 bits as a host u32 offset. Use `@bitCast` at this boundary. `@intCast` requires a nonnegative i32, so it cannot carry addresses at or above 2 GiB.

# Memory and lifetimes

## Read, write, and grow

`Instance.memory` returns memory 0, exported or not. `exportMemory`, `exportGlobal`, and `exportTable` look up a named export of the matching kind.

```zig
const memory = inst.memory().?;
try memory.write(0, "wasm");
const text = try memory.read(0, 4);
const previous_pages = memory.grow(1);
```

A page is 64 KiB. `grow` returns the previous page count, or -1 at the configured cap or on allocation failure. New pages are zeroed, and existing bytes are preserved. A grow can move the allocation, so every slice returned by an earlier `read` is invalid after it.

`Table.grow` returns the previous size or -1 under the same conditions. Both growth operations allocate from the spawn allocator. Ordinary calls use the value and frame stacks allocated at spawn.

## Keep ownership straight

`Module.compile` owns its copy of the input. `Instance.spawn` retains that compiled backing, so the caller's `Module` can be deinitialized immediately after spawn returns, whether spawn succeeded or failed.

An immutable `Module` can spawn instances concurrently on independent threads. Keep each `Instance` and its runtime `Memory`, `Table`, and `Global` objects on one thread.

Pointers returned by `memory`, `exportMemory`, `exportGlobal`, and `exportTable` borrow runtime objects. Do not use them after their owning instance is deinitialized. Host-owned imports follow the opposite rule: the embedder owns them and must keep them alive while an instance uses them.

# Resource limits

## Set Limits

`SpawnOptions.limits` applies to one instance. The defaults are:

| Field                |    Default | Exhaustion behavior                                                                               |
| -------------------- | ---------: | ------------------------------------------------------------------------------------------------- |
| `fuel`               | 10,000,000 | Each guest instruction costs 1. Zero remaining fuel traps with `error.FuelExhausted`.             |
| `max_pages`          |        256 | An initial memory above the cap fails with `error.MemoryLimitExceeded`; `memory.grow` returns -1. |
| `max_call_depth`     |        512 | Another frame traps with `error.CallDepthExhausted`.                                              |
| `max_values`         |     65,536 | Locals or operands beyond the slot allocation trap with `error.OperandStackExhausted`.            |
| `max_table_elements` |     65,536 | An initial table above the cap fails with `error.TableLimitExceeded`; `table.grow` returns -1.    |

`inst.fuel()` returns the remaining budget. Fuel belongs to the instance and does not reset between calls. Host work does not consume guest fuel beyond the `call` instruction itself.

The default memory cap is 256 pages, or 16 MiB. WebAssembly 2.0 also caps memory at 65,536 pages.

## Other bounds

A module larger than `maxInt(u32)` bytes returns `error.SectionTooLarge`. Validator nesting above 4096 returns `error.NestingTooDeep`. More than 32 return values at the host boundary returns `error.TooManyResults`.

WASI caps its descriptor table at `Capabilities.max_fds`, 4096 entries. Opening or renumbering beyond that cap returns WASI `errno.MFILE` or `errno.BADF`.

# WASI preview1

## Supply capabilities

`Capabilities` owns guest args, environment strings, preopen paths, the descriptor table, and clock and random state. Use one `Capabilities` per instance.

```zig
var caps: wasi.Capabilities = try .initIo(gpa, io);
defer caps.deinit();
try caps.setArgs(&.{ "tool", "--flag" });
try caps.setEnv(&.{"MODE=test"});
try caps.addPreopen("scratch", .{ .read = true, .write = true });

var preview: wasi.Preview1 = .init(&caps);
const imports = preview.imports();
var inst: wasm.Instance = try .spawn(gpa, &module, .{
    .imports = imports,
});
```

`setArgs`, `setEnv`, and `addPreopen` copy their inputs. Environment entries use `K=V` form. Preopens start at fd 3 after stdin, stdout, and stderr.

`Preview1` borrows `caps`, and `Preview1.imports` returns a slice inside `preview`. Every entry carries its preview1 `func_type`. Keep `preview` at a stable address, and keep both objects alive for every call on the instance.

## Choose host or deterministic sources

`Capabilities.init(gpa)` performs no host I/O. Args, environment, prestat, clock, random, and `sched_yield` still run. Other host operations return WASI `errno.NOSYS`, including descriptor-table operations such as `fd_close` and `fd_renumber`.

`Capabilities.initIo(gpa, io)` or `bindIo(io)` attaches `std.Io` for files, stdio, clocks, sleeping, and host randomness. `setRandomSeed(seed)` forces a repeatable random sequence, and `setClock(ns)` forces the reported clock value even when `std.Io` is attached.

The four `sock_*` imports return `errno.OPNOTSUPP`. `poll_oneoff` supports clock subscriptions. FD readiness and other non-clock subscriptions produce `errno.ENOTSUP` without sleeping.

## Preopen host paths

`addPreopen(path, access)` exposes `path` to the guest under the same string. `fd_prestat_dir_name` returns that string. `Access` controls the rights inherited by files opened beneath it.

A relative host path is reopened from the process's current working directory for each filesystem call. An absolute path is opened by its absolute name. Keep the working directory and host tree stable while the instance uses them. The implementation makes no guarantee against hostile concurrent filesystem changes.

Guest paths must be nonempty and relative, with no `..` components or embedded NUL bytes. Every intermediate symlink is rejected. A followed leaf symlink must have a relative target with no `..` components, and resolution stops at depth 40.

These checks are path policy, not a sandbox against a hostile filesystem.

WASI `proc_exit` calls `requestExit`. Calling `_start` then returns `error.Exit`, and `inst.exitCode()` carries the guest status.

# Limits

`Module.compile` rejects features outside the supported core 2.0 subset. The error depends on where the encoding is recognized. `error.BadOpcode` and `error.BadValtype` also cover some unsupported proposal encodings.

- SIMD.
- Threads, atomics, and shared memory.
- GC, exception handling, and tail calls.
- `memory64`, multiple memories, and multiple tables.
- `externref` and typed references; `funcref` is the only reference type.
- Components and WASI 0.2 or later.

WASI sockets return `errno.OPNOTSUPP`. FD readiness and other non-clock `poll_oneoff` subscriptions return `errno.ENOTSUP`. Emscripten `env.*` imports have no built-in shim; an unbound import fails with `error.UnknownImport`.

`Module.compile` produces validated instructions for the interpreter. There is no native code generator or JIT backend.
