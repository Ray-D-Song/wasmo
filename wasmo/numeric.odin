package wasmo

import "core:math"
import "core:math/bits"

@(private)
integer :: proc(op: u16, x, y: $U, $S: typeid) -> (U, Trap) {
	n := y & (size_of(U) * 8 - 1)
	switch op {
	case 0: return U(bits.leading_zeros(x)), nil
	case 1: return U(bits.trailing_zeros(x)), nil
	case 2: return U(bits.count_ones(x)), nil
	case 3: return x + y, nil
	case 4: return x - y, nil
	case 5: return x * y, nil
	case 6 ..= 9:
		if y == 0 { return 0, .Divide_By_Zero }
		if S(y) == -1 && S(x) == min(S) {
			if op == 6 { return 0, .Overflow }
			if op == 8 { return 0, nil }
		}
		switch op {
		case 6: return U(S(x) / S(y)), nil
		case 7: return x / y, nil
		case 8: return U(S(x) % S(y)), nil
		case 9: return x % y, nil
		}
	case 10: return x & y, nil
	case 11: return x | y, nil
	case 12: return x ~ y, nil
	case 13: return x << n, nil
	case 14: return U(S(x) >> n), nil
	case 15: return x >> n, nil
	case 16: return x << n | x >> (size_of(U) * 8 - n), nil
	case 17: return x >> n | x << (size_of(U) * 8 - n), nil
	}
	return 0, .Unreachable
}

@(private)
compare :: proc(op: u16, a, b: $T) -> bool {
	switch op {
	case 0: return a == b
	case 1: return a != b
	case 2: return a < b
	case 3: return a > b
	case 4: return a <= b
	case 5: return a >= b
	}
	return false
}

@(private)
floating :: proc(op: u16, a, b: $T) -> T {
	if op >= 2 && op <= 6 && a != a { return a + a }
	switch op {
	case 0: return abs(a)
	case 1: return -a
	case 2: return math.ceil(a)
	case 3: return math.floor(a)
	case 4: return math.trunc(a)
	case 5:
		if abs(a) >= T(1 << 53) || a != a { return a }
		t := math.trunc(a)
		if abs(a - t) == 0.5 && i64(t) & 1 == 0 { return t }
		return math.round(a)
	case 6: return math.sqrt(a)
	case 7: return a + b
	case 8: return a - b
	case 9: return a * b
	case 10: return a / b
	case 11, 12:
		if a != a || b != b { return a + b }
		if a == b && a == 0 {
			if op == 11 { return a if math.copy_sign(T(1), a) < 0 else b }
			return a if math.copy_sign(T(1), a) > 0 else b
		}
		return min(a, b) if op == 11 else max(a, b)
	case 13: return math.copy_sign(a, b)
	}
	return 0
}

@(private)
convert_integer :: proc(x: f64, $T: typeid, saturate: bool) -> (u64, Trap) {
	v := math.trunc(x)
	if v != v { return 0, nil if saturate else .Bad_Conversion }
	result: T
	if v < f64(min(T)) {
		if !saturate { return 0, .Overflow }
		result = min(T)
	} else if v >= f64(max(T)) + 1 {
		if !saturate { return 0, .Overflow }
		result = max(T)
	} else { result = T(v) }
	when size_of(T) == 4 { return u64(u32(result)), nil } else { return u64(result), nil }
}

@(private)
numeric :: proc(op: u16, x, y: u64) -> (u64, Trap) {
	a, b := u32(x), u32(y)
	fx, fy := transmute(f32)a, transmute(f32)b
	dx, dy := transmute(f64)x, transmute(f64)y
	switch op {
	case 0x45: return u64(a == 0), nil
	case 0x50: return u64(x == 0), nil
	case 0x46 ..= 0x4f, 0x51 ..= 0x5a:
		wide := op >= 0x51
		k := op - (0x51 if wide else 0x46)
		if k >= 2 && k & 1 == 0 {
			if wide { return u64(compare(k / 2 + 1, i64(x), i64(y))), nil }
			return u64(compare(k / 2 + 1, i32(a), i32(b))), nil
		}
		if k > 1 { k = k / 2 + 1 }
		return u64(compare(k, x, y) if wide else compare(k, a, b)), nil
	case 0x5b ..= 0x60: return u64(compare(op - 0x5b, fx, fy)), nil
	case 0x61 ..= 0x66: return u64(compare(op - 0x61, dx, dy)), nil
	case 0x67 ..= 0x78:
		v, e := integer(op - 0x67, a, b, i32)
		return u64(v), e
	case 0x79 ..= 0x8a: return integer(op - 0x79, x, y, i64)
	case 0x8b ..= 0x98: return value_f32(floating(op - 0x8b, fx, fy)).bits, nil
	case 0x99 ..= 0xa6: return value_f64(floating(op - 0x99, dx, dy)).bits, nil
	case 0xa7, 0xad, 0xbc, 0xbe: return u64(a), nil
	case 0xa8 ..= 0xab, 0xae ..= 0xb1, 256 ..= 263:
		k := op - 256 if op >= 256 else (op - 0xaa if op >= 0xae else op - 0xa8)
		v := f64(fx) if k & 2 == 0 else dx
		switch k {
		case 0: return convert_integer(v, i32, op >= 256)
		case 1: return convert_integer(v, u32, op >= 256)
		case 2: return convert_integer(v, i32, op >= 256)
		case 3: return convert_integer(v, u32, op >= 256)
		case 4, 6: return convert_integer(v, i64, op >= 256)
		case 5, 7: return convert_integer(v, u64, op >= 256)
		}
	case 0xac, 0xc4: return u64(i64(i32(a))), nil
	case 0xb2: return value_f32(f32(i32(a))).bits, nil
	case 0xb3: return value_f32(f32(a)).bits, nil
	case 0xb4: return value_f32(f32(i64(x))).bits, nil
	case 0xb5: return value_f32(f32(x)).bits, nil
	case 0xb6: return value_f32(f32(dx)).bits, nil
	case 0xb7: return value_f64(f64(i32(a))).bits, nil
	case 0xb8: return value_f64(f64(a)).bits, nil
	case 0xb9: return value_f64(f64(i64(x))).bits, nil
	case 0xba: return value_f64(f64(x)).bits, nil
	case 0xbb: return value_f64(f64(fx)).bits, nil
	case 0xbd, 0xbf: return x, nil
	case 0xc0: return u64(u32(i32(i8(a)))), nil
	case 0xc1: return u64(u32(i32(i16(a)))), nil
	case 0xc2: return u64(i64(i8(x))), nil
	case 0xc3: return u64(i64(i16(x))), nil
	}
	return 0, .Unreachable
}
