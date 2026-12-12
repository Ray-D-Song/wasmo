package wasmo

@(private)
validate_expression :: proc(m: ^Module, expr: []byte, want: u8, before: int) -> Error {
	r := Reader {
		buf = expr,
	}
	stack: [256]u8
	n := 0
	for r.pos < len(expr) && r.err == nil {
		op := octet(&r)
		t: u8
		if op == 11 {
			if n == 1 && (stack[0] == want || stack[0] <= 0x74 && want <= 0x74) { return nil }
			return .Invalid
		}
		if n == len(stack) { return .Resource_Limit }
		switch op {
		case 0x41:
			leb(&r, 32, true); t = 127
		case 0x42:
			leb(&r, 64, true); t = 126
		case 0x43:
			take(&r, 4); t = 125
		case 0x44:
			take(&r, 8); t = 124
		case 0xfd:
			idx(&r); take(&r, 16); t = 123
		case 0xd0:
			leb(&r, 33, true); t = 112
		case 0xd2:
			if idx(&r) >= len(m.funcs) { return .Invalid }
			t = 112
		case 0x23:
			j := idx(&r)
			if j >= before || m.globals[j].mutable { return .Invalid }
			t = m.globals[j].typ
		case 0x6a ..= 0x6c, 0x7c ..= 0x7e:
			t = 127 if op < 0x7c else 126
			if n < 2 || stack[n - 1] != t || stack[n - 2] != t { return .Invalid }
			n -= 2
		case 0xfb:
			sub := idx(&r)
			count := 1
			if sub < 26 {
				ty := idx(&r)
				if ty >= len(m.types) { return .Invalid }
				switch sub {
				case 0: count = len(m.types[ty].params)
				case 1: count = 0
				case 6: count = 2
				case 7: count = 1
				case 8: count = idx(&r)
				case: return .Invalid
				}
			}
			if n < count || sub == 28 && stack[n - 1] != 127 { return .Invalid }
			n -= count
			t = 110
		case: return .Invalid
		}
		stack[n] = t
		n += 1
	}
	return .Malformed
}

@(private)
validate_constants :: proc(m: ^Module) -> Error {
	for g, j in m.globals {
		if g.expr != nil {
			if e := validate_expression(m, g.expr, g.typ, j); e != nil { return e }
		}
	}
	for s in m.data {
		if s.mode != 0 { continue }
		t: u8 = 126 if m.memories[s.index].wide else 127
		if e := validate_expression(m, s.offset, t, len(m.globals)); e != nil { return e }
	}
	for s in m.elements {
		if s.mode & 3 == 0 {
			if e := validate_expression(m, s.offset, 127, len(m.globals)); e != nil { return e }
		}
		if s.mode & 4 != 0 {
			for expr in s.items {
				if e := validate_expression(m, expr, 112, len(m.globals)); e != nil { return e }
			}
		}
	}
	return nil
}

@(private)
is_assignable :: proc(actual, want: u8) -> bool {
	if actual == want || actual == 0 || want == 0 { return true }
	if actual > 0x74 || want > 0x74 { return false }
	if actual == 0x61 { return want != EXTERNREF }
	if want == 0x61 { return false }
	if want == 0x6e { return actual != FUNCREF && actual != EXTERNREF }
	return false
}
