(module
  (import "env" "op" (func $op (param i32 i32) (result i32)))
  (func (export "pair") (param i32 i32) (result i32)
    (call $op (local.get 0) (local.get 1)))
  (func (export "constant") (result i32)
    (call $op (i32.const -2147483648) (i32.const 2147483647)))
  (func (export "fold") (param $x i32) (param $n i32) (result i32)
    (loop $again
      (local.set $x (call $op (local.get $x) (local.get $n)))
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (local.get $x)))
