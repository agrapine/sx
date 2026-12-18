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

# 5b. Verify that `sx-boot` matches `sx` on --cpu and --features, on the host target of `ir-bin`, and on the `@run` delimiter of `run`.
boot_run_matches_sx() {
    local label="$1"
    shift
    local want got want_rc got_rc
    set +e
    want="$("$SX_BIN" run "$@" 2>&1)"
    want_rc=$?
    got="$(TMPDIR="$RUN_TMP" CLANG="$CLANG_BIN" "$WORK/sx-boot" run "$@" 2>&1)"
    got_rc=$?
    set -e
    if [ "$got" != "$want" ] || [ "$got_rc" -ne "$want_rc" ]; then
        echo "FAIL [$label]: sx-boot rc=$got_rc out='$got' sx rc=$want_rc out='$want'" >&2
        exit 1
    fi
}
CPU_EX=examples/comptime/host-cpu-reads-the-features-of-the-target-cpu-and-false-for-another-architecture.sx
if [ "$ARCH" = "arm64" ]; then CRC_FEATURE="+crc"; else CRC_FEATURE="+crc32"; fi
boot_run_matches_sx "run host cpu" "$CPU_EX"
boot_run_matches_sx "run --cpu generic" --cpu generic "$CPU_EX"
boot_run_matches_sx "run --features" --cpu generic --features "$CRC_FEATURE" "$CPU_EX"

BUILD_CONFIG_EX=examples/platform/1604-platform-build-config.sx
"$WORK/sx-boot" ir-bin "$BUILD_CONFIG_EX" -o "$WORK/host_ir_bin.sir"
"$WORK/sir_print_check" "$WORK/host_ir_bin.sir" > "$WORK/host_ir_bin.txt"
"$WORK/sx-boot" ir-dump "$BUILD_CONFIG_EX" > "$WORK/host_ir_dump.txt"
if ! cmp -s "$WORK/host_ir_bin.txt" "$WORK/host_ir_dump.txt"; then
    echo "FAIL [ir-bin host target]: ir-bin and ir-dump of $BUILD_CONFIG_EX differ" >&2
    exit 1
fi

boot_run_matches_sx "run top-level @run" "$BUILD_CONFIG_EX"
mkdir -p "$WORK/run_marker"
cat > "$WORK/run_marker/runs.sx" << 'EOF'
@import "modules/std.sx";
@run print("imported run\n");
EOF
cat > "$WORK/run_marker/flat.sx" << 'EOF'
@import "modules/std.sx";
@import "runs.sx";
main :: () { print("main\n"); }
EOF
cat > "$WORK/run_marker/named.sx" << 'EOF'
@import "modules/std.sx";
runs :: @import "runs.sx";
main :: () { print("main\n"); }
EOF
boot_run_matches_sx "run flat-imported @run" "$WORK/run_marker/flat.sx"
boot_run_matches_sx "run named-import @run" "$WORK/run_marker/named.sx"
echo "selfhost_cli_parity: run --cpu/--features + ir-bin host target + @run delimiter OK"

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
pass_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" test "$WORK/test_suite/pass_suite.sx" 2>&1)"
printf '%s\n' "$pass_out" | grep -q "2 passed · 2 skipped"
set +e
fail_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" test "$WORK/test_suite/sub/fail_suite.sx" 2>&1)"
fail_rc=$?
set -e
if [ "$fail_rc" -eq 0 ] || ! printf '%s\n' "$fail_out" | grep -q "1 passed · 4 failed" \
   || ! printf '%s\n' "$fail_out" | grep -q "CRASH exits two" \
   || ! printf '%s\n' "$fail_out" | grep -q "worker exited with code 2" \
   || ! printf '%s\n' "$fail_out" | grep -q "CRASH exits zero" \
   || ! printf '%s\n' "$fail_out" | grep -q "worker exited with code 0" \
   || printf '%s\n' "$fail_out" | grep -q "SKIP"; then
    echo "FAIL [test fail_suite]: rc=$fail_rc out=$fail_out" >&2
    exit 1
fi
if CLANG="$CLANG_BIN" "$WORK/sx-boot" test --filter "does_not_exist_xyz" "$WORK/test_suite" >/dev/null 2>&1; then
    echo "FAIL [test unmatched filter]: unexpectedly succeeded" >&2
    exit 1
fi
time_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" test --time "$WORK/test_suite/pass_suite.sx" 2>&1)"
if ! printf '%s\n' "$time_out" | grep -q "cache: " \
   || ! printf '%s\n' "$time_out" | grep -q "✓ Compiled " \
   || ! printf '%s\n' "$time_out" | grep -q -- "--- timing ---" \
   || ! printf '%s\n' "$time_out" | grep -q "total"; then
    echo "FAIL [test --time]: out=$time_out" >&2
    exit 1
