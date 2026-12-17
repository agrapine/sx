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

mkdir -p "$work/feature_ref"
cat > "$work/probe_frem_typeinfo.sx" << 'EOF'
@import "modules/std.sx";

Padded :: struct { a: u8; b: i64; c: u16; }
EmptyStruct :: struct {}
Color :: enum { red; green; blue; }
SignedEnum :: enum i32 { neg = -5; zero = 0; big = 1000; }
PayloadEnum :: enum { none; num: i64; pair: Padded; }
Overlay :: union { asInt: i64; bytes: [8]u8; }
MyErr :: error { badInput; ioFail: i32; }

bits64 :: (x: f64) -> u64 { return @reinterpret(u64, x); }
from64 :: (b: u64) -> f64 { return @reinterpret(f64, b); }
bits32 :: (x: f32) -> u32 { return @reinterpret(u32, x); }
from32 :: (b: u32) -> f32 { return @reinterpret(f32, b); }

check64 :: (label: string, x: f64, y: f64) {
    r := x % y;
    if r != r {
        print("f64 {}: NaN\n", label);
    } else {
        print("f64 {}: {} bits={}\n", label, r, bits64(r));
    }
}

check32 :: (label: string, x: f32, y: f32) {
    r := x % y;
    if r != r {
        print("f32 {}: NaN\n", label);
    } else {
        print("f32 {}: {} bits={}\n", label, r as f64, bits32(r));
    }
}

describeTi :: (tp: Type) -> string {
    match @typeInfo(tp) {
        case .struct: |si| {
            if si.fields.len == 0 { return "struct empty"; }
            return format("struct n={} f0={}@{}#{} f1={}@{}#{}", si.fields.len,
                si.fields[0].name, si.fields[0].offset, si.fields[0].index,
                si.fields[1].name, si.fields[1].offset, si.fields[1].index);
        }
        case .enum: |ei| {
            return format("enum n={} tag={} off={} v0={}={} v2={}={}",
                ei.fields.len, @typeName(ei.tag), ei.tagOffset,
                ei.fields[0].name, ei.fields[0].value,
                ei.fields[2].name, ei.fields[2].value);
        }
        case .union: |ui| {
            return format("union n={} a0={}:{} a1={}:{}",
                ui.arms.len, ui.arms[0].name, @typeName(ui.arms[0].type),
                ui.arms[1].name, @typeName(ui.arms[1].type));
        }
        case .error: |er| {
            return format("error n={} m0={}:{} m1={}:{}",
                er.members.len,
                er.members[0].name, @typeName(er.members[0].payload),
                er.members[1].name, @typeName(er.members[1].payload));
        }
        case .int: |ii| { return format("int {} sig={}", ii.bits, ii.signed); }
        case .float: |fi| { return format("float {}", fi.bits); }
        case .array: |ai| { return format("array [{}]{} sent={}", ai.len, @typeName(ai.elem), ai.sentinel); }
        case .vector: |vi| { return format("vector <{}>{}", vi.len, @typeName(vi.elem)); }
        case .slice: |sl| { return format("slice {} sent={}", @typeName(sl.elem), sl.sentinel); }
        case .pointer: |pi| { return format("ptr {} sent={}", @typeName(pi.pointee), pi.sentinel); }
        case .manyPointer: |pi| { return format("mptr {} sent={}", @typeName(pi.pointee), pi.sentinel); }
        case .optional: |oi| { return format("opt {}", @typeName(oi.inner)); }
        case .bool: { return "bool"; }
        case .void: { return "void"; }
        case .any: { return "any"; }
        case .typeValue: { return "typeValue"; }
        else: { return "other"; }
    }
    return "?";
}

