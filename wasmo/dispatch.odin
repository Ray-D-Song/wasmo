package wasmo

import "core:mem"
import "core:sync"

@(private)
Cursor :: struct {
	instance:             ^Instance,
	depth, base, current: int,
}


// Only validated slot indices and linked jump targets reach the threaded loop.
// No pointer survives a host call, stack growth, memory growth or a GC safepoint.
@(private)
Thread :: proc "preserve/none" (
	code: [^]Instruction,
	pc: int,
	s: [^]Value,
	mem_base: [^]byte,
	size: u64,
	state: ^Cursor,
) -> int

@(private)
stop :: proc "preserve/none" (
	code: [^]Instruction,
	pc: int,
	s: [^]Value,
	mem_base: [^]byte,
	size: u64,
	state: ^Cursor,
) -> int {
	return pc
}

@(private)
step :: proc($OP: u16) -> Thread {
	return(
		proc "preserve/none" (
			code: [^]Instruction,
			pc: int,
			s: [^]Value,
			mem_base: [^]byte,
			size: u64,
			state: ^Cursor,
		) -> int {
			ins := code[pc]
			a, b, d := ins.a, ins.b, ins.d
			_, _, _ = a, b, d
			next := pc + 1
			when OP == 16 {
				i := state.instance
				target := int(ins.imm)
				callee := &i.module.funcs[target]
				if !sync.atomic_load(&callee.ready) || state.depth >= len(i.frames) { return pc }
				start := state.base + int(a)
				if start + callee.slots > len(i.stack) { return pc }
				i.frames[state.depth] = {i.module.funcs[state.current].code, next, state.base, state.current}
				state.depth += 1
				state.base, state.current = start, target
				args := len(i.module.types[callee.signature].params)
				locals := callee.locals - args
				dst := raw_data(i.stack)[start:]
				if locals <= 4 {
					for j in 0 ..< locals { dst[args + j] = {} }
				} else { mem.zero(&dst[args], locals * size_of(Value)) }
				stream := raw_data(callee.code)
				return #must_tail stream[0].handler(stream, 0, dst, mem_base, size, state)
			}
			else when OP == 15 {
				if state.depth == 0 { return pc }
				if b == 1 { s[0] = s[a] } else if b != 0 { mem.copy(&s[0], &s[a], int(b) * size_of(Value)) }
				state.depth -= 1
				frame := state.instance.frames[state.depth]
				state.base, state.current = frame.base, frame.index
				dst := raw_data(state.instance.stack)[frame.base:]
				stream := raw_data(frame.code)
				return #must_tail stream[frame.pc].handler(stream, frame.pc, dst, mem_base, size, state)
			}
			else when OP == 35 { s[d] = state.instance.globals[ins.imm]^ }
			else when OP == 36 { state.instance.globals[ins.imm]^ = s[a] }
			else when OP == 32 { s[d] = s[a] }
			else when OP == 65 {s[d] = {
					bits = ins.imm,
				}}
				else when OP == 332 || OP == 333 {
				next = int(ins.imm) if (u32(s[a].bits) != 0) == (OP == 332) else pc + 2
			}
			else when OP == 4 { if u32(s[a].bits) == 0 { next = int(ins.imm) } }
			else when OP == 12 { next = int(ins.imm) }
			else when OP == 13 { if u32(s[a].bits) != 0 { next = int(ins.imm) } }
			else when OP == 14 { next += min(int(u32(s[a].bits)), int(ins.imm)) }
			else when OP == 27 { if u32(s[d].bits) == 0 { s[a] = s[b] } }
			else when OP >= 40 && OP <= 62 {
				addr := s[a].bits
				WIDTHS :: [?]int{4, 8, 4, 8, 1, 1, 2, 2, 1, 1, 2, 2, 4, 4, 4, 8, 4, 8, 1, 2, 1, 2, 4}
				width :: WIDTHS[OP - 40]
				if addr > size || ins.imm > size - addr || u64(width) > size - addr - ins.imm { return pc }
				p := &mem_base[addr + ins.imm]
				when OP >= 54 { mem.copy(p, &s[b].bits, width) } else {
					v: u64
					mem.copy(&v, p, width)
					when OP == 44 { v = u64(u32(i32(i8(v)))) }
					else when OP == 46 { v = u64(u32(i32(i16(v)))) }
					else when OP == 48 { v = u64(i64(i8(v))) }
					else when OP == 50 { v = u64(i64(i16(v))) }
					else when OP == 52 { v = u64(i64(i32(v))) }
					s[b] = {
						bits = v,
					}
				}
			} else {
				x := s[a].bits
				y := ins.imm if ins.op & 1024 != 0 else s[b].bits
				u, v := u32(x), u32(y)
				_, _ = u, v
				z: u64
				when OP == 0x45 { z = u64(u == 0) }
				else when OP == 0x46 { z = u64(u == v) }
				else when OP == 0x47 { z = u64(u != v) }
				else when OP == 0x48 { z = u64(i32(u) < i32(v)) }
				else when OP == 0x49 { z = u64(u < v) }
				else when OP == 0x4a { z = u64(i32(u) > i32(v)) }
				else when OP == 0x4b { z = u64(u > v) }
				else when OP == 0x4c { z = u64(i32(u) <= i32(v)) }
				else when OP == 0x4d { z = u64(u <= v) }
				else when OP == 0x4e { z = u64(i32(u) >= i32(v)) }
				else when OP == 0x4f { z = u64(u >= v) }
				else when OP == 0x50 { z = u64(x == 0) }
				else when OP == 0x51 { z = u64(x == y) }
				else when OP == 0x52 { z = u64(x != y) }
				else when OP == 0x53 { z = u64(i64(x) < i64(y)) }
				else when OP == 0x54 { z = u64(x < y) }
				else when OP == 0x55 { z = u64(i64(x) > i64(y)) }
				else when OP == 0x56 { z = u64(x > y) }
				else when OP == 0x57 { z = u64(i64(x) <= i64(y)) }
				else when OP == 0x58 { z = u64(x <= y) }
				else when OP == 0x59 { z = u64(i64(x) >= i64(y)) }
				else when OP == 0x5a { z = u64(x >= y) }
				else when OP == 0x6a { z = u64(u + v) }
				else when OP == 0x6b { z = u64(u - v) }
				else when OP == 0x6c { z = u64(u * v) }
				else when OP == 0x71 { z = u64(u & v) }
				else when OP == 0x72 { z = u64(u | v) }
				else when OP == 0x73 { z = u64(u ~ v) }
				else when OP == 0x74 { z = u64(u << (v & 31)) }
				else when OP == 0x75 { z = u64(u32(i32(u) >> (v & 31))) }
				else when OP == 0x76 { z = u64(u >> (v & 31)) }
				else when OP == 0x7c { z = x + y }
				else when OP == 0x7d { z = x - y }
				else when OP == 0x7e { z = x * y }
				else when OP == 0x83 { z = x & y }
				else when OP == 0x84 { z = x | y }
				else when OP == 0x85 { z = x ~ y }
				else when OP == 0x86 { z = x << (y & 63) }
				else when OP == 0x87 { z = u64(i64(x) >> (y & 63)) }
				else when OP == 0x88 { z = x >> (y & 63) }
				else when OP == 0xa7 || OP == 0xad { z = u64(u) }
				else when OP == 0xac { z = u64(i64(i32(u))) } else { return pc }
				when OP >= 0x45 && OP <= 0x5a {
					if ins.op & 2048 !=
					   0 { next = int(code[next].imm) if z != 0 else next + 1 } else {s[d] = {
							bits = z,
						}}
				} else {s[d] = {
						bits = z,
					}}
			}
			return #must_tail code[next].handler(code, next, s, mem_base, size, state)
		} \
	)
}