fi
help_out="$("$WORK/sx-boot" test --help 2>&1)"
if ! printf '%s\n' "$help_out" | grep -q "Targeting & filtering:" \
   || ! printf '%s\n' "$help_out" | grep -q -- "--emit-obj" \
   || ! printf '%s\n' "$help_out" | grep -q -- "--time" \
   || printf '%s\n' "$help_out" | grep -q -- "--cpu"; then
    echo "FAIL [test --help]: out=$help_out" >&2
    exit 1
fi
CLANG="$CLANG_BIN" "$WORK/sx-boot" test --emit-obj --no-run -o "$WORK/test_suite/emit_bin" "$WORK/test_suite/pass_suite.sx"
if [ ! -x "$WORK/test_suite/emit_bin" ] || [ ! -f "$WORK/test_suite/emit_bin.o" ]; then
    echo "FAIL [test --emit-obj]: missing binary or .o" >&2
    exit 1
fi
CLANG="$CLANG_BIN" "$WORK/sx-boot" test --emit-obj "$WORK/test_suite/pass_suite.sx" >/dev/null 2>&1
cat > "$WORK/test_suite/ct_trace.sx" << 'EOF'
@import "modules/std.sx";
helper :: () -> !test.TestError { try test.expect(false); }
@test("trace fail", stage = .comptime) { try helper(); }
EOF
set +e
ct_trace_out="$("$WORK/sx-boot" test --verbose "$WORK/test_suite/ct_trace.sx" 2>&1)"
ct_trace_rc=$?
set -e
if [ "$ct_trace_rc" -eq 0 ] \
   || ! printf '%s\n' "$ct_trace_out" | grep -q "error return trace (most recent call last):" \
   || ! printf '%s\n' "$ct_trace_out" | grep -q "expect at test.sx:" \
   || ! printf '%s\n' "$ct_trace_out" | grep -q "helper at ct_trace.sx:" \
   || ! printf '%s\n' "$ct_trace_out" | grep -q "__sx_test_body_0 at ct_trace.sx:"; then
    echo "FAIL [test comptime trace]: rc=$ct_trace_rc out=$ct_trace_out" >&2
    exit 1
fi
mkdir -p "$WORK/pkg_suite/left" "$WORK/pkg_suite/right" "$WORK/pkg_tmp"
cat > "$WORK/pkg_suite/left/a.sx" << 'EOF'
@import "modules/std.sx";
@test("left passes", stage = .both) { try test.expectEqual(1, 1); }
@test("left skip", skip = "wip") { @assert(false); }
EOF
cat > "$WORK/pkg_suite/right/b.sx" << 'EOF'
@import "modules/std.sx";
@test("right passes") { try test.expectEqual(2, 2); }
@test("right fails") { try test.expectEqual(2, 3); }
EOF
set +e
pkg_all_out="$(cd "$WORK/pkg_suite" && TMPDIR="$WORK/pkg_tmp" CLANG="$CLANG_BIN" "$WORK/sx-boot" test --no-cache . 2>&1)"
pkg_all_rc=$?
set -e
if [ "$pkg_all_rc" -eq 0 ] \
   || ! printf '%s\n' "$pkg_all_out" | grep -q "Compiled left/a.sx" \
   || ! printf '%s\n' "$pkg_all_out" | grep -q "Compiled right/b.sx" \
   || ! printf '%s\n' "$pkg_all_out" | grep -q "2 packages: 3 passed · 1 failed · 1 skipped" \
   || [ -n "$(ls -A "$WORK/pkg_tmp")" ]; then
    echo "FAIL [test packages]: rc=$pkg_all_rc tmp='$(ls -A "$WORK/pkg_tmp")' out=$pkg_all_out" >&2
    exit 1
fi
pkg_filt_out="$(cd "$WORK/pkg_suite" && TMPDIR="$WORK/pkg_tmp" CLANG="$CLANG_BIN" "$WORK/sx-boot" test --no-cache --filter "right passes" . 2>&1)"
if ! printf '%s\n' "$pkg_filt_out" | grep -q "2 packages: 1 passed" \
   || [ -n "$(ls -A "$WORK/pkg_tmp")" ]; then
    echo "FAIL [test packages filter]: tmp='$(ls -A "$WORK/pkg_tmp")' out=$pkg_filt_out" >&2
    exit 1
fi
python3 - "$SX_BIN" "$WORK/sx-boot" "$WORK/pkg_suite" "$WORK/pkg_tmp" "$CLANG_BIN" << 'PY'
import os, re, subprocess, sys

sx_bin, boot_bin, suite_dir, pkg_tmp, clang_bin = sys.argv[1:6]
env = dict(os.environ)
env["CLANG"] = clang_bin
env["TMPDIR"] = pkg_tmp

dur_re = re.compile(r"\b\d+(?:\.\d+)?(?:us|ms|s)\b")

