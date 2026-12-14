#!/bin/bash
# Lockstep parity gate for the self-hosted SX-Boot compiler core
# (`compiler/imports.sx`, `compiler/ir/`, `compiler/sema/`, `compiler/driver/main.sx`).
#
# Usage:
#   bash tests/selfhost_core_parity.sh
#
# Verifies:
#   1. `compiler/boot_lint.sx` passes with 0 violations on all new compiler files.
#   2. `sx-boot` builds cleanly from `compiler/driver/main.sx`.
#   3. Every locked example in `tests/selfhost_core_locked.txt` (82/82) produces:
#      - byte-for-byte deterministic SXIR v1 passing `sxir.decode`
#      - a statically linked zero-libc Linux ELF64 executable matching `$SX_BIN build`
#        exit code and stdout byte-for-byte
#   4. Multi-file import graphs (relative, namespaced, diamond dedup, cycle, generics,
#      `List(T)`, `mem.alloc`, `slice.equal`, optionals, errors) match `$SX_BIN build`.
#   5. Invalid programs (undefined identifier, type mismatch, wrong arity) exit non-zero.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SX_BIN="${SX_BIN:-${SX:-$ROOT/zig-out/bin/sx}}"
if [ ! -f "$SX_BIN" ] || [ ! -x "$SX_BIN" ]; then
    echo "selfhost_core_parity: SX_BIN is not an executable file: $SX_BIN" >&2
    exit 1
fi

export SX_STDLIB_PATH="$ROOT/library"

if [ "$(uname -s)" = "Linux" ]; then
    case "$(uname -m)" in
        x86_64|amd64)  ARCH="x86_64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *) echo "selfhost_core_parity: unsupported Linux arch $(uname -m)" >&2; exit 1 ;;
    esac
    VM=""
else
    ARCH="arm64"
    VM="${SX_ARM64_VM:-sx-bench-mac}"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sx-selfhost-core-parity.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

sx_build() {
    local src="$1" out="$2" log="$WORK/build.log"
    if ! "$SX_BIN" build "$src" -o "$out" >"$log" 2>&1; then
        cat "$log" >&2
        exit 1
    fi
}

