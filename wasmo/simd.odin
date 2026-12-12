package wasmo

import "core:math/bits"
import "core:mem"
import "core:simd"

@(private)
lane_size :: proc(op: int) -> int {
	switch op {
	case 15, 21 ..= 23: return 1
	case 16, 24 ..= 26: return 2
	case 17, 19, 27, 28, 31, 32: return 4
	}
	return 8
}

@(private)
compile_vector :: proc(m: ^Module, c: ^Compiler, r: ^Reader, base: int, addr: u8) -> Error {
	op := idx(r)
	if op > 0x113 { return .Malformed }
	n, lane, width := 2, 0, 0
	imm: u64
	result: u8 = 123
	if op <= 11 || op >= 84 && op <= 93 {
		if len(m.memories) == 0 { return .Invalid }
		sizes := [12]int{4, 3, 3, 3, 3, 3, 3, 0, 1, 2, 3, 4}
		if op <= 11 { width = sizes[op] } else if op <= 91 { width = (op - 84) % 4 } else { width = op - 90 }
		if idx(r) > width { return .Invalid }
		imm = leb(r, 64 if addr == 126 else 32)
		if op >= 84 && op <= 91 {
			lane = int(octet(r))
			if lane >= 16 >> uint(width) { return .Invalid }
		}
		if op == 11 || op >= 84 && op <= 91 { consume_one(c, 123) }
		if op == 11 || op >= 88 && op <= 91 { result = 0 }
		consume_one(c, addr)
		n = 0
	} else if op == 12 || op == 13 {
		imm = u64(len(m.bytes) - len(r.buf) + r.pos)
		data := take(r, 16)
		if len(data) != 16 { return .Malformed }
		if op == 12 { n = 0 } else { for v in data { if v >= 32 { return .Invalid } } }
		// Function bodies are slices into the module's owned bytes.
		imm = u64(uintptr(raw_data(data)) - uintptr(raw_data(m.bytes)))
	} else if op >= 15 && op <= 34 {
		width = lane_size(op)
		typ: u8 = 127
		switch op {
		case 18, 29, 30: typ = 126
		case 19, 31, 32: typ = 125
		case 20, 33, 34: typ = 124
		}
		if op <= 20 {
			consume_one(c, typ)
			n = 0
		} else {
			lane = int(octet(r))
			if lane >= 16 / width { return .Invalid }
			if op == 23 ||
			   op == 26 ||
			   op == 28 ||
			   op == 30 ||
			   op == 32 ||
			   op == 34 { consume_one(c, typ) } else { result = typ }
			n = 1
		}
	} else {
		switch op {
		case 0x4d,
			 0x5e ..=
			 0x62,
			 0x67 ..=
			 0x6a,
			 0x74,
			 0x75,
			 0x7a,
			 0x7c ..=
			 0x81,
			 0x87 ..=
			 0x8a,
			 0x94,
			 0xa0,
			 0xa1,
			 0xa7 ..=
			 0xaa,
			 0xc0,
			 0xc1,
			 0xc7 ..=
			 0xca,
			 0xe0,
			 0xe1,
			 0xe3,
			 0xec,
			 0xed,
			 0xef,
			 0xf8 ..=
			 0xff,
			 0x101 ..=
			 0x104:
			n = 1
		case 0x53, 0x63, 0x64, 0x83, 0x84, 0xa3, 0xa4, 0xc3, 0xc4:
			n = 1; result = 127
		case 0x52, 0x105 ..= 0x10c, 0x113: n = 3
		case 0x6b ..= 0x6d, 0x8b ..= 0x8d, 0xab ..= 0xad, 0xcb ..= 0xcd:
			consume_one(c, 127); n = 1
		case 0x9a,
			 0xa2,
			 0xa5,
			 0xa6,
			 0xaf,
			 0xb0,
			 0xb2 ..=
			 0xb4,
			 0xbb,
			 0xc2,
			 0xc5,
			 0xc6,
			 0xcf,
			 0xd0,
			 0xd2 ..=
			 0xd4,
			 0xe2,
			 0xee:
			return .Malformed
		}
	}
	for _ in 0 ..< n { consume_one(c, 123) }
	emit(c, u16(512 + op), base + len(c.stack), lane, width, imm)
	if result != 0 { push(c, result) }
	return nil
}

