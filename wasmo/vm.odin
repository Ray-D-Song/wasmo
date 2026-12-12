package wasmo

import "core:mem"
import vm "core:mem/virtual"
import "core:sync"

@(private)
Frame :: struct {
	code:            []Instruction,
	pc, base, index: int,
}

call :: proc(i: ^Instance, name: string, args, results: []Value) -> Trap {
	e, ok := i.module.exports[name]
	if !ok || e.kind != 0 { return .ExportNotFound }
	return call_index(i, e.index, args, results)
}

@(private)
grow_buffer :: proc(buf: ^[]$T, n: int) {
	if len(buf^) >= n { return }
	next := make([]T, max(n, len(buf^) * 2))
	copy(next, buf^)
	buf^ = next
}

@(private)
host_call :: proc(i: ^Instance, target: int, args, results: []Value) -> Trap {
	h := i.hosts[target]
	if h.foreign_instance != nil { return call_index(h.foreign_instance, h.index, args, results) }
	context.allocator = i.store.allocator
	return h.callback({i, h.data, i.module.funcs[target].host.name}, args, results)
}

call_index :: proc(i: ^Instance, index: int, args, results: []Value) -> Trap {
	m := i.module
	if index < 0 || index >= len(m.funcs) { return .ExportNotFound }
	f := &m.funcs[index]
	sig := m.types[f.signature]
	if len(args) != len(sig.params) || len(results) != len(sig.results) { return .Bad_Signature }
	if i.active { return .Stack_Overflow }
	i.active = true
	defer i.active = false
	if index < m.imported { return host_call(i, index, args, results) }
	context.allocator = vm.arena_allocator(&i.arena)
	if !ensure_code(i, f) { return .Host_Error }
	clear(&i.caught)
	current := index
	grow_buffer(&i.stack, f.slots)
	copy(i.stack, args)
	for &v in i.stack[len(args):f.locals] { v = {} }
	code, pc, base, depth := f.code, 0, 0, 0
	slots := i.stack
	memory := memory_bytes(i.memory)
	threaded := #config(THREADED, true) && !m.config.profile && (i.memory == nil || !i.memory.shared)
	for {
		if threaded && code[pc].handler != stop {
			state := Cursor{i, depth, base, current}
			pc = code[pc].handler(
				raw_data(code),
				pc,
				raw_data(slots),
				raw_data(memory),
				u64(len(memory)),
				&state,
			)
			depth, base, current = state.depth, state.base, state.current
			slots = i.stack[base:]
			code = m.funcs[current].code
		}
		if m.config.profile { i.instructions += 1 }
		ins := code[pc]
		pc += 1
		a, b, d := int(ins.a), int(ins.b), int(ins.d)
		op := ins.op
		x := int(ins.imm)
		switch op {
		case 0: return .Unreachable
		case 4: if u32(slots[a].bits) == 0 { pc = x }
		case 8, 9, 10:
			ex, e := raise_exception(i, ins, slots, depth)
			if e != nil { return e }
			for {
				h, ok := find_catch(m.funcs[current].handlers, pc - 1, ex.tag)
				if ok {
					dest := h.dest
					if h.tag >= 0 {
						if dest + len(ex.values) > len(slots) { return .Bad_Signature }
						copy(slots[dest:], ex.values)
						dest += len(ex.values)
					}
					if h.with_ref { slots[dest] = ex.ref }
					append(&i.caught, Caught{depth, h.level, ex})
					pc = h.pc
					break
				}
				if depth == 0 { return .Exception }
				depth -= 1
				frame := i.frames[depth]
				code, pc, base, current = frame.code, frame.pc, frame.base, frame.index
				slots = i.stack[base:]
			}
		case 0xd5, 0xd6: if (slots[a + b - int(op == 0xd6)].bits == 0) == (op == 0xd5) {
					copy(slots[d:d + b], slots[a:a + b])
					pc = x
				}
		case 300 ..= 330:
			skip, e := gc_step(i, ins, slots, base)
			if e != nil { return e }
			if skip { pc += 1 }
		case 332, 333: pc = x if (u32(slots[a].bits) != 0) == (op == 332) else pc + 1
		case 12, 13: if op == 12 || u32(slots[a + b].bits) != 0 {
					if b > 0 { copy(slots[d:d + b], slots[a:a + b]) }
					pc = x
				}
		case 14: pc += min(int(u32(slots[a].bits)), x)
		case 15:
			if depth == 0 {
				copy(results, slots[a:a + b])
				return nil
			}
			if b > 0 { copy(slots[:b], slots[a:a + b]) }
			depth -= 1
			frame := i.frames[depth]
			code, pc, base, current = frame.code, frame.pc, frame.base, frame.index
			slots = i.stack[base:]
		case 16 ..= 21:
			target := x
			if op != 16 && op != 18 {
				ref := slots[b].bits
				if op == 17 || op == 19 {
					table := i.tables[d].values
					if ref >= u64(len(table)) { return .Out_Of_Bounds }
					ref = table[ref].bits
				}
				if ref == 0 || ref > u64(len(m.funcs)) { return .Null_Reference }
				target = int(ref - 1)
				t := m.funcs[target].signature
				if t != x &&
				   (string(m.types[t].params) != string(m.types[x].params) ||
						   string(m.types[t].results) !=
							   string(m.types[x].results)) { return .Bad_Signature }
			}
			callee := &m.funcs[target]
			ft := m.types[callee.signature]
			n, k := len(ft.params), len(ft.results)
			tail := op == 18 || op == 19 || op == 21
			if tail {
				copy(slots[:n], slots[a:a + n])
				a = 0
			}
			if target < m.imported {
				if k > len(slots) - a {
					grow_buffer(&i.stack, base + a + k)
					slots = i.stack[base:]
				}
				ret := slots[a:a + k]
				if n > 0 && k > 0 {
					grow_buffer(&i.stack, base + a + n + k)
					slots = i.stack[base:]
					ret = slots[a + n:a + n + k]
				}
				if e := host_call(i, target, slots[a:a + n], ret); e != nil { return e }
				copy(slots[a:], ret)
				memory = memory_bytes(i.memory)
				if tail {
					if depth == 0 {
						copy(results, slots[:k])
						return nil
					}
					depth -= 1
					frame := i.frames[depth]
					code, pc, base, current = frame.code, frame.pc, frame.base, frame.index
					slots = i.stack[base:]
				}
				continue
			}
			if !ensure_code(i, callee) { return .Host_Error }
			if !tail {
				if depth >= 65536 || base + a > 1 << 23 { return .Stack_Overflow }
				grow_buffer(&i.frames, depth + 1)
				i.frames[depth] = {code, pc, base, current}
				depth += 1
				base += a
			}
			grow_buffer(&i.stack, base + callee.slots)
			slots = i.stack[base:]
			for &v in slots[n:callee.locals] { v = {} }
			code, pc, current = callee.code, 0, target
		case 27: if u32(slots[d].bits) == 0 { slots[a] = slots[b] }
		case 32: slots[d] = slots[a]
		case 35: slots[d] = i.globals[x]^
		case 36: i.globals[x]^ = slots[a]
		case 37, 38:
			tab := i.tables[x]
			j := slots[a].bits
			if j >= u64(len(tab.values)) { return .Out_Of_Bounds }
			if op == 37 { slots[a] = tab.values[j] } else { tab.values[j] = slots[b] }
		case 40 ..= 62:
			addr := slots[a].bits
			if !i.memory.wide { addr = u64(u32(addr)) }
			width := 1 << uint(d)
			if i.memory.shared {
				sync.mutex_lock(&i.memory.mutex)
				memory = memory_bytes(i.memory)
			}
			defer if i.memory.shared { sync.mutex_unlock(&i.memory.mutex) }
			if addr > u64(len(memory)) ||
			   !fits(ins.imm, u64(width), len(memory) - int(addr)) { return .Out_Of_Bounds }
			p := &memory[addr + ins.imm]
			if op >= 54 {
				mem.copy(p, &slots[b].bits, width)
				continue
			}
			v: u64
			mem.copy(&v, p, width)
			switch op {
			case 44: v = u64(u32(i32(i8(v))))
			case 46: v = u64(u32(i32(i16(v))))
			case 48: v = u64(i64(i8(v)))
			case 50: v = u64(i64(i16(v)))
			case 52: v = u64(i64(i32(v)))
			}
			slots[b] = {
				bits = v,
			}
		case 63: slots[a] = {
					bits = u64(len(memory_bytes(i.memories[x])) / PAGE_SIZE),
				}
		case 64:
			target_mem := i.memories[x]
			delta := slots[a].bits
			limit := m.config.memory_limit
			old, ok := u64(0), false
			if limit == 0 ||
			   fits(memory_usage(i).total, 0, int(limit)) &&
				   delta <= (limit - memory_usage(i).total) / PAGE_SIZE {
				old, ok = memory_grow(target_mem, delta)
			}
			if !ok { old = ~u64(0) if target_mem.wide else 0xffff_ffff }
			slots[a] = {
				bits = old,
			}
			memory = memory_bytes(i.memory)
		case 65: slots[d] = {
					bits = ins.imm,
				}
		case 1024 ..= 4095:
			rhs := ins.imm if op & 1024 != 0 else slots[b].bits
			v, e := numeric(op & 1023, slots[a].bits, rhs)
			if e != nil { return e }
			if op & 2048 != 0 {
				pc = int(code[pc].imm) if v != 0 else pc + 1
			} else {slots[d] = {
					bits = v,
				}}
		case 0x45 ..= 0xc4, 256 ..= 263:
			v, e := numeric(op, slots[a].bits, slots[b].bits)
			if e != nil { return e }
			slots[d] = {
				bits = v,
			}
		case 0xd3: slots[d] = value_i32(i32(slots[a] == slots[b]))
		case 0xd4: if slots[a].bits == 0 { return .Null_Reference }
		case 512 ..= 787: if e := vector_step(i, ins, slots[a:]); e != nil { return e }
		case 400 ..= 478: if e := atomic_step(i.memory, ins, slots[a:]); e != nil { return e }
		case 264 ..= 273: if e := bulk(i, ins, slots[a:]); e != nil { return e }
		case: return .Unreachable
		}
	}
}

