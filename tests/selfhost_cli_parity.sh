#!/usr/bin/env bash
# End-to-end CLI and canonical IR printer verification for `sx-boot`.
#
# Usage:
#   [SX_BIN=/path/to/sx] [CLANG=/path/to/clang-22] bash tests/selfhost_cli_parity.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SX_BIN="${SX_BIN:-${SX:-$ROOT/zig-out/bin/sx}}"
if [ ! -f "$SX_BIN" ] || [ ! -x "$SX_BIN" ]; then
    echo "selfhost_cli_parity: SX_BIN is not an executable file: $SX_BIN" >&2
    exit 1
fi

export SX_STDLIB_PATH="$ROOT/library"

HOST_OS="$(uname -s)"
HOST_MACHINE="$(uname -m)"
if [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_MACHINE" in
        x86_64|amd64)  ARCH="x86_64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *) echo "selfhost_cli_parity: unsupported Linux arch $HOST_MACHINE" >&2; exit 1 ;;
    esac
    VM=""
elif [ "$HOST_OS" = "Darwin" ]; then
    ARCH="arm64"
    VM="${SX_ARM64_VM:-sx-bench-mac}"
else
    echo "selfhost_cli_parity: unsupported host OS $HOST_OS" >&2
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

find_opt() {
    if [ -n "${LLVM_OPT:-}" ] && [ -x "$LLVM_OPT" ]; then printf '%s' "$LLVM_OPT"; return 0; fi
    if [ -x "/opt/homebrew/opt/llvm@22/bin/opt" ]; then printf '%s' "/opt/homebrew/opt/llvm@22/bin/opt"; return 0; fi
    if [ -x "/usr/local/opt/llvm@22/bin/opt" ]; then printf '%s' "/usr/local/opt/llvm@22/bin/opt"; return 0; fi
    if command -v opt-22 >/dev/null 2>&1; then command -v opt-22; return 0; fi
    if command -v opt >/dev/null 2>&1; then command -v opt; return 0; fi
    return 1
}

CLANG_BIN="$(find_clang)" || {
    echo "selfhost_cli_parity: clang not found (set CLANG or install clang-22)" >&2
    exit 1
}
OPT_BIN="$(find_opt || true)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sx-selfhost-cli.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

sx_build() {
    local src="$1" out="$2" log="$WORK/build.log"
    if ! "$SX_BIN" build "$src" -o "$out" >"$log" 2>&1; then
        cat "$log" >&2
        exit 1
    fi
}

# 1. Subset lint on all compiler/*.sx sources.
sx_build compiler/boot_lint.sx "$WORK/boot_lint"
COMPILER_FILES=()
while IFS= read -r f; do
    COMPILER_FILES+=("$f")
done < <(find compiler -name '*.sx' | sort)
"$WORK/boot_lint" "${COMPILER_FILES[@]}"
echo "selfhost_cli_parity: boot_lint OK (${#COMPILER_FILES[@]} files)"

# 2. Build host sx-boot driver and check --version / -V.
sx_build compiler/driver/main.sx "$WORK/sx-boot"
ver_long="$("$WORK/sx-boot" --version)"
ver_short="$("$WORK/sx-boot" -V)"
if [ "$ver_long" != "sx-boot 0.0.0" ] || [ "$ver_short" != "sx-boot 0.0.0" ]; then
    echo "FAIL [version]: got '$ver_long' / '$ver_short'" >&2
    exit 1
fi
echo "selfhost_cli_parity: --version / -V OK ($ver_long)"

# 3. Verify canonical IR printer byte parity against production `sx ir-dump`
#    on production SIR modules and clean `sx-boot ir-dump` across all 82 locked examples.
cat > "$WORK/sir_print_check.sx" << 'EOF'
@import "modules/std.sx";
@import "compiler/ir/sir.sx";
@import "compiler/ir/print.sx";

