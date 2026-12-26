# Recon

Checked on 2026-12-26 before the kickoff, with Zig 0.17.1 from the dev shell.
Every count here came from a command. These are reference points, not
requirements.

## Zig std is the guest side of WASI

- `std/os/wasi.zig` declares 45 `extern "wasi_snapshot_preview1"` functions:
  `args_get`, `args_sizes_get`, `clock_res_get`, `clock_time_get`,
  `environ_get`, `environ_sizes_get`, `fd_advise`, `fd_allocate`, `fd_close`,
  `fd_datasync`, `fd_fdstat_get`, `fd_fdstat_set_flags`,
  `fd_fdstat_set_rights`, `fd_filestat_get`, `fd_filestat_set_size`,
  `fd_filestat_set_times`, `fd_pread`, `fd_prestat_dir_name`,
  `fd_prestat_get`, `fd_pwrite`, `fd_read`, `fd_readdir`, `fd_renumber`,
  `fd_seek`, `fd_sync`, `fd_tell`, `fd_write`, `path_create_directory`,
  `path_filestat_get`, `path_filestat_set_times`, `path_link`, `path_open`,
  `path_readlink`, `path_remove_directory`, `path_rename`, `path_symlink`,
  `path_unlink_file`, `poll_oneoff`, `proc_exit`, `random_get`, `sched_yield`,
  `sock_accept`, `sock_recv`, `sock_send`, `sock_shutdown`.
- A Zig 0.17 hello world (`std.debug.print("hi {d}\n", .{@as(u32, 42)})`)
  built with `-target wasm32-wasi -O ReleaseSmall` is 31,482 bytes. It imports
  28 distinct preview1 functions: the `fd_*` family, most of `path_*`,
  `poll_oneoff`, `proc_exit`, `random_get`, `clock_*`, `environ_*`.
- The link line from `zig build-exe ... --verbose-link` is `wasm-ld ...
  w_zcu.o ... libcompiler_rt.a`. No libc. The imports come from Zig std.
- `zig test t.zig -target wasm32-wasi` cannot execute the test: Zig warns
  that the host cannot run wasm32-wasi binaries and suggests `--test-cmd
  wasmtime --test-cmd-bin`, then the run fails with `InvalidExe`.
- Zig's default CPU for `wasm32-wasi`, from `zig build-exe --show-builtin`, is
  `lime1`: `bulk_memory_opt`, `call_indirect_overlong`, `extended_const`,
  `multivalue`, `mutable_globals`, `nontrapping_fptoint`, `sign_ext`. No
  `reference_types`, no `simd128`.
- `std/Thread.zig`'s `WasiThreadImpl` declares `extern "wasi" fn
  @"thread-spawn"` and uses `memory.atomic.wait32` and `memory.atomic.notify`.
  Threads on wasi need the atomics proposal and the wasi-threads extension.
- `std/wasm.zig` is 676 lines: `Opcode`, `MiscOpcode`, `SimdOpcode`,
  `AtomicsOpcode`, `Valtype`, `RefType`, `Limits`, `Section`, `ExternalKind`,
  and constants. No decoder, no validator, no interpreter.
- A `wasm32-freestanding` module with `export fn add` and `export fn hash`,
  built with `-fno-entry -rdynamic -O ReleaseSmall`, is 157 bytes and imports
  nothing. It exports `memory` and the functions.

## Spec and testsuite

- `WebAssembly/spec` `test/core`: 260 `.wast` files. 97 sit at the top level;
  the rest are in proposal directories (`bulk-memory`, `simd`, `gc`,
  `exceptions`, `memory64`, `multi-memory`, `relaxed-simd`).
- `WebAssembly/testsuite`: 297 `.wast` files. It mirrors the core suite and
  adds `proposals/` (threads, wide-arithmetic, extended-name-section, and
  others). Its README says it updates weekly from the spec repos.
- The files are s-expression scripts. Running them needs a small script
  interpreter that understands `module`, `register`, `invoke`, `get`,
  `assert_return`, `assert_trap`, `assert_invalid`, `assert_malformed`, and
  `assert_unlinkable`.

## Wazero

- README: WebAssembly Core 1.0 and 2.0 compliant, zero dependencies, no CGO.
- Two engines: an interpreter that runs on any Go target, and a compiler with
  amd64 and arm64 backends. The README says the compiler is faster than the
  interpreter by an order of magnitude or more.
- `internal/engine/wazevo` is the compiler: `frontend`, `ssa`, `backend` with
  `isa` for amd64 and arm64. It is a wasm-only SSA compiler.
- `imports/` holds host packages for `assemblyscript`, `emscripten` (for
  `-s STANDALONE_WASM`), and `wasi_snapshot_preview1`.
- The README makes no claim about the component model or wasm 3.0.

## wasmtime and Cranelift

- The tree has `cranelift/` (the code generator), `crates/cranelift/` (the
  wasm to Cranelift translation), `crates/winch/` (single-pass baseline
  compiler), and `pulley/` (portable bytecode interpreter).
- The pipeline: wasm parser and validator, `cranelift-wasm` lowering to
  Cranelift SSA IR, optimizing mid-end, then a per-arch backend. Backends and
  features were not measured here.

## Existing Zig runtimes

From `gh search repos "wasm runtime language:zig"` on 2026-12-26:

- `zwasm/zwasm` (223 stars): "A fast, spec-compliant WebAssembly runtime
  written in Zig."
- `malcolmstill/zware` (416 stars): "Zig WebAssembly Runtime Engine."
- `safx/zig-tiny-wasm-runtime` (20 stars): interpreter for core 2.0.

None was reviewed. The reason to build ours is the org's layering and API, not
an empty field.