main :: () {
    inf64 := from64(0x7FF0000000000000);
    nan64 := from64(0x7FF8000000000000);
    check64("sign_x", -7.5, 2.0);
    check64("ax_lt_ay", 1.25, -2.5);
    check64("ax_eq_ay", -2.0, 2.0);
    check64("zero_reduce", -4.0, 2.0);
    check64("long_reduce", 1.0e300, -6.5);
    check64("subnorm_xy", from64(3), from64(2));
    check64("subnorm_res", from64(0x8010000000000003), from64(0x0010000000000002));
    check64("y_inf", 3.5, inf64);
    check64("y_zero", 1.0, 0.0);
    check64("x_inf", inf64, 1.0);
    check64("y_nan", 1.0, nan64);

    inf32 := from32(0x7F800000);
    nan32 := from32(0x7FC00000);
    check32("sign_x", (-7.5) as f32, 2.0 as f32);
    check32("ax_lt_ay", 1.25 as f32, (-2.5) as f32);
    check32("ax_eq_ay", (-2.0) as f32, 2.0 as f32);
    check32("zero_reduce", (-4.0) as f32, 2.0 as f32);
    check32("long_reduce", (1.0e38) as f32, (-3.5) as f32);
    check32("subnorm_xy", from32(3), from32(2));
    check32("subnorm_res", from32(0x80800003), from32(0x00800002));
    check32("y_inf", 3.5 as f32, inf32);
    check32("y_zero", 1.0 as f32, 0.0 as f32);
    check32("x_inf", inf32, 1.0 as f32);
    check32("y_nan", 1.0 as f32, nan32);

    va : @Vector(4, f32) = .[-7.5, 7.5, -4.0, 1.25];
    vb : @Vector(4, f32) = .[2.0, -2.0, 2.0, 2.5];
    vc := va % vb;
    print("vec4f32: {} {} {} {}\n", vc[0] as f64, vc[1] as f64, bits32(vc[2]), vc[3] as f64);

    vd : @Vector(2, f64) = .[-7.5, 1.0e20];
    ve : @Vector(2, f64) = .[2.0, 3.0];
    vf := vd % ve;
    print("vec2f64: {} {}\n", vf[0], vf[1]);

    av : any = Overlay{ asInt = 5 };
    pe : PayloadEnum = .none;
    se : SignedEnum = .neg;
    es : EmptyStruct = .{};
    ps : Padded = .{ a = 1, b = 2, c = 3 };
    me : MyErr = .badInput;
    ptrVal : *u8 = *ps.a;
    optVal : ?i64 = null;
    ts : [19]Type = .[
        @typeOf(ps), @typeOf(es), @typeOf(Color.red), @typeOf(se), @typeOf(pe), @typeOf(av), @typeOf(me),
        i16, u64, f32, [2:7]i64, [4]f32, @Vector(4, f32),
        string, [:0]u8, @typeOf(ptrVal), [*:0]u8, @typeOf(optVal), bool
    ];
    i := 0;
    while i < 19 {
        print("ti[{}]: {}\n", i, describeTi(ts[i]));
        i += 1;
    }
}
EOF

cat > "$work/probe_error_payload.sx" << 'EOF'
@import "modules/std.sx";

TagOnly :: error { Alpha; Beta };
Small   :: error { S: i32; Empty };
Wide    :: error { Bare; Num: i64; Box: struct { a: i32 = 5; b: i64 = 9 } };
SmallW  :: TagOnly | Small;
WideW   :: TagOnly | Small | Wide;

makeTagOnly :: (k: i64) -> (i64, !TagOnly) {
    if k == 1 { raise .Alpha; }
    if k == 2 { raise .Beta; }
    return k;
}

makeSmall :: (k: i64) -> (i64, !Small) {
    if k == 1 { raise Small.S{77}; }
    if k == 2 { raise Small.Empty; }
    return k;
}

makeWide :: (k: i64) -> (i64, !Wide) {
    if k == 1 { raise Wide.Num{123456789}; }
    if k == 2 { raise Wide.Box{ a = 11, b = 222 }; }
    if k == 3 { raise Wide.Bare; }
    return k;
}

