# wasm

WebAssembly in Zig: a core validator and interpreter, and a WASI preview1 host.

This project is incubating. It is unstable, its API will change, and it is not ready to depend on.

`wasm` decodes and validates a core 2.0 binary, then runs it in-process. The model is Lua's embedding shape with wasm's guarantees: a `.wasm` blob as the guest, host functions as the API, numbers across the call boundary, bytes across the guest's linear memory.

The core uses no C and no allocator except at instantiation. Host functions are the only way in or out, and `Limits` caps fuel, memory pages, call depth, and table elements, so the same module, input, and fuel give the same result on every host. `wasm-wasi` runs preview1 programs over a `Capabilities` object the embedder fills in with args, environment, preopens, and an optional `std.Io`.

```zig
const module = try wasm.Module.compile(gpa, bytes, .{});
defer module.deinit();
var inst = try wasm.Instance.spawn(gpa, &module, .{
    .limits = .{ .fuel = 1_000_000, .max_pages = 16 },
    .imports = &.{.{ .module = "env", .name = "log", .func = &hostLog }},
});
defer inst.deinit();
const answer = try inst.call("transform", .{ 42, 7 });
fn hostLog(call: *wasm.Call) wasm.Trap!void {
    const msg = try call.memory().?.read(@intCast(call.arg(0).i32), @intCast(call.arg(1).i32));
    std.debug.print("{s}\n", .{msg});
}
```

## What is in it

- The decoder and validator in `Module.compile` check sections and every function body once. Out-of-scope proposals fail with a named `DecodeError` or `ValidateError`, and `Diagnostics` carries the byte offset and, for body errors, the function index.
- The interpreter executes validated instructions on a shared slot stack. `Limits` caps fuel, memory pages, call depth, stack slots, and table elements; fuel, call-depth, and stack-slot exhaustion trap as `FuelExhausted`, `CallDepthExhausted`, or `OperandStackExhausted`, and memory or table growth returns -1 at its cap.
- The embedding API is `Module`, `Instance`, `Call`, `Value`, and `Results`, with `Import` bindings for host functions, wasm functions exported by another instance (`Import.wasm_func` with `Instance.exportFunc`), globals, memories, and tables. `Instance.call` converts a tuple of Zig values, `Call.memory` reaches guest bytes, and traps carry `TrapInfo`. A `FuncRef` names one function of one instance, so it keeps its meaning when the host passes it between instances, and `Instance.callRef` calls it. Tables and globals that hold a funcref keep its instance's functions alive until `Table.deinit` or `Global.deinit`.
- `wasm-wasi` supplies preview1 through `Capabilities` and `Preview1`. `Capabilities` holds args, environment, preopens, and deterministic PRNG and clock defaults; `Capabilities.initIo` or `bindIo` backs file, stdio, clock, and random calls with `std.Io`; `Preview1.imports` binds all 45 `wasi_snapshot_preview1` functions.
- The WAST runner executes the vendored spec testsuite in `test/testsuite/` with recorded skips, and the acceptance harness builds Zig `wasm32-wasi` and `wasm32-freestanding` guests and compares WASI output with native builds.
- `examples/run.zig` is a small showcase CLI over the same runtime: `wasm-run run` runs a WASI command module with `--dir` preopens and `--env` entries under `Limits`, and `wasm-run call` calls an export of a freestanding module with an `env.log` host import.
- `bench/` times the interpreter over fixed fixtures on `baskingspot/testingx`'s Go-style benchmark engine, and `test/fuzz/` mutates seed modules through decode, validate, spawn, and call.

Not implemented:

- `simd128` (`SimdUnsupported`).
- Threads, atomics, and shared memory (`ThreadsUnsupported`, `AtomicsUnsupported`).
- GC (`GcUnsupported`).
- Exception handling (`ExceptionsUnsupported`).
- Tail calls (`TailCallUnsupported`).
- `memory64` (`Memory64Unsupported`).
- Multiple memories (`MultipleMemories`).
- Multiple tables (`MultiTableUnsupported`).
- `externref` (`ExternRefUnsupported`) and typed references; `funcref` is the only reference type.
- Components and WASI 0.2 or later; the import module is `wasi_snapshot_preview1` (`ComponentUnsupported`).
- Emscripten `env.*` imports; bind them yourself or linking fails as `UnknownImport`.
- Native code generation or JIT; the interpreter is the only backend.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/wasm
```

Add the modules to your build:

```zig
const wasm = b.dependency("wasm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("wasm", wasm.module("wasm"));
exe.root_module.addImport("wasm-wasi", wasm.module("wasm-wasi"));
```

wasm requires Zig 0.17.1 or later in the 0.17 series.

## Documentation

No published guide or API reference while the package is incubating. The `//!` and `///` comments in `src/` state the contract, starting at [`src/root.zig`](src/root.zig). [`examples/README.md`](examples/README.md) describes the showcase CLI and the demo, [`bench/README.md`](bench/README.md) describes the benchmark fixtures and method, and [`test/acceptance/README.md`](test/acceptance/README.md) describes the acceptance guests.

## Work on it

Direnv loads the dev shell, which provides Zig 0.17.1 and `wasm-tools`, plus `qemu-user` on Linux for `just fuzz-x86`. `just ci` runs what CI runs: `just test`, `just wast`, `just acceptance`, `just demo`, `just bench-smoke`, and `just lint`.

`just test` runs the unit tests through `baskingspot/testingx`'s runner, with a filter passed through to the test binaries (`zig build test -- --filter=Decoder`). `just wast` runs the spec suite, `just acceptance` builds and runs the Zig guests, `just demo` runs the CLI showcase (`examples/run.zig` over the demo guests in `examples/`, checked beat by beat by `examples/demo.zig`), `just fuzz` runs the mutation harness, `just fuzz-x86` runs its x86_64 Debug smoke under `qemu-user`, and `just bench` runs the interpreter benchmarks on testingx's Go-style benchmark engine, printing `benchstat`-compatible rows; `just bench-smoke` runs them once as a gate, and [`bench/README.md`](bench/README.md) describes the method.

## License

MIT. See [`LICENSE`](LICENSE). The vendored WebAssembly testsuite in `test/testsuite/` is Apache-2.0; [`THIRD_PARTY.md`](THIRD_PARTY.md) lists its terms and the pinned commit.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
