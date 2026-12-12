(module
  (import "example" "add" (func $add (param i32 i32) (result i32)))
  (func (export "run") (result i32) i32.const 19 i32.const 23 call $add))
