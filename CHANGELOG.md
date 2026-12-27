# Changelog

All notable changes to wasm are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `wasm.Module.compile`, `wasm.Instance.spawn`, and `wasm.Instance.call` compile, link, and call a wasm module, with `Value`, `Results`, `Call`, `Imports`, `Diagnostics`, and the named `CompileError`, `SpawnError`, `CallError`, and `Trap` sets.
- `Import.wasm_func` links a wasm function exported by another `Instance` without a host shim, and shared funcref tables and globals retain the owning instance's functions until `Table.deinit` or `Global.deinit`; host-owned globals must call `Global.deinit` to release a stored funcref handle.
- The core decoder, validator, and interpreter cover WebAssembly core 2.0 and the sign-extension, nontrapping float-to-int, multi-value, mutable-globals, extended-const, bulk-memory, funcref reference-types, and `call_indirect` overlong proposals.
- `wasm.Limits` caps fuel, memory pages (`max_pages`), call depth, stack slots (`max_values`), and table elements (`max_table_elements`), with deterministic behavior at every cap.
- `wasm-wasi` provides WASI preview1 through `Capabilities` and `Preview1`, with `Capabilities.initIo` and `bindIo` for `std.Io` and deterministic PRNG and clock defaults.
- `just wast` runs the WAST conformance suite over the vendored spec testsuite, and `just acceptance` runs Zig `wasm32-wasi` and `wasm32-freestanding` guests under `wasm` and `wasm-wasi`.
- `just bench` runs the interpreter benchmarks and `just fuzz` mutates seed modules through decode, validate, spawn, and call.
- `just demo` runs the CLI showcase: `examples/run.zig` is a `wasm-run` CLI where `wasm-run run` executes a WASI command module with `--dir` preopens and `--env` entries under `Limits`, and `wasm-run call` calls an exported function with an `env.log` host import, printed as `[guest] <bytes>`.
- `just acceptance` now runs its guests through `examples/run.zig` and `just ci` includes `just demo`.

### Changed

- `wasm` now depends on `baskingspot/stdx` v0.11.0 for UTF-8 name validation (consumers fetch it automatically; no API change), and development uses `baskingspot/testingx` v0.6.0 for the test runner and Go-style benchmarks (`just bench` emits benchfmt, `benchstat`-compatible rows) and `baskingspot/cli` v0.4.0 for the showcase CLI (`examples/run.zig`); the last two are lazy dev dependencies that consumers do not fetch.