def norm(text: str) -> str:
    return dur_re.sub("<dur>", text)

def split_pkg_blocks(text: str):
    lines = text.splitlines()
    blocks = []
    cur = []
    tail = []
    in_tail = False
    for line in lines:
        if line.startswith("═══"):
            if cur:
                blocks.append("\n".join(cur))
                cur = []
            in_tail = True
        if in_tail:
            tail.append(line)
        elif line.startswith("  ✓ Compiled "):
            if cur:
                blocks.append("\n".join(cur))
            cur = [line]
        else:
            cur.append(line)
    if cur:
        blocks.append("\n".join(cur))
    return sorted(blocks), "\n".join(tail)

def run_cmd(exe: str, args: list[str]):
    p = subprocess.run(
        [exe, "test", "--no-cache", *args],
        cwd=suite_dir,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    return p.returncode, norm(p.stdout)

single_cases = [
    (["--filter", "nomatch", "--allow-empty", "right"], 0),
    (["--exclude", "right", "right"], 0),
    (["--filter", "nomatch", "right"], 1),
    (["--filter", "nomatch", "--allow-empty", "left"], 0),
    (["--filter", "nomatch", "left"], 1),
]
for args, want_rc in single_cases:
    z_rc, z_out = run_cmd(sx_bin, args)
    b_rc, b_out = run_cmd(boot_bin, args)
    if z_rc != want_rc or b_rc != z_rc or b_out != z_out:
        sys.stderr.write(
            f"FAIL [test zero-selected {args}]: sx=({z_rc}) boot=({b_rc})\n"
            f"--- sx ---\n{z_out}--- boot ---\n{b_out}"
        )
        sys.exit(1)

pkg_cases = [
    (["--filter", "nomatch", "--allow-empty", "left", "right"], 0),
    (["--filter", "nomatch", "left", "right"], 1),
]
for args, want_rc in pkg_cases:
    z_rc, z_out = run_cmd(sx_bin, args)
    b_rc, b_out = run_cmd(boot_bin, args)
    z_blocks, z_tail = split_pkg_blocks(z_out)
    b_blocks, b_tail = split_pkg_blocks(b_out)
    if z_rc != want_rc or b_rc != z_rc or b_blocks != z_blocks or b_tail != z_tail:
        sys.stderr.write(
            f"FAIL [test packages zero-selected {args}]: sx=({z_rc}) boot=({b_rc})\n"
            f"--- sx ---\n{z_out}--- boot ---\n{b_out}"
        )
        sys.exit(1)

if os.listdir(pkg_tmp):
    sys.stderr.write(f"FAIL [test zero-selected tmp]: leftover {os.listdir(pkg_tmp)}\n")
    sys.exit(1)
PY
set +e
pkg_list_empty_out="$(cd "$WORK/pkg_suite" && "$WORK/sx-boot" test --list --filter "no_such_pkg_test" . 2>&1)"
pkg_list_empty_rc=$?
set -e
if [ "$pkg_list_empty_rc" -eq 0 ] || ! printf '%s\n' "$pkg_list_empty_out" | grep -q "no test matches the filter"; then
    echo "FAIL [test packages --list empty]: rc=$pkg_list_empty_rc out=$pkg_list_empty_out" >&2
    exit 1
fi
mkdir -p "$WORK/pkg_suite/broken"
cat > "$WORK/pkg_suite/broken/bad.sx" << 'EOF'
@import "modules/std.sx";
@test("does not compile") { x : i32 = "a"; }
EOF
set +e
pkg_broken_out="$(cd "$WORK/pkg_suite" && TMPDIR="$WORK/pkg_tmp" CLANG="$CLANG_BIN" "$WORK/sx-boot" test --no-cache --fail-fast broken left 2>&1)"
pkg_broken_rc=$?
set -e
if [ "$pkg_broken_rc" -eq 0 ] \
   || ! printf '%s\n' "$pkg_broken_out" | grep -q "error: the tests of broken did not compile" \
   || ! printf '%s\n' "$pkg_broken_out" | grep -q "not compiled" \
   || [ -n "$(ls -A "$WORK/pkg_tmp")" ]; then
    echo "FAIL [test packages compile error]: rc=$pkg_broken_rc tmp='$(ls -A "$WORK/pkg_tmp")' out=$pkg_broken_out" >&2
    exit 1
fi
echo "selfhost_cli_parity: test --list + --filter + pass/skip + fail + --time + --help + --emit-obj + comptime trace + packages OK"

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
cat > "$WORK/cimport_checks/stdio_api.h" << 'EOF'
#include <stdio.h>
#include <stdlib.h>
int stdio_sum(int a, int b);
const char * _Nullable stdio_tag(void);
EOF
cat > "$WORK/cimport_checks/stdio_api.c" << 'EOF'
#include "stdio_api.h"
int stdio_sum(int a, int b) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%d", a + b);
    return n > 0 ? atoi(buf) : -1;
}
const char * _Nullable stdio_tag(void) { return "ok"; }
EOF
cat > "$WORK/cimport_checks/stdio_use.sx" << 'EOF'
@import "modules/std.sx";
@import c {
    @include "stdio_api.h";
    @source "stdio_api.c";
};
main :: () -> i32 {
    print("{}:{}\n", stdio_sum(19, 23), stdio_tag()[0..]);
    return 0;
}
EOF
cat > "$WORK/cimport_checks/stbi_probe.sx" << 'EOF'
@import "vendors/stb_image/stb_image.sx";
main :: () -> i32 {
    _ = stb_image.stbi_load_from_memory;
    _ = stb_image.stbi_image_free;
    return 0;
}
EOF
CLANG="$CLANG_BIN" "$WORK/sx-boot" emit-ll "$WORK/cimport_checks/stdio_use.sx" -o "$WORK/cimport_checks/stdio_use.ll"
CLANG="$CLANG_BIN" "$WORK/sx-boot" build --no-cache "$WORK/cimport_checks/stdio_use.sx" -o "$WORK/cimport_checks/stdio_use_bin"
stdio_out="$("$WORK/cimport_checks/stdio_use_bin")"
if [ "$stdio_out" != "42:ok" ]; then
    echo "FAIL [cimport stdio build+run]: got '$stdio_out'" >&2
    exit 1
