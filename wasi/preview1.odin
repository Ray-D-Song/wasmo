package wasi

import w "../wasmo"
import "core:crypto"
import "core:mem"
import "core:os"
import "core:time"

Host :: struct {
	args, env: []string,
	start:     time.Tick,
	files:     map[int]^os.File,
	directory: string,
}

@(private)
signature :: proc(name: string) -> string {
	switch name {
	case "args_get",
		 "args_sizes_get",
		 "environ_get",
		 "environ_sizes_get",
		 "clock_res_get",
		 "random_get",
		 "fd_fdstat_get",
		 "fd_filestat_get",
		 "fd_prestat_get",
		 "fd_fdstat_set_flags",
		 "sock_shutdown":
		return "ii"
	case "clock_time_get": return "ili"
	case "fd_close", "fd_sync", "fd_datasync", "proc_exit", "proc_raise": return "i"
	case "fd_write", "fd_read", "poll_oneoff", "sock_accept":
		return "iiii" if name != "sock_accept" else "iii"
	case "fd_seek": return "ilii"
	case "fd_readdir", "fd_pread", "fd_pwrite": return "iiili"
	case "fd_prestat_dir_name", "path_create_directory", "path_remove_directory", "path_unlink_file":
		return "iii"
	case "path_filestat_get", "sock_send": return "iiiii"
	case "path_open": return "iiiiillii"
	case "path_rename", "path_readlink", "sock_recv": return "iiiiii"
	case "path_symlink": return "iiiii"
	case "path_link": return "iiiiiii"
	case "path_filestat_set_times": return "iiiilli"
	case "fd_filestat_set_times", "fd_advise": return "illi"
	case "fd_allocate", "fd_fdstat_set_rights": return "ill"
	case "fd_filestat_set_size": return "il"
	case "fd_tell", "fd_renumber": return "ii"
	case "sched_yield": return ""
	}
	return "?"
}

link :: proc(h: ^Host, m: ^w.Module, l: ^w.Linker) {
	h.start = time.tick_now()
	for f in m.funcs[:m.imported] {
		key := f.host
		if key.namespace != "wasi_snapshot_preview1" && key.namespace != "wasi_unstable" { continue }
		sig := m.types[f.signature]
		spec := signature(key.name)
		if spec == "?" || len(spec) != len(sig.params) { continue }
		if key.name == "proc_exit" {
			if len(sig.results) != 0 { continue }
		} else if len(sig.results) != 1 || sig.results[0] != 127 { continue }
		ok := true
		for t, j in sig.params { if t != (126 if spec[j] == 'l' else 127) { ok = false } }
		if ok {l.functions[key] = {
				callback = dispatch,
				data     = h,
				params   = sig.params,
				results  = sig.results,
			}}
	}
}

destroy :: proc(h: ^Host) {
	for _, f in h.files { os.close(f) }
	delete(h.files)
}

@(private)
valid :: #force_inline proc(buf: []byte, at, n: int) -> bool {
	return at >= 0 && n >= 0 && at <= len(buf) && n <= len(buf) - at
}

@(private)
put :: proc(buf: []byte, p: int, x: u64, n := 4) -> bool {
	if !valid(buf, p, n) { return false }
	v := x
	mem.copy(&buf[p], &v, n)
	return true
}

@(private)
get :: proc(buf: []byte, p: int, n := 4) -> int {
	v: u64
	if valid(buf, p, n) { mem.copy(&v, &buf[p], n) }
	return int(v)
}

@(private)
dispatch :: proc(ctx: w.Host_Context, args, results: []w.Value) -> w.Trap {
	if ctx.name == "proc_exit" {
		ctx.instance.exit_code = int(u32(args[0].bits))
		return .Exit
	}
	a: [9]int
	for v, j in args { a[j] = int(u32(v.bits)) }
	h := (^Host)(ctx.data)
	results[0] = w.value_i32(syscall(h, ctx.name, w.memory_bytes(ctx.instance.memory), a, args))
	return nil
}

