# wasm: WebAssembly in Zig: a core validator and interpreter, and a WASI preview1 host. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

markdown := "README.md AGENTS.md CHANGELOG.md THIRD_PARTY.md examples/README.md bench/README.md test/acceptance/README.md docs/content docs/config.toml docs/slop .github wrangler.jsonc"

[private]
default:
    @just --list

[doc("Unit tests; args pass to both test binaries: just test -- --filter=Decoder")]
[group("test")]
test *ARGS:
    zig build test --summary all {{ ARGS }}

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
    ziglint fmt --check src test bench examples docs/examples build.zig
    nix fmt -- --ci
    oxfmt --check {{ markdown }}
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src test bench examples docs/examples build.zig
    nix fmt
    oxfmt {{ markdown }}
    just --fmt

[doc("Everything CI runs: the tests, conformance, acceptance, demo, benchmark smoke, lint, guide examples, and the site build")]
[group("ci")]
ci: test wast acceptance demo bench-smoke lint doc-examples doc

[doc("Compile and run the guide examples as a separate consumer of the package")]
[group("docs")]
doc-examples:
    cd docs/examples && zig build test --summary all

[doc("Build the site into zig-out/site/wasm/: the guide and the combined wasm and wasm-wasi API reference")]
[group("docs")]
doc: api
    baskingspot-docs build wasm

[doc("Edit the guide with live reload (http://127.0.0.1:1111), API reference included")]
[group("docs")]
guide: api
    baskingspot-docs serve wasm

# The shared theme reads one API document. The root supplies the public names;
# the defining files supply members because docgen does not expand @This() aliases.
[private]
api:
    docgen --root src/root.zig --title wasm --repo-url https://github.com/baskingspot/wasm --rev main --format json --out docs/data/core
    for file in Call Decoder Global Import Instance Memory Module Table trap Validator Value; do docgen --root "src/$file.zig" --title wasm --repo-url https://github.com/baskingspot/wasm --rev main --format json --out "docs/data/definitions/$file" || exit; done
    docgen --root src/wasi/root.zig --title wasm --repo-url https://github.com/baskingspot/wasm --rev main --format json --out docs/data/wasi
    jq -s -f docs/merge-api.jq docs/data/core/api.json docs/data/definitions/*/api.json docs/data/wasi/api.json > docs/data/api.json
    rm -r docs/data/core docs/data/definitions docs/data/wasi

[doc("Deploy the rendered docs to Cloudflare as an assets-only Worker. Needs CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID when the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy
