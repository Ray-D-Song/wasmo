package wasmo

import "core:mem"
import vm "core:mem/virtual"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

Error :: enum {
	Ok,
	Malformed,
	Invalid,
	Unsupported,
	Resource_Limit,
	Unlinked,
	Initialization,
}
Trap :: enum {
	Ok,
	Unreachable,
	Out_Of_Bounds,
	Divide_By_Zero,
	Overflow,
	Bad_Conversion,
	Null_Reference,
	Bad_Signature,
	ExportNotFound,
	Stack_Overflow,
	Host_Error,
	Exit,
	Exception,
	Unaligned,
	Bad_Cast,
}
Config :: struct {
	memory_limit:                                          u64,
	eager, smart, no_validate, legacy_exceptions, profile: bool,
}
Value :: struct {
	bits, high: u64,
}
value_i32 :: proc(x: i32) -> Value { return {bits = u64(u32(x))} }
value_i64 :: proc(x: i64) -> Value { return {bits = u64(x)} }
value_f32 :: proc(x: f32) -> Value { return {bits = u64(transmute(u32)x)} }
value_f64 :: proc(x: f64) -> Value { return {bits = transmute(u64)x} }

Signature :: struct {
	params, results: []u8,
	kind:            u8,
	parent:          int,
	extensible:      bool,
	no_default:      bool,
	max_ref:         int,
}
Import :: struct {
	namespace, name: string,
}
Function :: struct {
	signature:     int,
	host:          Import,
	body:          []byte,
	code:          []Instruction,
	locals, slots: int,
	ready:         bool,
	lock:          sync.Mutex,
	handlers:      []Handler,
}
Export :: struct {
	kind:  u8,
	index: int,
}
Limits :: struct {
	min, max:     u64,
	wide, shared: bool,
	elem_type:    u8,
	host:         Import,
}
Global :: struct {
	typ:     u8,
	mutable: bool,
	expr:    []byte,
	host:    Import,
}
Segment :: struct {
	mode, index:  int,
	offset, data: []byte,
	items:        [][]byte,
}
Module :: struct {
	allocator:                               mem.Allocator,
	arena:                                   vm.Arena,
	config:                                  Config,
	bytes:                                   []byte,
	parse_time, validate_time, compile_time: time.Duration,
	types:                                   [dynamic]Signature,
	funcs:                                   [dynamic]Function,
	exports:                                 map[string]Export,
	names:                                   [dynamic]string,
	globals:                                 [dynamic]Global,
	memories, tables:                        [dynamic]Limits,
	tags:                                    [dynamic]int,
	data, elements:                          [dynamic]Segment,
	start, imported, data_count:             int,
}

@(private)
Reader :: struct {
	buf: []byte,
	pos: int,
	err: Error,
}

@(private)
take :: proc(r: ^Reader, n: int) -> []byte {
	if n < 0 || n > len(r.buf) - r.pos {
		r.err = .Malformed
		r.pos = len(r.buf)
		return nil
	}
	r.pos += n
	return r.buf[r.pos - n:r.pos]
}

@(private)
octet :: #force_inline proc(r: ^Reader) -> u8 {
	if r.pos >= len(r.buf) {
		r.err = .Malformed
		return 0
	}
	r.pos += 1
	return r.buf[r.pos - 1]
}

@(private)
leb :: proc(r: ^Reader, width: int, signed := false) -> u64 {
	v: u64
	for shift := 0; shift < width; shift += 7 {
		b := octet(r)
		v |= u64(b & 127) << uint(shift)
		if b < 128 {
			if shift + 7 > width {
				mask := u8(127) << uint(width - shift - int(signed)) & 127
				if b & mask != 0 && (!signed || b & mask != mask) { r.err = .Malformed }
			}
			if signed && b & 64 != 0 { v |= ~u64(0) << uint(shift + 7) }
			return v
		}
	}
	r.err = .Malformed
	return 0
}

@(private)
idx :: #force_inline proc(r: ^Reader) -> int { return int(leb(r, 32)) }

@(private)
count :: proc(r: ^Reader) -> int {
	n := idx(r)
	if n > len(r.buf) - r.pos {
		r.err = .Malformed
		return 0
	}
	return n
}

@(private)
name :: proc(r: ^Reader) -> string {
	s := string(take(r, idx(r)))
	if !utf8.valid_string(s) { r.err = .Malformed }
	return s
}

@(private)
val_type :: proc(r: ^Reader) -> u8 {
	t := octet(r)
	switch t {
	case 0x63, 0x64:
		h := i64(leb(r, 33, true))
		if h == -18 && t == 0x64 { return 0x62 }
		return 0x61 if h >= 0 else (0x70 if h == -16 else 0x6e)
	case 0x7b ..= 0x7f, 0x65 ..= 0x74: return t
	}
	r.err = .Malformed
	return 0
}

@(private)
types_read :: proc(r: ^Reader) -> []u8 {
	ts := make([]u8, count(r))
	for &t in ts { t = val_type(r) }
	return ts
}

