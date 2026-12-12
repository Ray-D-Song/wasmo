(module
  (import "env" "mem" (memory 1 2 shared))
  (func (export "wait") (result i32)
    i32.const 0 i32.const 0 i64.const 2000000000 memory.atomic.wait32)
  (func (export "notify") (result i32)
    i32.const 0 i32.const 1 memory.atomic.notify)
  (func (export "increment") (result i32)
    i32.const 0 i32.const 1 i32.atomic.rmw.add))
