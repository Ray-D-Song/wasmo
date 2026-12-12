package wasmo

import "core:mem"
import vm "core:mem/virtual"
import "core:sync"
import "core:time"

Store :: struct {
	allocator: mem.Allocator,
	user_data: rawptr,
}
store_init :: proc(allocator := context.allocator, data: rawptr = nil) -> Store { return {allocator, data} }
store_destroy :: proc(s: ^Store) { s^ = {} }

Host_Context :: struct {
	instance: ^Instance,
	data:     rawptr,
	name:     string,
}
Host_Func :: proc(ctx: Host_Context, args, results: []Value) -> Trap
Binding :: struct {
	callback:         Host_Func,
	data:             rawptr,
	params, results:  []u8,
	foreign_instance: ^Instance,
	index:            int,
}
Linker :: struct {
	functions: map[Import]Binding,
	memories:  map[Import]^Memory,
	globals:   map[Import]^Value,
	tables:    map[Import]^Table,
}
linker_destroy :: proc(l: ^Linker) {
	delete(l.functions)
	delete(l.memories)
	delete(l.globals)
	delete(l.tables)
	l^ = {}
}
Memory :: struct {
	region:         []byte,
	pages, maximum: u64,
	wide, shared:   bool,
	mutex:          sync.Mutex,
	waiters:        ^Waiter,
}
Table :: struct {
	values:  [dynamic]Value,
	maximum: u64,
}
PAGE_SIZE :: 65536

Instance :: struct {
	store:            ^Store,
	module:           ^Module,
	arena, scratch:   vm.Arena,
	memory:           ^Memory,
	owned:            []Memory,
	memories:         []^Memory,
	globals:          []^Value,
	tables:           []^Table,
	hosts:            []Binding,
	data:             [][]byte,
	elements:         [][]Value,
	exit_code:        int,
	stack:            []Value,
	frames:           []Frame,
	active:           bool,
	compilation_time: time.Duration,
	instructions:     u64,
	heap:             Heap,
	caught:           [dynamic]Caught,
}

memory_bytes :: proc(m: ^Memory) -> []byte {
	if m == nil { return nil }
	return m.region[:int(sync.atomic_load(&m.pages)) * PAGE_SIZE]
}

memory_grow :: proc(m: ^Memory, delta: u64) -> (u64, bool) {
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	old := sync.atomic_load(&m.pages)
	if delta > m.maximum - old { return old, false }
	if delta != 0 {
		if vm.commit(&m.region[old * PAGE_SIZE], uint(delta * PAGE_SIZE)) != nil { return old, false }
		sync.atomic_store(&m.pages, old + delta)
	}
	return old, true
}

memory_init :: proc(m: ^Memory, l: Limits, budget: u64 = 0) -> Error {
	m.maximum = min(l.max, u64(1) << 24)
	if budget != 0 { m.maximum = min(m.maximum, budget / PAGE_SIZE) }
	m.wide, m.shared = l.wide, l.shared
	if l.min > m.maximum { return .Resource_Limit }
	if m.maximum == 0 { return nil }
	region, e := vm.reserve(uint(m.maximum * PAGE_SIZE))
	if e != nil { return .Resource_Limit }
	m.region = region
	if _, ok := memory_grow(m, l.min); !ok {
		memory_destroy(m)
		return .Resource_Limit
	}
	return nil
}

memory_destroy :: proc(m: ^Memory) {
	if len(m.region) > 0 { vm.release(raw_data(m.region), uint(len(m.region))) }
	m^ = {}
}

instance_destroy :: proc(i: ^Instance) {
	heap_destroy(i)
	for &mem in i.owned { memory_destroy(&mem) }
	vm.arena_destroy(&i.scratch)
	vm.arena_destroy(&i.arena)
	free(i, i.store.allocator)
}

@(private)
fits :: #force_inline proc(pos, n: u64, length: int) -> bool {
	return pos <= u64(length) && n <= u64(length) - pos
}

