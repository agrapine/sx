#!/bin/bash
# Lockstep parity gate for the self-hosted LLVM 22 textual IR backend
# (`compiler/backend/llvm/`).
#
# Usage:
#   [SX_BIN=/path/to/sx] [JOBS=8] bash tests/llvm_parity.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

run_worker() {
    local work="$1" sx="$2" clang_bin="$3" ldflags="$4" rel="$5"
    local id
    id="$(printf '%s' "$rel" | tr '/.' '__')"
    local dir="$work/cases/$id"
    mkdir -p "$dir"
    local status_file="$work/status/$id"
    local ex="examples/$rel"

    if [ ! -f "$ex" ]; then
        printf 'FAIL %s :: missing example file\n' "$rel" > "$status_file"
        return 0
    fi

    local err=""
    if ! err="$("$sx" build "$ex" -o "$dir/oracle" 2>&1)"; then
        printf 'FAIL %s :: oracle build failed: %s\n' "$rel" "$(printf '%s' "$err" | head -n 3 | tr '\n' ' ')" > "$status_file"
        return 0
    fi

    local oec=0
    set +e
    "$dir/oracle" > "$dir/oracle.stdout" 2> "$dir/oracle.stderr"
    oec=$?
    set -e

    if ! err="$("$sx" ir-bin "$ex" -o "$dir/mod.sir" 2>&1)"; then
        printf 'FAIL %s :: ir-bin failed: %s\n' "$rel" "$(printf '%s' "$err" | head -n 3 | tr '\n' ' ')" > "$status_file"
        return 0
    fi

    if ! err="$("$work/sx-llvm" "$dir/mod.sir" -o "$dir/mod.ll" 2>&1)"; then
        printf 'FAIL %s :: sx-llvm failed: %s\n' "$rel" "$(printf '%s' "$err" | head -n 3 | tr '\n' ' ')" > "$status_file"
        return 0
    fi

    if ! err="$("$work/sx-llvm" "$dir/mod.sir" -o "$dir/mod.det.ll" 2>&1)"; then
        printf 'FAIL %s :: sx-llvm determinism run failed: %s\n' "$rel" "$(printf '%s' "$err" | head -n 3 | tr '\n' ' ')" > "$status_file"
        return 0
    fi
    if ! cmp -s "$dir/mod.ll" "$dir/mod.det.ll"; then
        printf 'FAIL %s :: non-deterministic .ll output\n' "$rel" > "$status_file"
        return 0
    fi

    local cmd0=("$clang_bin" -Wno-override-module -O0 "$dir/mod.ll")
    local cmd2=("$clang_bin" -Wno-override-module -O2 "$dir/mod.ll")
    if grep -q "sx_trace_" "$dir/mod.ll"; then
        cmd0+=("$work/sx_trace.o")
        cmd2+=("$work/sx_trace.o")
    fi
    if [ -n "$ldflags" ]; then
        # shellcheck disable=SC2206
        cmd0+=($ldflags)
        # shellcheck disable=SC2206
        cmd2+=($ldflags)
    fi
    cmd0+=(-o "$dir/bin.o0")
    cmd2+=(-o "$dir/bin.o2")

    if ! err="$("${cmd0[@]}" 2>&1)"; then
        printf 'FAIL %s :: clang -O0 failed: %s\n' "$rel" "$(printf '%s' "$err" | head -n 4 | tr '\n' ' ')" > "$status_file"
        return 0
    fi

    if ! err="$("${cmd2[@]}" 2>&1)"; then
        printf 'FAIL %s :: clang -O2 failed: %s\n' "$rel" "$(printf '%s' "$err" | head -n 4 | tr '\n' ' ')" > "$status_file"
        return 0
    fi

    local ec0=0 ec2=0
    set +e
    "$dir/bin.o0" > "$dir/o0.stdout" 2> "$dir/o0.stderr"
    ec0=$?
    "$dir/bin.o2" > "$dir/o2.stdout" 2> "$dir/o2.stderr"
    ec2=$?
    set -e

    if [ "$oec" -ne "$ec0" ] || [ "$oec" -ne "$ec2" ]; then
        printf 'FAIL %s :: exit code mismatch oracle=%d -O0=%d -O2=%d\n' "$rel" "$oec" "$ec0" "$ec2" > "$status_file"
        return 0
    fi

    if ! cmp -s "$dir/oracle.stdout" "$dir/o0.stdout"; then
        printf 'FAIL %s :: stdout mismatch at -O0\n' "$rel" > "$status_file"
        return 0
    fi

    if ! cmp -s "$dir/oracle.stdout" "$dir/o2.stdout"; then
        printf 'FAIL %s :: stdout mismatch at -O2\n' "$rel" > "$status_file"
        return 0
    fi

    printf 'PASS %s\n' "$rel" > "$status_file"
}

