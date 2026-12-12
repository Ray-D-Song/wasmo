# Compatibility record

The comparison target is wasmz 0.1.8 at 18d9542. This is a development interpreter. The table records implemented paths and the limits of testing. Passing these checks does not establish full proposal conformance.

| Area | Exercised paths | Remaining limits |
| --- | --- | --- |
| Decode and validation | Section framing, signatures, scalar/control stacks, globals, data, elements, malformed and invalid modules | Recursive reference types are compressed to categories. Full recursive-group equivalence, variance, definite local initialization and all invalid combinations remain incomplete. |
| Calls and control | Recursion, tail calls, multiple return values, direct and indirect calls, local alias and branch slot regressions | Slot indices are 16-bit. Frames and value storage have explicit limits. Cross-instance re-entry is rejected. |
| Numeric and SIMD | Integer and float operators, conversions, packed lanes, shuffle, shifts, arithmetic, rounding, extended operations | Some vector operations use scalar lanes. Relaxed SIMD has deterministic implementations but incomplete independent conformance coverage. |
| Memory and tables | Memory64 addresses including the 4 GiB boundary, grow, initialization, bulk copy/fill, shared imports | Reservation is capped at 1 TiB per memory. Multiple memory size/grow and segments are supported. General indexed load/store and mixed-width bulk operations remain incomplete. |
| GC and references | Kotlin/Wasm, arrays, structs, i31, function references, casts, parent chains, host pinning | Tag-based root scanning can retain extra objects. Exception payloads are kept for the instance lifetime. Handles belong to one instance. Cross-instance reference identity and complete stack maps remain incomplete. |
| Exception handling | Legacy catches, catch-all and rethrow, try tables, exception references and propagation | Nested delegates, imported tags and mixed proposal rules lack exhaustive validation. |
| Threads | Mutex-ordered RMW, overlapping widths, cross-thread wait/notify and page growth | Host creates workers. Concurrent table/global access, bulk operations and host views need external synchronization. No full Wasm memory-model certification. |
| WASI Preview 1 | Command arguments, explicit environment, standard streams, clocks, random, process exit, file and preopen operations | Polling is limited. Sockets, some path metadata, link operations and descriptor features return unsupported. Preopens assume a trusted directory tree. No isolation guarantee. |
| Embedding | Function bindings, shared resources, foreign calls, memory access, memory budget and traps | Values are untagged at the API boundary. Memory budget excludes host allocations, compiler arenas, stack, tables and overhead. |
| CLI | Command/reactor, memory reports, configurable compilation, hints and errors | Trace uses switch dispatch and reports process high-water RSS. Diagnostics do not reproduce every Zig backtrace or counter. |

## Reproduction

- `make test` runs native tests twice for the core and once for WASI. It includes a million-iteration loop, startup, growth failure, host GC roots, cross-instance calls, atomic notification and memory64 bounds checks.
- `make test-spec` converts the selected official WAST files pinned in [the runner](../tests/spec.py). It preserves invocation state within each module. Text-only malformed cases, unsupported action shapes, named-module scenarios and some symbolic values are outside the runner. Counts include module readiness and negative assertions.
- `make test-diff` compares 18 successful fixture calls and two failure categories and exit codes against the reference. It does not compare all guest memory snapshots.
- `make test-integration` checks QuickJS, esbuild, Kotlin, SQLite and limits. The esbuild output on this machine agrees byte-for-byte with wasmz. The reference checkout's golden file differs. Both observations are reported.
- The checked-in workflow performs native builds and tests on macOS ARM64 and Linux x86-64. Performance measurements are manually dispatched. A local cross-build is insufficient for a native Linux result.

## Local verification on 2026-12-12

The default selection of 57 WAST files reported 27,371 passing checks, zero failures and 335 unsupported harness cases. Five core tests passed under each dispatch configuration and two WASI tests passed. The 20 fixture comparisons and SQLite CRUD and SUM checks passed. These are macOS ARM64 results. No native Linux results are available.