@(private)
constant :: proc(i: ^Instance, expr: []byte) -> (Value, Error) {
	r := Reader {
		buf = expr,
	}
	stack: [256]Value
	top := 0
	for r.pos < len(expr) && r.err == nil {
		op := octet(&r)
		if op == 11 {
			if top != 1 { return {}, .Invalid }
			return stack[0], nil
		}
		if top == len(stack) { return {}, .Resource_Limit }
		v: Value
		switch op {
		case 0x41: v.bits = u64(u32(leb(&r, 32, true)))
		case 0x42: v.bits = leb(&r, 64, true)
		case 0x43, 0x44: for x, k in take(&r, 4 if op == 67 else 8) { v.bits |= u64(x) << uint(k * 8) }
		case 0xd0: leb(&r, 33, true)
		case 0xd2:
			j := idx(&r)
			if j >= len(i.module.funcs) { return {}, .Invalid }
			v.bits = u64(j + 1)
		case 0x23:
			j := idx(&r)
			if j >= len(i.globals) ||
			   i.globals[j] == nil ||
			   i.module.globals[j].mutable { return {}, .Invalid }
			v = i.globals[j]^
		case 0x6a ..= 0x6c, 0x7c ..= 0x7e:
			if top < 2 { return {}, .Invalid }
			top -= 2
			v.bits, _ = numeric(u16(op), stack[top].bits, stack[top + 1].bits)
		case 0xfd:
			if idx(&r) != 12 { return {}, .Invalid }
			data := take(&r, 16)
			if len(data) != 16 { return {}, .Malformed }
			mem.copy(&v, raw_data(data), 16)
		case 0xfb:
			sub := idx(&r)
			if sub == 28 {
				if top == 0 { return {}, .Invalid }
				top -= 1
				v.bits = (stack[top].bits & 0x7fff_ffff) | (1 << 63)
			} else if sub == 26 || sub == 27 {
				if top == 0 { return {}, .Invalid }
				continue
			} else {
				t := idx(&r)
				if t >= len(i.module.types) { return {}, .Invalid }
				n := len(i.module.types[t].params)
				args := n
				switch sub {
				case 0:
				case 1: args = 0
				case 6, 7:
					args = 2 if sub == 6 else 1
					if top < args { return {}, .Invalid }
					n = int(u32(stack[top - 1].bits))
				case 8:
					n = idx(&r); args = n
				case: return {}, .Invalid
				}
				if top < args { return {}, .Invalid }
				top -= args
				ref, e := allocate_object(i, t, n, -1)
				if e != nil { return {}, .Resource_Limit }
				obj := object(&i.heap, ref)
				if sub == 0 || sub == 8 { copy(obj.fields, stack[top:top + args]) }
				if sub == 6 { for &x in obj.fields { x = stack[top] } }
				v = ref
			}
		case: return {}, .Invalid
		}
		stack[top] = v
		top += 1
	}
	return {}, .Invalid
}

