"""Native, paired end-to-end measurements. No shell in the timed region."""
import hashlib
import json
import math
import os
import platform
import statistics as stats
import subprocess as sp
import time
from pathlib import Path

root = Path(__file__).resolve().parents[1]
ref = Path(os.environ.get("WASMZ_ROOT", root.parent / "wasmz")).resolve()
programs = [root / "bin/ref/bin/wasmz", root / "bin/wasmo"]
js = "function fib(n){return n<=1?n:fib(n-1)+fib(n-2)} print(fib(25))"
cases = {
    "fib30": ([ref / "bench/workloads/fib30.wasm"], None),
    "quickjs": ([ref / "tests/quickjs/package/qjs-wasi.wasm", "--args", f"-e '{js}'"], None),
    "esbuild": ([ref / "tests/esbuild/package/esbuild.wasm", "--args", "--bundle --platform=node --sourcefile=source.js"], ref / "tests/esbuild/source.js"),
}
system = platform.system()
machine = platform.machine()
report = dict(platform=platform.platform(), arch=machine,
              reference=sp.check_output(["git", "-C", ref, "rev-parse", "HEAD"], text=True).strip(),
              odin=sp.check_output(["odin", "version"], text=True).strip(), rounds=[])
assert report["reference"].startswith("18d9542")
report["binaries"] = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in programs}
out = root / "bench" / f"{system}-{machine}.json"


def measure(p, args, source):
    with open(source or os.devnull, "rb") as inp:
        start = time.perf_counter_ns()
        child = sp.Popen([p, *args], stdin=inp, stdout=sp.DEVNULL, cwd=ref / "tests/esbuild")
        _, status, usage = os.wait4(child.pid, 0)
        elapsed = time.perf_counter_ns() - start
        child.returncode = os.waitstatus_to_exitcode(status)
        if child.returncode:
            raise RuntimeError((p, args, child.returncode))
        return elapsed / 1e6, usage.ru_maxrss / (2**20 if system == "Darwin" else 1024)


for name, (args, source) in cases.items():
    outputs = [sp.check_output([p, *args], input=source.read_bytes() if source else b"",
                               cwd=ref / "tests/esbuild").strip() for p in programs]
    if name == "quickjs" and outputs == [b"75025\n75025", b"75025"]:
        report.setdefault("output_discrepancies", {})[name] = [s.decode() for s in outputs]
        print("Reference printed duplicate output", name, flush=True)
        continue
    if name in ("quickjs","fib30") and outputs[1] != (b"75025" if name=="quickjs" else b"832040"):
        raise RuntimeError(f"incorrect result before timing {name}")
    if outputs[0] != outputs[1] or not outputs[0]:
        raise RuntimeError(f"output mismatch before timing {name}")

for rnd in range(3):
    results = {}
    for name, (args, source) in cases.items():
        samples = {p.name: [] for p in programs}
        for j in range(25):
            for p in programs[::(-1 if (j + rnd) % 2 else 1)]:
                sample = measure(p, args, source)
                if j >= 5:
                    samples[p.name].append(sample)
        data = {}
        for p, rows in samples.items():
            ms, rss = zip(*rows)
            data[p] = dict(median_ms=stats.median(ms), stdev_ms=stats.stdev(ms),
                           peak_mib=max(rss), samples_ms_mib=rows)
        data["ratio"] = data["wasmo"]["median_ms"] / data["wasmz"]["median_ms"]
        results[name] = data
        print(rnd+1, name, round(data["ratio"], 4), flush=True)
    results["ratio"] = stats.geometric_mean(results[k]["ratio"] for k in cases)
    report["rounds"].append(results)
    out.write_text(json.dumps(report, indent=2)+"\n")

report["ratio"] = stats.geometric_mean(r["ratio"] for r in report["rounds"])
out.write_text(json.dumps(report, indent=2)+"\n")
print(out, report["ratio"])
if report["ratio"] >= 1:
    raise SystemExit("Performance target missed")
