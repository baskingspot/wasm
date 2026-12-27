# Acceptance guests

Zig 0.17.1 guest programs for the `docs/slop/design.md` acceptance requirement.
`zig build acceptance` is the wired entry point; artifacts go to the build
cache, never the repo.

## How `zig build acceptance` runs them

`build.zig` builds everything and runs `test/acceptance/check.zig`:

- `test/acceptance/src/hello.zig` and `args_env_file.zig` are cross-compiled
  to `wasm32-wasi` (`-O ReleaseSmall`, CPU model `lime1`) and also built for
  the host natively for output comparison.
- `test/acceptance/src/freestanding.zig` is cross-compiled to
  `wasm32-freestanding` (`-O ReleaseSmall`, `lime1`, entry disabled,
  `-rdynamic`).
- `test/acceptance/run_wasm.zig` is built for the host with the `wasm` and
  `wasm-wasi` modules. Usage: `run_wasm <module.wasm> [guest args...]`. It
  reads the module, creates `Capabilities` with `initIo`, sets argv to
  `["args_env_file", ...guest args]`, forwards the host's `WASM_ACCEPT_ENV`
  if present, adds a read/write preopen named `scratch` (resolved relative to
  its cwd), spawns the instance with fuel 100,000,000 and 4096 memory pages,
  and calls `_start`. Exit status comes from `proc_exit` (`exitCode`), a
  normal return is 0, and a trap prints its name and trap info to stderr and
  exits 1.
- `test/acceptance/check.zig` is built for the host with the `wasm` module and
  receives the six artifact paths as positional arguments:
  `hello_native args_env_file_native hello_wasm args_env_file_wasm
  freestanding_wasm run_wasm` (the same set is accepted via `--native-hello`,
  `--native-args`, `--wasm-hello`, `--wasm-args`, `--freestanding`,
  `--run-wasm`).

For `hello` and `args_env_file`, `check` creates two fresh sandbox directories
under `/tmp` (each with a `scratch/` subdirectory), runs the native binary and
`run_wasm <wasm> [alpha]` with cwd set to its sandbox and a child environment
containing `WASM_ACCEPT_ENV=beta`, then compares exit success, stdout bytes,
and stderr bytes and removes the sandboxes. For `freestanding`, it compiles and
spawns the module with no imports and default limits and checks the exported
functions directly. Each case prints `PASS` or `FAIL` (mismatches include the
escaped byte strings), followed by an `acceptance: N/3 passed` summary; the
process exits nonzero if any case fails.

## Manual recipes

The same artifacts can be built by hand:

```sh
zig build-exe test/acceptance/src/hello.zig -target wasm32-wasi \
    -O ReleaseSmall -femit-bin=/tmp/wasm-accept/hello.wasm
zig build-exe test/acceptance/src/args_env_file.zig -target wasm32-wasi \
    -O ReleaseSmall -femit-bin=/tmp/wasm-accept/args_env_file.wasm
zig build-exe test/acceptance/src/freestanding.zig -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin=/tmp/wasm-accept/freestanding.wasm
```

Native builds for output comparison:

```sh
zig build-exe test/acceptance/src/hello.zig -O ReleaseSmall \
    -femit-bin=/tmp/wasm-accept/hello.native
zig build-exe test/acceptance/src/args_env_file.zig -O ReleaseSmall \
    -femit-bin=/tmp/wasm-accept/args_env_file.native
```

To run one guest by hand, make a sandbox with a `scratch/` directory, build
`run_wasm` against the two modules, and invoke it from that directory:

```sh
mkdir -p /tmp/wasm-scratch/scratch
cd /tmp/wasm-scratch
WASM_ACCEPT_ENV=beta /path/to/run_wasm /tmp/wasm-accept/args_env_file.wasm alpha
```

## Observed facts (Zig 0.17.1)

Sizes and imports/exports from a small section parser over the emitted files.

| artifact             |  bytes | exports                                             | imports |
| -------------------- | -----: | --------------------------------------------------- | ------: |
| `hello.wasm`         | 31,421 | `memory`, `_start`                                  |      28 |
| `args_env_file.wasm` | 54,614 | `memory`, `_start`                                  |      32 |
| `freestanding.wasm`  |    145 | `memory`, `__stack_pointer` (global), `hash`, `add` |       0 |

- `hello.wasm` imports 28 `wasi_snapshot_preview1` functions, matching
  `recon.md`: `proc_exit`, `random_get`, `clock_time_get`, `clock_res_get`,
  `poll_oneoff`, `environ_sizes_get`, `environ_get`, `fd_write`, `fd_read`,
  `fd_close`, `fd_fdstat_get`, `fd_filestat_get`, `fd_filestat_set_size`,
  `fd_filestat_set_times`, `fd_pread`, `fd_pwrite`, `fd_readdir`, `fd_seek`,
  `fd_sync`, `path_open`, `path_create_directory`, `path_filestat_get`,
  `path_link`, `path_readlink`, `path_rename`, `path_remove_directory`,
  `path_symlink`, `path_unlink_file`.
- `args_env_file.wasm` imports the same 28 plus `args_sizes_get`, `args_get`,
  `fd_prestat_get`, `fd_prestat_dir_name` (32 total).
- WASI memories: `hello.wasm` and `args_env_file.wasm` declare min 257 pages,
  no max. `freestanding.wasm` declares min 16 pages, no max, plus one mutable
  i32 global (`__stack_pointer`) that `-rdynamic` exports. No imports.
- Note on `hello.zig`: `std.debug.print` writes to **stderr** (fd 2) in Zig
  0.17, 13 bytes (`hello, world\n`), leaving stdout empty. This is the variant
  that matches `recon.md`'s 31 KB / 28-import figure. Measured alternatives
  using actual stdout: `pub fn main(init: std.process.Init)` with an
  `Io.File.Writer` on `.stdout()` is 45,711 bytes / 30 imports (adds
  `fd_prestat_get`, `fd_prestat_dir_name` from startup preopen scanning);
  `Io.Threaded.global_single_threaded.io()` is 34,513 bytes / 28 imports.

## Guest contracts

- `hello.zig`: prints `hello, world\n`.
- `args_env_file.zig`: argv is `args_env_file [label]`; argv[0] is ignored in
  output so wasm and native agree, argv[1] defaults to `(none)`. Environment
  variable `WASM_ACCEPT_ENV` defaults to `(unset)`. Preopen name is `scratch`
  (on native, a `scratch/` directory under cwd). It writes
  `scratch/note.txt` with `arg=<label> env=<value>\n`, reads it back, and
  prints:
  ```
  argc=2
  arg1=alpha
  env=beta
  file=arg=alpha env=beta
  ```
- `freestanding.zig`: exports `add(i32, i32) -> i32` (wrapping) and
  `hash(u32) -> u32` plus memory. Observed via Node `WebAssembly`:
  `add(2,3)=5`, `add(2147483647,1)=-2147483648`, `hash(0)=0`,
  `hash(1)=1753845952`, `hash(42)=388445122`, `hash(4294967295)=1734902346`.

## Verified

Compiled all three with the commands above. Native `args_env_file` with
`WASM_ACCEPT_ENV=beta ./args_env_file.native alpha` and Node 24.22.3 WASI
preview1 (`args: ["args_env_file", "alpha"]`, `preopens: { scratch: ... }`)
produced identical output (shown above), and `hello.wasm` ran under Node WASI
with exit 0. Node also instantiated and called `freestanding.wasm`.
`zig build acceptance` runs the same checks through `wasm` + `wasm-wasi` and
`check`, without Node.