instance_init :: proc(
	store: ^Store,
	m: ^Module,
	linker: ^Linker = nil,
) -> (
	instance: ^Instance,
	err: Error,
) {
	i := new(Instance, store.allocator)
	i.store, i.module = store, m
	if vm.arena_init_growing(&i.arena) != nil {
		free(i, store.allocator)
		return nil, .Resource_Limit
	}
	if vm.arena_init_growing(&i.scratch) != nil {
		vm.arena_destroy(&i.arena)
		free(i, store.allocator)
		return nil, .Resource_Limit
	}
	defer if err != nil { instance_destroy(i) }
	context.allocator = vm.arena_allocator(&i.arena)
	i.hosts = make([]Binding, m.imported)
	for f, j in m.funcs[:m.imported] {
		if linker == nil { return nil, .Unlinked }
		h, ok := linker.functions[f.host]
		t := m.types[f.signature]
		if !ok ||
		   string(h.params) != string(t.params) ||
		   string(h.results) != string(t.results) ||
		   h.callback == nil && h.foreign_instance == nil { return nil, .Unlinked }
		i.hosts[j] = h
	}
	i.memories = make([]^Memory, len(m.memories))
	i.owned = make([]Memory, len(m.memories))
	for l, j in m.memories {
		if l.host != {} {
			if linker == nil { return nil, .Unlinked }
			i.memory = linker.memories[l.host]
			if i.memory == nil ||
			   i.memory.pages < l.min ||
			   i.memory.maximum > l.max ||
			   i.memory.wide != l.wide ||
			   i.memory.shared != l.shared { return nil, .Unlinked }
		} else {
			i.memory = &i.owned[j]
			if e := memory_init(i.memory, l, m.config.memory_limit); e != nil { return nil, e }
		}
		i.memories[j] = i.memory
		if m.config.memory_limit != 0 &&
		   memory_usage(i).total > m.config.memory_limit { return nil, .Resource_Limit }
	}
	if len(i.memories) > 0 { i.memory = i.memories[0] }
	i.globals = make([]^Value, len(m.globals))
	for g, j in m.globals {
		if g.expr == nil {
			if linker == nil { return nil, .Unlinked }
			i.globals[j] = linker.globals[g.host]
			if i.globals[j] == nil { return nil, .Unlinked }
		} else {
			v, e := constant(i, g.expr)
			if e != nil { return nil, e }
			i.globals[j] = new(Value)
			i.globals[j]^ = v
		}
	}
	i.tables = make([]^Table, len(m.tables))
	for l, j in m.tables {
		if l.host != {} {
			if linker == nil { return nil, .Unlinked }
			i.tables[j] = linker.tables[l.host]
			if i.tables[j] == nil ||
			   u64(len(i.tables[j].values)) < l.min ||
			   i.tables[j].maximum > l.max { return nil, .Unlinked }
		} else {
			if l.min > 1 << 24 { return nil, .Resource_Limit }
			i.tables[j] = new(Table)
			i.tables[j].maximum = l.max
			i.tables[j].values = make([dynamic]Value, int(l.min))
		}
	}
	i.elements = make([][]Value, len(m.elements))
	for s, j in m.elements {
		if s.mode & 3 == 3 { continue }
		vs := make([]Value, len(s.items))
		for item, k in s.items {
			if s.mode & 4 != 0 {
				v, e := constant(i, item)
				if e != nil { return nil, e }
				vs[k] = v
			} else { vs[k].bits = u64(idx(&Reader{buf = item}) + 1) }
		}
		if s.mode & 3 == 1 {
			i.elements[j] = vs
			continue
		}
		off, e := constant(i, s.offset)
		tab := i.tables[s.index]
		if e != nil || !fits(off.bits, u64(len(vs)), len(tab.values)) { return nil, .Initialization }
		copy(tab.values[off.bits:], vs)
	}
	i.data = make([][]byte, len(m.data))
	for s, j in m.data {
		if s.mode == 1 {
			i.data[j] = s.data
			continue
		}
		off, e := constant(i, s.offset)
		buf := memory_bytes(i.memories[s.index])
		if e != nil || !fits(off.bits, u64(len(s.data)), len(buf)) { return nil, .Initialization }
		copy(buf[off.bits:], s.data)
	}
	i.stack = make([]Value, 4096)
	i.frames = make([]Frame, 128)
	if m.start >= 0 && call_index(i, m.start, nil, nil) != nil { return nil, .Initialization }
	return i, nil
}

// The provider must outlive both the linker and every consumer.
link_instance :: proc(l: ^Linker, namespace: string, provider: ^Instance) {
	m := provider.module
	for key, exp in m.exports {
		name := Import{namespace, key}
		switch exp.kind {
		case 0:
			sig := m.types[m.funcs[exp.index].signature]
			l.functions[name] = {
				foreign_instance = provider,
				index            = exp.index,
				params           = sig.params,
				results          = sig.results,
			}
		case 1: l.tables[name] = provider.tables[exp.index]
		case 2: l.memories[name] = provider.memories[exp.index]
		case 3: l.globals[name] = provider.globals[exp.index]
		}
	}
}

Memory_Usage :: struct {
	linear, shared, gc, total: u64,
}

memory_usage :: proc(i: ^Instance) -> (u: Memory_Usage) {
	for m in i.memories {
		if m == nil { continue }
		bytes := u64(len(memory_bytes(m)))
		if m.shared { u.shared += bytes } else { u.linear += bytes }
	}
	u.gc = i.heap.used
	u.total = u.linear + u.shared + u.gc
	return
}

// Returned slices borrow the instance's memory.
guest_slice :: proc(ctx: Host_Context, offset, length: u64) -> ([]byte, Trap) {
	bytes := memory_bytes(ctx.instance.memory)
	if !fits(offset, length, len(bytes)) { return nil, .Out_Of_Bounds }
	return bytes[offset:offset + length], nil
}
