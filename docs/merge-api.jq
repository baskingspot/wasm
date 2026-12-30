# docgen expands the public root re-exports through the file-struct @This()
# declarations, so each extraction already carries its symbols at their final
# fqn, parent, and depth.
(map(select(.package.root == "src/root.zig"))) as $core_roots
| (map(select(.package.root == "src/wasi/root.zig"))) as $wasi_roots
| if ($core_roots | length) != 1 then error("expected one core API root") else . end
| if ($wasi_roots | length) != 1 then error("expected one WASI API root") else . end
| $core_roots[0] as $core
| $wasi_roots[0] as $wasi
| ([$core.symbols[] | select(.depth == 0) | .fqn]) as $public
| ($core.symbols + $wasi.symbols) as $symbols

# A duplicate fqn also duplicates the HTML id used by the theme. Check both so
# a bad merge fails before Zola renders it.
| if ($symbols | any(.fqn == "")) then error("empty API symbol path") else . end
| if ($symbols | map(.fqn) | unique | length) != ($symbols | length) then
    error("duplicate API symbol path")
  else . end
| if ($symbols | map($core.package.name + "." + .fqn) | unique | length)
    != ($symbols | length) then
    error("duplicate API anchor")
  else . end

# Root aliases and the methods the guide links must all survive extraction.
| (($public + [
    "Module.compile",
    "Instance.spawn",
    "Instance.callRef",
    "Instance.id",
    "Call.setResult",
    "Capabilities.init",
    "Preview1.imports"
  ]) | unique) as $required
| ([$required[] | select(. as $name | [$symbols[].fqn] | index($name) == null)]) as $missing
| if ($missing | length) > 0 then
    error("missing API symbols: " + ($missing | join(", ")))
  else . end

# Qualification changes depth and parent together. Verify the resulting tree.
| ($symbols | map({key: .fqn, value: .depth}) | from_entries) as $depths
| ([
    $symbols[]
    | select(.depth > 0)
    | select(.parent == null or ($depths[.parent] == null) or (.depth != ($depths[.parent] + 1)))
  ]) as $bad_parents
| if ($bad_parents | length) > 0 then error("invalid API parent chain") else . end

| $core
| .symbols = $symbols
| .diagnostics = ($core.diagnostics + $wasi.diagnostics)
| .module_docs += "\n\n" + $wasi.module_docs
