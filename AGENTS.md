# AGENTS.md

Working notes for AI coding agents in baskingspot/wasm.

## What this is

WebAssembly in Zig: a core validator and interpreter, and a WASI preview1 host. It is incubating: unstable, with no promises about its API.

The core runtime covers the subset in `docs/slop/design.md`. That file also lists the rejected features. `docs/slop/architecture.md` holds the internal contract for each layer. `docs/slop/recon.md` records the facts checked before the kickoff. Read them before changing the shape.

## Sources of truth

- WebAssembly Core Specification 2.0 (`https://webassembly.github.io/spec/core/`) is the format and semantics authority. `docs/slop/design.md` holds the in-scope feature list and the cut list.
- `WebAssembly/testsuite` mirrors the core spec tests and the proposal tests and is vendored at `test/testsuite/`. Do not edit vendored tests. `test/spec/` holds unmodified core scripts from the `WebAssembly/spec` tags `wg-1.0` and `wg-2.0`, for the cases the vendored suite mixes with later proposals; do not edit those either. Record every skipped case in `docs/slop/wast-skip.txt` and keep the summary in `docs/slop/wast-scope.md`.
- Zig's `std/os/wasi.zig` is the guest-side preview1 list: 45 functions under `wasi_snapshot_preview1`.
- The import module name is `wasi_snapshot_preview1`. WASI 0.2 components, wasm GC, SIMD, threads, and Emscripten are out of scope for v1.

## What the org has

`baskingspot/quic` has the same one-repository, several-modules shape (core, TLS driver, std.Io driver). `baskingspot/testingx` runs tests and benchmarks, `baskingspot/cli` parses flags, and `baskingspot/stdx` holds containers. Zig std has `std.wasm` opcode and type constants only, and `std/os/wasi.zig` is the guest side of the ABI, not a host.

## Environment

Zig 0.17.1 is the minimum, matching `minimum_zig_version` in `build.zig.zon`, and the only supported version. The flake is the tool contract, from `baskingspot/nix`: direnv loads the dev shell from `.envrc`, which provides Zig, `ziglint`, `wasm-tools`, and the base tools. Nothing comes from the system PATH. The shell is already in it, so run commands directly. For another directory's dev shell, use `direnv exec <dir> <command>`. The justfile is the command interface: `just test`, `just wast`, `just acceptance`, `just demo`, `just bench`, `just bench-smoke`, `just fuzz`, `just fuzz-x86` (x86_64 Debug fuzz smoke under `qemu-user` on Linux), `just lint`, and `just ci` (test, wast, acceptance, demo, bench-smoke, lint). Run `just fmt` before you commit.

`build.zig.zon`'s `minimum_zig_version` names the release line, and the flake follows it with `zig.fromBuildZon`. A repo that must also build on the previous release imports that version too, gives it its own shell, and runs the suite there. Say which versions this repo supports here, in this paragraph, so there is one place to look.

`build.zig.zon` pins three baskingspot dependencies. `baskingspot/stdx` v0.12.0 is part of the `wasm` module (`Decoder.zig` and `Name.zig` use its UTF-8 name validation): it is not lazy, and consumers resolve it through the module without adding it to their own `build.zig.zon`. `baskingspot/testingx` v0.7.0 is a lazy dev dependency: the three test binaries (the `wasm` and `wasm-wasi` modules and the `test/fuzz/main.zig` helper tests) run through its simple runner with `--allow-empty-filter` and passthrough args (test output is plain text on stderr; `zig build test -- --filter=Decoder` works), and `just bench` / `just bench-smoke` run `bench/bench.zig` through `testingx.addBench`, emitting benchstat-compatible benchfmt rows with custom metrics `wasm_instr/op` and `sim_instr/op` (`just bench --benchtime=250ms --filter=Numeric`; recorded run in `docs/slop/results/bench-20261226.md`). `baskingspot/cli` v0.4.0 is a lazy dev dependency: only `examples/run.zig` (the showcase CLI, shared by the demo and the acceptance driver) imports it, and a consumer returns from `build.zig` before any dev step. LEB128 decoding stays custom in `Decoder.zig` and `Name.zig` because `stdx.wire` does not enforce Wasm's per-width byte cap.