@(private)
lane_get :: #force_inline proc(v: Value, j, w: int) -> u64 {
	x := v.bits if j * w < 8 else v.high
	return (x >> uint(j * w % 8 * 8)) & ((u64(1) << uint(w * 8)) - 1)
}

@(private)
lane_signed :: #force_inline proc(x: u64, w: int) -> i64 {
	shift := uint(64 - w * 8)
	return i64(x << shift) >> shift
}

@(private)
lane_put :: #force_inline proc(v: ^Value, j, w: int, x: u64) {
	p := &v.bits if j * w < 8 else &v.high
	shift := uint(j * w % 8 * 8)
	mask := ((u64(1) << uint(w * 8)) - 1) << shift
	p^ = (p^ &~ mask) | ((x << shift) & mask)
}

@(private)
vector_memory :: proc(i: ^Instance, ins: Instruction, s: []Value) -> Trap {
	op := int(ins.op) - 512
	buf := memory_bytes(i.memory)
	n := 1 << ins.d
	p := s[0].bits
	if p > u64(len(buf)) || !fits(ins.imm, u64(n), len(buf) - int(p)) { return .Out_Of_Bounds }
	p += ins.imm
	if op == 11 {
		mem.copy(&buf[p], &s[1], 16)
		return nil
	}
	if op >= 88 && op <= 91 {
		x := lane_get(s[1], int(ins.b), n)
		mem.copy(&buf[p], &x, n)
		return nil
	}
	v: Value
	mem.copy(&v, &buf[p], n)
	if op >= 1 && op <= 6 {
		w := 1 << uint((op - 1) / 2)
		for j := 8 / w - 1; j >= 0; j -= 1 {
			x := lane_get(v, j, w)
			if op & 1 == 1 { x = u64(lane_signed(x, w)) }
			lane_put(&v, j, w * 2, x)
		}
	} else if op >= 7 && op <= 10 {
		for j in 1 ..< 16 / n { lane_put(&v, j, n, v.bits) }
	} else if op >= 84 && op <= 87 {
		x := v.bits
		v = s[1]
		lane_put(&v, int(ins.b), n, x)
	}
	s[0] = v
	return nil
}

@(private)
saturated :: proc(x: i64, w: int, signed: bool) -> u64 {
	bound := i64(1) << uint(w * 8 - int(signed))
	return u64(clamp(x, -bound if signed else 0, bound - 1))
}