widenToSmallW :: (k: i64) -> (i64, !SmallW) { return makeTagOnly(k); }
widenSmallToWideW :: (k: i64) -> (i64, !WideW) { return makeSmall(k); }
widenTagToWideW :: (k: i64) -> (i64, !WideW) { return makeTagOnly(k); }
narrowWideToBare :: (k: i64) -> (i64, !) { return makeWide(k); }

main :: () {
    _, e1 := makeSmall(1);
    print("small_eq={} small_ne={}\n", e1 == Small.S, e1 != Small.Empty);
    v1 := match e1 {
        case .S: |x| x;
        case .Empty: -1;
    };
    print("small_pay={}\n", v1);

    _, e2 := makeWide(1);
    _, e3 := makeWide(2);
    _, e4 := makeWide(3);
    _, eok := makeWide(9);
    print("wide_eq={} wide_ne={} bare_eq={}\n", e2 == Wide.Num, e2 != Wide.Bare, e4 == Wide.Bare);
    print("wide_truthy={} ok_truthy={}\n", if e2 then 1 else 0, if eok then 1 else 0);
    m2 := match e2 {
        case .Bare: -1;
        case .Num: |n| n;
        case .Box: |bx| bx.b * 100 + bx.a;
    };
    m3 := match e3 {
        case .Bare: -1;
        case .Num: |n| n;
        case .Box: |bx| bx.b * 100 + bx.a;
    };
    m4 := match e4 {
        case .Bare: -1;
        case .Num: |n| n;
        case .Box: |bx| bx.b * 100 + bx.a;
    };
    print("m2={} m3={} m4={}\n", m2, m3, m4);

    _, sw := widenToSmallW(1);
    print("sw_eq={}\n", sw == TagOnly.Alpha);

    _, ww1 := widenSmallToWideW(1);
    w1 := match ww1 {
        case .S: |s| s;
        else: -1;
    };
    _, ww2 := widenTagToWideW(2);
    print("ww1={} ww2_eq={}\n", w1, ww2 == TagOnly.Beta);

    nb := narrowWideToBare(2) catch { 99 };
    nb_ok := narrowWideToBare(5) catch { 99 };
    print("nb={} nb_ok={}\n", nb, nb_ok);
}
EOF

cat > "$work/probe_const_aggregates.sx" << 'EOF'
@import "modules/std.sx";

Pair :: struct { x: i32; y: i64; }
Overlay :: union { asInt: u64; bytes: [8]u8; }
GuardedOverlay :: struct { u: Overlay; guard: u64; }
SmallEnum :: enum u8 { empty; val: u16; }
PayEnum :: enum { none; num: i64; pair: Pair; }
GlobErr :: error { bare; code: i32; pair: Pair; }
HeldErr :: struct { e: GlobErr; }

failGlob :: (k: i32) -> (i32, !GlobErr) {
    if k == 0 { raise .bare; }
    if k == 1 { raise .code{777}; }
    raise .pair{ x = 5, y = 88 };
}

mkGuarded :: () -> GuardedOverlay { return .{ u = .{ asInt = 0x0102030405060708 }, guard = 0xDEADBEEFCAFEBABE }; }
mkSmallEnum :: () -> SmallEnum { return .val(0x1234); }
mkEnumNum :: () -> PayEnum { return .num(987654321); }
mkEnumPair :: () -> PayEnum { return .pair(.{ x = 13, y = 4200 }); }
mkHeldErr :: (k: i32) -> HeldErr { _, e := failGlob(k); return .{ e = e }; }
mkOptU8 :: (some: bool) -> ?u8 { if some { return 42; } return null; }
mkOptPair :: (some: bool) -> ?Pair { if some { return .{ x = 10, y = 20 }; } return null; }
mkOptStr :: (some: bool) -> ?string { if some { return "hello"; } return null; }
mkOptHb :: (some: bool) -> ?@int(7, .unsigned) { if some { return 55; } return null; }

