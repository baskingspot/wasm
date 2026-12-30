# Acceptance guests

Zig 0.17.1 guest programs for the `docs/slop/design.md` acceptance requirement.
`zig build acceptance` is the wired entry point; artifacts go to the build
cache, never the repo.

## How `zig build acceptance` runs them

`build.zig` builds everything and runs `test/acceptance/check.zig`:

- `test/acceptance/src/hello.zig`, `args_env_file.zig`, and `stdio.zig` are
  cross-compiled to `wasm32-wasi` (`-O ReleaseSmall`, CPU model `lime1`) and
  also built for the host natively for output comparison.
- `test/acceptance/src/freestanding.zig` is cross-compiled to
  `wasm32-freestanding` (`-O ReleaseSmall`, `lime1`, entry disabled,
  `-rdynamic`).
- `examples/run.zig` is the showcase CLI, built for the host with the `wasm`,
  `wasm-wasi`, and `cli` modules. Usage:
  `run <command> [flags] ...` with two subcommands:
  - `run run [flags] <module.wasm> [-- guest args...]` reads the module,
    creates `Capabilities` with `initIo`, sets argv to
    `[basename(module.wasm), ...guest args]`, sets guest env from `--env K=V`
    (empty by default), adds a read+write preopen for each `--dir PATH` (the
    guest sees the same path string, resolved from the host's cwd), spawns
    the instance with the `--fuel`/`--max-pages`/`--max-call-depth`/
    `--max-values`/`--max-table-elements` limits (defaults 100,000,000 /
    4096 / 512 / 65536 / 65536), and calls `_start`. Exit status comes from
    `proc_exit` (`exitCode`), a normal return is 0, and a trap prints
    `trap: <Name> (function <idx>, offset <off>)` to stderr and exits 1; a
    named function adds `(<name>)` after the index, and another instance
    prints `(instance <id>, function <idx>, offset <off>)`.
  - `run call [flags] <module.wasm> <export> [-- args...]` binds one host
    import, `env.log(i32, i32) -> void`, which reads the guest bytes and
    prints `[guest] <bytes>\n` to stdout, then calls `<export>` with parsed
    integer or float arguments and prints `result: <valtype> <value>` (or
    `result[i]: ...` for several results).
- `test/acceptance/check.zig` is built for the host with the `wasm` module and
  receives the eight artifact paths as positional arguments:
  `hello_native args_env_file_native stdio_native hello_wasm
  args_env_file_wasm stdio_wasm freestanding_wasm run` (the same set is
  accepted via `--native-hello`, `--native-args`, `--native-stdio`,
  `--wasm-hello`, `--wasm-args`, `--wasm-stdio`, `--freestanding`, `--run`).

For `hello` and `args_env_file`, `check` creates two fresh sandbox directories
under `/tmp` (each with a `scratch/` subdirectory), runs the native binary
with a child environment containing `WASM_ACCEPT_ENV=beta`, and runs the
showcase CLI with cwd set to its sandbox:

```sh
run run <hello_wasm>
run run --dir scratch --env WASM_ACCEPT_ENV=beta <args_env_file_wasm> -- alpha
```

The `run` child gets an empty host environment, so `args_env_file` only sees
`WASM_ACCEPT_ENV=beta` through `--env`. `check` compares exit success, stdout
bytes, and stderr bytes and removes the sandboxes.

For `stdio`, `check` spawns the native and wasm runs with a stdin pipe and
compares exit status, stdout, and stderr. `stdio_echo` writes input and closes
the pipe; the guest copies it to stdout through `std.Io.File.Reader.init` and
`std.Io.File.Writer.init`. `stdin_vectors` writes the 3-byte first slice and
keeps the pipe open; the guest reads with `readVec` over two caller buffers
plus its internal buffer, so the WASI `fd_read` receives three iovecs. Each
run has a 5-second read timeout, so a blocked stdin read fails the case
instead of hanging the suite.

For `freestanding`, `check` compiles and spawns the module with no imports and
default limits and checks the exported functions directly. Each case prints
`PASS` or `FAIL` (mismatches include the escaped byte strings), followed by an
`acceptance: N/5 passed` summary; the process exits nonzero if any case fails.

## Manual recipes

The same artifacts can be built by hand:

```sh
zig build-exe test/acceptance/src/hello.zig -target wasm32-wasi \
    -O ReleaseSmall -femit-bin=/tmp/wasm-accept/hello.wasm
zig build-exe test/acceptance/src/args_env_file.zig -target wasm32-wasi \
    -O ReleaseSmall -femit-bin=/tmp/wasm-accept/args_env_file.wasm
zig build-exe test/acceptance/src/stdio.zig -target wasm32-wasi \
    -O ReleaseSmall -femit-bin=/tmp/wasm-accept/stdio.wasm
zig build-exe test/acceptance/src/freestanding.zig -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin=/tmp/wasm-accept/freestanding.wasm
```

Native builds for output comparison:

```sh
zig build-exe test/acceptance/src/hello.zig -O ReleaseSmall \
    -femit-bin=/tmp/wasm-accept/hello.native
zig build-exe test/acceptance/src/args_env_file.zig -O ReleaseSmall \
    -femit-bin=/tmp/wasm-accept/args_env_file.native
zig build-exe test/acceptance/src/stdio.zig -O ReleaseSmall \
    -femit-bin=/tmp/wasm-accept/stdio.native
```

To run one guest by hand, make a sandbox with a `scratch/` directory, build
the showcase CLI (`examples/run.zig`) against the `wasm`, `wasm-wasi`, and
`cli` modules (or take the binary `zig build acceptance` builds), and invoke
it from that directory:

```sh
mkdir -p /tmp/wasm-scratch/scratch
cd /tmp/wasm-scratch
/path/to/run run --dir scratch --env WASM_ACCEPT_ENV=beta \
    /tmp/wasm-accept/args_env_file.wasm -- alpha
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
- `stdio.zig`: argv is `stdio [echo|vectors]`, default `echo`. Both modes use
  `Io.File.Reader.init` and `Io.File.Writer.init` on stdin and stdout with
  16-byte buffers. `echo` copies stdin to stdout until EOF. `vectors` reads
  once with `readVec` over a 3-byte slice and an 8-byte slice, then prints
  `read=<n> first=<bytes>\n`; with the 3-byte input `abc` and an open pipe it
  prints `read=3 first=abc\n`.

## Verified

Compiled `hello`, `args_env_file`, and `freestanding` with the commands above.
Native `args_env_file` with
`WASM_ACCEPT_ENV=beta ./args_env_file.native alpha` and Node 24.22.3 WASI
preview1 (`args: ["args_env_file", "alpha"]`, `preopens: { scratch: ... }`)
produced identical output (shown above), and `hello.wasm` ran under Node WASI
with exit 0. Node also instantiated and called `freestanding.wasm`.
`zig build acceptance` runs the same checks through `wasm` + `wasm-wasi` and
`check`, without Node.
