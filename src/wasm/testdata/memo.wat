(module
  ;; Each child uses the same table index as its parent.
  (func $stride (export "stride") (param $n i32) (result i32)
    (if (result i32) (i32.lt_s (local.get $n) (i32.const 32))
      (then (local.get $n))
      (else (i32.sub
        (call $stride (i32.sub (local.get $n) (i32.const 16)))
        (call $stride (i32.sub (local.get $n) (i32.const 32)))))))
  (func $wide (export "wide") (param $n i32) (result i64)
    (if (result i64) (i32.lt_s (local.get $n) (i32.const 2))
      (then (i64.xor
        (i64.shl (i64.extend_i32_s (local.get $n)) (i64.const 36))
        (i64.const 29)))
      (else (i64.add
        (call $wide (i32.sub (local.get $n) (i32.const 1)))
        (call $wide (i32.sub (local.get $n) (i32.const 2)))))))
  ;; With n=100 the second branch reaches depth(3) with only three
  ;; frames left. The first branch's result must not hide exhaustion.
  (func $depth (export "depth") (param $n i32) (result i32)
    (if (result i32) (i32.eq (local.get $n) (i32.const 100))
      (then (i32.add (call $depth (i32.const 3)) (call $depth (i32.const 63))))
      (else (if (result i32) (i32.eqz (local.get $n))
        (then (i32.const 0))
        (else (i32.add (call $depth (i32.sub (local.get $n) (i32.const 1))) (i32.const 1)))))))
  ;; The value of local 0 at return is no longer the key.
  (func $change (export "change") (param $n i32) (result i32)
    (if (result i32) (i32.lt_s (local.get $n) (i32.const 2))
      (then (local.get $n))
      (else (i32.add
        (call $change (local.tee $n (i32.sub (local.get $n) (i32.const 1))))
        (call $change (i32.sub (local.get $n) (i32.const 1))))))))