G_GUARDED   : GuardedOverlay = @run mkGuarded();
G_SMALL_E   : SmallEnum = @run mkSmallEnum();
G_ENUM_NONE : PayEnum = .none;
G_ENUM_NUM  : PayEnum = @run mkEnumNum();
G_ENUM_PAIR : PayEnum = @run mkEnumPair();
G_ERR_BARE  : HeldErr = @run mkHeldErr(0);
G_ERR_CODE  : HeldErr = @run mkHeldErr(1);
G_ERR_PAIR  : HeldErr = @run mkHeldErr(2);
G_OPT_U8_S  : ?u8 = @run mkOptU8(true);
G_OPT_U8_N  : ?u8 = @run mkOptU8(false);
G_OPT_P_S   : ?Pair = @run mkOptPair(true);
G_OPT_P_N   : ?Pair = @run mkOptPair(false);
G_OPT_STR_S : ?string = @run mkOptStr(true);
G_OPT_STR_N : ?string = @run mkOptStr(false);
G_OPT_HB_S  : ?@int(7, .unsigned) = @run mkOptHb(true);
G_OPT_HB_N  : ?@int(7, .unsigned) = @run mkOptHb(false);

readG :: (g: *GuardedOverlay) -> u64 { return g.u.asInt ^ g.guard; }
readSmallE :: (e: *SmallEnum) -> i64 {
    return match e.* {
        case .empty: -1;
        case .val: |v| v as i64;
    };
}
readE :: (e: *PayEnum) -> i64 {
    return match e.* {
        case .none: -1;
        case .num: |n| n;
        case .pair: |p| p.y + p.x;
    };
}
readErr :: (h: *HeldErr) -> i64 {
    return match h.e {
        case .bare: -1;
        case .code: |c| c;
        case .pair: |p| p.y * 10 + p.x;
    };
}

main :: () {
    print("union={} guard={} xor={}\n", G_GUARDED.u.asInt, G_GUARDED.guard, readG(*G_GUARDED));
    print("enums={} {} {} {}\n", readSmallE(*G_SMALL_E), readE(*G_ENUM_NONE), readE(*G_ENUM_NUM), readE(*G_ENUM_PAIR));
    print("errs={} {} {}\n", readErr(*G_ERR_BARE), readErr(*G_ERR_CODE), readErr(*G_ERR_PAIR));
    u8s : i64 = -1;
    if v := G_OPT_U8_S { u8s = v as i64; }
    u8n : i64 = -1;
    if v := G_OPT_U8_N { u8n = v as i64; }
    ps : i64 = -1;
    if p := G_OPT_P_S { ps = p.x + p.y; }
    pn : i64 = -1;
    if p := G_OPT_P_N { pn = p.x + p.y; }
    hbs : i64 = -1;
    if h := G_OPT_HB_S { hbs = h as i64; }
    hbn : i64 = -1;
    if h := G_OPT_HB_N { hbn = h as i64; }
    ss : string = G_OPT_STR_S ?? "NONE";
    sn : string = G_OPT_STR_N ?? "NONE";
    print("opts={} {} {} {} {} {} {} {}\n", u8s, u8n, ps, pn, hbs, hbn, ss, sn);
}
EOF

cat > "$work/probe_failable_main_ok.sx" << 'EOF'
E :: error { Fail };
step :: (ok: bool) -> (i32, !E) {
    if !ok { raise .Fail; }
    return 42;
}
main :: () -> (i32, !E) {
    v := try step(true);
    return v;
}
EOF

cat > "$work/probe_failable_main_err.sx" << 'EOF'
E :: error { Fail };
step :: (ok: bool) -> (i32, !E) {
    if !ok { raise .Fail; }
    return 42;
}
main :: () -> (i32, !E) {
    v := try step(false);
    return v;
}
EOF

