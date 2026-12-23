#!/bin/bash
# Usage: bash tests/selfhost_core_parity.sh
# On a host that is not Linux, SX_ARM64_VM names the Linux ARM64 Lima VM that runs
# the programs. The VM mounts the checkout at its physical path: a program runs in it.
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

sx_build compiler/boot_lint.sx "$WORK/boot_lint"
"$WORK/boot_lint" \
    compiler/imports.sx \
    compiler/diagnostic.sx \
    compiler/ir/*.sx \
    compiler/sema/*.sx \
    compiler/driver/*.sx
echo "selfhost_core_parity: boot_lint OK"

sx_build compiler/driver/main.sx "$WORK/sx-boot"
echo "selfhost_core_parity: built sx-boot"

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
    ir1 = os.path.join(ir_dir, f"{base}.1.sir")
    ir2 = os.path.join(ir_dir, f"{base}.2.sir")
    elf = os.path.join(elf_dir, f"{base}{sfx}")

    r = subprocess.run([sx_bin, "build", src, "-o", oracle_bin, "--opt", "0"], capture_output=True, text=True)
    if r.returncode != 0:
        return (base, f"oracle build failed: {r.stderr.strip() or r.stdout.strip()}")

    r1 = subprocess.run([sx_boot, "ir-bin", "--arch", arch, src, "-o", ir1], capture_output=True, text=True)
    if r1.returncode != 0:
        return (base, f"ir-bin run 1 failed: {r1.stderr.strip()}")
    r2 = subprocess.run([sx_boot, "ir-bin", "--arch", arch, src, "-o", ir2], capture_output=True, text=True)
    if r2.returncode != 0:
        return (base, f"ir-bin run 2 failed: {r2.stderr.strip()}")
    if open(ir1, "rb").read() != open(ir2, "rb").read():
        return (base, "SIR output differed across runs")

    rb = subprocess.run([sx_boot, "build-native", "--arch", arch, src, "-o", elf, "--opt", "0"], capture_output=True, text=True)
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

print(f"selfhost_core_parity: compiled {len(bases)}/{len(bases)} locked examples (deterministic SIR + static ELF64)")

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

"$WORK/sx-boot" build-native --arch x86_64 examples/basic/0010-basic-basic.sx -o "$WORK/probe.x86_64"
x86_info="$(file "$WORK/probe.x86_64")"
if [[ "$x86_info" != *"x86-64"* ]] || [[ "$x86_info" != *"statically linked"* ]]; then
    echo "FAIL [x86_64 emit] expected statically linked x86-64 ELF64, got: $x86_info" >&2
    exit 1
fi
echo "selfhost_core_parity: x86_64 static ELF64 emission OK"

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
"$WORK/sx-boot" ir-bin --arch "$ARCH" "$MULTI/main.sx" -o "$MULTI/1.sir"
"$WORK/sx-boot" ir-bin --arch "$ARCH" "$MULTI/main.sx" -o "$MULTI/2.sir"
if ! cmp -s "$MULTI/1.sir" "$MULTI/2.sir"; then
    echo "FAIL [multi_import determinism]: SIR output differed across runs" >&2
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

REJECT_COUNT=0
check_reject() {
    local label="$1" src="$2" needle="$3"
    local out="" rc=0
    set +e
    out="$("$WORK/sx-boot" ir-bin --arch "$ARCH" "$src" -o "$NEG/$label.sir" 2>&1)"
    rc=$?
    set -e
    if [[ "$out" == "error: "* ]]; then
        # Normalize locations for line/column checks, preserving errors without a source span.
        out="$(awk '
            /^error: / { if (msg != "") print msg; msg=$0 }
            /^  --> / && msg != "" { print substr($0,7) ": " msg; msg="" }
            END { if (msg != "") print msg }
        ' <<< "$out")"
    fi
    if [ "$rc" -eq 0 ] || [[ "$out" != *"$needle"* ]]; then
        echo "FAIL [reject/$label]: rc=$rc out=$out (expected non-zero containing '$needle')" >&2
        exit 1
    fi
    REJECT_COUNT=$((REJECT_COUNT + 1))
}

check_reject "undef_ident"      "$NEG/undef_ident.sx"      ":3:12: error: unresolved 'doesNotExist' (in $NEG/undef_ident.sx fn main)"
check_reject "type_mismatch"    "$NEG/type_mismatch.sx"    ":3:15: error: cannot initialize 'x' of type 'i32' with a value of type 'string'"
check_reject "wrong_arity_few"  "$NEG/wrong_arity_few.sx"  "missing required argument"
check_reject "wrong_arity_many" "$NEG/wrong_arity_many.sx" "too many arguments"
echo "selfhost_core_parity: negative checks ($REJECT_COUNT/$REJECT_COUNT) OK"

REJECT_COUNT=0
cat > "$NEG/caller_i64_no_import.sx" << 'EOF'
f :: (s: i64 = @caller) -> i64 { s + 7 }
main :: () -> i32 { return f() as i32; }
EOF

mkdir -p "$NEG/c_int_shadow"
cat > "$NEG/c_int_shadow/a.sx" << 'EOF'
c_int :: struct { x: i64; }
P :: []c_int;
EOF
cat > "$NEG/c_int_shadow/b.sx" << 'EOF'
c_int :: struct { y: i32; z: i32; }
P :: []c_int;
mk :: () -> P { return .[]; }
EOF
cat > "$NEG/c_int_shadow/main.sx" << 'EOF'
@import "modules/std.sx";
@import "a.sx";
@import "b.sx";
main :: () -> i32 {
    s : P = mk();
    print("{}\n", s.len);
    0
}
EOF

cat > "$NEG/cvar_indirect_arity.sx" << 'EOF'
@import "modules/std.sx";
Probe :: (i32, i32, ...) -> i64 @abi(.c);
callee :: (a: i32, b: i32, ...) -> i64 @abi(.c) { (a + b) as i64 }
main :: () -> i32 {
    through : Probe = callee;
    _ = through(1);
    0
}
EOF

cat > "$NEG/cvar_indirect_valist_escape.sx" << 'EOF'
@import "modules/std.sx";
Printf :: ([*:0]u8, ...) -> i32 @abi(.c);
printf :: (fmt: [*:0]u8, ...) -> i32 @extern();
bad :: (n: i32, ...) -> i64 @abi(.c) {
    ap : @VaList = ---;
    @vaStart(*ap);
    p : Printf = printf;
    _ = p("%p\n", *ap);
    @vaEnd(*ap);
    0
}
main :: () -> i32 { _ = bad(0); 0 }
EOF

cat > "$NEG/cvar_indirect_slice_tail.sx" << 'EOF'
@import "modules/std.sx";
Printf :: ([*:0]u8, ...) -> i32 @abi(.c);
printf :: (fmt: [*:0]u8, ...) -> i32 @extern();
main :: () -> i32 {
    p : Printf = printf;
    s : []u8 = "hi";
    _ = p("%s\n", s);
    0
}
EOF

cat > "$NEG/cvar_indirect_default_fn_tail.sx" << 'EOF'
@import "modules/std.sx";
Printf :: ([*:0]u8, ...) -> i32 @abi(.c);
printf :: (fmt: [*:0]u8, ...) -> i32 @extern();
helper :: (x: i64) -> i64 { x }
main :: () -> i32 {
    p : Printf = printf;
    f : (i64) -> i64 = helper;
    _ = p("%p\n", f);
    0
}
EOF

cat > "$NEG/bare_slot_capturing_lambda.sx" << 'EOF'
@import "modules/std.sx";
take :: (f: (i64) -> i64) -> i64 { f(1) }
main :: () -> i32 {
    k := 5;
    _ = take(|x: i64|_{ k } -> i64 x + k);
    0
}
EOF

cat > "$NEG/bare_slot_failable_lambda.sx" << 'EOF'
@import "modules/std.sx";
E :: error { Fail; }
take :: (f: (i64) -> i64) -> i64 { f(1) }
main :: () -> i32 {
    _ = take(|x: i64| -> (i64, !E) { if x == 0 { raise .Fail; } x });
    0
}
EOF

cat > "$NEG/opt_bare_fn_unannot_lambda.sx" << 'EOF'
@import "modules/std.sx";
applyOpt :: (f: ?(i64) -> i64) -> i64 {
    if cb := f { return cb(6); }
    0
}
main :: () -> i32 {
    _ = applyOpt(|x| x * 3);
    0
}
EOF

cat > "$NEG/box_labeled_mismatch.sx" << 'EOF'
@import "modules/std.sx";
Labeled :: interface { label :: (self: *Self) -> string; }
Box :: struct($T: Type) { v: T; }
impl Labeled for Box($T) { label :: (self: *Box(T)) -> T { self.v } }
main :: () -> i32 {
    b := Box(i64){ v = 1 };
    m : Labeled = *b;
    print("{}\n", m.label());
    0
}
EOF

cat > "$NEG/plain_tail_void.sx" << 'EOF'
@import "modules/std.sx";
View :: interface { area :: (self: *Self) -> i64; }
Widget :: struct { n: i64; }
impl View for Widget { area :: (self: *Widget) { self.n } }
main :: () -> i32 {
    w := Widget{ n = 4 };
    v := w as View;
    print("{}\n", v.area());
    0
}
EOF

cat > "$NEG/unannotated_anon_return.sx" << 'EOF'
@import "modules/std.sx";
View :: interface { area :: (self: *Self) -> i64; }
W :: struct { n: i64; }
pick :: (k: i64) -> string { return "s"; }
impl View for W { area :: (self: *W) { m := .{ a = pick(1) }; return m.a; } }
main :: () -> i32 { w := W{ n = 4 }; x := w as View; print("{}\n", x.area()); 0 }
EOF

cat > "$NEG/dead_inline_if_void_return.sx" << 'EOF'
@import "modules/std.sx";
View :: interface { area :: (self: *Self) -> i64; }
W :: struct { n: i64; }
pick :: (k: i64) -> string { return "s"; }
impl View for W { area :: (self: *W) { inline if false { m := .{ a = pick(1) }; return m.a; } } }
main :: () -> i32 { w := W{ n = 4 }; x := w as View; print("{}\n", x.area()); 0 }
EOF

cat > "$NEG/box_take_param_mismatch.sx" << 'EOF'
@import "modules/std.sx";
Take :: interface { take :: (self: *Self, x: string) -> i64; }
Box :: struct($T: Type) { v: T; }
impl Take for Box($T) { take :: (self: *Box(T), x: T) -> i64 { 1 } }
main :: () -> i32 {
    b := Box(i64){ v = 1 };
    t : Take = *b;
    print("{}\n", t.take("a"));
    0
}
EOF

cat > "$NEG/pack_non_conform.sx" << 'EOF'
@import "modules/std.sx";
Show :: constraint {
    show :: (self: *Self) -> i64;
}
Box :: struct { v: i64; }
impl Show for Box {
    show :: (self: *Box) -> i64 { self.v }
}
Naked :: struct { x: i64; }
howmany :: (..$xs/Show) -> i64 { xs.len }
main :: () -> i32 {
    a := Box{ v = 1 };
    n := Naked{ x = 2 };
    print("{}\n", howmany(a, n));
    0
}
EOF

cat > "$NEG/alias_ordered_spread.sx" << 'EOF'
@import "modules/std.sx";
m :: scope {
    s :: scope {
        g :: () -> i64 { return 5; }
    }
}
A :: s;
..m;
..A;
main :: () -> i32 {
    print("{}\n", g());
    0
}
EOF

cat > "$NEG/qualified_alias_before_spread.sx" << 'EOF'
@import "modules/std.sx";
m :: scope {
    n :: scope {
        g :: () -> i64 { return 5; }
    }
}
N :: n.g;
..m;
main :: () -> i32 {
    print("{}\n", N());
    0
}
EOF

cat > "$NEG/root_cwd_err.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    return missing_root_cwd_ident;
}
EOF

cat > "$NEG/init_formation_mismatch.sx" << 'EOF'
@import "modules/std.sx";
Plain :: struct { text: string = ""; }
Box :: struct { v: i64 = 0; }
take :: (v: $I/@Init(Box)) {
    slot: Box = ---;
    v.write(*slot);
}
main :: () -> i32 {
    take(Plain{ text = "x" });
    0
}
EOF

cat > "$NEG/init_formation_nested_anon_mismatch.sx" << 'EOF'
@import "modules/std.sx";
take :: (v: $I/@Init(struct { a: i64; b: i64; })) {
    slot : struct { a: i64; b: i64; } = .{ a = 0, b = 0 };
    v.write(*slot);
}
main :: () -> i32 {
    p := .{ a = 1, b = "hi" };
    take(p);
    0
}
EOF

cat > "$NEG/pack_elem_field_read.sx" << 'EOF'
@import "modules/std.sx";
Show :: constraint { show :: (self: *Self) -> i64; }
IntBox :: struct { v: i64 = 5; }
impl Show for IntBox { show :: (self: *IntBox) -> i64 { self.v } }
leak :: (..$xs/Show) -> i64 { xs[0].v }
main :: () -> i32 { _ = leak(IntBox{}); 0 }
EOF

cat > "$NEG/pack_capture_field_read.sx" << 'EOF'
@import "modules/std.sx";
Show :: constraint { show :: (self: *Self) -> i64; }
IntBox :: struct { v: i64 = 5; }
impl Show for IntBox { show :: (self: *IntBox) -> i64 { self.v } }
leak :: (..$xs/Show) -> i64 {
    sum : i64 = 0;
    inline for x in xs { sum += x.v; }
    sum
}
main :: () -> i32 { _ = leak(IntBox{}); 0 }
EOF

cat > "$NEG/pack_elem_field_assign.sx" << 'EOF'
@import "modules/std.sx";
Show :: constraint { show :: (self: *Self) -> i64; }
IntBox :: struct { v: i64 = 5; }
impl Show for IntBox { show :: (self: *IntBox) -> i64 { self.v } }
mutate :: (..$xs/Show) { xs[0].v = 3; }
main :: () -> i32 { mutate(IntBox{}); 0 }
EOF

cat > "$NEG/defer_reassigned_proof.sx" << 'EOF'
@import "modules/std.sx";
use :: (s: string) { _ = s; }
pick :: (k: i64) -> ?string { if k == 0 { return null; } return "ok"; }
f :: (a: ?string) {
    if a == null { return; }
    defer use(a);
    a = pick(0);
}
main :: () -> i32 { f("hi"); 0 }
EOF

cat > "$NEG/nested_opt_variant_brace.sx" << 'EOF'
@import "modules/std.sx";
Sh :: enum { none; at: i64; }
main :: () -> i32 {
    oo : ?(?Sh) = .at{ 6 };
    _ = oo;
    0
}
EOF

{
    cat << 'EOF'
@import "modules/std.sx";
Color :: enum { Red; Green; }
S40 :: struct { c: Color; }
EOF
    for i in $(seq 39 -1 0); do
        echo "S${i} :: struct { v: S$((i + 1)); }"
    done
    cat << 'EOF'
main :: () -> i32 { x : S0; _ = x; 0 }
EOF
} > "$NEG/defaultless_deep.sx"

cat > "$NEG/defaultless_openset.sx" << 'EOF'
@import "modules/std.sx";
Event :: @OpenSet(.{ max = 16 }) {}
Ping :: @OpenVariant(Event) { v: i64; }
main :: () -> i32 { e : Event; _ = e; 0 }
EOF

cat > "$NEG/defaultless_cursor_bound.sx" << 'EOF'
@import "modules/std.sx";
need :: ($T: Type/Default) -> i64 { 1 }
main :: () -> i32 { _ = need(@VaList); 0 }
EOF

cat > "$NEG/defaultless_omitted_field.sx" << 'EOF'
@import "modules/std.sx";
Color :: enum { Red; Green; }
H :: struct { c: Color; k: i64; }
g : H = .{ k = 3 };
main :: () { print("{}\n", g.k); }
EOF

cat > "$NEG/defaultless_omitted_const_field.sx" << 'EOF'
@import "modules/std.sx";
Color :: enum { Red; Green; }
H :: struct { c: Color; k: i64; }
bval := 3;
c : H : .{ k = bval };
main :: () { print("{}\n", c.k); }
EOF

cat > "$NEG/defaultless_omitted_jux_nested.sx" << 'EOF'
@import "modules/std.sx";
Color :: enum { Red; Green; }
Inner :: struct { c: Color; }
Outer :: struct { inner: Inner; k: i64; }
g : Outer = Outer{ k = 3 };
main :: () { print("{}\n", g.k); }
EOF

cat > "$NEG/field_default_sizeof_deep_chain.sx" << 'EOF'
@import "modules/std.sx";
@context.extend depthN: i64 = 4;
Container :: struct {
    n := shared + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1;
}
shared := context.depthN;
buf : [@sizeOf(Container)]u8 = ---;
main :: () { print("{}\n", @sizeOf(Container)); }
EOF

cat > "$NEG/field_default_sizeof_if_field.sx" << 'EOF'
@import "modules/std.sx";
@context.extend depthN: i64 = 4;
Container :: struct {
    n := if true then shared else 0;
}
shared := context.depthN;
buf : [@sizeOf(Container)]u8 = ---;
main :: () { print("{}\n", @sizeOf(Container)); }
EOF

cat > "$NEG/field_default_sizeof_if_global.sx" << 'EOF'
@import "modules/std.sx";
@context.extend depthN: i64 = 4;
Container :: struct {
    n := shared;
}
shared := if true then context.depthN else 0;
buf : [@sizeOf(Container)]u8 = ---;
main :: () { print("{}\n", @sizeOf(Container)); }
EOF

cat > "$NEG/field_default_sizeof_before_global.sx" << 'EOF'
@import "modules/std.sx";
S :: struct { n := bval; }
buf : [@sizeOf(S)]u8 = ---;
bval := 3;
main :: () { print("{}\n", @sizeOf(S)); }
EOF

cat > "$NEG/capture_range_idx.sx" << 'EOF'
main :: () -> i32 {
    xs : [3]i64 = .[10, 20, 30];
    for v, i in xs, 0.. { i = 99; }
    0
}
EOF

cat > "$NEG/capture_ptr_field_autoderef.sx" << 'EOF'
Cell :: struct { n: i64 = 0; }
Holder :: struct { p: *Cell; }
main :: () -> i32 {
    cell : Cell = .{ n = 1 };
    holders : [1]Holder = .[.{ p = *cell }];
    for h in holders { h.p.n = 7; }
    0
}
EOF

cat > "$NEG/capture_addr_member.sx" << 'EOF'
Item :: struct { n: i64 = 0; }
takes :: (p: *i64) {}
main :: () -> i32 {
    items : [1]Item = .[.{ n = 1 }];
    for e in items { takes(*e.n); }
    0
}
EOF

cat > "$NEG/capture_autoref_member.sx" << 'EOF'
Item :: struct { n: i64 = 0; }
takes :: (p: *i64) {}
main :: () -> i32 {
    items : [1]Item = .[.{ n = 1 }];
    for e in items { takes(e.n); }
    0
}
EOF

cat > "$NEG/capture_autoref_scalar.sx" << 'EOF'
takes :: (p: *i64) { p.* += 5; }
main :: () -> i32 {
    xs : [2]i64 = .[1, 2];
    for e in xs { takes(e); }
    0
}
EOF

cat > "$NEG/capture_pack_member.sx" << 'EOF'
Item :: struct { v: i64 = 0; }
f :: (..$xs/Item) { inline for x in xs { x.v = 3; } }
main :: () -> i32 { f(.{ v = 1 }); 0 }
EOF

cat > "$NEG/capture_pack_compound.sx" << 'EOF'
Item :: struct { v: i64 = 0; }
f :: (..$xs/Item) { inline for x in xs { x.v += 1; } }
main :: () -> i32 { f(.{ v = 1 }); 0 }
EOF

cat > "$NEG/capture_pack_addr.sx" << 'EOF'
Item :: struct { v: i64 = 0; }
f :: (..$xs/Item) { inline for x in xs { p := *x.v; _ = p; } }
main :: () -> i32 { f(.{ v = 1 }); 0 }
EOF

cat > "$NEG/capture_pack_autoref.sx" << 'EOF'
Item :: struct { v: i64 = 0; }
takes :: (p: *i64) {}
f :: (..$xs/Item) { inline for x in xs { takes(x.v); } }
main :: () -> i32 { f(.{ v = 1 }); 0 }
EOF

cat > "$NEG/capture_match_payload.sx" << 'EOF'
Shape :: enum { box: i64; none; }
main :: () -> i32 {
    s : Shape = .box(3);
    match s { case .box: |b| { b = 4; } case .none: {} }
    0
}
EOF

cat > "$NEG/capture_catch_err.sx" << 'EOF'
E :: error { Bad; Empty }
must :: (n: i32) -> !E { if n == 0 { raise .Empty; } return; }
main :: () -> i32 {
    must(0) catch |e| { e = .Bad; };
    0
}
EOF

cat > "$NEG/capture_reflected_member.sx" << 'EOF'
@import "modules/std.sx";
S :: struct { a: i64; }
main :: () -> i32 {
    inline for f in @typeInfo(S).struct.fields { f.name = "x"; }
    0
}
EOF

cat > "$NEG/capture_by_ref_direct.sx" << 'EOF'
main :: () -> i32 {
    xs : [2]i64 = .[1, 2];
    for *x in xs { x = 9; }
    0
}
EOF

cat > "$NEG/optional_multi_return_value.sx" << 'EOF'
@import "modules/std.sx";
main :: () { x : ?(i64, bool) = null; if x == null { print("null\n"); } }
EOF

cat > "$NEG/optional_multi_return_channel.sx" << 'EOF'
@import "modules/std.sx";
pair :: (k: i64) -> ?(i64, bool, !) { if k == 0 { return null; } return .{ k, true }; }
main :: () { r := pair(3); if r == null { print("null\n"); } }
EOF

check_reject "reserved_name"       "examples/types/0125-types-type-named-var-rejected.sx"            "reserved type name"
check_reject "unknown_gen_field"   "examples/types/0171-types-undeclared-type-in-generic-struct-field.sx" ":12:10: error: unknown type 'MissingType'"
check_reject "enum_variant_assign" "examples/types/0185-types-payload-enum-member-assign-rejected.sx" "cannot assign directly to enum variant payload"
check_reject "char_out_of_range"   "examples/types/0220-types-char-out-of-range.sx"                  "char literal '🦀' (value 129408) does not fit in u8 (range 0..255)"
check_reject "unhandled_failable"  "examples/types/2764-types-checked-cast-unhandled-error.sx"       ":5:10: error: a failable expression needs an error-path marker: \`try\`, \`catch\`, a destructure binding, or a forwarded call"
check_reject "variadic_non_slice"  "examples/diagnostics/named-variadic-refuses-a-non-slice-type.sx" ":3:13: error: a variadic's type must be a slice"
check_reject "struct_const_cycle"  "examples/diagnostics/struct-constant-defined-by-itself-is-refused.sx" "constant 'S.K' depends on itself"
check_reject "mod_const_cycle"     "examples/diagnostics/2747-diagnostics-module-constant-value-cycle.sx" "constant 'Plain' depends on itself"
check_reject "receiver_alias_cycle" "examples/diagnostics/alias-cycle-through-a-method-receiver-is-refused.sx" "alias cycle"
check_reject "mod_struct_cycle"    "examples/diagnostics/module-and-struct-constant-cycle-is-refused.sx" "constant 'M' depends on itself"
check_reject "dup_top_decl"        "examples/modules/2788-modules-scope-duplicate.sx"                "duplicate top-level declaration"
check_reject "ambig_member"        "examples/modules/2787-modules-scope-member-ambiguity.sx"         "ambiguous"
check_reject "caller_i64_no_import" "$NEG/caller_i64_no_import.sx"                                   ":2:28: error: cannot coerce a value of type '@SourceSite' to 'i64': no implicit conversion applies"
check_reject "c_int_shadow_ambig"  "$NEG/c_int_shadow/main.sx"                                       "ambiguous"
check_reject "dir_file_ambiguous"  "examples/diagnostics/1158-diagnostics-import-dir-file-ambiguous.sx" "ambiguous import"
check_reject "multi_return_name_invalid" "examples/types/0214-types-multi-return-name-invalid.sx" "does not name any return slot"
check_reject "optional_multi_return_list" "examples/types/optional-multi-return-takes-no-return-list.sx" "this function returns a single value, but a list of 2 was given"
check_reject "optional_multi_return_value" "$NEG/optional_multi_return_value.sx" "bare-paren multi-return type is only valid as a function return type"
check_reject "optional_multi_return_channel" "$NEG/optional_multi_return_channel.sx" "an optional multi-return takes no error channel"
check_reject "unterm_array_init_many_ptr" "examples/types/unterminated-array-initializer-to-many-pointer-rejected.sx" ":5:18: error: cannot initialize 'r' of type '[*]i64' with a value of type '[4]i64'"
check_reject "cvar_indirect_arity" "$NEG/cvar_indirect_arity.sx" "'through' expects at least 2 arguments, but 1 was given"
check_reject "cvar_indirect_valist_escape" "$NEG/cvar_indirect_valist_escape.sx" "cannot cross a C-variadic tail as '*@VaList'"
check_reject "cvar_indirect_slice_tail" "$NEG/cvar_indirect_slice_tail.sx" "cannot cross a C-variadic tail; use a C ABI integer, 'f64', a pointer, or an '@abi(.c)' function value"
check_reject "cvar_indirect_default_fn_tail" "$NEG/cvar_indirect_default_fn_tail.sx" "cannot cross a C-variadic tail; use a C ABI integer, 'f64', a pointer, or an '@abi(.c)' function value"
check_reject "bare_slot_capturing_lambda" "$NEG/bare_slot_capturing_lambda.sx" "a capturing closure cannot be passed as a bare function pointer"
check_reject "bare_slot_failable_lambda" "$NEG/bare_slot_failable_lambda.sx" "failable closure cannot be assigned to a non-failable function-type slot; extern code can't observe the error channel — handle the error in a wrapper closure that absorbs it"
check_reject "opt_bare_fn_unannot_lambda" "$NEG/opt_bare_fn_unannot_lambda.sx" "cannot infer type of lambda parameter 'x'; annotate it or use the lambda where a closure type is expected"
check_reject "empty_impl_missing"  "examples/protocols/0885-protocols-nominal-empty-impl-no-cross-adoption.sx" "provides method 'value'"
check_reject "no_impl_erasure"     "examples/diagnostics/1197-diagnostics-protocol-erasure-no-impl.sx" "provides method 'speak'"
check_reject "empty_generic_impl"  "examples/protocols/erasure-of-incomplete-generic-impl-names-missing-method.sx" "provides method 'name'"
check_reject "callable_sig_mismatch" "examples/errors/callable-impl-call-signature-mismatch.sx" "'call' is '(string) -> i64', and the impl head is '(i64) -> i64'"
check_reject "box_labeled_mismatch" "$NEG/box_labeled_mismatch.sx" "return type: required 'string', impl 'i64'"
check_reject "plain_tail_void"     "$NEG/plain_tail_void.sx" "mismatched return type"
check_reject "return_binder_anon_mismatch" "examples/protocols/erasure-refuses-return-binder-mismatch-from-anon-local.sx" ":10:10: error: 'W' does not implement interface 'View': method 'area' has a mismatched signature — return type: required 'i64', impl 'string'"
check_reject "unannotated_anon_return" "$NEG/unannotated_anon_return.sx" ":6:43: error: 'W' does not implement interface 'View': method 'area' has a mismatched signature — return type: required 'i64', impl 'string'"
check_reject "dead_inline_if_void_return" "$NEG/dead_inline_if_void_return.sx" ":6:43: error: 'W' does not implement interface 'View': method 'area' has a mismatched signature — return type: required 'i64', impl 'void'"
check_reject "box_take_param_mismatch" "$NEG/box_take_param_mismatch.sx" "parameter 'x': required 'string', impl 'i64'"
check_reject "iface_bound_param_mismatch" "examples/protocols/interface-bound-refuses-parameter-type-mismatch.sx" "'Show' does not satisfy the bound 'NeedInt' on '\$T'"
check_reject "field_index_immutable" "examples/diagnostics/field-index-immutable.sx" "cannot assign through constant"
check_reject "const_write_rejected"  "examples/diagnostics/1162-diagnostics-const-write-rejected.sx" "cannot assign through constant"
check_reject "named_return_must_set" "examples/types/0206-types-named-return-must-set.sx" "may be unset"
check_reject "named_return_cond_unset" "examples/types/0208-types-named-return-conditional-unset.sx" "may be unset"
check_reject "named_return_param_collision" "examples/types/0211-types-named-return-param-collision.sx" "collides with a parameter"
check_reject "raw_make_any_non_ptr" "examples/diagnostics/1246-diagnostics-raw-make-any-data-pointer.sx" "@rawMakeAny expects a pointer"
check_reject "variant_no_payload" "examples/diagnostics/variant-refuses-a-payload-that-does-not-fit-its-variant.sx" "carries no payload"
check_reject "pack_non_conform" "$NEG/pack_non_conform.sx" "does not conform to"
check_reject "pack_param_non_conform" "examples/packs/0527-packs-pack-non-conform.sx" "pack argument of type 'Naked' does not conform to 'Show'"
check_reject "pack_interface_only" "examples/packs/0530-packs-pack-interface-only.sx" "'v' is not part of 'Box' — a pack element exposes only the methods of that constraint or interface"
check_reject "host_inline_match_bad_variant" "examples/diagnostics/host-inline-match-arm-names-no-variant.sx" "this arm names no variant of 'target.OperatingSystem'"
check_reject "host_inline_if_bad_variant" "examples/diagnostics/host-inline-if-unknown-variant-does-not-fold.sx" "cannot evaluate this module-scope \`inline if\` condition; it must fold to a compile-time constant"
check_reject "host_arm_other_name" "examples/diagnostics/host-arm-qualified-by-another-name.sx" "this arm names no variant of 'target.OperatingSystem'"
check_reject "host_arm_other_name_std" "examples/diagnostics/host-arm-qualified-by-another-name-with-std-imported.sx" "this arm names no variant of 'target.OperatingSystem'"
check_reject "cross_file_private_scope_member" "examples/diagnostics/cross-file-private-scope-member.sx" ":5:19: error: namespace 'x' has no member 'q'"
check_reject "alias_before_spread" "examples/diagnostics/alias-before-spread-does-not-resolve.sx" ":11:19: error: unresolved 'F' (in examples/diagnostics/alias-before-spread-does-not-resolve.sx fn main)"
check_reject "qualified_alias_before_spread" "$NEG/qualified_alias_before_spread.sx" ":10:19: error: unresolved 'N' (in $NEG/qualified_alias_before_spread.sx fn main)"
check_reject "alias_ordered_spread" "$NEG/alias_ordered_spread.sx" "spread target is not a scope or namespace"
check_reject "at_comptime_not_value" "examples/diagnostics/the-comptime-scope-and-its-fs-scope-are-not-values.sx" "cannot use declaration as value: @comptime"
check_reject "init_bound_unformed" "examples/diagnostics/2034-diagnostics-init-bound-unformed.sx" "'i64' does not satisfy the bound '@Init(Button)' on '\$T'"
check_reject "init_from_protocol_refused" "examples/fluent/2107-fluent-init-from-protocol-refused.sx" "'Boxed' cannot form an initializer for 'Round': a handle names its conformer, not the conformer"
check_reject "init_target_binder_unpinnable" "examples/fluent/init-target-binder-is-the-callees-own.sx" "cannot infer generic type parameter 'U' for 'store' from this call's arguments"
check_reject "init_formation_mismatch" "$NEG/init_formation_mismatch.sx" "'Plain' cannot form an initializer for 'Box': no conversion applies"
check_reject "init_formation_nested_anon_mismatch" "$NEG/init_formation_nested_anon_mismatch.sx" "cannot coerce a value of type 'string' to 'i64': no implicit conversion applies"
check_reject "field_default_no_type" "examples/types/a-field-whose-default-has-no-type-asks-for-its-type.sx" "field 'next' has no type: its default has none of its own"
check_reject "field_default_mutual_cycle" "examples/types/name-value-fields-that-read-each-other-have-no-type.sx" "field 'peer' has no type: its default has none of its own"
check_reject "field_default_sizeof_deferred" "examples/types/a-size-folded-before-a-name-value-field-has-its-type-is-refused.sx" "the layout of 'Container' is not final here: its field 'allocator' has no type yet"
check_reject "field_default_sizeof_deep_chain" "$NEG/field_default_sizeof_deep_chain.sx" "the layout of 'Container' is not final here: its field 'n' has no type yet"
check_reject "field_default_sizeof_if_field" "$NEG/field_default_sizeof_if_field.sx" "the layout of 'Container' is not final here: its field 'n' has no type yet"
check_reject "field_default_sizeof_if_global" "$NEG/field_default_sizeof_if_global.sx" "the layout of 'Container' is not final here: its field 'n' has no type yet"
check_reject "field_default_sizeof_before_global" "$NEG/field_default_sizeof_before_global.sx" "the layout of 'S' is not final here: its field 'n' has no type yet"
check_reject "pack_elem_field_read" "$NEG/pack_elem_field_read.sx" "'v' is not part of 'Show' — a pack element exposes only the methods of that constraint or interface"
check_reject "pack_capture_field_read" "$NEG/pack_capture_field_read.sx" "'v' is not part of 'Show' — a pack element exposes only the methods of that constraint or interface"
check_reject "pack_elem_field_assign" "$NEG/pack_elem_field_assign.sx" "pack 'xs' has no runtime value — a pack is comptime-only and can't be used as a value here"
check_reject "defer_reassigned_proof" "$NEG/defer_reassigned_proof.sx" ":6:11: error: cannot use a value of type '?string' where 'string' is expected: an optional does not implicitly unwrap"
check_reject "nested_opt_variant_brace" "$NEG/nested_opt_variant_brace.sx" "this expression does not take a block"
check_reject "static_ctx_cycle" "examples/diagnostics/static-initializer-context-read-refusals.sx" "depends on itself"
check_reject "global_default_union_addr" "examples/diagnostics/a-union-that-may-hold-an-address-stays-at-compile-time.sx" "a 'Slot' value cannot leave compile time: its member 'target' may hold an address"
check_reject "global_default_cycle" "examples/diagnostics/global-defaults-that-read-each-other-are-a-cycle.sx" "whose own initializer is still running"
check_reject "buildblock_call_ends_proof" "examples/optionals/a-build-block-that-passes-a-binding-to-a-call-ends-its-proof.sx" ":23:5: error: cannot use a value of type '?i64' as an operand: an optional does not implicitly unwrap"
check_reject "defaultless_deep" "$NEG/defaultless_deep.sx" "'S0' has no default value: an enum's default is the value its 'impl Default' sets"
check_reject "defaultless_openset" "$NEG/defaultless_openset.sx" "'Event' has no default value: a set value always carries a member"
check_reject "defaultless_cursor_bound" "$NEG/defaultless_cursor_bound.sx" "'@VaList' has no default value: it has no value form"
check_reject "defaultless_omitted_field" "$NEG/defaultless_omitted_field.sx" ":4:9: error: field 'c' of 'H' is typed 'Color', which has no default value: an enum's default is the value its 'impl Default' sets"
check_reject "defaultless_omitted_const_field" "$NEG/defaultless_omitted_const_field.sx" ":5:9: error: field 'c' of 'H' is typed 'Color', which has no default value: an enum's default is the value its 'impl Default' sets"
check_reject "defaultless_omitted_jux_nested" "$NEG/defaultless_omitted_jux_nested.sx" ":5:13: error: field 'inner.c' of 'Outer' is typed 'Color', which has no default value: an enum's default is the value its 'impl Default' sets"
check_reject "capture_assign_1227" "examples/diagnostics/1227-diagnostics-capture-assignment.sx" 'cannot assign to immutable capture '\''x'\'' — it is a by-value copy of the element; capture by reference with '\''*x'\'' and write '\''x.* = ...'\'' to modify the container, or copy it into a `:=` local to mutate'
check_reject "capture_member_2236" "examples/diagnostics/2236-diagnostics-capture-member-assignment.sx" 'cannot assign through immutable capture '\''e'\'' — it is a by-value copy of the element; capture by reference with '\''*e'\'' to write into the container, or copy it into a `:=` local to mutate'
check_reject "capture_ptr_recv" "examples/diagnostics/pointer-receiver-through-a-capture-member-is-refused.sx" 'cannot take the address through immutable capture '\''e'\'' — it is a by-value copy of the element; capture by reference with '\''*e'\'' to write into the container, or copy it into a `:=` local to mutate'
check_reject "capture_range_idx" "$NEG/capture_range_idx.sx" 'cannot assign to immutable capture '\''i'\'' — a range/index position has no storage to write back into; copy it into a `:=` local to mutate'
check_reject "capture_ptr_field_autoderef" "$NEG/capture_ptr_field_autoderef.sx" 'cannot assign through immutable capture '\''h'\'' — it is a by-value copy of the element; capture by reference with '\''*h'\'' to write into the container, or copy it into a `:=` local to mutate'
check_reject "capture_addr_member" "$NEG/capture_addr_member.sx" 'cannot take the address through immutable capture '\''e'\'' — it is a by-value copy of the element; capture by reference with '\''*e'\'' to write into the container, or copy it into a `:=` local to mutate'
check_reject "capture_autoref_member" "$NEG/capture_autoref_member.sx" 'cannot take the address through immutable capture '\''e'\'' — it is a by-value copy of the element; capture by reference with '\''*e'\'' to write into the container, or copy it into a `:=` local to mutate'
check_reject "capture_autoref_scalar" "$NEG/capture_autoref_scalar.sx" "cannot coerce a value of type 'i64' to '*i64': no implicit conversion applies"
check_reject "capture_pack_member" "$NEG/capture_pack_member.sx" 'cannot assign through immutable capture '\''x'\'' — a pack-element alias is read-only; copy it into a `:=` local to mutate'
check_reject "capture_pack_compound" "$NEG/capture_pack_compound.sx" 'cannot assign through immutable capture '\''x'\'' — a pack-element alias is read-only; copy it into a `:=` local to mutate'
check_reject "capture_pack_addr" "$NEG/capture_pack_addr.sx" 'cannot take the address through immutable capture '\''x'\'' — a pack-element alias is read-only; copy it into a `:=` local to mutate'
check_reject "capture_pack_autoref" "$NEG/capture_pack_autoref.sx" 'cannot take the address through immutable capture '\''x'\'' — a pack-element alias is read-only; copy it into a `:=` local to mutate'
check_reject "capture_match_payload" "$NEG/capture_match_payload.sx" 'cannot assign to immutable capture '\''b'\'' — a match payload binding is a read-only copy of the variant'\''s payload; copy it into a `:=` local to mutate'
check_reject "capture_catch_err" "$NEG/capture_catch_err.sx" 'cannot assign to immutable capture '\''e'\'' — a catch error binding is read-only; copy it into a `:=` local to mutate'
check_reject "capture_reflected_member" "$NEG/capture_reflected_member.sx" 'cannot assign through immutable capture '\''f'\'' — a reflected member is read-only; copy it into a `:=` local to mutate'
check_reject "capture_by_ref_direct" "$NEG/capture_by_ref_direct.sx" "cannot assign to by-ref capture 'x' directly — write through it with 'x.* = ...'"

root_cwd_rel="$(printf '%s' "$NEG/root_cwd_err.sx" | sed 's://*:/:g; s:^/::'):3:12"
set +e
root_cwd_out="$(cd / && "$WORK/sx-boot" ir-bin --arch "$ARCH" "$NEG/root_cwd_err.sx" -o "$NEG/root_cwd_err.sir" 2>&1)"
root_cwd_rc=$?
set -e
if [ "$root_cwd_rc" -ne 1 ] || ! grep -Fxq "  --> $root_cwd_rel" <<< "$root_cwd_out" || [[ "$root_cwd_out" == *"/$root_cwd_rel"* ]]; then
    echo "FAIL [root_cwd_path]: rc=$root_cwd_rc out=$root_cwd_out (expected '$root_cwd_rel' without leading slash)" >&2
    exit 1
fi
echo "selfhost_core_parity: root cwd path check OK"

"$SX_BIN" run examples/comptime/host-os-ignores-a-program-operating-system-enum.sx >/dev/null
"$WORK/sx-boot" build-native --arch "$ARCH" examples/comptime/host-os-ignores-a-program-operating-system-enum.sx -o "$NEG/host_no_target.$ARCH" >/dev/null
echo "selfhost_core_parity: host enum without target.sx check OK"

check_no_signal() {
    local label="$1" require_zero="$2"
    shift 2
    local out="" rc=0
    set +e
    out="$("$@" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ge 128 ]; then
        echo "FAIL [$label]: exited by signal (rc=$rc) out=$out" >&2
        exit 1
    fi
    if [ "$require_zero" = "1" ] && [ "$rc" -ne 0 ]; then
        echo "FAIL [$label]: rc=$rc out=$out (expected 0)" >&2
        exit 1
    fi
}
check_no_signal "epoll_ir_bin" 1 "$WORK/sx-boot" ir-bin --arch x86_64 examples/event/1633-event-epoll-bindings-linux.sx -o "$NEG/epoll_scope_realloc.sir"
check_no_signal "epoll_build_native" 0 "$WORK/sx-boot" build-native --arch x86_64 examples/event/1633-event-epoll-bindings-linux.sx -o "$NEG/epoll_scope_realloc.x86_64"
if [ "$(uname -s)" = "Darwin" ] && [ -f /usr/lib/libgmalloc.dylib ]; then
    check_no_signal "epoll_ir_bin_gmalloc" 1 env DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib "$WORK/sx-boot" ir-bin --arch x86_64 examples/event/1633-event-epoll-bindings-linux.sx -o "$NEG/epoll_scope_realloc_gm.sir"
    check_no_signal "epoll_build_native_gmalloc" 0 env DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib "$WORK/sx-boot" build-native --arch x86_64 examples/event/1633-event-epoll-bindings-linux.sx -o "$NEG/epoll_scope_realloc_gm.x86_64"
fi
echo "selfhost_core_parity: epoll relative-path no-signal check OK"

EXTRA_DIR="$WORK/extra"
mkdir -p "$EXTRA_DIR/elf" "$EXTRA_DIR/oracle"
cat > "$EXTRA_DIR/alias_target_dedup.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/list.sx";
main :: () -> i32 {
    xs := List(i64).withCapacity(20);
    defer xs.deinit();
    i : i64 = 0;
    while i < 20 {
        xs.append(i * i);
        i += 1;
    }
    sum : i64 = 0;
    for x in xs.items { sum += x; }
    print("{} {} {}\n", xs.len, sum, xs.items[xs.len - 1]);
    0
}
EOF
cat > "$EXTRA_DIR/error_payload_view.sx" << 'EOF'
@import "modules/std.sx";
PayErr :: error { Bare; Code: i64; Msg: string; }
fail :: (k: i64) -> (i64, !PayErr) {
    if k == 0 { raise .Bare; }
    if k == 1 { raise .Code{42}; }
    if k == 2 { raise .Msg{"oops"}; }
    return k;
}
main :: () -> i32 {
    _ = fail(0) catch |e| {
        p := @errorPayload(e);
        print("bare={} {}\n", @typeName(p), e);
        0
    };
    _ = fail(1) catch |e| {
        p := @errorPayload(e);
        print("code={} {} {}\n", @typeName(p), (p as? i64)?!, e);
        0
    };
    _ = fail(2) catch |e| {
        p := @errorPayload(e);
        print("msg={} {} {}\n", @typeName(p), (p as? string)?!, e);
        0
    };
    0
}
EOF
cat > "$EXTRA_DIR/lambda_caller_site.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/core.sx";

probe :: (site: @SourceSite = @caller) -> @SourceSite { site }

main :: () -> i32 {
    f := || -> @SourceSite { probe() };
    s := f();
    print("{} {} {}\n", s.declaration, s.ordinal > 0, s.line);
    0
}
EOF
cat > "$EXTRA_DIR/private_bare_spread.sx" << 'EOF'
@import "modules/std.sx";
a :: scope {
    private hidden :: () -> i64 { return 42; }
}
b :: scope {
    ..a;
    get :: () -> i64 { return hidden(); }
}
main :: () -> i32 {
    print("{}\n", b.get());
    0
}
EOF
cat > "$EXTRA_DIR/spread_cycle_and_pinning.sx" << 'EOF'
@import "modules/std.sx";
a :: scope {
    ..b;
    va :: 1;
    nested :: scope { k :: 7; }
}
b :: scope {
    ..a;
    vb :: 2;
}
outer :: scope {
    inner :: scope {
        ..outer;
        v :: 9;
    }
}
AliasNested :: a.nested;
c :: scope { ..AliasNested; }
main :: () -> i32 {
    print("{} {} {} {}\n", a.vb, b.va, outer.inner.inner.v, c.k);
    0
}
EOF
cat > "$EXTRA_DIR/at_comptime_fs_open.sx" << 'EOF'
@import "modules/std.sx";
readOk :: () -> bool {
    h := @comptime.fs.open("library/modules/std/target.sx", 0) catch { return false; };
    _ = @comptime.fs.close(h) catch {};
    true
}
OK :: @run readOk();
main :: () -> i32 {
    print("{}\n", OK);
    0
}
EOF
cat > "$EXTRA_DIR/field_default_type_arg_simd.sx" << 'EOF'
@import "modules/std.sx";

pick :: ($T: Type) -> T {
    inline if T == i64 { return 5; }
    @default
}

shared := 7;

Container :: struct {
    count := pick(i64);
    n := shared;
}

SZ :: @sizeOf(Container);

id :: (x: $T) -> T { x }

main :: () -> i32 {
    c := Container{};
    v : @Vector(4, f32) = .[ 1.0, 2.0, 3.0, 4.0 ];
    w : @Vector(4, f32) = .[ 2.0, 2.0, 1.0, 4.0 ];
    lt := id(v < w);
    eq := id(v == w);
    print("{} {} {} {} {} {} {} {} {}\n",
        SZ, c.count, c.n,
        lt[0], lt[1], lt[2],
        eq[0], eq[1], eq[3]);
    0
}
EOF
cat > "$EXTRA_DIR/alias_deferred_struct_layout.sx" << 'EOF'
@import "modules/std.sx";

ListArr :: [2]List(i64);
NestedArr :: [3]ListArr;
OptList :: ?List(i64);
ArrNext :: [2]Next;
Next :: struct {
    x: *ArrNext;
    v: i64;
}

main :: () -> i32 {
    print("{} {} {} {} {} {} {}\n",
        @sizeOf(ListArr), @sizeOf([2]List(i64)), @sizeOf(List(i64)),
        @sizeOf(NestedArr), @sizeOf(OptList), @sizeOf(ArrNext), @sizeOf(Next));
    0
}
EOF
cat > "$EXTRA_DIR/is_default_generic_cat.sx" << 'EOF'
@import "modules/std.sx";

P :: struct { v: i64; }
Show :: interface { show :: (self: *Self) -> i64; }
Ord :: constraint { less :: (self: *Self, other: Self) -> bool; }
Color :: enum { Red; Green; }
ColorDef :: enum { Red; Green; }
impl Default for ColorDef { default :: () -> ColorDef { .Red } }
HasIface :: struct { s: Show; }
HasEnum :: struct { c: Color; }
HasEnumImpl :: struct { c: Color; }
impl Default for HasEnumImpl { default :: () -> HasEnumImpl { .{ c = .Green } } }

Box :: struct($T: Type) { v: T; }
impl Show for Box($T) { show :: (self: *Box(T)) -> i64 { 1 } }
BoxI64 :: Box(i64);

chk :: ($T: Type) -> bool {
    inline if T is Show { return true; }
    false
}

add :: (a: i64, b: i64) -> i64 { a + b }

main :: () -> i32 {
    b := Box(i64){ v = 1 };
    tf : Type = @typeOf(add);
    tv : Type = Show;
    cv : Type = Ord;
    print("def: {} {} {} {} {} {} {} {} {}\n",
        i64 is Default, P is Default, Color is Default, ColorDef is Default,
        HasIface is Default, HasEnum is Default, HasEnumImpl is Default,
        [2]Color is Default, ?Color is Default);
    print("gen: {} {} {}\n", b is Show, BoxI64 is Show, chk(Box(i64)));
    print("fn:  {} {}\n", tf is function, @typeOf(add) is function);
    print("cat: {} {} {} {} {} {}\n",
        Show is interface, Ord is interface, tv is interface, cv is interface,
        Show is Show, Ord is Ord);
    0
}
EOF
cat > "$EXTRA_DIR/is_runtime_default.sx" << 'EOF'
@import "modules/std.sx";

P :: struct { v: i64; }
Color :: enum { Red; Green; }
isDef :: (t: Type) -> bool { t is Default }
Later :: struct { x: i64; }

main :: () -> i32 {
    t1 : Type = i64;
    t2 : Type = P;
    t3 : Type = Color;
    t4 : Type = Later;
    a1 : any = 42;
    a2 : any = Color.Red;
    print("{} {} {} {} {} {}\n",
        t1 is Default, t2 is Default, t3 is Default, isDef(t4),
        a1 is Default, a2 is Default);
    0
}
EOF
{
    cat << 'EOF'
@import "modules/std.sx";

Color :: enum { Red; Green; }
S40 :: struct { c: Color; }
EOF
    for i in $(seq 39 -1 0); do
        echo "S${i} :: struct { v: S$((i + 1)); }"
    done
    cat << 'EOF'
Ord :: constraint { less :: (self: *Self, other: Self) -> bool; }
Event :: @OpenSet(.{ max = 16 }) {}
Ping :: @OpenVariant(Event) { v: i64; }
chk :: ($T: Type) -> bool { T is Default }

main :: () -> i32 {
    t0 : Type = S0;
    tOrd : Type = Ord;
    tEvent : Type = Event;
    tCtx : Type = Context;
    print("{} {} {} {}\n", S40 is Default, S10 is Default, S0 is Default, t0 is Default);
    print("{} {} {} {} {} {} {} {}\n",
        Ord is Default, Event is Default, Context is Default, chk(@VaList), chk(*@VaList),
        tOrd is Default, tEvent is Default, tCtx is Default);
    0
}
EOF
} > "$EXTRA_DIR/is_deep_default.sx"
mkdir -p "$EXTRA_DIR/iface_fn_call" "$EXTRA_DIR/ptr_alias" "$EXTRA_DIR/onbuild_inline_if" "$EXTRA_DIR/deferred_inline_match" "$EXTRA_DIR/field_default_import_order"
cat > "$EXTRA_DIR/field_default_global_run.sx" << 'EOF'
@import "modules/std.sx";
S :: struct { n := bval; }
bval := 3;
K :: @run @sizeOf(S);
main :: () -> i32 {
    print("{}\n", K);
    0
}
EOF
cat > "$EXTRA_DIR/field_default_global_const.sx" << 'EOF'
@import "modules/std.sx";
S :: struct { n := bval; }
bval := 3;
c : S : .{};
main :: () -> i32 {
    print("{}\n", c.n);
    0
}
EOF
cat > "$EXTRA_DIR/field_default_ctx_run.sx" << 'EOF'
@import "modules/std.sx";
@context.extend depthN: i64 = 4;
shared := context.depthN;
S :: struct { n := shared; }
K :: @run @sizeOf(S);
main :: () -> i32 {
    print("{}\n", K);
    0
}
EOF
cat > "$EXTRA_DIR/field_default_ctx_const.sx" << 'EOF'
@import "modules/std.sx";
@context.extend depthN: i64 = 4;
shared := context.depthN;
S :: struct { n := shared; }
c : S : .{};
main :: () -> i32 {
    print("{}\n", c.n);
    0
}
EOF
cat > "$EXTRA_DIR/field_default_import_order/b.sx" << 'EOF'
bval := 3;
EOF
cat > "$EXTRA_DIR/field_default_import_order/c.sx" << 'EOF'
@import "b.sx";
S :: struct { n := bval; }
buf : [@sizeOf(S)]u8 = ---;
EOF
cat > "$EXTRA_DIR/field_default_import_order/field_default_import_order.sx" << 'EOF'
@import "modules/std.sx";
@import "b.sx";
@import "c.sx";
main :: () -> i32 {
    print("{} {}\n", @sizeOf(S), buf.len);
    0
}
EOF
cat > "$EXTRA_DIR/deferred_inline_match/untaken.sx" << 'EOF'
@error("untaken else was scanned");
EOF
cat > "$EXTRA_DIR/deferred_inline_match/deferred_inline_match.sx" << 'EOF'
@import "modules/std.sx";
MODE :: 2;
inline match MODE {
    case 2: {
        pick :: () -> i64 { return 2; }
    }
    else: {
        @import "untaken.sx";
    }
}
main :: () -> i32 {
    print("{}\n", pick());
    0
}
EOF
cat > "$EXTRA_DIR/iface_fn_call/a.sx" << 'EOF'
Shape :: interface { area :: (self: *Self) -> i64; }
EOF
cat > "$EXTRA_DIR/iface_fn_call/b.sx" << 'EOF'
Shape :: () -> i64 { 7 }
EOF
cat > "$EXTRA_DIR/iface_fn_call/iface_fn_call_domain.sx" << 'EOF'
@import "modules/std.sx";
@import "a.sx";
@import "b.sx";
S :: struct { n: i64; }
impl Shape for S { area :: (self: *S) -> i64 { self.n } }
take :: (item: Shape) -> i64 { item.area() }
main :: () -> i32 {
    s := S{ n = 3 };
    print("{} {}\n", take(xx s), Shape());
    0
}
EOF

cat > "$EXTRA_DIR/ptr_alias/a.sx" << 'EOF'
P :: *i32;
EOF
cat > "$EXTRA_DIR/ptr_alias/b.sx" << 'EOF'
P :: *i32;
EOF
cat > "$EXTRA_DIR/ptr_alias/ptr_alias_dedup.sx" << 'EOF'
@import "modules/std.sx";
@import "a.sx";
@import "b.sx";
main :: () -> i32 {
    v : i32 = 5;
    p : P = *v;
    print("{}\n", p.*);
    0
}
EOF

cat > "$EXTRA_DIR/xx_targets.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    a : u8 = 255;
    neg : i8 = -1;
    lo : i8 = -2;
    f : f64 = 1.9;
    g : f64 = 2.9;
    p : u8 = 200;
    q : u8 = 100;
    big : i64 = 300;
    print("{} {} {}\n", neg == xx a, xx a == neg, lo < neg == xx a);
    print("{} {} {} {}\n", (xx f + xx g) as i32, (xx p + xx q) as i64, (-(xx p)) as i32, (xx big + 10) as u8);
    0
}
EOF

cat > "$EXTRA_DIR/local_context_shadow.sx" << 'EOF'
@import "modules/std.sx";
LocalCtx :: struct { val: i64 = 7; }
shadowScalar :: (n: i64) -> i64 {
    context := n;
    context += 1;
    if n > 0 then context + 10 else 0
}
shadowStruct :: () -> i64 {
    context := LocalCtx{ val = 99 };
    context.val += 1;
    if true then context.val else 0
}
main :: () -> i32 {
    print("{} {}\n", shadowScalar(41), shadowStruct());
    0
}
EOF

cat > "$EXTRA_DIR/generic_branch_f32.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/math.sx";
arcFactor :: (den: f32, num: f32) -> f32 {
    co := if den == 0.0 then 0.0 else math.sqrt(math.max(num / den, 0.0));
    co
}
skewTan :: (deg: f32) -> f32 {
    math.tan(deg * math.PI / 180.0)
}
main :: () -> i32 {
    a := arcFactor(2.0, 18.0);
    b := arcFactor(0.0, 18.0);
    c := skewTan(0.0);
    print("{} {} {} {}\n", @typeName(@typeOf(a)), a as i32, b as i32, c as i32);
    0
}
EOF

cat > "$EXTRA_DIR/generic_branch_native.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/math.sx";
clampPos :: (den: f32, num: f32) -> f32 {
    co := if den == 0.0 then 0.0 else math.max(num / den, 0.0);
    co
}
main :: () -> i32 {
    a := clampPos(2.0, 18.0);
    b := clampPos(0.0, 18.0);
    print("{} {} {}\n", @typeName(@typeOf(a)), a as i32, b as i32);
    0
}
EOF

cat > "$EXTRA_DIR/infer_error_return_block.sx" << 'EOF'
@import "modules/std.sx";
E :: error { Bad; }
pass :: () -> (i64, !E) { return 41; }
f :: (x: i64) -> (i64, !E) {
    v := if x > 0 then { y := try pass(); y } else 3;
    return v;
}
main :: () -> i32 {
    print("{} {}\n", f(1) catch 0, f(0) catch 0);
    0
}
EOF

cat > "$EXTRA_DIR/capture_autoref_struct_copy.sx" << 'EOF'
@import "modules/std.sx";
Item :: struct { n: i64 = 1; }
takes :: (p: *Item) { p.n += 5; }
main :: () -> i32 {
    xs : [2]Item = .[.{ n = 1 }, .{ n = 1 }];
    for e in xs { takes(e); }
    print("{} {}\n", xs[0].n, xs[1].n);
    0
}
EOF

cat > "$EXTRA_DIR/buildblock_default_only_iface.sx" << 'EOF'
@import "modules/std.sx";
Named :: interface { tag :: (self: *Self) -> i64 { 7 } }
Label :: struct { text: string = ""; }
Tally :: struct { n: i32 = 0; expression :: (self: *Tally, value: $I) { self.n += 1; } }
countN :: (content: $B/@BuildBlock(Named)) -> i32 { sink := Tally{}; content.run(*sink); sink.n }
main :: () -> i32 {
    print("{}\n", countN() { Label{ text = "a" }; 5; });
    0
}
EOF

cat > "$EXTRA_DIR/onbuild_inline_if/main.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/build.sx";

postLink :: (opts: *@BuildOptions) -> bool {
    print("survive-postlink linkFlags={}\n", opts.linkFlags.len);
    true
}

step1 :: () -> bool {
    @buildOptions().linkFlags.append("-Wl,-dead_strip");
    @onBuild(postLink);
    true
}

step2 :: () -> bool {
    LATER_CONST == 7
}

inline if @run step2() {
    RESULT :: 99;
}

inline if @run step1() {
    LATER_CONST :: 7;
}

main :: () -> i32 {
    print("{}\n", RESULT);
    0
}
EOF
onbuild_oracle_out="$("$SX_BIN" build "$EXTRA_DIR/onbuild_inline_if/main.sx" -o "$EXTRA_DIR/onbuild_inline_if/oracle_out" 2>/dev/null)"
onbuild_boot_out="$("$WORK/sx-boot" build "$EXTRA_DIR/onbuild_inline_if/main.sx" -o "$EXTRA_DIR/onbuild_inline_if/boot_out" 2>/dev/null)"
if [ "$onbuild_boot_out" != "$onbuild_oracle_out" ] || [ "$onbuild_boot_out" != "survive-postlink linkFlags=1" ]; then
    echo "FAIL [onbuild_inline_if]: boot='$onbuild_boot_out' oracle='$onbuild_oracle_out'" >&2
    exit 1
fi

if [ "$(uname -s)" != Linux ] || [ "$ARCH" != arm64 ]; then
    cvar_oracle_bin="$EXTRA_DIR/oracle/1235-ffi-cvariadic-function-type"
    cvar_boot_bin="$EXTRA_DIR/1235-ffi-cvariadic-function-type.boot"
    sx_build examples/ffi/1235-ffi-cvariadic-function-type.sx "$cvar_oracle_bin"
    "$WORK/sx-boot" build examples/ffi/1235-ffi-cvariadic-function-type.sx -o "$cvar_boot_bin" >/dev/null
    cvar_oracle_out="$("$cvar_oracle_bin")"
    cvar_boot_out="$("$cvar_boot_bin")"
    if [ "$cvar_boot_out" != "$cvar_oracle_out" ]; then
        echo "FAIL [1235-ffi-cvariadic-function-type]: boot='$cvar_boot_out' oracle='$cvar_oracle_out'" >&2
        exit 1
    fi
fi

check_llvm_parity() {
    local label="$1" src="$2"
    local obin="$EXTRA_DIR/oracle/$label" bbin="$EXTRA_DIR/$label.boot"
    local oout="" bout="" orc=0 brc=0
    sx_build "$src" "$obin"
    "$WORK/sx-boot" build "$src" -o "$bbin" >/dev/null
    set +e
    oout="$("$obin")"; orc=$?
    bout="$("$bbin")"; brc=$?
    set -e
    if [ "$brc" -ne "$orc" ] || [ "$bout" != "$oout" ]; then
        echo "FAIL [llvm/$label]: boot_rc=$brc oracle_rc=$orc boot='$bout' oracle='$oout'" >&2
        exit 1
    fi
}
check_llvm_parity "is_runtime_default" "$EXTRA_DIR/is_runtime_default.sx"
check_llvm_parity "is_deep_default" "$EXTRA_DIR/is_deep_default.sx"
check_llvm_parity "2223-protocols-is-handle-family" "examples/protocols/2223-protocols-is-handle-family.sx"
check_llvm_parity "2231-types-runtime-constraint-is" "examples/types/2231-types-runtime-constraint-is.sx"
check_llvm_parity "generic_branch_f32" "$EXTRA_DIR/generic_branch_f32.sx"

REMAP_DIR="$EXTRA_DIR/build_opt_remap"
mkdir -p "$REMAP_DIR/std/modules"
for f in "$ROOT/library/modules"/*; do
    bn="$(basename "$f")"
    if [ "$bn" != "build.sx" ]; then
        ln -s "$f" "$REMAP_DIR/std/modules/$bn"
    fi
done
cat > "$REMAP_DIR/std/modules/build.sx" << 'EOF'
@import "modules/std.sx";

@BuildOptions :: struct {
    fnTy: Type = void;
    closTy: Type = void;
    badTy: Type = void;
}

@buildOptions :: () -> *@BuildOptions;
@onBuild :: (cb: (opt: *@BuildOptions) -> bool);
EOF
cat > "$REMAP_DIR/types.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/build.sx";

MyErr :: error { Boom; }
FnT :: (i64) -> (i64, !MyErr);
ClosT :: Closure(i64) -> i64;

postLink :: (opts: *@BuildOptions) -> bool {
    print("fn={} clos={}\n", @typeName(opts.fnTy), @typeName(opts.closTy));
    true
}

step1 :: () -> bool {
    @buildOptions().fnTy = FnT;
    @buildOptions().closTy = ClosT;
    @onBuild(postLink);
    true
}

step2 :: () -> bool {
    LATER == 1
}

inline if @run step2() {
    OK :: 1;
}

inline if @run step1() {
    LATER :: 1;
}

main :: () -> i32 {
    print("{}\n", OK);
    0
}
EOF
remap_types_out="$(SX_STDLIB_PATH="$REMAP_DIR/std" "$WORK/sx-boot" build "$REMAP_DIR/types.sx" -o "$REMAP_DIR/types_out" 2>/dev/null)"
if [ "$remap_types_out" != "fn=(i64) -> (i64, !MyErr) clos=Closure(i64) -> i64" ]; then
    echo "FAIL [build_opt_remap_types]: got '$remap_types_out'" >&2
    exit 1
fi

cat > "$REMAP_DIR/anon_agg.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/build.sx";

Box :: struct ($T: Type) {
    v: T;
    pickU :: (self: *Box(T)) -> Type {
        u := union { a: T; b: f64; };
        return u;
    }
    pickE :: (self: *Box(T)) -> Type {
        e := enum { a: T; b; };
        return e;
    }
}

postLink :: (opts: *@BuildOptions) -> bool {
    u1 := union { a: i64; b: f64; };
    u2 := union { a: u8; b: f64; };
    e2 := enum { a: u8; b; };
    print("u1={} eq1={} u2={} eq2={} s2={} e2={} eq3={} s3={}\n",
        @typeName(opts.fnTy), opts.fnTy == u1,
        @typeName(opts.closTy), opts.closTy == u2, @sizeOf(opts.closTy),
        @typeName(opts.badTy), opts.badTy == e2, @sizeOf(opts.badTy));
    true
}

step1 :: () -> bool {
    u := union { a: i64; b: f64; };
    b := Box(u8){ v = 1 };
    @buildOptions().fnTy = u;
    @buildOptions().closTy = b.pickU();
    @buildOptions().badTy = b.pickE();
    @onBuild(postLink);
    true
}

step2 :: () -> bool {
    LATER == 1
}

inline if @run step2() {
    OK :: 1;
}

inline if @run step1() {
    LATER :: 1;
}

main :: () -> i32 {
    print("{}\n", OK);
    0
}
EOF
remap_anon_out="$(SX_STDLIB_PATH="$REMAP_DIR/std" "$WORK/sx-boot" build "$REMAP_DIR/anon_agg.sx" -o "$REMAP_DIR/anon_agg_out" 2>/dev/null)"
if [ "$remap_anon_out" != "u1=__anon eq1=true u2=__anon eq2=true s2=8 e2=__anon eq3=true s3=16" ]; then
    echo "FAIL [build_opt_remap_anon_agg]: got '$remap_anon_out'" >&2
    exit 1
fi

cat > "$REMAP_DIR/param_iface.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/build.sx";

VL :: interface(T: Type) {
    get :: (self: *Self) -> T;
}

Buf :: interface(N: i64) {
    data :: (self: *Self) -> [N]u8;
}

postLink :: (opts: *@BuildOptions) -> bool {
    s1 := struct { f: VL(i64); };
    s2 := struct { b: Buf(4); };
    print("vl={} sz1={} eq1={} buf={} sz2={} eq2={}\n",
        @typeName(opts.fnTy), @sizeOf(opts.fnTy), opts.fnTy == s1,
        @typeName(opts.closTy), @sizeOf(opts.closTy), opts.closTy == s2);
    true
}

step1 :: () -> bool {
    s1 := struct { f: VL(i64); };
    s2 := struct { b: Buf(4); };
    @buildOptions().fnTy = s1;
    @buildOptions().closTy = s2;
    @onBuild(postLink);
    true
}

step2 :: () -> bool {
    LATER == 1
}

inline if @run step2() {
    OK :: 1;
}

inline if @run step1() {
    LATER :: 1;
}

main :: () -> i32 {
    print("{}\n", OK);
    0
}
EOF
remap_param_iface_out="$(SX_STDLIB_PATH="$REMAP_DIR/std" "$WORK/sx-boot" build "$REMAP_DIR/param_iface.sx" -o "$REMAP_DIR/param_iface_out" 2>/dev/null)"
if [ "$remap_param_iface_out" != "vl=struct sz1=24 eq1=true buf=struct sz2=24 eq2=true" ]; then
    echo "FAIL [build_opt_remap_param_iface]: got '$remap_param_iface_out'" >&2
    exit 1
fi

cat > "$REMAP_DIR/empty_err_union.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/build.sx";

E1 :: error { }
E2 :: error { }
A1 :: error { X; }
A2 :: error { Y; }

postLink :: (opts: *@BuildOptions) -> bool {
    print("empty={} full={}\n", @typeName(opts.fnTy), @typeName(opts.closTy));
    true
}

step1 :: () -> bool {
    @buildOptions().fnTy = E1 | E2;
    @buildOptions().closTy = A1 | A2;
    @onBuild(postLink);
    true
}

step2 :: () -> bool {
    LATER == 1
}

inline if @run step2() {
    OK :: 1;
}

inline if @run step1() {
    LATER :: 1;
}

main :: () -> i32 {
    print("{}\n", OK);
    0
}
EOF
set +e
remap_err_union_out="$(SX_STDLIB_PATH="$REMAP_DIR/std" "$WORK/sx-boot" build "$REMAP_DIR/empty_err_union.sx" -o "$REMAP_DIR/empty_err_union_out" 2>"$REMAP_DIR/empty_err_union.err")"
remap_err_union_rc=$?
set -e
if [ "$remap_err_union_rc" -ne 0 ] || [ "$remap_err_union_out" != "empty=error {} full=A1 | A2" ]; then
    echo "FAIL [build_opt_remap_empty_err_union]: rc=$remap_err_union_rc out='$remap_err_union_out' err='$(cat "$REMAP_DIR/empty_err_union.err")'" >&2
    exit 1
fi

cat > "$REMAP_DIR/unremappable.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/build.sx";

postLink :: (opts: *@BuildOptions) -> bool {
    print("bad={}\n", @typeName(opts.badTy));
    true
}

step1 :: () -> bool {
    @buildOptions().badTy = []@VaList;
    @onBuild(postLink);
    true
}

inline if @run step1() {
    OK :: 1;
}

main :: () -> i32 {
    print("{}\n", OK);
    0
}
EOF
set +e
remap_bad_out="$(SX_STDLIB_PATH="$REMAP_DIR/std" "$WORK/sx-boot" ir-bin --arch "$ARCH" "$REMAP_DIR/unremappable.sx" -o "$REMAP_DIR/unremappable.sir" 2>&1)"
remap_bad_rc=$?
set -e
if [ "$remap_bad_rc" -eq 0 ] || [[ "$remap_bad_out" != *"cannot remap build option 'badTy'"* ]]; then
    echo "FAIL [build_opt_unremappable]: rc=$remap_bad_rc out='$remap_bad_out'" >&2
    exit 1
fi

cat > "$REMAP_DIR/fixture.sx" << 'EOF'
ErrA :: error { Alpha; Beta: i64; }
ErrB :: error { Gamma; }
VL :: interface(T: Type) { get :: (self: *Self) -> T; }
Buf :: interface(N: i64) { data :: (self: *Self) -> [N]u8; }
id :: ($T: Type, x: T) -> T { x }
main :: () -> i32 { 0 }
EOF
cat > "$REMAP_DIR/remap_unit.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/slice.sx";
@import "compiler/backend/llvm/target.sx";
@import "compiler/imports.sx";
@import "compiler/ir/sir.sx";
@import "compiler/ir/types.sx";
@import "compiler/ir/module.sx";
@import "compiler/sema/symbols.sx";
@import "compiler/sema/ctx.sx";
@import "compiler/sema/types.sx";
@import "compiler/sema/decl.sx";
@import "compiler/sema/lower.sx";

check :: (cond: bool, label: string) {
    if !cond {
        print("FAIL: {}\n", label);
        process.exit(1);
    }
}

main :: () -> i32 {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    check(args.len >= 2, "fixture path arg");

    linuxTgt := llvm_target.resolve("aarch64-unknown-linux-gnu")?!;
    tgt := imports.targetFromLlvm(*linuxTgt);
    g : imports.ProgramGraph = .{ target = tgt };
    match imports.load(args[1], tgt, null) {
        case .ok: |loaded| { g = loaded; }
        case .err: |msg| {
            print("load failed: {}\n", msg);
            return 1;
        }
    }
    syms := symbols.SymbolTable.build(*g);
    check(syms.errMsg == null, "syms build");

    srcIr := ir_mod.IrModule.init(8);
    dstIr := ir_mod.IrModule.init(8);
    src := sema_ctx.SemaCtx.init(*g, *syms, *srcIr);
    dst := sema_ctx.SemaCtx.init(*g, *syms, *dstIr);

    _ = src.irMod.types.pointerTo(ir_types.TYPE_I8);
    _ = src.irMod.types.pointerTo(ir_types.TYPE_I16);
    _ = dst.irMod.types.pointerTo(ir_types.TYPE_F64);

    check(sema_lower.remapTypeId(*src, *dst, 0) == null, "slot 0 unresolved");
    check(sema_lower.remapTypeId(*src, *dst, 99999) == null, "oob tid");
    packTid := src.irMod.types.addUserType(sir.TypeRec{ kind = .pack }, ir_types.TypeMeta{});
    check(sema_lower.remapTypeId(*src, *dst, packTid) == null, "pack kind");
    check(sema_lower.remapTypeId(*src, *dst, src.irMod.types.pointerTo(packTid)) == null, "pointer to pack");
    orphanStruct := src.irMod.types.createNominalStruct("Orphan", false);
    check(sema_lower.remapTypeId(*src, *dst, orphanStruct) == null, "missing structInfo");
    lambdaTid := src.irMod.types.createNominalStruct("__lambda_env", false);
    lIdx := src.structInfos.len as u32;
    src.structInfos.append(sema_ctx.StructTypeInfo{ tid = lambdaTid, isLambdaEnv = true, fieldsReady = true });
    src.typeToStruct.put(sema_ctx.SemaCtx.u32Key(lambdaTid), lIdx);
    check(sema_lower.remapTypeId(*src, *dst, lambdaTid) == null, "lambdaEnv struct");

    rootScope := syms.modRootScope.items[0];
    errADecl := syms.lookup(rootScope, "ErrA")?!;
    errBDecl := syms.lookup(rootScope, "ErrB")?!;
    _ = sema_types.ensureErrorSetType(*src, errBDecl.modId, errBDecl.scopeId, errBDecl.nodeId)?!;
    srcErrA := sema_types.ensureErrorSetType(*src, errADecl.modId, errADecl.scopeId, errADecl.nodeId)?!;
    dstErrA0 := sema_types.ensureErrorSetType(*dst, errADecl.modId, errADecl.scopeId, errADecl.nodeId)?!;
    srcErrB := sema_types.ensureErrorSetType(*src, errBDecl.modId, errBDecl.scopeId, errBDecl.nodeId)?!;

    srcFail := src.irMod.types.failableOf(ir_types.TYPE_I64, srcErrA);
    dstFail := sema_lower.remapTypeId(*src, *dst, srcFail) ?? { check(false, "remap failable"); return 1; };
    check(dst.irMod.types.kindOf(dstFail) == .failable, "failable kind");
    check(dst.irMod.types.types.items[dstFail as i64].elemTy == ir_types.TYPE_I64, "failable valTy");
    check(dst.irMod.types.types.items[dstFail as i64].auxTy == dstErrA0, "failable errTy");

    fnParams : [2]u32 = .[ ir_types.TYPE_I32, srcFail ];
    srcFn := src.irMod.types.functionType(fnParams[0..2], ir_types.TYPE_STRING, .c_cc, true);
    dstFn := sema_lower.remapTypeId(*src, *dst, srcFn) ?? { check(false, "remap fn"); return 1; };
    dstFnRec := dst.irMod.types.types.items[dstFn as i64];
    check(dstFnRec.kind == .function and dstFnRec.callConv == .c_cc and dstFnRec.isCVariadic, "fn meta");
    check(dstFnRec.elemTy == ir_types.TYPE_STRING and dstFnRec.params.len == 2 and dstFnRec.params.items[1] == dstFail, "fn sig");

    clParams : [1]u32 = .[ ir_types.TYPE_I64 ];
    srcCl := src.irMod.types.closureType(clParams[0..1], srcFail);
    dstCl := sema_lower.remapTypeId(*src, *dst, srcCl) ?? { check(false, "remap closure"); return 1; };
    check(dst.irMod.types.kindOf(dstCl) == .closure and dst.irMod.types.types.items[dstCl as i64].elemTy == dstFail, "closure sig");

    srcEriA := src.errorInfoFor(srcErrA)?!;
    srcEriB := src.errorInfoFor(srcErrB)?!;
    mergedTags : [2]u32 = .[ srcEriA.tagIds.items[1], srcEriB.tagIds.items[0] ];
    srcMerged := src.irMod.types.internErrorSet("ErrA | ErrB", mergedTags[0..2]);
    dstMerged := sema_lower.remapTypeId(*src, *dst, srcMerged) ?? { check(false, "remap merged err"); return 1; };
    check(dst.irMod.types.kindOf(dstMerged) == .error_ty and dst.irMod.types.meta.items[dstMerged as i64].errorTags.len == 2, "merged err tags");

    srcUnionFields : [2]sir.FieldRec = .[
        sir.FieldRec{ name = src.irMod.types.internString("a"), ty = srcFail, offset = 0 },
        sir.FieldRec{ name = src.irMod.types.internString("b"), ty = ir_types.TYPE_F64, offset = 0 },
    ];
    srcAnonUnion := sema_types.internAnonUnion(*src, 0, rootScope, 0, "__anon", srcUnionFields[0..2]);
    dstAnonUnion := sema_lower.remapTypeId(*src, *dst, srcAnonUnion) ?? { check(false, "remap anon union"); return 1; };
    dstAnonUnion2 := sema_lower.remapTypeId(*src, *dst, srcAnonUnion) ?? { check(false, "remap anon union repeat"); return 1; };
    check(dstAnonUnion == dstAnonUnion2, "anon union deduplicates in dst");
    dstUnionRec := dst.irMod.types.types.items[dstAnonUnion as i64];
    check(dstUnionRec.kind == .union_ty and dstUnionRec.fields.len == 2 and dstUnionRec.fields.items[0].ty == dstFail, "anon union fields");
    dstUnionInfo := dst.unionInfoFor(dstAnonUnion) ?? { check(false, "dst anon union info"); return 1; };
    check(dstUnionInfo.isAnon, "dst anon union isAnon");

    srcEnumLayoutFields : [1]sir.FieldRec = .[
        sir.FieldRec{ name = src.irMod.types.internString("tag"), ty = ir_types.TYPE_U8, offset = 0 },
    ];
    srcEnumLayout := src.irMod.types.internAnonStruct(srcEnumLayoutFields[0..1]);
    srcEnumVars : [2]sir.VariantRec = .[
        sir.VariantRec{ name = src.irMod.types.internString("x"), payload = srcFail, tagValue = 1 },
        sir.VariantRec{ name = src.irMod.types.internString("y"), payload = ir_types.TYPE_VOID, tagValue = 2 },
    ];
    emptySub := sema_ctx.TypeSubst{};
    srcAnonEnum := sema_types.internAnonEnum(*src, 0, rootScope, 0, "__anon", ir_types.TYPE_U8, true, srcEnumLayout, "other", srcEnumVars[0..2], sema_types.anonEnumDefaultsKey(*src, 0, 0, *emptySub), *emptySub);
    dstAnonEnum := sema_lower.remapTypeId(*src, *dst, srcAnonEnum) ?? { check(false, "remap anon enum"); return 1; };
    dstAnonEnum2 := sema_lower.remapTypeId(*src, *dst, srcAnonEnum) ?? { check(false, "remap anon enum repeat"); return 1; };
    check(dstAnonEnum == dstAnonEnum2, "anon enum deduplicates in dst");
    dstEnumRec := dst.irMod.types.types.items[dstAnonEnum as i64];
    check(dstEnumRec.kind == .enum_ty and dstEnumRec.isFlags and dstEnumRec.elemTy == ir_types.TYPE_U8, "anon enum header");
    check(dstEnumRec.variants.len == 2 and dstEnumRec.variants.items[0].payload == dstFail and dstEnumRec.variants.items[1].tagValue == 2, "anon enum variants");
    check(dst.irMod.types.meta.items[dstAnonEnum as i64].layoutTy != null, "anon enum layoutTy");
    dstEnumInfo := dst.enumInfoFor(dstAnonEnum) ?? { check(false, "dst anon enum info"); return 1; };
    check(dstEnumInfo.isAnon and dstEnumInfo.elseName != null, "dst anon enum metadata");

    vlDecl := syms.lookup(rootScope, "VL")?!;
    vlSrcArgs : [1]sema_ctx.GenericArg = .[ .ty(srcFail) ];
    srcVL := sema_types.ensureInterfaceTypeGeneric(*src, vlDecl.modId, vlDecl.scopeId, vlDecl.nodeId, vlSrcArgs[0..1])?!;
    dstVL := sema_lower.remapTypeId(*src, *dst, srcVL) ?? { check(false, "remap param interface ty"); return 1; };
    dstVLInfo := dst.interfaceInfoFor(dstVL) ?? { check(false, "dst param interface ty info"); return 1; };
    check(dstVLInfo.genericArgs.len == 1, "dst param interface ty arg count");
    match dstVLInfo.genericArgs.items[0] {
        case .ty: |t| { check(t == dstFail, "dst param interface ty arg remapped"); }
        else: { check(false, "dst param interface ty arg variant"); }
    }
    vlBadArgs : [1]sema_ctx.GenericArg = .[ .ty(orphanStruct) ];
    srcBadVL := sema_types.ensureInterfaceTypeGeneric(*src, vlDecl.modId, vlDecl.scopeId, vlDecl.nodeId, vlBadArgs[0..1])?!;
    check(sema_lower.remapTypeId(*src, *dst, srcBadVL) == null, "unremappable param interface arg returns null");

    bufDecl := syms.lookup(rootScope, "Buf")?!;
    bufSrcArgs : [1]sema_ctx.GenericArg = .[ .int_v(4) ];
    srcBuf := sema_types.ensureInterfaceTypeGeneric(*src, bufDecl.modId, bufDecl.scopeId, bufDecl.nodeId, bufSrcArgs[0..1])?!;
    dstBuf := sema_lower.remapTypeId(*src, *dst, srcBuf) ?? { check(false, "remap param interface int"); return 1; };
    dstBufInfo := dst.interfaceInfoFor(dstBuf) ?? { check(false, "dst param interface int info"); return 1; };
    check(dstBufInfo.genericArgs.len == 1, "dst param interface int arg count");
    match dstBufInfo.genericArgs.items[0] {
        case .int_v: |v| { check(v == 4, "dst param interface int arg value"); }
        else: { check(false, "dst param interface int arg variant"); }
    }

    idDecl := syms.lookup(rootScope, "id")?!;
    srcFnValTid := sema_decl.ensureGenericFnValType(*src, idDecl.modId, idDecl.scopeId, idDecl.nodeId, *emptySub);
    clonedFnVal := sema_lower.cloneComptimeVal(*src, *dst, .fn_val_v(srcFnValTid)) ?? { check(false, "clone fn_val_v"); return 1; };
    match clonedFnVal {
        case .fn_val_v: |dstFnValTid| {
            check(dstFnValTid != srcFnValTid, "fn_val_v tid differs between src and dst");
            si := dst.structInfoFor(dstFnValTid) ?? { check(false, "dst fn_val_v structInfo"); return 1; };
            check(si.isGenericFnVal and si.modId == idDecl.modId and si.nodeId == idDecl.nodeId, "dst fn_val_v metadata");
        }
        else: { check(false, "clone fn_val_v variant"); }
    }
    check(sema_lower.cloneComptimeVal(*src, *dst, .fn_val_v(packTid)) == null, "bad fn_val_v returns null");
    check(sema_lower.cloneComptimeVal(*src, *dst, .type_v(packTid)) == null, "bad type_v returns null");

    srcErrBetaId := srcEriA.tagIds.items[1];
    dstEriA := dst.errorInfoFor(dstErrA0)?!;
    dstErrBetaId := dstEriA.tagIds.items[1];
    check(srcErrBetaId != dstErrBetaId, "error tag ids differ");
    srcErrConst := src.makeErrConst(sema_ctx.ErrConst{ ty = srcErrA, tagId = srcErrBetaId, name = "Beta", hasPayload = true, payload = .int_v(42) });
    clonedErr := sema_lower.cloneComptimeVal(*src, *dst, .err_v(srcErrConst)) ?? { check(false, "clone err_v"); return 1; };
    match clonedErr {
        case .err_v: |eidx| {
            ec := dst.errConsts.items[eidx as i64];
            check(ec.ty == dstErrA0 and ec.tagId == dstErrBetaId, "err_v remapped ty and tagId");
        }
        else: { check(false, "clone err_v variant"); }
    }

    src.setBuildOptField("goodFn", .type_v(srcFn));
    src.setBuildOptField("goodFnVal", .fn_val_v(srcFnValTid));
    check(sema_lower.transferBuildState(*src, *dst), "transfer valid build state");
    check(!dst.hasErr() and dst.buildOptSnapshot.len == 2, "dst received valid build state");

    src.setBuildOptField("brokenPack", .type_v(packTid));
    dstBadIr := ir_mod.IrModule.init(8);
    dstBad := sema_ctx.SemaCtx.init(*g, *syms, *dstBadIr);
    check(!sema_lower.transferBuildState(*src, *dstBad), "transfer rejects unremappable build option");
    errMsg := dstBad.errMsg ?? { check(false, "dstBad error message set"); return 1; };
    check(slice.equal(errMsg, "cannot remap build option 'brokenPack'"), "dstBad error text");

    0
}
EOF
sx_build "$REMAP_DIR/remap_unit.sx" "$REMAP_DIR/remap_unit"
"$REMAP_DIR/remap_unit" "$REMAP_DIR/fixture.sx"
echo "selfhost_core_parity: build option remap checks OK"

python3 - "$SX_BIN" "$WORK/sx-boot" "$ARCH" "$EXTRA_DIR/elf" "$EXTRA_DIR/oracle" "$VM" "$REJECT_COUNT" \
    "$EXTRA_DIR/alias_target_dedup.sx" "$EXTRA_DIR/error_payload_view.sx" "$EXTRA_DIR/lambda_caller_site.sx" \
    "$EXTRA_DIR/private_bare_spread.sx" "$EXTRA_DIR/spread_cycle_and_pinning.sx" "$EXTRA_DIR/at_comptime_fs_open.sx" \
    "$EXTRA_DIR/field_default_type_arg_simd.sx" "$EXTRA_DIR/alias_deferred_struct_layout.sx" "$EXTRA_DIR/is_default_generic_cat.sx" \
    "$EXTRA_DIR/field_default_global_run.sx" "$EXTRA_DIR/field_default_global_const.sx" \
    "$EXTRA_DIR/field_default_ctx_run.sx" "$EXTRA_DIR/field_default_ctx_const.sx" \
    "$EXTRA_DIR/field_default_import_order/field_default_import_order.sx" \
    "$EXTRA_DIR/deferred_inline_match/deferred_inline_match.sx" \
    "$EXTRA_DIR/iface_fn_call/iface_fn_call_domain.sx" "$EXTRA_DIR/ptr_alias/ptr_alias_dedup.sx" \
    "$EXTRA_DIR/xx_targets.sx" "$EXTRA_DIR/local_context_shadow.sx" "$EXTRA_DIR/generic_branch_native.sx" "$EXTRA_DIR/infer_error_return_block.sx" "$EXTRA_DIR/capture_autoref_struct_copy.sx" "$EXTRA_DIR/buildblock_default_only_iface.sx" <<'PY'
import os, platform, subprocess, sys
sys.dont_write_bytecode = True
sys.path.insert(0, "tests")
import selfhost_corpus_parity as corpus

sx_bin, sx_boot, arch, elf_dir, oracle_dir, vm, reject_count = sys.argv[1:8]
extra_cases = sys.argv[8:]
sfx = "." + arch
tools = corpus.SweepTools(sx_bin, sx_boot, arch, platform.system().lower(), elf_dir, oracle_dir, vm=vm)
cases = extra_cases + [
    "examples/modules/0707-modules-import-dir-scan-order.sx",
    "examples/protocols/0900-protocols-head-filters-nonprotocol-authors.sx",
    "examples/memory/0887-memory-context-extend-basic.sx",
    "examples/basic/0052-basic-slice-range-bounds.sx",
    "examples/basic/2841-basic-slice-header-word-place.sx",
    "examples/basic/2139-basic-match-header.sx",
    "examples/basic/2065-basic-whitespace-is-syntax.sx",
    "examples/basic/2076-basic-pure-failable-body-forms.sx",
    "examples/basic/2237-basic-capture-member-writes.sx",
    "examples/basic/an-inferred-return-reads-a-return-inside-an-expression.sx",
    "examples/types/type-defaults-to-void.sx",
    "examples/types/generic-struct-sets-its-default-through-impl-default.sx",
    "examples/types/global-payload-enum-bare-variant-from-run.sx",
    "examples/types/impl-default-receives-destination-slot-address.sx",
    "examples/types/an-impl-default-runs-on-each-slot-it-initializes.sx",
    "examples/types/a-self-block-runs-on-the-slot-its-literal-built.sx",
    "examples/types/global-any-null-and-default-compare-as-null.sx",
    "examples/types/anonymous-struct-coercion-is-positional.sx",
    "examples/types/0104-types-union.sx",
    "examples/types/0118-types-type-all-interactions.sx",
    "examples/types/0121-types-types.sx",
    "examples/types/0164-types-reflection-any-tag.sx",
    "examples/types/0166-types-union-promoted-member-lvalue.sx",
    "examples/types/0180-types-struct-const-globals.sx",
    "examples/types/0182-types-cast-compound-types.sx",
    "examples/types/0205-types-named-return-locals.sx",
    "examples/types/0207-types-named-return-defaults.sx",
    "examples/types/0210-types-multi-return-name-order.sx",
    "examples/types/0218-types-multi-return-generic-named.sx",
    "examples/types/optional-multi-return-gives-null-or-its-tuple.sx",
    "examples/types/0225-types-payload-enum-explicit-tag-payload-construct.sx",
    "examples/types/0805-types-alias-forward-element.sx",
    "examples/types/0860-types-any-field-view-aliasing.sx",
    "examples/types/0861-types-any-receiver-field-views.sx",
    "examples/types/0862-types-any-element-stride-views.sx",
    "examples/types/0863-types-any-raw-store-roundtrip.sx",
    "examples/types/0864-types-any-print-walker.sx",
    "examples/types/0866-types-inline-anon-annotations-shape-keyed.sx",
    "examples/types/0870-types-len-of-a-type.sx",
    "examples/types/0871-types-runtime-variant-reflection.sx",
    "examples/types/2219-types-reified-contract-categories.sx",
    "examples/types/2220-types-is-left-operands.sx",
    "examples/types/2230-types-reified-interface-array.sx",
    "examples/types/2242-types-boxed-value-views.sx",
    "examples/types/2248-types-boxed-optional-inner.sx",
    "examples/types/2301-types-enum-tag.sx",
    "examples/types/2392-types-any-semantic-integer-read.sx",
    "examples/types/2393-types-any-typed-storage.sx",
    "examples/types/2751-types-anonymous-annotation-defaults.sx",
    "examples/types/2864-types-untyped-shift-takes-context-type.sx",
    "examples/types/a-field-the-literal-supplies-needs-no-default.sx",
    "examples/types/a-global-default-ignores-an-untaken-cycle-branch.sx",
    "examples/types/a-global-default-keeps-a-view-into-the-global.sx",
    "examples/types/a-global-default-reads-another-global-through-its-address.sx",
    "examples/types/a-global-default-reads-another-whose-default-calls-extern.sx",
    "examples/types/a-global-default-reads-through-a-build-block-with-extern.sx",
    "examples/types/a-global-default-reads-through-a-captured-global-pointer.sx",
    "examples/types/a-global-default-reads-through-a-closure-argument.sx",
    "examples/types/a-global-default-reads-through-a-closure-return.sx",
    "examples/types/a-global-default-reads-through-a-deep-call-chain.sx",
    "examples/types/a-global-default-reads-through-a-deep-call-chain-with-extern.sx",
    "examples/types/a-global-default-reads-through-a-destructured-tuple-with-extern.sx",
    "examples/types/a-global-default-reads-through-a-picked-array-element-with-extern.sx",
    "examples/types/a-global-default-reads-through-a-stdlib-closure-argument-with-extern.sx",
    "examples/types/a-global-default-reads-through-address-and-calls-extern.sx",
    "examples/types/a-global-default-reads-through-an-array-element-with-extern.sx",
    "examples/types/a-global-default-runs-on-the-global.sx",
    "examples/types/a-global-default-takes-its-own-address-and-calls-extern.sx",
    "examples/types/global-defaults-hold-each-others-address.sx",
    "examples/types/global-defaults-hold-each-others-address-and-call-extern.sx",
    "examples/types/a-part-index-of-a-narrower-integer-type-selects-that-part.sx",
    "examples/types/a-type-sets-its-own-default-through-impl-default.sx",
    "examples/types/an-enum-variant-struct-payload-takes-its-field-defaults.sx",
    "examples/types/any-element-boxes-a-concrete-receiver.sx",
    "examples/types/named-return-slots-synthesize-after-control-tail.sx",
    "examples/types/negated-zero-float-keeps-its-sign-bit.sx",
    "examples/types/open-ended-slice-of-terminated-array-keeps-its-sentinel.sx",
    "examples/types/unterminated-array-decays-to-many-pointer-at-call.sx",
    "examples/protocols/0408-protocols-optional-protocol.sx",
    "examples/protocols/0880-protocols-optional-view-dispatch.sx",
    "examples/protocols/0883-protocols-view-dispatch-arg-targets.sx",
    "examples/protocols/0898-protocols-qualified-alias-abi.sx",
    "examples/protocols/1635-protocols-erasure-lvalue-single-eval.sx",
    "examples/protocols/2922-protocols-interface-call-passes-a-small-aggregate.sx",
    "examples/protocols/2128-protocols-void-param-pointer-sources.sx",
    "examples/protocols/0824-protocols-same-name-method-wrapped-own-wins.sx",
    "examples/protocols/interface-erasure-reads-module-alias-past-local-shadow.sx",
    "examples/protocols/inferred-impl-return-reads-param-field-and-local.sx",
    "examples/generics/2837-generics-optional-parameter-binds-payload.sx",
    "examples/generics/declarations-nested-in-a-generic-read-its-parameter.sx",
    "examples/generics/called-function-reads-its-file-over-generic-caller-parameter.sx",
    "examples/comptime/0640-comptime-payload-enum-value-param.sx",
    "examples/comptime/0642-comptime-value-param-generic-method.sx",
    "examples/comptime/2080-comptime-inline-body-exit-shapes.sx",
    "examples/comptime/2260-comptime-host-value-read.sx",
    "examples/comptime/a-function-the-value-of-a-body-run-carries-is-in-the-binary.sx",
    "examples/comptime/a-static-initializer-reads-the-default-context.sx",
    "examples/comptime/inline-for-over-types-declares-a-body-local-function-for-each-type.sx",
    "examples/comptime/run-instantiates-parameterized-interface-as-type-value.sx",
    "examples/comptime/run-returns-vector-with-its-lanes.sx",
    "examples/comptime/run-waits-for-a-later-group-to-declare-a-name-a-lambda-with-an-env-or-a-formation-parameter-reads.sx",
    "examples/comptime/variant-builds-the-enum-value-a-reflected-index-names.sx",
    "examples/closures/0302-closures-closures.sx",
    "examples/closures/0306-closures-closure-env-routes-through-context-allocator.sx",
    "examples/closures/0309-closures-literal-as-bare-fn-param.sx",
    "examples/closures/0314-closures-capture-failable-call.sx",
    "examples/closures/0325-closures-pipe-literal.sx",
    "examples/closures/2371-closures-lambda-signature-binds-an-enclosing-binder.sx",
    "examples/closures/callable-bound-lambda-hands-back-its-tail.sx",
    "examples/closures/a-pure-failable-lambda-returns-its-match-tail-error.sx",
    "examples/closures/formation-lambda-provenance.sx",
    "examples/closures/initializer-lambda-identity.sx",
    "examples/fluent/2020-fluent-init-store-into-slot.sx",
    "examples/fluent/2021-fluent-init-lvalue-snapshot.sx",
    "examples/fluent/2022-fluent-init-side-effect-order.sx",
    "examples/fluent/2034-fluent-init-multi-write.sx",
    "examples/fluent/2040-fluent-init-form-or-conform.sx",
    "examples/fluent/2041-fluent-init-site.sx",
    "examples/fluent/2105-fluent-init-ufcs-arity.sx",
    "examples/fluent/init-argument-instantiating-a-generic-binds-an-instance-method.sx",
    "examples/fluent/init-before-a-comptime-pack-forms-its-argument.sx",
    "examples/fluent/init-site-in-an-unannotated-function.sx",
    "examples/fluent/init-target-reads-call-and-instance-binders.sx",
    "examples/optionals/2259-optionals-terminated-slice-field-layout.sx",
    "examples/optionals/2697-optionals-an-optional-slice-is-the-size-of-the-slice.sx",
    "examples/optionals/optional-to-optional-conversion-copies-payload.sx",
    "examples/optionals/an-optional-destination-types-the-operands-of-an-operator-as-its-payload.sx",
    "examples/optionals/force-unwrap-after-a-build-block-passes-the-binding-to-a-call-stops-the-program.sx",
    "examples/errors/1008-errors-match-diverging-arms.sx",
    "examples/packs/0517-packs-pack-reflection-intrinsics.sx",
    "examples/packs/0528-packs-protocol-pack-methods.sx",
    "examples/packs/0529-packs-protocol-pack-parameterized.sx",
    "examples/packs/a-slice-variadic-converts-each-argument-to-its-element.sx",
    "examples/http/a-router-pattern-with-a-segment-after-its-star-panics.sx",
    "examples/errors/1033-errors-caller-site.sx",
    "examples/errors/1036-errors-failable-smoke.sx",
    "examples/errors/1040-errors-failable-closure-composition.sx",
    "examples/errors/1114-errors-payload-equality.sx",
    "examples/errors/1117-errors-named-payload-type.sx",
    "examples/errors/an-error-set-with-no-members-is-the-empty-set.sx",
    "examples/errors/error-integer-discriminant.sx",
    "examples/modules/2088-modules-namespaced-site-names-its-module.sx",
    "examples/modules/2797-modules-spread-surfaces.sx",
    "examples/modules/2798-modules-spread-parent-identity.sx",
    "examples/modules/2900-modules-hashmap-slice-keys-hash-by-content.sx",
    "examples/modules/own-declaration-hides-flat-import-of-another-kind.sx",
    "examples/modules/qualified-alias-layered-scope.sx",
    "examples/modules/qualified-alias-through-scope-spread.sx",
    "examples/modules/same-file-private-scope-members-resolve-qualified.sx",
    "examples/modules/local-type-hides-a-same-named-module-alias.sx",
    "examples/types/a-struct-constant-reads-the-types-where-it-is-written.sx",
    "examples/errors/1099-errors-payload-channel-forward.sx",
    "examples/errors/1100-errors-payload-channel-retype.sx",
    "examples/errors/an-empty-set-channel-is-written-inline.sx",
    "examples/generics/an-element-address-binds-a-pointer-parameter-to-its-element.sx",
    "examples/memory/1710-memory-volatile-load-store.sx",
    "examples/generics/an-anonymous-literal-binds-a-type-parameter-to-its-own-type.sx",
]

names = []
for src in cases:
    base = os.path.splitext(os.path.basename(src))[0]
    oracle_bin = os.path.join(oracle_dir, base)
    elf = os.path.join(elf_dir, f"{base}{sfx}")
    r = corpus.reference_program(tools, src, f"{tools.cpu()}-linux-gnu", oracle_bin, ["--opt", "0"])
    if r.returncode != 0:
        print(f"FAIL [extra oracle] {src}: {r.stderr.strip() or r.stdout.strip()}", file=sys.stderr)
        sys.exit(1)
    rb = subprocess.run([sx_boot, "build-native", "--arch", arch, src, "-o", elf, "--opt", "0"], capture_output=True, text=True)
    if rb.returncode != 0:
        print(f"FAIL [extra boot] {src}: {rb.stderr.strip()}", file=sys.stderr)
        sys.exit(1)
    names.append(base)

boot_results = tools.run_programs({base: os.path.join(elf_dir, f"{base}{sfx}") for base in names})
oracle_results = tools.run_programs({base: os.path.join(oracle_dir, base) for base in names}, tools.reference_run_timeout)
for src, base in zip(cases, names):
    elf, oracle_bin = os.path.join(elf_dir, f"{base}{sfx}"), os.path.join(oracle_dir, base)
    expected_exit = corpus.read_text(os.path.join(os.path.dirname(src), "expected", base + ".exit"))
    failure, retry = corpus.parity_failure(tools, boot_results[base], oracle_results[base],
                                           lambda: corpus.run_again(tools, elf, oracle_bin),
                                           int(expected_exit) if expected_exit is not None else None)
    if retry is not None:
        print(f"selfhost_core_parity [{arch}]: {base}: {retry}")
    if failure is not None:
        print(f"FAIL [extra/{arch}] {base}: {failure}", file=sys.stderr)
        sys.exit(1)

print(f"selfhost_core_parity [{arch}]: extra parity ({len(names)}/{len(names)}) and rejection ({reject_count}/{reject_count}) OK")
PY

CORPUS_DIR="$WORK/corpus"
mkdir -p "$CORPUS_DIR/elf" "$CORPUS_DIR/oracle"
python3 - "$SX_BIN" "$WORK/sx-boot" "$ARCH" "$CORPUS_DIR/elf" "$CORPUS_DIR/oracle" "$VM" <<'PY'
import concurrent.futures, glob, os, platform, sys
sys.dont_write_bytecode = True
sys.path.insert(0, "tests")
import selfhost_corpus_parity as corpus

sx_bin, sx_boot, arch, elf_dir, oracle_dir, vm = sys.argv[1:7]
sfx = "." + arch
tools = corpus.SweepTools(sx_bin, sx_boot, arch, platform.system().lower(), elf_dir, oracle_dir, vm=vm)

# On Linux AArch64 the reference lowers va_arg to a stack read even when
# the argument is in a register. Keep its result visible beside the goldens.
if arch == "arm64":
    from pathlib import Path

    sources = [
        "examples/ffi/1233-ffi-cvariadic-bare-tail.sx",
        "examples/ffi/1235-ffi-cvariadic-function-type.sx",
        "examples/ffi/1236-ffi-cvariadic-valist-boundary.sx",
        "examples/ffi/1288-ffi-cvariadic-promotion-widths.sx",
        "examples/ffi/1290-ffi-cvariadic-abi-linux-arm.sx",
        "examples/ffi/1295-ffi-cvariadic-generic.sx",
        "examples/ffi-jni/a-class-method-a-jni-class-declares-is-called-on-its-alias.sx",
        "examples/ffi-jni/a-jni-call-passes-its-arguments-through-a-c-variadic-tail.sx",
        "examples/ffi-jni/a-jni-method-argument-converts-to-its-parameter-type.sx",
        "examples/ffi-jni/a-jni-method-argument-takes-its-own-type-whatever-the-result-is-bound-to.sx",
        "tests/fixtures/aapcs64/variadic.sx",
    ]
    programs, expected = {}, {}
    triple = "aarch64-linux-gnu"
    target = [] if tools.host_os == "linux" else ["--target", triple, "--self-contained"]
    for src in sources:
        name = Path(src).stem
        golden = Path(src).parent / "expected" / name
        expected[name] = (int(golden.with_suffix(".exit").read_text()),
                          golden.with_suffix(".stdout").read_bytes().rstrip(b"\n"),
                          golden.with_suffix(".stderr").read_bytes().rstrip(b"\n"))
        for backend in ("llvm", "native", "reference"):
            key = backend + "__" + name
            binary = os.path.join(elf_dir, "aapcs64-" + backend + "-" + name)
            if backend == "reference":
                build = corpus.reference_program(tools, src, triple, binary, ["--opt", "0"])
            else:
                args = ["build", "--backend", "llvm"] + target if backend == "llvm" else ["build-native", "--arch", arch]
                build = tools.run([sx_boot, *args, src, "-o", binary, "--opt", "0"])
                if backend == "native" and build.returncode == 1 and corpus.native_restriction(build.stderr):
                    print(f"selfhost_core_parity [AAPCS64] {key}: {build.stderr.strip()}")
                    continue
            if build.returncode != 0 or not os.path.isfile(binary):
                sys.exit(f"FAIL [AAPCS64] {key} build: {build.stderr or 'no output file'}")
            programs[key] = binary
    results = tools.run_programs(programs)
    matches = {"native": 0, "llvm": 0, "reference": 0}
    for key in programs:
        backend, name = key.split("__", 1)
        run = results[key]
        actual = run.rc, run.out.rstrip(b"\n"), run.err.rstrip(b"\n")
        if run.signal is not None or actual != expected[name]:
            detail = f"{key}: {corpus.run_text(run)}, stdout={run.out[:100]!r}, stderr={run.err[:100]!r}"
            if backend != "reference" or run.rc is None:
                sys.exit(f"FAIL [AAPCS64] {detail}")
            print(f"selfhost_core_parity [AAPCS64] reference differs from expected: {detail}")
        else:
            matches[backend] += 1
    print(f"selfhost_core_parity [AAPCS64]: exit, stdout and stderr match the snapshots for "
          f"SX LLVM {matches['llvm']}/{len(sources)}, native {matches['native']}/{len(sources)} "
          f"({len(sources) - matches['native']} native restrictions), reference {matches['reference']}/{len(sources)}")

items = []
for d in sorted(os.listdir("examples")):
    dp = os.path.join("examples", d)
    if not os.path.isdir(dp):
        continue
    exp_dir = os.path.join(dp, "expected")
    if not os.path.isdir(exp_dir):
        continue
    for src in sorted(glob.glob(os.path.join(dp, "*.sx"))):
        base = os.path.splitext(os.path.basename(src))[0]
        if (
            os.path.exists(os.path.join(exp_dir, base + ".exit"))
            or os.path.exists(os.path.join(exp_dir, base + ".stdout"))
            or os.path.exists(os.path.join(exp_dir, base + ".stderr"))
        ):
            items.append((d, base, src, exp_dir))

by_kind = {}
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    for o in ex.map(lambda item: corpus.sweep_classify(tools, *item), items):
        by_kind.setdefault(o.kind, []).append(o)

def fail(kind, title, fmt, limit=None):
    found = by_kind.get(kind, [])
    for o in found[:limit]:
        print(f"FAIL [{title}] {o.category}/{o.name}: {fmt(o)}", file=sys.stderr)
    return len(found)

if fail("crash", "corpus crash", lambda o: f"rc={o.code} {o.detail}", 20):
    sys.exit(1)
if fail("invalid_accept", "corpus invalid accept", lambda o: f"prod_rc={o.code} {o.detail}", 20):
    sys.exit(1)
if fail("missing_output", "corpus missing output", lambda o: o.detail, 20):
    sys.exit(1)
false_rejects = fail("false_reject", "corpus false rejection",
                     lambda o: f"sx-boot exit {o.code}: {o.detail}")
uncovered = fail("uncovered_restriction", "corpus native restriction without LLVM coverage", lambda o: o.detail)
if false_rejects or uncovered:
    print(f"selfhost_core_parity [{arch}]: {false_rejects} false rejections, {uncovered} native restrictions without LLVM coverage", file=sys.stderr)
    sys.exit(1)

restricted = by_kind.get("restricted", [])
accepted = by_kind.get("accept", []) + [o for o in restricted if o.runs]

boot_results = tools.run_programs({f"{o.category}__{o.name}": os.path.join(elf_dir, f"{o.category}__{o.name}{sfx}")
                                   for o in accepted})
verdicts = {"match": [], "shared": [], "mismatch": [], "signal": [], "incomplete": []}
for o in accepted:
    v = corpus.sweep_verdict(tools, o, boot_results[f"{o.category}__{o.name}"])
    verdicts[v.kind].append((o, v))

for o, v in [ov for kind in ("match", "shared", "mismatch", "signal", "incomplete") for ov in verdicts[kind] if ov[1].retry]:
    print(f"selfhost_core_parity [{arch}]: {v.kind} after a run past the first limit: {o.category}/{o.name}: {v.retry}")
failed = [ov for kind in ("mismatch", "signal", "incomplete") for ov in verdicts[kind]]
for o, v in failed[:20]:
    print(f"FAIL [corpus/{arch}] {o.category}/{o.name}: {v.kind}: {v.text}", file=sys.stderr)
if failed:
    sys.exit(1)

for o in restricted:
    print(f"selfhost_core_parity [{arch}]: native restriction: {o.category}/{o.name}: {o.detail}")
for o, v in sorted(verdicts["shared"], key=lambda ov: ov[1].text):
    print(f"selfhost_core_parity [{arch}]: the program of each compiler differs from the expected files: {o.category}/{o.name}: {v.text}")
skips = {}
for o in by_kind.get("skip", []):
    skips.setdefault(o.detail, []).append(f"{o.category}/{o.name}")
for why in sorted(skips):
    print(f"selfhost_core_parity [{arch}]: skipped ({why}): {len(skips[why])}: {' '.join(skips[why])}")
print(
    f"selfhost_core_parity [{arch}]: corpus sweep OK "
    f"(checked={len(items)}, run={len(accepted)}, native restrictions={len(restricted)}, "
    f"rejected by both={len(by_kind.get('reject', []))}, skipped={len(by_kind.get('skip', []))}, "
    f"agree with the expected files={len(verdicts['match'])}, differ from them on both={len(verdicts['shared'])}, "
    f"0 compiler crashes, 0 false rejections, 0 invalid accepts, 0 missing outputs, 0 mismatches, "
    f"0 unexpected signals, 0 runs past the retry limit)"
)
PY
