package main

import "../../wasi"
import w "../../wasmo"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

usage :: "wasmo file.wasm [function [i32...]] [--func name] [--reactor] [--args string | -- args...] [--mem-limit MiB] [--mem-stats] [--mem-trace] [--legacy-exceptions] [--eager-compile | --smart-compile] [--no-validate]"

split_args :: proc(s: string, out: ^[dynamic]string) -> bool {
	buf: [dynamic]byte
	quote: byte
	escape, started := false, false
	for j in 0 ..< len(s) {
		ch := s[j]
		if escape {
			append(&buf, ch)
			escape = false
		} else if ch == '\\' && quote != '\'' { escape = true } else if quote != 0 {
			if ch == quote { quote = 0 } else { append(&buf, ch) }
		} else if ch == '\'' || ch == '"' { quote = ch } else if ch == ' ' || ch == '\t' || ch == '\n' {
			if started {
				append(out, string(buf[:]))
				buf = nil
				started = false
			}
			continue
		} else { append(&buf, ch) }
		started = true
	}
	if started { append(out, string(buf[:])) }
	return quote == 0 && !escape
}

run :: proc() -> int {
	backing := context.allocator
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil { return 1 }
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	config: w.Config
	path, func: string
	reactor, stats, trace: bool
	params: [dynamic]w.Value
	args: [dynamic]string
	append(&args, "")
	for j := 1; j < len(os.args); j += 1 {
		arg := os.args[j]
		switch arg {
		case "--help", "-h":
			fmt.println(usage); return 0
		case "--mem-stats": stats = true
		case "--mem-trace": trace = true
		case "--no-validate": config.no_validate = true
		case "--legacy-exceptions": config.legacy_exceptions = true
		case "--eager-compile": config.eager = true
		case "--smart-compile": config.smart = true
		case "--reactor": reactor = true
		case "--":
			append(&args, ..os.args[j + 1:]); break
		case "--func", "--args", "--mem-limit":
			j += 1
			if j >= len(os.args) {
				fmt.eprintln(usage)
				return 2
			}
			val := os.args[j]
			if arg == "--func" { func = val } else if arg == "--args" {
				if !split_args(val, &args) {
					fmt.eprintln("Invalid quoting")
					return 2
				}
			} else {
				limit, ok := strconv.parse_uint(val, 10)
				if !ok || limit > max(uint) >> 20 {
					fmt.eprintln("Invalid memory limit")
					return 2
				}
				config.memory_limit = max(u64(1), u64(limit) << 20)
			}
		case:
			if strings.has_prefix(arg, "--") {
				fmt.eprintln("Unknown option", arg)
				return 2
			}
			if path == "" { path = arg } else if func == "" { func = arg } else {
				v, ok := strconv.parse_i64(arg, 10)
				if !ok || v < i64(min(i32)) || v > i64(max(u32)) {
					fmt.eprintln("Invalid i32", arg)
					return 2
				}
				append(&params, w.value_i32(i32(v)))
			}
		}
		if arg == "--" { break }
	}
	if path == "" {
		fmt.eprintln(usage)
		return 2
	}
	args[0] = path
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln(path, err)
		return 1
	}
	start := time.tick_now()
	config.profile = trace
	m, e := w.module_compile(data, config)
	if e != nil {
		fmt.eprintln("Compile", e)
		return 1
	}
	defer w.module_destroy(m)
	if trace { fmt.eprintln("Parse", m.parse_time, "validation", m.validate_time, "eager compilation including validation", m.compile_time) }
	start = time.tick_now()
	if func == "" && "_start" in m.exports { func = "_start" }
	if func == "" {
		fmt.println("Exported functions:")
		for key in m.names { if m.exports[key].kind == 0 { fmt.println(" ", key) } }
		return 0
	}
	exp, ok := m.exports[func]
	if !ok || exp.kind != 0 {
		fmt.eprintln("ExportNotFound", func)
		return 1
	}
	store := w.store_init(backing)
	defer w.store_destroy(&store)
	linker: w.Linker
	defer w.linker_destroy(&linker)
	host := wasi.Host {
		args = args[:],
	}
	defer wasi.destroy(&host)
	wasi.link(&host, m, &linker)
	i, init_err := w.instance_init(&store, m, &linker)
	if init_err != nil {
		fmt.eprintln("Instantiate", init_err)
		return 1
	}
	defer w.instance_destroy(i)
	if trace { fmt.eprintln("Instantiated", time.tick_since(start)) }
	if reactor && "_initialize" in m.exports && func != "_initialize" {
		if trap := w.call(i, "_initialize", nil, nil); trap != nil {
			fmt.eprintln(trap)
			return 1
		}
	}
	sig := m.types[m.funcs[exp.index].signature]
	results := make([]w.Value, len(sig.results))
	start = time.tick_now()
	trap := w.call_index(i, exp.index, params[:], results)
	if stats || trace {
		u := w.memory_usage(i)
		fmt.eprintf(
			"Memory usage:\n  Linear memory: %.2f MB\n  Shared: %.2f MB\n  GC: %.2f MB\n  Total: %.2f MB\n",
			f64(u.linear) / (1 << 20),
			f64(u.shared) / (1 << 20),
			f64(u.gc) / (1 << 20),
			f64(u.total) / (1 << 20),
		)
		if trace {
			fmt.eprintln(
				"Call",
				time.tick_since(start),
				"lazy compilation",
				i.compilation_time,
				"instructions",
				i.instructions,
			)
			print_peak_rss()
		}
	}
	if trap == .Exit { return i.exit_code }
	if trap != nil {
		fmt.eprintln("Trap", trap)
		return 1
	}
	for v, j in results {
		switch sig.results[j] {
		case 127: fmt.println(i32(v.bits))
		case 126: fmt.println(i64(v.bits))
		case 125: fmt.println(transmute(f32)u32(v.bits))
		case 124: fmt.println(transmute(f64)v.bits)
		case: fmt.println(v)
		}
	}
	return 0
}

main :: proc() { os.exit(run()) }
