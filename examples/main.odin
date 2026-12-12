package main

import w "../wasmo"
import "core:fmt"

add :: proc(ctx: w.Host_Context, args, results: []w.Value) -> w.Trap {
	results[0] = w.value_i32(i32(args[0].bits) + i32(args[1].bits))
	return nil
}

main :: proc() {
	bytes := #load("../tests/fixtures/host.wasm", []u8)
	module, err := w.module_compile(bytes)
	if err != nil {
		fmt.eprintln(err)
		return
	}
	defer w.module_destroy(module)
	store := w.store_init()
	defer w.store_destroy(&store)
	linker: w.Linker
	defer w.linker_destroy(&linker)
	params := [2]u8{w.I32, w.I32}
	linker.functions[w.Import{"example", "add"}] = {
		callback = add,
		params   = params[:],
		results  = params[:1],
	}
	instance, init_err := w.instance_init(&store, module, &linker)
	if init_err != nil {
		fmt.eprintln(init_err)
		return
	}
	defer w.instance_destroy(instance)
	results: [1]w.Value
	if trap := w.call(instance, "run", nil, results[:]); trap != nil {
		fmt.eprintln(trap)
		return
	}
	fmt.println(i32(results[0].bits))
}
