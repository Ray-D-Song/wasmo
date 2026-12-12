package wasmo

import vm "core:mem/virtual"
import "core:sync"
import "core:time"

@(private)
Instruction :: struct {
	handler:     Thread,
	op, a, b, d: u16,
	imm:         u64,
}
@(private)
Block :: struct {
	kind:                      u8,
	height, start, patch, alt: int,
	params, results:           []u8,
	dead:                      bool,
	handlers:                  [dynamic]int,
	targets:                   [dynamic]int,
}
@(private)
Compiler :: struct {
	stack:         [dynamic]u8,
	blocks:        [dynamic]Block,
	code:          [dynamic]Instruction,
	handlers:      [dynamic]Handler,
	locals:        [dynamic]u8,
	bad:           bool,
	peak, barrier: int,
}

@(private)
consume_one :: proc(c: ^Compiler, want: u8 = 0) -> u8 {
	block := c.blocks[len(c.blocks) - 1]
	if len(c.stack) <= block.height {
		if !block.dead { c.bad = true }
		return want
	}
	t := pop(&c.stack)
	if want != 0 && t != 0 && want != t && (want > 0x74 || t > 0x74) { c.bad = true }
	if want == 0x62 && t == 0x6e { c.bad = true }
	if want == 0x61 && t == 112 { c.bad = true }
	return t
}

@(private)
push :: proc(c: ^Compiler, t: u8) {
	append(&c.stack, t)
	c.peak = max(c.peak, len(c.stack))
}

@(private)
consume :: proc(c: ^Compiler, ts: []u8) {
	#reverse for t in ts { consume_one(c, t) }
}

@(private)
dead :: proc(c: ^Compiler) {
	b := &c.blocks[len(c.blocks) - 1]
	b.dead = true
	resize(&c.stack, b.height)
}

@(private)
emit :: proc(c: ^Compiler, op: u16, a, b, d: int, imm: u64 = 0) -> int {
	at := len(c.code)
	append(&c.code, Instruction{nil, op, u16(max(a, 0)), u16(max(b, 0)), u16(max(d, 0)), imm})
	return at
}

@(private)
jump :: proc(c: ^Compiler, depth: int, op: u16, base: int) {
	if depth >= len(c.blocks) {
		c.bad = true
		return
	}
	b := &c.blocks[len(c.blocks) - 1 - depth]
	ts := b.params if b.kind == 3 else b.results
	original := len(c.stack)
	if op == 12 {
		current := c.blocks[len(c.blocks) - 1]
		for t, j in ts {
			pos := original - len(ts) + j
			if pos < current.height {
				if !current.dead { c.bad = true }
			} else {
				got := c.stack[pos]
				if got != t &&
				   got != 0 &&
				   (got > 0x74 || t > 0x74 || t == 0x61 && got == 112) { c.bad = true }
			}
		}
	} else { consume(c, ts) }
	src := original - len(ts) if op == 12 else len(c.stack)
	at := emit(c, op, base + src, len(ts), base + b.height)
	if op != 12 { for t in ts { push(c, t) } }
	if b.kind == 3 { c.code[at].imm = u64(b.start) } else {
		c.code[at].imm = u64(b.patch)
		b.patch = at + 1
	}
}

@(private)
num_type :: proc(op: u16) -> (from, to: u8, unary: bool) {
	switch op {
	case 0x45 ..= 0x4f: return 127, 127, op == 0x45
	case 0x50 ..= 0x5a: return 126, 127, op == 0x50
	case 0x5b ..= 0x60: return 125, 127, false
	case 0x61 ..= 0x66: return 124, 127, false
	case 0x67 ..= 0x78: return 127, 127, op < 0x6a
	case 0x79 ..= 0x8a: return 126, 126, op < 0x7c
	case 0x8b ..= 0x98: return 125, 125, op < 0x92
	case 0x99 ..= 0xa6: return 124, 124, op < 0xa0
	case:
		src := [?]u8 {
			126,
			125,
			125,
			124,
			124,
			127,
			127,
			125,
			125,
			124,
			124,
			127,
			127,
			126,
			126,
			124,
			127,
			127,
			126,
			126,
			125,
			125,
			124,
			127,
			126,
			127,
			127,
			126,
			126,
			126,
		}
		dst := [?]u8 {
			127,
			127,
			127,
			127,
			127,
			126,
			126,
			126,
			126,
			126,
			126,
			125,
			125,
			125,
			125,
			125,
			124,
			124,
			124,
			124,
			124,
			127,
			126,
			125,
			124,
			127,
			127,
			126,
			126,
			126,
		}
		return src[op - 0xa7], dst[op - 0xa7], true
	}
}

