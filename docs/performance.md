# Native performance report

Measured on 2026-12-12 using an Apple M4, macOS ARM64, Odin dev-2026-12 nightly 709b1cf and Zig 0.17.1. The [raw measurements](../bench/Darwin-arm64.json) contain binary SHA-256 hashes, 20 timed process launches per workload and engine in each of three rounds, and per-launch peak RSS. The reference checkout was wasmz 0.1.8 at 18d9542.

## Results

The geometric mean of the nine paired median time ratios was **0.9910**. The three round ratios were 0.9879, 0.9952 and 0.9900. All were below 1. The difference was small against the observed variability. QuickJS also printed its answer twice in the reference run, so the comparison does not establish a speed advantage for identical behavior.

The time columns show the median of the three round medians, in milliseconds. Ratios are geometric means across rounds. Peak RSS is the maximum across 60 timed launches for each engine.

| Workload | Wasmo ms | wasmz ms | Time ratio | Wasmo peak MiB | wasmz peak MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| fib30 | 24.51 | 21.40 | 1.141 | 3.33 | 19.00 |
| QuickJS fib(25) | 156.88 | 131.66 | 1.186 | 7.89 | 7.44 |
| esbuild bundle | 646.15 | 899.56 | 0.719 | 104.95 | 109.78 |

Wasmo took about 14% longer on fib30 and 19% longer on QuickJS. QuickJS peak RSS increased by 0.45 MiB. The 28% reduction in esbuild elapsed time accounts for the overall result. The raw data includes the standard deviation in milliseconds for each round.

- Both engines returned 832040 for fib30. For the same QuickJS arguments Wasmo printed 75025 once and the reference printed it twice. The number of operations performed by the reference is uncertain. No timing correction was applied.
- Both engines produced the same 124,439 bytes from the esbuild source in the local reference tree. The 1,089-byte output.js file differed. The integration test warns by default, and STRICT_GOLDEN=1 makes the mismatch fatal.
- Linux x86-64 has **no native measurement**. The Linux object cross-compiled successfully. Disassembly of sampled dispatch handlers showed indirect tail branches on ARM64 and x86-64. This does not establish native Linux correctness or performance.

## Measurement procedure

Run `make bench` on each native host with the same reference checkout and workloads. The Make target builds Wasmo with `-o:speed` and wasmz with `-Doptimize=fast -Dprofiling=false`. Both use default validation. The Python driver alternates launch order, warms each engine five times per workload per round and collects child process usage through wait4. Each timed launch includes loading, validation, compilation, execution and shutdown. Input for esbuild is redirected from source.js. Timed stdout is discarded after the separate output checks.

Earlier [baseline](../bench/initial-Darwin-arm64.json) and [intermediate](../bench/intermediate-Darwin-arm64.json) samples are retained for reproducibility. They do not enter the final ratio.

## Phase measurements

A separate `make phases` run with reactor_add.wasm measured 32.58 µs parsing, 11.38 µs validation, 10.38 µs instantiation and 3.42 µs for the first fib(20) call including lazy compilation. A subsequent 100,000 calls on the same instance averaged 136 ns per call. A separate instrumented `--mem-trace` invocation reported 2.63 µs in lazy compilation. Instrumented calls use switch dispatch. The phase figures come from different runs and are not subtracted from the CLI timings.
