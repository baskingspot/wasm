# wasm: WebAssembly in Zig: a core validator and interpreter, and a WASI preview1 host. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests")]
[group("test")]
test:
    zig build test --summary all

[doc("Run the WebAssembly spec testsuite through the WAST runner (zig build wast -- <paths> selects files; the default is test/testsuite)")]
[group("test")]
wast:
    zig build wast --summary all

[doc("Build the acceptance guests for wasm32-wasi and wasm32-freestanding, run them under wasm and wasm-wasi, and compare with the native builds")]
[group("test")]
acceptance:
    zig build acceptance --summary all

[doc("Run the interpreter benchmarks in ReleaseFast; the numbers are not claims")]
[group("bench")]
bench:
    zig build bench

[doc("Fuzz the decoder, validator, and interpreter with deterministic mutation of seed modules")]
[group("test")]
fuzz:
    zig build fuzz

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint (rules and fmt), nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    ziglint fmt --check src test bench build.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md CHANGELOG.md test/acceptance/README.md docs/slop .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src test bench build.zig
    nix fmt
    oxfmt README.md AGENTS.md CHANGELOG.md test/acceptance/README.md docs/slop .github
    just --fmt

[doc("Everything CI runs: the tests, conformance, acceptance, and lint")]
[group("ci")]
ci: test wast acceptance lint