@(private)
ensure_code :: proc(i: ^Instance, f: ^Function) -> bool {
	m := i.module
	if sync.atomic_load(&f.ready) { return true }
	sync.mutex_lock(&f.lock)
	defer sync.mutex_unlock(&f.lock)
	if sync.atomic_load(&f.ready) { return true }
	start := time.tick_now()
	defer if m.config.profile { i.compilation_time += time.tick_since(start) }
	vm.arena_free_all(&i.scratch)
	context.allocator = vm.arena_allocator(&m.arena)
	return compile_function(m, f, &i.scratch, true) == nil
}

@(private)
compile_function :: proc(m: ^Module, f: ^Function, scratch: ^vm.Arena, publish: bool) -> Error {
	persistent := context.allocator
	context.allocator = vm.arena_allocator(scratch)
	r := &Reader{buf = f.body}
	c := &Compiler{}
	c.code = make([dynamic]Instruction, 0, min(len(f.body) / 2 + 4, 65536))
	c.stack = make([dynamic]u8, 0, 32)
	c.blocks = make([dynamic]Block, 0, 8)
	sig := m.types[f.signature]
	if len(sig.params) > 65530 || len(sig.results) > 65530 { return .Resource_Limit }
	append(&c.locals, ..sig.params)
	groups := count(r)
	for _ in 0 ..< groups {
		n := idx(r)
		t := val_type(r)
		if n + len(c.locals) > 65530 { return .Resource_Limit }
		for _ in 0 ..< n { append(&c.locals, t) }
	}
	base := len(c.locals)
	if publish { f.locals = base }
	append(&c.blocks, Block{results = sig.results})
	address: u8 = 127
	if len(m.memories) > 0 && m.memories[0].wide { address = 126 }
	for len(c.blocks) > 0 {
		if r.err != nil || r.pos >= len(r.buf) { return .Malformed }
		if c.bad { return .Invalid }
		op := u16(octet(r))
		sp := base + len(c.stack)
		if sp > 65530 { return .Resource_Limit }
		b := &c.blocks[len(c.blocks) - 1]
		switch op {
		case 0:
			emit(c, op, 0, 0, 0); dead(c)
		case 1:
		case 2, 3, 4, 6, 31:
			if op == 31 && m.config.legacy_exceptions { return .Unsupported }
			if op == 4 { consume_one(c, 127) }
			block := Block {
				kind  = u8(op),
				start = len(c.code),
			}
			t: i64
			if r.pos < len(r.buf) && (r.buf[r.pos] == 0x63 || r.buf[r.pos] == 0x64) {
				val_type(r)
				t = -18
			} else { t = i64(leb(r, 33, true)) }
			if t >= 0 {
				if t >= i64(len(m.types)) || m.types[t].kind != 0x60 { return .Invalid }
				block.params, block.results = m.types[t].params, m.types[t].results
			} else if t != -64 {
				if t < -27 || t < -5 && t > -12 { return .Invalid }
				block.results = make([]u8, 1); block.results[0] = u8(t) & 127
			}
			if op == 31 {
				catches := count(r)
				for _ in 0 ..< catches {
					kind := octet(r)
					if kind > 3 { return .Malformed }
					tag := -1
					if kind < 2 { tag = idx(r); if tag >= len(m.tags) { return .Invalid } }
					depth := idx(r)
					if depth >= len(c.blocks) { return .Invalid }
					target := &c.blocks[len(c.blocks) - 1 - depth]
					args := target.params if target.kind == 3 else target.results
					payload: []u8
					if tag >= 0 { payload = m.types[m.tags[tag]].params }
					if len(args) != len(payload) + int(kind & 1) { return .Invalid }
					for v, k in payload {
						if v != args[k] && (v > 0x74 || args[k] > 0x74) { return .Invalid }
					}
					if kind & 1 != 0 && args[len(args) - 1] > 0x74 { return .Invalid }
					h := Handler {
						start    = len(c.code),
						tag      = tag,
						with_ref = kind & 1 != 0,
						dest     = base + target.height,
						level    = len(c.blocks),
					}
					if target.kind ==
					   3 { h.pc = target.start } else { append(&target.targets, len(c.handlers)) }
					append(&block.handlers, len(c.handlers))
					append(&c.handlers, h)
				}
			}
			consume(c, block.params)
			block.height = len(c.stack)
			for v in block.params { push(c, v) }
			if op == 4 { block.alt = emit(c, 4, sp - 1, 0, 0) + 1 }
			append(&c.blocks, block)
			c.barrier = len(c.code)
		case 7, 25:
			if b.kind != 6 { return .Invalid }
			consume(c, b.results)
			if len(c.stack) != b.height { return .Invalid }
			tag := -1
			if op == 7 {
				tag = idx(r)
				if tag >= len(m.tags) { return .Invalid }
				for v in m.types[m.tags[tag]].params { push(c, v) }
			}
			stop := len(c.code) if len(b.handlers) == 0 else c.handlers[b.handlers[0]].stop
			b.patch = emit(c, 12, 0, 0, 0, u64(b.patch)) + 1
			append(&b.handlers, len(c.handlers))
			append(
				&c.handlers,
				Handler {
					start = b.start,
					stop = stop,
					tag = tag,
					pc = len(c.code),
					dest = base + b.height,
					level = len(c.blocks) - 1,
				},
			)
			b.dead = false
			c.barrier = len(c.code)
		case 8, 9, 10:
			tag := 0
			if op == 8 {
				tag = idx(r)
				if tag >= len(m.tags) { return .Invalid }
				consume(c, m.types[m.tags[tag]].params)
			} else if op == 9 {
				level := idx(r)
				if level >= len(c.blocks) { return .Invalid }
				tag = len(c.blocks) - 1 - level
			} else { consume_one(c, 112) }
			emit(c, op, base + len(c.stack), 0, 0, u64(tag))
			dead(c)
		case 5, 11, 24:
			if op == 24 {
				depth := idx(r)
				if b.kind != 6 || len(b.handlers) != 0 || depth >= len(c.blocks) - 1 { return .Invalid }
				append(
					&c.handlers,
					Handler {
						start = b.start,
						stop = len(c.code),
						level = len(c.blocks) - 1,
						tag = -2,
						pc = len(c.blocks) - 2 - depth,
					},
				)
			}
			consume(c, b.results)
			if len(c.stack) != b.height { return .Invalid }
			if op == 5 {
				if b.kind != 4 || b.alt == 0 { return .Invalid }
				b.patch = emit(c, 12, 0, 0, 0, u64(b.patch)) + 1
				c.code[b.alt - 1].imm = u64(len(c.code))
				b.alt, b.dead = 0, false
				for v in b.params { push(c, v) }
			} else {
				for j in b.targets { c.handlers[j].pc = len(c.code) }
				if b.kind == 31 { for j in b.handlers { c.handlers[j].stop = len(c.code) } }
				if b.alt != 0 {
					if string(b.params) != string(b.results) { return .Invalid }
					c.code[b.alt - 1].imm = u64(len(c.code))
				}
				for b.patch != 0 {
					j := &c.code[b.patch - 1]
					b.patch, j.imm = int(j.imm), u64(len(c.code))
				}
				for v in b.results { push(c, v) }
				pop(&c.blocks)
				if len(c.blocks) == 0 { emit(c, 15, base, len(sig.results), 0) }
			}
			c.barrier = len(c.code)
		case 12, 13:
			depth := idx(r)
			if op == 13 { consume_one(c, 127) }
			jump(c, depth, op, base)
			if op == 12 { dead(c) }
		case 14:
			consume_one(c, 127)
			n := count(r)
			emit(c, 14, sp - 1, 0, 0, u64(n))
			arity := -1
			for _ in 0 ..= n {
				jump(c, idx(r), 12, base)
				if c.bad { return .Invalid }
				size := int(c.code[len(c.code) - 1].b)
				if arity >= 0 && size != arity { return .Invalid }
				arity = size
			}
			dead(c)
		case 15:
			consume(c, sig.results)
			emit(c, 15, base + len(c.stack), len(sig.results), 0)
			dead(c)
		case 16 ..= 21:
			target := idx(r)
			t := target
			tab := 0
			if op == 16 || op == 18 {
				if target >= len(m.funcs) { return .Invalid }
				t = m.funcs[target].signature
			} else if op == 17 || op == 19 {
				tab = idx(r)
				if tab >= len(m.tables) ||
				   m.tables[tab].elem_type != FUNCREF && m.tables[tab].elem_type != 0x61 { return .Invalid }
				consume_one(c, 127)
			} else { consume_one(c, 112) }
			if t >= len(m.types) || m.types[t].kind != 0x60 || tab > 65535 { return .Invalid }
			ft := m.types[t]
			consume(c, ft.params)
			emit(c, op, base + len(c.stack), sp - 1, tab, u64(target))
			if op == 18 || op == 19 || op == 21 {
				if len(ft.results) != len(sig.results) { return .Invalid }
				for result, k in ft.results {
					if !is_assignable(result, sig.results[k]) { return .Invalid }
				}
				dead(c)
			} else { for v in ft.results { push(c, v) } }
		case 26: consume_one(c)
		case 27, 28:
			t: u8
			if op == 28 { if idx(r) != 1 { return .Invalid }; t = val_type(r) }
			consume_one(c, 127)
			t = consume_one(c, t)
			if op == 27 && t != 0 && t <= 0x74 { return .Invalid }
			consume_one(c, t)
			push(c, t)
			emit(c, 27, sp - 3, sp - 2, sp - 1)
		case 32 ..= 34:
			j := idx(r)
			if j >= base { return .Invalid }
			t := c.locals[j]
			if op == 32 {
				emit(c, 32, j, 0, sp)
				push(c, t)
			} else {
				consume_one(c, t)
				if op == 34 { push(c, t) }
				last := len(c.code) - 1
				if op == 33 &&
				   last >= c.barrier &&
				   c.code[last].d == u16(sp - 1) &&
				   (c.code[last].op == 32 ||
						   c.code[last].op >= 0x41 && c.code[last].op <= 0xc4 ||
						   c.code[last].op >= 1024) {
					c.code[last].d = u16(j)
				} else { emit(c, 32, sp - 1, 0, j) }
			}
		case 35, 36:
			j := idx(r)
			if j >= len(m.globals) { return .Invalid }
			g := m.globals[j]
			if op == 35 {
				push(c, g.typ)
				emit(c, op, 0, 0, sp, u64(j))
			} else {if !g.mutable { return .Invalid }; consume_one(c, g.typ)
				emit(c, op, sp - 1, 0, 0, u64(j))}
		case 37, 38:
			j := idx(r)
			if j >= len(m.tables) { return .Invalid }
			if op == 38 { consume_one(c, 112) }
			consume_one(c, 127)
			if op == 37 { push(c, m.tables[j].elem_type) }
			emit(c, op, sp - 1 - int(op == 38), sp - 1, 0, u64(j))
		case 0x28 ..= 0x3e:
			if len(m.memories) == 0 { return .Invalid }
			widths := [?]u8{2, 3, 2, 3, 0, 0, 1, 1, 0, 0, 1, 1, 2, 2, 2, 3, 2, 3, 0, 1, 0, 1, 2}
			ts := [?]u8 {
				127,
				126,
				125,
				124,
				127,
				127,
				127,
				127,
				126,
				126,
				126,
				126,
				126,
				126,
				127,
				126,
				125,
				124,
				127,
				127,
				126,
				126,
				126,
			}
			if idx(r) > int(widths[op - 40]) { return .Invalid }
			off := leb(r, 64 if address == 126 else 32)
			t := ts[op - 40]
			store := op >= 54
			if store { consume_one(c, t) }
			consume_one(c, address)
			src := sp - 1 - int(store)
			if !store && len(c.code) > c.barrier {
				prev := c.code[len(c.code) - 1]
				if prev.op == 32 && int(prev.d) == src && src >= base {
					pop(&c.code)
					src = int(prev.a)
				}
			}
			emit(c, op, src, sp - 1, int(widths[op - 40]), off)
			if !store { push(c, t) }
		case 63, 64:
			j := idx(r)
			if j >= len(m.memories) { return .Invalid }
			typ: u8 = 126 if m.memories[j].wide else 127
			if op == 64 { consume_one(c, typ) }
			emit(c, op, base + len(c.stack), 0, 0, u64(j))
			push(c, typ)
		case 65 ..= 68:
			v: u64
			switch op {
			case 65: v = u64(u32(leb(r, 32, true)))
			case 66: v = leb(r, 64, true)
			case 67, 68: for x, i in take(r, 4 if op == 67 else 8) { v |= u64(x) << uint(i * 8) }
			}
			emit(c, 65, 0, 0, sp, v)
			push(c, u8(192 - op))
		case 0x45 ..= 0xc4:
			src, dst, unary := num_type(op)
			consume_one(c, src)
			if !unary { consume_one(c, src) }
			d := base + len(c.stack)
			a, second := d, sp - 1
			if !unary && len(c.code) > c.barrier && d >= base {
				rhs := c.code[len(c.code) - 1]
				if rhs.op == 65 && int(rhs.d) == second {
					pop(&c.code)
					if len(c.code) > c.barrier {
						lhs := c.code[len(c.code) - 1]
						if int(lhs.d) == d && lhs.op == 32 {
							a = int(lhs.a)
							pop(&c.code)
						}
						if int(lhs.d) == d && lhs.op == 65 {
							v, e := numeric(op, lhs.imm, rhs.imm)
							if e == nil {
								c.code[len(c.code) - 1].imm = v
								push(c, dst)
								continue
							}
						}
					}
					if rhs.imm == 0 &&
					   (op == 0x6a || op == 0x6b || op == 0x72 || op == 0x73 || op == 0x7c || op == 0x7d) {
						if a != d { emit(c, 32, a, 0, d) }
					} else { emit(c, op + 1024, a, 0, d, rhs.imm) }
					push(c, dst)
					continue
				}
				last := c.code[len(c.code) - 1]
				if last.op == 32 && int(last.d) == second {
					second = int(last.a)
					pop(&c.code)
				}
				if len(c.code) > c.barrier && second < base {
					last = c.code[len(c.code) - 1]
					if last.op == 32 && int(last.d) == d {
						a = int(last.a)
						pop(&c.code)
					}
				}
			}
			emit(c, op, a, second, d)
			push(c, dst)
		case 0xd0:
			h := i64(leb(r, 33, true))
			if h >= i64(len(m.types)) { return .Invalid }
			emit(c, 65, 0, 0, sp)
			push(c, 0x61 if h >= 0 else (FUNCREF if h == -16 else 0x6e))
		case 0xd1:
			consume_one(c, 112); push(c, 127); emit(c, 0x50, sp - 1, sp - 1, sp - 1)
		case 0xd2:
			j := idx(r)
			if j >= len(m.funcs) { return .Invalid }
			push(c, 0x61); emit(c, 65, 0, 0, sp, u64(j + 1))
		case 0xd3:
			consume_one(c, 112); consume_one(c, 112); push(c, 127); emit(c, 0xd3, sp - 2, sp - 1, sp - 2)
		case 0xd4:
			consume_one(c, 112); push(c, 112); emit(c, op, sp - 1, 0, 0)
		case 0xd5, 0xd6:
			depth := idx(r)
			t := consume_one(c, 112)
			if op == 0xd6 { push(c, t) }
			jump(c, depth, op, base)
			if op == 0xd5 { push(c, t) } else { consume_one(c) }
		case 0xfd: if e := compile_vector(m, c, r, base, address); e != nil { return e }
		case 0xfe: if e := compile_atomic(m, c, r, base, address); e != nil { return e }
		case 0xfb: if e := compile_gc(m, c, r, base); e != nil { return e }
		case 0xfc:
			sub := idx(r)
			if sub < 8 {
				consume_one(c, 125 - u8(sub >> 1 & 1)); push(c, 127 - u8(sub >> 2))
				emit(c, u16(256 + sub), sp - 1, sp - 1, sp - 1)
			} else {
				if sub > 17 { return .Unsupported }
				x, y := idx(r), 0
				if sub == 8 || sub == 10 || sub == 12 || sub == 14 { y = idx(r) }
				if sub <= 9 && (m.data_count < 0 || x >= len(m.data)) ||
				   sub >= 12 && sub <= 13 && x >= len(m.elements) { return .Invalid }
				if sub == 10 && x != 0 ||
				   sub == 11 && x != 0 ||
				   sub <= 11 && sub != 9 && (y != 0 || len(m.memories) == 0) { return .Invalid }
				if sub >= 14 && x >= len(m.tables) ||
				   (sub == 12 || sub == 14) && y >= len(m.tables) { return .Invalid }
				switch sub {
				case 9, 13, 16:
				case 15:
					consume_one(c, 127); consume_one(c, 112)
				case 8, 10, 11:
					consume_one(c, 127 if sub == 8 else address)
					consume_one(c, address if sub == 10 else 127)
					consume_one(c, address)
				case:
					consume_one(c, 127); consume_one(c, 112 if sub == 17 else 127); consume_one(c, 127)
				}
				if y > 65535 { return .Resource_Limit }
				emit(c, u16(256 + sub), base + len(c.stack), y, 0, u64(x))
				if sub == 15 || sub == 16 { push(c, 127) }
			}
		case: return .Unsupported
		}
	}
	if c.bad { return .Invalid }
	if c.peak + base > 65531 { return .Resource_Limit }
	if r.err != nil || r.pos != len(r.buf) { return .Malformed }
	if !publish { return nil }
	// No instruction may jump into the middle of a fused pair.
	targets := make([]bool, len(c.code) + 1)
	for ins in c.code {
		if ins.op == 4 || ins.op == 12 || ins.op == 13 || ins.op == 0xd5 || ins.op == 0xd6 {
			if ins.imm >= u64(len(c.code)) { return .Invalid }
			targets[ins.imm] = true
		}
	}
	for h in c.handlers { if h.tag != -2 { targets[h.pc] = true } }
	for &ins, j in c.code {
		if j + 1 >= len(c.code) || targets[j + 1] { continue }
		next := c.code[j + 1]
		cmp := ins.op & 1023
		if cmp >= 0x45 &&
		   cmp <= 0x66 &&
		   next.op == 13 &&
		   next.b == 0 &&
		   next.a == ins.d &&
		   int(ins.d) >= base {
			ins.op += 2048
		}
		// A local read followed by its only consumer can bypass the temporary.
		if ins.op == 32 && int(ins.d) >= base && ins.d == next.a {
			if next.op == 13 && next.b == 0 || next.op == 4 || next.op == 15 && next.b == 1 {
				src := ins.a
				if next.op == 13 { ins.op = 332 } else if next.op == 4 { ins.op = 333 } else { ins.op = 15 }
				ins.a, ins.b, ins.imm = src, next.b, next.imm
			}
		}
	}
	f.handlers = make([]Handler, len(c.handlers), persistent)
	copy(f.handlers, c.handlers[:])
	f.slots = base + c.peak + 4
	f.code = make([]Instruction, len(c.code), persistent)
	copy(f.code, c.code[:])
	for &ins in f.code { ins.handler = thread_for(ins) }
	sync.atomic_store(&f.ready, true)
	return nil
}
