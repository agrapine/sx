#!/bin/bash
# Self-hosted compiler fixed-point verification gate.
#
# Usage:
#   [SX_BIN=/path/to/sx] [CLANG=/path/to/clang-22] bash tests/selfhost_fixedpoint.sh

set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SX_BIN="${SX_BIN:-${SX:-$ROOT/bin/sx}}"
if [ ! -f "$SX_BIN" ] || [ ! -x "$SX_BIN" ]; then
    echo "selfhost_fixedpoint: SX_BIN is not an executable file: $SX_BIN" >&2
    exit 1
fi

export SX_STDLIB_PATH="$ROOT/library"

HOST_OS="$(uname -s)"
HOST_MACHINE="$(uname -m)"
if [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_MACHINE" in
        x86_64|amd64)  ARCH="x86_64"; HOST_TRIPLE="x86_64-unknown-linux-gnu"; OTHER_ARCH="arm64" ;;
        aarch64|arm64) ARCH="arm64";  HOST_TRIPLE="aarch64-unknown-linux-gnu"; OTHER_ARCH="x86_64" ;;
        *) echo "selfhost_fixedpoint: unsupported Linux arch $HOST_MACHINE" >&2; exit 1 ;;
    esac
    VM=""
    CLANG_LDFLAGS="-lm"
elif [ "$HOST_OS" = "Darwin" ]; then
    ARCH="arm64"
    OTHER_ARCH="x86_64"
    VM="${SX_ARM64_VM:-sx-bench-mac}"
    case "$HOST_MACHINE" in
        arm64|aarch64) HOST_TRIPLE="arm64-apple-darwin" ;;
        x86_64|amd64)  HOST_TRIPLE="x86_64-apple-darwin" ;;
        *) echo "selfhost_fixedpoint: unsupported macOS arch $HOST_MACHINE" >&2; exit 1 ;;
    esac
    CLANG_LDFLAGS=""
else
    echo "selfhost_fixedpoint: unsupported host OS $HOST_OS" >&2
    exit 1
fi

find_clang() {
    if [ -n "${CLANG:-}" ] && [ -x "$CLANG" ]; then printf '%s' "$CLANG"; return 0; fi
    if [ -x "/opt/homebrew/opt/llvm@22/bin/clang" ]; then printf '%s' "/opt/homebrew/opt/llvm@22/bin/clang"; return 0; fi
    if [ -x "/usr/local/opt/llvm@22/bin/clang" ]; then printf '%s' "/usr/local/opt/llvm@22/bin/clang"; return 0; fi
    if command -v clang-22 >/dev/null 2>&1; then command -v clang-22; return 0; fi
    if command -v clang >/dev/null 2>&1; then command -v clang; return 0; fi
    return 1
}

