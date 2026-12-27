#!/usr/bin/env bash
# End-to-end CLI and canonical IR printer verification for `sx-boot`.
#
# Usage:
#   [SX_BIN=/path/to/sx] [CLANG=/path/to/clang-22] bash tests/selfhost_cli_parity.sh

set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SX_BIN="${SX_BIN:-${SX:-$ROOT/bin/sx}}"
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
    if ! "$SX_BIN" build --opt 2 "$src" -o "$out" >"$log" 2>&1; then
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
expected_version="sx $(awk -F'"' '/^SX_VERSION / { print $2 }' compiler/driver/version.sx)"
if [ "$ver_long" != "$expected_version" ] || [ "$ver_short" != "$expected_version" ]; then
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
cat > "$WORK/run_134.sx" << 'EOF'
main :: () -> i32 { return 134; }
EOF
CLANG="$CLANG_BIN" python3 - "$WORK/sx-boot" "$WORK/run_134.sx" << 'PY'
import signal, subprocess, sys

exe, normal = sys.argv[1:]
for src, want in [("examples/std/2305-std-assert.sx", -signal.SIGABRT), (normal, 134)]:
    result = subprocess.run([exe, "run", src], capture_output=True)
    if result.returncode != want:
        sys.exit(f"FAIL [run {src}]: expected {want}, got {result.returncode}, stderr={result.stderr!r}")
PY
echo "selfhost_cli_parity: run args + exit 0/42/134 + SIGABRT + temp cleanup OK"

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

# Keep the C and assembly objects in the cache while the feature changes.
c_cpu=examples/cimport/the-c-and-assembly-sources-use-the-target-cpu.sx
if [ "$ARCH" = arm64 ]; then feature=crc; else feature=sse4.2; fi
for sign in - + -; do
    boot_run_matches_sx "C and assembly $sign$feature" --cpu generic --features "$sign$feature" "$c_cpu"
done

cat > "$WORK/host_cpu.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/target.sx";

main :: () {
    print("{}\n", @host.cpu);
}
EOF
boot_run_matches_sx "run --cpu native" --cpu native "$WORK/host_cpu.sx"
boot_run_matches_sx "run --cpu native --features" --cpu native --features "-${CRC_FEATURE#+}" "$WORK/host_cpu.sx"
if [ "$ARCH" = "arm64" ]; then
    host_arch=aarch64
    FOREIGN_TARGET=x86_64-linux-gnu
else
    host_arch=x86_64
    FOREIGN_TARGET=aarch64-linux-gnu
fi
expected_cpu_error="sx-boot: error: --cpu native gives the CPU of the host ($host_arch), and the target '$FOREIGN_TARGET' has a different architecture"
for compiler in "$SX_BIN" "$WORK/sx-boot"; do
    rc=0
    got="$(CLANG="$CLANG_BIN" "$compiler" ir --target "$FOREIGN_TARGET" --cpu native "$WORK/host_cpu.sx" 2>&1 >/dev/null)" || rc=$?
    if [ "$rc" -ne 1 ] || [ "$got" != "$expected_cpu_error" ]; then
        echo "FAIL [--cpu native for $FOREIGN_TARGET] $compiler rc=$rc err='$got'" >&2
        exit 1
    fi
done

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
# Concurrent builds remove their empty .sx-tmp directory. Keep
# test binaries in a private working directory until their link finishes.
(
cd "$WORK"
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
grep -q "2 passed · 2 skipped" <<<"$pass_out"
set +e
fail_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" test "$WORK/test_suite/sub/fail_suite.sx" 2>&1)"
fail_rc=$?
set -e
if [ "$fail_rc" -eq 0 ] || ! grep -q "1 passed · 4 failed" <<<"$fail_out" \
   || ! grep -q "CRASH exits two" <<<"$fail_out" \
   || ! grep -q "worker exited with code 2" <<<"$fail_out" \
   || ! grep -q "CRASH exits zero" <<<"$fail_out" \
   || ! grep -q "worker exited with code 0" <<<"$fail_out" \
   || grep "SKIP" >/dev/null <<<"$fail_out"; then
    echo "FAIL [test fail_suite]: rc=$fail_rc out=$fail_out" >&2
    exit 1
fi
if CLANG="$CLANG_BIN" "$WORK/sx-boot" test --filter "does_not_exist_xyz" "$WORK/test_suite" >/dev/null 2>&1; then
    echo "FAIL [test unmatched filter]: unexpectedly succeeded" >&2
    exit 1
fi
time_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" test --time "$WORK/test_suite/pass_suite.sx" 2>&1)"
if ! grep -q "cache: " <<<"$time_out" \
   || ! grep -q "✓ Compiled " <<<"$time_out" \
   || ! grep -q -- "--- timing ---" <<<"$time_out" \
   || ! grep -q "total" <<<"$time_out"; then
    echo "FAIL [test --time]: out=$time_out" >&2
    exit 1
fi
help_out="$("$WORK/sx-boot" test --help 2>&1)"
if ! grep -q "Targeting & filtering:" <<<"$help_out" \
   || ! grep -q -- "--emit-obj" <<<"$help_out" \
   || ! grep -q -- "--time" <<<"$help_out" \
   || grep -q -- "--cpu" <<<"$help_out"; then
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
   || ! grep -q "error return trace (most recent call last):" <<<"$ct_trace_out" \
   || ! grep -q "expect at test.sx:" <<<"$ct_trace_out" \
   || ! grep -q "helper at ct_trace.sx:" <<<"$ct_trace_out" \
   || ! grep -q "__sx_test_body_0 at ct_trace.sx:" <<<"$ct_trace_out"; then
    echo "FAIL [test comptime trace]: rc=$ct_trace_rc out=$ct_trace_out" >&2
    exit 1
fi
)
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
   || ! grep -q "Compiled left/a.sx" <<<"$pkg_all_out" \
   || ! grep -q "Compiled right/b.sx" <<<"$pkg_all_out" \
   || ! grep -q "2 packages: 3 passed · 1 failed · 1 skipped" <<<"$pkg_all_out" \
   || [ -n "$(ls -A "$WORK/pkg_tmp")" ]; then
    echo "FAIL [test packages]: rc=$pkg_all_rc tmp='$(ls -A "$WORK/pkg_tmp")' out=$pkg_all_out" >&2
    exit 1
fi
pkg_filt_out="$(cd "$WORK/pkg_suite" && TMPDIR="$WORK/pkg_tmp" CLANG="$CLANG_BIN" "$WORK/sx-boot" test --no-cache --filter "right passes" . 2>&1)"
if ! grep -q "2 packages: 1 passed" <<<"$pkg_filt_out" \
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
if [ "$pkg_list_empty_rc" -eq 0 ] || ! grep -q "no test matches the filter" <<<"$pkg_list_empty_out"; then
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
   || ! grep -q "error: the tests of broken did not compile" <<<"$pkg_broken_out" \
   || ! grep -q "not compiled" <<<"$pkg_broken_out" \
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
        assert kind == "exit" and code == "0" and out == subprocess.check_output([exe, "--version"]) and err == b""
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