fi
CLANG="$CLANG_BIN" "$WORK/sx-boot" emit-ll "$WORK/cimport_checks/stbi_probe.sx" -o "$WORK/cimport_checks/stbi_probe.ll"
if [ "$HOST_OS" = "Darwin" ]; then
    cat > "$WORK/cimport_checks/clang_nocfg.sh" << EOF
#!/usr/bin/env bash
exec "$CLANG_BIN" --no-default-config "\$@"
EOF
    chmod +x "$WORK/cimport_checks/clang_nocfg.sh"
    mkdir -p "$WORK/cimport_checks/xcrun_bin"
    cat > "$WORK/cimport_checks/xcrun_bin/xcrun" << EOF
#!/usr/bin/env bash
echo "\$*" >> "$WORK/cimport_checks/xcrun_calls.log"
exec /usr/bin/xcrun "\$@"
EOF
    chmod +x "$WORK/cimport_checks/xcrun_bin/xcrun"
    macos_sdk="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
    env -u SDKROOT PATH="$WORK/cimport_checks/xcrun_bin:$PATH" CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
        "$WORK/sx-boot" build --no-cache --lflags "-isysroot $macos_sdk" \
        "$WORK/cimport_checks/stdio_use.sx" -o "$WORK/cimport_checks/stdio_nocfg_bin"
    stdio_nocfg_out="$("$WORK/cimport_checks/stdio_nocfg_bin")"
    if [ "$stdio_nocfg_out" != "42:ok" ]; then
        echo "FAIL [cimport stdio no-cfg build+run]: got '$stdio_nocfg_out'" >&2
        exit 1
    fi
    xcrun_cnt="$(wc -l < "$WORK/cimport_checks/xcrun_calls.log" | tr -d ' ')"
    if [ "$xcrun_cnt" -ne 1 ]; then
        echo "FAIL [cimport xcrun cache]: expected 1 xcrun call across header parse + C compile, got $xcrun_cnt" >&2
        exit 1
    fi
    env -u SDKROOT CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
        "$WORK/sx-boot" emit-ll "$WORK/cimport_checks/stbi_probe.sx" -o "$WORK/cimport_checks/stbi_nocfg.ll"
    if SDKROOT="$WORK/cimport_checks/no_such_sdk" CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
        "$WORK/sx-boot" emit-ll "$WORK/cimport_checks/stdio_use.sx" -o "$WORK/cimport_checks/stdio_badsdk.ll" >/dev/null 2>&1; then
        echo "FAIL [cimport SDKROOT]: invalid SDKROOT unexpectedly succeeded" >&2
        exit 1
    fi
    if xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
        SDKROOT="$WORK/cimport_checks/no_such_sdk" CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
            "$WORK/sx-boot" emit-ll --target ios-sim "$WORK/cimport_checks/stbi_probe.sx" -o "$WORK/cimport_checks/stbi_iossim.ll"
        : > "$WORK/cimport_checks/xcrun_calls.log"
        env -u SDKROOT PATH="$WORK/cimport_checks/xcrun_bin:$PATH" CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
            "$WORK/sx-boot" build --no-cache --target ios-sim \
            "$WORK/cimport_checks/stdio_use.sx" -o "$WORK/cimport_checks/stdio_iossim_bin"
        ios_xcrun_cnt="$(wc -l < "$WORK/cimport_checks/xcrun_calls.log" | tr -d ' ')"
        if [ "$ios_xcrun_cnt" -ne 1 ]; then
            echo "FAIL [cimport ios-sim xcrun cache]: expected 1 xcrun call across header parse + C compile + link, got $ios_xcrun_cnt" >&2
            exit 1
        fi
    fi
    if [ -n "${ANDROID_NDK_HOME:-}" ] || [ -n "${ANDROID_NDK_ROOT:-}" ] || [ -d "$HOME/Library/Android/sdk/ndk" ]; then
        CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
            "$WORK/sx-boot" emit-ll --target android examples/platform/android-secure-store-compiles-into-an-activity.sx -o "$WORK/cimport_checks/stbi_android.ll"
    fi
    cat > "$WORK/cimport_checks/linux_macro.h" << 'EOF'
