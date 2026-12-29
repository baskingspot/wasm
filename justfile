# wasm: WebAssembly in Zig: a core validator and interpreter, and a WASI preview1 host. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests")]
[group("test")]
test:
    zig build test --summary all

[doc("Run the WebAssembly spec testsuite through the WAST runner; paths select files (just wast test/testsuite/i32.wast), the default is every script, checked against test/wast/expected.txt")]
[group("test")]
wast *ARGS:
    zig build wast --summary all -- {{ ARGS }}

[doc("Build the acceptance guests for wasm32-wasi and wasm32-freestanding, run them under wasm and wasm-wasi, and compare with the native builds")]
[group("test")]
acceptance:
    zig build acceptance --summary all

[doc("Run the CLI showcase: examples/run.zig over the demo guests, checked by examples/demo.zig")]
[group("demo")]
demo:
    zig build demo

[doc("Run the interpreter benchmarks through testingx's Go benchmark engine; args pass through: just bench --benchtime=250ms --filter=Numeric. The numbers are not claims")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the suite builds and runs, without measuring")]
[group("bench")]
bench-smoke:
    zig build bench -- --benchtime=8x --count=1 --no-env

[doc("Fuzz the decoder, validator, and interpreter with deterministic mutation of seed modules; args pass to the binary: just fuzz --iterations 10000")]
[group("test")]
fuzz *ARGS:
    zig build fuzz -- {{ ARGS }}

[doc("Run the x86_64 Debug fuzz smoke under qemu-user, the Debug smoke CI runs natively on its x86_64 host")]
[group("test")]
fuzz-x86:
    zig build fuzz -Dtarget=x86_64-linux -Doptimize=Debug -fqemu -- --iterations 300

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint (rules and fmt), baskingspot-lint, nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src test bench examples build.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md CHANGELOG.md test/acceptance/README.md docs/slop .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src test bench examples build.zig
    nix fmt
    oxfmt README.md AGENTS.md CHANGELOG.md test/acceptance/README.md docs/slop .github
    just --fmt

[doc("Everything CI runs: the tests, conformance, acceptance, demo, benchmark smoke, and lint")]
[group("ci")]
ci: test wast acceptance demo bench-smoke lint
