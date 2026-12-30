# Changelog

All notable changes to wasm are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.1.0] - 2026-12-30

### Added

- `Module.compile`, `Instance.spawn`, and `Instance.call` decode, validate, link, and run modules through typed values, results, imports, diagnostics, and named errors.
- `Instance.spawn` retains the module's shared compiled backing. `Module.deinit` can immediately follow a successful or failed spawn. Independent threads can spawn from one immutable `Module`, while each linked instance graph stays on one thread.
- `FuncRef` identifies one function of one instance. `Instance.exportFunc` and `Instance.funcRef` return one, and `Instance.callRef` calls one. A funcref in `Results` stays valid until the next call on the returning instance or its `deinit`. A `Table` or `Global` retains the function's instance until an entry is overwritten or the container is deinited.
- `Import.wasm_func` links a function exported by another `Instance` without a host shim. `Import.func_type` checks a fixed host signature at spawn and returns `error.ImportTypeMismatch` on a mismatch.
- `Instance.call`, `callValues`, `callFunc`, and `callRef` return `error.ReentrantCall` when a host function calls the instance that is running it. The running call is unchanged.
- `TrapInfo` and start-trap `Diagnostics` attribute traps by instance, function, and module byte offset. `Instance.id` returns a nonzero process-wide ID that is never reused. Direct host traps use the import declaration offset, and frame-entry failures use the resolved function's body offset.
- The decoder, validator, and interpreter cover a WebAssembly core 2.0 subset with bulk memory, multi-value, sign extension, and funcref tables. The subset also includes nontrapping float-to-int, mutable globals, extended const, and `call_indirect` overlong encodings. SIMD, threads, GC, exception handling, tail calls, memory64, multiple memories, multiple tables, externref, and typed references are out of scope.
- `Limits` caps fuel, memory pages, call depth, value slots, and table elements, with deterministic behavior at every cap.
- `wasm-wasi` binds 45 preview1 imports through `Capabilities` and `Preview1`, with deterministic random and clock defaults. `Preview1.imports` supplies every preview1 `func_type`. Host file behavior is tested on Linux, and Windows host support is not claimed. WASI sockets and fd readiness or other non-clock `poll_oneoff` subscriptions are unsupported.