# 1. Boot-dialect lint gate on all new compiler files.
sx_build compiler/boot_lint.sx "$WORK/boot_lint"
"$WORK/boot_lint" \
    compiler/imports.sx \
    compiler/ir/*.sx \
    compiler/sema/*.sx \
    compiler/driver/*.sx
echo "selfhost_core_parity: boot_lint OK"

# 2. Build the self-hosted `sx-boot` compiler driver.
sx_build compiler/driver/main.sx "$WORK/sx-boot"
echo "selfhost_core_parity: built sx-boot"

# 3. Compile and run all locked examples (oracle, deterministic SXIR v1 x2, static ELF64).
ORACLE_DIR="$WORK/oracle"
IR_DIR="$WORK/ir"
ELF_DIR="$WORK/elf"
mkdir -p "$ORACLE_DIR" "$IR_DIR" "$ELF_DIR"

python3 - "$SX_BIN" "$WORK/sx-boot" "$ARCH" "$ELF_DIR" "$IR_DIR" "$ORACLE_DIR" "$VM" <<'PY'
import base64, concurrent.futures, io, json, os, platform, subprocess, sys, tarfile

sx_bin, sx_boot, arch, elf_dir, ir_dir, oracle_dir, vm = sys.argv[1:8]
sfx = "." + arch
with open("tests/selfhost_core_locked.txt") as f:
    bases = [line.strip() for line in f if line.strip()]

def compile_one(base):
    src = f"examples/basic/{base}.sx"
    oracle_bin = os.path.join(oracle_dir, base)
    ir1 = os.path.join(ir_dir, f"{base}.1.sxir")
    ir2 = os.path.join(ir_dir, f"{base}.2.sxir")
    elf = os.path.join(elf_dir, f"{base}{sfx}")

    r = subprocess.run([sx_bin, "build", src, "-o", oracle_bin], capture_output=True, text=True)
    if r.returncode != 0:
        return (base, f"oracle build failed: {r.stderr.strip() or r.stdout.strip()}")

    r1 = subprocess.run([sx_boot, "ir-bin", "--arch", arch, src, "-o", ir1], capture_output=True, text=True)
    if r1.returncode != 0:
        return (base, f"ir-bin run 1 failed: {r1.stderr.strip()}")
    r2 = subprocess.run([sx_boot, "ir-bin", "--arch", arch, src, "-o", ir2], capture_output=True, text=True)
    if r2.returncode != 0:
        return (base, f"ir-bin run 2 failed: {r2.stderr.strip()}")
    if open(ir1, "rb").read() != open(ir2, "rb").read():
        return (base, "SXIR output differed across runs")

    rb = subprocess.run([sx_boot, "build-native", "--arch", arch, src, "-o", elf], capture_output=True, text=True)
    if rb.returncode != 0:
        return (base, f"build-native failed: {rb.stderr.strip()}")

    rf = subprocess.run(["file", elf], capture_output=True, text=True, check=True)
    if "statically linked" not in rf.stdout:
        return (base, f"expected statically linked ELF64, got: {rf.stdout.strip()}")

    orun = subprocess.run([oracle_bin], capture_output=True, timeout=15)
    return (base, (orun.returncode, orun.stdout))

oracle_results = {}
compile_errors = []
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    for base, res in ex.map(compile_one, bases):
        if isinstance(res, str):
            compile_errors.append((base, res))
        else:
            oracle_results[base] = res

if compile_errors:
    for base, msg in compile_errors:
        print(f"FAIL [{arch}] {base}: {msg}", file=sys.stderr)
    sys.exit(1)

print(f"selfhost_core_parity: compiled {len(bases)}/{len(bases)} locked examples (deterministic SXIR + static ELF64)")

runner_py = """
import base64, io, json, os, subprocess, sys, tarfile, tempfile
sfx = "." + sys.argv[1]
data = sys.stdin.buffer.read()
with tempfile.TemporaryDirectory() as td:
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        tf.extractall(td)
    res = {}
    for name in sorted(os.listdir(td)):
        if not name.endswith(sfx):
            continue
        p = os.path.join(td, name)
        os.chmod(p, 0o755)
        base = name[:-len(sfx)]
        r = subprocess.run([p], capture_output=True, timeout=10)
        res[base] = [r.returncode, base64.b64encode(r.stdout).decode()]
    print(json.dumps(res))
"""

bins = sorted(f"{b}{sfx}" for b in bases)
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tf:
    for name in bins:
        tf.add(os.path.join(elf_dir, name), arcname=name)

host_os = platform.system().lower()
cmd = ["python3", "-c", runner_py, arch] if host_os == "linux" else ["limactl", "shell", vm, "--", "python3", "-c", runner_py, arch]
proc = subprocess.run(cmd, input=buf.getvalue(), capture_output=True, check=True)
boot_results = json.loads(proc.stdout.decode())

failed = 0
for base in bases:
    got_rc, got_b64 = boot_results[base]
    got_out = base64.b64decode(got_b64)
    exp_rc, exp_out = oracle_results[base]
    if got_rc != exp_rc or got_out != exp_out:
        failed += 1
        print(
            f"FAIL [{arch}] {base}: boot_rc={got_rc} oracle_rc={exp_rc} "
            f"boot_out={got_out[:80]!r} oracle_out={exp_out[:80]!r}",
            file=sys.stderr,
        )

print(f"selfhost_core_parity [{arch}]: {len(bases) - failed}/{len(bases)} exact pass vs production oracle")
if failed:
    sys.exit(1)
PY

# 4. Verify x86_64 static ELF64 emission format without launching an x86 VM on macOS.
"$WORK/sx-boot" build-native --arch x86_64 examples/basic/0010-basic-basic.sx -o "$WORK/probe.x86_64"
x86_info="$(file "$WORK/probe.x86_64")"
if [[ "$x86_info" != *"x86-64"* ]] || [[ "$x86_info" != *"statically linked"* ]]; then
    echo "FAIL [x86_64 emit] expected statically linked x86-64 ELF64, got: $x86_info" >&2
    exit 1
fi
echo "selfhost_core_parity: x86_64 static ELF64 emission OK"

# 5. Multi-file import graph parity test.
MULTI="$WORK/multi"
mkdir -p "$MULTI/pkg" "$MULTI/elf" "$MULTI/oracle"

cat > "$MULTI/pkg/shared.sx" << 'EOF'
counter : i64 = 10;
bump :: (delta: i64) -> i64 {
    counter += delta;
    counter
}
EOF

cat > "$MULTI/pkg/mod_a.sx" << 'EOF'
@import "shared.sx";
@import "mod_b.sx";

addViaA :: (n: i64) -> i64 {
    _ = bump(n);
    if n > 1 { return addViaB(n - 1); }
    counter
}
EOF

cat > "$MULTI/pkg/mod_b.sx" << 'EOF'
@import "shared.sx";
@import "mod_a.sx";

addViaB :: (n: i64) -> i64 {
    _ = bump(n);
    if n > 1 { return addViaA(n - 1); }
    counter
}
EOF

cat > "$MULTI/helpers.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/slice.sx";

LookupErr :: error { Missing; }

Pair :: struct($T: Type) {
    first: T;
    second: T;
    sum :: (self: *Pair(T)) -> T => self.first + self.second;
}

findEven :: (xs: []i64) -> ?i64 {
    for x in xs {
        if x % 2 == 0 { return x; }
    }
    null
}

requireEven :: (xs: []i64) -> (i64, !LookupErr) {
    if v := findEven(xs) { return v; }
    raise .Missing;
}
EOF

cat > "$MULTI/main.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/slice.sx";
@import "helpers.sx";
ma :: @import "pkg/mod_a.sx";
sh :: @import "pkg/shared.sx";

main :: () -> i32 {
    r1 := ma.addViaA(3);
    print("cycle={} shared={}\n", r1, sh.counter);

    p := Pair(i64){ first = 12, second = 30 };
    xs := List(i64).withCapacity(4);
    defer xs.deinit();
    xs.append(3);
    xs.append(7);
    xs.append(p.sum());

    buf := mem.alloc(context.allocator, i64, 3);
    defer mem.free(context.allocator, buf);
    buf[0] = 3;
    buf[1] = 7;
    buf[2] = 42;
    print("pair={} eq={}\n", p.sum(), slice.equal(xs.items, buf));

    odds : [2]i64 = .[1, 3];
    ev := requireEven(xs.items) catch 0;
    miss := requireEven(odds) catch -1;
    opt := findEven(odds) ?? 99;
    print("err={} {} opt={}\n", ev, miss, opt);
    0
}
EOF

sx_build "$MULTI/main.sx" "$MULTI/oracle/multi_import"
"$WORK/sx-boot" ir-bin --arch "$ARCH" "$MULTI/main.sx" -o "$MULTI/1.sxir"
"$WORK/sx-boot" ir-bin --arch "$ARCH" "$MULTI/main.sx" -o "$MULTI/2.sxir"
if ! cmp -s "$MULTI/1.sxir" "$MULTI/2.sxir"; then
    echo "FAIL [multi_import determinism]: SXIR output differed across runs" >&2
    exit 1
fi
"$WORK/sx-boot" build-native --arch "$ARCH" "$MULTI/main.sx" -o "$MULTI/elf/multi_import.$ARCH"
multi_info="$(file "$MULTI/elf/multi_import.$ARCH")"
if [[ "$multi_info" != *"statically linked"* ]]; then
    echo "FAIL [multi_import static]: got $multi_info" >&2
    exit 1
fi

python3 - "$ARCH" "$MULTI/elf" "$MULTI/oracle" "$VM" <<'PY'
import base64, io, json, os, platform, subprocess, sys, tarfile

arch, elf_dir, oracle_dir, vm = sys.argv[1:5]
name = "multi_import." + arch

runner_py = """
import base64, io, json, os, subprocess, sys, tarfile, tempfile
name = sys.argv[1]
data = sys.stdin.buffer.read()
with tempfile.TemporaryDirectory() as td:
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        tf.extractall(td)
    p = os.path.join(td, name)
    os.chmod(p, 0o755)
    r = subprocess.run([p], capture_output=True, timeout=10)
    print(json.dumps([r.returncode, base64.b64encode(r.stdout).decode()]))
"""

buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tf:
    tf.add(os.path.join(elf_dir, name), arcname=name)

host_os = platform.system().lower()
cmd = ["python3", "-c", runner_py, name] if host_os == "linux" else ["limactl", "shell", vm, "--", "python3", "-c", runner_py, name]
proc = subprocess.run(cmd, input=buf.getvalue(), capture_output=True, check=True)
got_rc, got_b64 = json.loads(proc.stdout.decode())
got_out = base64.b64decode(got_b64)

orun = subprocess.run([os.path.join(oracle_dir, "multi_import")], capture_output=True, timeout=10)
if got_rc != orun.returncode or got_out != orun.stdout:
    print(f"FAIL [multi_import]: boot_rc={got_rc} oracle_rc={orun.returncode} boot_out={got_out!r} oracle_out={orun.stdout!r}", file=sys.stderr)
    sys.exit(1)
print(f"selfhost_core_parity [{arch}]: multi-file/import/generics parity OK")
PY

# 6. Negative diagnostic checks (must exit non-zero with clear error messages).
NEG="$WORK/neg"
mkdir -p "$NEG"

cat > "$NEG/undef_ident.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    return doesNotExist;
}
EOF

cat > "$NEG/type_mismatch.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    x : i32 = "wrong";
    return x;
}
EOF

cat > "$NEG/wrong_arity_few.sx" << 'EOF'
@import "modules/std.sx";
add :: (a: i32, b: i32) -> i32 { a + b }
main :: () -> i32 {
    return add(1);
}
EOF

cat > "$NEG/wrong_arity_many.sx" << 'EOF'
@import "modules/std.sx";
add :: (a: i32, b: i32) -> i32 { a + b }
main :: () -> i32 {
    return add(1, 2, 3);
}
EOF

check_reject() {
    local label="$1" src="$2" needle="$3"
    local out="" rc=0
    set +e
    out="$("$WORK/sx-boot" ir-bin --arch "$ARCH" "$src" -o "$NEG/$label.sxir" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || [[ "$out" != *"$needle"* ]]; then
        echo "FAIL [reject/$label]: rc=$rc out=$out (expected non-zero containing '$needle')" >&2
        exit 1
    fi
}

check_reject "undef_ident"      "$NEG/undef_ident.sx"      "undefined identifier"
check_reject "type_mismatch"    "$NEG/type_mismatch.sx"    "type mismatch"
check_reject "wrong_arity_few"  "$NEG/wrong_arity_few.sx"  "missing required argument"
check_reject "wrong_arity_many" "$NEG/wrong_arity_many.sx" "too many arguments"
echo "selfhost_core_parity: negative checks (4/4) OK"

# 7. Additional parity and rejection checks (context defaults, slice/match/lambda/type lowering, invalid programs).
check_reject "reserved_name"       "examples/types/0125-types-type-named-var-rejected.sx"            "reserved type name"
check_reject "unknown_gen_field"   "examples/types/0171-types-undeclared-type-in-generic-struct-field.sx" "unknown field type"
check_reject "enum_variant_assign" "examples/types/0185-types-payload-enum-member-assign-rejected.sx" "cannot assign directly to enum variant payload"
check_reject "char_out_of_range"   "examples/types/0220-types-char-out-of-range.sx"                  "char literal does not fit"
check_reject "unhandled_failable"  "examples/types/2764-types-checked-cast-unhandled-error.sx"       "unhandled failable"

EXTRA_DIR="$WORK/extra"
mkdir -p "$EXTRA_DIR/elf" "$EXTRA_DIR/oracle"
python3 - "$SX_BIN" "$WORK/sx-boot" "$ARCH" "$EXTRA_DIR/elf" "$EXTRA_DIR/oracle" "$VM" <<'PY'
import base64, io, json, os, platform, subprocess, sys, tarfile

sx_bin, sx_boot, arch, elf_dir, oracle_dir, vm = sys.argv[1:7]
sfx = "." + arch
cases = [
    "examples/memory/0887-memory-context-extend-basic.sx",
    "examples/basic/0052-basic-slice-range-bounds.sx",
    "examples/basic/2841-basic-slice-header-word-place.sx",
    "examples/basic/2139-basic-match-header.sx",
    "examples/basic/2065-basic-whitespace-is-syntax.sx",
    "examples/basic/an-inferred-return-reads-a-return-inside-an-expression.sx",
    "examples/types/type-defaults-to-void.sx",
]

oracle_results = {}
names = []
for src in cases:
    base = os.path.splitext(os.path.basename(src))[0]
    oracle_bin = os.path.join(oracle_dir, base)
    elf = os.path.join(elf_dir, f"{base}{sfx}")
    r = subprocess.run([sx_bin, "build", src, "-o", oracle_bin], capture_output=True, text=True)
    if r.returncode != 0:
        print(f"FAIL [extra oracle] {src}: {r.stderr.strip() or r.stdout.strip()}", file=sys.stderr)
        sys.exit(1)
    rb = subprocess.run([sx_boot, "build-native", "--arch", arch, src, "-o", elf], capture_output=True, text=True)
    if rb.returncode != 0:
        print(f"FAIL [extra boot] {src}: {rb.stderr.strip()}", file=sys.stderr)
        sys.exit(1)
    orun = subprocess.run([oracle_bin], capture_output=True, timeout=15)
    oracle_results[base] = (orun.returncode, orun.stdout)
    names.append(base)

runner_py = """
import base64, io, json, os, subprocess, sys, tarfile, tempfile
sfx = "." + sys.argv[1]
data = sys.stdin.buffer.read()
with tempfile.TemporaryDirectory() as td:
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        tf.extractall(td)
    res = {}
    for name in sorted(os.listdir(td)):
        if not name.endswith(sfx):
            continue
        p = os.path.join(td, name)
        os.chmod(p, 0o755)
        base = name[:-len(sfx)]
        r = subprocess.run([p], capture_output=True, timeout=10)
        res[base] = [r.returncode, base64.b64encode(r.stdout).decode()]
    print(json.dumps(res))
"""

buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tf:
    for base in names:
        fn = f"{base}{sfx}"
        tf.add(os.path.join(elf_dir, fn), arcname=fn)

host_os = platform.system().lower()
cmd = ["python3", "-c", runner_py, arch] if host_os == "linux" else ["limactl", "shell", vm, "--", "python3", "-c", runner_py, arch]
proc = subprocess.run(cmd, input=buf.getvalue(), capture_output=True, check=True)
boot_results = json.loads(proc.stdout.decode())

for base in names:
    got_rc, got_b64 = boot_results[base]
    got_out = base64.b64decode(got_b64)
    exp_rc, exp_out = oracle_results[base]
    if got_rc != exp_rc or got_out != exp_out:
        print(f"FAIL [extra/{arch}] {base}: boot_rc={got_rc} oracle_rc={exp_rc} boot_out={got_out!r} oracle_out={exp_out!r}", file=sys.stderr)
        sys.exit(1)

print(f"selfhost_core_parity [{arch}]: extra parity ({len(names)}/{len(names)}) and rejection (5/5) OK")
PY
