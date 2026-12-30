<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="wasm" height="48">
  </picture>
</h1>

WebAssembly in Zig: a core validator and interpreter, and a WASI preview1 host.

wasm decodes, validates, and runs a WebAssembly core 2.0 subset: bulk memory, multi-value, sign extension, nontrapping float-to-int, mutable globals, extended const, and funcref tables. `Module.compile` copies the input with your allocator, `Instance.spawn` links imports and preallocates the runtime stacks, and `Instance.call` returns typed `Results`. The core has no C or OS dependency.

`memory.grow` and `table.grow` can reallocate after spawn, within `Limits`. The separate `wasm-wasi` module supplies 45 `wasi_snapshot_preview1` imports over explicit `Capabilities`.

```zig
var module: wasm.Module = try .compile(gpa, bytes, .{});
defer module.deinit();
var inst: wasm.Instance = try .spawn(gpa, &module, .{
    .limits = .{ .fuel = 1_000_000, .max_pages = 16 },
});
defer inst.deinit();
const results = try inst.call("add", .{ 2, 3 });
const answer = results.single().i32;
```

## What is in it

- [Compile and instantiate](https://baskingspot.dev/wasm/#compile-and-instantiate): `Module.compile` owns the input bytes and validates every function body, while `Diagnostics` reports byte offsets and function indices.
- [Call exports](https://baskingspot.dev/wasm/#call-exports): `Instance.call` converts Zig values into `Value`, and `callRef` calls a `FuncRef`. `TrapInfo` attributes traps to an instance and module offset.
- [Host functions](https://baskingspot.dev/wasm/#host-functions): `Import` binds a `HostFn` or another instance's `FuncRef`, and `func_type` checks a fixed host signature at spawn. `Call` carries typed arguments, results, exit requests, and guest memory.
- [Memory and lifetimes](https://baskingspot.dev/wasm/#memory-and-lifetimes): `Memory.read` and `write` check guest bounds, `grow` returns -1 at its cap, and runtime objects have explicit owners.
- [Resource limits](https://baskingspot.dev/wasm/#resource-limits): `Limits` caps fuel, memory pages, call depth, value slots, and table elements.
- [WASI preview1](https://baskingspot.dev/wasm/#wasi-preview1): `Capabilities` holds args, environment, preopens, clocks, and random sources, and `Preview1.imports` binds the 45 preview1 names.

`Module.compile` rejects these features. Depending on the encoding, the error is `error.BadOpcode`, `error.BadValtype`, or a feature-specific error.

Not implemented:

- SIMD.
- Threads, atomics, and shared memory.
- GC, exception handling, and tail calls.
- `memory64`, multiple memories, and multiple tables.
- `externref` and typed references; `funcref` is the only reference type.
- Components and WASI 0.2 or later.
- WASI sockets (`errno.OPNOTSUPP`) and fd readiness or other non-clock `poll_oneoff` subscriptions (`errno.ENOTSUP`).
- Emscripten `env.*` imports; an unbound import fails with `error.UnknownImport`.
- Native code generation; `Module.compile` produces input for the interpreter.

## Install

```sh
zig fetch --save https://baskingspot.dev/wasm/v0.1.0.tar.gz
```

Add the modules to your build:

```zig
const wasm = b.dependency("wasm", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("wasm", wasm.module("wasm"));
exe.root_module.addImport("wasm-wasi", wasm.module("wasm-wasi"));
```

The package name collides with `std.wasm`. Bind the package as `wasmx` when you use both namespaces.

`wasm-wasi` is tested on Linux hosts, and Windows host support is not claimed. wasm builds with Zig 0.17.1 or later in the 0.17 series.

## Documentation

- The [guide](https://baskingspot.dev/wasm/) covers embedding, host functions, memory, lifetimes, limits, and WASI.
- The [API reference](https://baskingspot.dev/wasm/api/) documents every public symbol.
- [`docs/examples/`](docs/examples/) is a separate consumer of the package. `just doc-examples` compiles and runs the guide's examples.
- [`examples/README.md`](examples/README.md) describes the `wasm-run` CLI and its five demo beats.
- [`test/acceptance/README.md`](test/acceptance/README.md) describes the Zig guest programs and native-output comparison.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides the toolchain, `wasm-tools`, and the site tools. `just` lists the recipes, and `just ci` runs what CI runs.

`just guide` serves the guide with live reload. `just doc` builds the guide and API reference into `zig-out/site/wasm/`. `just fuzz` runs the mutation harness, and `just fuzz-x86` runs its x86_64 Debug smoke under `qemu-user` on Linux.

## License

MIT. See [`LICENSE`](LICENSE). [`THIRD_PARTY.md`](THIRD_PARTY.md) lists the vendored WebAssembly testsuite's Apache-2.0 terms and pinned commit. The logo files in `docs/static/` are baskingspot marks and are not covered by the MIT license. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
