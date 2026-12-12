(module
  (type $cell (struct (field (mut i32))))
  (func (export "box") (param i32) (result (ref $cell))
    local.get 0 struct.new $cell)
  (func (export "read") (param (ref $cell)) (result i32)
    local.get 0 struct.get $cell 0))
