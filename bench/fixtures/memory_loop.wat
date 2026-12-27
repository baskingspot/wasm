;; Linear memory traffic: an i64 store/load and an i32 store/load per iteration.
(module
  (memory 1)
  (func (export "memory_loop") (param $count i64) (result i64)
    (local $i i64)
    (local $acc i64)
    (local $addr i32)
    (local.set $acc (i64.const 0x9E3779B97F4A7C15))
    (block $done
      (loop $loop
        (br_if $done (i64.ge_s (local.get $i) (local.get $count)))
        (local.set $addr
          (i32.and (i32.wrap_i64 (local.get $i)) (i32.const 0xFF8)))
        (i64.store (local.get $addr) (local.get $i))
        (i32.store
          (i32.add (local.get $addr) (i32.const 32768))
          (i32.wrap_i64 (local.get $i)))
        (local.set $acc
          (i64.add
            (i64.mul (local.get $acc) (i64.const 31))
            (i64.xor
              (i64.load (local.get $addr))
              (i64.extend_i32_u
                (i32.load (i32.add (local.get $addr) (i32.const 32768)))))))
        (local.set $i (i64.add (local.get $i) (i64.const 1)))
        (br $loop)))
    (local.get $acc))
)
