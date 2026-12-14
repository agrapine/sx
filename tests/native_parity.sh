#!/bin/bash
# Lockstep parity gate for the LLVM-free zero-libc native ELF64 backend
# (`compiler/backend/native/`) across both Linux arm64 and Linux x86_64.
#
# Usage:
#   bash tests/native_parity.sh [--arch arm64|x86_64|both]
#
# Runs `boot_lint` on all of `compiler/`, compiles `sx-native`, emits static
# zero-libc ELF64 binaries for every entry in `tests/native_parity_locked.txt`,
# executes them on Linux (locally on Linux, or via Lima VMs on macOS), and
# requires byte-for-byte stdout and exit-code agreement with `expected/`.

set -euo pipefail

cd "$(dirname "$0")/.."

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

sx="${SX:-./zig-out/bin/sx}"
arm64_vm="${SX_ARM64_VM:-sx-bench-mac}"
x86_vm="${SX_X86_VM:-sx-x86}"

work="$(mktemp -d "${TMPDIR:-/tmp}/sx-native-parity.XXXXXX")"
trap 'rm -rf "$work"' EXIT

"$sx" build compiler/boot_lint.sx -o "$work/boot_lint" >/dev/null
"$work/boot_lint" compiler/boot_lint.sx compiler/backend/native/*.sx
echo "native_parity: boot_lint OK"

"$sx" build compiler/backend/native/main.sx -o "$work/sx-native" >/dev/null

run_arch() {
    local arch="$1" triple="$2" vm="$3"
    local stage="$work/$arch"
    mkdir -p "$stage"
    local count=0
    while IFS= read -r base; do
        [ -z "$base" ] && continue
        "$sx" ir-bin --target "$triple" "examples/basic/$base.sx" -o "$stage/$base.sxir"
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

check_reject() {
    local arch="$1" triple="$2" label="$3" src="$4" needle="$5"
    local sxir="$work/reject_${arch}_${label}.sxir"
    local out_bin="$work/reject_${arch}_${label}.elf"
    "$sx" ir-bin --target "$triple" "$src" -o "$sxir"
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
    check_reject "$arch" "$triple" "opcode" "examples/generics/0201-generics-generic-struct.sx" "unsupported opcode: vec_splat"
    echo "native_parity [$arch]: unsupported extern/builtin/opcode rejection OK"
}

if [ "$arch_mode" = "arm64" ] || [ "$arch_mode" = "both" ]; then
    run_arch arm64 aarch64-linux "$arm64_vm"
    run_reject_checks arm64 aarch64-linux
fi
if [ "$arch_mode" = "x86_64" ] || [ "$arch_mode" = "both" ]; then
    run_arch x86_64 x86_64-linux "$x86_vm"
    run_reject_checks x86_64 x86_64-linux
fi
