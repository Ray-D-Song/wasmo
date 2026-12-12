package wasmo

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

CORE :: #load("../tests/fixtures/core.wasm", []u8)

@(test)
module_lifecycle :: proc(t: ^testing.T) {
	bytes := CORE
	for j in 0 ..< len(bytes) {
		m, e := module_compile(bytes[:j])
		if e == nil { module_destroy(m) } else { testing.expect(t, m == nil) }
	}
	modes := [3]Config{{}, {eager = true}, {smart = true}}
	for mode in modes {
		m, e := module_compile(CORE, mode)
		if !testing.expect(t, e == nil) { return }
		defer module_destroy(m)
		store := store_init()
		defer store_destroy(&store)
		i, err := instance_init(&store, m)
		if !testing.expect(t, err == nil) { return }
		defer instance_destroy(i)
		result: [2]Value
		r := result[:1]
		testing.expect(t, call(i, "state", nil, r) == nil && r[0].bits == 5)
		args := [2]Value{value_i32(23), value_i32(19)}
		testing.expect(t, call(i, "add", args[:], r) == nil && r[0].bits == 42)
		testing.expect(t, call(i, "pair", args[:1], result[:]) == nil && result[1].bits == 24)
		testing.expect(t, call(i, "simd", nil, r) == nil && r[0].bits == 42)
		testing.expect(t, call(i, "oob", nil, r) == .Out_Of_Bounds)
		testing.expect(t, call(i, "add", nil, r) == .Bad_Signature)
		testing.expect(t, call(i, "unknown", nil, r) == .ExportNotFound)
		args[1] = value_i32(0)
		testing.expect(t, call(i, "divide", args[:], r) == .Divide_By_Zero)
		args[0] = value_i32(1)
		testing.expect(t, call(i, "grow", args[:1], r) == nil && r[0].bits == 1)
		testing.expect(t, call(i, "grow", args[:1], r) == nil && i32(r[0].bits) == -1)
		args[0] = value_i32(1_000_000)
		testing.expect(t, call(i, "count", args[:1], r) == nil && r[0].bits == 0)
	}
}

@(test)
wide_memory :: proc(t: ^testing.T) {
	m, e := module_compile(#load("../tests/fixtures/memory64.wasm", []u8))
	if !testing.expect(t, e == nil) { return }
	defer module_destroy(m)
	store := store_init()
	i, err := instance_init(&store, m)
	if !testing.expect(t, err == nil) { return }
	defer instance_destroy(i)
	args := [2]Value{value_i64(0), value_i32(42)}
	result: [1]Value
	testing.expect(t, call(i, "store", args[:], nil) == nil)
	args[1] = value_i32(99)
	offsets := [3]i64{1 << 32, -1, 65525}
	for off in offsets {
		args[0] = value_i64(off)
		testing.expect(t, call(i, "store", args[:], nil) == .Out_Of_Bounds)
		testing.expect(t, call(i, "load", args[:1], result[:]) == .Out_Of_Bounds)
	}
	args[0] = value_i64(0)
	testing.expect(t, call(i, "load", args[:1], result[:]) == nil && result[0].bits == 42)
}

@(test)
link_modules :: proc(t: ^testing.T) {
	m, e := module_compile(CORE)
	if !testing.expect(t, e == nil) { return }
	defer module_destroy(m)
	client, ce := module_compile(#load("../tests/fixtures/host.wasm", []u8))
	if !testing.expect(t, ce == nil) { return }
	defer module_destroy(client)
	store := store_init()
	provider, err := instance_init(&store, m)
	if !testing.expect(t, err == nil) { return }
	defer instance_destroy(provider)
	linker: Linker
	defer linker_destroy(&linker)
	_, missing := instance_init(&store, client)
	testing.expect(t, missing == .Unlinked)
	link_instance(&linker, "example", provider)
	consumer, ie := instance_init(&store, client, &linker)
	if !testing.expect(t, ie == nil) { return }
	defer instance_destroy(consumer)
	out: [1]Value
	testing.expect(t, call(consumer, "run", nil, out[:]) == nil && out[0].bits == 42)
}

Wait_Test :: struct {
	i:      ^Instance,
	result: [1]Value,
	trap:   Trap,
}
run_wait :: proc(data: rawptr) {
	test := (^Wait_Test)(data)
	test.trap = call(test.i, "wait", nil, test.result[:])
}

@(test)
shared_wait :: proc(t: ^testing.T) {
	m, e := module_compile(#load("../tests/fixtures/threads.wasm", []u8), Config{eager = true})
	if !testing.expect(t, e == nil) { return }
	defer module_destroy(m)
	store := store_init()
	memory: Memory
	if !testing.expect(t, memory_init(&memory, {min = 1, max = 2, shared = true}) == nil) { return }
	defer memory_destroy(&memory)
	linker: Linker
	linker.memories[Import{"env", "mem"}] = &memory
	defer linker_destroy(&linker)
	a, ea := instance_init(&store, m, &linker)
	if !testing.expect(t, ea == nil) { return }
	defer instance_destroy(a)
	b, eb := instance_init(&store, m, &linker)
	if !testing.expect(t, eb == nil) { return }
	defer instance_destroy(b)
	test := Wait_Test {
		i = a,
	}
	worker := thread.create_and_start_with_data(&test, run_wait)
	defer thread.destroy(worker)
	start := time.tick_now()
	for time.tick_since(start) < time.Second {
		sync.mutex_lock(&memory.mutex)
		waiting := memory.waiters != nil
		sync.mutex_unlock(&memory.mutex)
		if waiting { break }
		time.sleep(time.Millisecond)
	}
	out: [1]Value
	testing.expect(t, call(b, "notify", nil, out[:]) == nil && out[0].bits == 1)
	thread.join(worker)
	testing.expect(t, test.trap == nil && test.result[0].bits == 0)
	testing.expect(t, call(b, "increment", nil, out[:]) == nil && out[0].bits == 0)
	testing.expect(t, call(a, "wait", nil, out[:]) == nil && out[0].bits == 1)
}

@(test)
host_roots :: proc(t: ^testing.T) {
	m, e := module_compile(#load("../tests/fixtures/gc.wasm", []u8))
	if !testing.expect(t, e == nil) { return }
	defer module_destroy(m)
	store := store_init()
	i, err := instance_init(&store, m)
	if !testing.expect(t, err == nil) { return }
	defer instance_destroy(i)
	arg := [1]Value{value_i32(42)}
	ref, result: [1]Value
	testing.expect(t, call(i, "box", arg[:], ref[:]) == nil)
	pin(i, ref[0])
	collect(i)
	testing.expect(t, call(i, "read", ref[:], result[:]) == nil && result[0].bits == 42)
	unpin(i, ref[0])
	collect(i)
	testing.expect(t, memory_usage(i).gc == 0)
}
