package wasmo

import "core:mem"
import vm "core:mem/virtual"

@(private)
Handler :: struct {
	start, stop, pc, dest, tag, level: int,
	with_ref:                          bool,
}
@(private)
Exception :: struct {
	tag:    int,
	values: []Value,
	ref:    Value,
}
@(private)
Caught :: struct {
	depth, level: int,
	ex:           Exception,
}

@(private)
find_catch :: proc(handlers: []Handler, pc, tag: int) -> (Handler, bool) {
	ceiling := max(int)
	#reverse for h in handlers {
		if h.tag == -2 && h.start <= pc && pc < h.stop && h.level <= ceiling { ceiling = h.pc }
	}
	best := Handler {
		level = -1,
	}
	for h in handlers {
		if h.level <= ceiling &&
		   h.start <= pc &&
		   pc < h.stop &&
		   (h.tag == -1 || h.tag == tag) &&
		   h.level > best.level { best = h }
	}
	return best, best.level >= 0
}

@(private)
raise_exception :: proc(i: ^Instance, ins: Instruction, slots: []Value, depth: int) -> (Exception, Trap) {
	if ins.op == 9 {
		#reverse for c in i.caught {
			if c.depth == depth && c.level == int(ins.imm) { return c.ex, nil }
		}
		return {}, .Exception
	}
	if ins.op == 10 {
		ref := slots[ins.a]
		if ref.bits == 0 { return {}, .Null_Reference }
		if ref.high != EXN || ref.bits > u64(len(i.heap.exceptions)) { return {}, .Bad_Cast }
		return i.heap.exceptions[ref.bits - 1], nil
	}
	tag := int(ins.imm)
	n := len(i.module.types[i.module.tags[tag]].params)
	ex := Exception {
		tag    = tag,
		values = make([]Value, n),
		ref    = {u64(len(i.heap.exceptions) + 1), EXN},
	}
	copy(ex.values, slots[ins.a:])
	append(&i.heap.exceptions, ex)
	return ex, nil
}

@(private)
GC_REF :: 0x5741534d_47435246
@(private)
EXN :: 0x5741534d_45584e52
@(private)
Object :: struct {
	fields: []Value,
	typ:    int,
	marked: bool,
}
@(private)
Heap :: struct {
	objects:         [dynamic]^Object,
	free_ids:        [dynamic]int,
	exceptions:      [dynamic]Exception,
	pinned:          map[u64]int,
	used, threshold: u64,
}

@(private)
heap_destroy :: proc(i: ^Instance) {
	for obj in i.heap.objects {
		if obj != nil {
			delete(obj.fields, i.store.allocator)
			free(obj, i.store.allocator)
		}
	}
	delete(i.heap.pinned)
}

pin :: proc(i: ^Instance, v: Value) {
	if v.high == GC_REF {
		context.allocator = i.store.allocator
		i.heap.pinned[v.bits] += 1
	}
}
unpin :: proc(i: ^Instance, v: Value) {
	if v.high == GC_REF && i.heap.pinned[v.bits] > 0 { i.heap.pinned[v.bits] -= 1 }
}

@(private)
object :: proc(h: ^Heap, v: Value) -> ^Object {
	if v.high != GC_REF || v.bits == 0 || v.bits > u64(len(h.objects)) { return nil }
	return h.objects[v.bits - 1]
}

@(private)
mark :: proc(h: ^Heap, v: Value, work: ^[dynamic]^Object) {
	obj := object(h, v)
	if obj != nil && !obj.marked {
		obj.marked = true
		append(work, obj)
	}
}

collect :: proc(i: ^Instance, live := 0) {
	context.allocator = vm.arena_allocator(&i.arena)
	h := &i.heap
	work := make([dynamic]^Object, 0, 64, i.store.allocator)
	defer delete(work)
	for v in i.stack[:min(live, len(i.stack))] { mark(h, v, &work) }
	for g in i.globals { if g != nil { mark(h, g^, &work) } }
	for t in i.tables { if t != nil { for v in t.values { mark(h, v, &work) } } }
	for vs in i.elements { for v in vs { mark(h, v, &work) } }
	for ex in h.exceptions { for v in ex.values { mark(h, v, &work) } }
	for id, n in h.pinned { if n > 0 { mark(h, {id, GC_REF}, &work) } }
	for len(work) > 0 {
		obj := pop(&work)
		for v in obj.fields { mark(h, v, &work) }
	}
	for &o, j in h.objects {
		if o == nil { continue }
		if o.marked {
			o.marked = false
			continue
		}
		h.used -= u64(size_of(Object) + len(o.fields) * size_of(Value))
		delete(o.fields, i.store.allocator)
		free(o, i.store.allocator)
		o = nil
		append(&h.free_ids, j)
	}
	h.threshold = max(65536, h.used * 2)
}

