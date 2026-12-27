# Acceptance guests (short note)

Zig 0.17.1 guest programs for the `docs/slop/design.md` acceptance requirement.
Not wired into `build.zig` or CI yet. Artifacts go to `/tmp`, never the repo.

## Recipes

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

## Observed facts (Zig 0.17.1)

Sizes and imports/exports from a small section parser over the emitted files.

| artifact | bytes | exports | imports |
| --- | ---: | --- | ---: |
| `hello.wasm` | 31,421 | `memory`, `_start` | 28 |
| `args_env_file.wasm` | 54,614 | `memory`, `_start` | 32 |
| `freestanding.wasm` | 145 | `memory`, `__stack_pointer` (global), `hash`, `add` | 0 |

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
