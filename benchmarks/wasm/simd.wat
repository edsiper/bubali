;; Four ramp signals at different rates, one per SIMD lane.
(module
  (func (export "run") (param $seed i32) (result i32)
    (local $n i32) (local $phase v128) (local $value v128) (local $error v128) (local $sum v128)
    (local.set $phase (i32x4.splat (local.get $seed)))
    (local.set $n (i32.const 8192))
    (loop $again
      (local.set $phase (i32x4.add (local.get $phase) (v128.const i32x4 7 11 17 23)))
      (local.set $error (i32x4.sub (v128.and (local.get $phase) (i32x4.splat (i32.const 1023))) (local.get $value)))
      (local.set $value (i32x4.add (local.get $value) (i32x4.shr_s (local.get $error) (i32.const 3))))
      (local.set $sum (i32x4.add (local.get $sum) (i32x4.mul (local.get $error) (local.get $error))))
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (i32.add (i32.add (i32x4.extract_lane 0 (local.get $sum)) (i32x4.extract_lane 1 (local.get $sum)))
             (i32.add (i32x4.extract_lane 2 (local.get $sum)) (i32x4.extract_lane 3 (local.get $sum))))))
