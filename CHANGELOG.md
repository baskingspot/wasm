# Changelog

All notable changes to wasm are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `wasm.Module.compile`, `wasm.Instance.spawn`, and `wasm.Instance.call` compile, link, and call a wasm module, with `Value`, `Results`, `Call`, `Imports`, `Diagnostics`, and the named `CompileError`, `SpawnError`, `CallError`, and `Trap` sets.
- `Import.wasm_func` links a wasm function exported by another `Instance` without a host shim, and shared funcref tables and globals retain the owning instance's functions until `Table.deinit` or `Global.deinit`; host-owned globals must call `Global.deinit` to release a stored funcref handle.
- The core decoder, validator, and interpreter cover WebAssembly core 2.0 and the sign-extension, nontrapping float-to-int, multi-value, mutable-globals, extended-const, bulk-memory, funcref reference-types, and `call_indirect` overlong proposals, with UTF-8 name validation from `baskingspot/stdx` v0.11.0 fetched automatically by consumers.
- `wasm.Limits` caps fuel, memory pages (`max_pages`), call depth, stack slots (`max_values`), and table elements (`max_table_elements`), with deterministic behavior at every cap.
- `wasm-wasi` provides WASI preview1 through `Capabilities` and `Preview1`, with `Capabilities.initIo` and `bindIo` for `std.Io` and deterministic PRNG and clock defaults.
- `just wast` runs the WAST conformance suite over the vendored spec testsuite, and `just acceptance` runs Zig `wasm32-wasi` and `wasm32-freestanding` guests under `wasm` and `wasm-wasi` through `examples/run.zig` and compares them with native builds.
- `just bench` runs the interpreter benchmarks through `baskingspot/testingx` v0.6.0 and emits benchfmt rows for `benchstat`, and `just fuzz` mutates seed modules through decode, validate, spawn, and call.
- `just demo` runs the CLI showcase through `baskingspot/cli` v0.4.0 and is part of `just ci`: `examples/run.zig` is a `wasm-run` CLI where `wasm-run run` executes a WASI command module with `--dir` preopens and `--env` entries under `Limits`, and `wasm-run call` calls an exported function with an `env.log` host import, printed as `[guest] <bytes>`. The `testingx` and `cli` packages are lazy development dependencies that consumers do not fetch.

### Fixed

- `Instance.spawn` retains compiled Module backing immediately. `Module.deinit` after successful or failed spawn no longer recompiles, allocates during teardown, leaks on allocator failure, or invalidates retained funcref imports.
- Independent host threads can spawn from one immutable Module. Each linked instance graph and its runtime objects remain on one thread.
- Clearing a table or global during a call no longer frees a running or returned funcref's owner. The returning Instance retains funcref `Results` until its next call or deinit. Store the funcref in a Table or Global for longer ownership.
- Memory and table import matching uses the declared maximum instead of the operational growth cap. A smaller `Limits` cap no longer makes an incompatible re-import pass validation.
