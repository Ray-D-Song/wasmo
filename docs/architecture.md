# Embedding and execution

## Ownership

See [the host example](../examples/main.odin) and [SQLite test](../tests/sqlite/main.odin) for executable examples. The package is imported by relative path, or through an Odin collection pointing at this checkout.

1. Call `module_compile(bytes, config, allocator)`. It copies bytes once. The module owns names, bodies, type records and published bytecode. The caller can release the input immediately.
2. Create a `Store` with `store_init(allocator, data)`. Its address must stay stable. It carries the user pointer and allocator. Virtual memory arenas, stacks and reserved linear memory have their own lifetimes.
3. Populate a zero-initialized `Linker`. A function binding maps `Import{namespace, name}` to a callback and parameter/result type slices. Keep the keys, signature storage, callbacks and user data alive. `link_instance` borrows another instance's exports. Keep the provider alive while any consumer can invoke it.
4. `instance_init(&store, module, &linker)` binds imports, initializes resources and segments, then runs the binary start section. The exported command function `_start` is a separate explicit call. For reactors, invoke `_initialize` once if exported.
5. Supply exact argument and result counts to `call` or `call_index`. Values are untagged pairs of u64. The signature determines interpretation. Constructors preserve numeric bit patterns. The embedder must supply correct types. Trap zero denotes success. `.Exit` carries a WASI status in `instance.exit_code`.
6. Destroy consumers before their providers and modules. Pair each successful initializer with `defer` immediately. A failed instance initialization may have changed imported resources.

The callback receives `Host_Context`, a borrowed argument slice and an output slice. Read the user pointer from `ctx.instance.store.user_data` and the binding-specific pointer from `ctx.data`. Use `guest_slice(ctx, offset, length)` to check access. Reacquire views after guest calls and growth. Pin returned GC references before subsequent calls and unpin when done. A single instance rejects concurrent or recursive entry. Separate instances can share a module and explicitly shared memory.

## Compilation

The decoder validates the section sequence, names, integer encodings and declared limits. Function verification and lowering use a typed operand stack plus a structured control stack. Each block retains a base height, parameter and result slices, branch fixups and the current unreachable state. The compiler assigns locals and operand-stack positions to frame-relative slots. Branches move result tuples with overlap-safe copies. Loop targets carry parameters.

The default load pass checks bodies using reusable scratch storage. The first invocation repeats lowering, links handlers, copies persistent code into the module arena and publishes the ready flag under a per-function lock. Eager compilation retains the first pass. The program counter is an instruction index. Integer immediates, folded constants, local read forwarding, destination forwarding and compare-branch pairs reduce dispatches. Fusion respects branch and exception targets.

## Interpreter

Each linked instruction holds a handler address, four u16 fields and one u64 immediate. Scalar Wasm instructions retain their numeric opcode. Extended groups use separate ranges for bulk operations, GC, atomics and SIMD. Flags 1024 and 2048 encode immediate operands and fused conditional branches. Ordinary functions run on the interpreter's frame stack. Tail calls reuse the caller's base.

Hot handlers share a `preserve/none` signature and chain with `#must_tail`. The cursor records active frame information across transitions. Cold operations return to the checked switch loop, which also handles compilation, stack growth, host calls, traps, GC and exception unwinding. Reacquire slot and memory pointers after operations that may invalidate them. Use `-define:THREADED=false` to exercise the switch path alone.

## Resources

Each instance has a scratch arena for compilation and an arena for long-lived execution metadata. Linear memory reserves a virtual range, commits whole 64 KiB pages and publishes the page count atomically. Wait queues are keyed by byte offset and protected by the memory mutex. The shared-memory path uses the switch loop.

The GC heap is non-moving. Explicit object handles include a tag and an index. Active slots, globals, tables, element segments, retained exceptions and pinned references supply roots. An iterative mark pass follows fields, then the sweep pass returns unused identifiers to a free list. See [limits](compatibility.md) for the current precision and lifetime constraints.