@(private)
bulk :: proc(i: ^Instance, ins: Instruction, s: []Value) -> Trap {
	x, y := int(ins.imm), int(ins.b)
	dst, src, n := s[0].bits, s[1].bits, s[2].bits
	switch ins.op {
	case 264, 266, 267:
		mem := memory_bytes(i.memory)
		if !fits(dst, n, len(mem)) { return .Out_Of_Bounds }
		if ins.op == 267 {
			for &v in mem[dst:dst + n] { v = u8(src) }
		} else {
			data := mem
			if ins.op == 264 { data = i.data[x] }
			if !fits(src, n, len(data)) { return .Out_Of_Bounds }
			copy(mem[dst:dst + n], data[src:src + n])
		}
	case 265: i.data[x] = nil
	case 268, 270, 273:
		tab := i.tables[y] if ins.op == 268 else i.tables[x]
		if !fits(dst, n, len(tab.values)) { return .Out_Of_Bounds }
		if ins.op == 273 {
			for &v in tab.values[dst:dst + n] { v = s[1] }
		} else {
			values := i.elements[x] if ins.op == 268 else i.tables[y].values[:]
			if !fits(src, n, len(values)) { return .Out_Of_Bounds }
			copy(tab.values[dst:dst + n], values[src:src + n])
		}
	case 269: i.elements[x] = nil
	case 271:
		tab := i.tables[x]
		old := len(tab.values)
		if !fits(u64(old), src, int(min(tab.maximum, 1 << 24))) {
			s[0] = value_i32(-1)
			return nil
		}
		resize(&tab.values, old + int(src))
		for &v in tab.values[old:] { v = s[0] }
		s[0] = value_i32(i32(old))
	case 272: s[0] = value_i32(i32(len(i.tables[x].values)))
	}
	return nil
}
