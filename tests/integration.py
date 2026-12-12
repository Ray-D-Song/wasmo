import os
import sys
import subprocess as sp
from pathlib import Path

root = Path(__file__).resolve().parents[1]
ref = Path(os.environ.get("WASMZ_ROOT", root.parent/"wasmz")).resolve()
cli = root/"bin/wasmo"
reference = root/"bin/ref/bin/wasmz"
fixtures = ref/"src/wasmz/tests/fixtures"


def run(program, *args, input=b"", fail=False):
    p = sp.run([program, *args], input=input, capture_output=True, timeout=60)
    if (p.returncode != 0) != fail:
        raise AssertionError((args, p.returncode, p.stdout[:128], p.stderr[:512]))
    return p


cases = [
    ("reactor_add", "add 19 23", "42"),
    ("reactor_add", "--reactor --func is_initialized", "1"),
    ("reactor_add", "is_initialized", "0"),
    ("reactor_add", "fib 20", "6765"),
    ("local_alias", "alias_after_tee 7 41", "41"),
    ("return_call_indirect_overlap", "run", "222"),
    ("multi_value_block", "run", "42"),
    ("global_i31ref", "f", "42"),
    ("global_funcref", "is_null", "0"),
    ("br_on_cast_forward", "get_field", "42"),
    ("call_ref_via_cast", "call_via_cast", "42"),
    ("ref_test_struct_equiv", "test_a_on_b", "1"),
    ("ref_test_struct_final_mismatch", "f", "0"),
    ("eh_legacy_catch", "run", "42"),
    ("eh_legacy_catch_all", "run", "99"),
    ("eh_legacy_rethrow", "run", "42"),
    ("eh_new_catch", "run", "42"),
    ("eh_new_catch_ref", "run", "42"),
]
diff = "--diff" in sys.argv
for mod, args, expected in cases:
    path = fixtures/(mod+".wasm")
    actual = run(cli,path,*args.split()).stdout.strip()
    assert actual == expected.encode(), (mod,args,actual)
    if diff:
        result = run(reference,path,*args.split())
        assert result.stdout.strip()==actual, (mod,args,result.stdout,actual)

for mod, func, kind in [("reactor_add","missing",b"ExportNotFound"),
                        ("eh_new_throw_ref","run",b"Exception")]:
    path = fixtures/(mod+".wasm")
    actual = run(cli,path,func,fail=True)
    assert kind in actual.stderr, actual.stderr
    if diff:
        other = run(reference,path,func,fail=True)
        assert kind.lower() in other.stderr.lower() and other.returncode == actual.returncode, other
print(len(cases), "export cases and 2 failures passed")
if diff:
    sys.exit(0)

qjs = ref/"tests/quickjs/package/qjs-wasi.wasm"
qjs_args = ["--args", "-e 'function fib(n){return n<=1?n:fib(n-1)+fib(n-2)} print(fib(25))'"]
assert run(cli,qjs,"--args","-e 'print(1+1)'").stdout.strip()==b"2"
for opts in ([],["--eager-compile"],["--smart-compile"]):
    p=run(cli,qjs,*opts,"--mem-stats",*qjs_args)
    assert p.stdout.strip()==b"75025" and b"Total:" in p.stderr, (p.stdout,p.stderr)
run(cli,qjs,"--mem-limit","0",*qjs_args,fail=True)
es = ref/"tests/esbuild"
args = [es/"package/esbuild.wasm","--args","--bundle --platform=node --sourcefile=source.js"]
source = (es/"source.js").read_bytes()
output=run(cli,*args,input=source).stdout
assert output and output==run(reference,*args,input=source).stdout
if output.strip() != (es/"output.js").read_bytes().strip():
    print("WARNING: expected output.js differs from both runtime outputs",file=sys.stderr)
    if os.environ.get("STRICT_GOLDEN")=="1":
        sys.exit(1)
run(cli,*args,"--mem-limit","10",input=source,fail=True)
gc = ref/"tests/gc/build/compileSync/wasmWasi/main/productionExecutable/kotlin/gc.wasm"
assert run(cli,gc).stdout.strip()==b"Hello, Kotlin/Wasm!"
print("QuickJS, esbuild differential, limits and Kotlin/Wasm passed")
