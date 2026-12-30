# Showcase CLI

`examples/run.zig` is a small WebAssembly runner and function-call CLI built on
`wasm`, `wasm-wasi`, and `baskingspot/cli` v0.4.0. `zig build demo` (also
`just demo`) builds it and runs it over the demo guests, and `zig build
acceptance` runs the same binary over its guests, so the CLI is exercised by CI
in both places. Artifacts go to the build cache, never the repo.

## Files

- `examples/run.zig`: the CLI (`wasm-run`). `run` executes a `wasm32-wasi`
  command module under a WASI preview1 host with explicit capabilities; `call`
  instantiates a module with one host import (`env.log`) and invokes an
  exported function with parsed arguments.
- `examples/demo.zig`: the native driver behind `just demo`. It creates a fresh
  sandbox under `/tmp` per run, invokes the CLI for each beat, prints the
  command, the child output, and `PASS` or `FAIL`, and exits nonzero on any
  mismatch.
- `examples/plugin.zig`: a `wasm32-freestanding` guest with no entry point and
  `-rdynamic`, importing `env.log(i32, i32) -> void` and exporting `greet`,
  `add`, and `spin`.
- `examples/escape.zig`: a `wasm32-wasi` guest that tries to leave its
  preopened `scratch` directory, once through `../outside/secret.txt` and once
  through a `link/secret.txt` symlink to `../outside`.

## Usage

```sh
wasm-run run [flags] <module.wasm> [-- guest args...]
wasm-run call [flags] <module.wasm> <export> [-- args...]
```

Flags:

- `-h`, `--help`: print usage and exit 0.
- `--fuel N`: guest instructions (default `100000000`).
- `--max-pages N`, `--max-call-depth N`, `--max-values N`,
  `--max-table-elements N`: the matching `wasm.Limits` caps (defaults `4096`,
  `512`, `65536`, `65536`).
- `-d`, `--dir PATH` (run only): preopen `PATH` read+write, resolved from the
  host's working directory and exposed to the guest under the same path string.
- `-e`, `--env K=V` (run only): set one guest environment entry. `run` starts
  with an empty guest environment.

`run` sets guest argv to `[basename(module.wasm), ...guest args]` and calls
`_start`; the exit status is the guest's `proc_exit` code, a normal return is
0, and a trap prints `trap: <Name> (function <idx>, offset <off>)` to stderr
and exits 1. When `Module.functionName` has a name for the function, the trap
adds `(<name>)` after the index. A trap in another instance prints
`trap: <Name> (instance <id>, function <idx>, offset <off>)`.

`call` binds `env.log` to print `[guest] <bytes>` to stdout, then prints each
result as `result: <valtype> <value>` when there is one result or
`result[i]: <valtype> <value>` when there are several, and prints no result
line for a void export. Usage errors print the usage text to stderr and exit 2.

## Demo beats

Each beat prints `== <label>: <title>`, then `$ <command>`, the child output,
and `PASS <label>: <title>`; the run ends with `demo: 5/5 passed`.

| Beat | Command                                                                    | Expected output                                                                                          |
| ---- | -------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------- |
| A    | `run hello.wasm`                                                           | `hello, world` (the guest writes it to stderr)                                                           |
| B    | `run --dir scratch --env WASM_ACCEPT_ENV=beta args_env_file.wasm -- alpha` | `argc=2`, `arg1=alpha`, `env=beta`, `file=arg=alpha env=beta`                                            |
| C    | `run --dir scratch escape.wasm`                                            | `blocked ../outside/secret.txt: AccessDenied` and `blocked link/secret.txt: SymLinkLoop`; no `LEAK` line |
| D    | `call plugin.wasm add 2 3`                                                 | `[guest] hello from wasm` and `result: i64 5`                                                            |
| E    | `call --fuel 500 plugin.wasm spin`                                         | nonzero exit, stderr `trap: FuelExhausted (function 1, offset <off>)`                                    |

The sandbox beat C runs in has `scratch/`, an `outside/secret.txt` neighbor,
and `scratch/link -> ../outside`, so both escape attempts cross the preopen
boundary and the demo asserts the secret's contents never reach stdout.

## Manual run

Build the guests by hand and point the CLI at them:

```sh
zig build-exe examples/escape.zig -target wasm32-wasi \
    -O ReleaseSmall -femit-bin=/tmp/escape.wasm
zig build-exe examples/plugin.zig -target wasm32-freestanding \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin=/tmp/plugin.wasm
```

```sh
mkdir -p /tmp/wasm-demo/scratch
cd /tmp/wasm-demo
/path/to/run run --dir scratch /tmp/escape.wasm
/path/to/run call --fuel 500 /tmp/plugin.wasm spin
```

`zig build demo` prints the cached path to the `run` binary, so a `just demo`
run shows the exact invocation each beat used.