cat > "$work/probe_failable_main_sret_ok.sx" << 'EOF'
BigErr :: error { Big: struct { a: i64; b: i64 } };
step :: (ok: bool) -> (i32, !BigErr) {
    if !ok { raise BigErr.Big{ a = 1, b = 2 }; }
    return 37;
}
main :: () -> (i32, !BigErr) {
    v := try step(true);
    return v;
}
EOF

cat > "$work/probe_failable_main_sret_err.sx" << 'EOF'
BigErr :: error { Big: struct { a: i64; b: i64 } };
step :: (ok: bool) -> !BigErr {
    if !ok { raise BigErr.Big{ a = 10, b = 20 }; }
    return;
}
main :: () -> !BigErr {
    try step(false);
    return;
}
EOF

cat > "$work/probe_type_eq_branch.sx" << 'EOF'
@import "modules/std.sx";

cmpTypes :: (a: Type, b: Type) -> bool { return a == b; }
neTypes  :: (a: Type, b: Type) -> bool { return a != b; }
checkCond :: (n: i64) -> i64 {
    if n { return 1; }
    return 0;
}
Dirty12 :: union { raw: u16; narrow: @int(12, .unsigned); }
checkSwitch12 :: (v: @int(12, .unsigned)) -> i64 {
    return match v {
        case 0: 10;
        case 42: 20;
        case 4095: 30;
        else: 99;
    };
}

main :: () {
    v1 : struct { x: i64 = 1 } = .{};
    v2 : struct { x: i64 = 2 } = .{};
    v3 : struct { x: i64 } = .{ x = 3 };
    t1 : Type = @typeOf(v1);
    t2 : Type = @typeOf(v2);
    t3 : Type = @typeOf(v3);
    av : any = v1;
    print("type_eq={} {} {} ne={} any_eq={}\n",
        cmpTypes(t1, t2), cmpTypes(t1, t3), cmpTypes(t1, i64),
        neTypes(t1, t2), cmpTypes(@typeOf(av), t2));
    print("cond={} {} {}\n", checkCond(0x100), checkCond(0x10000), checkCond(0));
    d : Dirty12 = .{ raw = 0xF02A };
    a12 : @int(12, .unsigned) = d.narrow;
    b12 : @int(12, .unsigned) = 4095;
    print("sw12={} {}\n", checkSwitch12(a12), checkSwitch12(b12));
}
EOF

FEATURE_PARITY_SPECS=(
    "2168-div-mod-parity|examples/comptime/2168-comptime-run-div-mod-parity.sx"
    "0857-type-info-match|examples/types/0857-types-runtime-type-info-match.sx"
    "0858-type-info-aot|examples/types/0858-types-runtime-type-info-aot.sx"
    "2898-slice-sentinel|examples/types/2898-types-slice-reflection-carries-sentinel.sx"
    "frem-typeinfo-edges|$work/probe_frem_typeinfo.sx"
    "error-payload|$work/probe_error_payload.sx"
    "const-aggregates|$work/probe_const_aggregates.sx"
    "failable-main-ok|$work/probe_failable_main_ok.sx"
    "failable-main-err|$work/probe_failable_main_err.sx"
    "failable-main-sret-ok|$work/probe_failable_main_sret_ok.sx"
    "failable-main-sret-err|$work/probe_failable_main_sret_err.sx"
    "type-eq-branch|$work/probe_type_eq_branch.sx"
)
for spec in "${FEATURE_PARITY_SPECS[@]}"; do
    name="${spec%%|*}"
    src="${spec#*|}"
    "$SX_BIN" build "$src" -o "$work/feature_ref/$name.oracle" >/dev/null
    set +e
    "$work/feature_ref/$name.oracle" > "$work/feature_ref/$name.out" 2>/dev/null
    echo "$?" > "$work/feature_ref/$name.rc"
    set -e
done

