package main

import w "../../wasmo"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

spectest_print :: proc(ctx: w.Host_Context, args, results: []w.Value) -> w.Trap {
	return nil
}

// One process per module preserves state between spec assertions.
main :: proc() {
	buf, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil { os.exit(2) }
	defer delete(buf)
	module, e := w.module_compile(buf)
	if e != nil {
		fmt.println(e)
		return
	}
	defer w.module_destroy(module)
	store := w.store_init()
	defer w.store_destroy(&store)
	linker: w.Linker
	defer w.linker_destroy(&linker)
	pair := [2]u8{w.I32, w.F32}
	linker.functions[w.Import{"spectest", "print_i32_f32"}] = {
		callback = spectest_print,
		params   = pair[:],
	}
	providers: [dynamic]^w.Instance
	defer {
		for provider in providers {
			m := provider.module
			w.instance_destroy(provider)
			w.module_destroy(m)
		}
		delete(providers)
	}
	for j := 3; j + 1 < len(os.args); j += 2 {
		data, io_err := os.read_entire_file(os.args[j + 1], context.allocator)
		if io_err != nil { os.exit(2) }
		provider, pe := w.module_compile(data)
		delete(data)
		if pe != nil { os.exit(2) }
		other, ie := w.instance_init(&store, provider, &linker)
		if ie != nil { os.exit(2) }
		append(&providers, other)
		w.link_instance(&linker, os.args[j], other)
	}
	instance, init_err := w.instance_init(&store, module, &linker)
	if init_err != nil {
		fmt.println(init_err)
		return
	}
	defer w.instance_destroy(instance)
	fmt.println("Ready")
	if len(os.args) == 2 { return }
	input, read_err := os.read_entire_file(os.args[2], context.allocator)
	if read_err != nil { os.exit(2) }
	defer delete(input)
	text := string(input)
	for line in strings.split_lines_iterator(&text) {
		if len(line) == 0 { continue }
		fields := strings.fields(line)
		defer delete(fields)
		name := fields[0]
		exp, ok := module.exports[name]
		if !ok {
			fmt.println("Missing")
			continue
		}
		if exp.kind == 3 {
			v := instance.globals[exp.index]
			fmt.println(v.bits, v.high)
			continue
		}
		args := make([]w.Value, (len(fields) - 1) / 2)
		defer delete(args)
		for &v, k in args {
			lo, a := strconv.parse_uint(fields[1 + 2 * k], 10)
			hi, b := strconv.parse_uint(fields[2 + 2 * k], 10)
			if !a || !b { os.exit(2) }
			v = {u64(lo), u64(hi)}
		}
		sig := module.types[module.funcs[exp.index].signature]
		results := make([]w.Value, len(sig.results))
		defer delete(results)
		if trap := w.call_index(instance, exp.index, args, results); trap != nil {
			fmt.println(trap)
			continue
		}
		for v in results { fmt.printf("%d %d ", v.bits, v.high) }
		fmt.println()
	}
}
