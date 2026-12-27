;; Smooth a ramp signal and accumulate squared tracking errors.
(module
  (func (export "run") (param $phase i32) (result i32)
    (local $n i32) (local $value i32) (local $error i32) (local $score i32)
    (local.set $n (i32.const 32768))
    (loop $again
      (local.set $phase (i32.add (local.get $phase) (i32.const 17)))
      (local.set $error (i32.sub (i32.and (local.get $phase) (i32.const 1023)) (local.get $value)))
      (local.set $value (i32.add (local.get $value) (i32.shr_s (local.get $error) (i32.const 3))))
      (local.set $score (i32.add (local.get $score) (i32.mul (local.get $error) (local.get $error))))
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (local.get $score)))