@(private)
allocate_object :: proc(i: ^Instance, t, n, live: int) -> (Value, Trap) {
	if n < 0 || n > 1 << 26 { return {}, .Out_Of_Bounds }
	size := u64(size_of(Object) + n * size_of(Value))
	h := &i.heap
	budget := i.module.config.memory_limit
	if h.used + size > h.threshold && live >= 0 { collect(i, live) }
	if budget != 0 && memory_usage(i).total + size > budget { return {}, .Out_Of_Bounds }
	o := new(Object, i.store.allocator)
	o.typ = t
	o.fields = make([]Value, n, i.store.allocator)
	h.used += size
	id := len(h.objects)
	if len(h.free_ids) > 0 {
		id = pop(&h.free_ids)
		h.objects[id] = o
	} else { append(&h.objects, o) }
	return {u64(id + 1), GC_REF}, nil
}

@(private)
field_type :: proc(t: u8) -> u8 { return 127 if t == 0x78 || t == 0x77 else t }

@(private)
compile_gc :: proc(m: ^Module, c: ^Compiler, r: ^Reader, base: int) -> Error {
	op := idx(r)
	if op > 30 { return .Unsupported }
	t, j, n := 0, 0, 0
	out: u8 = 0x6e
	if op <= 19 && op != 15 {
		t = idx(r)
		if t >= len(m.types) || t > 65535 { return .Invalid }
		ty := m.types[t]
		if ty.kind != (0x5f if op < 6 else 0x5e) { return .Invalid }
		if (op == 1 || op == 7) && ty.no_default { return .Invalid }
		if op >= 16 && ty.results[0] == 0 { return .Invalid }
		if op >= 2 && op <= 5 {
			j = idx(r)
			if j >= len(ty.params) || j > 65535 { return .Invalid }
		}
		switch op {
		case 0: n = len(ty.params)
		case 1, 7: n = int(op == 7)
		case 2 ..= 4, 11 ..= 13:
			packed := ty.params[j] == 0x78 || ty.params[j] == 0x77
			if packed != (op != 2 && op != 11) { return .Invalid }
			n = 1 + int(op >= 11)
			out = field_type(ty.params[j])
		case 5, 14:
			if ty.results[j] == 0 { return .Invalid }
			n = 2 + int(op == 14); out = 0
		case 6: n = 2
		case 8:
			j = idx(r); n = j
		case 9, 10, 18, 19:
			j = idx(r)
			n = 2 if op < 11 else 4
			if j > 65535 ||
			   j >= (len(m.data) if op == 9 || op == 18 else len(m.elements)) { return .Invalid }
			if op >= 18 { out = 0 }
		case 16:
			n = 4; out = 0
		case 17:
			n = 5
			out = 0
			j = idx(r)
			if j >= len(m.types) || m.types[j].kind != 0x5e { return .Invalid }
			if !is_assignable(m.types[j].params[0], ty.params[0]) { return .Invalid }
		}
	} else {
		n = 1
		switch op {
		case 15, 29, 30: out = 127
		case 20 ..= 23:
			t = int(i64(leb(r, 33, true)))
			if t >= len(m.types) { return .Invalid }
			if op < 22 { out = 127 }
		case 24, 25:
			flags := octet(r)
			depth := idx(r)
			leb(r, 33, true)
			t = int(i64(leb(r, 33, true)))
			if t >= len(m.types) || len(c.stack) == 0 { return .Invalid }
			emit(c, u16(300 + op), base + len(c.stack) - 1, int(flags), 0, u64(t))
			jump(c, depth, 12, base)
			return nil
		}
	}
	if n > 65530 { return .Resource_Limit }
	switch op {
	case 0: #reverse for ty in m.types[t].params { consume_one(c, field_type(ty)) }
	case 1, 7: if op == 7 { consume_one(c, 127) }
	case 20 ..= 23:
		actual := consume_one(c, 110)
		if (actual == FUNCREF &&
			   t != -16 &&
			   t != -13 &&
			   (t < 0 || m.types[t].kind != 0x60)) { return .Invalid }
		if op == 22 && t == -18 { out = 0x62 }
	case 2 ..= 4, 15, 26, 27, 29, 30: consume_one(c, 110)
	case 5:
		consume_one(c, field_type(m.types[t].params[j])); consume_one(c, 110)
	case 6:
		consume_one(c, 127); consume_one(c, field_type(m.types[t].params[0]))
	case 8: for _ in 0 ..< n { consume_one(c, field_type(m.types[t].params[0])) }
	case 9, 10:
		consume_one(c, 127); consume_one(c, 127)
	case 11 ..= 14:
		if op == 14 { consume_one(c, field_type(m.types[t].params[0])) }
		consume_one(c, 127); consume_one(c, 110)
	case 28: consume_one(c, 127)
	case: for _ in 0 ..< n { consume_one(c) }
	}
	emit(c, u16(300 + op), base + len(c.stack), j, n, u64(t))
	if out != 0 { push(c, out) }
	return nil
}

