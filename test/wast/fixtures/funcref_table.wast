;; Funcref cases for the table instructions, written for this repository.
;;
;; The upstream table_fill, table_get, table_set, and table_size scripts use
;; externref tables, which are outside the v1 scope, so upstream never reaches
;; these instructions here. Expected results follow the core 2.0 execution rules.

(module
  (type $ret (func (result i32)))
  (table $t 10 funcref)
  (elem declare func $a $b)
  (func $a (result i32) (i32.const 11))
  (func $b (result i32) (i32.const 22))

  (func (export "fill-a") (param i32 i32)
    (table.fill $t (local.get 0) (ref.func $a) (local.get 1)))
  (func (export "fill-b") (param i32 i32)
    (table.fill $t (local.get 0) (ref.func $b) (local.get 1)))
  (func (export "fill-null") (param i32 i32)
    (table.fill $t (local.get 0) (ref.null func) (local.get 1)))
  (func (export "set-a") (param i32)
    (table.set $t (local.get 0) (ref.func $a)))
  (func (export "set-null") (param i32)
    (table.set $t (local.get 0) (ref.null func)))
  (func (export "move") (param i32 i32)
    (table.set $t (local.get 0) (table.get $t (local.get 1))))
  (func (export "is-null") (param i32) (result i32)
    (ref.is_null (table.get $t (local.get 0))))
  (func (export "call") (param i32) (result i32)
    (call_indirect $t (type $ret) (local.get 0)))
  (func (export "size") (result i32) (table.size $t))
)

;; A new table holds null in every slot.
(assert_return (invoke "size") (i32.const 10))
(assert_return (invoke "is-null" (i32.const 0)) (i32.const 1))
(assert_return (invoke "is-null" (i32.const 9)) (i32.const 1))
(assert_trap (invoke "call" (i32.const 0)) "uninitialized element")

;; table.fill writes [start, start + length) and nothing else.
(assert_return (invoke "fill-a" (i32.const 2) (i32.const 3)))
(assert_return (invoke "is-null" (i32.const 1)) (i32.const 1))
(assert_return (invoke "call" (i32.const 2)) (i32.const 11))
(assert_return (invoke "call" (i32.const 3)) (i32.const 11))
(assert_return (invoke "call" (i32.const 4)) (i32.const 11))
(assert_return (invoke "is-null" (i32.const 5)) (i32.const 1))

;; A second fill overwrites part of the first.
(assert_return (invoke "fill-b" (i32.const 4) (i32.const 2)))
(assert_return (invoke "call" (i32.const 3)) (i32.const 11))
(assert_return (invoke "call" (i32.const 4)) (i32.const 22))
(assert_return (invoke "call" (i32.const 5)) (i32.const 22))
(assert_return (invoke "is-null" (i32.const 6)) (i32.const 1))

;; Filling with null clears the slots.
(assert_return (invoke "fill-null" (i32.const 3) (i32.const 2)))
(assert_return (invoke "call" (i32.const 2)) (i32.const 11))
(assert_return (invoke "is-null" (i32.const 3)) (i32.const 1))
(assert_return (invoke "is-null" (i32.const 4)) (i32.const 1))
(assert_return (invoke "call" (i32.const 5)) (i32.const 22))

;; A fill can end at the table size, and a zero length is legal there.
(assert_return (invoke "fill-a" (i32.const 9) (i32.const 1)))
(assert_return (invoke "call" (i32.const 9)) (i32.const 11))
(assert_return (invoke "fill-b" (i32.const 9) (i32.const 0)))
(assert_return (invoke "call" (i32.const 9)) (i32.const 11))
(assert_return (invoke "fill-a" (i32.const 10) (i32.const 0)))

;; An out-of-bounds fill traps and writes no slot.
(assert_trap (invoke "fill-a" (i32.const 11) (i32.const 0)) "out of bounds table access")
(assert_trap (invoke "fill-b" (i32.const 8) (i32.const 3)) "out of bounds table access")
(assert_return (invoke "is-null" (i32.const 8)) (i32.const 1))
(assert_return (invoke "call" (i32.const 9)) (i32.const 11))
(assert_trap (invoke "fill-b" (i32.const 0) (i32.const -1)) "out of bounds table access")
(assert_trap (invoke "fill-b" (i32.const -1) (i32.const 1)) "out of bounds table access")
(assert_return (invoke "is-null" (i32.const 0)) (i32.const 1))

