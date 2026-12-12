"""Run stateful numeric WAST assertions through the Odin embedding API."""
import json
import subprocess as sp
import sys
from pathlib import Path

base = Path("bin/spec")
repo = base / "repo"
rev = "5d0c1b450fa8c1adfe2224a045c84f04156b08b2"
base.mkdir(parents=True, exist_ok=True)
fresh = not repo.exists()
if fresh:
    sp.run(["git", "clone", "--filter=blob:none", "--no-checkout",
            "https://github.com/WebAssembly/testsuite.git", repo], check=True)
if fresh or sp.check_output(["git", "-C", repo, "rev-parse", "HEAD"], text=True).strip() != rev:
    sp.run(["git", "-C", repo, "checkout", "--detach", rev], check=True)

default = """i32 i64 f32 f64 f32_cmp f64_cmp conversions select local_get local_set
local_tee block loop br br_if br_table return call memory_size memory_grow memory_fill
memory_copy memory64 simd_i8x16_arith simd_i32x4_arith simd_bitwise simd_lane
simd_i32x4_cmp simd_i8x16_cmp simd_i8x16_sat_arith simd_i32x4_dot_i16x8
simd_i32x4_extmul_i16x8 simd_i32x4_extadd_pairwise_i16x8
simd_i32x4_trunc_sat_f32x4 simd_i32x4_trunc_sat_f64x2 simd_load simd_store
simd_f32x4_arith simd_f64x2_arith simd_bit_shift simd_boolean simd_conversions
simd_f32x4_rounding simd_i16x8_arith simd_i64x2_arith simd_i16x8_q15mulr_sat_s
f32_bitwise f64_bitwise float_exprs float_literals float_misc return_call call_indirect array struct ref_test ref_cast""".split()
failed = passed = skipped = 0


def bits(v):
    if v["type"] == "v128":
        width = int(v["lane_type"][1:])
        return sum((int(x) % (1 << width)) << (j*width) for j, x in enumerate(v["value"]))
    if v.get("value")=="null":
        return 0
    if v["type"]=="externref":
        return (1<<62) | int(v["value"])
    if v["type"] not in ("i8","i16","i32","i64","f32","f64"):
        raise ValueError(v)
    return int(v["value"]) % (1 << int(v["type"][1:]))


def matches(v, got):
    if v["type"] == "v128":
        lane = v["lane_type"]
        width = int(lane[1:])
        return all(matches({"type":lane, "value":x}, (got >> (width*j)) % (1<<width))
                   for j,x in enumerate(v["value"]))
    if v["type"] == "refnull":
        return got == 0
    if "value" not in v:
        return v["type"].endswith("ref") and got != 0
    if v["value"] in ("nan:canonical","nan:arithmetic"):
        canonical = 0x7fc00000 if v["type"] == "f32" else 0x7ff8000000000000
        mask = 0x7fffffff if v["type"] == "f32" else 0x7fffffffffffffff
        return (got & (mask if v["value"]=="nan:canonical" else canonical)) == canonical
    return bits(v) == got


def record(ok, label, got):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
        if failed <= 20:
            print(label, "got", got, flush=True)


def run(path, commands):
    global skipped
    actions = []
    lines = []
    for c in commands:
        a = c["action"]
        try:
            if not a["field"] or any(ch.isspace() for ch in a["field"]):
                raise ValueError
            values = [bits(v) for v in a.get("args", [])]
            for v in c.get("expected", []):
                if v["type"] != "v128" and "value" in v and v["value"] not in ("nan:canonical","nan:arithmetic"):
                    bits(v)
        except (ValueError, KeyError):
            skipped += 1
            continue
        lines.append(a["field"]+" "+" ".join(f"{v & ((1<<64)-1)} {v>>64}" for v in values))
        actions.append(c)
    calls = base / "actions.txt"
    calls.write_text("\n".join(lines)+"\n")
    rows = sp.check_output(["bin/spec-run", path, calls, *registry], text=True, timeout=40).splitlines()
    record(rows[0] == "Ready" and len(rows) == len(actions)+1, path, rows[:1])
    if rows[0] != "Ready":
        skipped += len(actions)
        return
    for c, row in zip(actions, rows[1:]):
        if c["type"] in ("assert_trap", "assert_exhaustion"):
            traps = {"null reference":"Null_Reference","null array reference":"Null_Reference",
                     "null structure reference":"Null_Reference", "out of bounds array access":"Out_Of_Bounds",
                     "cast failure":"Bad_Cast","integer divide by zero":"Divide_By_Zero", "integer overflow":"Overflow",
                     "invalid conversion to integer":"Bad_Conversion","unreachable":"Unreachable",
                     "out of bounds memory access":"Out_Of_Bounds", "call stack exhausted":"Stack_Overflow",
                     "out of bounds table access":"Out_Of_Bounds","indirect call type mismatch":"Bad_Signature",
                     "undefined element":"Out_Of_Bounds","uninitialized element":"Null_Reference"}
            ok = row == traps.get(c["text"])
        else:
            try:
                words = list(map(int,row.split()))
                actual = [a | b<<64 for a,b in zip(words[::2],words[1::2])]
                expected = c.get("expected", [])
                ok = c["type"] == "action" or len(expected)==len(actual) and all(
                    matches(v, x) for v,x in zip(expected,actual))
            except ValueError:
                ok = False
        record(ok, (path.name,c["line"],c.get("text",c.get("expected"))),row)


for stem in sys.argv[1:] or default:
    output = base / (stem+".json")
    if stem in ("select","memory64","memory_grow","call_indirect","array","struct","ref_test","ref_cast"):
        sp.run(["wasm-tools","json-from-wast","--wasm-dir",base,"-o",output,repo/(stem+".wast")],check=True)
    else:
        sp.run(["wast2json","--enable-all",repo/(stem+".wast"),"-o",output], check=True)
    path, commands, registry = None, [], []
    for c in json.loads(output.read_text())["commands"]:
        kind = c["type"]
        if kind == "module":
            if path:
                run(path, commands)
            path, commands = base / c["filename"], []
        elif kind == "register" and path:
            run(path,commands)
            registry.extend([c["as"],path])
            path,commands=None,[]
        elif kind in ("assert_return","assert_trap","assert_exhaustion","action") and path:
            commands.append(c)
        elif kind in ("assert_invalid","assert_malformed","assert_unlinkable","assert_uninstantiable"):
            if c.get("module_type")=="text":
                skipped += 1
                continue
            got = sp.check_output(["bin/spec-run",base/c["filename"]],text=True,timeout=10).strip()
            want = dict(assert_invalid="Invalid",assert_malformed="Malformed",
                        assert_unlinkable="Unlinked",assert_uninstantiable="Initialization")[kind]
            record(got==want,(stem,c["line"],kind),got)
        else:
            skipped += 1
    if path:
        run(path, commands)
print(f"{passed} passed, {failed} failed, {skipped} unsupported harness cases")
sys.exit(bool(failed))