@(private)
is_type :: proc(i: ^Instance, v: Value, t: int, nullable: bool) -> bool {
	if v.bits == 0 { return nullable }
	o := object(&i.heap, v)
	if t < 0 {
		switch t {
		case -16: return o == nil && v.bits <= u64(len(i.module.funcs))
		case -17, -18: return true
		case -19: return o != nil || v.bits >> 63 == 1
		case -20: return v.bits >> 63 == 1
		case -21, -22: return o != nil && i.module.types[o.typ].kind == (0x5f if t == -21 else 0x5e)
		case -23: return v.high == EXN
		}
		return false
	}
	actual: int
	if o !=
	   nil { actual = o.typ } else if v.bits <= u64(len(i.module.funcs)) { actual = i.module.funcs[v.bits - 1].signature } else { return false }
	for actual >= 0 {
		if equivalent(i.module, actual, t) { return true }
		actual = i.module.types[actual].parent
	}
	return false
}

@(private)
gc_step :: proc(i: ^Instance, ins: Instruction, slots: []Value, base: int) -> (skip: bool, err: Trap) {
	op, t, j := ins.op - 300, int(ins.imm), int(ins.b)
	s := slots[ins.a:]
	v := s[0]
	o := object(&i.heap, v)
	if (op >= 2 && op <= 5 || op >= 11 && op <= 19) && o == nil { return false, .Null_Reference }
	switch op {
	case 0, 1, 6 ..= 10:
		n := len(i.module.types[t].params)
		if op == 6 { n = int(u32(s[1].bits)) }
		if op == 7 { n = int(u32(s[0].bits)) }
		if op == 8 { n = j }
		if op == 9 || op == 10 { n = int(u32(s[1].bits)) }
		ref, e := allocate_object(i, t, n, base + int(ins.a) + int(ins.d))
		if e != nil { return false, e }
		fields := object(&i.heap, ref).fields
		if op == 0 || op == 8 { copy(fields, s[:n]) }
		if op == 6 { for &field in fields { field = v } }
		if op == 9 || op == 10 {
			if trap := array_init(i, fields, t, j, v.bits, op == 9); trap != nil { return false, trap }
		}
		s[0] = ref
	case 2 ..= 5, 11 ..= 14:
		at := j
		if op >= 11 { at = int(u32(s[1].bits)) }
		if at >= len(o.fields) || j >= len(i.module.types[t].params) { return false, .Out_Of_Bounds }
		if op == 5 || op == 14 {
			o.fields[at] = s[ins.d - 1]
			break
		}
		val := o.fields[at]
		if op == 3 || op == 12 {
			val.bits =
				u64(u32(i32(i8(val.bits)))) if i.module.types[t].params[j] == 0x78 else u64(u32(i32(i16(val.bits))))
		} else if op == 4 || op == 13 {
			val.bits &= 255 if i.module.types[t].params[j] == 0x78 else 65535
		}
		s[0] = val
	case 15: s[0] = value_i32(i32(len(o.fields)))
	case 16 ..= 19:
		off, n := s[1].bits, s[ins.d - 1].bits
		if !fits(off, n, len(o.fields)) { return false, .Out_Of_Bounds }
		dst := o.fields[off:off + n]
		if op == 16 { for &item in dst { item = s[2] } } else if op == 17 {
			src := object(&i.heap, s[2])
			if src == nil { return false, .Null_Reference }
			if !fits(s[3].bits, n, len(src.fields)) { return false, .Out_Of_Bounds }
			copy(dst, src.fields[s[3].bits:][:n])
		} else { return false, array_init(i, dst, t, j, s[2].bits, op == 18) }
	case 20, 21: s[0] = value_i32(i32(is_type(i, v, t, op == 21)))
	case 22, 23: if !is_type(i, v, t, op == 23) { return false, .Bad_Cast }
	case 24, 25: return is_type(i, v, t, j & 2 != 0) == (op == 25), nil
	case 28: s[0] = {
				bits = (v.bits & 0x7fff_ffff) | (1 << 63),
			}
	case 29, 30:
		if v.bits == 0 { return false, .Null_Reference }
		s[0] = value_i32(i32(u32(v.bits) << 1) >> 1 if op == 29 else i32(v.bits & 0x7fff_ffff))
	}
	return false, nil
}

@(private)
array_init :: proc(i: ^Instance, dst: []Value, t, j: int, off: u64, data: bool) -> Trap {
	if !data {
		if !fits(off, u64(len(dst)), len(i.elements[j])) { return .Out_Of_Bounds }
		copy(dst, i.elements[j][off:])
		return nil
	}
	width := 4
	switch i.module.types[t].params[0] {
	case 0x78: width = 1
	case 0x77: width = 2
	case 126, 124: width = 8
	case 123: width = 16
	}
	if !fits(off, u64(width * len(dst)), len(i.data[j])) { return .Out_Of_Bounds }
	for &v, k in dst { v = {}; mem.copy(&v, &i.data[j][int(off) + k * width], width) }
	return nil
}

// Declared parents precede children. Compare chains without host recursion.
@(private)
equivalent :: proc(m: ^Module, a, b: int) -> bool {
	left, right := a, b
	for left != right {
		if left < 0 || right < 0 { return false }
		x, y := m.types[left], m.types[right]
		if x.kind != y.kind ||
		   x.extensible != y.extensible ||
		   x.no_default != y.no_default ||
		   string(x.params) != string(y.params) ||
		   string(x.results) != string(y.results) { return false }
		left, right = x.parent, y.parent
	}
	return true
}
