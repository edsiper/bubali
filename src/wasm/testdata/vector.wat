(module
  (memory 1)
  (func (export "mix") (param $n i32) (result i32 i32 i32 i32)
    (local $sum v128)
    (local.set $sum (v128.const i32x4 1 2 3 4))
    (loop $again
      (local.set $sum
        (i32x4.add (local.get $sum) (i32x4.splat (local.get $n))))
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (v128.store offset=7 (i32.const 32) (local.get $sum))
    (local.set $sum (v128.load (i32.const 39)))
    (i32x4.extract_lane 0 (local.get $sum))
    (i32x4.extract_lane 1 (local.get $sum))
    (i32x4.extract_lane 2 (local.get $sum))
    (i32x4.extract_lane 3 (local.get $sum)))
  (func (export "read") (param i32) (result f64)
    (f64x2.extract_lane 0
      (f64x2.max (v128.load (local.get 0)) (f64x2.splat (f64.const -1)))))
)