SX_PARITY_CATEGORIES=basic bash tests/ir_parity.sh "$SX_BIN" "$ROOT/library" "$WORK/sx-boot" "$ROOT/library"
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
if [ "$dotted_rc" -eq 0 ] || ! grep -q "extern library 's.u' is not declared" <<<"$dotted_err"; then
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
    env -u SDKROOT PATH="$WORK/cimport_checks/xcrun_bin:$PATH" CLANG="$WORK/cimport_checks/clang_nocfg.sh" \
        "$WORK/sx-boot" build --no-cache \
        "$WORK/cimport_checks/stdio_use.sx" -o "$WORK/cimport_checks/stdio_nocfg_bin"
    stdio_nocfg_out="$("$WORK/cimport_checks/stdio_nocfg_bin")"
    if [ "$stdio_nocfg_out" != "42:ok" ]; then
        echo "FAIL [cimport stdio no-cfg build+run]: got '$stdio_nocfg_out'" >&2
        exit 1
    fi
    xcrun_cnt="$(wc -l < "$WORK/cimport_checks/xcrun_calls.log" | tr -d ' ')"
    if [ "$xcrun_cnt" -ne 1 ]; then
        echo "FAIL [cimport xcrun cache]: expected 1 xcrun call across header parse + C compile + link, got $xcrun_cnt" >&2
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
sx_build "$WORK/shim_checks/trace_ring.sx" "$WORK/shim_checks/trace_ring_seed"
"$WORK/shim_checks/trace_ring_seed" > "$WORK/shim_checks/trace_ring_seed.out"
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --opt 2 trace_ring.sx -o trace_ring_boot)
"$WORK/shim_checks/trace_ring_boot" > "$WORK/shim_checks/trace_ring_boot.out"
cmp -s "$WORK/shim_checks/trace_ring_boot.out" "$WORK/shim_checks/trace_ring_seed.out"

