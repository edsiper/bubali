;; Four passes of a three-point smoothing filter. Overwrite both boundaries
;; and the entire working set on every invocation.
(module
  (memory 1)
  (func (export "run") (param $seed i32) (result i32)
    (local $i i32) (local $round i32) (local $y i32) (local $sum i32)
    (loop $fill
      (i32.store (local.get $i) (i32.and (i32.mul (local.get $i) (local.get $seed)) (i32.const 65535)))
      (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 32768))))
    (local.set $round (i32.const 4))
    (loop $pass
      (local.set $i (i32.const 0))
      (loop $next
        (local.set $y
          (i32.shr_u
            (i32.add (i32.add (i32.load (local.get $i)) (i32.load offset=8 (local.get $i)))
                     (i32.shl (i32.load offset=4 (local.get $i)) (i32.const 1)))
            (i32.const 2)))
        (i32.store offset=4 (local.get $i) (local.get $y))
        (local.set $sum (i32.add (local.get $sum) (local.get $y)))
        (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 32760))))
      (br_if $pass (local.tee $round (i32.sub (local.get $round) (i32.const 1)))))
    (local.get $sum)))
