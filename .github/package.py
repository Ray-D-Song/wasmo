"""Build on the target runner and verify the executable before packaging."""
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import tarfile
import urllib.request
import zipfile

platform = os.environ["PLATFORM"]
system, arch = platform.split("-")
tag = os.environ["GITHUB_REF_NAME"].replace("/", "-")
windows = system == "windows"
root = Path("bin/odin")
root.mkdir(parents=True, exist_ok=True)
if archive := os.environ["ARCHIVE"]:
    version = "dev-2026-12"
    ext = "zip" if windows else "tar.gz"
    filename = f"odin-{archive}-{version}.{ext}"
    url = f"https://github.com/odin-lang/Odin/releases/download/{version}/{filename}"
    path = root.parent / filename
    urllib.request.urlretrieve(url, path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != os.environ["SHA256"]:
        raise RuntimeError("Odin archive checksum mismatch")
    if windows:
        with zipfile.ZipFile(path) as compiler:
            compiler.extractall(root)
    else:
        subprocess.run(["tar", "-xf", path, "-C", root], check=True)

odin = next(p for p in root.rglob("odin.exe" if windows else "odin") if p.is_file())
exe = Path("bin/wasmo.exe" if windows else "bin/wasmo")
subprocess.run([odin, "build", "cmd/wasmo", "-vet", "-o:speed", f"-out:{exe}"], check=True)

# Windows on ARM can run x64 executables transparently. Check the binary itself.
data = exe.read_bytes()
if windows:
    offset = struct.unpack_from("<I", data, 0x3C)[0]
    machine = struct.unpack_from("<H", data, offset + 4)[0]
    expected = {"arm64": 0xAA64, "x64": 0x8664}[arch]
elif system == "linux":
    machine = struct.unpack_from("<H", data, 18)[0]
    expected = {"arm64": 183, "x64": 62}[arch]
else:
    machine = struct.unpack_from("<I", data, 4)[0]
    expected = 0x0100000C  # Mach-O CPU_TYPE_ARM64
if machine != expected:
    raise RuntimeError(f"Unexpected machine {machine:#x} for {platform}")

output = subprocess.check_output([exe, "tests/fixtures/core.wasm", "add", "19", "23"])
if output.strip() != b"42":
    raise RuntimeError(f"Smoke test failed: {output!r}")

Path("dist").mkdir(exist_ok=True)
name = f"dist/wasmo-{tag}-{platform}"
if windows:
    with zipfile.ZipFile(name + ".zip", "w", zipfile.ZIP_DEFLATED) as package:
        package.write(exe, exe.name)
else:
    with tarfile.open(name + ".tar.gz", "w:gz") as package:
        package.add(exe, exe.name)
