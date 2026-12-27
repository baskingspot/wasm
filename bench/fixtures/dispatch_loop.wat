;; br_table dispatch: four switch arms plus a default, cycled by the index.
(module
  (func (export "dispatch_loop") (param $count i64) (result i64)
    (local $i i64)
    (local $acc i64)
    (local $x i32)
    (local.set $acc (i64.const 1))
    (block $done
      (loop $loop
        (br_if $done (i64.ge_s (local.get $i) (local.get $count)))
        (local.set $x
          (i32.and (i32.wrap_i64 (local.get $i)) (i32.const 7)))
        (block $default
          (block $case3
            (block $case2
              (block $case1
                (block $case0
                  (br_table $case0 $case1 $case2 $case3 $case0 $case1 $case2 $case3 $default
                    (local.get $x)))
                (local.set $acc (i64.add (local.get $acc) (i64.const 3)))
                (br $default))
              (local.set $acc (i64.xor (local.get $acc) (i64.const 5)))
              (br $default))
            (local.set $acc (i64.mul (local.get $acc) (i64.const 7)))
            (br $default))
          (local.set $acc (i64.sub (local.get $acc) (i64.const 11))))
        (local.set $i (i64.add (local.get $i) (i64.const 1)))
        (br $loop)))
    (local.get $acc))
)
