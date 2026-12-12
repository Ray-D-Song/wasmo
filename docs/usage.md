# CLI and testing

Tested with Odin dev-2026-12 nightly 709b1cf on macOS ARM64. The Linux x86-64 target has been cross-checked. Native Linux results are pending.

```sh
make release
bin/wasmo tests/fixtures/core.wasm
bin/wasmo tests/fixtures/core.wasm add 19 23
bin/wasmo tests/fixtures/core.wasm pair 7
make example
```

The add example prints 42. The pair example prints 7 and 8 on separate lines. With no function argument the CLI invokes an exported `_start` or lists exported functions. Positional function arguments are i32. Use [the embedding API](architecture.md) for other types.

| Option | Behavior |
| --- | --- |
| `--func name` | Select an export |
| `--reactor` | Invoke `_initialize` before the selected export if present |
| `--args "…"` or `-- …` | Pass WASI arguments, with the module path as argv[0] |
| `--mem-limit N` | Set a guest memory budget in MiB |
| `--mem-stats` | Print current guest memory totals to stderr |
| `--mem-trace` | Enable the instrumented switch loop and print timings, instruction count and process peak RSS |
| `--eager-compile` | Publish all function bytecode at load time |
| `--smart-compile` | Eager below 3 MiB and lazy otherwise |
| `--legacy-exceptions` | Select legacy exception handling |
| `--no-validate` | Omit up-front expression and lazy body validation. Function compilation still checks operands |

Default compilation validates all function bodies and publishes bytecode on first use. CLI execution exposes standard streams, clock and random services. Filesystem preopens and environment entries must be supplied by the embedder. Use trusted modules while validation and isolation coverage are incomplete. See [compatibility and limits](compatibility.md).

## Verification

```sh
make check build test
make test-spec
make test-diff test-integration
make phases
make bench
```

- `make test` runs local Odin tests with memory tracking, both dispatch paths and the WASI package. Fixtures are included in source and binary form.
- `make test-spec` needs Python 3, Git, WABT and wasm-tools. It checks out the pinned testsuite into `bin/spec/repo`. Select other test files with `make test-spec SUITES="i32 f64 simd_lane"`.
- Differential, application and benchmark targets use `WASMZ_ROOT` (default `../wasmz`) and Zig 0.17.1. The reference build uses separate output and cache directories under `bin/`. Integration additionally needs the SQLite and Kotlin fixtures built by the reference project.
- `STRICT_GOLDEN=1 make test-integration` requires the esbuild golden file to match. The default also compares Wasmo output directly against wasmz and warns on a stale golden.
- [Performance report](performance.md) explains the native measurement protocol and its limitations.

The normal build does not require Zig, a reference checkout, or a third-party runtime.
