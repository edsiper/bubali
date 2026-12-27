;; Exercise native-to-native calls with two live results on the operand stack.
(module
  (func $fib (param $n i32) (result i32)
    (if (result i32) (i32.lt_s (local.get $n) (i32.const 2))
      (then (local.get $n))
      (else (i32.add (call $fib (i32.sub (local.get $n) (i32.const 1)))
                     (call $fib (i32.sub (local.get $n) (i32.const 2)))))))
  (func (export "run") (param $seed i32) (result i32)
    (call $fib (i32.add (i32.const 15) (local.get $seed)))))
