package main

import w "../../wasmo"
import "core:fmt"
import "core:os"
import "core:time"

// Measure repeated calls on a persistent instance separately from CLI wall time.
main :: proc() {
	bytes, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil { os.exit(1) }
	defer delete(bytes)
	m, e := w.module_compile(bytes)
	if e != nil { os.exit(1) }
	defer w.module_destroy(m)
	store := w.store_init()
	defer w.store_destroy(&store)
	start := time.tick_now()
	i, ie := w.instance_init(&store, m)
	if ie != nil { os.exit(1) }
	defer w.instance_destroy(i)
	init := time.tick_since(start)
	args := [1]w.Value{w.value_i32(20)}
	results: [1]w.Value
	start = time.tick_now()
	if w.call(i, "fib", args[:], results[:]) != nil || results[0].bits != 6765 { os.exit(1) }
	cold := time.tick_since(start)
	ITERATIONS :: 100_000
	start = time.tick_now()
	for _ in 0 ..< ITERATIONS {
		if w.call(i, "fib", args[:], results[:]) != nil || results[0].bits != 6765 { os.exit(1) }
	}
	warm := time.tick_since(start)
	fmt.println("parse", m.parse_time, "validation", m.validate_time, "instance", init)
	fmt.println("first call including lazy compilation", cold)
	fmt.println("warm call mean ns", f64(warm) / ITERATIONS)
}
