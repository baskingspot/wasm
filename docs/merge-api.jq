# docgen does not associate methods with a file-struct's @This() alias.
# These files need their declarations qualified under the public file type.
def owner:
  {
    "src/Call.zig": "Call",
    "src/Global.zig": "Global",
    "src/Import.zig": "Import",
    "src/Instance.zig": "Instance",
    "src/Memory.zig": "Memory",
    "src/Module.zig": "Module",
    "src/Table.zig": "Table"
  }[.];

# Keep declarations re-exported at the package root at depth 0. Qualify every
# other declaration from an owner file, including its methods and nested types.
def qualify($public; $owner):
  . as $symbol
  | ($symbol.fqn | split(".")[0]) as $top
  | if ($public | index($top)) then
      if $top == $owner then
        $symbol | .kind = "struct" | .signature = ("pub const " + $owner + " = struct")
      else
        $symbol
      end
    elif $owner != null then
      $symbol
      | .fqn = ($owner + "." + .fqn)
      | .parent = (
          if .parent == null then $owner else $owner + "." + .parent end
        )
      | .depth += 1
    else
      empty
    end;

(map(select(.package.root == "src/root.zig"))) as $core_roots
| (map(select(.package.root == "src/wasi/root.zig"))) as $wasi_roots
| if ($core_roots | length) != 1 then error("expected one core API root") else . end
| if ($wasi_roots | length) != 1 then error("expected one WASI API root") else . end
| $core_roots[0] as $core
| $wasi_roots[0] as $wasi
| (map(select(
    .package.root != "src/root.zig" and .package.root != "src/wasi/root.zig"
  ))) as $definitions
| ([$core.symbols[] | select(.depth == 0) | .fqn]) as $public
| ([
    $definitions[]
    | . as $document
    | ($document.package.root | owner) as $owner
    | $document.symbols[]
    | qualify($public; $owner)
  ]) as $core_symbols
| ($core_symbols + $wasi.symbols) as $symbols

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
| .diagnostics = ($core.diagnostics + [$definitions[].diagnostics[]] + $wasi.diagnostics)
| .module_docs += "\n\n" + $wasi.module_docs