cat > "$WORK/shim_checks/failable_main_err.sx" << 'EOF'
AppErr :: error { Boom };
main :: () -> !AppErr {
    raise .Boom;
}
EOF
sx_build "$WORK/shim_checks/failable_main_err.sx" "$WORK/shim_checks/failable_seed"
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --opt 2 failable_main_err.sx -o failable_boot)
set +e
f_seed_err="$("$WORK/shim_checks/failable_seed" 2>&1)"
f_seed_rc=$?
f_boot_err="$("$WORK/shim_checks/failable_boot" 2>&1)"
f_boot_rc=$?
set -e
if [ "$f_seed_rc" -ne 1 ] || [ "$f_boot_rc" -ne 1 ] || ! grep -q "error: unhandled error reached main" <<<"$f_boot_err"; then
    echo "FAIL [failable main]: seed_rc=$f_seed_rc boot_rc=$f_boot_rc boot_err=$f_boot_err" >&2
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
sx_build "$WORK/shim_checks/const_branch_fiber.sx" "$WORK/shim_checks/const_branch_fiber_seed"
"$WORK/shim_checks/const_branch_fiber_seed"
(cd "$WORK/shim_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --opt 2 const_branch_fiber.sx -o const_branch_fiber_boot)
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
rco_seed_out="$("$SX_BIN" run --compile-only "$WORK/flag_checks/run_co.sx" 2>&1)"
rco_seed_rc=$?
rco_boot_out="$(TMPDIR="$WORK/flag_checks/run_co_tmp" CLANG="$CLANG_BIN" "$WORK/sx-boot" run --compile-only "$WORK/flag_checks/run_co.sx" 2>&1)"
rco_boot_rc=$?
re_out="$("$WORK/sx-boot" run --emit-obj "$WORK/flag_checks/run_co.sx" 2>&1)"
re_rc=$?
set -e
if [ "$rco_seed_rc" -ne 0 ] || [ -n "$rco_seed_out" ] || [ "$rco_boot_rc" -ne 0 ] || [ -n "$rco_boot_out" ] || [ -n "$(ls -A "$WORK/flag_checks/run_co_tmp")" ]; then
    echo "FAIL [run --compile-only]: seed=($rco_seed_rc,'$rco_seed_out') boot=($rco_boot_rc,'$rco_boot_out') tmp='$(ls -A "$WORK/flag_checks/run_co_tmp")'" >&2
    exit 1
fi
if [ "$re_rc" -eq 0 ] || ! grep -q -- "--emit-obj" <<<"$re_out"; then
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

# 7f. Compare `sx-boot asm` with `sx asm`: the default `<name>.s` path, the
#     assembly of the host target that runs, and `--cpu` / `--features` on
#     two targets of another architecture.
mkdir -p "$WORK/asm_checks/seed" "$WORK/asm_checks/boot"
cp examples/atomics/1701-atomics-rmw.sx "$WORK/asm_checks/seed/rmw.sx"
cp examples/atomics/1701-atomics-rmw.sx "$WORK/asm_checks/boot/rmw.sx"
asm_seed_err="$(cd "$WORK/asm_checks/seed" && "$SX_BIN" asm --opt 2 rmw.sx 2>&1)"
asm_boot_err="$(cd "$WORK/asm_checks/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" asm --opt 2 rmw.sx 2>&1)"
if [ "$asm_seed_err" != "emitted: rmw.s" ] || [ "$asm_boot_err" != "$asm_seed_err" ]; then
    echo "FAIL [asm default path]: sx='$asm_seed_err' sx-boot='$asm_boot_err'" >&2
    exit 1
fi
for side in seed boot; do
    "$CLANG_BIN" "$WORK/asm_checks/$side/rmw.s" -o "$WORK/asm_checks/$side/rmw" $LLVM_LDFLAGS
    "$WORK/asm_checks/$side/rmw" > "$WORK/asm_checks/$side/rmw.out"
done
if ! cmp -s "$WORK/asm_checks/boot/rmw.out" "$WORK/asm_checks/seed/rmw.out" \
   || ! cmp -s "$WORK/asm_checks/boot/rmw.out" examples/atomics/expected/1701-atomics-rmw.stdout; then
    echo "FAIL [asm host run]: the assembled program prints other output" >&2
    exit 1
fi
cat > "$WORK/asm_checks/pop.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/bits.sx";

main :: () -> i32 {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    return @bitCountOnes((args.len as u64) * 0x0101_0101) as i32;
}
EOF
asm_feature_case() {
    local label="$1" target="$2" feature="$3" src="$4" insn="$5" want="$6"
    local z="$WORK/asm_checks/z_$label.s" b="$WORK/asm_checks/b_$label.s"
    "$SX_BIN" asm --target "$target" --opt 2 --cpu generic --features "$feature" "$src" -o "$z" 2>/dev/null
    CLANG="$CLANG_BIN" "$WORK/sx-boot" asm --target "$target" --opt 2 --cpu generic --features "$feature" "$src" -o "$b" 2>/dev/null
    local zn bn
    zn="$(grep -c "$insn" "$z" || true)"
    bn="$(grep -c "$insn" "$b" || true)"
    if { [ "$want" = yes ] && { [ "$zn" -eq 0 ] || [ "$bn" -eq 0 ]; }; } || { [ "$want" = no ] && { [ "$zn" -ne 0 ] || [ "$bn" -ne 0 ]; }; }; then
        echo "FAIL [asm $label]: '$insn' sx=$zn sx-boot=$bn, want $want" >&2
        exit 1
    fi
    local march="x86-64"
    if [ "$target" = aarch64-linux ]; then march="armv8.1-a"; fi
    "$CLANG_BIN" -target "$target-gnu" -march="$march" -c "$b" -o "$b.o"
    python3 - "$b.o" "$target" << 'PY'
import struct, sys
data = open(sys.argv[1], "rb").read(20)
machine = struct.unpack_from("<H", data, 18)[0]
want = {"aarch64-linux": 183, "x86_64-linux": 62}[sys.argv[2]]
assert data[:4] == b"\x7fELF" and machine == want, f"{sys.argv[1]}: machine {machine}, want {want}"
PY
}
asm_feature_case lse_on aarch64-linux +lse "$WORK/asm_checks/seed/rmw.sx" ldadd yes
asm_feature_case lse_off aarch64-linux -lse "$WORK/asm_checks/seed/rmw.sx" ldadd no
asm_feature_case popcnt_on x86_64-linux +popcnt "$WORK/asm_checks/pop.sx" popcnt yes
asm_feature_case popcnt_off x86_64-linux -popcnt "$WORK/asm_checks/pop.sx" popcnt no
echo "selfhost_cli_parity: asm default path + host run + --cpu/--features on aarch64 and x86_64 OK"

# 7g. Compare a `--sysroot` build: the link and the `@import c` compile take
#     the sysroot, a sysroot path that names no directory stops both drivers,
#     and a sysroot without C headers stops the `@import c` compile.
refusal_case() {
    local label="$1" want="$2" dir="$3"
    shift 3
    local zo bo zr br
    set +e
    zo="$(cd "$dir" && "$SX_BIN" build "$@" 2>&1)"
    zr=$?
    bo="$(cd "$dir" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build "$@" 2>&1)"
    br=$?
    set -e
    if [ "$zr" -eq 0 ] || [ "$br" -eq 0 ] || ! grep -qF -- "$want" <<<"$zo" || ! grep -qF -- "$want" <<<"$bo"; then
        echo "FAIL [refusal $label]: sx=($zr,'$zo') sx-boot=($br,'$bo')" >&2
        exit 1
    fi
}
if [ "$HOST_OS" = "Darwin" ]; then
    SYSROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
else
    SYSROOT="/"
fi
mkdir -p "$WORK/sysroot_checks" "$WORK/empty_sysroot"
cp "$WORK/cimport_checks/stdio_api.h" "$WORK/cimport_checks/stdio_api.c" "$WORK/cimport_checks/stdio_use.sx" "$WORK/sysroot_checks/"
(cd "$WORK/sysroot_checks" && "$SX_BIN" build --sysroot "$SYSROOT" stdio_use.sx -o seed_bin >/dev/null 2>&1)
(cd "$WORK/sysroot_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --no-cache --sysroot "$SYSROOT" stdio_use.sx -o boot_bin >/dev/null 2>&1)
sr_seed_out="$("$WORK/sysroot_checks/seed_bin")"
sr_boot_out="$("$WORK/sysroot_checks/boot_bin")"
if [ "$sr_seed_out" != "42:ok" ] || [ "$sr_boot_out" != "$sr_seed_out" ]; then
    echo "FAIL [--sysroot build]: sx='$sr_seed_out' sx-boot='$sr_boot_out'" >&2
    exit 1
fi
printf 'main :: () -> i32 { return 7; }\n' > "$WORK/sysroot_checks/ret7.sx"
refusal_case sysroot-missing "error: --sysroot '$WORK/no_such_sysroot' is not a directory" "$WORK/sysroot_checks" \
    --sysroot "$WORK/no_such_sysroot" ret7.sx -o bad
refusal_case sysroot-no-headers "'stdio.h' file not found" "$WORK/sysroot_checks" \
    --sysroot "$WORK/empty_sysroot" stdio_use.sx -o bad_c
echo "selfhost_cli_parity: --sysroot link + @import c [$HOST_OS sysroot $SYSROOT] OK"

# 7h. Compare a freestanding image that a real linker script places, the
#     refusal of a linker script and of a code model on a target that does
#     not take it, and a UEFI image.
mkdir -p "$WORK/kernel_checks"
printf 'SECTIONS {\n  . = 0x40080000;\n  .text : { *(.text*) }\n}\n' > "$WORK/kernel_checks/kernel.ld"
cat > "$WORK/kernel_checks/kernel.sx" << 'EOF'
_start :: () @abi(.naked) @export("_start") {
    asm volatile { "b ." };
}
EOF
KFLAGS=(--target aarch64-none --reloc-model static --code-model small --linker-script kernel.ld --entry _start)
(cd "$WORK/kernel_checks" && "$SX_BIN" build "${KFLAGS[@]}" kernel.sx -o kernel_seed.elf >/dev/null 2>&1)
(cd "$WORK/kernel_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build "${KFLAGS[@]}" kernel.sx -o kernel_boot.elf >/dev/null 2>&1)
python3 - "$WORK/kernel_checks/kernel_seed.elf" "$WORK/kernel_checks/kernel_boot.elf" << 'PY'
import struct, sys

def image(path):
    data = open(path, "rb").read()
    assert data[:4] == b"\x7fELF", f"{path}: not ELF"
    e_type, e_machine = struct.unpack_from("<HH", data, 16)
    e_entry, e_phoff = struct.unpack_from("<QQ", data, 24)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    loads = []
    for i in range(e_phnum):
        p_type, _, p_offset, p_vaddr, _, p_filesz = struct.unpack_from("<IIQQQQ", data, e_phoff + i * e_phentsize)
        assert p_type not in (2, 3), f"{path}: has PT_DYNAMIC or PT_INTERP"
        if p_type == 1:
            loads.append((p_vaddr, data[p_offset:p_offset + p_filesz]))
    assert e_type == 2 and e_machine == 183, f"{path}: type {e_type} machine {e_machine}"
    assert e_entry == 0x40080000, f"{path}: entry {e_entry:#x}"
    return e_entry, loads

seed, boot = image(sys.argv[1]), image(sys.argv[2])
assert seed == boot, f"the images differ: sx {seed} sx-boot {boot}"
PY
printf 'main :: () { }\n' > "$WORK/kernel_checks/hosted.sx"
refusal_case linker-script "error: --linker-script applies to a .none or .sox target alone" "$WORK/kernel_checks" hosted.sx --linker-script kernel.ld -o hosted
refusal_case entry "error: --entry applies to a .none, .sox or .uefi target" "$WORK/kernel_checks" hosted.sx --entry main -o hosted
refusal_case code-model-kernel "error: --code-model kernel is not a code model of the target 'aarch64-unknown-none-elf'" "$WORK/kernel_checks" kernel.sx --target aarch64-none --code-model kernel
refusal_case code-model-large "error: --code-model large on the target 'aarch64-unknown-none-elf' takes --reloc-model static" "$WORK/kernel_checks" kernel.sx --target aarch64-none --code-model large
if command -v zig >/dev/null 2>&1 || command -v lld-link >/dev/null 2>&1; then
    UEFI_EX=examples/platform/a-uefi-application-takes-the-firmware-tables-by-the-microsoft-x64-convention.sx
    mkdir -p "$WORK/uefi_checks/seed" "$WORK/uefi_checks/boot"
    cp "$UEFI_EX" "$WORK/uefi_checks/seed/app.sx"
    cp "$UEFI_EX" "$WORK/uefi_checks/boot/app.sx"
    uefi_seed_err="$(cd "$WORK/uefi_checks/seed" && "$SX_BIN" build --target x86_64-uefi --entry efi_main app.sx 2>&1)"
    uefi_boot_err="$(cd "$WORK/uefi_checks/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --target x86_64-uefi --entry efi_main app.sx 2>&1)"
    if [ "$uefi_seed_err" != "compiled: app.efi" ] || [ "$uefi_boot_err" != "$uefi_seed_err" ]; then
        echo "FAIL [uefi build]: sx='$uefi_seed_err' sx-boot='$uefi_boot_err'" >&2
        exit 1
    fi
    python3 - "$WORK/uefi_checks/seed/app.efi" "$WORK/uefi_checks/boot/app.efi" << 'PY'
import struct, sys
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    assert data[pe:pe + 4] == b"PE\0\0", f"{path}: not PE"
    machine = struct.unpack_from("<H", data, pe + 4)[0]
    magic, subsystem = struct.unpack_from("<H", data, pe + 24)[0], struct.unpack_from("<H", data, pe + 24 + 68)[0]
    assert machine == 0x8664 and magic == 0x20B and subsystem == 10, f"{path}: machine {machine:#x} magic {magic:#x} subsystem {subsystem}"
PY
    echo "selfhost_cli_parity: freestanding linker script + refusals + UEFI image OK"
else
    echo "selfhost_cli_parity: freestanding linker script + refusals OK (UEFI skipped: no zig or lld-link)"
fi

# 7i. Compare the `@BuildOptions` fields that build flags write over `@run`.
mkdir -p "$WORK/buildopt_checks"
cat > "$WORK/buildopt_checks/options.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/build.sx";

configure :: () {
    opts := @buildOptions();
    opts.outputPath = "run-out";
    opts.bundlePath = "run.app";
    opts.bundleId = "run.id";
    opts.appVersion = "1.0.0";
    opts.buildNumber = "1";
    opts.usesNonExemptEncryption = true;
    opts.codesignIdentity = "run-identity";
    opts.provisioningProfile = "run.mobileprovision";
    opts.manifestPath = "run.xml";
    opts.keystorePath = "run.keystore";
    opts.linkerScript = "run.ld";
    opts.entry = "run_entry";
}
@run configure();

build :: (opt: *@BuildOptions) -> bool {
    print("{} {} {} {} {} {}\n", opt.outputPath, opt.bundlePath, opt.bundleId, opt.appVersion, opt.buildNumber, opt.usesNonExemptEncryption);
    print("{} {} {} {} {} {}\n", opt.codesignIdentity, opt.provisioningProfile, opt.manifestPath, opt.keystorePath, opt.linkerScript, opt.entry);
    print("{}\n", opt.targetFrameworkPaths.len);
    return true;
}
@run @onBuild(build);

main :: () { }
EOF
buildopt_case() {
    local want="$1"
    shift
    local zo bo
    zo="$(cd "$WORK/buildopt_checks" && "$SX_BIN" build options.sx "$@" 2>/dev/null)"
    bo="$(cd "$WORK/buildopt_checks" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build options.sx "$@" 2>/dev/null)"
    if [ "$zo" != "$want" ] || [ "$bo" != "$zo" ]; then
        echo "FAIL [build flags $*]: sx='$zo' sx-boot='$bo'" >&2
        exit 1
    fi
}
buildopt_case "$(printf 'run-out run.app run.id 1.0.0 1 true\nrun-identity run.mobileprovision run.xml run.keystore run.ld run_entry\n0')"
buildopt_case "$(printf 'cli-out cli.app cli.id 2.0.0 2 false\ncli-identity cli.mobileprovision cli.xml cli.keystore cli.ld cli_entry\n1')" \
    -o cli-out --bundle cli.app --bundle-id cli.id --app-version 2.0.0 --build-number 2 \
    --uses-non-exempt-encryption false --codesign-identity cli-identity --provisioning-profile cli.mobileprovision \
    --manifest cli.xml --keystore cli.keystore --linker-script cli.ld --entry cli_entry -F "$WORK"
buildopt_case "$(printf 'run-out cli.apk run.id 1.0.0 1 true\nrun-identity run.mobileprovision run.xml run.keystore run.ld run_entry\n0')" --apk cli.apk
echo "selfhost_cli_parity: build flags over @BuildOptions OK"

# 7j. Compare the `.app` bundle of a host macOS build. The bundle is local and
#     signed ad hoc (`codesign -s -`).
if [ "$HOST_OS" = "Darwin" ]; then
    mkdir -p "$WORK/bundle_checks/seed" "$WORK/bundle_checks/boot"
    cat > "$WORK/bundle_checks/app.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    print("hello bundle\n");
    return 0;
}
EOF
    BFLAGS=(--bundle Check.app --bundle-id co.swipelab.sxcheck --app-version 1.2.3 --build-number 42 --uses-non-exempt-encryption false)
    (cd "$WORK/bundle_checks/seed" && "$SX_BIN" build "${BFLAGS[@]}" ../app.sx -o check >/dev/null 2>&1)
    (cd "$WORK/bundle_checks/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build "${BFLAGS[@]}" ../app.sx -o check >/dev/null 2>&1)
    seed_files="$(cd "$WORK/bundle_checks/seed" && find Check.app -type f | sort)"
    boot_files="$(cd "$WORK/bundle_checks/boot" && find Check.app -type f | sort)"
    if [ "$boot_files" != "$seed_files" ] || ! grep -qx "Check.app/Contents/MacOS/check" <<<"$boot_files"; then
        echo "FAIL [bundle layout]: sx='$seed_files' sx-boot='$boot_files'" >&2
        exit 1
    fi
    if ! diff <(plutil -convert xml1 -o - "$WORK/bundle_checks/seed/Check.app/Contents/Info.plist") \
              <(plutil -convert xml1 -o - "$WORK/bundle_checks/boot/Check.app/Contents/Info.plist") >/dev/null \
       || [ "$(plutil -extract CFBundleShortVersionString raw "$WORK/bundle_checks/boot/Check.app/Contents/Info.plist")" != "1.2.3" ] \
       || [ "$(plutil -extract CFBundleVersion raw "$WORK/bundle_checks/boot/Check.app/Contents/Info.plist")" != "42" ]; then
        echo "FAIL [bundle Info.plist]: the Info.plist of sx-boot differs" >&2
        exit 1
    fi
    codesign -v "$WORK/bundle_checks/boot/Check.app"
    if [ "$("$WORK/bundle_checks/boot/Check.app/Contents/MacOS/check")" != "hello bundle" ]; then
        echo "FAIL [bundle run]: the bundled binary prints other output" >&2
        exit 1
    fi
    echo "selfhost_cli_parity: macOS .app bundle (ad hoc signature) OK"
else
    echo "selfhost_cli_parity: .app bundle skipped (needs a macOS host)"
fi

# 7k. Compare the `.apk` of an Android build: the NDK link of the
#     shared library and the SX bundler. The APK is signed with a debug key
#     that the bundler makes in a keystore of this run.
ANDROID_BUILD_TOOLS=""
if [ -n "${ANDROID_HOME:-}" ] && [ -d "$ANDROID_HOME/build-tools" ]; then ANDROID_BUILD_TOOLS="$ANDROID_HOME/build-tools"; fi
if { [ -n "${ANDROID_NDK_HOME:-}" ] || [ -n "${ANDROID_NDK_ROOT:-}" ]; } && [ -n "$ANDROID_BUILD_TOOLS" ] && command -v javac >/dev/null 2>&1; then
    mkdir -p "$WORK/apk_checks/seed" "$WORK/apk_checks/boot"
    cp examples/platform/1666-platform-android-apk-smoke.sx "$WORK/apk_checks/app.sx"
    AFLAGS=(--target android --apk smoke.apk --bundle-id co.swipelab.sxapksmoke --keystore "$WORK/apk_checks/debug.keystore")
    (cd "$WORK/apk_checks/seed" && "$SX_BIN" build "${AFLAGS[@]}" ../app.sx -o libsmoke.so >/dev/null 2>&1)
    (cd "$WORK/apk_checks/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build "${AFLAGS[@]}" ../app.sx -o libsmoke.so >/dev/null 2>&1)
    python3 - "$WORK/apk_checks/seed" "$WORK/apk_checks/boot" << 'PY'
import os, struct, sys, zipfile
entries = []
for d in sys.argv[1:]:
    with zipfile.ZipFile(os.path.join(d, "smoke.apk")) as z:
        entries.append(sorted(z.namelist()))
    data = open(os.path.join(d, "libsmoke.so"), "rb").read(20)
    e_type, e_machine = struct.unpack_from("<HH", data, 16)
    assert data[:4] == b"\x7fELF" and e_type == 3 and e_machine == 183, f"{d}: type {e_type} machine {e_machine}"
assert entries[0] == entries[1], f"the APK entries differ: sx {entries[0]} sx-boot {entries[1]}"
for want in ("AndroidManifest.xml", "classes.dex", "lib/arm64-v8a/libsmoke.so"):
    assert want in entries[1], f"the APK has no {want}"
PY
    echo "selfhost_cli_parity: Android .apk (NDK shared library, debug key) OK"
else
    echo "selfhost_cli_parity: Android .apk skipped (needs the NDK, the SDK build tools and javac)"
fi

# 7l. Compare an Emscripten page: the `emcc` link with the HTML shell of the
#     library, the cache-busting hash in the page, the `emcc` compile of an
#     `@import c` source, and the output and exit of each page's script.
if command -v emcc >/dev/null 2>&1; then
    mkdir -p "$WORK/wasm_checks/seed" "$WORK/wasm_checks/boot"
    printf 'main :: () -> i32 { return 7; }\n' > "$WORK/wasm_checks/ret7.sx"
    wasm_seed_err="$(cd "$WORK/wasm_checks/seed" && "$SX_BIN" build --target wasm ../ret7.sx 2>&1)"
    wasm_boot_err="$(cd "$WORK/wasm_checks/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --target wasm ../ret7.sx 2>&1)"
    if [ "$wasm_seed_err" != "compiled: ret7.html" ] || [ "$wasm_boot_err" != "$wasm_seed_err" ]; then
        echo "FAIL [wasm build]: sx='$wasm_seed_err' sx-boot='$wasm_boot_err'" >&2
        exit 1
    fi
    for f in ret7.js ret7.wasm; do
        if [ ! -s "$WORK/wasm_checks/boot/$f" ]; then
            echo "FAIL [wasm build]: sx-boot wrote no $f" >&2
            exit 1
        fi
    done
    if ! grep -q "Module.locateFile=function(p){return p+'?v=[0-9a-f]\{8\}'}" "$WORK/wasm_checks/boot/ret7.html" \
       || ! diff <(sed 's/v=[0-9a-f]\{8\}/v=HASH/g' "$WORK/wasm_checks/seed/ret7.html") <(sed 's/v=[0-9a-f]\{8\}/v=HASH/g' "$WORK/wasm_checks/boot/ret7.html") >/dev/null; then
        echo "FAIL [wasm page]: the page of sx-boot differs from the page of sx" >&2
        exit 1
    fi
    cat > "$WORK/wasm_checks/api.h" << 'EOF'
#include <stdlib.h>
int c_sum(int a, int b);
EOF
    cat > "$WORK/wasm_checks/api.c" << 'EOF'
#include "api.h"
int c_sum(int a, int b) { return a + b + atoi("35"); }
EOF
    cat > "$WORK/wasm_checks/csum.sx" << 'EOF'
@import c {
    @include "api.h";
    @source "api.c";
};
main :: () -> i32 { return c_sum(3, 4); }
EOF
    (cd "$WORK/wasm_checks/seed" && "$SX_BIN" build --target wasm ../csum.sx >/dev/null 2>&1)
    (cd "$WORK/wasm_checks/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --no-cache --target wasm ../csum.sx >/dev/null 2>&1)
    NODE_BIN="$(command -v "${NODE:-node}" || true)"
    case "$NODE_BIN" in
        "") if [ -n "${NODE:-}" ]; then echo "FAIL [wasm]: cannot find NODE=$NODE" >&2; exit 1; fi ;;
        /*) ;;
        *) NODE_BIN="$ROOT/$NODE_BIN" ;;
    esac
    CLANG="$CLANG_BIN" python3 - "$WORK" "$NODE_BIN" << 'PY'
from pathlib import Path
import subprocess, sys

work, node = Path(sys.argv[1]), sys.argv[2]
examples = (
    "std/a-written-file-reports-its-kind-size-and-link-count",
    "std/a-zero-timeout-poll-with-no-descriptors-returns-zero",
    "types/reflected-member-slices-preserve-names-and-values",
    "types/builtin-sizes-match-their-storage-strides",
    "platform/a-gl-shader-uses-only-the-text-in-its-source-slice",
)
failed = False
for bits in (32, 64):
    target = f"wasm{bits}-unknown-emscripten"
    out = work / "wasm_checks" / target
    out.mkdir()
    run = bool(node)
    if bits == 64:
        probe = subprocess.run(["emcc", "-sMEMORY64", "-x", "c", "-", "-o", "probe.js"],
                               input=b"int main(void) { return sizeof(void*) != 8; }",
                               cwd=out, capture_output=True)
        if probe.returncode:
            print("selfhost_cli_parity: wasm64 skipped (emcc memory64 probe failed)",
                  probe.stderr.decode(errors="replace"), file=sys.stderr)
            continue
        if run:
            check = subprocess.run([node, "probe.js"], cwd=out, capture_output=True, timeout=10)
            if check.returncode:
                print("selfhost_cli_parity: wasm64 build only (node memory64 probe failed)",
                      check.stderr.decode(errors="replace"), file=sys.stderr)
                run = False
    for example in examples:
        src = Path("examples", example + ".sx").resolve()
        name = src.stem
        build = subprocess.run([work / "sx-boot", "build", "--no-cache", "--target", target, src],
                               cwd=out, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if build.returncode or b"function signature mismatch" in build.stdout:
            print(f"FAIL [{target} {name} build]: {build.stdout.decode(errors='replace')}", file=sys.stderr)
            failed = True
            continue
        if not run:
            print(f"selfhost_cli_parity: {target} {name} built (node execution skipped)")
            continue
        expected = (src.parent / "expected" / (name + ".stdout")).read_bytes()
        try:
            page = subprocess.run([node, name + ".js"], cwd=out, capture_output=True, timeout=10)
        except subprocess.TimeoutExpired:
            print(f"FAIL [{target} {name}]: node timed out", file=sys.stderr)
            failed = True
            continue
        if page.returncode or page.stdout != expected:
            print(f"FAIL [{target} {name}]: node exit {page.returncode}, expected {expected!r}, "
                  f"got {page.stdout!r} {page.stderr!r}", file=sys.stderr)
            failed = True
        else:
            print(f"selfhost_cli_parity: {target} {name} OK")
sys.exit(failed)
PY
    if [ -n "$NODE_BIN" ]; then
        cat > "$WORK/wasm_checks/hello.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    print("hello wasm\n");
    return 0;
}
EOF
        (cd "$WORK/wasm_checks/seed" && "$SX_BIN" build --target wasm ../hello.sx >/dev/null 2>&1)
        (cd "$WORK/wasm_checks/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --target wasm ../hello.sx >/dev/null 2>&1)
        hello_seed="$(cd "$WORK/wasm_checks/seed" && "$NODE_BIN" hello.js)"
        hello_boot="$(cd "$WORK/wasm_checks/boot" && "$NODE_BIN" hello.js)"
        if [ "$hello_boot" != "hello wasm" ] || [ "$hello_seed" != "$hello_boot" ]; then
            echo "FAIL [wasm print]: sx='$hello_seed' sx-boot='$hello_boot'" >&2
            exit 1
        fi
        for page in ret7:7 csum:42; do
            set +e
            (cd "$WORK/wasm_checks/seed" && "$NODE_BIN" "${page%%:*}.js"); wz_rc=$?
            (cd "$WORK/wasm_checks/boot" && "$NODE_BIN" "${page%%:*}.js"); wb_rc=$?
            set -e
            if [ "$wz_rc" -ne "${page##*:}" ] || [ "$wb_rc" -ne "$wz_rc" ]; then
                echo "FAIL [wasm run ${page%%:*}]: node exit sx=$wz_rc sx-boot=$wb_rc" >&2
                exit 1
            fi
        done
    fi
    # The emcc compile of an `@import c` source: a cached object serves only
    # the `--cpu` it was compiled for, and a `--linker` compiles every build
    # with that command and keeps no object in the cache.
    WASM_TOOLS="$WORK/wasm_checks/tools"
    mkdir -p "$WASM_TOOLS/path"
    for tool in path/emcc wasm-cc; do
        cat > "$WASM_TOOLS/$tool" << EOF
#!/bin/sh
echo "emcc \$*" >> "\$WASM_TOOL_LOG"
exec "$(command -v emcc)" "\$@"
EOF
        chmod +x "$WASM_TOOLS/$tool"
    done
    for side in seed boot; do
        if [ "$side" = seed ]; then exe="$SX_BIN"; else exe="$WORK/sx-boot"; fi
        mkdir -p "$WORK/wasm_checks/cpu_$side" "$WORK/wasm_checks/linker_$side"
        for cpu in generic bleeding-edge generic; do
            (cd "$WORK/wasm_checks/cpu_$side" && WASM_TOOL_LOG="$WORK/wasm_checks/cpu_$side.log" PATH="$WASM_TOOLS/path:$PATH" \
                CLANG="$CLANG_BIN" "$exe" build --target wasm --cpu "$cpu" ../csum.sx >/dev/null 2>&1)
        done
        for n in 1 2; do
            (cd "$WORK/wasm_checks/linker_$side" && WASM_TOOL_LOG="$WORK/wasm_checks/linker_$side.log" \
                CLANG="$CLANG_BIN" "$exe" build --target wasm --linker "$WASM_TOOLS/wasm-cc" ../csum.sx >/dev/null 2>&1)
        done
    done
    cpu_seed="$(grep -- ' -c ' "$WORK/wasm_checks/cpu_seed.log" | grep -o -- '-mcpu=[a-z-]*' | tr '\n' ' ' || true)"
    cpu_boot="$(grep -- ' -c ' "$WORK/wasm_checks/cpu_boot.log" | grep -o -- '-mcpu=[a-z-]*' | tr '\n' ' ' || true)"
    if [ "$cpu_seed" != "-mcpu=generic -mcpu=bleeding-edge " ] || [ "$cpu_boot" != "$cpu_seed" ]; then
        echo "FAIL [wasm C cache --cpu]: emcc -c sx='$cpu_seed' sx-boot='$cpu_boot'" >&2
        exit 1
    fi
    linker_seed="$(grep -c -- ' -c ' "$WORK/wasm_checks/linker_seed.log" || true)"
    linker_boot="$(grep -c -- ' -c ' "$WORK/wasm_checks/linker_boot.log" || true)"
    if [ "$linker_seed" -ne 2 ] || [ "$linker_boot" -ne "$linker_seed" ] || [ ! -s "$WORK/wasm_checks/linker_boot/csum.wasm" ]; then
        echo "FAIL [wasm C --linker]: compiles sx=$linker_seed sx-boot=$linker_boot" >&2
        exit 1
    fi
    if [ -n "$NODE_BIN" ]; then
        set +e
        (cd "$WORK/wasm_checks/linker_boot" && "$NODE_BIN" csum.js); wl_rc=$?
        set -e
        if [ "$wl_rc" -ne 42 ]; then
            echo "FAIL [wasm C --linker run]: node exit $wl_rc" >&2
            exit 1
        fi
    fi
    set +e
    wasm_run_out="$("$WORK/sx-boot" run --target wasm "$WORK/wasm_checks/ret7.sx" 2>&1)"
    wasm_run_rc=$?
    set -e
    if [ "$wasm_run_rc" -eq 0 ] || ! grep -qF "'run' is not supported for wasm targets" <<<"$wasm_run_out"; then
        echo "FAIL [wasm run refusal]: rc=$wasm_run_rc out='$wasm_run_out'" >&2
        exit 1
    fi
    echo "selfhost_cli_parity: Emscripten page (emcc link + C compile, shell, hash, node exit) OK"
else
    echo "selfhost_cli_parity: Emscripten page skipped (no emcc)"
fi

# 7n. Compare a `--self-contained` build, which `zig cc` links: a host
#     program that runs, a static x86-64 musl executable, and an `@import c`
#     source that compiles against the libc headers of that zig.
if command -v zig >/dev/null 2>&1; then
    mkdir -p "$WORK/self_contained/seed" "$WORK/self_contained/boot"
    cat > "$WORK/self_contained/p.sx" << 'EOF'
@import "modules/std.sx";
main :: () -> i32 {
    print("self-contained\n");
    return 7;
}
EOF
    for side in seed boot; do
        if [ "$side" = seed ]; then exe="$SX_BIN"; else exe="$WORK/sx-boot"; fi
        (cd "$WORK/self_contained/$side" && CLANG="$CLANG_BIN" "$exe" build --self-contained ../p.sx -o host >/dev/null 2>&1)
        (cd "$WORK/self_contained/$side" && CLANG="$CLANG_BIN" "$exe" build --self-contained --target linux-musl ../p.sx -o musl >/dev/null 2>&1)
    done
    set +e
    sc_seed_out="$("$WORK/self_contained/seed/host")"; sc_seed_rc=$?
    sc_boot_out="$("$WORK/self_contained/boot/host")"; sc_boot_rc=$?
    set -e
    if [ "$sc_seed_out" != "self-contained" ] || [ "$sc_boot_out" != "$sc_seed_out" ] || [ "$sc_seed_rc" -ne 7 ] || [ "$sc_boot_rc" -ne 7 ]; then
        echo "FAIL [--self-contained host]: sx=($sc_seed_rc,'$sc_seed_out') sx-boot=($sc_boot_rc,'$sc_boot_out')" >&2
        exit 1
    fi
    python3 - "$WORK/self_contained/seed/musl" "$WORK/self_contained/boot/musl" << 'PY'
import struct, sys
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    e_type, e_machine = struct.unpack_from("<HH", data, 16)
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    kinds = [struct.unpack_from("<I", data, e_phoff + i * e_phentsize)[0] for i in range(e_phnum)]
    assert data[:4] == b"\x7fELF" and e_machine == 62 and e_type in (2, 3), f"{path}: type {e_type} machine {e_machine}"
    assert 3 not in kinds, f"{path}: has PT_INTERP, so it is not static"
PY
    # The libc of the headers is the libc of the link: musl for a
    # `--self-contained` musl build, and glibc for a glibc target that a
    # bundled zig (`$SX_ZIG`) links.
    cat > "$WORK/self_contained/libc.h" << 'EOF'
#include <stdio.h>
int c_put(int v);
EOF
    cat > "$WORK/self_contained/libc.c" << 'EOF'
#include "libc.h"
#ifdef __GLIBC__
#define SX_LIBC "sx-libc-glibc"
#else
#define SX_LIBC "sx-libc-musl"
#endif
int c_put(int v) { return printf("%s %d\n", SX_LIBC, v); }
EOF
    cat > "$WORK/self_contained/cstdio.sx" << 'EOF'
@import c {
    @include "libc.h";
    @source "libc.c";
};
main :: () -> i32 {
    c_put(42);
    return 0;
}
EOF
    for side in seed boot; do
        if [ "$side" = seed ]; then exe="$SX_BIN"; else exe="$WORK/sx-boot"; fi
        if ! (cd "$WORK/self_contained/$side" && CLANG="$CLANG_BIN" "$exe" build --self-contained --target linux-musl ../cstdio.sx -o musl-c > musl-c.log 2>&1); then
            echo "FAIL [--self-contained musl @import c]: $side: $(cat "$WORK/self_contained/$side/musl-c.log")" >&2
            exit 1
        fi
        if ! (cd "$WORK/self_contained/$side" && SX_ZIG="$(command -v zig)" CLANG="$CLANG_BIN" "$exe" build --target x86_64-linux-gnu ../cstdio.sx -o gnu-c > gnu-c.log 2>&1); then
            echo "FAIL [SX_ZIG glibc @import c]: $side: $(cat "$WORK/self_contained/$side/gnu-c.log")" >&2
            exit 1
        fi
    done
    # At -O0 the destructor is out of line and needs zig cc's C++ runtime.
    cat > "$WORK/self_contained/cx.h" <<'EOF'
int cx_len(void);
EOF
    cat > "$WORK/self_contained/cx.cpp" <<'EOF'
#include <string>
extern "C" int cx_len(void) { std::string s("hello"); return (int)s.size(); }
EOF
    cat > "$WORK/self_contained/cx.sx" <<'EOF'
@import c {
    @include "cx.h";
    @source "cx.cpp";
};
main :: () -> i32 { return cx_len(); }
EOF
    if ! (cd "$WORK/self_contained/boot" && CLANG="$CLANG_BIN" "$WORK/sx-boot" build --opt 0 --self-contained --target linux-musl ../cx.sx -o musl-cxx > musl-cxx.log 2>&1); then
        tail -40 "$WORK/self_contained/boot/musl-cxx.log" >&2
        exit 1
    fi
    test -s "$WORK/self_contained/boot/musl-cxx"
    python3 - "$WORK/self_contained/seed" "$WORK/self_contained/boot" << 'PY'
import os, struct, sys
for side in sys.argv[1:]:
    for name, mark, interp in (("musl-c", b"sx-libc-musl", False), ("gnu-c", b"sx-libc-glibc", True)):
        path = os.path.join(side, name)
        data = open(path, "rb").read()
        e_machine = struct.unpack_from("<H", data, 18)[0]
        e_phoff = struct.unpack_from("<Q", data, 32)[0]
        e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
        kinds = [struct.unpack_from("<I", data, e_phoff + i * e_phentsize)[0] for i in range(e_phnum)]
        assert data[:4] == b"\x7fELF" and e_machine == 62, f"{path}: machine {e_machine}"
        assert (3 in kinds) == interp, f"{path}: PT_INTERP {3 in kinds}, want {interp}"
        assert mark in data, f"{path}: compiled against other libc headers (no {mark!r})"
PY
    set +e
    sc_bad_out="$(CLANG="$CLANG_BIN" "$WORK/sx-boot" build --self-contained --target ios-sim "$WORK/self_contained/p.sx" -o "$WORK/self_contained/ios" 2>&1)"
    sc_bad_rc=$?
    set -e
    if [ "$sc_bad_rc" -eq 0 ] || ! grep -qF -- "--self-contained supports macOS/Linux/win64 targets only" <<<"$sc_bad_out"; then
        echo "FAIL [--self-contained ios]: rc=$sc_bad_rc out='$sc_bad_out'" >&2
        exit 1
    fi
    echo "selfhost_cli_parity: --self-contained host + musl links, zig libc headers of @import c OK"
else
    echo "selfhost_cli_parity: --self-contained skipped (no zig)"
fi

# 7m. Compare the default output path of a build, `--time`, and the
#     messages of `--emit-obj` and `--compile-only`.
mkdir -p "$WORK/output_checks/seed" "$WORK/output_checks/boot"
printf 'main :: () -> i32 { return 7; }\n' > "$WORK/output_checks/prog.sx"
for side in seed boot; do
    if [ "$side" = seed ]; then exe="$SX_BIN"; else exe="$WORK/sx-boot"; fi
    (cd "$WORK/output_checks/$side" && CLANG="$CLANG_BIN" "$exe" build ../prog.sx > out.txt 2> build.txt)
    (cd "$WORK/output_checks/$side" && CLANG="$CLANG_BIN" "$exe" build --emit-obj ../prog.sx -o dbg/prog 2> emit.txt)
    (cd "$WORK/output_checks/$side" && CLANG="$CLANG_BIN" "$exe" build --compile-only ../prog.sx 2> only.txt)
    (cd "$WORK/output_checks/$side" && CLANG="$CLANG_BIN" "$exe" build --time ../prog.sx -o timed 2> time.txt)
done
for f in out.txt build.txt emit.txt only.txt; do
    if ! cmp -s "$WORK/output_checks/seed/$f" "$WORK/output_checks/boot/$f"; then
        echo "FAIL [build messages $f]: sx='$(cat "$WORK/output_checks/seed/$f")' sx-boot='$(cat "$WORK/output_checks/boot/$f")'" >&2
        exit 1
    fi
done
set +e
"$WORK/output_checks/boot/prog"; out_rc=$?
"$WORK/output_checks/boot/dbg/prog"; dbg_rc=$?
set -e
if [ "$out_rc" -ne 7 ] || [ "$dbg_rc" -ne 7 ] || [ ! -f "$WORK/output_checks/boot/dbg/prog.o" ] || [ ! -f "$WORK/output_checks/boot/prog.o" ] \
   || ! grep -q -- "--- timing ---" "$WORK/output_checks/boot/time.txt" || ! grep -q "compiled: timed" "$WORK/output_checks/boot/time.txt"; then
    echo "FAIL [build outputs]: rc=$out_rc/$dbg_rc time='$(cat "$WORK/output_checks/boot/time.txt")'" >&2
    exit 1
fi
echo "selfhost_cli_parity: build output paths + --time + --emit-obj/--compile-only messages OK"

# 8. Verify zero-libc native Linux ELF binary CLI (local on Linux, arm64 Lima VM on macOS).
"$WORK/sx-boot" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx-boot-native"
native_info="$(file -b "$WORK/sx-boot-native")"
case "$native_info" in
    *"ELF 64-bit"*"statically linked"*) ;;
    *) echo "FAIL [native ELF]: expected static ELF64, got: $native_info" >&2; exit 1 ;;
esac

printf '%s\n' "$expected_version" > "$WORK/expected-version"
NATIVE_SCRIPT="$(cat << 'EOS'
set -euo pipefail
W="$(mktemp -d /tmp/sx_native_cli.XXXXXX)"
trap 'rm -rf "$W"' EXIT
tar -xf - -C "$W"
cd "$W"
chmod +x ./sx-boot-native
export SX_STDLIB_PATH="$W/library"

[ "$(./sx-boot-native --version)" = "$(cat expected-version)" ]
[ "$(./sx-boot-native -V)" = "$(cat expected-version)" ]
./sx-boot-native ir-dump examples/basic/0010-basic-basic.sx | grep "func @main() -> i32 {" >/dev/null
./sx-boot-native ir --opt 0 examples/basic/0010-basic-basic.sx | grep "define i32 @main()" >/dev/null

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
./sx-boot-native test "$W/ct.sx" 2>&1 | grep "1 passed (comptime)" >/dev/null
if command -v clang-22 >/dev/null 2>&1 || command -v clang >/dev/null 2>&1; then
    ./sx-boot-native test "$W/tdir/ok.sx" 2>&1 | grep "1 passed · 2 skipped" >/dev/null
    set +e
    bad_out="$(./sx-boot-native test "$W/tdir/nested/bad.sx" 2>&1)"
    brc=$?
    set -e
    [ "$brc" -ne 0 ]
    grep -q "0 passed · 2 failed" <<<"$bad_out"
    grep -q "CRASH bad exit2" <<<"$bad_out"
    set +e
    pkg_native_out="$(./sx-boot-native test --no-cache "$W/tdir" 2>&1)"
    pnrc=$?
    set -e
    [ "$pnrc" -ne 0 ]
    grep -q "Compiled tdir/ok.sx" <<<"$pkg_native_out"
    grep -q "Compiled tdir/nested/bad.sx" <<<"$pkg_native_out"
    grep -q "2 packages: 1 passed · 2 failed · 2 skipped" <<<"$pkg_native_out"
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
        assert kind == "exit" and code == "0" and out == subprocess.check_output([exe, "--version"])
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
        -C "$WORK" sx-boot-native expected-version \
        | CLANG="$CLANG_BIN" bash -c "$NATIVE_SCRIPT"
else
    COPYFILE_DISABLE=1 tar "${TAR_OPTS[@]}" -cf - -C "$ROOT" library examples/basic/0010-basic-basic.sx \
        -C "$WORK" sx-boot-native expected-version \
        | limactl shell "$VM" bash -c "$NATIVE_SCRIPT"
fi
echo "selfhost_cli_parity: zero-libc native ELF [$ARCH] CLI + --batch OK"
echo "selfhost_cli_parity: ALL GATES PASSED"
