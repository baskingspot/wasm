# Third-party code and data

wasm is MIT (`LICENSE`). No upstream code is adapted: the validator, the interpreter, and the WASI host are written for this repository from the standard's text. The WebAssembly testsuite defines what that code must do, and ships here as test data.

## WebAssembly testsuite

- Upstream: https://github.com/WebAssembly/testsuite
- License: Apache-2.0, in `test/testsuite/LICENSE`, kept verbatim
- Pinned commit: `8e2554a5363cfc97c12b99604cde12bd04c4e11c`
- Vendored: 2026-12-26

`test/testsuite/` holds the testsuite's 297 `.wast` files, vendored as data: the core suite at the top level, plus `custom/`, `legacy/`, and `proposals/`. The upstream `README.md`, `LICENSE`, `Contributing.md`, `extract-parts.sh`, `update-testsuite.py`, `.gitignore`, and `.github/` are copied alongside them. Do not edit the files; upstream updates them weekly. A script runner reads them at test time. They are not compiled into the library and not in `build.zig.zon`'s `paths`, so a `zig fetch` tarball does not carry them.
