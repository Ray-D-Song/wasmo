package main

import "../../wasi"
import w "../../wasmo"
import "core:fmt"
import "core:mem"
import "core:os"

invoke :: proc(i: ^w.Instance, name: string, values: ..int) -> int {
	args: [4]w.Value
	for x, j in values { args[j] = w.value_i32(i32(x)) }
	result: [1]w.Value
	trap := w.call(i, name, args[:len(values)], result[:])
	if trap != nil {
		fmt.eprintln(name, trap)
		os.exit(1)
	}
	return int(result[0].bits)
}

check :: proc(ok: bool) {
	if !ok {
		fmt.eprintln("SQLite integration failed")
		os.exit(1)
	}
}

main :: proc() {
	buf, err := os.read_entire_file(os.args[1], context.allocator)
	check(err == nil)
	defer delete(buf)
	m, e := w.module_compile(buf)
	check(e == nil)
	defer w.module_destroy(m)
	store := w.store_init()
	defer w.store_destroy(&store)
	linker: w.Linker
	defer w.linker_destroy(&linker)
	host := wasi.Host {
		args = os.args[1:],
	}
	defer wasi.destroy(&host)
	wasi.link(&host, m, &linker)
	i, init_err := w.instance_init(&store, m, &linker)
	check(init_err == nil)
	defer w.instance_destroy(i)
	check(w.call(i, "_initialize", nil, nil) == nil)
	p := invoke(i, "alloc", 1024)
	check(p > 0)
	defer {
		args := [2]w.Value{w.value_i32(i32(p)), w.value_i32(1024)}
		check(w.call(i, "dealloc", args[:], nil) == nil)
	}
	copy(w.memory_bytes(i.memory)[p:], transmute([]byte)string(":memory:"))
	check(invoke(i, "db_open", p, 8, p + 16) == 0)
	db: u32
	mem.copy(&db, &w.memory_bytes(i.memory)[p + 16], 4)
	statements := [?]string {
		"CREATE TABLE t(id INTEGER PRIMARY KEY, n INTEGER)",
		"INSERT INTO t(n) VALUES(1),(2),(3)",
		"UPDATE t SET n=4 WHERE id=2",
		"DELETE FROM t WHERE id=1",
		"SELECT id,n FROM t ORDER BY id",
		"SELECT SUM(n) FROM t",
	}
	for sql, j in statements {
		copy(w.memory_bytes(i.memory)[p:], transmute([]byte)sql)
		check(invoke(i, "db_exec", int(db), p, len(sql)) == 0)
		if j == 1 { check(invoke(i, "db_changes", int(db)) == 3) }
		if j >= 4 {
			offset := invoke(i, "result_buf_ptr")
			size := invoke(i, "result_buf_len")
			check(
				string(w.memory_bytes(i.memory)[offset:offset + size]) ==
				("2\t4\n3\t3\n" if j == 4 else "7\n"),
			)
		}
	}
	check(invoke(i, "db_close", int(db)) == 0)
	fmt.println("SQLite CRUD and SUM passed")
}
