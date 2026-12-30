# WAST scope and skip list

Status: v1 scope classification of the vendored `test/testsuite/` corpus (297 `.wast` files). This is the companion to [design.md](design.md) and the WAST runner section of [architecture.md](architecture.md). [wast-skip.txt](wast-skip.txt) holds the machine-readable skip list; this file records the rules, counts, and notes for the runner implementer.

## Counts

| Item                                 | Count |
| ------------------------------------ | ----: |
| Total `.wast` files                  |   297 |
| In-scope files                       |    83 |
| File-level skipped files             |   214 |
| In-scope files with line-level skips |    44 |
| In-scope files with no skips         |    39 |
| Line-level skip entries              |  2699 |

All 297 files are classified exactly once: 214 file-level skips plus 83 in-scope files.

## Classification rules

In scope: WebAssembly core 2.0 semantics with the v1 cut from design.md: i32/i64/f32/f64, control flow, memory, one table, globals, locals, calls, `select`, conversions, sign extension, nontrapping float-to-int, multi-value, mutable globals, extended const, bulk memory, reference types restricted to `funcref`, one memory, and binary-format modules. Text modules are in scope: the runner assembles them to binary with the external `wasm-tools` CLI added to the dev shell.

Out of scope: SIMD (`simd128`, `relaxed-simd`), threads/atomics/shared memory, GC and typed function references (including typed refs `(ref ...)` and table initializer expressions), exception handling (`tag`, `throw*`, `try_table`, `legacy/*`), tail calls, memory64, multiple memories, multiple tables, custom page sizes, compact import sections, custom descriptors, extended name section, wide arithmetic, WAT custom annotations, and out-of-cut feature cases embedded in otherwise in-scope core files.

`(module quote ...)` is text-format source expected to fail at text level. It is out of our binary decoder and is line-skipped; the runner should auto-skip `(module quote ...)` and text-malformed cases. Files that mix binary/text modules with quote cases stay in scope with the quote cases listed at line level.

Line-level entries name the top-level form (`module`, `register`, `invoke`, or `assert_*`) by its 1-based starting line. When a module definition needs a skip, every following action/assertion that depends on the current module is also listed (as a cascaded dependency), as are registrations of skipped modules and modules importing a skipped registered module. That makes the list directly usable with exact-line matching.

## Scripts outside the vendored suite

The vendored suite follows the 3.0 specification. Some of its core scripts put
externref, a second table, or an exception tag in the first module, and the
dependent assertions are skipped with it. These scripts put the core cases back.
The counts in the sections below cover `test/testsuite/` only.

| Script                                  | Replaces                                                                 |
| --------------------------------------- | ------------------------------------------------------------------------ |
| `test/spec/wg-1.0/br_table.wast`        | The return assertions of `br_table.wast`, all skipped                    |
| `test/spec/wg-1.0/select.wast`          | The return and trap assertions of `select.wast`, all skipped             |
| `test/spec/wg-1.0/globals.wast`         | The return and trap assertions of `global.wast`, all skipped             |
| `test/spec/wg-1.0/imports.wast`         | The cases of `imports.wast` that import from its first module            |
| `test/spec/wg-2.0/memory_grow.wast`     | `memory_grow.wast`, skipped as multi-memory                              |
| `test/wast/fixtures/funcref_table.wast` | Funcref cases for `table_{fill,get,set,size}.wast`, skipped as externref |

`wg-1.0/imports.wast` has 19 line-level skips: 16 quote cases, and three
`assert_invalid` cases for the single-table rule that core 2.0 lifted. This
runtime rejects those modules too, but as an unsupported feature, so passing them
would claim conformance to a rule that no longer exists. The `wg-2.0` version is
not used because its first module has two tables.

## Out-of-scope categories (file-level skips)

