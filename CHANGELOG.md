# Changelog

All notable changes to wasm are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `wasm.Module.compile`, `wasm.Instance.spawn`, and `wasm.Instance.call` compile, link, and call a wasm module, with `Value`, `Results`, `Call`, `Imports`, `Diagnostics`, and the named `CompileError`, `SpawnError`, `CallError`, and `Trap` sets. Spawn retains compiled Module backing, so `Module.deinit` can immediately follow successful or failed spawn without teardown allocation or recompilation. Independent host threads can spawn from one immutable Module while each linked instance graph remains on one thread.
- `FuncRef` names one function of one instance and keeps that identity through results, arguments, globals, tables, and host callbacks. `Instance.exportFunc` and `Instance.funcRef` return one, `Instance.callRef` calls one, and `==` compares two. A `FuncRef` in `Results` stays valid until the next call on the returning Instance or its deinit, and that call can consume it. A `Table` or `Global` keeps the function's instance alive until it is overwritten or deinited, so store a `FuncRef` there for longer ownership and deinit host-created ones.
- `Import.wasm_func` takes a `FuncRef` and links a wasm function exported by another `Instance` without a host shim.
- `Instance.call`, `callValues`, `callFunc`, and `callRef` return `error.ReentrantCall` when a host function calls the instance that is running it. The running call is not affected.
- The core decoder, validator, and interpreter cover WebAssembly core 2.0 and the sign-extension, nontrapping float-to-int, multi-value, mutable-globals, extended-const, bulk-memory, funcref reference-types, and `call_indirect` overlong proposals, with UTF-8 name validation from `baskingspot/stdx` v0.11.0 fetched automatically by consumers.
- `wasm.Limits` caps fuel, memory pages (`max_pages`), call depth, stack slots (`max_values`), and table elements (`max_table_elements`), with deterministic behavior at every cap. Memory and table import matching uses the declared maximum independently of these operational growth caps.
- `wasm-wasi` provides WASI preview1 through `Capabilities` and `Preview1`, with `Capabilities.initIo` and `bindIo` for `std.Io` and deterministic PRNG and clock defaults.
- `just wast` runs the WAST conformance suite over the vendored spec testsuite, and `just acceptance` runs Zig `wasm32-wasi` and `wasm32-freestanding` guests under `wasm` and `wasm-wasi` through `examples/run.zig` and compares them with native builds.
- `just bench` runs the interpreter benchmarks through `baskingspot/testingx` v0.6.0 and emits benchfmt rows for `benchstat`, and `just fuzz` mutates seed modules through decode, validate, spawn, and call.
- `just demo` runs the CLI showcase through `baskingspot/cli` v0.4.0 and is part of `just ci`: `examples/run.zig` is a `wasm-run` CLI where `wasm-run run` executes a WASI command module with `--dir` preopens and `--env` entries under `Limits`, and `wasm-run call` calls an exported function with an `env.log` host import, printed as `[guest] <bytes>`. The `testingx` and `cli` packages are lazy development dependencies that consumers do not fetch.

### Fixed

- `memory.grow(0)` and `table.grow(0)` return the shared object's current size when another instance grew it past the caller's cap.
- `TrapInfo` and start-trap `Diagnostics` locate direct host and frame-entry failures. `Instance.id` attributes cross-instance traps without exposing pointers.