if [ "${1:-}" = "--worker" ]; then
    run_worker "$2" "$3" "$4" "$5" "$6"
    exit 0
fi

SX_BIN="${SX_BIN:-$ROOT/zig-out/bin/sx}"
if [ ! -x "$SX_BIN" ]; then
    echo "llvm_parity: SX_BIN not executable: $SX_BIN" >&2
    exit 1
fi

if [ -x /opt/homebrew/opt/llvm@22/bin/clang ]; then
    CLANG=/opt/homebrew/opt/llvm@22/bin/clang
elif command -v clang-22 >/dev/null 2>&1; then
    CLANG="$(command -v clang-22)"
elif command -v clang >/dev/null 2>&1; then
    CLANG="$(command -v clang)"
else
    echo "llvm_parity: clang not found" >&2
    exit 1
fi

OPT=""
if [ -n "${LLVM_OPT:-}" ] && [ -x "$LLVM_OPT" ]; then
    OPT="$LLVM_OPT"
elif [ -x /opt/homebrew/opt/llvm@22/bin/opt ]; then
    OPT=/opt/homebrew/opt/llvm@22/bin/opt
elif [ -x /usr/local/opt/llvm@22/bin/opt ]; then
    OPT=/usr/local/opt/llvm@22/bin/opt
elif command -v opt-22 >/dev/null 2>&1; then
    OPT="$(command -v opt-22)"
elif command -v opt >/dev/null 2>&1; then
    OPT="$(command -v opt)"
fi

HOST_OS="$(uname -s)"
HOST_LDFLAGS=""
if [ "$HOST_OS" = "Linux" ]; then
    HOST_LDFLAGS="-lm"
fi

if [ -n "${JOBS:-}" ]; then
    PAR_JOBS="$JOBS"
else
    PAR_JOBS="$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)"
    if [ "$PAR_JOBS" -gt 8 ]; then
        PAR_JOBS=8
    fi
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/sx-llvm-parity.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/cases" "$work/status"

