# Changelog

All notable changes to wasm are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `Module.compile`, `Instance.spawn`, and `Instance.call` decode, validate, link, and run modules through typed values, results, imports, diagnostics, and named errors.
- `Import.wasm_func` links functions exported by another `Instance` without a host shim. A borrowed funcref result stays valid through the next call on the returning `Instance`, including a call that consumes it, or until `Instance.deinit`. Store it in a `Table` or `Global` for retention until that container's `deinit`.
- The decoder, validator, and interpreter cover a WebAssembly core 2.0 subset with bulk memory, multi-value, sign extension, and funcref tables. The subset also includes nontrapping float-to-int, mutable globals, extended const, and `call_indirect` overlong encodings. SIMD, threads, GC, exception handling, tail calls, memory64, multiple memories, multiple tables, externref, and typed references are out of scope.
- `Limits` caps fuel, memory pages, call depth, value slots, and table elements, with deterministic behavior at every cap.
- `wasm-wasi` binds 45 preview1 imports through `Capabilities` and `Preview1`, with deterministic random and clock defaults. WASI sockets and non-clock `poll_oneoff` subscriptions are unsupported.

### Fixed

- `fd_pread`, `fd_pwrite`, `fd_read`, and `fd_write` cap vectored I/O at the preview1 `u32` byte-count limit and return a successful short operation instead of `OVERFLOW` after side effects.
- `fd_read` returns after the first nonempty iovec on streams and preserves the partial byte count.
- `fd_pread` and `fd_pwrite` return `SPIPE` for stdio and `INVAL` for offsets at or above 2^63.