@(private)
syscall :: proc(h: ^Host, name: string, buf: []byte, a: [9]int, args: []w.Value) -> i32 {
	p, q, n := a[0], a[1], a[2]
	f := h.files[p]
	switch p {
	case 0: f = os.stdin
	case 1: f = os.stdout
	case 2: f = os.stderr
	}
	switch name {
	case "args_get", "environ_get", "args_sizes_get", "environ_sizes_get":
		list := h.args if name[0] == 'a' else h.env
		size := 0
		for s in list { size += len(s) + 1 }
		if name == "args_sizes_get" || name == "environ_sizes_get" {
			if !put(buf, p, u64(len(list))) || !put(buf, q, u64(size)) { return 21 }
		} else {
			if !valid(buf, p, len(list) * 4) || !valid(buf, q, size) { return 21 }
			off := q
			for s, j in list {
				put(buf, p + j * 4, u64(off))
				copy(buf[off:], transmute([]byte)s)
				off += len(s)
				buf[off] = 0
				off += 1
			}
		}
	case "clock_res_get": if !put(buf, q, 1, 8) { return 21 }
	case "clock_time_get":
		v := time.to_unix_nanoseconds(time.now()) if p == 0 else i64(time.tick_since(h.start))
		if !put(buf, n, u64(v), 8) { return 21 }
	case "random_get":
		if !valid(buf, p, q) { return 21 }
		crypto.rand_bytes(buf[p:p + q])
	case "fd_prestat_get", "fd_prestat_dir_name":
		if p != 3 || h.directory == "" { return 8 }
		if name == "fd_prestat_get" {
			if !put(buf, q, 1 << 32, 8) { return 21 }
		} else if n < 1 || !put(buf, q, '.', 1) { return 21 }
	case "fd_fdstat_get", "fd_filestat_get":
		dir := p == 3 && h.directory != ""
		if f == nil && !dir { return 8 }
		size := 24 if name == "fd_fdstat_get" else 64
		if !valid(buf, q, size) { return 21 }
		mem.zero_slice(buf[q:q + size])
		kind: byte = 3 if dir else (2 if p < 3 else 4)
		if size == 24 {
			buf[q] = kind
			put(buf, q + 8, 0x1fff_ffff, 8)
			put(buf, q + 16, 0x1fff_ffff, 8)
		} else {
			buf[q + 16] = kind
			put(buf, q + 24, 1, 8)
			if p > 3 {
				if length, err := os.file_size(f); err == nil { put(buf, q + 32, u64(length), 8) }
			}
		}
	case "path_open",
		 "path_filestat_get",
		 "path_unlink_file",
		 "path_remove_directory",
		 "path_create_directory",
		 "path_rename",
		 "path_link":
		return path_call(h, name, buf, a, args)
	case "fd_readdir": return readdir(h, f, buf, a, args[3].bits)
	case "fd_filestat_set_size":
		if f == nil { return 8 }
		if os.truncate(f, i64(args[1].bits)) != nil { return 29 }
	case "fd_read", "fd_write", "fd_pread", "fd_pwrite":
		positioned := name == "fd_pread" || name == "fd_pwrite"
		out := a[4] if positioned else a[3]
		if f == nil { return 8 }
		if !valid(buf, q, n * 8) || !valid(buf, out, 4) { return 21 }
		total := 0
		for j in 0 ..< n {
			off := get(buf, q + j * 8)
			size := get(buf, q + j * 8 + 4)
			if !valid(buf, off, size) { return 21 }
			if size == 0 { continue }
			chunk := buf[off:off + size]
			if positioned {
				off64 := i64(args[3].bits) + i64(total)
				if off64 < 0 { return 28 }
				if name == "fd_pwrite" {
					wrote, e := os.write_at(f, chunk, off64)
					if e != nil { return 29 }
					total += wrote
					if wrote < size { break }
				} else {
					got, _ := os.read_at(f, chunk, off64)
					total += max(0, got)
					if got < size { break }
				}
			} else if name == "fd_write" {
				wrote, e := os.write(f, chunk)
				if e != nil { return 29 }
				total += wrote
				if wrote < size { break }
			} else {
				got, _ := os.read(f, chunk)
				total += max(got, 0)
				if got < size { break }
			}
		}
		put(buf, out, u64(total))
	case "fd_close":
		if f == nil { return 8 }
		if p > 2 {
			os.close(f)
			delete_key(&h.files, p)
		}
	case "fd_fdstat_set_flags", "fd_sync", "fd_datasync":
		if f == nil { return 8 }
		if name != "fd_fdstat_set_flags" && p > 2 && os.sync(f) != nil { return 29 }
	case "fd_seek", "fd_tell":
		if f == nil { return 8 }
		if p < 3 { return 70 }
		if name == "fd_seek" {
			if n > 2 { return 28 }
			off, e := os.seek(f, i64(args[1].bits), auto_cast n)
			if e != nil { return 28 }
			if !put(buf, a[3], u64(off), 8) { return 21 }
		} else {
			off, e := os.seek(f, 0, .Current)
			if e != nil { return 28 }
			if !put(buf, q, u64(off), 8) { return 21 }
		}
	case "poll_oneoff":
		if n == 0 { return 28 }
		if !valid(buf, p, n * 48) || !valid(buf, q, n * 32) || !valid(buf, a[3], 4) { return 21 }
		chosen, delay := 0, max(int)
		for j in 0 ..< n {
			sub := p + j * 48
			if buf[sub + 8] != 0 {
				chosen, delay = sub, 0
				break
			}
			wait := get(buf, sub + 24, 8)
			if buf[sub + 40] & 1 != 0 {
				now :=
					time.to_unix_nanoseconds(time.now()) if get(buf, sub + 16) == 0 else i64(time.tick_since(h.start))
				wait = max(0, wait - int(now))
			}
			if wait <= delay { chosen, delay = sub, wait }
		}
		if delay > 0 { time.sleep(time.Duration(delay)) }
		tag, kind := get(buf, chosen, 8), buf[chosen + 8]
		mem.zero_slice(buf[q:q + 32])
		put(buf, q, u64(tag), 8)
		buf[q + 10] = kind
		put(buf, a[3], 1)
	case "sched_yield":
	case: return 52
	}
	return 0
}
