;; Call overhead: one direct call to a small leaf helper per iteration.
(module
  (func $mix (param $acc i64) (param $i i64) (result i64)
    (i64.xor
      (i64.mul (local.get $acc) (i64.const 6364136223846793005))
      (i64.add (local.get $i) (i64.const 1442695040888963407))))

  (func (export "call_loop") (param $count i64) (result i64)
    (local $i i64)
    (local $acc i64)
    (local.set $acc (i64.const 1))
    (block $done
      (loop $loop
        (br_if $done (i64.ge_s (local.get $i) (local.get $count)))
        (local.set $acc (call $mix (local.get $acc) (local.get $i)))
        (local.set $i (i64.add (local.get $i) (i64.const 1)))
        (br $loop)))
    (local.get $acc))
)