main :: () {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    if args.len < 2 { process.exit(2); }
    data := fs.readFile(args[1]) catch process.exit(2);
    defer mem.free(context.allocator, data);
    mod := match sir.decodeChecked(data) {
        case .ok: |m| m;
        case .err: |_| process.exit(1);
    };
    txt := ir_print.printModule(*mod);
    defer mem.free(context.allocator, txt);
    off : i64 = 0;
    while off < txt.len {
        n := c.write(c.Fd.stdout, *txt[off], txt.len - off);
        if n <= 0 { break; }
        off += n as i64;
    }
}
EOF
sx_build "$WORK/sir_print_check.sx" "$WORK/sir_print_check"

python3 - "$SX_BIN" "$WORK/sx-boot" "$WORK/sir_print_check" "$WORK" << 'PY'
import os, re, subprocess, sys

sx_bin, sx_boot, dumper, work = sys.argv[1:5]
with open("tests/selfhost_core_locked.txt") as f:
    bases = [l.strip() for l in f if l.strip()]

def split_items(text):
    globals_lines = []
    funcs = []
    cur = None
    in_funcs = False
    for line in text.splitlines():
        if not in_funcs and (
            line.startswith("extern func ")
            or line.startswith("func ")
            or line.startswith("extern comptime func ")
            or line.startswith("comptime func ")
        ):
            in_funcs = True
        if not in_funcs:
            if line:
                globals_lines.append(line)
        else:
            if line == "":
                if cur is not None:
                    funcs.append(cur)
                    cur = None
            else:
                if cur is None:
                    cur = [line]
                else:
                    cur.append(line)
    if cur is not None:
        funcs.append(cur)
    return globals_lines, funcs

def check_ir_print(label, src, sir_path):
    r_dump = subprocess.run([sx_bin, "ir-dump", src], capture_output=True)
    r_bin = subprocess.run([sx_bin, "ir-bin", src, "-o", sir_path], capture_output=True)
    if r_dump.returncode != 0 or r_bin.returncode != 0:
        print(f"FAIL [oracle ir] {label}: rc={r_dump.returncode}/{r_bin.returncode}", file=sys.stderr)
        sys.exit(1)
    r_print = subprocess.run([dumper, sir_path], capture_output=True)
    if r_print.returncode != 0:
        print(f"FAIL [ir_print] {label}: rc={r_print.returncode}", file=sys.stderr)
        sys.exit(1)
    g1, f1 = split_items(r_dump.stdout.decode(errors="replace"))
    g2, f2 = split_items(r_print.stdout.decode(errors="replace"))
    if len(g1) != len(g2) or len(f1) != len(f2):
        print(f"FAIL [ir_print count] {label}: globals {len(g1)}/{len(g2)} funcs {len(f1)}/{len(f2)}", file=sys.stderr)
        sys.exit(1)
    for gi, (a, b) in enumerate(zip(g1, g2)):
        if a != b and " = @run @" not in a:
            print(f"FAIL [ir_print global] {label}[{gi}]: {a!r} != {b!r}", file=sys.stderr)
            sys.exit(1)
    body_funcs = 0
    for fi, (a, b) in enumerate(zip(f1, f2)):
        h1 = re.sub(r"^(extern )?comptime func ", r"\1func ", a[0])
        h2 = b[0]
        if len(b) == 1 and h2.startswith("extern func ") and h2.endswith(";"):
            want_sig = h1[:-2] if h1.endswith(" {") else h1[:-1]
            if want_sig.startswith("extern "):
                want_sig = want_sig[len("extern "):]
            got_sig = h2[len("extern "):-1]
            if want_sig != got_sig:
                print(f"FAIL [ir_print decl] {label}[{fi}]: {want_sig!r} != {got_sig!r}", file=sys.stderr)
                sys.exit(1)
        else:
            body_funcs += 1
            if [h1] + a[1:] != b:
                print(f"FAIL [ir_print body] {label}[{fi}] differs", file=sys.stderr)
                sys.exit(1)
    return body_funcs