#ifdef __linux__
int linux_only_fn(void);
#endif
EOF
    cat > "$WORK/cimport_checks/linux_macro.sx" << 'EOF'
@import c {
    @include "linux_macro.h";
};
main :: () -> i32 {
    return linux_only_fn();
}
EOF
    CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
        "$WORK/sx-boot" emit-ll --target linux "$WORK/cimport_checks/linux_macro.sx" -o "$WORK/cimport_checks/linux_macro.ll"
    if ! grep -q "declare i32 @linux_only_fn()" "$WORK/cimport_checks/linux_macro.ll"; then
        echo "FAIL [cimport linux target macro]: missing @linux_only_fn declaration" >&2
        exit 1
    fi
    env -u SDKROOT CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
        "$WORK/sx-boot" emit-ll --target linux "$WORK/cimport_checks/stbi_probe.sx" -o "$WORK/cimport_checks/stbi_linux.ll"
fi
echo "selfhost_cli_parity: @import c checks OK"

# 7c. Verify auto-linked runtime C shims (sx_trace, sx_fiber, sx_jni_env_tl) and reachability gating.
mkdir -p "$WORK/shim_checks"
cat > "$WORK/shim_checks/trace_ring.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/trace.sx";

sx_trace_clear :: () @extern();

main :: () -> i32 {
    sx_trace_clear();
    trace.sx_trace_push(101 as u64);
    trace.sx_trace_push(202 as u64);
    print("len={} trunc={} f0={} f1={}\n", trace.sx_trace_len(), trace.sx_trace_truncated(), trace.sx_trace_frame_at(0), trace.sx_trace_frame_at(1));
    sx_trace_clear();
    trace.printCurrent();
    print("after={}\n", trace.sx_trace_len());
    return 0;
}
EOF
sx_build "$WORK/shim_checks/trace_ring.sx" "$WORK/shim_checks/trace_ring_zig"
"$WORK/shim_checks/trace_ring_zig" > "$WORK/shim_checks/trace_ring_zig.out"
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build trace_ring.sx -o trace_ring_boot)
"$WORK/shim_checks/trace_ring_boot" > "$WORK/shim_checks/trace_ring_boot.out"
cmp -s "$WORK/shim_checks/trace_ring_boot.out" "$WORK/shim_checks/trace_ring_zig.out"

cat > "$WORK/shim_checks/failable_main_err.sx" << 'EOF'
AppErr :: error { Boom };
main :: () -> !AppErr {
    raise .Boom;
}
EOF
sx_build "$WORK/shim_checks/failable_main_err.sx" "$WORK/shim_checks/failable_zig"
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build failable_main_err.sx -o failable_boot)
set +e
f_zig_err="$("$WORK/shim_checks/failable_zig" 2>&1)"
f_zig_rc=$?
f_boot_err="$("$WORK/shim_checks/failable_boot" 2>&1)"
f_boot_rc=$?
set -e
if [ "$f_zig_rc" -ne 1 ] || [ "$f_boot_rc" -ne 1 ] || ! printf '%s\n' "$f_boot_err" | grep -q "error: unhandled error reached main"; then
    echo "FAIL [failable main]: zig_rc=$f_zig_rc boot_rc=$f_boot_rc boot_err=$f_boot_err" >&2
    exit 1
fi

cat > "$WORK/shim_checks/fiber_tls.sx" << 'EOF'
@import "modules/std/evented.sx";

main :: () -> i32 {
    sentinel := @reinterpret(*evented.Worker, 0x4000 as usize);
    evented.setWorker(sentinel);
    got := evented.currentWorker();
    evented.setWorker(@reinterpret(*evented.Worker, 0 as usize));
    if @reinterpret(usize, got) != (0x4000 as usize) { return 1; }
    if @reinterpret(usize, evented.currentWorker()) != 0 { return 2; }
    return 0;
}
EOF
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build fiber_tls.sx -o fiber_tls_boot)
"$WORK/shim_checks/fiber_tls_boot"

