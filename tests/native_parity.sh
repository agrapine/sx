#!/bin/bash
# Lockstep parity and self-hosting gate for the LLVM-free zero-libc native
# ELF64 backend (`compiler/backend/native/`) on Linux arm64 and Linux x86_64.
#
# Usage:
#   bash tests/native_parity.sh [--arch arm64|x86_64|both]
#
# Runs `boot_lint` on `compiler/backend/native/`, verifies all locked examples
# in `tests/native_parity_locked.txt`, verifies unsupported construct rejection,
# and verifies all four self-hosted compiler programs (`boot_lint`, `sx-parse`,
# `sx-native`, `sx-llvm`) compiled to static zero-libc ELF64 executables
# including a bit-identical `sx-native` fixed point (`gen1 == gen2`).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

arch_mode=""
if [ "${1:-}" = "--arch" ] && [ -n "${2:-}" ]; then
    arch_mode="$2"
elif [ "$(uname -s)" = "Linux" ]; then
    case "$(uname -m)" in
        x86_64|amd64)  arch_mode="x86_64" ;;
        aarch64|arm64) arch_mode="arm64" ;;
        *) echo "native_parity: unsupported Linux arch $(uname -m)" >&2; exit 1 ;;
    esac
else
    arch_mode="both"
fi

SX_BIN="${SX_BIN:-${SX:-$ROOT/zig-out/bin/sx}}"
arm64_vm="${SX_ARM64_VM:-sx-bench-mac}"
x86_vm="${SX_X86_VM:-sx-x86}"

work="$(mktemp -d "${TMPDIR:-/tmp}/sx-native-parity.XXXXXX")"
trap 'rm -rf "$work"' EXIT