@(private)
signature_read :: proc(r: ^Reader) -> Signature {
	s := Signature {
		kind   = octet(r),
		parent = -1,
	}
	if s.kind == 0x4f || s.kind == 0x50 {
		s.extensible = s.kind == 0x50
		n := count(r)
		if n > 1 {
			r.err = .Invalid
			return s
		}
		if n == 1 { s.parent = idx(r) }
		s.kind = octet(r)
	}
	switch s.kind {
	case 0x60:
		s.params = types_read(r)
		s.results = types_read(r)
	case 0x5f, 0x5e:
		n := count(r) if s.kind == 0x5f else 1
		s.params = make([]u8, n)
		s.results = make([]u8, n)
		for &t, i in s.params {
			t = octet(r)
			if t == 0x63 || t == 0x64 {
				if t == 0x64 { s.no_default = true }
				h := i64(leb(r, 33, true))
				if h >= 0 { s.max_ref = max(s.max_ref, int(h) + 1) }
				t = 0x61 if h >= 0 else 0x6e
			} else if !(t >= 0x7b && t <= 0x7f || t == 0x77 || t == 0x78 || t >= 0x65 && t <= 0x74) {
				r.err = .Malformed
			}
			s.results[i] = octet(r)
			if s.results[i] > 1 { r.err = .Malformed }
		}
	case: r.err = .Malformed
	}
	return s
}

@(private)
limits_read :: proc(m: ^Module, r: ^Reader, table: bool, imp: Import) -> Limits {
	elem: u8
	if table {
		if r.pos < len(r.buf) && (r.buf[r.pos] == 0x63 || r.buf[r.pos] == 0x64) {
			r.pos += 1
			h := int(i64(leb(r, 33, true)))
			if h >= len(m.types) { r.err = .Invalid; return {} }
			if h >= 0 { elem = 0x61 if m.types[h].kind == 0x60 else 0x6e } else { elem = u8(h) & 127 }
		} else { elem = val_type(r) }
		if elem > 0x74 { r.err = .Invalid }
	}
	flags := octet(r)
	wide := flags & 4 != 0
	width := 64 if wide else 32
	upper := u64(1) << 48 if wide else u64(65536)
	if table { upper = 0xffff_ffff }
	l := Limits {
		min       = leb(r, width),
		max       = upper,
		wide      = wide,
		shared    = flags & 2 != 0,
		elem_type = elem,
		host      = imp,
	}
	if flags & 1 != 0 { l.max = leb(r, width) }
	if flags > 7 || l.min > l.max || l.max > upper || l.shared && flags & 1 == 0 { r.err = .Invalid }
	return l
}

@(private)
expression :: proc(r: ^Reader) -> []byte {
	p := r.pos
	for r.err == nil {
		switch octet(r) {
		case 0x0b: return r.buf[p:r.pos]
		case 0x41: leb(r, 32, true)
		case 0x42: leb(r, 64, true)
		case 0x43: take(r, 4)
		case 0x44: take(r, 8)
		case 0x23, 0xd2: idx(r)
		case 0xd0: leb(r, 33, true)
		case 0x6a ..= 0x6c, 0x7c ..= 0x7e:
		case 0xfd:
			if idx(r) != 12 { r.err = .Invalid }; take(r, 16)
		case 0xfb: switch idx(r) {
				case 0, 1, 6, 7: idx(r)
				case 8:
					idx(r); idx(r)
				case 26, 27, 28:
				case: r.err = .Invalid
				}
		case: r.err = .Invalid
		}
	}
	return nil
}