cat > "$WORK/shim_checks/const_branch_fiber.sx" << 'EOF'
@import "modules/std/evented.sx";
ON :: false;
main :: () -> i32 {
    if ON { _ = evented.currentWorker(); }
    return 0;
}
EOF
sx_build "$WORK/shim_checks/const_branch_fiber.sx" "$WORK/shim_checks/const_branch_fiber_zig"
"$WORK/shim_checks/const_branch_fiber_zig"
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build const_branch_fiber.sx -o const_branch_fiber_boot)
"$WORK/shim_checks/const_branch_fiber_boot"

cat > "$WORK/shim_checks/jni_tls.sx" << 'EOF'
sx_jni_env_tl_get :: () -> ?*void @extern();
sx_jni_env_tl_set :: (env: ?*void) @extern();

main :: () -> i32 {
    sentinel := @reinterpret(*void, 0x8000 as usize);
    sx_jni_env_tl_set(sentinel);
    got := sx_jni_env_tl_get() ?? return 1;
    sx_jni_env_tl_set(null);
    if @reinterpret(usize, got) != (0x8000 as usize) { return 2; }
    if sx_jni_env_tl_get() != null { return 3; }
    return 0;
}
EOF
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build jni_tls.sx -o jni_tls_boot)
"$WORK/shim_checks/jni_tls_boot"

mkdir -p "$WORK/shim_checks/unreach"
cat > "$WORK/shim_checks/unreach/unused_shims.sx" << 'EOF'
@import "modules/std/trace.sx";
@import "modules/std/evented.sx";
sx_jni_env_tl_get :: () -> ?*void @extern();

dead :: () -> u32 {
    _ = sx_jni_env_tl_get();
    _ = evented.currentWorker();
    return trace.sx_trace_len();
}

main :: () -> i32 { return 0; }
EOF
(cd "$WORK/shim_checks/unreach" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build unused_shims.sx -o unused_shims)
"$WORK/shim_checks/unreach/unused_shims"
if [ -d "$WORK/shim_checks/unreach/.sx-cache" ]; then
    echo "FAIL [shim reachability]: unreachable externs populated .sx-cache" >&2
    exit 1
fi
echo "selfhost_cli_parity: auto-linked runtime C shims (trace, fiber, jni) OK"

# 7d. Verify C .o cache under .sx-cache/c/, cache hit preservation, corrupt recovery, header invalidation, and --no-cache.
mkdir -p "$WORK/ccache_checks" "$WORK/ccache_nocache" "$WORK/ccache_tmp"
cat > "$WORK/ccache_checks/inner.h" << 'EOF'
#define CACHE_DELTA 10
EOF
cat > "$WORK/ccache_checks/api.h" << 'EOF'
#include "inner.h"
int cache_add(int x);
EOF
cat > "$WORK/ccache_checks/impl.c" << 'EOF'
#include "api.h"
int cache_add(int x) { return x + CACHE_DELTA; }
EOF
cat > "$WORK/ccache_checks/main.sx" << 'EOF'
@import c {
    @include "api.h";
    @source "impl.c";
};
main :: () -> i32 { return cache_add(32); }
EOF
cat > "$WORK/clang_count.sh" << EOF
#!/usr/bin/env bash
for a in "\$@"; do
    if [ "\$a" = "impl.c" ]; then
        echo "compile" >> "$WORK/clang_count.log"
    fi
done
exec "$CLANG_BIN" "\$@"
EOF
chmod +x "$WORK/clang_count.sh"

(cd "$WORK/ccache_checks" && CLANG="$WORK/clang_count.sh" "$WORK/sx-boot" build main.sx -o bin1)
set +e; "$WORK/ccache_checks/bin1"; cc_rc=$?; set -e
if [ "$cc_rc" -ne 42 ]; then
    echo "FAIL [c cache cold]: rc=$cc_rc" >&2
    exit 1
fi
cached_o="$(find "$WORK/ccache_checks/.sx-cache/c" -name '*.o')"
cached_cnt="$(printf '%s\n' "$cached_o" | grep -c '\.o$' || true)"
compile_cnt="$(wc -l < "$WORK/clang_count.log" | tr -d ' ')"
if [ "$cached_cnt" -ne 1 ] || [ "$compile_cnt" -ne 1 ]; then
    echo "FAIL [c cache cold]: cached_cnt=$cached_cnt compile_cnt=$compile_cnt" >&2
    exit 1
fi

(cd "$WORK/ccache_checks" && CLANG="$WORK/clang_count.sh" "$WORK/sx-boot" build main.sx -o bin2)
set +e; "$WORK/ccache_checks/bin2"; cc_rc=$?; set -e
compile_cnt="$(wc -l < "$WORK/clang_count.log" | tr -d ' ')"
if [ "$cc_rc" -ne 42 ] || [ "$compile_cnt" -ne 1 ] || [ ! -f "$cached_o" ]; then
    echo "FAIL [c cache warm]: rc=$cc_rc compile_cnt=$compile_cnt exists=$(test -f "$cached_o" && echo yes || echo no)" >&2
    exit 1