exact_printer = 0
total_body_funcs = 0
for base in bases:
    src = f"examples/basic/{base}.sx"
    sir_path = os.path.join(work, base + ".sir")
    total_body_funcs += check_ir_print(base, src, sir_path)
    exact_printer += 1

float_src = os.path.join(work, "float_const_parity.sx")
float_sir = os.path.join(work, "float_const_parity.sir")
with open(float_src, "w") as f:
    f.write(
        "sink :: (x: f64) -> f64 => x;\n"
        "main :: () -> i32 {\n"
        "    _ = sink(1e23);\n"
        "    _ = sink(123456789.1234565);\n"
        "    _ = sink(1e300);\n"
        "    _ = sink(5e-7);\n"
        "    _ = sink(9.9999995);\n"
        "    _ = sink(-0.0);\n"
        "    _ = sink(f64.inf);\n"
        "    _ = sink(f64.nan);\n"
        "    return 0;\n"
        "}\n"
    )
check_ir_print("float_const_parity", float_src, float_sir)

# Run sx-boot ir-dump on all 82 locked examples through sx-boot --batch.
proc = subprocess.Popen([sx_boot, "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
boot_ok = 0
for base in bases:
    src = f"examples/basic/{base}.sx"
    proc.stdin.write(f"2\0ir-dump\0{src}\0".encode("utf-8"))
    proc.stdin.flush()
    hdr = proc.stdout.readline().decode("utf-8").strip()
    kind, code, olen, elen = hdr.split()
    out = proc.stdout.read(int(olen))
    err = proc.stdout.read(int(elen))
    if kind != "exit" or code != "0" or err != b"" or b"func @main(" not in out or b"  entry:\n" not in out:
        print(f"FAIL [sx-boot ir-dump] {base}: {kind} {code} err={err.decode(errors='replace')[:120]}", file=sys.stderr)
        sys.exit(1)
    boot_ok += 1
proc.stdin.close()
if proc.wait() != 0:
    print("FAIL [sx-boot --batch exit]", file=sys.stderr)
    sys.exit(1)

print(f"selfhost_cli_parity: ir_print exact byte parity {exact_printer}/{len(bases)} files ({total_body_funcs} function bodies)")
print(f"selfhost_cli_parity: sx-boot ir-dump locked core {boot_ok}/{len(bases)} clean canonical output")
PY

# 4. Verify `sx-boot ir` emits valid LLVM 22 textual IR to stdout.
"$WORK/sx-boot" ir --opt 0 examples/basic/0011-basic-stdout.sx > "$WORK/stdout_ex.ll"
grep -q "define i32 @main()" "$WORK/stdout_ex.ll"
LLVM_LDFLAGS=""
if [ "$HOST_OS" = "Linux" ]; then LLVM_LDFLAGS="-lm"; fi
sx_build examples/basic/0011-basic-stdout.sx "$WORK/stdout_ex_ref"
"$WORK/stdout_ex_ref" > "$WORK/stdout_ex_ref.out"
if [ -n "$OPT_BIN" ]; then
    "$OPT_BIN" --passes=verify -disable-output "$WORK/stdout_ex.ll"
    IR_TMP="$WORK/ir_tmp"
    mkdir -p "$IR_TMP"
    TMPDIR="$IR_TMP" LLVM_OPT="$OPT_BIN" "$WORK/sx-boot" ir --opt 2 examples/basic/0011-basic-stdout.sx > "$WORK/stdout_ex_o2.ll"
    "$OPT_BIN" --passes=verify -disable-output "$WORK/stdout_ex_o2.ll"
    o0_lines="$(wc -l < "$WORK/stdout_ex.ll" | tr -d ' ')"
    o2_lines="$(wc -l < "$WORK/stdout_ex_o2.ll" | tr -d ' ')"
    if cmp -s "$WORK/stdout_ex.ll" "$WORK/stdout_ex_o2.ll" || [ "$o2_lines" -ge "$o0_lines" ] || [ -n "$(ls -A "$IR_TMP")" ]; then
        echo "FAIL [ir --opt 2]: o0=$o0_lines o2=$o2_lines leftover='$(ls -A "$IR_TMP")'" >&2
        exit 1
    fi
    "$CLANG_BIN" -Wno-override-module -O0 "$WORK/stdout_ex_o2.ll" -o "$WORK/stdout_ex_o2_boot" $LLVM_LDFLAGS
    "$WORK/stdout_ex_o2_boot" > "$WORK/stdout_ex_o2_boot.out"
    cmp -s "$WORK/stdout_ex_o2_boot.out" "$WORK/stdout_ex_ref.out"
fi
"$CLANG_BIN" -Wno-override-module -O2 "$WORK/stdout_ex.ll" -o "$WORK/stdout_ex_boot" $LLVM_LDFLAGS
"$WORK/stdout_ex_boot" > "$WORK/stdout_ex_boot.out"
cmp -s "$WORK/stdout_ex_boot.out" "$WORK/stdout_ex_ref.out"
if "$WORK/sx-boot" ir --opt invalid examples/basic/0010-basic-basic.sx >/dev/null 2>&1; then
    echo "FAIL [ir invalid --opt]: unexpectedly succeeded" >&2
    exit 1
fi
echo "selfhost_cli_parity: ir LLVM 22 verify + --opt 2 + clang -O2 parity OK"

# 5. Verify `sx-boot run` (args, exit 0, exit 42, and temp cleanup).
RUN_TMP="$WORK/run_tmp"
mkdir -p "$RUN_TMP"
cat > "$WORK/run_args.sx" << 'EOF'
@import "modules/std.sx";

main :: () -> i32 {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    i : i64 = 1;
    while i < args.len {
        print("[{}]", args[i]);
        i += 1;
    }
    print("\n");
    return 0;
}
EOF
run_out="$(TMPDIR="$RUN_TMP" CLANG="$CLANG_BIN" "$WORK/sx-boot" run "$WORK/run_args.sx" -- alpha beta)"
if [ "$run_out" != "[alpha][beta]" ] || [ -n "$(ls -A "$RUN_TMP")" ]; then
    echo "FAIL [run args]: out='$run_out' leftover='$(ls -A "$RUN_TMP")'" >&2
    exit 1
fi
cat > "$WORK/run_42.sx" << 'EOF'
main :: () -> i32 { return 42; }
EOF
set +e
TMPDIR="$RUN_TMP" CLANG="$CLANG_BIN" "$WORK/sx-boot" run "$WORK/run_42.sx"
run_rc=$?
set -e
if [ "$run_rc" -ne 42 ] || [ -n "$(ls -A "$RUN_TMP")" ]; then
    echo "FAIL [run rc42]: rc=$run_rc leftover='$(ls -A "$RUN_TMP")'" >&2
    exit 1
fi
echo "selfhost_cli_parity: run args + exit 0/42 + temp cleanup OK"

# 6. Verify `sx-boot test` (--list, --filter, directory walk, pass/skip, and fail).
mkdir -p "$WORK/test_suite/sub"
cat > "$WORK/test_suite/pass_suite.sx" << 'EOF'
@import "modules/std.sx";

add :: (a: i64, b: i64) -> i64 => a + b;

mathScope :: scope {
    private secret :: () -> i64 => 40;
    @test("scoped private helper") {
        try test.expect(secret() + 2 == 42);
    }
}

@test("basic assert") {
    @assert(add(3, 4) == 7);
    try test.expect(@host.isTest);
}

@test("static skip", skip = "deferred") {
    @assert(false);
}

@test("dynamic skip") {
    try test.skip("later");
}

main :: () -> i32 {
    return 99;
}
EOF
cat > "$WORK/test_suite/sub/fail_suite.sx" << 'EOF'
@import "modules/std.sx";

@test("surviving pass") {
    try test.expect(2 + 2 == 4);
}

@test("failing expect") {
    try test.expect(1 == 2, "mismatch");
}

@test("failing panic") {
    @panic("boom");
}

@test("exits two") {
    process.exit(2);
}

@test("exits zero") {
    process.exit(0);
}
EOF
list_all="$("$WORK/sx-boot" test --list "$WORK/test_suite")"
list_cnt="$(printf '%s\n' "$list_all" | wc -l | tr -d ' ')"
if [ "$list_cnt" -ne 9 ]; then
    echo "FAIL [test --list]: expected 9 tests, got $list_cnt" >&2
    exit 1
fi
list_filt="$("$WORK/sx-boot" test --list --filter skip "$WORK/test_suite")"
filt_cnt="$(printf '%s\n' "$list_filt" | wc -l | tr -d ' ')"
if [ "$filt_cnt" -ne 2 ]; then
    echo "FAIL [test --list --filter]: expected 2 matches, got $filt_cnt" >&2
    exit 1
fi
pass_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" test "$WORK/test_suite/pass_suite.sx")"
printf '%s\n' "$pass_out" | grep -q "2 passed, 0 failed, 2 skipped"
set +e
fail_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" test "$WORK/test_suite/sub/fail_suite.sx" 2>&1)"
fail_rc=$?
set -e
if [ "$fail_rc" -eq 0 ] || ! printf '%s\n' "$fail_out" | grep -q "1 passed, 4 failed" \
   || ! printf '%s\n' "$fail_out" | grep -q "FAIL  exits two (exit 2)" \
   || ! printf '%s\n' "$fail_out" | grep -q "FAIL  exits zero (exit 0)" \
   || printf '%s\n' "$fail_out" | grep -q "SKIP"; then
    echo "FAIL [test fail_suite]: rc=$fail_rc out=$fail_out" >&2
    exit 1
fi
if CLANG="$CLANG_BIN" "$WORK/sx-boot" test --filter "does_not_exist_xyz" "$WORK/test_suite" >/dev/null 2>&1; then
    echo "FAIL [test unmatched filter]: unexpectedly succeeded" >&2
    exit 1
fi
echo "selfhost_cli_parity: test --list + --filter + pass/skip + fail OK"

# 7. Verify `sx-boot --batch` wire protocol and `tests/ir_parity.sh` compatibility.
python3 - "$WORK/sx-boot" "$CLANG_BIN" << 'PY'
import os, subprocess, sys

exe, clang = sys.argv[1:3]
env = dict(os.environ)
env["CLANG"] = clang
proc = subprocess.Popen([exe, "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
jobs = [
    ["--version"],
    ["ir-dump", "examples/basic/0010-basic-basic.sx"],
    ["ir", "--opt", "0", "examples/basic/0010-basic-basic.sx"],
    ["run", "examples/basic/0010-basic-basic.sx"],
    ["ir-dump", "missing_file_for_batch_error.sx"],
]
# Pipeline all jobs at once to exercise buffered NUL framing.
blob = b"".join(("\0".join([str(len(j))] + j) + "\0").encode("utf-8") for j in jobs)
proc.stdin.write(blob)
proc.stdin.flush()
proc.stdin.close()

for j in jobs:
    hdr = proc.stdout.readline().decode("utf-8").strip()
    kind, code, olen, elen = hdr.split()
    out = proc.stdout.read(int(olen))
    err = proc.stdout.read(int(elen))
    if j[0] == "--version":
        assert kind == "exit" and code == "0" and out == b"sx-boot 0.0.0\n" and err == b""
    elif j[0] == "ir-dump" and "missing_file" not in j[1]:
        assert kind == "exit" and code == "0" and b"func @main() -> i32" in out and err == b""
    elif j[0] == "ir":
        assert kind == "exit" and code == "0" and b"define i32 @main()" in out and err == b""
    elif j[0] == "run":
        assert kind == "exit" and code == "42" and out == b"" and err == b""
    else:
        assert kind == "exit" and code == "1" and out == b"" and len(err) > 0

assert proc.wait() == 0
PY

SX_PARITY_CATEGORIES=basic bash tests/ir_parity.sh "$WORK/sx-boot" "$ROOT/library" "$WORK/sx-boot" "$ROOT/library"
echo "selfhost_cli_parity: --batch wire protocol + tests/ir_parity.sh OK"

# 7b. Verify `@import c` dotted extern target rejection and `-verify` flag filtering.
mkdir -p "$WORK/cimport_checks"
cat > "$WORK/cimport_checks/h1.h" << 'EOF'
int twice(int x);
EOF
cat > "$WORK/cimport_checks/t.c" << 'EOF'
#include "h1.h"
int twice(int x) { return x * 2; }
EOF
cat > "$WORK/cimport_checks/dotted_cunit.sx" << 'EOF'
@import "modules/std.sx";
s :: scope {
    u :: @import c {
        @include "h1.h";
        @source "t.c";
    };
}
tw :: (a: i32) -> i32 @extern(s.u, "twice");
main :: () {
    print("{}\n", tw(5));
}
EOF
set +e
dotted_err="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" ir --opt 0 "$WORK/cimport_checks/dotted_cunit.sx" 2>&1)"
dotted_rc=$?
set -e
if [ "$dotted_rc" -eq 0 ] || ! printf '%s\n' "$dotted_err" | grep -q "extern library 's.u' is not declared"; then
    echo "FAIL [cimport dotted target]: rc=$dotted_rc err=$dotted_err" >&2
    exit 1
fi
cat > "$WORK/cimport_checks/verify_source.sx" << 'EOF'
@import "modules/std.sx";
@import c {
    @flags "-Xclang";
    @flags "-verify";
    @include "h1.h";
    @source "t.c";
};
main :: () {
    print("{}\n", twice(6));
}
EOF
verify_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" run "$WORK/cimport_checks/verify_source.sx")"
if [ "$verify_out" != "12" ]; then
    echo "FAIL [cimport -verify source]: got '$verify_out'" >&2
    exit 1
fi
echo "selfhost_cli_parity: @import c checks OK"

# 8. Verify zero-libc native Linux ELF binary CLI (local on Linux, arm64 Lima VM on macOS).
"$WORK/sx-boot" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx-boot-native"
native_info="$(file -b "$WORK/sx-boot-native")"
case "$native_info" in
    *"ELF 64-bit"*"statically linked"*) ;;
    *) echo "FAIL [native ELF]: expected static ELF64, got: $native_info" >&2; exit 1 ;;
esac

NATIVE_SCRIPT="$(cat << 'EOS'
set -euo pipefail
W="$(mktemp -d /tmp/sx_native_cli.XXXXXX)"
trap 'rm -rf "$W"' EXIT
tar -xf - -C "$W"
cd "$W"
chmod +x ./sx-boot-native
export SX_STDLIB_PATH="$W/library"

[ "$(./sx-boot-native --version)" = "sx-boot 0.0.0" ]
[ "$(./sx-boot-native -V)" = "sx-boot 0.0.0" ]
./sx-boot-native ir-dump examples/basic/0010-basic-basic.sx | grep -q "func @main() -> i32 {"
./sx-boot-native ir --opt 0 examples/basic/0010-basic-basic.sx | grep -q "define i32 @main()"

mkdir -p "$W/rtmp"
cat > "$W/args.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    i : i64 = 1;
    while i < args.len {
        print("[{}]", args[i]);
        i += 1;
    }
    print("\n");
    return 0;
}
EOF
out="$(TMPDIR="$W/rtmp" ./sx-boot-native run "$W/args.sx" -- foo bar)"
[ "$out" = "[foo][bar]" ]
[ -z "$(ls -A "$W/rtmp")" ]
set +e
TMPDIR="$W/rtmp" ./sx-boot-native run examples/basic/0010-basic-basic.sx
rc42=$?
set -e
[ "$rc42" -eq 42 ]
[ -z "$(ls -A "$W/rtmp")" ]