@(private)
parse_section :: proc(m: ^Module, id: u8, r: ^Reader) -> Error {
	switch id {
	case 0:
		name(r); r.pos = len(r.buf); return r.err
	case 8:
		m.start = idx(r); return r.err
	case 12:
		m.data_count = idx(r); return r.err
	}
	n := count(r)
	if id == 10 && n != len(m.funcs) - m.imported { return .Malformed }
	for i in 0 ..< n {
		if r.err != nil { return r.err }
		imp: Import
		k := id
		if id == 2 {
			imp = {name(r), name(r)}
			kind := octet(r)
			if kind > 4 { return .Malformed }
			kinds := [5]u8{3, 4, 5, 6, 13}; k = kinds[kind]
		}
		switch k {
		case 1:
			group := 1
			if r.pos < len(r.buf) && r.buf[r.pos] == 0x4e {
				r.pos += 1
				group = count(r)
			}
			for _ in 0 ..< group { append(&m.types, signature_read(r)) }
		case 3:
			t := idx(r)
			if t >= len(m.types) || m.types[t].kind != 0x60 { return .Invalid }
			append(&m.funcs, Function{signature = t, host = imp})
			if id == 2 { m.imported += 1 }
		case 4: append(&m.tables, limits_read(m, r, true, imp))
		case 5: append(&m.memories, limits_read(m, r, false, imp))
		case 6:
			g := Global {
				typ  = val_type(r),
				host = imp,
			}
			mut := octet(r)
			if mut > 1 { return .Malformed }
			g.mutable = mut == 1
			if id != 2 { g.expr = expression(r) }
			append(&m.globals, g)
		case 7:
			key := name(r)
			e := Export{octet(r), idx(r)}
			sizes := [5]int{len(m.funcs), len(m.tables), len(m.memories), len(m.globals), len(m.tags)}
			if key in m.exports || e.kind >= 5 || e.index >= sizes[e.kind] { return .Invalid }
			m.exports[key] = e
			append(&m.names, key)
		case 9, 11:
			flags := idx(r)
			if flags > 7 || k == 11 && flags > 2 { return .Malformed }
			s := Segment {
				mode = flags & 3,
			}
			if s.mode == 2 {
				s.index = idx(r)
				s.mode = 0
			}
			if s.mode == 0 {
				if s.index >= (len(m.tables) if k == 9 else len(m.memories)) { return .Invalid }
				s.offset = expression(r)
			}
			if k == 11 {
				s.data = take(r, idx(r))
				append(&m.data, s)
			} else {
				if flags & 3 != 0 {
					if flags >= 4 { val_type(r) } else if octet(r) != 0 { return .Malformed }
				}
				s.items = make([][]byte, count(r))
				for &item in s.items {
					if flags >= 4 { item = expression(r) } else {
						p := r.pos
						if idx(r) >= len(m.funcs) { return .Invalid }
						item = r.buf[p:r.pos]
					}
				}
				if flags >= 4 { s.mode |= 4 }
				append(&m.elements, s)
			}
		case 10: m.funcs[m.imported + i].body = take(r, idx(r))
		case 13:
			if octet(r) != 0 { return .Malformed }
			t := idx(r)
			if t >= len(m.types) || len(m.types[t].results) != 0 { return .Invalid }
			append(&m.tags, t)
		case: return .Malformed
		}
	}
	return r.err
}

module_destroy :: proc(m: ^Module) {
	vm.arena_destroy(&m.arena)
	free(m, m.allocator)
}

module_compile :: proc(
	bytes: []byte,
	config := Config{},
	allocator := context.allocator,
) -> (
	module: ^Module,
	err: Error,
) {
	start := time.tick_now()
	m := new(Module, allocator)
	m.allocator = allocator
	if vm.arena_init_growing(&m.arena) != nil {
		free(m, allocator)
		return nil, .Resource_Limit
	}
	defer if err != nil { module_destroy(m) }
	context.allocator = vm.arena_allocator(&m.arena)
	m.bytes = make([]byte, len(bytes))
	copy(m.bytes, bytes)
	m.config, m.start, m.data_count = config, -1, -1
	r := Reader {
		buf = m.bytes,
	}
	if string(take(&r, 8)) != "\x00asm\x01\x00\x00\x00" { return nil, .Malformed }
	order := [14]int{0, 1, 2, 3, 4, 5, 7, 8, 9, 10, 12, 13, 11, 6}
	last := 0
	for r.pos < len(bytes) {
		id := octet(&r)
		if id >= len(order) || id != 0 && order[id] <= last { return nil, .Malformed }
		if id != 0 { last = order[id] }
		section := Reader {
			buf = take(&r, idx(&r)),
		}
		if r.err != nil { return nil, r.err }
		if e := parse_section(m, id, &section); e != nil { return nil, e }
		if section.pos != len(section.buf) { return nil, .Malformed }
	}
	m.parse_time = time.tick_since(start)
	start = time.tick_now()
	if m.data_count >= 0 && m.data_count != len(m.data) { return nil, .Malformed }
	if m.start >= 0 {
		if m.start >= len(m.funcs) { return nil, .Invalid }
		t := m.types[m.funcs[m.start].signature]
		if len(t.params) + len(t.results) != 0 { return nil, .Invalid }
	}
	for t, j in m.types {
		if t.max_ref > len(m.types) { return nil, .Invalid }
		if t.parent >= j ||
		   t.parent >= 0 &&
			   (!m.types[t.parent].extensible || m.types[t.parent].kind != t.kind) { return nil, .Invalid }
	}
	if !config.no_validate { if e := validate_constants(m); e != nil { return nil, e } }
	scratch: vm.Arena
	if vm.arena_init_growing(&scratch) != nil { return nil, .Resource_Limit }
	defer vm.arena_destroy(&scratch)
	eager := len(bytes) < 3 << 20 if config.smart else config.eager
	for &f in m.funcs[m.imported:] {
		vm.arena_free_all(&scratch)
		if len(f.body) == 0 { return nil, .Malformed }
		if config.no_validate && !eager { continue }
		if e := compile_function(m, &f, &scratch, eager); e != nil { return nil, e }
	}
	if eager { m.compile_time = time.tick_since(start) } else { m.validate_time = time.tick_since(start) }
	return m, nil
}

// Binary value type codes for host signatures.
I32 :: u8(0x7f)
I64 :: u8(0x7e)
F32 :: u8(0x7d)
F64 :: u8(0x7c)
V128 :: u8(0x7b)
FUNCREF :: u8(0x70)
EXTERNREF :: u8(0x6f)