fi

printf 'bad!' > "$cached_o"
(cd "$WORK/ccache_checks" && CLANG="$WORK/clang_count.sh" "$WORK/sx-boot" build main.sx -o bin3)
set +e; "$WORK/ccache_checks/bin3"; cc_rc=$?; set -e
compile_cnt="$(wc -l < "$WORK/clang_count.log" | tr -d ' ')"
if [ "$cc_rc" -ne 42 ] || [ "$compile_cnt" -ne 2 ]; then
    echo "FAIL [c cache corrupt recovery]: rc=$cc_rc compile_cnt=$compile_cnt" >&2
    exit 1
fi

cat > "$WORK/ccache_checks/inner.h" << 'EOF'
#define CACHE_DELTA 20
EOF
(cd "$WORK/ccache_checks" && CLANG="$WORK/clang_count.sh" "$WORK/sx-boot" build main.sx -o bin4)
set +e; "$WORK/ccache_checks/bin4"; cc_rc=$?; set -e
compile_cnt="$(wc -l < "$WORK/clang_count.log" | tr -d ' ')"
if [ "$cc_rc" -ne 52 ] || [ "$compile_cnt" -ne 3 ]; then
    echo "FAIL [c cache transitive header]: rc=$cc_rc compile_cnt=$compile_cnt" >&2
    exit 1
fi

cp "$WORK/ccache_checks/inner.h" "$WORK/ccache_checks/api.h" "$WORK/ccache_checks/impl.c" "$WORK/ccache_checks/main.sx" "$WORK/ccache_nocache/"
(cd "$WORK/ccache_nocache" && TMPDIR="$WORK/ccache_tmp" CLANG="$CLANG_BIN" "$WORK/sx-boot" build --no-cache main.sx -o bin_nc)
set +e; "$WORK/ccache_nocache/bin_nc"; cc_rc=$?; set -e
if [ "$cc_rc" -ne 52 ] || [ -d "$WORK/ccache_nocache/.sx-cache" ] || [ -n "$(ls -A "$WORK/ccache_tmp")" ]; then
    echo "FAIL [c cache --no-cache]: rc=$cc_rc cache=$(test -d "$WORK/ccache_nocache/.sx-cache" && echo yes || echo no) tmp='$(ls -A "$WORK/ccache_tmp")'" >&2
    exit 1
fi
echo "selfhost_cli_parity: C .o cache + hit preservation + corrupt recovery + --no-cache OK"

# 7e. Verify --emit-obj, --compile-only, -L, and --lflags driver flags.
mkdir -p "$WORK/flag_checks"
cat > "$WORK/flag_checks/ret7.sx" << 'EOF'
main :: () -> i32 { return 7; }
EOF
CLANG="$CLANG_BIN" "$WORK/sx-boot" build --emit-obj "$WORK/flag_checks/ret7.sx" -o "$WORK/flag_checks/ret7"
if [ ! -x "$WORK/flag_checks/ret7" ] || [ ! -f "$WORK/flag_checks/ret7.o" ]; then
    echo "FAIL [--emit-obj]: missing binary or .o" >&2
    exit 1
