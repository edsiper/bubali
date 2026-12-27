(module
  ;; Nested calls must restore operands below the arguments.
  (func $branch (export "branch") (param $n i32) (result i32)
    (if (result i32) (i32.le_s (local.get $n) (i32.const 1))
      (then (i32.add (local.get $n) (i32.const 1)))
      (else (i32.sub
        (call $branch (i32.sub (local.get $n) (i32.const 1)))
        (call $branch (i32.sub (local.get $n) (i32.const 2)))))))
  ;; Exercise the full set of eight registers with mixed integer widths.
  (func $mix (export "mix") (param $n i32) (param $x i64) (param $y i64)
    (result i64) (local $t i64)
    (if (result i64) (i32.eqz (local.get $n))
      (then (i64.add (local.get $t) (local.get $x)))
      (else
        (local.set $t (i64.xor (local.get $y) (i64.const -1)))
        (i64.add
          (local.get $t)
          (call $mix (i32.sub (local.get $n) (i32.const 1)) (local.get $y) (local.get $x))))))
  (func $down (export "down") (param $n i32) (result i32)
    (block (result i32)
      (br_if 0 (i32.const 5) (i32.eqz (local.get $n)))
      drop
      (i32.add (local.get $n)
        (call $down (i32.sub (local.get $n) (i32.const 1))))))
  ;; Side effects prevent speculative execution.
  (global $calls (export "calls") (mut i32) (i32.const 0))
  (func $impure (export "impure") (param $n i32) (result i32)
    (global.set $calls (i32.add (global.get $calls) (i32.const 1)))
    (if (result i32) (i32.eqz (local.get $n))
      (then (global.get $calls))
      (else (call $impure (i32.sub (local.get $n) (i32.const 1)))))))
