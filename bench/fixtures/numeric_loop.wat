;; Tight arithmetic loop: i64 add/mul/SHR/XOR with locals.
(module
  (func (export "numeric_loop") (param $count i64) (result i64)
    (local $i i64)
    (local $acc i64)
    (local $x i64)
    (local.set $acc (i64.const 1))
    (local.set $x (i64.const 0x123456789ABCDEF))
    (block $done
      (loop $loop
        (br_if $done (i64.ge_s (local.get $i) (local.get $count)))
        (local.set $x
          (i64.add
            (i64.mul (local.get $x) (i64.const 1103515245))
            (i64.const 12345)))
        (local.set $acc
          (i64.add
            (local.get $acc)
            (i64.xor (local.get $x) (i64.shr_u (local.get $x) (i64.const 7)))))
        (local.set $acc (i64.mul (local.get $acc) (i64.const 3)))
        (local.set $i (i64.add (local.get $i) (i64.const 1)))
        (br $loop)))
    (local.get $acc))
)