@(private)
thread_for :: proc(ins: Instruction) -> Thread {
	if (ins.op == 12 || ins.op == 13) && ins.b != 0 { return stop }
	op := ins.op & 1023
	switch op {
	case 15: return step(15)
	case 16: return step(16)
	case 35: return step(35)
	case 36: return step(36)
	case 332: return step(332)
	case 333: return step(333)
	case 4: return step(4)
	case 12: return step(12)
	case 13: return step(13)
	case 14: return step(14)
	case 27: return step(27)
	case 32: return step(32)
	case 40: return step(40)
	case 41: return step(41)
	case 42: return step(42)
	case 43: return step(43)
	case 44: return step(44)
	case 45: return step(45)
	case 46: return step(46)
	case 47: return step(47)
	case 48: return step(48)
	case 49: return step(49)
	case 50: return step(50)
	case 51: return step(51)
	case 52: return step(52)
	case 53: return step(53)
	case 54: return step(54)
	case 55: return step(55)
	case 56: return step(56)
	case 57: return step(57)
	case 58: return step(58)
	case 59: return step(59)
	case 60: return step(60)
	case 61: return step(61)
	case 62: return step(62)
	case 65: return step(65)
	case 0x45: return step(0x45)
	case 0x46: return step(0x46)
	case 0x47: return step(0x47)
	case 0x48: return step(0x48)
	case 0x49: return step(0x49)
	case 0x4a: return step(0x4a)
	case 0x4b: return step(0x4b)
	case 0x4c: return step(0x4c)
	case 0x4d: return step(0x4d)
	case 0x4e: return step(0x4e)
	case 0x4f: return step(0x4f)
	case 0x50: return step(0x50)
	case 0x51: return step(0x51)
	case 0x52: return step(0x52)
	case 0x53: return step(0x53)
	case 0x54: return step(0x54)
	case 0x55: return step(0x55)
	case 0x56: return step(0x56)
	case 0x57: return step(0x57)
	case 0x58: return step(0x58)
	case 0x59: return step(0x59)
	case 0x5a: return step(0x5a)
	case 0x6a: return step(0x6a)
	case 0x6b: return step(0x6b)
	case 0x6c: return step(0x6c)
	case 0x71: return step(0x71)
	case 0x72: return step(0x72)
	case 0x73: return step(0x73)
	case 0x74: return step(0x74)
	case 0x75: return step(0x75)
	case 0x76: return step(0x76)
	case 0x7c: return step(0x7c)
	case 0x7d: return step(0x7d)
	case 0x7e: return step(0x7e)
	case 0x83: return step(0x83)
	case 0x84: return step(0x84)
	case 0x85: return step(0x85)
	case 0x86: return step(0x86)
	case 0x87: return step(0x87)
	case 0x88: return step(0x88)
	case 0xa7: return step(0xa7)
	case 0xac: return step(0xac)
	case 0xad: return step(0xad)
	}
	return stop
}