## Layout

- Unit tests are colocated in `src/` and run with `just test` through testingx's simple runner; the build forwards `--allow-empty-filter` so one filter can be sent to all three test binaries (`zig build test -- --filter=Decoder`).
- `test/testsuite/` is the vendored WebAssembly testsuite; do not edit it. `test/wast/` is the WAST runner behind `just wast`, with this repository's own scripts in `test/wast/fixtures/`. It reads the skip list in `docs/slop/wast-skip.txt` (summary in `docs/slop/wast-scope.md`), compares each script with its counts in `test/wast/expected.txt`, and assembles text modules with `wasm-tools` from the dev shell.
- `test/acceptance/` builds Zig `wasm32-wasi` and `wasm32-freestanding` guests and runs them under `wasm` and `wasm-wasi` through `examples/run.zig` (`just acceptance`); `test/acceptance/check.zig` compares the WASI guests with native builds.
- `examples/` holds the CLI showcase (`just demo`): `run.zig` is the `wasm-run` CLI (`run` a WASI module with `--dir`/`--env` and `Limits`, `call` a freestanding export with an `env.log` host import), `demo.zig` is the driver that runs 5 checked beats, `plugin.zig` is the freestanding guest (`env.log` import, `greet`/`add`/`spin` exports), and `escape.zig` is the WASI guest that tries to leave its preopen through `..` and a symlink. `examples/README.md` describes the flags and beats.
- `test/fuzz/` mutates seed modules through decode, validate, spawn, and call (`just fuzz`); its two helper tests run in `zig build test`, and `just fuzz-x86` runs the x86_64 Debug smoke under `qemu-user`.
- `bench/` holds the interpreter benchmarks (`just bench`, `just bench-smoke`), a testingx Go-style suite in `bench/bench.zig` with the synthetic fuel bodies in `bench/fuel.zig` and fixtures embedded with `@embedFile`; `bench/README.md` describes the method and `docs/slop/results/` holds recorded runs.

## Rules

- Commit messages are one line, `area: summary`, and every commit is signed. Do not rewrite pushed history.
- Gate commands on their exit codes, and claim only what you ran.
- Format with `ziglint fmt` and lint with `ziglint`. `just fmt` and `just lint` run both.
- A dependency a user does not need is lazy. Call `b.dependencyLazy`, and put every use that needs a value inside `if (dep) |d| { ... }`. The first configure pass returns null, and the build runner fetches the package after it. An unwrap outside that block panics, and it reads as a broken build script. A warm `zig-pkg` hides this, so check with `rm -rf zig-pkg .zig-cache && zig build test`.
- Layering: `wasm` never imports `wasm-wasi`, and `wasm-wasi` imports `wasm`. The core does no I/O and reads no clock. Compilation and instantiation take a caller allocator, and `memory.grow` and `table.grow` can reallocate within `Limits`.
- Fuel, memory cap, call depth, and table cap stay in from the start. A change that makes a trap non-deterministic is wrong.
- `docs/slop/design.md` is the scope contract. Changing the cut list or the layering starts there.
- This repo's GitHub settings come from `baskingspot/.github`, with `just settings`. Do not change them by hand.
- To graduate the project, follow the `baskingspot-new-repo` skill: logos, a real README, and the audit passing.

## Changelog

`CHANGELOG.md` is one file, Keep a Changelog format, newest first. Add a bullet
under `## [Unreleased]` in the same change that alters something a user can
notice: the public API, expected behavior, performance a benchmark row would
show, a supported backend, or the build requirements. Docs, CI, and internal
refactors do not need one unless they change how someone uses the package.

Write from the user's side: what changed, and what they must do about it. Name
the symbol, flag, or error. One line, under Added, Changed, Fixed, or Removed.

To release, run `release-prep.py VERSION` in the repo, with the script from
`baskingspot/.github`, review the diff, commit it signed, push, then
`gh workflow run release.yml -f version=X.Y.Z`. The prep moves the Unreleased
section into a dated heading, sets `.version` in `build.zig.zon`, and points the
install command at the tag. The workflow changes no files and creates no commit,
and it refuses a version the changelog does not carry. Do not tag by hand.