@(private)
vector_step :: proc(i: ^Instance, ins: Instruction, s: []Value) -> Trap {
	op := int(ins.op) - 512
	if op <= 11 || op >= 84 && op <= 93 { return vector_memory(i, ins, s) }
	a, b, c := s[0], s[1], s[2]
	out: Value
	lane, w := int(ins.b), int(ins.d)
	switch op {
	case 12: mem.copy(&out, &i.module.bytes[ins.imm], 16)
	case 13, 14, 0x100: for j in 0 ..< 16 {
				k := int(i.module.bytes[int(ins.imm) + j]) if op == 13 else int(lane_get(b, j, 1))
				if k <
				   16 { lane_put(&out, j, 1, lane_get(a, k, 1)) } else if op == 13 { lane_put(&out, j, 1, lane_get(b, k - 16, 1)) }
			}
	case 15 ..= 20: for j in 0 ..< 16 / w { lane_put(&out, j, w, a.bits) }
	case 23, 26, 28, 30, 32, 34:
		out = a; lane_put(&out, lane, w, b.bits)
	case 21, 22, 24, 25, 27, 29, 31, 33:
		out.bits = lane_get(a, lane, w)
		if op == 21 || op == 24 { out = value_i32(i32(lane_signed(out.bits, w))) }
	case 0x4d: out = {~a.bits, ~a.high}
	case 0x4e: out = {a.bits & b.bits, a.high & b.high}
	case 0x4f: out = {a.bits &~ b.bits, a.high &~ b.high}
	case 0x50: out = {a.bits | b.bits, a.high | b.high}
	case 0x51: out = {a.bits ~ b.bits, a.high ~ b.high}
	case 0x52, 0x109 ..= 0x10c:
		out = {(a.bits & c.bits) | (b.bits &~ c.bits), (a.high & c.high) | (b.high &~ c.high)}
	case 0x53: out = value_i32(i32(a.bits | a.high != 0))
	case 0x6e: out = transmute(Value)(transmute(simd.u8x16)a + transmute(simd.u8x16)b)
	case 0x8e: out = transmute(Value)(transmute(simd.u16x8)a + transmute(simd.u16x8)b)
	case 0xae: out = transmute(Value)(transmute(simd.u32x4)a + transmute(simd.u32x4)b)
	case 0xce: out = transmute(Value)(transmute(simd.u64x2)a + transmute(simd.u64x2)b)
	case 0x5e, 0x5f, 0xf8 ..= 0xff, 0x101 ..= 0x104:
		if op >= 0x101 { op = 0xf8 + (op - 0x101) % 2 + 4 * ((op - 0x101) / 2) }
		codes := [8]u16{256, 257, 0xb2, 0xb3, 258, 259, 0xb7, 0xb8}
		src, dst := 4, 4
		code: u16
		if op == 0x5e {
			code = 0xb6
			src = 8
		} else if op == 0x5f {
			code = 0xbb
			dst = 8
		} else {
			code = codes[op - 0xf8]
			if op == 0xfc || op == 0xfd { src = 8 }
			if op >= 0xfe { dst = 8 }
		}
		for j in 0 ..< 16 / max(src, dst) {
			v, _ := numeric(code, lane_get(a, j, src), 0)
			lane_put(&out, j, dst, v)
		}
	case 0x41 ..=
		 0x4c,
		 0x67 ..=
		 0x6a,
		 0x74,
		 0x75,
		 0x7a,
		 0x94,
		 0xe0 ..=
		 0xf7,
		 0x105 ..=
		 0x108,
		 0x10d ..=
		 0x110:
		out = vector_float(op, a, b, c)
	case: out = vector_integer(op, a, b, c)
	}
	s[0] = out
	return nil
}

@(private)
vector_float :: proc(op: int, a, b, c: Value) -> (out: Value) {
	w := 4
	k := op
	switch op {
	case 0x41 ..= 0x4c:
		w = 4 if op < 0x47 else 8; k = (op - 0x41) % 6 - 6
	case 0x67 ..= 0x6a: k = op - 0x67 + 2
	case 0x74, 0x75:
		w = 8; k = op - 0x74 + 2
	case 0x7a:
		w = 8; k = 4
	case 0x94:
		w = 8; k = 5
	case 0x105 ..= 0x108:
		w = 4 if op < 0x107 else 8; k = 16 + (op - 0x105) % 2
	case 0x10d ..= 0x110:
		w = 4 if op < 0x10f else 8; k = 11 + (op - 0x10d) % 2
	case:
		w = 4 if op < 0xec else 8
		k = (op - 0xe0) % 12
		if k >= 3 { k += 3 }
	}
	for j in 0 ..< 16 / w {
		x, y, z := lane_get(a, j, w), lane_get(b, j, w), lane_get(c, j, w)
		base: u16 = 0x8b if w == 4 else 0x99
		cmp: u16 = 0x5b if w == 4 else 0x61
		v: u64
		if k < 0 {
			bit, _ := numeric(cmp + u16(k + 6), x, y)
			v = 0 - bit
		} else if k == 13 || k == 14 {
			cond, _ := numeric(cmp + u16(k - 11), y, x)
			v = y if cond != 0 else x
		} else if k >= 16 {
			product, _ := numeric(base + 9, x, y)
			v, _ = numeric(base + (7 if k == 16 else 8), z, product)
		} else { v, _ = numeric(base + u16(k), x, y) }
		lane_put(&out, j, w, v)
	}
	return
}