| Category                 | Files | What it covers                                                                                                                                                                                                                                        |
| ------------------------ | ----: | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `simd128`                |    59 | `simd_*.wast` (v128, all SIMD lanes/loads/stores/conversions, including `simd_memory-multi.wast`)                                                                                                                                                     |
| `relaxed-simd`           |     7 | `relaxed_*`, `i8x16_relaxed_swizzle.wast`, `i16x8_relaxed_q15mulr_s.wast`, `i32x4_relaxed_trunc.wast`                                                                                                                                                 |
| `threads`                |     4 | `proposals/threads/*` (atomics, shared memory, thread imports/exports/memory)                                                                                                                                                                         |
| `wide-arithmetic`        |     2 | `proposals/wide-arithmetic/*`                                                                                                                                                                                                                         |
| `compact-import-section` |     3 | `proposals/compact-import-section/*`                                                                                                                                                                                                                  |
| `custom-descriptors`     |    14 | `proposals/custom-descriptors/*` (descriptors, exact types, GC casts)                                                                                                                                                                                 |
| `custom-page-sizes`      |     5 | `proposals/custom-page-sizes/*` (including the i64 max variant)                                                                                                                                                                                       |
| `extended-name-section`  |     2 | `proposals/extended-name-section/*` (name section extensions and name annotations)                                                                                                                                                                    |
| `exception-handling`     |    10 | `tag.wast`, `throw.wast`, `throw_ref.wast`, `try_table.wast`, `cast.wast`, `legacy/*` (legacy EH tests)                                                                                                                                               |
| `tail-calls`             |     3 | `return_call.wast`, `return_call_indirect.wast`, `return_call_ref.wast`                                                                                                                                                                               |
| `gc/typed-refs`          |    26 | array/struct/i31/type-* tests, `ref*.wast` GC cases, `extern.wast`, `binary-gc.wast`, `table-sub.wast`, `call_ref.wast`, `br_on_*` casts                                                                                                              |
| `annotations`            |     4 | `annotations.wast` and `custom/*` (WAT custom annotations; uses `assert_malformed_custom`/`assert_invalid_custom`)                                                                                                                                    |
| `memory64`               |    26 | `*64.wast`, `memory64*.wast`, `memory_copy_mixed.wast`, `table_copy_mixed.wast` (memory64 and mixed memory64/multi-memory)                                                                                                                            |
| `multi-memory`           |    41 | Generated multi-memory variants (`address0/1`, `align0`, `binary0`, `data0/1`, `exports0`, `imports0-4`, `linking0-3`, `load0-2`, `store0-2`, `memory_*0..3`, `memory_grow.wast`, `memory_size_import.wast`, `memory-multi.wast`, `traps0.wast`, ...) |
| `externref/multi-table`  |     4 | `table_fill.wast`, `table_get.wast`, `table_set.wast`, `table_size.wast` (all tests use externref tables and/or multiple tables)                                                                                                                      |
| `externref/typed-refs`   |     2 | `local_init.wast`, `ref_null.wast` (modules mix externref/GC/exnref types)                                                                                                                                                                            |
| `mixed-core-out`         |     1 | `instance.wast` (exception-handling tags, multi-memory, multi-table, module instance/definition syntax)                                                                                                                                               |
| `inline-module`          |     1 | `inline-module.wast` (bare module fields, not a WAST module directive)                                                                                                                                                                                |

Category counts sum to 214 skipped files.

## In-scope files

83 files. By module form: 75 contain text modules, 11 contain binary modules (6 are binary-only: `binary-leb128.wast`, `binary.wast`, `custom.wast`, `utf8-custom-section-id.wast`, `utf8-import-field.wast`, `utf8-import-module.wast`), and 33 contain quote cases (2 are quote-only: `obsolete-keywords.wast`, `utf8-invalid-encoding.wast`).

```text
address.wast
align.wast
binary-leb128.wast
binary.wast
block.wast
br.wast
br_if.wast
br_table.wast
bulk.wast
call.wast
call_indirect.wast
comments.wast
const.wast
conversions.wast
custom.wast
data.wast
elem.wast
endianness.wast
exports.wast
f32.wast
f32_bitwise.wast
f32_cmp.wast
f64.wast
f64_bitwise.wast
f64_cmp.wast
fac.wast
float_exprs.wast
float_literals.wast
float_memory.wast
float_misc.wast
forward.wast
func.wast
func_ptrs.wast
global.wast
i32.wast
i64.wast
id.wast
if.wast
imports.wast
int_exprs.wast
int_literals.wast
labels.wast
left-to-right.wast
linking.wast
load.wast
local_get.wast
local_set.wast
local_tee.wast
loop.wast
memory.wast
memory_copy.wast
memory_fill.wast
memory_init.wast
memory_redundancy.wast
memory_size.wast
memory_trap.wast
names.wast
nop.wast
obsolete-keywords.wast
ref_func.wast
ref_is_null.wast
return.wast
select.wast
skip-stack-guard-page.wast
stack.wast
start.wast
store.wast
switch.wast
table.wast
table_copy.wast
table_grow.wast
table_init.wast
token.wast
traps.wast
type.wast
unreachable.wast
unreached-invalid.wast
unreached-valid.wast
unwind.wast
utf8-custom-section-id.wast
utf8-import-field.wast
utf8-import-module.wast
utf8-invalid-encoding.wast
```