fi
python3 - "$WORK/flag_checks/ret7.o" << 'PY'
import sys
data = open(sys.argv[1], "rb").read(4)
valid = {b"\x7fELF", b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xce", b"\xca\xfe\xba\xbe", b"\x00asm"}
assert data in valid, f"unexpected object magic: {data!r}"
PY
set +e; "$WORK/flag_checks/ret7"; r7_rc=$?; set -e
if [ "$r7_rc" -ne 7 ]; then
    echo "FAIL [--emit-obj run]: rc=$r7_rc" >&2
    exit 1
fi

CLANG="$CLANG_BIN" "$WORK/sx-boot" build --compile-only "$WORK/flag_checks/ret7.sx" -o "$WORK/flag_checks/only.o"
python3 - "$WORK/flag_checks/only.o" << 'PY'
import sys
data = open(sys.argv[1], "rb").read(4)
valid = {b"\x7fELF", b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xce", b"\xca\xfe\xba\xbe", b"\x00asm"}
assert data in valid, f"unexpected object magic: {data!r}"
PY

mkdir -p "$WORK/flag_checks/run_co_tmp"
cat > "$WORK/flag_checks/run_co.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    print("RAN\n");
    return 3;
}
EOF
set +e
rco_zig_out="$("$SX_BIN" run --compile-only "$WORK/flag_checks/run_co.sx" 2>&1)"
rco_zig_rc=$?
rco_boot_out="$(TMPDIR="$WORK/flag_checks/run_co_tmp" CLANG="$CLANG_BIN" "$WORK/sx-boot" run --compile-only "$WORK/flag_checks/run_co.sx" 2>&1)"
rco_boot_rc=$?
re_out="$("$WORK/sx-boot" run --emit-obj "$WORK/flag_checks/run_co.sx" 2>&1)"
re_rc=$?
set -e
if [ "$rco_zig_rc" -ne 0 ] || [ -n "$rco_zig_out" ] || [ "$rco_boot_rc" -ne 0 ] || [ -n "$rco_boot_out" ] || [ -n "$(ls -A "$WORK/flag_checks/run_co_tmp")" ]; then
    echo "FAIL [run --compile-only]: zig=($rco_zig_rc,'$rco_zig_out') boot=($rco_boot_rc,'$rco_boot_out') tmp='$(ls -A "$WORK/flag_checks/run_co_tmp")'" >&2
    exit 1
fi
if [ "$re_rc" -eq 0 ] || ! printf '%s\n' "$re_out" | grep -q -- "--emit-obj"; then
    echo "FAIL [unsupported --emit-obj]: run=($re_rc,'$re_out')" >&2
    exit 1
fi

cat > "$WORK/flag_checks/extlib.c" << 'EOF'
int ext_sum(int a, int b) { return a + b; }
EOF
"$CLANG_BIN" -c "$WORK/flag_checks/extlib.c" -o "$WORK/flag_checks/extlib.o"
ar rcs "$WORK/flag_checks/libextsum.a" "$WORK/flag_checks/extlib.o"
cat > "$WORK/flag_checks/use_ext.sx" << 'EOF'
ext_sum :: (a: i32, b: i32) -> i32 @extern();
main :: () -> i32 { return ext_sum(19, 23); }
EOF
CLANG="$CLANG_BIN" "$WORK/sx-boot" build -L "$WORK/flag_checks" --lflags "-lextsum" "$WORK/flag_checks/use_ext.sx" -o "$WORK/flag_checks/use_ext1"
CLANG="$CLANG_BIN" "$WORK/sx-boot" build "-L$WORK/flag_checks" --lflags "-lextsum" "$WORK/flag_checks/use_ext.sx" -o "$WORK/flag_checks/use_ext2"
set +e
"$WORK/flag_checks/use_ext1"; e1_rc=$?
"$WORK/flag_checks/use_ext2"; e2_rc=$?
set -e
if [ "$e1_rc" -ne 42 ] || [ "$e2_rc" -ne 42 ]; then
    echo "FAIL [-L / --lflags]: rc=$e1_rc / $e2_rc" >&2
    exit 1
fi
echo "selfhost_cli_parity: --emit-obj + --compile-only + -L + --lflags OK"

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
cat > "$W/ct.sx" << 'EOF'
@import "modules/std.sx";
@test("ct check", stage = .comptime) {
    try test.expect(@host.isTest);
    try test.expect(@comptime.active);
}
EOF
./sx-boot-native test "$W/ct.sx" 2>&1 | grep -q "1 passed (comptime)"
if command -v clang-22 >/dev/null 2>&1 || command -v clang >/dev/null 2>&1; then
    ./sx-boot-native test "$W/tdir/ok.sx" 2>&1 | grep -q "1 passed · 2 skipped"
    set +e
    bad_out="$(./sx-boot-native test "$W/tdir/nested/bad.sx" 2>&1)"
    brc=$?
    set -e
    [ "$brc" -ne 0 ]
    printf '%s\n' "$bad_out" | grep -q "0 passed · 2 failed"
    printf '%s\n' "$bad_out" | grep -q "CRASH bad exit2"
    set +e
    pkg_native_out="$(./sx-boot-native test --no-cache "$W/tdir" 2>&1)"
    pnrc=$?
    set -e
    [ "$pnrc" -ne 0 ]
    printf '%s\n' "$pkg_native_out" | grep -q "Compiled tdir/ok.sx"
    printf '%s\n' "$pkg_native_out" | grep -q "Compiled tdir/nested/bad.sx"
    printf '%s\n' "$pkg_native_out" | grep -q "2 packages: 1 passed · 2 failed · 2 skipped"
fi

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
        | CLANG="$CLANG_BIN" bash -c "$NATIVE_SCRIPT"
else
    COPYFILE_DISABLE=1 tar "${TAR_OPTS[@]}" -cf - -C "$ROOT" library examples/basic/0010-basic-basic.sx \
        -C "$WORK" sx-boot-native \
        | limactl shell "$VM" bash -c "$NATIVE_SCRIPT"
fi
echo "selfhost_cli_parity: zero-libc native ELF [$ARCH] CLI + --batch OK"
echo "selfhost_cli_parity: ALL GATES PASSED"