@(private)
vector_integer :: proc(op: int, a, b, c: Value) -> (out: Value) {
	w := 1
	if op <
	   0x41 { w = 1 << uint((op - 0x23) / 10) } else if op >= 0x60 && op <= 0xdf { w = 1 << uint((op - 0x60) / 32) }
	if op == 0x7c || op == 0x7d || op == 0x111 || op == 0x112 { w = 2 }
	if op == 0x7e || op == 0x7f || op == 0x113 { w = 4 }
	k := op & 31
	if k == 3 && op >= 0x60 && op <= 0xdf { out.bits = 1 }
	for j in 0 ..< 16 / w {
		x, y := lane_get(a, j, w), lane_get(b, j, w)
		sx, sy := lane_signed(x, w), lane_signed(y, w)
		v: u64
		switch op {
		case 0x23 ..= 0x40:
			cmp := (op - 0x23) % 10
			match := false
			if cmp <=
			   1 { match = compare(u16(cmp), x, y) } else if cmp & 1 == 0 { match = compare(u16(cmp / 2 + 1), sx, sy) } else { match = compare(u16(cmp / 2 + 1), x, y) }
			v = 0 - u64(match)
		case 0xd6 ..= 0xdb: v = 0 - u64(compare(u16(op - 0xd6), sx, sy))
		case 0x62: v = u64(bits.count_ones(u8(x)))
		case 0x65, 0x66, 0x85, 0x86:
			z := lane_get(a if j < 8 / w else b, j % (8 / w), w * 2)
			v = saturated(lane_signed(z, w * 2), w, op & 1 != 0)
		case 0x7c ..= 0x7f:
			l, h := lane_get(a, j * 2, w / 2), lane_get(a, j * 2 + 1, w / 2)
			v = l + h if op & 1 == 1 else u64(lane_signed(l, w / 2) + lane_signed(h, w / 2))
		case 0x82, 0x111: v = saturated((sx * sy + 16384) >> 15, 2, true)
		case 0x87 ..= 0x8a, 0xa7 ..= 0xaa, 0xc7 ..= 0xca, 0x9c ..= 0x9f, 0xbc ..= 0xbf, 0xdc ..= 0xdf:
			kind := k - 7 if k < 11 else k - 28
			pos := j + (kind & 1) * (16 / w)
			l, h := lane_get(a, pos, w / 2), lane_get(b, pos, w / 2)
			if kind < 2 {
				l = u64(lane_signed(l, w / 2))
				h = u64(lane_signed(h, w / 2))
			}
			v = l if k < 11 else l * h
		case 0xba, 0x112, 0x113:
			step := 2 if op == 0xba else 1
			if op == 0x113 { v = lane_get(c, j, 4) }
			for l in 0 ..< w / step {
				pos := j * w / step + l
				v += u64(
					lane_signed(lane_get(a, pos, step), step) * lane_signed(lane_get(b, pos, step), step),
				)
			}
		case:
			shift := b.bits & u64(w * 8 - 1)
			switch k {
			case 0: v = u64(abs(sx))
			case 1: v = 0 - x
			case 3:
				out.bits &= u64(x != 0); continue
			case 4:
				out.bits |= u64(sx < 0) << uint(j); continue
			case 11: v = x << shift
			case 12: v = u64(sx >> shift)
			case 13: v = x >> shift
			case 15: v = saturated(sx + sy, w, true)
			case 16: v = saturated(i64(x + y), w, false)
			case 17: v = x - y
			case 18: v = saturated(sx - sy, w, true)
			case 19: v = saturated(i64(x) - i64(y), w, false)
			case 21: v = x * y
			case 22: v = u64(min(sx, sy))
			case 23: v = min(x, y)
			case 24: v = u64(max(sx, sy))
			case 25: v = max(x, y)
			case 27: v = (x + y + 1) >> 1
			}
		}
		lane_put(&out, j, w, v)
	}
	return
}