## Line-level skips

2699 entries across 44 in-scope files (39 in-scope files run clean). Reason classes overlap when a case needs several features:

| Reason class                            |                                        Entries |
| --------------------------------------- | ---------------------------------------------: |
| `(module quote ...)` / text-format      | 642 (637 quote cases + 5 dependent assertions) |
| externref                               |                                            450 |
| multi-table                             |                                           1736 |
| typed-ref/GC (incl. table initializers) |                                            430 |
| exception-handling                      |                                             68 |
| cascaded from a skipped module          |                                           1836 |

Per-file line-level counts:

| File                         | Entries |
| ---------------------------- | ------: |
| `address.wast`               |       1 |
| `align.wast`                 |      49 |
| `binary.wast`                |       2 |
| `block.wast`                 |      15 |
| `br.wast`                    |       1 |
| `br_if.wast`                 |       1 |
| `br_table.wast`              |     164 |
| `call.wast`                  |       2 |
| `call_indirect.wast`         |      26 |
| `comments.wast`              |      13 |
| `const.wast`                 |      76 |
| `data.wast`                  |       3 |
| `elem.wast`                  |      43 |
| `exports.wast`               |       4 |
| `f32.wast`                   |       2 |
| `f64.wast`                   |       2 |
| `float_literals.wast`        |      78 |
| `func.wast`                  |      36 |
| `global.wast`                |      76 |
| `i32.wast`                   |       2 |
| `i64.wast`                   |       2 |
| `id.wast`                    |       6 |
| `if.wast`                    |      28 |
| `imports.wast`               |      79 |
| `int_literals.wast`          |      20 |
| `linking.wast`               |      52 |
| `load.wast`                  |      13 |
| `local_tee.wast`             |       1 |
| `loop.wast`                  |      15 |
| `memory.wast`                |       4 |
| `obsolete-keywords.wast`     |      11 |
| `ref_is_null.wast`           |      20 |
| `select.wast`                |     127 |
| `start.wast`                 |       1 |
| `store.wast`                 |       7 |
| `table.wast`                 |      33 |
| `table_copy.wast`            |    1160 |
| `table_grow.wast`            |      44 |
| `table_init.wast`            |     246 |
| `token.wast`                 |      27 |
| `type.wast`                  |       2 |
| `unreached-invalid.wast`     |       8 |
| `unreached-valid.wast`       |      11 |
| `utf8-invalid-encoding.wast` |     186 |

Largest skips are generated suites whose valid modules embed out-of-cut features: `table_copy.wast` (two tables t0/t1 in 40 generated modules; the single-table tail of the file remains runnable), `table_init.wast` (same two-table pattern in its generated modules), `br_table.wast` (one main module mixes externref, multi-table, and typed-ref functions; its sizeable `assert_invalid` tail is runnable), and `select.wast` (main module mixes externref/multi-table/typed refs; its `assert_invalid` cases are runnable).

## Runner notes

