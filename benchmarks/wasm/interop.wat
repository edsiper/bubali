;; Call an imported JS function on each element of a reduction.
(module
  (import "host" "update" (func $update (param i32 i32) (result i32)))
  (func (export "run") (param $seed i32) (result i32)
    (local $n i32)
    (local.set $n (i32.const 512))
    (loop $again
      (local.set $seed (call $update (local.get $seed) (local.get $n)))
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (local.get $seed)))
