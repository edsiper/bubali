;; Semi-implicit Euler integration with viscous damping.
(module
  (func (export "run") (param $seed i32) (result i32)
    (local $n i32) (local $position f64) (local $velocity f64) (local $sum f64)
    (local.set $n (i32.const 32768))
    (local.set $position (f64.convert_i32_s (local.get $seed)))
    (loop $again
      (local.set $velocity
        (f64.sub (local.get $velocity)
          (f64.add (f64.mul (local.get $position) (f64.const 0.013))
                   (f64.mul (local.get $velocity) (f64.const 0.0002)))))
      (local.set $position (f64.add (local.get $position) (f64.mul (local.get $velocity) (f64.const 0.01))))
      (local.set $sum (f64.add (local.get $sum) (f64.mul (local.get $position) (local.get $position))))
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (i32.trunc_f64_s (f64.mul (local.get $sum) (f64.const 1000)))))
