(module
  (func $step (param $a i32) (param $b i32) (param $x f64)
              (result i32 i32 f64) (local $delta i32)
    (local.set $delta (i32.add (i32.const 1) (i32.const 2)))
    (local.get $b)
    (i32.add (local.get $a) (local.get $delta))
    (f64.add (local.get $x) (f64.const 0.5)))
  (func (export "loop") (param $n i32) (result i32 i32 f64)
        (local $a i32) (local $b i32) (local $x f64)
    (loop $again
      (call $step (local.get $a) (local.get $b) (local.get $x))
      local.set $x local.set $b local.set $a
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    local.get $a local.get $b local.get $x)
  (func $swap (param i64 i64) (result i64 i64) local.get 1 local.get 0)
  (func (export "swap") (param i64 i64) (result i64 i64)
    (call $swap (local.get 0) (local.get 1))
    local.set 1 local.set 0
    local.get 0 local.get 1)
  (func (export "wide") (param i64 f64)
        (result i64 i64 i64 i64 i64 i64 f64 f64 f64 f64 f64 f64)
    (i64.add (local.get 0) (i64.const 1))
    (i64.add (local.get 0) (i64.const 2))
    (i64.add (local.get 0) (i64.const 3))
    (i64.add (local.get 0) (i64.const 4))
    (i64.add (local.get 0) (i64.const 5))
    (i64.reinterpret_f64 (f64.neg (local.get 1)))
    (f64.mul (local.get 1) (f64.const 1))
    (f64.mul (local.get 1) (f64.const 2))
    (f64.mul (local.get 1) (f64.const 3))
    (f64.mul (local.get 1) (f64.const 4))
    (f64.mul (local.get 1) (f64.const 5))
    (f64.reinterpret_i64 (i64.add (local.get 0) (i64.const 1))))
  (func (export "rotate") (param i32 i32 i32 i32) (result i32 i32 i32)
    (loop $again
      local.get 2 local.get 3 local.get 1
      local.set 3 local.set 2 local.set 1
      (br_if $again (local.tee 0 (i32.sub (local.get 0) (i32.const 1)))))
    local.get 1 local.get 2 local.get 3))
