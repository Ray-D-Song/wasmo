package wasmo

import "core:mem"
import "core:sync"
import "core:time"

@(private)
Waiter :: struct {
	next:     ^Waiter,
	offset:   u64,
	cond:     sync.Cond,
	notified: bool,
}

@(private)
atomic_width :: proc(sub: int) -> int {
	if sub < 3 { return 3 if sub == 2 else 2 }
	widths := [7]int{2, 3, 0, 1, 0, 1, 2}
	return widths[(sub - 16) % 7]
}

@(private)
compile_atomic :: proc(m: ^Module, c: ^Compiler, r: ^Reader, base: int, addr: u8) -> Error {
	sub := idx(r)
	if sub == 3 {
		if octet(r) != 0 { return .Malformed }
		emit(c, 403, 0, 0, 0)
		return nil
	}
	if sub > 78 || sub > 3 && sub < 16 || len(m.memories) == 0 { return .Invalid }
	width := atomic_width(sub)
	if idx(r) != width { return .Invalid }
	off := leb(r, 64 if addr == 126 else 32)
	t: u8 = 127
	if sub < 3 {
		if sub != 0 { consume_one(c, 126) }
		consume_one(c, 126 if sub == 2 else 127)
	} else {
		lane := (sub - 16) % 7
		if lane == 1 || lane >= 4 { t = 126 }
		if sub >= 23 { consume_one(c, t) }
		if sub >= 72 { consume_one(c, t) }
	}
	consume_one(c, addr)
	emit(c, u16(400 + sub), base + len(c.stack), width, 0, off)
	if sub < 23 || sub >= 30 { push(c, t) }
	return nil
}

@(private)
notify_locked :: proc(m: ^Memory, offset: u64, n: u32) -> u32 {
	sent: u32
	for w := m.waiters; w != nil && sent < n; w = w.next {
		if w.offset != offset || w.notified { continue }
		w.notified = true
		sync.cond_signal(&w.cond)
		sent += 1
	}
	return sent
}

@(private)
wait_locked :: proc(m: ^Memory, offset: u64, ns: i64) -> u64 {
	if ns == 0 { return 2 }
	waiter := Waiter {
		offset = offset,
		next   = m.waiters,
	}
	m.waiters = &waiter
	start := time.tick_now()
	for !waiter.notified {
		if ns < 0 { sync.cond_wait(&waiter.cond, &m.mutex) } else {
			left := time.Duration(ns) - time.tick_since(start)
			if left <= 0 { break }
			sync.cond_wait_with_timeout(&waiter.cond, &m.mutex, left)
		}
	}
	link := &m.waiters
	for link^ != &waiter { link = &link^.next }
	link^ = waiter.next
	return 0 if waiter.notified else 2
}

// One lock orders overlapping operations of different widths and queue insertion.
@(private)
atomic_step :: proc(m: ^Memory, ins: Instruction, s: []Value) -> Trap {
	sub := int(ins.op) - 400
	if sub == 3 {
		if m != nil {
			sync.mutex_lock(&m.mutex)
			sync.mutex_unlock(&m.mutex)
		}
		return nil
	}
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	buf := memory_bytes(m)
	width := 1 << ins.b
	addr := s[0].bits
	if addr > u64(len(buf)) || !fits(ins.imm, u64(width), len(buf) - int(addr)) { return .Out_Of_Bounds }
	addr += ins.imm
	if addr % u64(width) != 0 { return .Unaligned }
	old: u64
	mem.copy(&old, &buf[addr], width)
	mask := (u64(1) << uint(8 * width)) - 1
	rhs := s[1].bits & mask
	if sub == 0 {
		s[0] = value_i32(i32(notify_locked(m, addr, u32(rhs))))
		return nil
	}
	if sub == 1 || sub == 2 {
		if !m.shared { return .Host_Error }
		if old != rhs { s[0] = value_i32(1) } else {s[0] = {
				bits = wait_locked(m, addr, i64(s[2].bits)),
			}}
		return nil
	}
	if sub >= 23 {
		v := rhs
		switch (sub - 16) / 7 {
		case 2: v = old + rhs
		case 3: v = old - rhs
		case 4: v = old & rhs
		case 5: v = old | rhs
		case 6: v = old ~ rhs
		case 8: v = s[2].bits if old == rhs else old
		}
		mem.copy(&buf[addr], &v, width)
	}
	s[0] = {
		bits = old,
	}
	return nil
}