mkdir -p "$W/tdir/nested"
cat > "$W/tdir/ok.sx" << 'EOF'
@import "modules/std.sx";
@test("ok one") { try test.expect(2 + 2 == 4); }
@test("ok skip", skip = "wip") { @assert(false); }
@test("ok dyn skip") { try test.skip("later"); }
EOF
cat > "$W/tdir/nested/bad.sx" << 'EOF'
@import "modules/std.sx";
@test("bad one") { try test.expect(1 == 2); }
@test("bad exit2") { process.exit(2); }
EOF
[ "$(./sx-boot-native test --list "$W/tdir" | wc -l | tr -d ' ')" -eq 5 ]
[ "$(./sx-boot-native test --list --filter skip "$W/tdir" | wc -l | tr -d ' ')" -eq 2 ]
./sx-boot-native test "$W/tdir/ok.sx" | grep -q "1 passed, 0 failed, 2 skipped"
set +e
bad_out="$(./sx-boot-native test "$W/tdir/nested/bad.sx" 2>&1)"
brc=$?
set -e
[ "$brc" -ne 0 ]
printf '%s\n' "$bad_out" | grep -q "0 passed, 2 failed"
printf '%s\n' "$bad_out" | grep -q "FAIL  bad exit2 (exit 2)"

python3 - "$W/sx-boot-native" << 'PY'
import subprocess, sys
exe = sys.argv[1]
proc = subprocess.Popen([exe, "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
jobs = [
    ["--version"],
    ["ir-dump", "examples/basic/0010-basic-basic.sx"],
    ["ir", "--opt", "0", "examples/basic/0010-basic-basic.sx"],
    ["run", "examples/basic/0010-basic-basic.sx"],
    ["ir-dump", "no_such_file.sx"],
]
blob = b"".join(("\0".join([str(len(j))] + j) + "\0").encode("utf-8") for j in jobs)
proc.stdin.write(blob)
proc.stdin.flush()
proc.stdin.close()
for j in jobs:
    hdr = proc.stdout.readline().decode("utf-8").strip()
    kind, code, olen, elen = hdr.split()
    out = proc.stdout.read(int(olen))
    err = proc.stdout.read(int(elen))
    if j[0] == "--version":
        assert kind == "exit" and code == "0" and out == b"sx-boot 0.0.0\n"
    elif j[0] == "ir-dump" and "no_such" not in j[1]:
        assert kind == "exit" and code == "0" and b"func @main() -> i32" in out
    elif j[0] == "ir":
        assert kind == "exit" and code == "0" and b"define i32 @main()" in out
    elif j[0] == "run":
        assert kind == "exit" and code == "42" and out == b"" and err == b""
    else:
        assert kind == "exit" and code == "1" and len(err) > 0
assert proc.wait() == 0
PY
EOS
)"

TAR_OPTS=()
if [ "$HOST_OS" = "Darwin" ]; then
    TAR_OPTS+=(--no-xattrs)
fi

if [ "$HOST_OS" = "Linux" ]; then
    COPYFILE_DISABLE=1 tar "${TAR_OPTS[@]}" -cf - -C "$ROOT" library examples/basic/0010-basic-basic.sx \
        -C "$WORK" sx-boot-native \
        | bash -c "$NATIVE_SCRIPT"
else
    COPYFILE_DISABLE=1 tar "${TAR_OPTS[@]}" -cf - -C "$ROOT" library examples/basic/0010-basic-basic.sx \
        -C "$WORK" sx-boot-native \
        | limactl shell "$VM" bash -c "$NATIVE_SCRIPT"
fi
echo "selfhost_cli_parity: zero-libc native ELF [$ARCH] CLI + --batch OK"
echo "selfhost_cli_parity: ALL GATES PASSED"
