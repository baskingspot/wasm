# Third-party code and data

wasm is MIT (`LICENSE`). No upstream code is adapted: the validator, the interpreter, and the WASI host are written for this repository from the standard's text. The WebAssembly testsuite defines what that code must do, and ships here as test data.

## WebAssembly testsuite

- Upstream: https://github.com/WebAssembly/testsuite
- License: Apache-2.0, in `test/testsuite/LICENSE`, kept verbatim
- Pinned commit: `8e2554a5363cfc97c12b99604cde12bd04c4e11c`
- Vendored: 2026-12-26

`test/testsuite/` holds the testsuite's 297 `.wast` files, vendored as data: the core suite at the top level, plus `custom/`, `legacy/`, and `proposals/`. The upstream `README.md`, `LICENSE`, `Contributing.md`, `extract-parts.sh`, `update-testsuite.py`, `.gitignore`, and `.github/` are copied alongside them. Do not edit the files; upstream updates them weekly. A script runner reads them at test time. They are not compiled into the library and not in `build.zig.zon`'s `paths`, so a `zig fetch` tarball does not carry them.

## WebAssembly spec core tests

- Upstream: https://github.com/WebAssembly/spec, directory `test/core/`
- License: Apache-2.0, in `test/spec/LICENSE`, a verbatim copy of upstream `test/LICENSE`, which is identical at both tags
- Vendored: 2026-12-29

| Directory           | Tag      | Commit                                     | Files                                                          |
| ------------------- | -------- | ------------------------------------------ | -------------------------------------------------------------- |
| `test/spec/wg-1.0/` | `wg-1.0` | `977f97014c962f7bd1291fcc6d28b41a924882bf` | `br_table.wast`, `globals.wast`, `imports.wast`, `select.wast` |
| `test/spec/wg-2.0/` | `wg-2.0` | `fffc6e12fa454e475455a7b58d3b5dc343980c10` | `memory_grow.wast`                                             |

The testsuite above follows the current specification, so its versions of these scripts mix the core cases with later proposals that this runtime does not implement. The copies here are from the published 1.0 and 2.0 releases. Do not edit them. They are test data under the same terms as the testsuite: not compiled into the library and not in the package.
