;; Bulk memory: memory.fill then memory.copy over small aligned ranges.
(module
  (memory 1)
  (func (export "bulk_loop") (param $count i64) (result i64)
    (local $i i64)
    (local $acc i64)
    (local $src i32)
    (local $dst i32)
    (local.set $acc (i64.const 0xA5A5A5A5A5A5A5A5))
    (block $done
      (loop $loop
        (br_if $done (i64.ge_s (local.get $i) (local.get $count)))
        (local.set $src
          (i32.and (i32.wrap_i64 (local.get $i)) (i32.const 0x3C)))
        (local.set $dst (i32.add (i32.const 1024) (local.get $src)))
        (memory.fill (local.get $dst) (i32.wrap_i64 (local.get $i)) (i32.const 16))
        (memory.copy
          (i32.add (local.get $dst) (i32.const 64))
          (local.get $dst)
          (i32.const 16))
        (local.set $acc
          (i64.add
            (i64.mul (local.get $acc) (i64.const 33))
            (i64.load32_u (i32.add (local.get $dst) (i32.const 64)))))
        (local.set $i (i64.add (local.get $i) (i64.const 1)))
        (br $loop)))
    (local.get $acc))
)