CLANG_BIN="$(find_clang)" || {
    echo "selfhost_fixedpoint: clang not found (set CLANG or install clang-22)" >&2
    exit 1
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sx-selfhost-fixedpoint.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

sx_build() {
    local src="$1" out="$2" log="$WORK/build.log"
    if ! "$SX_BIN" build --opt 2 "$src" -o "$out" >"$log" 2>&1; then
        cat "$log" >&2
        exit 1
    fi
}

# 1. Lint every source file under compiler/ with boot_lint.
sx_build compiler/boot_lint.sx "$WORK/prod_boot_lint"
COMPILER_FILES=()
while IFS= read -r f; do
    COMPILER_FILES+=("$f")
done < <(find compiler -name '*.sx' | sort)
"$WORK/prod_boot_lint" "${COMPILER_FILES[@]}"
echo "selfhost_fixedpoint: boot_lint OK (${#COMPILER_FILES[@]} files under compiler/)"

# Build production sx-parse oracle and capture reference AST dump + boot_lint violation diagnostic.
sx_build compiler/frontend/main.sx "$WORK/prod_sx_parse"
"$WORK/prod_sx_parse" --dump-ast compiler/boot_lint.sx > "$WORK/prod_ast.txt"
printf 'bad :: () -> i32 { return @run 1; }\n' > "$WORK/bad_lint.sx"
set +e
"$WORK/prod_boot_lint" "$WORK/bad_lint.sx" >"$WORK/prod_bl_bad.out" 2>"$WORK/prod_bl_bad.err"
prod_bl_rc=$?
set -e
if [ "$prod_bl_rc" -eq 0 ]; then
    echo "selfhost_fixedpoint: production boot_lint unexpectedly accepted @run fixture" >&2
    exit 1
fi

# 2. Build sx_gen0 with production SX, then build sx_gen1 (static zero-libc Linux ELF64).
sx_build compiler/driver/main.sx "$WORK/sx_gen0"
"$WORK/sx_gen0" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx_gen1"
gen1_info="$(file "$WORK/sx_gen1")"
if [[ "$gen1_info" != *"statically linked"* ]] || [[ "$gen1_info" != *"ELF 64-bit"* ]]; then
    echo "selfhost_fixedpoint: expected statically linked ELF64 for sx_gen1, got: $gen1_info" >&2
    exit 1
fi
"$WORK/sx_gen0" build-native --arch "$OTHER_ARCH" compiler/driver/main.sx -o "$WORK/sx_gen1_other"
other_info="$(file "$WORK/sx_gen1_other")"
if [[ "$other_info" != *"statically linked"* ]] || [[ "$other_info" != *"ELF 64-bit"* ]]; then
    echo "selfhost_fixedpoint: expected statically linked ELF64 for $OTHER_ARCH, got: $other_info" >&2
    exit 1
fi
echo "selfhost_fixedpoint: sx_gen0 -> sx_gen1 [$ARCH] ($(wc -c < "$WORK/sx_gen1" | tr -d ' ') B, static ELF64) + [$OTHER_ARCH] OK"

# 3. Build production oracle outputs for all 82 locked examples.
ORACLE_DIR="$WORK/oracle"
mkdir -p "$ORACLE_DIR"
python3 - "$SX_BIN" "$ORACLE_DIR" "$WORK/oracle_results.json" <<'PY'
import base64, concurrent.futures, json, os, subprocess, sys

sx_bin, oracle_dir, out_json = sys.argv[1:4]
with open("tests/selfhost_core_locked.txt") as f:
    bases = [line.strip() for line in f if line.strip()]

def run_one(base):
    src = f"examples/basic/{base}.sx"
    bin_path = os.path.join(oracle_dir, base)
    rb = subprocess.run([sx_bin, "build", "--backend", "llvm", "--opt", "2", src, "-o", bin_path], capture_output=True, text=True)
    if rb.returncode != 0:
        return (base, f"oracle build failed: {rb.stderr.strip() or rb.stdout.strip()}")
    er = subprocess.run([bin_path], capture_output=True, timeout=15)
    return (base, [er.returncode, base64.b64encode(er.stdout).decode()])

results = {}
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    for base, res in ex.map(run_one, bases):
        if isinstance(res, str):
            print(f"FAIL [oracle] {base}: {res}", file=sys.stderr)
            sys.exit(1)
        results[base] = res

with open(out_json, "w") as f:
    json.dump(results, f)
print(f"selfhost_fixedpoint: SX LLVM captured {len(bases)}/{len(bases)} locked examples")
PY

# 4. Run zero-libc gen1 -> gen2 -> gen3 fixed point and sx_gen2 self-compile checks
#    natively on Linux or inside the arm64 Lima VM on macOS.
python3 - "$ARCH" "$HOST_TRIPLE" "$VM" "$WORK" <<'PY'
import base64, hashlib, io, json, os, platform, subprocess, sys, tarfile

arch, host_triple, vm, work = sys.argv[1:5]

with open("tests/selfhost_core_locked.txt") as f:
    locked_bases = [line.strip() for line in f if line.strip()]

with open(os.path.join(work, "prod_ast.txt"), "rb") as f:
    prod_ast_bytes = f.read()

with open(os.path.join(work, "oracle_results.json")) as f:
    oracle_results = json.load(f)

runner_py = r"""
import base64, concurrent.futures, hashlib, io, json, os, subprocess, sys, tarfile, tempfile, time

arch, host_triple = sys.argv[1:3]
data = sys.stdin.buffer.read()

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()

def assert_static_elf(path, label):
    r = subprocess.run(["file", path], capture_output=True, text=True, check=True)
    if "statically linked" not in r.stdout or "ELF 64-bit" not in r.stdout:
        sys.stderr.write(f"FAIL [{label}]: expected static ELF64, got {r.stdout.strip()}\n")
        sys.exit(1)

with tempfile.TemporaryDirectory(prefix="sx-fp-") as td:
    with tarfile.open(fileobj=io.BytesIO(data), mode="r") as tf:
        tf.extractall(td)
    gen1 = os.path.join(td, "sx_gen1")
    os.chmod(gen1, 0o755)
    assert_static_elf(gen1, "sx_gen1")

    env = dict(os.environ)
    env["SX_STDLIB_PATH"] = os.path.join(td, "library")

    # gen1 -> gen2 -> gen3 bit-identical fixed point (zero libc).
    gen2 = os.path.join(td, "sx_gen2")
    gen3 = os.path.join(td, "sx_gen3")

    r2 = subprocess.run([gen1, "build-native", "--arch", arch, "compiler/driver/main.sx", "-o", gen2], cwd=td, env=env, capture_output=True, text=True)
    if r2.returncode != 0:
        sys.stderr.write(f"FAIL [gen1->gen2]: {r2.stderr}{r2.stdout}\n")
        sys.exit(1)
    assert_static_elf(gen2, "sx_gen2")

    r3 = subprocess.run([gen2, "build-native", "--arch", arch, "compiler/driver/main.sx", "-o", gen3], cwd=td, env=env, capture_output=True, text=True)
    if r3.returncode != 0:
        sys.stderr.write(f"FAIL [gen2->gen3]: {r3.stderr}{r3.stdout}\n")
        sys.exit(1)
    assert_static_elf(gen3, "sx_gen3")

    h1, h2, h3 = sha256_file(gen1), sha256_file(gen2), sha256_file(gen3)
    with open(gen1, "rb") as f1, open(gen2, "rb") as f2, open(gen3, "rb") as f3:
        b1, b2, b3 = f1.read(), f2.read(), f3.read()
    if b1 != b2:
        sys.stderr.write(f"FAIL [fixed-point]: sx_gen1 ({h1}) != sx_gen2 ({h2})\n")
        sys.exit(1)
    if b2 != b3:
        sys.stderr.write(f"FAIL [fixed-point]: sx_gen2 ({h2}) != sx_gen3 ({h3})\n")
        sys.exit(1)

    # sx_gen2 compiles all four other compiler tools (boot_lint, sx-parse, sx-native, sx-llvm).
    bl_bin = os.path.join(td, "boot_lint_gen2")
    sp_bin = os.path.join(td, "sx_parse_gen2")
    sn_bin = os.path.join(td, "sx_native_gen2")
    sl_bin = os.path.join(td, "sx_llvm_gen2")

    for label, src, out in [
        ("gen2 boot_lint", "compiler/boot_lint.sx", bl_bin),
        ("gen2 sx-parse",  "compiler/frontend/main.sx", sp_bin),
        ("gen2 sx-native", "compiler/backend/native/main.sx", sn_bin),
        ("gen2 sx-llvm",   "compiler/backend/llvm/main.sx", sl_bin),
    ]:
        rr = subprocess.run([gen2, "build-native", "--arch", arch, src, "-o", out], cwd=td, env=env, capture_output=True, text=True)
        if rr.returncode != 0:
            sys.stderr.write(f"FAIL [{label}]: {rr.stderr}{rr.stdout}\n")
            sys.exit(1)
        assert_static_elf(out, label)

    # Verify gen2-compiled boot_lint passes on all compiler/*.sx and rejects a violating fixture.
    comp_files = []
    for root_dir, _, files in os.walk(os.path.join(td, "compiler")):
        for fn in files:
            if fn.endswith(".sx"):
                comp_files.append(os.path.relpath(os.path.join(root_dir, fn), td))
    comp_files.sort()
    rbl_ok = subprocess.run([bl_bin] + comp_files, cwd=td, env=env, capture_output=True, text=True)
    if rbl_ok.returncode != 0:
        sys.stderr.write(f"FAIL [gen2 boot_lint pass]: {rbl_ok.stderr}{rbl_ok.stdout}\n")
        sys.exit(1)

    bad_sx = os.path.join(td, "bad_lint.sx")
    with open(bad_sx, "w") as f:
        f.write("bad :: () -> i32 { return @run 1; }\n")
    rbl_bad = subprocess.run([bl_bin, "bad_lint.sx"], cwd=td, env=env, capture_output=True, text=True)
    if rbl_bad.returncode == 0 or "@run" not in (rbl_bad.stderr + rbl_bad.stdout):
        sys.stderr.write(f"FAIL [gen2 boot_lint reject]: rc={rbl_bad.returncode} out={rbl_bad.stderr}{rbl_bad.stdout}\n")
        sys.exit(1)

    # Verify gen2-compiled sx-parse produces exact AST dump.
    rsp = subprocess.run([sp_bin, "--dump-ast", "compiler/boot_lint.sx"], cwd=td, env=env, capture_output=True)
    if rsp.returncode != 0:
        sys.stderr.write(f"FAIL [gen2 sx-parse run]: {rsp.stderr.decode()}\n")
        sys.exit(1)
    ast_b64 = base64.b64encode(rsp.stdout).decode()

    # Verify gen2 emits LLVM 22 IR for compiler/driver/main.sx targeting host_triple.
    ll_path = os.path.join(td, "driver_gen2.ll")
    rll = subprocess.run([gen2, "emit-ll", "--target", host_triple, "compiler/driver/main.sx", "-o", ll_path], cwd=td, env=env, capture_output=True, text=True)
    if rll.returncode != 0:
        sys.stderr.write(f"FAIL [gen2 emit-ll]: {rll.stderr}{rll.stdout}\n")
        sys.exit(1)
    ll_b64 = base64.b64encode(open(ll_path, "rb").read()).decode()

    # Verify gen2 compiles and runs all 82 locked core examples (zero-libc).
    with open(os.path.join(td, "tests/selfhost_core_locked.txt")) as f:
        bases = [line.strip() for line in f if line.strip()]

    elf_dir = os.path.join(td, "locked_elf")
    os.makedirs(elf_dir, exist_ok=True)

    def build_and_run(base):
        src = f"examples/basic/{base}.sx"
        out = os.path.join(elf_dir, base)
        rb = subprocess.run([gen2, "build-native", "--arch", arch, src, "-o", out], cwd=td, env=env, capture_output=True, text=True)
        if rb.returncode != 0:
            return (base, f"build failed: {rb.stderr.strip() or rb.stdout.strip()}")
        er = subprocess.run([out], cwd=td, capture_output=True, timeout=15)
        return (base, [er.returncode, base64.b64encode(er.stdout).decode()])

    locked_res = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as ex:
        for base, res in ex.map(build_and_run, bases):
            if isinstance(res, str):
                sys.stderr.write(f"FAIL [gen2 locked {base}]: {res}\n")
                sys.exit(1)
            locked_res[base] = res

    # Verify nested optionals, narrowing, defer isolation, recursive specialization, and allocator reclamation on sx_gen2.
    rule_dir = os.path.join(td, "rule_checks")
    os.makedirs(rule_dir, exist_ok=True)

    positive_cases = {
        "opt_hashmap": (
            '@import "modules/std.sx";\n'
            'state :: (entry: ?(?i64)) -> string {\n'
            '    if value := entry {\n'
            '        if value == null { return "null"; }\n'
            '        return "value";\n'
            '    }\n'
            '    return "absent";\n'
            '}\n'
            'main :: () {\n'
            '    map: HashMap(i64, ?i64);\n'
            '    defer map.deinit();\n'
            '    map.put(1, null);\n'
            '    map.put(2, 42);\n'
            '    print("{} {} {}\\n", state(map.get(1)), state(map.get(2)), state(map.get(3)));\n'
            '    item: ?i64 = null;\n'
            '    print("{} {}\\n", state(item as ?(?i64)), state(null));\n'
            '}\n',
            b"null value absent\nnull absent\n",
        ),
        "opt_const_run": (
            '@import "modules/std.sx";\n'
            'missing : ?i64 : null;\n'
            'entry : ?(?i64) : missing;\n'
            'stored : ?(?i64) = entry;\n'
            'absent : ?(?i64) : null;\n'
            'runPresent :: @run (entry != null and entry?! == null);\n'
            'runAbsent :: @run (absent == null);\n'
            'runOpt : ?(?i64) : @run {\n'
            '    m : ?i64 : null;\n'
            '    e : ?(?i64) : m;\n'
            '    return e;\n'
            '};\n'
            'main :: () {\n'
            '    lm : ?i64 : null;\n'
            '    le : ?(?i64) : lm;\n'
            '    print("{} {} {} {} {} {} {}\\n",\n'
            '        entry?! == null, stored?! == null, absent == null,\n'
            '        runPresent and runAbsent, runOpt != null and runOpt?! == null,\n'
            '        le?! == null, le != null and le == null);\n'
            '}\n',
            b"true true true true true true true\n",
        ),
        "opt_narrowed_nested": (
            '@import "modules/std.sx";\n'
            'branch :: (entry: ?(?i64)) -> i64 {\n'
            '    if entry != null {\n'
            '        eq := if entry == null then 1 else 0;\n'
            '        neq := if entry != null then 1 else 0;\n'
            '        return eq * 100 + neq * 10 + (entry ?? 5);\n'
            '    }\n'
            '    return -1;\n'
            '}\n'
            'guard :: (entry: ?(?i64)) -> i64 {\n'
            '    if entry == null { return -1; }\n'
            '    eq := if entry == null then 1 else 0;\n'
            '    neq := if entry != null then 1 else 0;\n'
            '    return eq * 100 + neq * 10 + (entry ?? 5);\n'
            '}\n'
            'innerValue :: (entry: ?(?i64)) -> i64 {\n'
            '    if entry == null { return -1; }\n'
            '    if entry == null { return 0; }\n'
            '    return entry + 1;\n'
            '}\n'
            'bindAndMatch :: (entry: ?(?i64)) -> i64 {\n'
            '    if entry == null { return -1; }\n'
            '    b : i64 = 9;\n'
            '    if v := entry { b = v; }\n'
            '    m := match entry {\n'
            '        case .some: |v| v;\n'
            '        case .none: 8;\n'
            '    };\n'
            '    return b * 10 + m;\n'
            '}\n'
            'summary :: () -> i64 {\n'
            '    missing: ?i64 = null;\n'
            '    present: ?i64 = 3;\n'
            '    stored_null: ?(?i64) = missing;\n'
            '    stored_val: ?(?i64) = present;\n'
            '    absent: ?(?i64) = null;\n'
            '    absent_ok: i64 = if branch(absent) == -1 and guard(absent) == -1 then 1 else 0;\n'
            '    return guard(stored_val) * 10000000000 + branch(stored_null) * 10000000 + branch(stored_val) * 10000 + guard(stored_null) * 10 + absent_ok;\n'
            '}\n'
            'COMPTIME :: @run summary();\n'
            'main :: () {\n'
            '    map: HashMap(i64, ?i64);\n'
            '    defer map.deinit();\n'
            '    map.put(1, null);\n'
            '    map.put(2, 3);\n'
            '    first := map.get(1);\n'
            '    second := map.get(2);\n'
            '    third := map.get(3);\n'
            '    print("{} {} {}\\n", branch(first), branch(second), branch(third));\n'
            '    print("{} {} {}\\n", guard(first), guard(second), guard(third));\n'
            '    print("{} {} {}\\n", innerValue(first), innerValue(second), innerValue(third));\n'
            '    print("{} {} {}\\n", bindAndMatch(first), bindAndMatch(second), bindAndMatch(third));\n'
            '    if first != null {\n'
            '        print("{} {} {}\\n", first == null, first != null, first ?? 5);\n'
            '    }\n'
            '    if second != null {\n'
            '        print("{} {} {}\\n", second == null, second != null, second ?? 5);\n'
            '    }\n'
            '    print("{} {}\\n", COMPTIME, summary());\n'
            '}\n',
            b"105 13 -1\n105 13 -1\n0 4 -1\n98 33 -1\ntrue false 5\nfalse true 3\n131050131051 131050131051\n",
        ),
        "opt_narrowed_single": (
            '@import "modules/std.sx";\n'
            'checkBranch :: (x: ?i64) -> i64 {\n'
            '    if x != null {\n'
            '        eq := if x == null then 1 else 0;\n'
            '        neq := if x != null then 1 else 0;\n'
            '        bv : i64 = 0;\n'
            '        if v := x { bv = v; }\n'
            '        return eq * 1000 + neq * 100 + (x ?? 7) * 10 + bv;\n'
            '    }\n'
            '    return -1;\n'
            '}\n'
            'checkGuard :: (x: ?i64) -> i64 {\n'
            '    if x == null { return -1; }\n'
            '    eq := if x == null then 1 else 0;\n'
            '    neq := if x != null then 1 else 0;\n'
            '    bv : i64 = 0;\n'
            '    if v := x { bv = v; }\n'
            '    return eq * 1000 + neq * 100 + (x ?? 7) * 10 + bv;\n'
            '}\n'
            'runSingle :: () -> i64 {\n'
            '    return checkBranch(4) * 1000 + checkGuard(4) + (if checkBranch(null) == -1 and checkGuard(null) == -1 then 1 else 0);\n'
            '}\n'
            'CT_SINGLE :: @run runSingle();\n'
            'main :: () {\n'
            '    x: ?i64 = 4;\n'
            '    m : i64 = 0;\n'
            '    if x != null {\n'
            '        m = match x { case 4: 40; else: 0; };\n'
            '    }\n'
            '    print("{} {} {} {}\\n", checkBranch(x), checkGuard(x), m, CT_SINGLE == runSingle());\n'
            '}\n',
            b"144 144 40 true\n",
        ),
        "opt_defer_narrowing": (
            '@import "modules/std.sx";\n'
            'checkSingle :: (x: ?i64, seen: *i64) -> i64 {\n'
            '    defer {\n'
            '        if v := x { seen.* += v; }\n'
            '    }\n'
            '    if x != null { return 1; }\n'
            '    return 0;\n'
            '}\n'
            'checkNested :: (e: ?(?i64), seen: *i64) -> i64 {\n'
            '    if e == null { return -1; }\n'
            '    defer {\n'
            '        if v := e { seen.* += v; }\n'
            '    }\n'
            '    if e != null { return e + 1; }\n'
            '    return 0;\n'
            '}\n'
            'main :: () {\n'
            '    a : i64 = 0;\n'
            '    r1 := checkSingle(7, *a);\n'
            '    r2 := checkSingle(null, *a);\n'
            '    b : i64 = 0;\n'
            '    present : ?i64 = 5;\n'
            '    missing : ?i64 = null;\n'
            '    r3 := checkNested(present, *b);\n'
            '    r4 := checkNested(missing, *b);\n'
            '    r5 := checkNested(null, *b);\n'
            '    print("{} {} {} | {} {} {} {}\\n", r1, r2, a, r3, r4, r5, b);\n'
            '}\n',
            b"1 0 7 | 6 0 -1 5\n",
        ),
        "opt_widen_generic": (
            '@import "modules/std.sx";\n'
            'some :: (x: $T) -> ?T { return x; }\n'
            'widen :: (x: ?i32) -> ?i64 { return x; }\n'
            'main :: () {\n'
            '    item: ?i64 = null;\n'
            '    wrapped := some(item);\n'
            '    a: ?i32 = null;\n'
            '    b: ?i32 = 42;\n'
            '    w1 := widen(a);\n'
            '    w2 := widen(b);\n'
            '    c1 := a as ?i64;\n'
            '    c2 := b as ?i64;\n'
            '    nCast := null as ?(?i64);\n'
            '    print("{} {} {} {} {} {} {}\\n",\n'
            '        wrapped != null, wrapped?! == null,\n'
            '        w1 == null, w2?!, c1 == null, c2?!, nCast == null);\n'
            '}\n',
            b"true true true 42 true 42 true\n",
        ),
        "rec_reuse": (
            '@import "modules/std.sx";\n'
            'walk :: (x: $T, steps: i64) -> i64 {\n'
            '    inline if T is pointer {\n'
            '        if steps == 0 { return x.*; }\n'
            '        return walk(x.*, steps - 1);\n'
            '    } else {\n'
            '        return walk(*x, steps);\n'
            '    }\n'
            '}\n'
            'main :: () { print("{}\\n", walk(42, 100)); }\n',
            b"42\n",
        ),
        "rec_independent": (
            '@import "modules/std.sx";\n'
            'Nest :: struct($T: Type) { inner: T; }\n'
            'g :: (x: $T, $n: i64) -> i64 {\n'
            '    inline if n == 0 { return 0; }\n'
            '    else { return 1 + g(Nest(T){ inner = x }, n - 1); }\n'
            '}\n'
            'f :: (x: $T, $n: i64) -> i64 {\n'
            '    inline if n == 0 { return g(0, 600); }\n'
            '    else { return 1 + f(Nest(T){ inner = x }, n - 1); }\n'
            '}\n'
            'main :: () { print("{}\\n", f(0, 600)); }\n',
            b"1200\n",
        ),
        "alloc_reclaim": (
            '@import "modules/std.sx";\n'
            '@import "modules/std/c.sx";\n'
            'readRssBytes :: () -> ?i64 {\n'
            '    fd := c.open("/proc/self/statm", 0);\n'
            '    if fd < 0 { return null; }\n'
            '    buf : [256]u8 = ---;\n'
            '    n := c.read(fd as c.Fd, *buf[0], 256);\n'
            '    c.close(fd as c.Fd);\n'
            '    if n <= 0 { return null; }\n'
            '    i : i64 = 0;\n'
            '    while i < n and buf[i] != \' \' { i += 1; }\n'
            '    while i < n and buf[i] == \' \' { i += 1; }\n'
            '    pages : i64 = 0;\n'
            '    digits : i64 = 0;\n'
            '    while i < n and buf[i] >= \'0\' and buf[i] <= \'9\' {\n'
            '        pages = pages * 10 + ((buf[i] - \'0\') as i64);\n'
            '        digits += 1;\n'
            '        i += 1;\n'
            '    }\n'
            '    if digits == 0 or pages <= 0 { return null; }\n'
            '    return pages * (c.getpagesize() as i64);\n'
            '}\n'
            'fillAndCheck :: (p: [*]u8, sz: i64, seed: u8) -> bool {\n'
            '    if sz >= 4096 {\n'
            '        off : i64 = 0;\n'
            '        while off < sz {\n'
            '            p[off] = (((seed as i64) + (off >> 12)) & 0xFF) as u8;\n'
            '            off += 4096;\n'
            '        }\n'
            '        off = 0;\n'
            '        while off < sz {\n'
            '            if p[off] != ((((seed as i64) + (off >> 12)) & 0xFF) as u8) { return false; }\n'
            '            off += 4096;\n'
            '        }\n'
            '    }\n'
            '    p[0] = seed;\n'
            '    if sz > 1 { p[sz - 1] = seed ^ 0x5A; }\n'
            '    if p[0] != seed { return false; }\n'
            '    if sz > 1 and p[sz - 1] != (seed ^ 0x5A) { return false; }\n'
            '    return true;\n'
            '}\n'
            'main :: () -> i32 {\n'
            '    c.free(null);\n'
            '    z := c.malloc(0);\n'
            '    if z == null or (@reinterpret(usize, z) & 15) != 0 { return 1; }\n'
            '    c.free(z);\n'
            '    r1 := c.malloc(64);\n'
            '    if r1 == null { return 1; }\n'
            '    c.free(r1);\n'
            '    r2 := c.malloc(64);\n'
            '    if r2 != r1 { return 1; }\n'
            '    c.free(r2);\n'
            '    if c.malloc(-1) != null { return 1; }\n'
            '    badAligns : [4]usize = .[0, 3, 4, 24];\n'
            '    bi : i64 = 0;\n'
            '    while bi < 4 {\n'
            '        out : *void = z;\n'
            '        if c.posix_memalign(*out, badAligns[bi], 64) != 22 or out != z { return 1; }\n'
            '        bi += 1;\n'
            '    }\n'
            '    {\n'
            '        out : *void = z;\n'
            '        if c.posix_memalign(*out, 64, 0xFFFFFFFFFFFFFFFF) != 12 or out != z { return 1; }\n'
            '    }\n'
            '    oddSizes : [9]i64 = .[1, 17, 31, 33, 65, 1000, 65535, 65536, 65537];\n'
            '    oi : i64 = 0;\n'
            '    while oi < 9 {\n'
            '        sz := oddSizes[oi];\n'
            '        p := c.malloc(sz);\n'
            '        if p == null or (@reinterpret(usize, p) & 15) != 0 { return 1; }\n'
            '        if !fillAndCheck(p as [*]u8, sz, ((oi * 17 + 9) & 0xFF) as u8) { return 1; }\n'
            '        c.free(p);\n'
            '        oi += 1;\n'
            '    }\n'
            '    smallSizes : [12]i64 = .[32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536];\n'
            '    smallPerClass : i64 = (128 * 1024 * 1024) / 12;\n'
            '    ring : [16]*void = ---;\n'
            '    ringSeeds : [16]u8 = ---;\n'
            '    ci : i64 = 0;\n'
            '    while ci < 12 {\n'
            '        sz := smallSizes[ci];\n'
            '        iters := smallPerClass / sz;\n'
            '        if iters < 32 { iters = 32; }\n'
            '        ri : i64 = 0;\n'
            '        while ri < 16 { ring[ri] = null; ringSeeds[ri] = 0; ri += 1; }\n'
            '        it : i64 = 0;\n'
            '        while it < iters {\n'
            '            slot := it & 15;\n'
            '            if ring[slot] != null {\n'
            '                old := ring[slot] as [*]u8;\n'
            '                s := ringSeeds[slot];\n'
            '                if old[0] != s or old[sz - 1] != (s ^ 0x5A) { return 2; }\n'
            '                c.free(ring[slot]);\n'
            '                ring[slot] = null;\n'
            '            }\n'
            '            p := c.malloc(sz);\n'
            '            if p == null or (@reinterpret(usize, p) & 15) != 0 { return 3; }\n'
            '            seed := ((it + ci * 7 + 1) & 0xFF) as u8;\n'
            '            if !fillAndCheck(p as [*]u8, sz, seed) { return 4; }\n'
            '            ring[slot] = p;\n'
            '            ringSeeds[slot] = seed;\n'
            '            it += 1;\n'
            '        }\n'
            '        ri = 0;\n'
            '        while ri < 16 {\n'
            '            if ring[ri] != null {\n'
            '                old := ring[ri] as [*]u8;\n'
            '                s := ringSeeds[ri];\n'
            '                if old[0] != s or old[sz - 1] != (s ^ 0x5A) { return 5; }\n'
            '                c.free(ring[ri]);\n'
            '                ring[ri] = null;\n'
            '            }\n'
            '            ri += 1;\n'
            '        }\n'
            '        ci += 1;\n'
            '    }\n'
            '    largeSizes : [5]i64 = .[131072, 262144, 524288, 1048576, 2097152];\n'
            '    li : i64 = 0;\n'
            '    while li < 5 {\n'
            '        sz := largeSizes[li];\n'
            '        iters := (32 * 1024 * 1024) / sz;\n'
            '        it : i64 = 0;\n'
            '        while it < iters {\n'
            '            p := c.malloc(sz);\n'
            '            if p == null or (@reinterpret(usize, p) & 15) != 0 { return 6; }\n'
            '            seed := ((it + li * 13 + 3) & 0xFF) as u8;\n'
            '            if !fillAndCheck(p as [*]u8, sz, seed) { return 7; }\n'
            '            c.free(p);\n'
            '            it += 1;\n'
            '        }\n'
            '        li += 1;\n'
            '    }\n'
            '    aligns : [5]usize = .[8, 16, 64, 4096, 65536];\n'
            '    ai : i64 = 0;\n'
            '    while ai < 5 {\n'
            '        al := aligns[ai];\n'
            '        sz : i64 = 65536;\n'
            '        it : i64 = 0;\n'
            '        while it < 64 {\n'
            '            out : *void = null;\n'
            '            if c.posix_memalign(*out, al, sz as usize) != 0 or out == null { return 8; }\n'
            '            wantAlign : usize = if al < 16 then 16 else al;\n'
            '            if (@reinterpret(usize, out) & (wantAlign - 1)) != 0 { return 9; }\n'
            '            seed := ((it + ai * 19 + 5) & 0xFF) as u8;\n'
            '            if !fillAndCheck(out as [*]u8, sz, seed) { return 10; }\n'
            '            c.free(out);\n'
            '            it += 1;\n'
            '        }\n'
            '        ai += 1;\n'
            '    }\n'
            '    rss := readRssBytes() ?? {\n'
            '        print("FAIL rss=null\\n");\n'
            '        return 11;\n'
            '    };\n'
            '    if rss > 16 * 1024 * 1024 {\n'
            '        print("FAIL rss={}\\n", rss);\n'
            '        return 11;\n'
            '    }\n'
            '    print("PASS\\n");\n'
            '    return 0;\n'
            '}\n',
            b"PASS\n",
        ),
    }

    for name, (src_text, exp_out) in positive_cases.items():
        sp = os.path.join(rule_dir, f"{name}.sx")
        op = os.path.join(rule_dir, name)
        with open(sp, "w") as f:
            f.write(src_text)
        rb = subprocess.run([gen2, "build-native", "--arch", arch, sp, "-o", op], cwd=td, env=env, capture_output=True, text=True)
        if rb.returncode != 0:
            sys.stderr.write(f"FAIL [gen2 {name} build]: rc={rb.returncode}\n{rb.stderr}{rb.stdout}\n")
            sys.exit(1)
        er = subprocess.run([op], cwd=td, capture_output=True, timeout=15)
        if er.returncode != 0 or er.stdout != exp_out:
            sys.stderr.write(f"FAIL [gen2 {name} run]: rc={er.returncode} out={er.stdout!r} exp={exp_out!r}\n")
            sys.exit(1)

    runaway_cases = {
        "rec_ptr": (
            "loop :: (x: $T) -> $R { return loop(*x); }\n"
            "main :: () -> i64 { return loop(0); }\n",
            "call to 'loop' exceeds the limit of 1024 nested recursive specializations",
        ),
        "rec_method": (
            "Box :: struct {\n"
            "    loop :: (self: *Box, x: $T) -> i64 { return self.loop(*x); }\n"
            "}\n"
            "main :: () -> i64 {\n"
            "    b: Box;\n"
            "    return b.loop(0);\n"
            "}\n",
            "call to 'loop' exceeds the limit of 1024 nested recursive specializations",
        ),
        "rec_pack": (
            "loop :: (..$items) -> i64 { return loop(..items, 2); }\n"
            "main :: () -> i64 { return loop(0); }\n",
            "call to 'loop' exceeds the limit of 1024 nested recursive specializations",
        ),
        "rec_local": (
            "id :: (x: $T) -> T { x }\n"
            "make :: ($f) -> $F {\n"
            "    loop :: (x: $T) -> $R {\n"
            "        next := make(loop);\n"
            "        return next(x);\n"
            "    }\n"
            "    return loop;\n"
            "}\n"
            "main :: () -> i64 { once := make(id); return once(0); }\n",
            "call to 'loop' exceeds the limit of 1024 nested recursive specializations",
        ),
        "rec_mutual": (
            "ping :: (x: $T) -> i64 { return pong(*x); }\n"
            "pong :: (x: $T) -> i64 { return ping(*x); }\n"
            "main :: () -> i64 { return ping(0); }\n",
            "exceeds the limit of 1024 nested recursive specializations",
        ),
    }

    runaway_secs = {}
    for name, (src_text, needle) in runaway_cases.items():
        sp = os.path.join(rule_dir, f"{name}.sx")
        op = os.path.join(rule_dir, name)
        with open(sp, "w") as f:
            f.write(src_text)
        started = time.monotonic()
        rb = subprocess.run([gen2, "build-native", "--arch", arch, sp, "-o", op], cwd=td, env=env, capture_output=True, text=True, timeout=60)
        runaway_secs[name] = time.monotonic() - started
        combined = rb.stderr + rb.stdout
        if rb.returncode == 0 or needle not in combined:
            sys.stderr.write(f"FAIL [gen2 {name}]: rc={rb.returncode} out={combined!r} (expected non-zero containing {needle!r})\n")
            sys.exit(1)

    print(json.dumps({
        "gen1_sha256": h1,
        "gen2_sha256": h2,
        "gen3_sha256": h3,
        "gen2_size": os.path.getsize(gen2),
        "compiler_file_count": len(comp_files),
        "ast_b64": ast_b64,
        "ll_b64": ll_b64,
        "locked_res": locked_res,
        "rule_pos_count": len(positive_cases),
        "rule_neg_count": len(runaway_cases),
        "runaway_secs": runaway_secs,
    }))
"""

# Bundle compiler/, library/, tests/selfhost_core_locked.txt, locked examples, and sx_gen1.
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tf:
    tf.add("compiler", arcname="compiler")
    tf.add("library", arcname="library")
    tf.add("tests/selfhost_core_locked.txt", arcname="tests/selfhost_core_locked.txt")
    for base in locked_bases:
        src = f"examples/basic/{base}.sx"
        tf.add(src, arcname=src)
        sub = f"examples/basic/{base}"
        if os.path.isdir(sub):
            tf.add(sub, arcname=sub)
    tf.add(os.path.join(work, "sx_gen1"), arcname="sx_gen1")

host_os = platform.system().lower()
cmd = ["python3", "-c", runner_py, arch, host_triple] if host_os == "linux" else ["limactl", "shell", vm, "--", "python3", "-c", runner_py, arch, host_triple]
proc = subprocess.run(cmd, input=buf.getvalue(), capture_output=True)
if proc.returncode != 0:
    sys.stderr.write(proc.stderr.decode(errors="replace"))
    sys.stderr.write(proc.stdout.decode(errors="replace"))
    sys.exit(proc.returncode)

payload = json.loads(proc.stdout.decode())

print(f"selfhost_fixedpoint: sx_gen1 sha256={payload['gen1_sha256']}")
print(f"selfhost_fixedpoint: sx_gen2 sha256={payload['gen2_sha256']} ({payload['gen2_size']} B)")
print(f"selfhost_fixedpoint: sx_gen3 sha256={payload['gen3_sha256']}")
print("selfhost_fixedpoint: BIT-IDENTICAL FIXED POINT (gen1 == gen2 == gen3, zero libc)")

got_ast = base64.b64decode(payload["ast_b64"])
if got_ast != prod_ast_bytes:
    print(f"FAIL [gen2 sx-parse AST]: got {len(got_ast)} B, expected {len(prod_ast_bytes)} B", file=sys.stderr)
    sys.exit(1)
print(f"selfhost_fixedpoint: sx_gen2 compiled boot_lint ({payload['compiler_file_count']} files + reject OK), sx-parse (AST {len(got_ast)} B exact), sx-native, sx-llvm")

ll_bytes = base64.b64decode(payload["ll_b64"])
ll_out = os.path.join(work, "driver_gen2.ll")
with open(ll_out, "wb") as f:
    f.write(ll_bytes)
print(f"selfhost_fixedpoint: sx_gen2 emit-ll ({host_triple}) -> {len(ll_bytes)} B")

locked_res = payload["locked_res"]
failed = 0
for base in locked_bases:
    got_rc, got_b64 = locked_res[base]
    got_out = base64.b64decode(got_b64)
    exp_rc, exp_b64 = oracle_results[base]
    exp_out = base64.b64decode(exp_b64)
    if got_rc != exp_rc or got_out != exp_out:
        failed += 1
        print(f"FAIL [gen2 locked/{base}]: got=({got_rc}, {got_out[:60]!r}) exp=({exp_rc}, {exp_out[:60]!r})", file=sys.stderr)
if failed:
    sys.exit(1)
print(f"selfhost_fixedpoint: sx_gen2 locked core parity {len(locked_bases)}/{len(locked_bases)} exact pass vs production oracle")
print(f"selfhost_fixedpoint: sx_gen2 rule + allocator checks OK ({payload['rule_pos_count']} pass, {payload['rule_neg_count']} reject)")
print("selfhost_fixedpoint: sx_gen2 runaway rejection times: " + ", ".join(f"{name} {secs:.2f} s" for name, secs in payload["runaway_secs"].items()))
PY

# 5. Build sx_gen2's emitted LLVM 22 IR and the error return-trace runtime with clang -O2 into an
#    optimized compiler binary and verify it compiles compiler/driver/main.sx bit-identically to
#    sx_gen1 and runs --backend llvm.
OPT_CMD=("$CLANG_BIN" -Wno-override-module -O2 "$WORK/driver_gen2.ll" "$ROOT/library/vendors/sx_trace_runtime/sx_trace.c" -o "$WORK/sx_boot_opt")
if [ -n "$CLANG_LDFLAGS" ]; then
    OPT_CMD+=($CLANG_LDFLAGS)
fi
"${OPT_CMD[@]}"
"$WORK/sx_boot_opt" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx_from_opt"
if ! cmp -s "$WORK/sx_gen1" "$WORK/sx_from_opt"; then
    echo "FAIL [sx_boot_opt]: native output diverged from sx_gen1" >&2
    exit 1
fi
CLANG="$CLANG_BIN" "$WORK/sx_boot_opt" build --backend llvm --opt 2 examples/basic/0010-basic-basic.sx -o "$WORK/llvm_smoke"
set +e
"$WORK/llvm_smoke" > "$WORK/llvm_smoke.out"
llvm_rc=$?
"$ORACLE_DIR/0010-basic-basic" > "$WORK/oracle_smoke.out"
oracle_rc=$?
set -e
if [ "$llvm_rc" -ne "$oracle_rc" ] || ! cmp -s "$WORK/llvm_smoke.out" "$WORK/oracle_smoke.out"; then
    echo "FAIL [sx_boot_opt --backend llvm]: rc=$llvm_rc vs oracle=$oracle_rc on 0010-basic-basic" >&2
    exit 1
fi
cat > "$WORK/nested_opt_llvm.sx" << 'EOF'
@import "modules/std.sx";

missing : ?i64 : null;
entry : ?(?i64) : missing;
stored : ?(?i64) = entry;

state :: (v: ?(?i64)) -> string {
    if inner := v {
        if inner == null { return "null"; }
        return "value";
    }
    return "absent";
}

narrowed :: (e: ?(?i64)) -> i64 {
    if e == null { return -1; }
    eq := if e == null then 1 else 0;
    return eq * 10 + (e ?? 5);
}

main :: () {
    map: HashMap(i64, ?i64);
    defer map.deinit();
    map.put(1, null);
    map.put(2, 42);
    print("{} {} {} {} {} {} {}\n",
        state(map.get(1)), state(map.get(2)), state(map.get(3)),
        entry?! == null, stored?! == null,
        narrowed(map.get(1)), narrowed(map.get(2)));
}
EOF
CLANG="$CLANG_BIN" "$WORK/sx_boot_opt" build --backend llvm --opt 2 "$WORK/nested_opt_llvm.sx" -o "$WORK/nested_opt_llvm"
nested_opt_out="$("$WORK/nested_opt_llvm")"
if [ "$nested_opt_out" != "null value absent true true 15 42" ]; then
    echo "FAIL [sx_boot_opt --backend llvm nested optionals]: got '$nested_opt_out'" >&2
    exit 1
fi
cat > "$WORK/sub64_int_llvm.sx" << 'EOF'
@import "modules/std.sx";

main :: () {
    s63 : @int(63, .signed) = -5;
    u63 : @int(63, .unsigned) = 4611686018427387903;
    s40 : @int(40, .signed) = -123456789012;
    u40 : @int(40, .unsigned) = 1099511627775;
    formatted := format("{} {} {} {}", s63, u63, s40, u40);
    print("{} {} {} {} | {}\n", s63, u63, s40, u40, formatted);
}
EOF
CLANG="$CLANG_BIN" "$WORK/sx_boot_opt" build --backend llvm --opt 2 "$WORK/sub64_int_llvm.sx" -o "$WORK/sub64_int_llvm"
sub64_int_out="$("$WORK/sub64_int_llvm")"
if [ "$sub64_int_out" != "-5 4611686018427387903 -123456789012 1099511627775 | -5 4611686018427387903 -123456789012 1099511627775" ]; then
    echo "FAIL [sx_boot_opt --backend llvm sub64 ints]: got '$sub64_int_out'" >&2
    exit 1
fi
echo "selfhost_fixedpoint: LLVM 22 clang -O2 built working sx_boot_opt ($(wc -c < "$WORK/sx_boot_opt" | tr -d ' ') B, native bit-identical + --backend llvm --opt 2 OK)"
echo "selfhost_fixedpoint: ALL GATES PASSED"
