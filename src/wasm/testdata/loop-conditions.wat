(module
  (import "env" "memory" (memory 1 2))
  ;; The furthest access ends at base + 5. Only the entry address can
  ;; fail because every taken backedge supplies at most 65531.
  (func (export "bounded") (param $p i32) (result i32)
    (loop $next
      (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p)) (i32.const 1)))
      (drop (i32.load offset=1 align=1 (local.get $p)))
      (br_if $next (i32.lt_u
        (local.tee $p (i32.add (local.get $p) (i32.const 1)))
        (i32.const 65532))))
    (local.get $p))
  ;; One more iteration needs a guard until the memory grows.
  (func (export "beyond") (param $p i32) (result i32)
    (loop $next
      (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p)) (i32.const 2)))
      (drop (i32.load offset=1 align=1 (local.get $p)))
      (br_if $next (i32.lt_u
        (local.tee $p (i32.add (local.get $p) (i32.const 1)))
        (i32.const 65533))))
    (local.get $p))
  ;; An unrelated induction variable cannot prove the next address.
  (func (export "unrelated") (param $p i32) (result i32)
    (local $i i32)
    (loop $next
      (i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p)) (i32.const 4)))
      (drop (i32.load offset=1 align=1 (local.get $p)))
      (local.set $p (i32.add (local.get $p) (i32.const 1)))
      (br_if $next (i32.lt_u
        (local.tee $i (i32.add (local.get $i) (i32.const 1)))
        (i32.const 3))))
    (local.get $p))
  ;; A second use of the comparison still needs a materialized boolean.
  (func (export "shared") (param $n i32) (result i32)
    (local $cond i32) (local $sum i32)
    (loop $next
      (local.set $cond (i32.gt_s
        (local.tee $n (i32.sub (local.get $n) (i32.const 1)))
        (i32.const 0)))
      (local.set $sum (i32.add (local.get $sum) (local.get $cond)))
      (br_if $next (local.get $cond)))
    (local.get $sum))
  ;; The 64-bit threshold must not be sign-extended from 32 bits.
  (func (export "wide") (param $n i64) (result i64)
    (loop $next
      (br_if $next (i64.lt_u
        (local.tee $n (i64.add (local.get $n) (i64.const 1)))
        (i64.const 2147483648))))
    (local.get $n)))
