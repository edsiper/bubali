(module
  (type $box (struct (field externref)))
  (type $refs (array externref))
  (import "env" "create" (func $create (result externref)))
  (func $inner (param $root externref) (param $n i32)
               (result externref i64 externref externref)
    (local $ref (ref $box))
    (local.set $ref (struct.new $box (call $create)))
    (call $create)
    ;; A numeric value that resembles a boxed pointer must never be traced.
    (i64.const 0xfffb000000001234)
    (loop $again
      (drop (array.new $refs (local.get $root) (i32.const 16)))
      (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
    (struct.get $box 0 (local.get $ref))
    (local.get $root))
  (func (export "keep") (param i32)
        (result externref externref i64 externref externref externref)
    (local $saved externref)
    (local.set $saved (call $create))
    (call $create)
    (call $inner (call $create) (local.get 0))
    (local.get $saved)))