"$SX_BIN" build compiler/boot_lint.sx -o "$work/boot_lint" >/dev/null
"$work/boot_lint" compiler/backend/llvm/*.sx
echo "llvm_parity: boot_lint OK"

"$SX_BIN" build compiler/backend/llvm/main.sx -o "$work/sx-llvm" >/dev/null
echo "llvm_parity: built sx-llvm"

"$CLANG" -O2 -c library/vendors/sx_trace_runtime/sx_trace.c -o "$work/sx_trace.o"

locked_count="$(grep -cv '^[[:space:]]*$' tests/llvm_parity_locked.txt)"
if [ "$locked_count" -lt 150 ]; then
    echo "llvm_parity: locked list has $locked_count entries, expected at least 150" >&2
    exit 1
fi

# Verify every native_parity_locked.txt entry is covered.
while IFS= read -r base; do
    [ -z "$base" ] && continue
    if ! grep -qx "basic/${base}.sx" tests/llvm_parity_locked.txt; then
        echo "llvm_parity: missing native_parity_locked entry basic/${base}.sx" >&2
        exit 1
    fi
done < tests/native_parity_locked.txt

grep -v '^[[:space:]]*$' tests/llvm_parity_locked.txt | \
    xargs -P "$PAR_JOBS" -n 1 bash "$0" --worker "$work" "$SX_BIN" "$CLANG" "$HOST_LDFLAGS"

passed=0
failed=0
while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    id="$(printf '%s' "$rel" | tr '/.' '__')"
    line="$(cat "$work/status/$id")"
    case "$line" in
        PASS\ *)
            passed=$((passed + 1))
            ;;
        *)
            echo "$line" >&2
            failed=$((failed + 1))
            ;;
    esac
done < tests/llvm_parity_locked.txt

echo "llvm_parity [host=$HOST_OS -O0/-O2 + determinism]: ${passed}/${locked_count} exact pass"
if [ "$failed" -ne 0 ]; then
    exit 1
fi

# Cross-target IR compilation check for Linux x86_64 and Linux aarch64.
cross_ok=0
for spec in "x86_64-linux:x86_64-unknown-linux-gnu" "aarch64-linux:aarch64-unknown-linux-gnu"; do
    sx_tgt="${spec%%:*}"
    ll_tgt="${spec##*:}"
    for rel in \
        basic/0011-basic-stdout.sx \
        cfnptr/1637-cfnptr-cabi-struct-abi.sx \
        errors/1026-errors-failable-main.sx \
        modules/0721-modules-hashmap.sx \
        modules/2057-modules-json-float.sx \
        vectors/1500-vectors-vector-math.sx \
        atomics/1702-atomics-cas.sx \
        protocols/0415-protocols-protocols.sx; do
        cid="$(printf '%s_%s' "$sx_tgt" "$rel" | tr '/.-' '___')"
        "$SX_BIN" ir-bin --target "$sx_tgt" "examples/$rel" -o "$work/${cid}.sir" >/dev/null
        "$work/sx-llvm" --target "$ll_tgt" "$work/${cid}.sir" -o "$work/${cid}.ll"
        "$CLANG" -target "$ll_tgt" -O0 -c "$work/${cid}.ll" -o /dev/null
        "$CLANG" -target "$ll_tgt" -O2 -c "$work/${cid}.ll" -o /dev/null
        cross_ok=$((cross_ok + 1))
    done
done
echo "llvm_parity [cross-target x86_64/aarch64-linux -O0/-O2]: ${cross_ok}/${cross_ok} IR codegen OK"

# Cross-target emit-ll parity across all supported target shorthands and triples.
"$SX_BIN" build compiler/driver/main.sx -o "$work/sx-boot" >/dev/null
cat > "$work/target_probe.sx" << 'EOF'
inline if @host.os == .android {
    ProbeActivity :: @JniClass("co/example/ProbeActivity", main = true) { }
}
main :: () -> i32 {
    inline if @host.os == .ios and @host.isSimulator and @host.arch == .aarch64 { return 11; }
    inline if @host.os == .ios and @host.isSimulator and @host.arch == .x86_64 { return 12; }
    inline if @host.os == .ios and !@host.isSimulator { return 13; }
    inline if @host.os == .android and @host.arch == .aarch64 { return 14; }
    inline if @host.os == .android and @host.arch == .x86_64 { return 15; }
    inline if @host.os == .wasm and @host.arch == .wasm32 and @host.pointerSize == 4 { return 16; }
    inline if @host.os == .wasm and @host.arch == .wasm64 and @host.pointerSize == 8 { return 17; }
    inline if @host.os == .none and @host.arch == .aarch64 { return 18; }
    inline if @host.os == .none and @host.arch == .x86_64 { return 19; }
    inline if @host.os == .sox and @host.arch == .aarch64 { return 20; }
    inline if @host.os == .uefi and @host.arch == .x86_64 { return 21; }
    inline if @host.os == .windows and @host.arch == .x86_64 { return 22; }
    inline if @host.os == .windows and @host.arch == .aarch64 { return 23; }
    inline if @host.os == .macos and @host.arch == .aarch64 { return 24; }
    inline if @host.os == .macos and @host.arch == .x86_64 { return 25; }
    return 99;
}
EOF

probe_ok=0
for spec in \
    "ios-sim|arm64-apple-ios15.0-simulator|11" \
    "ios-sim-x86|x86_64-apple-ios15.0-simulator|12" \
    "ios|arm64-apple-ios15.0|13" \
    "android|aarch64-unknown-linux-android21|14" \
    "android-x86_64|x86_64-unknown-linux-android21|15" \
    "wasm32-unknown-emscripten|wasm32-unknown-emscripten|16" \
    "wasm32-freestanding|wasm32-freestanding|16" \
    "wasm64|wasm64-unknown-emscripten|17" \
    "aarch64-none|aarch64-unknown-none-elf|18" \
    "x86_64-none|x86_64-unknown-none-elf|19" \
    "aarch64-sox|aarch64-unknown-none-elf|20" \
    "x86_64-uefi|x86_64-unknown-uefi|21" \
    "x86_64-windows-msvc|x86_64-unknown-windows-msvc|22" \
    "aarch64-windows-msvc|aarch64-unknown-windows-msvc|23" \
    "aarch64-apple-macos|aarch64-apple-macos|24" \
    "x86_64-apple-macos|x86_64-apple-macos|25"; do
    IFS='|' read -r raw_tgt exp_triple exp_ret <<< "$spec"
    pid="$(printf '%s' "$raw_tgt" | tr '/.-' '___')"
    ll_out="$work/probe_${pid}.ll"
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target "$raw_tgt" "$work/target_probe.sx" -o "$ll_out"
    if ! grep -qx "target triple = \"${exp_triple}\"" "$ll_out"; then
        echo "FAIL emit-ll target/$raw_tgt: expected triple '${exp_triple}'" >&2
        exit 1
    fi
    if ! grep -q "ret i32 ${exp_ret}" "$ll_out"; then
        echo "FAIL emit-ll host/$raw_tgt: expected 'ret i32 ${exp_ret}'" >&2
        exit 1
    fi
    if [ -n "$OPT" ]; then
        "$OPT" --passes=verify -disable-output "$ll_out"
    fi
    "$CLANG" -Wno-override-module -target "$exp_triple" -O0 -c "$ll_out" -o /dev/null
    "$CLANG" -Wno-override-module -target "$exp_triple" -O2 -c "$ll_out" -o /dev/null
    probe_ok=$((probe_ok + 1))
done
echo "llvm_parity [sx-boot emit-ll target matrix]: ${probe_ok}/${probe_ok} targets verified OK"

# sx-boot emit-ll FFI lowering checks (JNI, extern Obj-C, Android Activity, negative diagnostic).
boot_ffi_ok=0
for spec in \
    "|examples/ffi-jni/1408-ffi-jni-call-09-static.sx" \
    "|examples/ffi-objc/1328-ffi-objc-call-02-void-return.sx" \
    "android|examples/ffi-jni/1423-ffi-jni-main-01-emit.sx"; do
    IFS='|' read -r f_tgt f_src <<< "$spec"
    fid="$(printf '%s' "$f_src" | tr '/.-' '___')"
    f_ll="$work/boot_ffi_${fid}.ll"
    if [ -n "$f_tgt" ]; then
        SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target "$f_tgt" "$f_src" -o "$f_ll"
    else
        SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll "$f_src" -o "$f_ll"
    fi
    if [ -n "$OPT" ]; then
        "$OPT" --passes=verify -disable-output "$f_ll"
    fi
    boot_ffi_ok=$((boot_ffi_ok + 1))
done
set +e
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll examples/ffi-jni/1410-ffi-jni-call-11-unsupported-return-diag.sx -o "$work/boot_ffi_neg.ll" >/dev/null 2>&1
neg_rc=$?
set -e
if [ "$neg_rc" -eq 0 ]; then
    echo "FAIL sx-boot emit-ll FFI negative: expected non-zero exit on 1410-ffi-jni-call-11-unsupported-return-diag.sx" >&2
    exit 1
fi
boot_ffi_ok=$((boot_ffi_ok + 1))
echo "llvm_parity [sx-boot emit-ll FFI]: ${boot_ffi_ok}/${boot_ffi_ok} checks OK"

# Cross-target sx-llvm corpus verification.
matrix_ok=0
for spec in \
    "ios-sim|arm64-apple-ios15.0-simulator|basic/0011-basic-stdout.sx" \
    "ios-sim|arm64-apple-ios15.0-simulator|cfnptr/1637-cfnptr-cabi-struct-abi.sx" \
    "ios|arm64-apple-ios15.0|basic/0011-basic-stdout.sx" \
    "android|aarch64-unknown-linux-android21|ffi-jni/1401-ffi-jni-call-02-void.sx" \
    "android|aarch64-unknown-linux-android21|ffi-jni/1423-ffi-jni-main-01-emit.sx" \
    "android|aarch64-unknown-linux-android21|ffi-jni/1425-ffi-jni-main-03-ctor.sx" \
    "aarch64-apple-macos|aarch64-apple-macos|ffi-jni/1408-ffi-jni-call-09-static.sx" \
    "aarch64-apple-macos|aarch64-apple-macos|ffi-jni/1427-ffi-jni-call-12-narrow-int-returns.sx" \
    "aarch64-apple-macos|aarch64-apple-macos|ffi-objc/1328-ffi-objc-call-02-void-return.sx" \
    "aarch64-apple-macos|aarch64-apple-macos|ffi-objc/1331-ffi-objc-call-05-struct-returns.sx" \
    "aarch64-apple-macos|aarch64-apple-macos|ffi-objc/1332-ffi-objc-call-06-sret-return.sx" \
    "aarch64-apple-macos|aarch64-apple-macos|ffi-objc/1333-ffi-objc-call-07-fp-hfa-return.sx" \
    "x86_64-apple-macos|x86_64-apple-macos|ffi-objc/1332-ffi-objc-call-06-sret-return.sx" \
    "x86_64-apple-macos|x86_64-apple-macos|ffi-objc/1351-ffi-objc-dsl-struct-byval.sx" \
    "wasm32-unknown-emscripten|wasm32-unknown-emscripten|ffi/wasm32-c-boundary-passes-multi-field-structs-indirectly.sx" \
    "wasm32-unknown-emscripten|wasm32-unknown-emscripten|ffi/wasm32-c-boundary-passes-multi-member-unions-indirectly.sx" \
    "wasm32-unknown-emscripten|wasm32-unknown-emscripten|ffi/1294-ffi-cvariadic-abi-wasm32.sx" \
    "wasm32-unknown-emscripten|wasm32-unknown-emscripten|std/random-fill-builds-for-emscripten.sx" \
    "aarch64-none|aarch64-unknown-none-elf|comptime/a-bare-metal-target-is-os-none-and-records-no-error-trace.sx" \
    "aarch64-sox|aarch64-unknown-none-elf|errors/a-failable-main-on-sox-returns-1-without-the-trace-runtime.sx" \
    "x86_64-none|x86_64-unknown-none-elf|platform/an-x86-64-none-kernel-calls-an-abi-win64-function-by-the-microsoft-x64-convention.sx" \
    "x86_64-uefi|x86_64-unknown-uefi|platform/a-uefi-application-takes-the-firmware-tables-by-the-microsoft-x64-convention.sx" \
    "aarch64-windows-msvc|aarch64-unknown-windows-msvc|ffi/1293-ffi-cvariadic-abi-windows-arm.sx" \
    "x86_64-windows-msvc|x86_64-unknown-windows-msvc|ffi/1292-ffi-cvariadic-abi-windows-x86.sx" \
    "aarch64-apple-macos|aarch64-apple-macos|ffi/1291-ffi-cvariadic-abi-apple-arm.sx" \
    "x86_64-linux|x86_64-unknown-linux-gnu|vectors/a-wide-vector-crosses-a-call-into-a-cpu-enable-function.sx" \
    "x86_64-linux|x86_64-unknown-linux-gnu|types/0906-types-open-set-formation.sx"; do
    IFS='|' read -r sx_tgt ll_tgt rel <<< "$spec"
    cid="$(printf '%s_%s' "$sx_tgt" "$rel" | tr '/.-' '___')"
    "$SX_BIN" ir-bin --target "$sx_tgt" "examples/$rel" -o "$work/${cid}.sir" >/dev/null
    "$work/sx-llvm" --target "$sx_tgt" "$work/${cid}.sir" -o "$work/${cid}.ll"
    if [ -n "$OPT" ]; then
        "$OPT" --passes=verify -disable-output "$work/${cid}.ll"
    fi
    "$CLANG" -Wno-override-module -target "$ll_tgt" -O0 -c "$work/${cid}.ll" -o /dev/null
    "$CLANG" -Wno-override-module -target "$ll_tgt" -O2 -c "$work/${cid}.ll" -o /dev/null
    matrix_ok=$((matrix_ok + 1))
done
echo "llvm_parity [cross-target sx-llvm matrix -O0/-O2]: ${matrix_ok}/${matrix_ok} IR codegen OK"

# sx-llvm emits the JNI slots and the Obj-C selector constructor that the Zig backend emits.
ffi_facts() {
    grep -oE '@SX_JNI_[A-Za-z0-9_]+|getelementptr inbounds ptr, ptr %[^,]+, i32 [0-9]+|ptr @__sx_objc_selector_init|^define internal void @__sx_objc_selector_init\(\)|call void @__sx_objc_selector_init\(\)|call ptr @sel_registerName' "$1" |
        sed -E 's/ptr %[^,]+,/ptr,/' | LC_ALL=C sort
}
ffi_ok=0
for rel in ffi-jni/1408-ffi-jni-call-09-static.sx ffi-objc/1328-ffi-objc-call-02-void-return.sx; do
    cid="ffi_$(printf '%s' "$rel" | tr '/.-' '___')"
    "$SX_BIN" ir-bin --target aarch64-apple-macos "examples/$rel" -o "$work/${cid}.sir" >/dev/null
    "$work/sx-llvm" --target aarch64-apple-macos "$work/${cid}.sir" -o "$work/${cid}.sx.ll"
    "$SX_BIN" ir --opt 0 --target aarch64-apple-macos "examples/$rel" > "$work/${cid}.zig.ll"
    want="$(ffi_facts "$work/${cid}.zig.ll")"
    got="$(ffi_facts "$work/${cid}.sx.ll")"
    if [ -z "$want" ] || [ "$got" != "$want" ]; then
        echo "FAIL ffi/$rel: sx-llvm FFI emission differs from the Zig backend" >&2
        diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") >&2 || true
        exit 1
    fi
    ffi_ok=$((ffi_ok + 1))
done
echo "llvm_parity [Obj-C/JNI emission vs Zig backend]: ${ffi_ok}/${ffi_ok} OK"

# Negative rejection tests.
reject_ok=0
check_reject() {
    local label="$1" needle="$2"
    shift 2
    local out="" rc=0
    set +e
    out="$("$work/sx-llvm" "$@" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || [[ "$out" != *"$needle"* ]]; then
        echo "FAIL reject/$label: rc=$rc out=$out (expected non-zero containing '$needle')" >&2
        exit 1
    fi
    reject_ok=$((reject_ok + 1))
}

: > "$work/neg_empty.sir"
check_reject "empty" "truncated SIR header" "$work/neg_empty.sir" -o "$work/neg.ll"

printf 'BAD\x01\x00\x00\x00\x08\x00\x00\x00' > "$work/neg_badmagic.sir"
check_reject "bad-magic" "bad SIR magic" "$work/neg_badmagic.sir" -o "$work/neg.ll"

printf 'SIR\x99\x00\x00\x00\x08\x00\x00\x00' > "$work/neg_badver.sir"
check_reject "bad-version" "unsupported SIR format version" "$work/neg_badver.sir" -o "$work/neg.ll"

sample_sir="$work/cases/basic_0010-basic-basic_sx/mod.sir"
head -c 20 "$sample_sir" > "$work/neg_trunc20.sir"
check_reject "truncated-20" "truncated SIR" "$work/neg_trunc20.sir" -o "$work/neg.ll"

head -c 500 "$sample_sir" > "$work/neg_trunc500.sir"
check_reject "truncated-500" "truncated SIR" "$work/neg_trunc500.sir" -o "$work/neg.ll"

cp "$sample_sir" "$work/neg_trailing.sir"
printf '\xff\xff\xff\xff' >> "$work/neg_trailing.sir"
check_reject "trailing-bytes" "trailing bytes after SIR module" "$work/neg_trailing.sir" -o "$work/neg.ll"

check_reject "bad-target" "unsupported target triple" --target sparc64-unknown-solaris "$sample_sir" -o "$work/neg.ll"
check_reject "missing-output" "usage:" "$sample_sir"

"$SX_BIN" build tests/fixtures/sir_poison_module.sx -o "$work/sir_poison_module" >/dev/null
"$work/sir_poison_module" "$work/neg_poison.sir"
check_reject "unsupported-op" "unsupported opcode: poison" "$work/neg_poison.sir" -o "$work/neg.ll"

"$SX_BIN" build tests/fixtures/sir_jni_missing_target.sx -o "$work/sir_jni_missing_target" >/dev/null
"$work/sir_jni_missing_target" "$work/neg_jni_target.sir"
check_reject "jni-missing-target" "jni_msg_send requires a target" "$work/neg_jni_target.sir" -o "$work/neg.ll"

"$SX_BIN" build tests/fixtures/sir_jni_class_static_no_cache.sx -o "$work/sir_jni_class_static_no_cache" >/dev/null
"$work/sir_jni_class_static_no_cache" "$work/neg_jni_class_static.sir"
check_reject "jni-class-static-no-cache" "jni_msg_send class_static requires a cache key" "$work/neg_jni_class_static.sir" -o "$work/neg.ll"

echo "llvm_parity [negative rejection]: ${reject_ok}/${reject_ok} checks OK"