;; table.get and table.set: bounds, null, and a reference moved between slots.
(assert_return (invoke "set-a" (i32.const 0)))
(assert_return (invoke "call" (i32.const 0)) (i32.const 11))
(assert_return (invoke "move" (i32.const 1) (i32.const 5)))
(assert_return (invoke "call" (i32.const 1)) (i32.const 22))
(assert_return (invoke "set-null" (i32.const 1)))
(assert_return (invoke "is-null" (i32.const 1)) (i32.const 1))
(assert_return (invoke "call" (i32.const 5)) (i32.const 22))
(assert_trap (invoke "is-null" (i32.const 10)) "out of bounds table access")
(assert_trap (invoke "is-null" (i32.const -1)) "out of bounds table access")
(assert_trap (invoke "set-a" (i32.const 10)) "out of bounds table access")
(assert_trap (invoke "set-a" (i32.const -1)) "out of bounds table access")
(assert_trap (invoke "set-null" (i32.const 10)) "out of bounds table access")
(assert_trap (invoke "call" (i32.const 10)) "undefined element")

;; table.grow fills the new slots with its operand and stops at the maximum.
(module
  (type $ret (func (result i32)))
  (table $t 1 5 funcref)
  (elem declare func $a)
  (func $a (result i32) (i32.const 11))
  (func (export "grow-a") (param i32) (result i32)
    (table.grow $t (ref.func $a) (local.get 0)))
  (func (export "grow-null") (param i32) (result i32)
    (table.grow $t (ref.null func) (local.get 0)))
  (func (export "is-null") (param i32) (result i32)
    (ref.is_null (table.get $t (local.get 0))))
  (func (export "call") (param i32) (result i32)
    (call_indirect $t (type $ret) (local.get 0)))
  (func (export "size") (result i32) (table.size $t))
)

(assert_return (invoke "grow-a" (i32.const 0)) (i32.const 1))
(assert_return (invoke "size") (i32.const 1))
(assert_return (invoke "grow-a" (i32.const 2)) (i32.const 1))
(assert_return (invoke "size") (i32.const 3))
(assert_return (invoke "is-null" (i32.const 0)) (i32.const 1))
(assert_return (invoke "call" (i32.const 1)) (i32.const 11))
(assert_return (invoke "call" (i32.const 2)) (i32.const 11))
(assert_trap (invoke "is-null" (i32.const 3)) "out of bounds table access")
(assert_return (invoke "grow-null" (i32.const 1)) (i32.const 3))
(assert_return (invoke "is-null" (i32.const 3)) (i32.const 1))
(assert_return (invoke "grow-a" (i32.const 2)) (i32.const -1))
(assert_return (invoke "grow-a" (i32.const -1)) (i32.const -1))
(assert_return (invoke "size") (i32.const 4))
(assert_return (invoke "grow-a" (i32.const 1)) (i32.const 4))
(assert_return (invoke "call" (i32.const 4)) (i32.const 11))
(assert_return (invoke "grow-null" (i32.const 1)) (i32.const -1))
(assert_return (invoke "size") (i32.const 5))

;; Operand types, one operand wrong at a time.
(assert_invalid
  (module (table 1 funcref)
    (func (table.fill 0 (f32.const 0) (ref.null func) (i32.const 1))))
  "type mismatch"
)
(assert_invalid
  (module (table 1 funcref)
    (func (table.fill 0 (i32.const 0) (i32.const 0) (i32.const 1))))
  "type mismatch"
)
(assert_invalid
  (module (table 1 funcref)
    (func (table.fill 0 (i32.const 0) (ref.null func) (f32.const 1))))
  "type mismatch"
)
(assert_invalid
  (module (table 1 funcref)
    (func (table.set 0 (i32.const 0) (i32.const 0))))
  "type mismatch"
)
(assert_invalid
  (module (table 1 funcref)
    (func (result i32) (table.get 0 (i32.const 0))))
  "type mismatch"
)
(assert_invalid
  (module (table 1 funcref)
    (func (result i32) (table.grow 0 (i32.const 0) (i32.const 1))))
  "type mismatch"
)
(assert_invalid
  (module (func (table.fill 0 (i32.const 0) (ref.null func) (i32.const 1))))
  "unknown table"
)