- Text modules (2786 module forms across in-scope files) are assembled to binary with the dev-shell `wasm-tools` CLI; binary modules (796 forms) go straight to `Module.compile`. `wasm-tools` is a runner dependency only, not a library dependency.
- `(module quote ...)` cases: 637 top-level quote cases across 33 in-scope files; module forms total 637 quote, 2786 text, 796 binary. The runner should auto-skip quote/text-malformed cases; `wast-skip.txt` still records each quote case line.
- Registered modules / linking: 9 in-scope files use `register`: `elem.wast`, `global.wast`, `imports.wast`, `linking.wast`, `ref_func.wast`, `table.wast`, `table_copy.wast`, `table_grow.wast`, `table_init.wast`. 2 in-scope files use `assert_unlinkable`/`assert_uninstantiable`: `imports.wast`, `linking.wast`. Skipped modules that are registered make later modules importing that name cascade; these are listed as line skips. Note `imports.wast` registers `test` from a module that exports tags, so most `import "test"` cases cascade.
- `assert_exhaustion` files: `call.wast`, `call_indirect.wast`, `fac.wast`, `skip-stack-guard-page.wast`; all are in scope. `skip-stack-guard-page.wast` runs clean; `call.wast` and `call_indirect.wast` have quote skips.
- `either` usage appears in `bulk.wast`, `data.wast`, `table_grow.wast` (comments/commented-out `(either ...)` text; no runner directive needed).
- `ref_func.wast` is pure funcref and runs clean. `extern.wast` is GC anyref/extern conversions and is skipped.
- Binary-only runnable files: binary-leb128.wast, binary.wast, custom.wast and the three utf8-* binary files; note `binary.wast` has two typed-ref s33 cases skipped at lines 1237 and 1246. `binary0.wast` is a multi-memory variant and is file-skipped.
- Surprises from the vendored corpus (newer proposals merged into top-level core-named files): exception-handling tags in `imports.wast`, `linking.wast`, `exports.wast`, `instance.wast`; multi-memory in `memory_grow.wast`, `memory_size_import.wast`, `imports0-4`, `linking0-3`, and the numbered shards; multi-table in `table_copy.wast`/`table_init.wast`; GC/typed refs in `br_table.wast`, `select.wast`, `elem.wast`, `global.wast`, `local_init.wast`, `ref_null.wast`, `unreached-invalid.wast`, `unreached-valid.wast`, `br_if.wast`, `func.wast`, and `local_tee.wast`; table initializer expressions (GC encoding 0x40) in `global.wast`, `table.wast`, and elem binary modules; and WAT custom-annotation tests in `annotations.wast` and `custom/*`.
- `table_fill.wast`, `table_get.wast`, `table_set.wast`, `table_size.wast`, `ref_null.wast`, `local_init.wast`, and `instance.wast` are top-level core names but have no runnable v1 cases, so they are file-level skipped with feature reasons rather than hundreds of dependent line entries. If the runner gains externref/multi-table support later, review these categories first.

## Observed results (2026-12-26)

Full run (`PATH=/nix/store/6raviiiw7hk2anygmfq4nv4qz59lynnj-wasm-tools-1.264.0/bin:$PATH zig build wast`) exits 0:

| Result                    | Count |
| ------------------------- | ----: |
| Command assertions passed | 25411 |
| Failed                    |     0 |
| Skipped                   |  2913 |
| Files run                 |   297 |
| Failed files              |     0 |
| File-skipped files        |   214 |

Divergences recorded during this run, beyond the feature classes above, are
cases where the vendored 3.0 testsuite expects core-3.0 behaviour while v1
follows core 2.0:

- `memory.wast:8`, `table.wast:9`: `(module definition ...)` text form. The
  script parser accepts the optional `definition` keyword as a text module,
  but `wasm-tools parse` rejects the keyword, so both cases are line-skipped.
- `data.wast:94`, `data.wast:95`, `elem.wast:199`, `elem.wast:203`,
  `global.wast:373`, `global.wast:374`: 3.0 allows `global.get` of a defined
  immutable global inside a constant expression; v1 follows core 2.0, where
  only imported immutable globals are valid.
- `align.wast:967`, `align.wast:986`: 3.0 multi-memory memop flags encoding.
  The 3.0 binary format classifies the flags byte as malformed; v1 decodes the
  memory index bits and reports a validation alignment error instead.
- `align.wast:1016`: the `offset=0xFFFF_FFFF_FFFF_FFFF
  align=0x8000_0000_0000_0000` text form is rejected by `wasm-tools parse`,
  so the `assert_invalid` case cannot be assembled.

Runner behaviour added for the observed run:

- `comments.wast`: an atom ends before a `;;` line-comment marker, so
  `module;;comment` tokenizes as the atom `module` plus a comment.
- `names.wast`: `\u{...}` escapes accept digit-separating underscores
  (`\u{1_F600}`); raw bidirectional-control code points are rewritten to
  `\u{...}` escapes before `wasm-tools parse`, because its confusing-unicode
  lint rejects the raw bytes even though the spec tests require those names.
- Module-to-module function imports bind through `Import.wasm_func` (the
  provider instance's `Core`), so `Instance.spawn` compares the provider's
  actual `FuncType` with the importer's declared type and cross-instance calls
  run on the shared stack instead of re-entering `Instance.callFunc`.
- Every spawned instance stays alive until the end of its script file, since
  shared tables and globals can keep its functions reachable after a later
  `module` command replaces the current instance.