run_arch() {
    local arch="$1" triple="$2" vm="$3"
    local stage="$work/$arch"
    mkdir -p "$stage"
    local count=0
    while IFS= read -r base; do
        [ -z "$base" ] && continue
        "$SX_BIN" ir-bin --target "$triple" "examples/basic/$base.sx" -o "$stage/$base.sir"
        "$work/sx-native" --arch "$arch" "$stage/$base.sir" -o "$stage/$base.$arch"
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

    "$SX_BIN" ir-bin --target "$triple" compiler/boot_lint.sx -o "$stage/boot_lint.sir"
    "$SX_BIN" ir-bin --target "$triple" compiler/frontend/main.sx -o "$stage/sx_parse.sir"
    "$SX_BIN" ir-bin --target "$triple" compiler/backend/native/main.sx -o "$stage/sx_native.sir"
    "$SX_BIN" ir-bin --target "$triple" compiler/backend/llvm/main.sx -o "$stage/sx_llvm.sir"

    "$work/sx-native" --arch "$arch" "$stage/boot_lint.sir" -o "$stage/boot_lint.$arch"
    "$work/sx-native" --arch "$arch" "$stage/sx_parse.sir" -o "$stage/sx_parse.$arch"
    "$work/sx-native" --arch "$arch" "$stage/sx_native.sir" -o "$stage/sx_native_gen1.$arch"
    "$work/sx-native" --arch "$arch" "$stage/sx_llvm.sir" -o "$stage/sx_llvm.$arch"

    "$work/sx-llvm" --target "$triple" "$stage/boot_lint.sir" -o "$stage/ref_boot_lint.ll"

    python3 - "$arch" "$triple" "$stage" "$work" "$vm" <<'PY'
import io, os, platform, subprocess, sys, tarfile

arch, triple, stage, work, vm = sys.argv[1:6]

entries = [
    (os.path.join(stage, f"boot_lint.{arch}"), f"boot_lint.{arch}"),
    (os.path.join(stage, f"sx_parse.{arch}"), f"sx_parse.{arch}"),
    (os.path.join(stage, f"sx_native_gen1.{arch}"), f"sx_native_gen1.{arch}"),
    (os.path.join(stage, f"sx_llvm.{arch}"), f"sx_llvm.{arch}"),
    (os.path.join(stage, "sx_native.sir"), "sx_native.sir"),
    (os.path.join(stage, "boot_lint.sir"), "boot_lint.sir"),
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

    # 3. sx-native self-host fixed point (gen1 compiles sx_native.sir -> gen2, cmp gen1 gen2)
    sn2 = os.path.join(td, f"sx_native_gen2.{arch}")
    r = subprocess.run([sn1, "--arch", arch, "sx_native.sir", "-o", sn2], cwd=td, capture_output=True, timeout=180)
    if r.returncode != 0:
        raise AssertionError(f"sx-native gen1->gen2 failed: rc={r.returncode} out={r.stdout!r} err={r.stderr!r}")
    if (os.stat(sn2).st_mode & stat.S_IXUSR) == 0:
        raise AssertionError("sx-native gen2 is not executable after chmod")
    check_static_elf64(sn2)
    b1 = open(sn1, "rb").read()
    b2 = open(sn2, "rb").read()
    if b1 != b2:
        raise AssertionError(f"sx-native fixed-point mismatch: gen1={len(b1)}B gen2={len(b2)}B")

    # 4. sx-llvm on boot_lint.sir
    got_ll = os.path.join(td, "got_boot_lint.ll")
    r = subprocess.run([sl, "--target", triple, "boot_lint.sir", "-o", got_ll], cwd=td, capture_output=True, timeout=180)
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
    local sir="$work/reject_${arch}_${label}.sir"
    local out_bin="$work/reject_${arch}_${label}.elf"
    "$SX_BIN" ir-bin --target "$triple" "$src" -o "$sir"
    local out=""
    local rc=0
    set +e
    out="$("$work/sx-native" --arch "$arch" "$sir" -o "$out_bin" 2>&1)"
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
    cat > "$work/probe_extern_global.sx" << 'EOF'
@import "modules/std.sx";
ext_sym : i64 @extern("sx_probe_ext_global");
main :: () {
    print("{}\n", ext_sym);
}
EOF
    check_reject "$arch" "$triple" "extern" "$work/probe_extern.sx" "unsupported extern function: access"
    check_reject "$arch" "$triple" "extern_global" "$work/probe_extern_global.sx" "unsupported extern global: sx_probe_ext_global"
    check_reject "$arch" "$triple" "builtin" "$work/probe_builtin.sx" "unsupported builtin: math_sin"
    check_reject "$arch" "$triple" "opcode" "examples/types/0902-types-open-set-dispatch.sx" "unsupported opcode: open_set_tag_of"
    echo "native_parity [$arch]: unsupported extern/global/builtin/opcode rejection OK"
}

run_feature_parity_checks() {
    local arch="$1" triple="$2" vm="$3"
    local stage="$work/feature_$arch"
    mkdir -p "$stage"
    for spec in "${FEATURE_PARITY_SPECS[@]}"; do
        local name="${spec%%|*}"
        local src="${spec#*|}"
        "$SX_BIN" ir-bin --target "$triple" "$src" -o "$stage/$name.sir" >/dev/null
        "$work/sx-native" --arch "$arch" "$stage/$name.sir" -o "$stage/$name.$arch"
    done

    python3 - "$arch" "$stage" "$work/feature_ref" "$vm" <<'PY'
import base64, io, json, os, platform, subprocess, sys, tarfile

arch, stage, ref_dir, vm = sys.argv[1:5]
sfx = "." + arch
bins = sorted(f for f in os.listdir(stage) if f.endswith(sfx))

runner_py = """
import base64, json, os, subprocess, sys, tarfile, tempfile
sfx = "." + sys.argv[1]
with tempfile.TemporaryDirectory() as td:
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tf:
        tf.extractall(td)
    res = {}
    for name in sorted(os.listdir(td)):
        if not name.endswith(sfx): continue
        p = os.path.join(td, name)
        os.chmod(p, 0o755)
        base = name[:-len(sfx)]
        r = subprocess.run([p], capture_output=True, timeout=15)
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

if native_match:
    cmd = ["python3", "-c", runner_py, arch]
else:
    cmd = ["limactl", "shell", vm, "--", "python3", "-c", runner_py, arch]

proc = subprocess.run(cmd, input=buf.getvalue(), capture_output=True, check=True)
results = json.loads(proc.stdout.decode())

failed = 0
for name in bins:
    base = name[:-len(sfx)]
    got_rc, b64 = results[base]
    got_out = base64.b64decode(b64)
    exp_rc = open(os.path.join(ref_dir, base + ".rc")).read().strip()
    exp_out = open(os.path.join(ref_dir, base + ".out"), "rb").read()
    if got_rc != exp_rc or got_out != exp_out:
        failed += 1
        print(f"FAIL [{arch}] feature/{base}: rc={got_rc} (exp {exp_rc}) out={got_out[:120]!r} (exp {exp_out[:120]!r})")

print(f"native_parity [{arch}]: feature parity {len(bins) - failed}/{len(bins)} exact pass (zero-libc static ELF64)")
if failed:
    sys.exit(1)
PY
}

if [ "$arch_mode" = "arm64" ] || [ "$arch_mode" = "both" ]; then
    run_arch arm64 aarch64-linux "$arm64_vm"
    run_feature_parity_checks arm64 aarch64-linux "$arm64_vm"
    run_selfhost_checks arm64 aarch64-linux "$arm64_vm"
    run_reject_checks arm64 aarch64-linux
fi
if [ "$arch_mode" = "x86_64" ] || [ "$arch_mode" = "both" ]; then
    run_arch x86_64 x86_64-linux "$x86_vm"
    run_feature_parity_checks x86_64 x86_64-linux "$x86_vm"
    run_selfhost_checks x86_64 x86_64-linux "$x86_vm"
    run_reject_checks x86_64 x86_64-linux
fi