"$SX_BIN" build compiler/boot_lint.sx -o "$work/boot_lint" >/dev/null
"$work/boot_lint" --boot compiler/boot_lint.sx compiler/backend/native/*.sx
echo "native_parity: boot_lint OK"

"$SX_BIN" build compiler/frontend/main.sx -o "$work/sx-parse" >/dev/null
"$SX_BIN" build compiler/backend/native/main.sx -o "$work/sx-native" >/dev/null
"$SX_BIN" build compiler/backend/llvm/main.sx -o "$work/sx-llvm" >/dev/null

# Prepare host reference outputs for self-hosted compiler parity checks.
cat > "$work/bad_boot.sx" << 'EOF'
bad :: () {
    x : any = 1;
}
EOF
"$work/boot_lint" --boot compiler/boot_lint.sx > "$work/ref_bl_ok.out"
set +e
(cd "$work" && "$work/boot_lint" --boot bad_boot.sx) > "$work/ref_bl_bad.out"
ref_bl_bad_rc=$?
set -e
if [ "$ref_bl_bad_rc" -ne 1 ]; then
    echo "FAIL: reference boot_lint on violating fixture exited $ref_bl_bad_rc (expected 1)" >&2
    exit 1
fi
"$work/sx-parse" --dump-ast compiler/boot_lint.sx > "$work/ref_ast.out"

run_arch() {
    local arch="$1" triple="$2" vm="$3"
    local stage="$work/$arch"
    mkdir -p "$stage"
    local count=0
    while IFS= read -r base; do
        [ -z "$base" ] && continue
        "$SX_BIN" ir-bin --target "$triple" "examples/basic/$base.sx" -o "$stage/$base.sxir"
        "$work/sx-native" --arch "$arch" "$stage/$base.sxir" -o "$stage/$base.$arch"
        count=$((count + 1))
    done < tests/native_parity_locked.txt

    python3 - "$arch" "$stage" "$vm" <<'PY'
import base64, json, os, platform, subprocess, sys, tarfile, io

arch, stage, vm = sys.argv[1:4]
bins = sorted(f for f in os.listdir(stage) if f.endswith("." + arch))
sfx = "." + arch

runner_py = """
import base64, json, os, subprocess, sys, tarfile, tempfile
arch = sys.argv[1]
sfx = "." + arch
with tempfile.TemporaryDirectory() as td:
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tf:
        tf.extractall(td)
    res = {}
    for name in sorted(os.listdir(td)):
        if not name.endswith(sfx): continue
        p = os.path.join(td, name)
        os.chmod(p, 0o755)
        base = name[:-len(sfx)]
        r = subprocess.run([p], capture_output=True, timeout=5)
        res[base] = [str(r.returncode), base64.b64encode(r.stdout).decode()]
    print(json.dumps(res))
"""

host_os = platform.system().lower()
host_arch = platform.machine().lower()
native_match = (host_os == "linux") and (
    (arch == "arm64" and host_arch in ("aarch64", "arm64")) or
    (arch == "x86_64" and host_arch in ("x86_64", "amd64"))
)

buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tf:
    for name in bins:
        tf.add(os.path.join(stage, name), arcname=name)
tar_bytes = buf.getvalue()

if native_match:
    cmd = ["python3", "-c", runner_py, arch]
else:
    cmd = ["limactl", "shell", vm, "--", "python3", "-c", runner_py, arch]

proc = subprocess.run(cmd, input=tar_bytes, capture_output=True, check=True)
results = json.loads(proc.stdout.decode())

failed = 0
for name in bins:
    base = name[:-len(sfx)]
    got_rc, b64 = results[base]
    got_out = base64.b64decode(b64)
    exp_rc = open(f"examples/basic/expected/{base}.exit").read().strip()
    exp_p = f"examples/basic/expected/{base}.stdout"
    exp_out = open(exp_p, "rb").read() if os.path.exists(exp_p) else b"\n"
    if exp_out == b"\n":
        exp_out = b""
    if got_rc != exp_rc or (got_out != exp_out and got_out + b"\n" != exp_out):
        failed += 1
        print(f"FAIL [{arch}] {base}: rc={got_rc} (exp {exp_rc}) out={got_out[:60]!r} (exp {exp_out[:60]!r})")

print(f"native_parity [{arch}]: {len(bins) - failed}/{len(bins)} exact pass (zero-libc static ELF64)")
if failed:
    sys.exit(1)
PY
}

run_selfhost_checks() {
    local arch="$1" triple="$2" vm="$3"
    local stage="$work/selfhost_$arch"
    mkdir -p "$stage"

    "$SX_BIN" ir-bin --target "$triple" compiler/boot_lint.sx -o "$stage/boot_lint.sxir"
    "$SX_BIN" ir-bin --target "$triple" compiler/frontend/main.sx -o "$stage/sx_parse.sxir"
    "$SX_BIN" ir-bin --target "$triple" compiler/backend/native/main.sx -o "$stage/sx_native.sxir"
    "$SX_BIN" ir-bin --target "$triple" compiler/backend/llvm/main.sx -o "$stage/sx_llvm.sxir"

    "$work/sx-native" --arch "$arch" "$stage/boot_lint.sxir" -o "$stage/boot_lint.$arch"
    "$work/sx-native" --arch "$arch" "$stage/sx_parse.sxir" -o "$stage/sx_parse.$arch"
    "$work/sx-native" --arch "$arch" "$stage/sx_native.sxir" -o "$stage/sx_native_gen1.$arch"
    "$work/sx-native" --arch "$arch" "$stage/sx_llvm.sxir" -o "$stage/sx_llvm.$arch"

    "$work/sx-llvm" --target "$triple" "$stage/boot_lint.sxir" -o "$stage/ref_boot_lint.ll"

    python3 - "$arch" "$triple" "$stage" "$work" "$vm" <<'PY'
import io, os, platform, subprocess, sys, tarfile

arch, triple, stage, work, vm = sys.argv[1:6]

entries = [
    (os.path.join(stage, f"boot_lint.{arch}"), f"boot_lint.{arch}"),
    (os.path.join(stage, f"sx_parse.{arch}"), f"sx_parse.{arch}"),
    (os.path.join(stage, f"sx_native_gen1.{arch}"), f"sx_native_gen1.{arch}"),
    (os.path.join(stage, f"sx_llvm.{arch}"), f"sx_llvm.{arch}"),
    (os.path.join(stage, "sx_native.sxir"), "sx_native.sxir"),
    (os.path.join(stage, "boot_lint.sxir"), "boot_lint.sxir"),
    (os.path.join(stage, "ref_boot_lint.ll"), "ref_boot_lint.ll"),
    ("compiler/boot_lint.sx", "boot_lint.sx"),
    (os.path.join(work, "bad_boot.sx"), "bad_boot.sx"),
    (os.path.join(work, "ref_bl_ok.out"), "ref_bl_ok.out"),
    (os.path.join(work, "ref_bl_bad.out"), "ref_bl_bad.out"),
    (os.path.join(work, "ref_ast.out"), "ref_ast.out"),
]

runner_py = r"""
import os, stat, struct, subprocess, sys, tarfile, tempfile

arch, triple = sys.argv[1:3]
exp_machine = 183 if arch == "arm64" else 62

def check_static_elf64(path):
    hdr = open(path, "rb").read(256)
    if hdr[:4] != b"\x7fELF" or hdr[4] != 2:
        raise AssertionError(f"not ELF64: {path}")
    e_type, e_machine = struct.unpack_from("<HH", hdr, 16)
    if e_type != 2 or e_machine != exp_machine:
        raise AssertionError(f"bad ELF header in {path}: type={e_type} machine={e_machine} (exp {exp_machine})")
    e_phoff = struct.unpack_from("<Q", hdr, 32)[0]
    e_phentsize, e_phnum = struct.unpack_from("<HH", hdr, 54)
    for i in range(e_phnum):
        p_type = struct.unpack_from("<I", hdr, e_phoff + i * e_phentsize)[0]
        if p_type in (2, 3):
            raise AssertionError(f"non-static ELF program header {p_type} in {path}")

with tempfile.TemporaryDirectory() as td:
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tf:
        tf.extractall(td)

    bl = os.path.join(td, f"boot_lint.{arch}")
    sp = os.path.join(td, f"sx_parse.{arch}")
    sn1 = os.path.join(td, f"sx_native_gen1.{arch}")
    sl = os.path.join(td, f"sx_llvm.{arch}")
    for p in (bl, sp, sn1, sl):
        os.chmod(p, 0o755)
        check_static_elf64(p)

    # 1. boot_lint on passing file and violating fixture
    r = subprocess.run([bl, "--boot", "boot_lint.sx"], cwd=td, capture_output=True, timeout=30)
    if r.returncode != 0 or r.stdout != open(os.path.join(td, "ref_bl_ok.out"), "rb").read():
        raise AssertionError(f"boot_lint ok mismatch: rc={r.returncode} out={r.stdout[:120]!r}")
    r = subprocess.run([bl, "--boot", "bad_boot.sx"], cwd=td, capture_output=True, timeout=30)
    ref_bad = open(os.path.join(td, "ref_bl_bad.out"), "rb").read()
    if r.returncode != 1 or r.stdout != ref_bad:
        raise AssertionError(f"boot_lint bad mismatch: rc={r.returncode} out={r.stdout!r} exp={ref_bad!r}")

    # 2. sx-parse --dump-ast on compiler/boot_lint.sx
    r = subprocess.run([sp, "--dump-ast", "boot_lint.sx"], cwd=td, capture_output=True, timeout=120)
    ref_ast = open(os.path.join(td, "ref_ast.out"), "rb").read()
    if r.returncode != 0 or r.stdout != ref_ast:
        raise AssertionError(f"sx-parse AST mismatch: rc={r.returncode} len={len(r.stdout)} exp={len(ref_ast)}")

    # 3. sx-native self-host fixed point (gen1 compiles sx_native.sxir -> gen2, cmp gen1 gen2)
    sn2 = os.path.join(td, f"sx_native_gen2.{arch}")
    r = subprocess.run([sn1, "--arch", arch, "sx_native.sxir", "-o", sn2], cwd=td, capture_output=True, timeout=180)
    if r.returncode != 0:
        raise AssertionError(f"sx-native gen1->gen2 failed: rc={r.returncode} out={r.stdout!r} err={r.stderr!r}")
    if (os.stat(sn2).st_mode & stat.S_IXUSR) == 0:
        raise AssertionError("sx-native gen2 is not executable after chmod")
    check_static_elf64(sn2)
    b1 = open(sn1, "rb").read()
    b2 = open(sn2, "rb").read()
    if b1 != b2:
        raise AssertionError(f"sx-native fixed-point mismatch: gen1={len(b1)}B gen2={len(b2)}B")

    # 4. sx-llvm on boot_lint.sxir
    got_ll = os.path.join(td, "got_boot_lint.ll")
    r = subprocess.run([sl, "--target", triple, "boot_lint.sxir", "-o", got_ll], cwd=td, capture_output=True, timeout=180)
    if r.returncode != 0:
        raise AssertionError(f"sx-llvm failed: rc={r.returncode} out={r.stdout!r} err={r.stderr!r}")
    ref_ll = open(os.path.join(td, "ref_boot_lint.ll"), "rb").read()
    actual_ll = open(got_ll, "rb").read()
    if actual_ll != ref_ll:
        raise AssertionError(f"sx-llvm mismatch: len={len(actual_ll)} exp={len(ref_ll)}")

    print(
        f"native_parity [{arch}]: self-host 4/4 static ELF64 pass "
        f"(boot_lint OK, sx-parse AST {len(ref_ast)}B exact, "
        f"sx-native fixed-point {len(b1)}B gen1==gen2, "
        f"sx-llvm {len(ref_ll)}B exact)"
    )
"""

host_os = platform.system().lower()
host_arch = platform.machine().lower()
native_match = (host_os == "linux") and (
    (arch == "arm64" and host_arch in ("aarch64", "arm64")) or
    (arch == "x86_64" and host_arch in ("x86_64", "amd64"))
)

buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tf:
    for src_path, arc in entries:
        tf.add(src_path, arcname=arc)

if native_match:
    cmd = ["python3", "-c", runner_py, arch, triple]
else:
    cmd = ["limactl", "shell", vm, "--", "python3", "-c", runner_py, arch, triple]

proc = subprocess.run(cmd, input=buf.getvalue())
sys.exit(proc.returncode)
PY
}

check_reject() {
    local arch="$1" triple="$2" label="$3" src="$4" needle="$5"
    local sxir="$work/reject_${arch}_${label}.sxir"
    local out_bin="$work/reject_${arch}_${label}.elf"
    "$SX_BIN" ir-bin --target "$triple" "$src" -o "$sxir"
    local out=""
    local rc=0
    set +e
    out="$("$work/sx-native" --arch "$arch" "$sxir" -o "$out_bin" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || [[ "$out" != *"$needle"* ]]; then
        echo "FAIL [$arch] reject/$label: rc=$rc out=$out (expected non-zero containing '$needle')" >&2
        exit 1
    fi
}

run_reject_checks() {
    local arch="$1" triple="$2"
    cat > "$work/probe_extern.sx" << 'EOF'
@import "modules/std.sx";
main :: () {
    print("{}\n", c.access("/nonexistent-sx-probe", 0));
}
EOF
    cat > "$work/probe_builtin.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/math.sx";
main :: () {
    x : f64 = 1.0;
    print("{}\n", math.sin(x));
}
EOF
    check_reject "$arch" "$triple" "extern" "$work/probe_extern.sx" "unsupported extern function: access"
    check_reject "$arch" "$triple" "builtin" "$work/probe_builtin.sx" "unsupported builtin: math_sin"
    check_reject "$arch" "$triple" "opcode" "examples/types/0902-types-open-set-dispatch.sx" "unsupported opcode: open_set_tag_of"
    echo "native_parity [$arch]: unsupported extern/builtin/opcode rejection OK"
}

if [ "$arch_mode" = "arm64" ] || [ "$arch_mode" = "both" ]; then
    run_arch arm64 aarch64-linux "$arm64_vm"
    run_selfhost_checks arm64 aarch64-linux "$arm64_vm"
    run_reject_checks arm64 aarch64-linux
fi
if [ "$arch_mode" = "x86_64" ] || [ "$arch_mode" = "both" ]; then
    run_arch x86_64 x86_64-linux "$x86_vm"
    run_selfhost_checks x86_64 x86_64-linux "$x86_vm"
    run_reject_checks x86_64 x86_64-linux
fi
