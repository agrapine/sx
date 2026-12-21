#!/bin/bash
# Lockstep parity gate for the self-hosted LLVM 22 textual IR backend
# (`compiler/backend/llvm/`).
#
# The locked set checks the standalone backend using SIR from the SX seed.
# Check exit and stdout against the snapshots as well as the seed executable.
# tests/selfhost_corpus_parity.py checks the full compiler against the snapshots.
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
    # Match the safety and trace settings of sx run before varying clang optimization.
    if ! err="$("$sx" build --opt 0 "$ex" -o "$dir/oracle" 2>&1)"; then
        printf 'FAIL %s :: oracle build failed: %s\n' "$rel" "$(printf '%s' "$err" | head -n 3 | tr '\n' ' ')" > "$status_file"
        return 0
    fi

    local oec=0
    set +e
    "$dir/oracle" > "$dir/oracle.stdout" 2> "$dir/oracle.stderr"
    oec=$?
    set -e

    local name="${ex##*/}" expected
    expected="${ex%/*}/expected/${name%.sx}"
    if [ ! -f "$expected.exit" ] || [ ! -f "$expected.stdout" ]; then
        printf 'FAIL %s :: missing exit or stdout snapshot\n' "$rel" > "$status_file"
        return 0
    fi
    # sx run includes compile-time output before this marker. The linked binary prints only the rest.
    local want_out
    want_out="$(<"$expected.stdout")"
    want_out="${want_out#*--- build done ---$'\n'}"
    if [ "$oec" != "$(<"$expected.exit")" ] || [ "$(<"$dir/oracle.stdout")" != "$want_out" ]; then
        printf 'FAIL %s :: SX seed exit or stdout differs from snapshots\n' "$rel" > "$status_file"
        return 0
    fi

    if ! err="$("$sx" ir-bin --opt 0 "$ex" -o "$dir/mod.sir" 2>&1)"; then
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

SX_BIN="${SX_BIN:-$ROOT/bin/sx}"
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

echo "llvm_parity [host=$HOST_OS -O0/-O2 + determinism, backend only: SIR from the SX seed]: ${passed}/${locked_count} exact pass"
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

SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll examples/errors/1004-errors-try.sx -o "$work/tag.ll"
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll examples/errors/1026-errors-failable-main.sx -o "$work/value_tag.ll"
for fn in inner outer; do
    if ! grep -Eq "^define internal i32 @sx\.[0-9]+\.$fn\(" "$work/tag.ll"; then
        echo "FAIL error-only return in $fn must use the scalar tag" >&2
        exit 1
    fi
done
if ! grep -Eq '^define internal \{ i32, i32 \} @sx\.[0-9]+\.inner\(' "$work/value_tag.ll"; then
    echo "FAIL failable return lost its success value" >&2
    exit 1
fi

cat > "$work/writer.sx" <<'SX'
@import "modules/std.sx";
copy :: (dst: []u8, s: string) { @memcpy(dst.ptr, s.ptr, s.len); }
pair :: (a: []u8, b: []u8, s: string, both: bool) @export() {
    if both { copy(a, s); }
    @memcpy(b.ptr, s.ptr, s.len);
}

Row :: struct { name: string; tags: []string; }
main :: () {
    args := cli.osArgs();
    s := json.stringify(Row{ name = args[0], tags = args }) catch return;
    print("{}\n", s);
}
SX
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" ir --target x86_64-linux-gnu --cpu x86-64-v3 --opt 3 \
    "$work/writer.sx" > "$work/writer.ll"
if ! grep -Eq 'store i8 34,' "$work/writer.ll" || grep -Eq 'call .*\.put\(.*@\.str\..*i64 1 \}' "$work/writer.ll"; then
    echo "FAIL optimized JSON writer did not store literal quotes directly" >&2
    exit 1
fi
if grep -Eq 'call .*\.copy\(' "$work/writer.ll"; then
    echo "FAIL a conditional straight-line copy did not inline" >&2
    exit 1
fi

for spec in "ios-sim|true" "ios|false"; do
    IFS='|' read -r target simulator <<< "$spec"
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" ir --target "$target" --opt 2 \
        examples/comptime/the-whole-host-identifies-the-ios-simulator.sx > "$work/whole_host.ll"
    if ! grep -q "store i1 $simulator," "$work/whole_host.ll"; then
        echo "FAIL whole @host.isSimulator for $target" >&2
        exit 1
    fi
done

SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" ir --target aarch64-linux-gnu --opt 0 \
    tests/fixtures/aapcs64/variadic.sx > "$work/aapcs64.ll"
python3 - "$work/aapcs64.ll" <<'PY'
import re, sys
from pathlib import Path

ir = Path(sys.argv[1]).read_text()
if re.search(r"\bva_arg\s+ptr\b", ir):
    sys.exit("FAIL AAPCS64: va_arg reads only the stack")
cursor = re.search(r"call void @llvm\.va_start\.p0\(ptr (%[\w.]+)\)", ir)
if not cursor:
    sys.exit("FAIL AAPCS64: missing va_start")
for offset in (24, 28):
    if not re.search(rf"getelementptr inbounds i8, ptr {re.escape(cursor[1])}, i64 {offset}\b", ir):
        sys.exit(f"FAIL AAPCS64: missing register offset at byte {offset} of va_list")
PY

# sx-boot emit-ll FFI lowering checks (JNI, extern/defined Obj-C, Android Activity, negative diagnostics).
boot_ffi_ok=0
for spec in \
    "|examples/ffi-jni/1408-ffi-jni-call-09-static.sx" \
    "|examples/ffi-objc/1328-ffi-objc-call-02-void-return.sx" \
    "aarch64-apple-macos|examples/ffi-objc/1319-ffi-objc-property-sx-defined.sx" \
    "aarch64-apple-macos|examples/ffi-objc/1325-ffi-objc-arc-02-strong-property.sx" \
    "aarch64-apple-macos|examples/ffi-objc/1326-ffi-objc-arc-03-weak-property.sx" \
    "aarch64-apple-macos|examples/ffi-objc/1340-ffi-objc-defined-class-02-struct-encoding.sx" \
    "aarch64-apple-macos|examples/ffi-objc/2283-ffi-objc-exported-base-imps.sx" \
    "aarch64-apple-macos|examples/ffi-objc/a-subclass-calls-the-class-methods-its-ancestors-declare.sx" \
    "aarch64-apple-macos|examples/ffi-objc/defined-class-links-the-objc-runtime.sx" \
    "aarch64-apple-macos|examples/ffi-objc/null-and-an-enum-literal-take-the-type-of-a-field-of-a-defined-class.sx" \
    "aarch64-apple-macos|examples/ffi-objc/objc-property-copy-object.sx" \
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
deep_depth=19
deep_last=$((deep_depth - 1))
{
    cat << 'EOF'
@import "modules/std.sx";
@import "modules/ffi/objc.sx";

SxDeepC0 :: @ObjcClass("SxDeepC0", extends = NSObject) {
    f0: i64;
    alloc :: () -> *SxDeepC0;
    setRoot :: (self: *Self, v: i64) { self.f0 = v; }
    getRoot :: (self: *Self) -> i64 { return self.f0; }
}
EOF
    for ((i = 1; i < deep_last; i++)); do
        printf 'SxDeepC%d :: @ObjcClass("SxDeepC%d", extends = SxDeepC%d) { f%d: i64; }\n' "$i" "$i" "$((i - 1))" "$i"
    done
    cat << EOF
SxDeepC${deep_last} :: @ObjcClass("SxDeepC${deep_last}", extends = SxDeepC$((deep_last - 1))) {
    f${deep_last}: i64;
    alloc :: () -> *SxDeepC${deep_last};
    readRootDirect :: (self: *Self) -> i64 { return self.f0; }
    setLeaf :: (self: *Self, v: i64) { self.f${deep_last} = v; }
    getLeaf :: (self: *Self) -> i64 { return self.f${deep_last}; }
}
main :: () -> i32 {
    c := SxDeepC${deep_last}.alloc();
EOF
    cat << 'EOF'
    c.setRoot(42);
    c.setLeaf(99);
    print("root={} direct={} leaf={}\n", c.getRoot(), c.readRootDirect(), c.getLeaf());
    c.release();
    0
}
EOF
} > "$work/boot_ffi_objc_deep_chain.sx"
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target aarch64-apple-macos "$work/boot_ffi_objc_deep_chain.sx" -o "$work/boot_ffi_objc_deep_chain.ll"
if [ -n "$OPT" ]; then
    "$OPT" --passes=verify -disable-output "$work/boot_ffi_objc_deep_chain.ll"
fi
if ! awk "/^define .*SxDeepC${deep_last}\\.readRootDirect\\(/,/^}/" "$work/boot_ffi_objc_deep_chain.ll" | grep "getelementptr inbounds .*, i32 0, i32 1\$" >/dev/null || \
   ! awk "/^define .*SxDeepC${deep_last}\\.getLeaf\\(/,/^}/" "$work/boot_ffi_objc_deep_chain.ll" | grep "getelementptr inbounds .*, i32 0, i32 ${deep_depth}\$" >/dev/null; then
    echo "FAIL sx-boot emit-ll FFI deep-chain: state layout missing root or leaf field at depth ${deep_depth}" >&2
    exit 1
fi
boot_ffi_ok=$((boot_ffi_ok + 1))

deep_enc="{S0=q}"
{
    cat << 'EOF'
@import "modules/std.sx";
@import "modules/ffi/objc.sx";

S0 :: struct { v: i64; }
EOF
    for ((i = 1; i <= deep_last; i++)); do
        printf 'S%d :: struct { s: S%d; }\n' "$i" "$((i - 1))"
        deep_enc="{S${i}=${deep_enc}}"
    done
    cat << EOF
SxDeepEnc :: @ObjcClass("SxDeepEnc", extends = NSObject) {
    alloc :: () -> *SxDeepEnc;
    echo :: (self: *Self, x: S${deep_last}) -> S${deep_last} { return x; }
}
main :: () -> i32 {
    d := SxDeepEnc.alloc();
    _ = d;
    0
}
EOF
} > "$work/boot_ffi_objc_deep_struct.sx"
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target aarch64-apple-macos "$work/boot_ffi_objc_deep_struct.sx" -o "$work/boot_ffi_objc_deep_struct.ll"
if [ -n "$OPT" ]; then
    "$OPT" --passes=verify -disable-output "$work/boot_ffi_objc_deep_struct.ll"
fi
if ! grep -Fq "${deep_enc}@:${deep_enc}" "$work/boot_ffi_objc_deep_struct.ll"; then
    echo "FAIL sx-boot emit-ll FFI deep-struct: missing nested encoding ${deep_enc}@:${deep_enc}" >&2
    exit 1
fi
boot_ffi_ok=$((boot_ffi_ok + 1))
cat > "$work/boot_ffi_neg_objc_weak.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/ffi/objc.sx";
BadWeakProp :: @ObjcClass("BadWeakProp") {
    x: @ObjcProperty(i32, ownership = weak);
}
main :: () -> i32 { 0 }
EOF
cat > "$work/boot_ffi_neg_objc_enc.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/ffi/objc.sx";
BadEncMethod :: @ObjcClass("BadEncMethod") {
    take :: (self: *Self, s: string) -> i32 { return 0; }
}
main :: () -> i32 { 0 }
EOF
for neg_spec in \
    "examples/ffi-jni/1410-ffi-jni-call-11-unsupported-return-diag.sx|has no Call<T>Method" \
    "examples/ffi-objc/2289-ffi-objc-cyclic-extends-refused.sx|cyclic \`extends =\` chain" \
    "$work/boot_ffi_neg_objc_weak.sx|@ObjcProperty ownership 'weak' on field 'x' requires an Obj-C object pointer type, got 'i32'" \
    "$work/boot_ffi_neg_objc_enc.sx|cannot derive Obj-C type encoding"; do
    IFS='|' read -r neg_src neg_needle <<< "$neg_spec"
    set +e
    neg_out="$(SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll "$neg_src" -o "$work/boot_ffi_neg.ll" 2>&1)"
    neg_rc=$?
    set -e
    if [ "$neg_rc" -eq 0 ] || [[ "$neg_out" != *"$neg_needle"* ]]; then
        echo "FAIL sx-boot emit-ll FFI negative ($neg_src): rc=$neg_rc out=$neg_out (expected '$neg_needle')" >&2
        exit 1
    fi
    boot_ffi_ok=$((boot_ffi_ok + 1))
done
check_diagnostic() {
    local src="$1" mode="${2:-all}" seed_rc=0 boot_rc=0
    local expected="$work/seed.err" actual="$work/boot.err"
    if [ "$mode" = "ir" ]; then
        "$SX_BIN" ir ${3:+--target "$3"} "$src" >/dev/null 2> "$expected" || seed_rc=$?
        SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" ir ${3:+--target "$3"} "$src" >/dev/null 2> "$actual" || boot_rc=$?
    elif [ "$mode" = "host" ]; then
        "$SX_BIN" ir --opt 0 "$src" > /dev/null 2> "$expected" || seed_rc=$?
        SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll "$src" -o "$work/diag.ll" 2> "$actual" || boot_rc=$?
    else
        "$SX_BIN" ir-bin --target aarch64-apple-macos "$src" -o "$work/diag.sir" 2> "$expected" || seed_rc=$?
        SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target aarch64-apple-macos "$src" -o "$work/diag.ll" 2> "$actual" || boot_rc=$?
    fi
    if [ "$mode" = "first" ]; then
        awk '/^$/{exit} {print}' "$expected" > "$work/first.err"
        expected="$work/first.err"
    fi
    if [ "$seed_rc" -ne 1 ] || [ "$boot_rc" -ne 1 ] || [ ! -s "$expected" ] || ! cmp -s "$expected" "$actual"; then
        echo "FAIL diagnostics [$src]: seed=$seed_rc boot=$boot_rc" >&2
        diff -u "$expected" "$actual" >&2 || true
        exit 1
    fi
}

for diag_src in \
    examples/diagnostics/a-struct-literal-at-compile-time-needs-a-default-for-an-omitted-field.sx \
    examples/diagnostics/a-struct-literal-needs-a-default-for-an-omitted-field.sx \
    examples/diagnostics/a-named-run-float-constant-does-not-narrow-to-f32-implicitly.sx \
    examples/diagnostics/host-has-no-endian-field.sx \
    examples/diagnostics/host-has-no-is-debug-field.sx \
    examples/diagnostics/reading-host-whole-needs-the-type-that-target-sx-declares.sx \
    examples/ffi-objc/objc-property-arc-ownership-refuses-non-object-types.sx \
    examples/diagnostics/a-left-enum-literal-of-a-bit-operator-has-no-destination-type.sx \
    examples/diagnostics/1230-diagnostics-slice-of-array-literal.sx \
    examples/diagnostics/inferred-return-refuses-an-untyped-value.sx \
    examples/diagnostics/inferred-return-of-an-expression-body-refuses-an-untyped-value.sx \
    examples/diagnostics/inferred-return-of-an-inlined-comptime-body-refuses-an-untyped-value.sx \
    examples/diagnostics/inferred-return-of-a-pack-instance-refuses-an-untyped-value.sx \
    examples/diagnostics/a-void-method-result-binds-no-name-in-an-instance-that-binds-void.sx \
    examples/diagnostics/try-of-a-missing-namespace-member-reports-the-member.sx \
    examples/diagnostics/an-optional-chain-reads-no-field-of-a-slice-payload.sx \
    examples/diagnostics/force-unwrap-of-an-index-into-an-optional-variable-is-refused.sx \
    examples/diagnostics/a-member-the-comptime-scope-does-not-declare-is-an-error.sx \
    examples/diagnostics/a-convert-call-evaluated-at-compile-time-takes-at-most-three-arguments.sx \
    examples/diagnostics/a-compile-time-argument-that-names-a-run-time-local-does-not-read-the-module-constant-of-that-name.sx \
    examples/diagnostics/a-local-constant-that-reads-a-run-time-local-has-no-value-at-compile-time.sx \
    examples/diagnostics/a-write-through-a-string-member-of-a-module-constant-is-rejected.sx; do
    check_diagnostic "$diag_src"
    boot_ffi_ok=$((boot_ffi_ok + 1))
done
if [ "$HOST_OS" = "Darwin" ]; then
    for rel in \
        "examples/ffi-objc/1325-ffi-objc-arc-02-strong-property.sx" \
        "examples/ffi-objc/1326-ffi-objc-arc-03-weak-property.sx" \
        "examples/ffi-objc/2283-ffi-objc-exported-base-imps.sx" \
        "examples/ffi-objc/defined-class-links-the-objc-runtime.sx" \
        "examples/ffi-objc/objc-property-copy-object.sx"; do
        rid="$(printf '%s' "$rel" | tr '/.-' '___')"
        SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build "$rel" -o "$work/boot_run_${rid}" >/dev/null
        "$SX_BIN" build "$rel" -o "$work/seed_run_${rid}" >/dev/null
        "$work/boot_run_${rid}" > "$work/boot_run_${rid}.out"
        "$work/seed_run_${rid}" > "$work/seed_run_${rid}.out"
        if ! cmp -s "$work/seed_run_${rid}.out" "$work/boot_run_${rid}.out"; then
            echo "FAIL sx-boot Darwin Obj-C run ($rel): stdout mismatch vs SX seed" >&2
            diff -u "$work/seed_run_${rid}.out" "$work/boot_run_${rid}.out" >&2 || true
            exit 1
        fi
        boot_ffi_ok=$((boot_ffi_ok + 1))
    done
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build "$work/boot_ffi_objc_deep_chain.sx" -o "$work/boot_run_deep_chain" >/dev/null
    deep_out="$("$work/boot_run_deep_chain")"
    if [ "$deep_out" != "root=42 direct=42 leaf=99" ]; then
        echo "FAIL sx-boot Darwin Obj-C run (deep-chain): got '$deep_out'" >&2
        exit 1
    fi
    boot_ffi_ok=$((boot_ffi_ok + 1))
fi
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

# sx-llvm emits the JNI slots and the Obj-C selector constructor that the SX seed backend emits.
ffi_facts() {
    grep -oE '@SX_JNI_[A-Za-z0-9_]+|getelementptr inbounds ptr, ptr %[^,]+, i32 [0-9]+|ptr @__sx_objc_selector_init|^define internal void @__sx_objc_selector_init\(\)|call void @__sx_objc_selector_init\(\)|call ptr @sel_registerName' "$1" |
        sed -E 's/ptr %[^,]+,/ptr,/' | LC_ALL=C sort
}
ffi_ok=0
for rel in ffi-jni/1408-ffi-jni-call-09-static.sx ffi-objc/1328-ffi-objc-call-02-void-return.sx; do
    cid="ffi_$(printf '%s' "$rel" | tr '/.-' '___')"
    "$SX_BIN" ir-bin --target aarch64-apple-macos "examples/$rel" -o "$work/${cid}.sir" >/dev/null
    "$work/sx-llvm" --target aarch64-apple-macos "$work/${cid}.sir" -o "$work/${cid}.sx.ll"
    "$SX_BIN" ir --opt 0 --target aarch64-apple-macos "examples/$rel" > "$work/${cid}.seed.ll"
    want="$(ffi_facts "$work/${cid}.seed.ll")"
    got="$(ffi_facts "$work/${cid}.sx.ll")"
    if [ -z "$want" ] || [ "$got" != "$want" ]; then
        echo "FAIL ffi/$rel: sx-llvm FFI emission differs from the SX seed backend" >&2
        diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") >&2 || true
        exit 1
    fi
    ffi_ok=$((ffi_ok + 1))
done
echo "llvm_parity [Obj-C/JNI emission vs SX seed backend]: ${ffi_ok}/${ffi_ok} OK"

# Freestanding failable main returns 1 without the trace runtime.
cat > "$work/freestanding_fail_main.sx" << 'EOF'
Fault :: error { bad; }

check :: (n: i64) -> !Fault {
    if n > 3 { raise .bad; }
}

main :: () -> ! {
    try check(5);
}
EOF
freestanding_ok=0
for spec in \
    "aarch64-sox|aarch64-unknown-none-elf|examples/errors/a-failable-main-on-sox-returns-1-without-the-trace-runtime.sx" \
    "x86_64-none|x86_64-unknown-none-elf|$work/freestanding_fail_main.sx" \
    "aarch64-none|aarch64-unknown-none-elf|$work/freestanding_fail_main.sx" \
    "x86_64-uefi|x86_64-unknown-uefi|$work/freestanding_fail_main.sx"; do
    IFS='|' read -r sx_tgt ll_tgt src_path <<< "$spec"
    cid="fs_$(printf '%s' "$sx_tgt" | tr '/.-' '___')"
    "$SX_BIN" ir-bin --target "$sx_tgt" "$src_path" -o "$work/${cid}.sir" >/dev/null
    "$work/sx-llvm" --target "$sx_tgt" "$work/${cid}.sir" -o "$work/${cid}.ll"
    if grep -q "sx_trace_" "$work/${cid}.ll"; then
        echo "FAIL freestanding-main/$sx_tgt: emitted sx_trace reference on freestanding target" >&2
        exit 1
    fi
    if ! grep -q "ret i32 1" "$work/${cid}.ll"; then
        echo "FAIL freestanding-main/$sx_tgt: missing 'ret i32 1' on error path" >&2
        exit 1
    fi
    if [ -n "$OPT" ]; then
        "$OPT" --passes=verify -disable-output "$work/${cid}.ll"
    fi
    "$CLANG" -Wno-override-module -target "$ll_tgt" -O0 -c "$work/${cid}.ll" -o /dev/null
    "$CLANG" -Wno-override-module -target "$ll_tgt" -O2 -c "$work/${cid}.ll" -o /dev/null
    freestanding_ok=$((freestanding_ok + 1))
done
"$SX_BIN" ir-bin --target x86_64-linux "$work/freestanding_fail_main.sx" -o "$work/fs_hosted.sir" >/dev/null
"$work/sx-llvm" --target x86_64-linux "$work/fs_hosted.sir" -o "$work/fs_hosted.ll"
if ! grep -q "call void @sx_trace_report_unhandled" "$work/fs_hosted.ll"; then
    echo "FAIL freestanding-main/hosted: hosted target missing @sx_trace_report_unhandled" >&2
    exit 1
fi
freestanding_ok=$((freestanding_ok + 1))
echo "llvm_parity [freestanding failable main]: ${freestanding_ok}/${freestanding_ok} OK"

# Target function attributes on every defined function.
check_define_attrs() {
    local label="$1" ll_file="$2" want_csv="$3" forbid_csv="$4"
    local defs
    defs="$(grep '^define ' "$ll_file" || true)"
    if [ -z "$defs" ]; then
        echo "FAIL attrs/$label: no defined functions in $ll_file" >&2
        exit 1
    fi
    local line
    while IFS= read -r line; do
        if [ -n "$want_csv" ]; then
            IFS=',' read -ra wants <<< "$want_csv"
            for attr in "${wants[@]}"; do
                if [[ "$line" != *"$attr"* ]]; then
                    echo "FAIL attrs/$label: missing '$attr' on: $line" >&2
                    exit 1
                fi
            done
        fi
        if [ -n "$forbid_csv" ]; then
            IFS=',' read -ra forbids <<< "$forbid_csv"
            for attr in "${forbids[@]}"; do
                if [[ "$line" == *"$attr"* ]]; then
                    echo "FAIL attrs/$label: unexpected '$attr' on: $line" >&2
                    exit 1
                fi
            done
        fi
    done <<< "$defs"
}

attrs_ok=0
"$work/sx-llvm" --target x86_64-none \
    "$work/x86_64_none_platform_an_x86_64_none_kernel_calls_an_abi_win64_function_by_the_microsoft_x64_convention_sx.sir" \
    -o "$work/attrs_x86_none.ll"
check_define_attrs "x86_64-none" "$work/attrs_x86_none.ll" "noredzone" '"no-stack-arg-probe","no-builtins"'
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/attrs_x86_none.ll"
attrs_ok=$((attrs_ok + 1))

"$work/sx-llvm" --target x86_64-none --no-builtins \
    "$work/x86_64_none_platform_an_x86_64_none_kernel_calls_an_abi_win64_function_by_the_microsoft_x64_convention_sx.sir" \
    -o "$work/attrs_x86_none_nb.ll"
check_define_attrs "x86_64-none+no-builtins" "$work/attrs_x86_none_nb.ll" 'noredzone,"no-builtins"' '"no-stack-arg-probe"'
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/attrs_x86_none_nb.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-none-elf -O0 -c "$work/attrs_x86_none_nb.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-none-elf -O2 -c "$work/attrs_x86_none_nb.ll" -o /dev/null
attrs_ok=$((attrs_ok + 1))

"$work/sx-llvm" --target x86_64-uefi \
    "$work/x86_64_uefi_platform_a_uefi_application_takes_the_firmware_tables_by_the_microsoft_x64_convention_sx.sir" \
    -o "$work/attrs_uefi.ll"
check_define_attrs "x86_64-uefi" "$work/attrs_uefi.ll" '"no-stack-arg-probe"' 'noredzone,"no-builtins"'
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/attrs_uefi.ll"
attrs_ok=$((attrs_ok + 1))

"$work/sx-llvm" --target x86_64-uefi --no-builtins \
    "$work/x86_64_uefi_platform_a_uefi_application_takes_the_firmware_tables_by_the_microsoft_x64_convention_sx.sir" \
    -o "$work/attrs_uefi_nb.ll"
check_define_attrs "x86_64-uefi+no-builtins" "$work/attrs_uefi_nb.ll" '"no-stack-arg-probe","no-builtins"' 'noredzone'
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/attrs_uefi_nb.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-uefi -O0 -c "$work/attrs_uefi_nb.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-uefi -O2 -c "$work/attrs_uefi_nb.ll" -o /dev/null
attrs_ok=$((attrs_ok + 1))

"$work/sx-llvm" --target aarch64-none \
    "$work/aarch64_none_comptime_a_bare_metal_target_is_os_none_and_records_no_error_trace_sx.sir" \
    -o "$work/attrs_a64_none.ll"
check_define_attrs "aarch64-none" "$work/attrs_a64_none.ll" "" 'noredzone,"no-stack-arg-probe","no-builtins"'
attrs_ok=$((attrs_ok + 1))

"$work/sx-llvm" --target x86_64-sox \
    "$work/x86_64_none_platform_an_x86_64_none_kernel_calls_an_abi_win64_function_by_the_microsoft_x64_convention_sx.sir" \
    -o "$work/attrs_x86_sox.ll"
check_define_attrs "x86_64-sox" "$work/attrs_x86_sox.ll" "" 'noredzone,"no-stack-arg-probe","no-builtins"'
attrs_ok=$((attrs_ok + 1))

"$work/sx-llvm" --target x86_64-linux --no-builtins \
    "$work/x86_64_linux_vectors_a_wide_vector_crosses_a_call_into_a_cpu_enable_function_sx.sir" \
    -o "$work/attrs_cpu_probe_nb.ll"
if ! grep -q '^define internal i64 @__sx_cpu_probe()' "$work/attrs_cpu_probe_nb.ll"; then
    echo "FAIL attrs/cpu-probe: missing @__sx_cpu_probe definition" >&2
    exit 1
fi
check_define_attrs "cpu-probe+no-builtins" "$work/attrs_cpu_probe_nb.ll" '"no-builtins"' 'noredzone,"no-stack-arg-probe"'
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/attrs_cpu_probe_nb.ll"
attrs_ok=$((attrs_ok + 1))

"$work/sx-llvm" --target aarch64-apple-macos --no-builtins \
    "$work/ffi_ffi_objc_1328_ffi_objc_call_02_void_return_sx.sir" \
    -o "$work/attrs_objc_nb.ll"
if ! grep -q '^define internal void @__sx_objc_selector_init()' "$work/attrs_objc_nb.ll"; then
    echo "FAIL attrs/objc-ctor: missing @__sx_objc_selector_init definition" >&2
    exit 1
fi
check_define_attrs "objc-ctor+no-builtins" "$work/attrs_objc_nb.ll" '"no-builtins"' 'noredzone,"no-stack-arg-probe"'
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/attrs_objc_nb.ll"
attrs_ok=$((attrs_ok + 1))
echo "llvm_parity [target function attributes]: ${attrs_ok}/${attrs_ok} OK"

# Constant immediate coercion in LLVM intrinsic wrappers.
cat > "$work/sir_imm_coerce.sx" << 'EOF'
@import "modules/std.sx";
@import "compiler/cpu_features.sx";
@import "compiler/ir/sir.sx";
@import "compiler/ir/types.sx";
@import "compiler/ir/module.sx";
@import "compiler/ir/serialize.sx";

main :: () {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    m := ir_mod.IrModule.init(8);
    b := ir_mod.Builder.init(*m);

    vecI64 := m.types.vectorOf(ir_types.TYPE_I64, 2);
    aesIntr := sir.FuncRec{
        name = m.types.internString("aeskeygenassist"),
        ret = vecI64,
        isExtern = true,
        linkage = .internal,
        llvmIntrinsic = m.types.internString("llvm.x86.aesni.aeskeygenassist"),
        llvmImmMask = 2,
    };
    aesIntr.params.append(.{ name = m.types.internString("a"), ty = vecI64 });
    aesIntr.params.append(.{ name = m.types.internString("rcon"), ty = ir_types.TYPE_I8 });
    if idx := cpu_features.lookupLlvmIndex(.x86, "aes") {
        aesIntr.cpuFeatures.append(idx as u16);
    }
    aesFid := m.addFunc(aesIntr);

    vecF32 := m.types.vectorOf(ir_types.TYPE_F32, 4);
    roundIntr := sir.FuncRec{
        name = m.types.internString("roundss"),
        ret = vecF32,
        isExtern = true,
        linkage = .internal,
        llvmIntrinsic = m.types.internString("llvm.x86.sse41.round.ss"),
        llvmImmMask = 4,
    };
    roundIntr.params.append(.{ name = m.types.internString("a"), ty = vecF32 });
    roundIntr.params.append(.{ name = m.types.internString("b"), ty = vecF32 });
    roundIntr.params.append(.{ name = m.types.internString("mode"), ty = ir_types.TYPE_I32 });
    if idx := cpu_features.lookupLlvmIndex(.x86, "sse4.1") {
        roundIntr.cpuFeatures.append(idx as u16);
    }
    roundFid := m.addFunc(roundIntr);

    noBlockParams : [0]u32 = .[];

    p1 : [1]sir.ParamRec = .[ .{ name = m.types.internString("v"), ty = vecI64 } ];
    f1 := m.declareFunc("keygen", p1[0..1], vecI64, false, .default_cc, .external);
    _ = b.enterFunction(f1);
    b.switchToBlock(b.appendBlock("entry", noBlockParams[0..0]));
    imm64 := b.constInt(ir_types.TYPE_I64, 3);
    a1 : [2]u32 = .[ 0, imm64 ];
    b.ret(b.callLlvmIntrinsic(vecI64, aesFid, a1[0..2]));

    p2 : [2]sir.ParamRec = .[
        .{ name = m.types.internString("a"), ty = vecF32 },
        .{ name = m.types.internString("b"), ty = vecF32 },
    ];
    f2 := m.declareFunc("round1", p2[0..2], vecF32, false, .default_cc, .external);
    _ = b.enterFunction(f2);
    b.switchToBlock(b.appendBlock("entry", noBlockParams[0..0]));
    imm8 := b.constInt(ir_types.TYPE_I8, 2);
    a2 : [3]u32 = .[ 0, 1, imm8 ];
    b.ret(b.callLlvmIntrinsic(vecF32, roundFid, a2[0..3]));

    bytes := ir_ser.encodeModule(*m);
    fs.writeFile(args[1], bytes.items) catch process.exit(1);
}
EOF
"$SX_BIN" build "$work/sir_imm_coerce.sx" -o "$work/sir_imm_coerce" >/dev/null
"$work/sir_imm_coerce" "$work/imm_coerce.sir"
"$work/sx-llvm" --target x86_64-none --no-builtins "$work/imm_coerce.sir" -o "$work/imm_coerce.ll"
imm_ok=0
if ! grep -q '@__sx_intrinsic\.llvm\.x86\.aesni\.aeskeygenassist\.1_3' "$work/imm_coerce.ll" || \
   ! grep -q 'call <2 x i64> @llvm\.x86\.aesni\.aeskeygenassist(<2 x i64> %p0, i8 3)' "$work/imm_coerce.ll"; then
    echo "FAIL imm-coerce: missing folded i64->i8 immediate call" >&2
    exit 1
fi
imm_ok=$((imm_ok + 1))
if ! grep -q '@__sx_intrinsic\.llvm\.x86\.sse41\.round\.ss\.2_2' "$work/imm_coerce.ll" || \
   ! grep -q 'call <4 x float> @llvm\.x86\.sse41\.round\.ss(<4 x float> %p0, <4 x float> %p1, i32 2)' "$work/imm_coerce.ll"; then
    echo "FAIL imm-coerce: missing folded i8->i32 immediate call" >&2
    exit 1
fi
imm_ok=$((imm_ok + 1))
check_define_attrs "imm-wrapper+x86_64-none+no-builtins" "$work/imm_coerce.ll" 'noredzone,"no-builtins"' '"no-stack-arg-probe"'
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/imm_coerce.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-none-elf -O0 -c "$work/imm_coerce.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-none-elf -O2 -c "$work/imm_coerce.ll" -o /dev/null
echo "llvm_parity [LLVM intrinsic ImmArg constant folding]: ${imm_ok}/${imm_ok} OK"

# Single memory-resident block-param edge staging on self-aliasing.
cat > "$work/sir_resident_self_alias.sx" << 'EOF'
@import "modules/std.sx";
@import "compiler/ir/sir.sx";
@import "compiler/ir/types.sx";
@import "compiler/ir/module.sx";
@import "compiler/ir/serialize.sx";

main :: () {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    m := ir_mod.IrModule.init(8);
    b := ir_mod.Builder.init(*m);

    bigTy := m.types.arrayOf(ir_types.TYPE_I64, 10, null);
    optBigTy := m.types.optionalOf(bigTy);

    fnParams : [3]sir.ParamRec = .[
        .{ name = m.types.internString("opt"), ty = optBigTy },
        .{ name = m.types.internString("cond"), ty = ir_types.TYPE_BOOL },
        .{ name = m.types.internString("init"), ty = bigTy },
    ];
    fid := m.declareFunc("loop_step", fnParams[0..3], bigTy, false, .default_cc, .external);
    _ = b.enterFunction(fid);

    noParams : [0]u32 = .[];
    entryBlk := b.appendBlock("entry", noParams[0..0]);
    hdrParams : [1]u32 = .[ bigTy ];
    hdrBlk := b.appendBlock("hdr", hdrParams[0..1]);
    exitBlk := b.appendBlock("exit", noParams[0..0]);

    b.switchToBlock(entryBlk);
    initArg : [1]u32 = .[ 2 ];
    b.br(hdrBlk, initArg[0..1]);

    b.switchToBlock(hdrBlk);
    cur := b.blockParam(bigTy, hdrBlk, 0);
    next := b.emitInst(sir.InstRec{ op = .optional_coalesce, ty = bigTy, a = 0, b = cur });
    nextArg : [1]u32 = .[ next ];
    b.condBr(1, hdrBlk, nextArg[0..1], exitBlk, noParams[0..0]);

    b.switchToBlock(exitBlk);
    b.ret(cur);

    outerTy := m.types.arrayOf(bigTy, 2, null);
    gepParams : [4]sir.ParamRec = .[
        .{ name = m.types.internString("nextOuter"), ty = outerTy },
        .{ name = m.types.internString("cond"), ty = ir_types.TYPE_BOOL },
        .{ name = m.types.internString("initOuter"), ty = outerTy },
        .{ name = m.types.internString("initInner"), ty = bigTy },
    ];
    gid := m.declareFunc("gep_step", gepParams[0..4], bigTy, false, .default_cc, .external);
    _ = b.enterFunction(gid);
    gEntry := b.appendBlock("entry", noParams[0..0]);
    gHdrParams : [2]u32 = .[ outerTy, bigTy ];
    gHdr := b.appendBlock("hdr", gHdrParams[0..2]);
    gExit := b.appendBlock("exit", noParams[0..0]);

    b.switchToBlock(gEntry);
    gInitArgs : [2]u32 = .[ 2, 3 ];
    b.br(gHdr, gInitArgs[0..2]);

    b.switchToBlock(gHdr);
    curOuter := b.blockParam(outerTy, gHdr, 0);
    curInner := b.blockParam(bigTy, gHdr, 1);
    oneRef := b.constInt(ir_types.TYPE_I64, 1);
    subInner := b.indexGet(bigTy, curOuter, oneRef);
    gBackArgs : [2]u32 = .[ 0, subInner ];
    b.condBr(1, gHdr, gBackArgs[0..2], gExit, noParams[0..0]);

    b.switchToBlock(gExit);
    b.ret(curInner);

    bytes := ir_ser.encodeModule(*m);
    fs.writeFile(args[1], bytes.items) catch process.exit(1);
}
EOF
"$SX_BIN" build "$work/sir_resident_self_alias.sx" -o "$work/sir_resident_self_alias" >/dev/null
"$work/sir_resident_self_alias" "$work/resident_self_alias.sir"
"$work/sx-llvm" "$work/resident_self_alias.sir" -o "$work/resident_self_alias.ll"
alias_ok=0
awk '/^define .* @loop_step\(/,/^\}/' "$work/resident_self_alias.ll" > "$work/loop_step.ll"
edge0_copies="$(awk '/^edge\.0:/,/^edge\.1:|^\}/' "$work/loop_step.ll" | grep -c '@llvm\.memcpy')"
edge1_copies="$(awk '/^edge\.1:/,/^\}/' "$work/loop_step.ll" | grep -c '@llvm\.memcpy')"
if [ "$edge0_copies" -ne 1 ] || [ "$edge1_copies" -ne 2 ]; then
    echo "FAIL resident-self-alias/loop_step: expected edge.0=1 copy and edge.1=2 staged copies, got edge.0=$edge0_copies edge.1=$edge1_copies" >&2
    cat "$work/loop_step.ll" >&2
    exit 1
fi
alias_ok=$((alias_ok + 1))
awk '/^define .* @gep_step\(/,/^\}/' "$work/resident_self_alias.ll" > "$work/gep_step.ll"
gedge0_copies="$(awk '/^edge\.0:/,/^edge\.1:|^\}/' "$work/gep_step.ll" | grep -c '@llvm\.memcpy')"
gedge1_copies="$(awk '/^edge\.1:/,/^\}/' "$work/gep_step.ll" | grep -c '@llvm\.memcpy')"
if [ "$gedge0_copies" -ne 2 ] || [ "$gedge1_copies" -ne 3 ]; then
    echo "FAIL resident-self-alias/gep_step: expected edge.0=2 copies and edge.1=3 staged copies, got edge.0=$gedge0_copies edge.1=$gedge1_copies" >&2
    cat "$work/gep_step.ll" >&2
    exit 1
fi
alias_ok=$((alias_ok + 1))
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/resident_self_alias.ll"
"$CLANG" -Wno-override-module -O0 -c "$work/resident_self_alias.ll" -o /dev/null
"$CLANG" -Wno-override-module -O2 -c "$work/resident_self_alias.ll" -o /dev/null
echo "llvm_parity [single resident block-param self-aliasing]: ${alias_ok}/${alias_ok} OK"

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

"$SX_BIN" build tests/fixtures/sir_global_asm_bad_string.sx -o "$work/sir_global_asm_bad_string" >/dev/null
"$work/sir_global_asm_bad_string" "$work/neg_global_asm.sir"
check_reject "global-asm-string" "global asm StringId out of bounds" "$work/neg_global_asm.sir" -o "$work/neg.ll"

check_reject "empty-cpu" "--cpu requires a non-empty CPU name" --cpu "" "$sample_sir" -o "$work/neg.ll"
check_reject "unknown-cpu" "unknown CPU 'apple-m1' for target 'x86_64-unknown-linux-gnu'" --target x86_64-linux --cpu apple-m1 "$sample_sir" -o "$work/neg.ll"
check_reject "bad-features-sign" "invalid feature entry in --features" --features "avx2" "$sample_sir" -o "$work/neg.ll"

echo "llvm_parity [negative rejection]: ${reject_ok}/${reject_ok} checks OK"

# SX seed SIR FuncRec bits 5 and 6 (@intrinsic and @cpu.enable) through sx ir-bin -> sx-llvm.
sir_cpu_ok=0
"$SX_BIN" ir-bin --target x86_64-linux examples/std/every-x86-intrinsic-of-std-arch-compiles-and-agrees-with-software.sx -o "$work/seed_x86_intr.sir" >/dev/null
"$work/sx-llvm" --target x86_64-linux "$work/seed_x86_intr.sir" -o "$work/seed_x86_intr.ll"
if ! grep -q '^define internal <2 x i64> @__sx_intrinsic\.llvm\.x86\.pclmulqdq\.2_1(<2 x i64> %p0, <2 x i64> %p1) nounwind "target-features"="+pclmul" {' "$work/seed_x86_intr.ll" || \
   ! grep -q 'call <2 x i64> @llvm\.x86\.pclmulqdq(<2 x i64> %p0, <2 x i64> %p1, i8 1)' "$work/seed_x86_intr.ll" || \
   ! grep -q '^define internal i64 @sx\.[0-9]*\.clmul__[0-9][0-9]*(.*) nounwind "frame-pointer"="all" "target-features"="+pclmul" {' "$work/seed_x86_intr.ll" || \
   ! grep -q '^define internal i32 @__sx_intrinsic\.llvm\.x86\.sse42\.crc32\.32\.8(i32 %p0, i8 %p1) nounwind "target-features"="+crc32" {' "$work/seed_x86_intr.ll" || \
   ! grep -q '^define internal \[4 x i64\] @sx\.[0-9]*\.crc32c__[0-9][0-9]*(.*) nounwind "frame-pointer"="all" "target-features"="+crc32" {' "$work/seed_x86_intr.ll"; then
    echo "FAIL sir-bits/x86-intr: missing @intrinsic wrapper or @cpu.enable target-features" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/seed_x86_intr.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O0 -c "$work/seed_x86_intr.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O2 -c "$work/seed_x86_intr.ll" -o /dev/null
sir_cpu_ok=$((sir_cpu_ok + 1))

"$SX_BIN" ir-bin --target aarch64-linux examples/std/every-aarch64-intrinsic-of-std-arch-compiles-and-agrees-with-software.sx -o "$work/seed_a64_intr.sir" >/dev/null
"$work/sx-llvm" --target aarch64-linux "$work/seed_a64_intr.sir" -o "$work/seed_a64_intr.ll"
if ! grep -q '^define internal i32 @__sx_intrinsic\.llvm\.aarch64\.crc32b(i32 %p0, i32 %p1) nounwind "target-features"="+crc" {' "$work/seed_a64_intr.ll" || \
   ! grep -q '^define internal <16 x i8> @__sx_intrinsic\.llvm\.aarch64\.neon\.pmull64(i64 %p0, i64 %p1) nounwind "target-features"="+aes" {' "$work/seed_a64_intr.ll" || \
   ! grep -q '^define internal i8 @sx\.[0-9]*\.pmullLow__[0-9][0-9]*(.*) nounwind "frame-pointer"="all" "target-features"="+aes" {' "$work/seed_a64_intr.ll"; then
    echo "FAIL sir-bits/aarch64-intr: missing @intrinsic wrapper or @cpu.enable target-features" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/seed_a64_intr.ll"
"$CLANG" -Wno-override-module -target aarch64-unknown-linux-gnu -O0 -c "$work/seed_a64_intr.ll" -o /dev/null
"$CLANG" -Wno-override-module -target aarch64-unknown-linux-gnu -O2 -c "$work/seed_a64_intr.ll" -o /dev/null
sir_cpu_ok=$((sir_cpu_ok + 1))

wide_vec_sir="$work/x86_64_linux_vectors_a_wide_vector_crosses_a_call_into_a_cpu_enable_function_sx.sir"
"$work/sx-llvm" --target x86_64-linux "$wide_vec_sir" -o "$work/seed_wide_vec.ll"
if ! grep -q '^define internal void @sx\.[0-9]*\.sum__[0-9][0-9]*(ptr sret(<8 x i32>) %sret, .*) nounwind "frame-pointer"="all" "target-features"="+avx2" {' "$work/seed_wide_vec.ll" || \
   ! grep -q '^define internal void @sx\.[0-9]*\.twice__[0-9][0-9]*(ptr sret({ <8 x i32>, i64 }) %sret, .*) nounwind "frame-pointer"="all" "target-features"="+avx2" {' "$work/seed_wide_vec.ll"; then
    echo "FAIL sir-bits/wide-vec: missing @cpu.enable +avx2 on baseline x86_64" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/seed_wide_vec.ll"
sir_cpu_ok=$((sir_cpu_ok + 1))
echo "llvm_parity [SX seed SIR FuncRec bits 5 & 6]: ${sir_cpu_ok}/${sir_cpu_ok} OK"

# --cpu and --features attribute formatting and deduplicated target-features merging.
cpu_feat_ok=0
"$work/sx-llvm" --target x86_64-linux --cpu x86-64-v3 --features "+avx,+pclmul" "$work/seed_x86_intr.sir" -o "$work/cpu_feat_merge.ll"
check_define_attrs "cpu+features" "$work/cpu_feat_merge.ll" '"target-cpu"="x86-64-v3","target-features"="+avx,+pclmul' ""
if ! grep -q '^define internal <2 x i64> @__sx_intrinsic\.llvm\.x86\.pclmulqdq\.2_1(.*) nounwind "target-cpu"="x86-64-v3" "target-features"="+avx,+pclmul" {' "$work/cpu_feat_merge.ll" || \
   ! grep -q '^define internal i64 @sx\.[0-9]*\.clmul__[0-9][0-9]*(.*) nounwind "frame-pointer"="all" "target-cpu"="x86-64-v3" "target-features"="+avx,+pclmul" {' "$work/cpu_feat_merge.ll" || \
   ! grep -q '^define internal \[4 x i64\] @sx\.[0-9]*\.crc32c__[0-9][0-9]*(.*) nounwind "frame-pointer"="all" "target-cpu"="x86-64-v3" "target-features"="+avx,+pclmul,+crc32" {' "$work/cpu_feat_merge.ll"; then
    echo "FAIL cpu-features/merge: unexpected merged target-cpu/target-features attributes" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/cpu_feat_merge.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O0 -c "$work/cpu_feat_merge.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O2 -c "$work/cpu_feat_merge.ll" -o /dev/null
cpu_feat_ok=$((cpu_feat_ok + 1))

"$work/sx-llvm" --target x86_64-linux --features "+avx,-pclmul" "$work/seed_x86_intr.sir" -o "$work/cpu_feat_override.ll"
if grep -q '"target-cpu"' "$work/cpu_feat_override.ll" || \
   ! grep -q '^define i32 @main() nounwind "frame-pointer"="all" "target-features"="+avx,-pclmul" {' "$work/cpu_feat_override.ll" || \
   ! grep -q '^define internal i64 @sx\.[0-9]*\.clmul__[0-9][0-9]*(.*) nounwind "frame-pointer"="all" "target-features"="+avx,-pclmul,+pclmul" {' "$work/cpu_feat_override.ll"; then
    echo "FAIL cpu-features/override: expected target-features=\"+avx,-pclmul,+pclmul\" on clmul" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/cpu_feat_override.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O0 -c "$work/cpu_feat_override.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O2 -c "$work/cpu_feat_override.ll" -o /dev/null
cpu_feat_ok=$((cpu_feat_ok + 1))

"$work/sx-llvm" --target x86_64-linux --cpu x86-64-v3 "$wide_vec_sir" -o "$work/wide_vec_v3.ll"
if ! grep -q '^define internal <8 x i32> @sx\.[0-9]*\.sum__[0-9][0-9]*(ptr %p0, <8 x i32> %p1, <8 x i32> %p2) nounwind "frame-pointer"="all" "target-cpu"="x86-64-v3" "target-features"="+avx2" {' "$work/wide_vec_v3.ll"; then
    echo "FAIL cpu-features/wide-vec-v3: expected direct YMM passing and target-cpu=x86-64-v3" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/wide_vec_v3.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O0 -c "$work/wide_vec_v3.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O2 -c "$work/wide_vec_v3.ll" -o /dev/null
cpu_feat_ok=$((cpu_feat_ok + 1))

"$work/sx-llvm" --target x86_64-linux --cpu haswell "$wide_vec_sir" -o "$work/wide_vec_haswell.ll"
if ! grep -q '^define internal <8 x i32> @sx\.[0-9]*\.sum__[0-9][0-9]*(ptr %p0, <8 x i32> %p1, <8 x i32> %p2) nounwind "frame-pointer"="all" "target-cpu"="haswell" "target-features"="+avx2" {' "$work/wide_vec_haswell.ll"; then
    echo "FAIL cpu-features/wide-vec-haswell: expected direct YMM passing and target-cpu=haswell" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/wide_vec_haswell.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O0 -c "$work/wide_vec_haswell.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O2 -c "$work/wide_vec_haswell.ll" -o /dev/null
cpu_feat_ok=$((cpu_feat_ok + 1))

"$work/sx-llvm" --target x86_64-linux --cpu x86-64-v2 --features "+avx2,-avx" "$wide_vec_sir" -o "$work/wide_vec_reorder.ll"
if ! grep -q '^define internal void @sx\.[0-9]*\.sum__[0-9][0-9]*(ptr sret(<8 x i32>) %sret, .*) nounwind "frame-pointer"="all" "target-cpu"="x86-64-v2" "target-features"="-avx,+avx2" {' "$work/wide_vec_reorder.ll"; then
    echo "FAIL cpu-features/wide-vec-reorder: expected target-features=\"-avx,+avx2\" on sum" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/wide_vec_reorder.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O0 -c "$work/wide_vec_reorder.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O2 -c "$work/wide_vec_reorder.ll" -o /dev/null
cpu_feat_ok=$((cpu_feat_ok + 1))

"$work/sx-llvm" --target x86_64-linux --cpu x86-64-v2 --features "+avx2,-avx,+avx" "$wide_vec_sir" -o "$work/wide_vec_dep_disable.ll"
if ! grep -q '^define i32 @main() nounwind "frame-pointer"="all" "target-cpu"="x86-64-v2" "target-features"="+avx2,-avx,+avx" {' "$work/wide_vec_dep_disable.ll" || \
   ! grep -q '^define internal <8 x i32> @sx\.[0-9]*\.sum__[0-9][0-9]*(ptr %p0, <8 x i32> %p1, <8 x i32> %p2) nounwind "frame-pointer"="all" "target-cpu"="x86-64-v2" "target-features"="-avx,+avx,+avx2" {' "$work/wide_vec_dep_disable.ll"; then
    echo "FAIL cpu-features/wide-vec-dep-disable: expected +avx2,-avx,+avx on main and -avx,+avx,+avx2 on sum" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/wide_vec_dep_disable.ll"
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O0 -c "$work/wide_vec_dep_disable.ll" -o /dev/null
"$CLANG" -Wno-override-module -target x86_64-unknown-linux-gnu -O2 -c "$work/wide_vec_dep_disable.ll" -o /dev/null
cpu_feat_ok=$((cpu_feat_ok + 1))

"$work/sx-llvm" --target x86_64-linux --cpu haswell --features "-sse2" "$wide_vec_sir" -o "$work/wide_vec_no_sse2.ll"
awk '/^define i32 @main\(/,/^\}/' "$work/wide_vec_no_sse2.ll" > "$work/wide_vec_no_sse2_main.ll"
if ! grep -q '^define internal void @sx\.[0-9]*\.sum__[0-9][0-9]*(ptr sret(<8 x i32>) %sret, .*) nounwind "frame-pointer"="all" "target-cpu"="haswell" "target-features"="-sse2,+avx2" {' "$work/wide_vec_no_sse2.ll" || \
   grep -q 'br i1 true' "$work/wide_vec_no_sse2_main.ll" || \
   ! grep -q 'call i64 @__sx_cpu_probe()' "$work/wide_vec_no_sse2_main.ll"; then
    echo "FAIL cpu-features/wide-vec-no-sse2: expected sret(<8 x i32>) on sum and runtime probe without br i1 true in main" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/wide_vec_no_sse2.ll"
cpu_feat_ok=$((cpu_feat_ok + 1))
echo "llvm_parity [--cpu and --features merge]: ${cpu_feat_ok}/${cpu_feat_ok} OK"

# Canonical signedness resolution in sir.isUnsignedInt for atomicrmw and reflection tables.
cat > "$work/sir_canon_signedness.sx" << 'EOF'
@import "modules/std.sx";
@import "compiler/ir/sir.sx";
@import "compiler/ir/types.sx";
@import "compiler/ir/module.sx";
@import "compiler/ir/serialize.sx";

main :: () {
    args := cli.osArgs();
    defer mem.free(context.allocator, args);
    m := ir_mod.IrModule.init(8);
    b := ir_mod.Builder.init(*m);

    // Non-canonical aliases whose canonicalTy resolves to u32 / i32.
    u32Alias := m.types.addUserType(sir.TypeRec{ kind = .struct_ty, size = 4, align = 4 }, ir_types.TypeMeta{});
    m.types.types.items[u32Alias].canonicalTy = ir_types.TYPE_U32;
    i32Alias := m.types.addUserType(sir.TypeRec{ kind = .struct_ty, size = 4, align = 4 }, ir_types.TypeMeta{});
    m.types.types.items[i32Alias].canonicalTy = ir_types.TYPE_I32;

    // Unsigned-backed enum stays non-integer under TypeTable.isUnsignedInt semantics.
    u8Enum := m.types.createNominalEnum("ByteTag", ir_types.TYPE_U8, false, null);
    ev : [1]sir.VariantRec = .[ .{ name = m.types.internString("zero"), payload = ir_types.TYPE_VOID, tagValue = 0 } ];
    m.types.setEnumVariants(u8Enum, ev[0..1]);

    ptrU := m.types.pointerTo(u32Alias);
    ptrI := m.types.pointerTo(i32Alias);
    noParams : [0]u32 = .[];

    p1 : [2]sir.ParamRec = .[
        .{ name = m.types.internString("p"), ty = ptrU },
        .{ name = m.types.internString("v"), ty = u32Alias },
    ];
    f1 := m.declareFunc("rmw_u_alias", p1[0..2], u32Alias, false, .default_cc, .external);
    _ = b.enterFunction(f1);
    b.switchToBlock(b.appendBlock("entry", noParams[0..0]));
    _ = b.emitInst(sir.InstRec{ op = .atomic_rmw, ty = u32Alias, a = 0, b = 1, optTy = u32Alias, ordering = .seq_cst, rmwKind = .min });
    r1 := b.emitInst(sir.InstRec{ op = .atomic_rmw, ty = u32Alias, a = 0, b = 1, optTy = u32Alias, ordering = .seq_cst, rmwKind = .max });
    b.ret(r1);

    p2 : [2]sir.ParamRec = .[
        .{ name = m.types.internString("p"), ty = ptrI },
        .{ name = m.types.internString("v"), ty = i32Alias },
    ];
    f2 := m.declareFunc("rmw_i_alias", p2[0..2], i32Alias, false, .default_cc, .external);
    _ = b.enterFunction(f2);
    b.switchToBlock(b.appendBlock("entry", noParams[0..0]));
    _ = b.emitInst(sir.InstRec{ op = .atomic_rmw, ty = i32Alias, a = 0, b = 1, optTy = i32Alias, ordering = .seq_cst, rmwKind = .min });
    r2 := b.emitInst(sir.InstRec{ op = .atomic_rmw, ty = i32Alias, a = 0, b = 1, optTy = i32Alias, ordering = .seq_cst, rmwKind = .max });
    b.ret(r2);

    p3 : [1]sir.ParamRec = .[ .{ name = m.types.internString("t"), ty = ir_types.TYPE_TYPE_VALUE } ];
    f3 := m.declareFunc("is_unsigned_rt", p3[0..1], ir_types.TYPE_BOOL, false, .default_cc, .external);
    _ = b.enterFunction(f3);
    b.switchToBlock(b.appendBlock("entry", noParams[0..0]));
    biArgs : [1]u32 = .[ 0 ];
    r3 := b.callBuiltin(ir_types.TYPE_BOOL, .is_unsigned, biArgs[0..1]);
    b.ret(r3);

    bytes := ir_ser.encodeModule(*m);
    fs.writeFile(args[1], bytes.items) catch process.exit(1);
}
EOF
"$SX_BIN" build "$work/sir_canon_signedness.sx" -o "$work/sir_canon_signedness" >/dev/null
"$work/sir_canon_signedness" "$work/canon_signedness.sir"
"$work/sx-llvm" "$work/canon_signedness.sir" -o "$work/canon_signedness.ll"
canon_ok=0
awk '/^define .* @rmw_u_alias\(/,/^\}/' "$work/canon_signedness.ll" > "$work/rmw_u_alias.ll"
if ! grep -q 'atomicrmw umin ptr %p0, i32 %p1 seq_cst' "$work/rmw_u_alias.ll" || \
   ! grep -q 'atomicrmw umax ptr %p0, i32 %p1 seq_cst' "$work/rmw_u_alias.ll"; then
    echo "FAIL canon-signedness/rmw-u: expected umin/umax for canonical u32 alias" >&2
    cat "$work/rmw_u_alias.ll" >&2
    exit 1
fi
canon_ok=$((canon_ok + 1))
awk '/^define .* @rmw_i_alias\(/,/^\}/' "$work/canon_signedness.ll" > "$work/rmw_i_alias.ll"
if ! grep -q 'atomicrmw min ptr %p0, i32 %p1 seq_cst' "$work/rmw_i_alias.ll" || \
   ! grep -q 'atomicrmw max ptr %p0, i32 %p1 seq_cst' "$work/rmw_i_alias.ll"; then
    echo "FAIL canon-signedness/rmw-i: expected min/max for canonical i32 alias" >&2
    cat "$work/rmw_i_alias.ll" >&2
    exit 1
fi
canon_ok=$((canon_ok + 1))
# Tail slots: u32Alias (true), i32Alias (false), u8Enum (false), ptrU (false), ptrI (false).
is_uns_line="$(grep '^@__sx_type_is_unsigned = ' "$work/canon_signedness.ll")"
if [[ "$is_uns_line" != *", i1 true, i1 false, i1 false, i1 false, i1 false]" ]]; then
    echo "FAIL canon-signedness/reflect: unexpected tail in @__sx_type_is_unsigned: $is_uns_line" >&2
    exit 1
fi
canon_ok=$((canon_ok + 1))
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/canon_signedness.ll"
"$CLANG" -Wno-override-module -O0 -c "$work/canon_signedness.ll" -o /dev/null
"$CLANG" -Wno-override-module -O2 -c "$work/canon_signedness.ll" -o /dev/null
echo "llvm_parity [canonical signedness resolution]: ${canon_ok}/${canon_ok} OK"

# DWARF debug metadata and real trace_frame location parity.
dwarf_ok=0
cat > "$work/dbg_dwarf_probe.sx" << 'EOF'
add :: (a: i32, b: i32) -> i32 {
    c := a + b;
    return c;
}
main :: () -> i32 {
    return add(40, 2);
}
EOF
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll "$work/dbg_dwarf_probe.sx" -o "$work/dbg_dwarf_o0.ll"
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/dbg_dwarf_o0.ll"
if ! grep -q '!DICompileUnit' "$work/dbg_dwarf_o0.ll" || \
   ! grep -q '!DILocation' "$work/dbg_dwarf_o0.ll" || \
   ! grep -q '!DISubprogram(name: "add", linkageName: "sx\.' "$work/dbg_dwarf_o0.ll"; then
    echo "FAIL dwarf/emit-ll-O0: missing DICompileUnit, DILocation, or internal linkageName" >&2
    exit 1
fi
dwarf_ok=$((dwarf_ok + 1))

SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --opt 2 "$work/dbg_dwarf_probe.sx" -o "$work/dbg_dwarf_o2.ll"
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/dbg_dwarf_o2.ll"
if grep -q '!DICompileUnit\|!DILocation\|!dbg' "$work/dbg_dwarf_o2.ll"; then
    echo "FAIL dwarf/emit-ll-O2: unexpected DWARF metadata at -O2" >&2
    exit 1
fi
dwarf_ok=$((dwarf_ok + 1))

SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll \
    examples/errors/2925-errors-trace-names-a-generic-instance-by-its-source.sx \
    -o "$work/dbg_multi_o0.ll"
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/dbg_multi_o0.ll"
if ! grep -q '!DIFile(filename: "2925-errors-trace-names-a-generic-instance-by-its-source.sx"' "$work/dbg_multi_o0.ll" || \
   ! grep -q '!DIFile(filename: "lib.sx"' "$work/dbg_multi_o0.ll"; then
    echo "FAIL dwarf/multi-file: missing expected DIFile entries" >&2
    exit 1
fi
dwarf_ok=$((dwarf_ok + 1))

CLANG="$CLANG" SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --emit-obj "$work/dbg_dwarf_probe.sx" -o "$work/dbg_dwarf_probe"
if [ ! -f "$work/dbg_dwarf_probe.o" ]; then
    echo "FAIL dwarf/emit-obj: missing object file" >&2
    exit 1
fi
DWARFDUMP=""
if command -v dwarfdump >/dev/null 2>&1; then
    DWARFDUMP="$(command -v dwarfdump)"
elif [ -x /opt/homebrew/opt/llvm@22/bin/llvm-dwarfdump ]; then
    DWARFDUMP=/opt/homebrew/opt/llvm@22/bin/llvm-dwarfdump
elif command -v llvm-dwarfdump-22 >/dev/null 2>&1; then
    DWARFDUMP="$(command -v llvm-dwarfdump-22)"
elif command -v llvm-dwarfdump >/dev/null 2>&1; then
    DWARFDUMP="$(command -v llvm-dwarfdump)"
fi
if [ -n "$DWARFDUMP" ]; then
    "$DWARFDUMP" --verify "$work/dbg_dwarf_probe.o" >/dev/null
fi
dwarf_ok=$((dwarf_ok + 1))

for rel in \
    errors/1025-errors-trace-format.sx \
    errors/2925-errors-trace-names-a-generic-instance-by-its-source.sx \
    comptime/a-comptime-trace-swap-does-not-poison-runtime-trace.sx \
    comptime/at-comptime-a-threaded-runs-an-async-task-inline.sx; do
    tid="$(printf '%s' "$rel" | tr '/.-' '___')"
    exp_dir="examples/$(dirname "$rel")/expected"
    exp_base="$(basename "$rel" .sx)"
    exp_exit="$(tr -d '[:space:]' < "$exp_dir/${exp_base}.exit")"
    set +e
    "$SX_BIN" run "examples/$rel" > "$work/tr_seed_${tid}.out" 2> "$work/tr_seed_${tid}.err"
    zrc=$?
    CLANG="$CLANG" SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" run --backend llvm "examples/$rel" > "$work/tr_boot_${tid}.out" 2> "$work/tr_boot_${tid}.err"
    brc=$?
    set -e
    if [ "$zrc" -ne "$brc" ] || [ "$brc" -ne "$exp_exit" ] || \
       ! cmp -s "$work/tr_seed_${tid}.out" "$work/tr_boot_${tid}.out" || \
       ! cmp -s "$work/tr_seed_${tid}.err" "$work/tr_boot_${tid}.err" || \
       [ "$(cat "$work/tr_boot_${tid}.out")" != "$(cat "$exp_dir/${exp_base}.stdout")" ] || \
       [ "$(cat "$work/tr_boot_${tid}.err")" != "$(cat "$exp_dir/${exp_base}.stderr")" ]; then
        echo "FAIL dwarf/trace-parity/$rel: rc seed=$zrc boot=$brc expected=$exp_exit" >&2
        diff -u "$exp_dir/${exp_base}.stdout" "$work/tr_boot_${tid}.out" >&2 || true
        diff -u "$exp_dir/${exp_base}.stderr" "$work/tr_boot_${tid}.err" >&2 || true
        exit 1
    fi
    dwarf_ok=$((dwarf_ok + 1))
done

cat > "$work/comptime_trace_swap_probe.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/trace.sx";

checkSwap :: () -> i64 {
    trace.sx_trace_push(11);
    r1 : trace.Ring = .{};
    outer := trace.swap(*r1);
    if outer == null or trace.sx_trace_len() != 0 { return -1; }
    trace.sx_trace_push(22);
    trace.sx_trace_push(33);
    if trace.sx_trace_len() != 2 or r1.count != 2 or r1.frames[0] != 22 or r1.frames[1] != 33 { return -2; }
    prev := trace.swap(outer);
    if prev != *r1 or trace.sx_trace_len() != 1 or trace.sx_trace_frame_at(0) != 11 { return -3; }
    _ = trace.swap(*r1);
    prevNull := trace.swap(null);
    if prevNull != *r1 or trace.sx_trace_len() != 1 or trace.sx_trace_frame_at(0) != 11 { return -4; }
    return 42;
}

V :: @run checkSwap();

main :: () -> i64 {
    print("{}\n", V);
    0
}
EOF
set +e
"$SX_BIN" run "$work/comptime_trace_swap_probe.sx" > "$work/ct_swap_seed.out" 2> "$work/ct_swap_seed.err"
ct_zrc=$?
CLANG="$CLANG" SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" run --backend llvm "$work/comptime_trace_swap_probe.sx" > "$work/ct_swap_boot.out" 2> "$work/ct_swap_boot.err"
ct_brc=$?
set -e
if [ "$ct_zrc" -ne 0 ] || [ "$ct_brc" -ne 0 ] || \
   [ "$(cat "$work/ct_swap_boot.out")" != "42" ] || \
   ! cmp -s "$work/ct_swap_seed.out" "$work/ct_swap_boot.out" || \
   ! cmp -s "$work/ct_swap_seed.err" "$work/ct_swap_boot.err"; then
    echo "FAIL dwarf/comptime-trace-swap: rc seed=$ct_zrc boot=$ct_brc" >&2
    cat "$work/ct_swap_boot.out" "$work/ct_swap_boot.err" >&2 || true
    exit 1
fi
dwarf_ok=$((dwarf_ok + 1))

cat > "$work/comptime_trace_bytebuf_probe.sx" << 'EOF'
@import "modules/std.sx";
@import "modules/std/trace.sx";

E :: error { Boom }

fail :: (depth: i64) -> !E {
    if depth <= 1 {
        raise .Boom;
    }
    try fail(depth - 1);
}

readLeU32 :: (buf: []u8, off: i64) -> u32 {
    return (buf[off] as u32) |
           ((buf[off + 1] as u32) << 8) |
           ((buf[off + 2] as u32) << 16) |
           ((buf[off + 3] as u32) << 24);
}

fieldOffset :: ($T: Type, name: string) -> i64 {
    inline for f in @typeInfo(T).struct.fields {
        if f.name == name { return f.offset; }
    }
    @panic("missing field");
}

checkByteBuf :: () -> i64 {
    buf := mem.alloc(context.allocator, u8, @sizeOf(trace.Ring));
    defer mem.free(context.allocator, buf);
    i : i64 = 0;
    while i < buf.len {
        buf[i] = 0;
        i += 1;
    }
    ringPtr : *trace.Ring = @reinterpret(*trace.Ring, *buf[0]);
    outer := trace.swap(ringPtr);
    fail(4) catch {
        lenVal := trace.sx_trace_len();
        truncVal := trace.sx_trace_truncated();
        countVal := readLeU32(buf, fieldOffset(trace.Ring, "count"));
        headVal := readLeU32(buf, fieldOffset(trace.Ring, "head"));
        frame0 := trace.sx_trace_frame_at(0);
        frame3 := trace.sx_trace_frame_at(3);
        _ = trace.swap(outer);
        if lenVal != 4 or truncVal != 0 or frame0 == 0 or frame3 == 0 {
            @panic("unexpected trace ring state");
        }
        return (countVal as i64) * 10 + (headVal as i64);
    };
    _ = trace.swap(outer);
    @panic("expected raise");
}

V :: @run checkByteBuf();

main :: () -> i64 {
    print("{}\n", V);
    0
}
EOF
set +e
CLANG="$CLANG" SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" run --backend llvm "$work/comptime_trace_bytebuf_probe.sx" > "$work/ct_bytebuf_boot.out" 2> "$work/ct_bytebuf_boot.err"
ct_bb_rc=$?
set -e
if [ "$ct_bb_rc" -ne 0 ] || [ "$(cat "$work/ct_bytebuf_boot.out")" != "44" ] || [ -s "$work/ct_bytebuf_boot.err" ]; then
    echo "FAIL dwarf/comptime-trace-bytebuf: rc boot=$ct_bb_rc" >&2
    cat "$work/ct_bytebuf_boot.out" "$work/ct_bytebuf_boot.err" >&2 || true
    exit 1
fi
dwarf_ok=$((dwarf_ok + 1))
echo "llvm_parity [DWARF metadata + trace_frame parity]: ${dwarf_ok}/${dwarf_ok} OK"

# sx-boot runtime parity for composite layout, callable lifting, re-erasure, assignment order, and volatile IR.
cat > "$work/boot_rt_checks.sx" << 'EOF'
@import "modules/std.sx";

NullAlloc :: struct {}
impl Allocator for NullAlloc {
    allocBytes :: (self: *NullAlloc, size: i64, align: i64) -> *void { return null; }
    deallocBytes :: (self: *NullAlloc, ptr: *void) {}
}

RgbVal :: struct { r: u8; g: u8; b: u8; }

Shade :: enum {
    Reset;
    Rgb: RgbVal;
}

PALETTE : [2]Shade : .[ .Reset, .Reset ];

Node :: struct {
    child: i64 = 0;
}

growAndPush :: (xs: *List(Node)) -> i64 {
    i : i64 = 0;
    while i < 16 {
        xs.append(Node{ child = i + 10 });
        i += 1;
    }
    return xs.len - 1;
}

main :: () {
    na := NullAlloc{};
    a : Allocator = *na;
    x : i64 = 7;
    f := |v: i64|_{ x } -> i64 { return v + x; };
    cl := mem.closure(f, a);
    raw := @reinterpret(@Closure, cl);
    @assert(raw.env == null);

    xs := List(Node).withCapacity(1);
    defer xs.deinit();
    xs.append(Node{ child = 0 });
    xs.items[0].child = growAndPush(*xs);
    @assert(xs.items[0].child == 16);

    arr : [3]u8 = .[ 10, 20, 30 ];
    p := arr.ptr;
    @assert(p[0] == 10 and p[2] == 30);

    @assert(PALETTE[0] == .Reset and PALETTE[1] == .Reset);

    pair := .[-1.0, 2.5] as [2]f32;
    @assert(pair[0] == -1.0 and pair[1] == 2.5);

    chU8 : u8 = 'A';
    chNeg : i32 = -'a';
    chF64 : f64 = 'B';
    @assert(chU8 == 65 and chNeg == -97 and chF64 == 66.0);

    print("ok {} {} {}\n", xs.items[0].child, p[1], chU8);
}
EOF

rt_ok=0
for src in \
    examples/errors/a-payload-crosses-a-function-whose-channel-is-inferred.sx \
    examples/errors/1101-errors-inferred-channel.sx \
    examples/errors/each-arm-of-an-if-in-the-tail-forwards-its-failable-as-the-result.sx \
    examples/errors/a-channel-binder-in-a-closure-slot-takes-the-inferred-channel-of-a-lambda.sx \
    examples/errors/a-composed-channel-over-a-type-parameter-that-holds-a-dynamic-channel-is-dynamic.sx \
    examples/errors/receiver-channel-of-a-capture-over-a-narrowed-binding-comes-from-the-payload.sx \
    examples/errors/receiver-channel-of-a-narrowed-copy-comes-from-the-payload.sx \
    examples/optionals/a-for-over-a-narrowed-binding-iterates-its-payload.sx \
    examples/optionals/0907-optionals-accessor-through-chain.sx \
    examples/optionals/0915-optional-chain-array-field-index.sx \
    examples/optionals/0929-optionals-narrowing-member-access.sx \
    examples/optionals/2902-optionals-narrow-integer-null-in-spare-high-bit.sx \
    examples/optionals/2904-optionals-narrow-integer-store-writes-its-storage-word.sx \
    examples/optionals/an-optional-converts-its-payload-where-the-optional-stores-it.sx \
    examples/optionals/optional-to-optional-conversion-copies-payload.sx \
    examples/optionals/a-property-setter-through-a-forced-optional-writes-its-stored-payload.sx \
    examples/optionals/an-optional-chain-getter-reads-a-copy-of-the-payload.sx \
    examples/optionals/an-index-into-an-optional-array-reads-the-array-before-the-index.sx \
    examples/types/narrowed-optional-method-receiver.sx \
    examples/comptime/a-compound-property-store-evaluates-its-receiver-before-its-value.sx \
    examples/comptime/a-property-setter-on-a-method-call-receiver-calls-the-method-once.sx \
    examples/generics/a-channel-binder-takes-the-empty-set-from-a-lambda-with-no-written-return.sx \
    examples/vendor/1624-vendor-sqlite-module.sx \
    examples/modules/0713-modules-json-writer.sx \
    examples/concurrency/each-worker-of-a-core-starts-at-a-cache-line.sx \
    examples/concurrency/a-blocking-call-of-a-fiber-runs-on-a-pool-thread-while-the-other-fibers-of-its-thread-run.sx \
    examples/concurrency/an-event-wait-whose-deadline-passed-marks-no-waiter.sx \
    examples/memory/two-fibers-on-two-threads-allocate-from-one-arena.sx \
    examples/generics/0200-generics-generic.sx \
    examples/memory/0884-memory-closure-free.sx \
    examples/optionals/0930-optionals-narrowing-indexable-payload.sx \
    examples/types/0105-types-flags.sx \
    examples/types/0122-types-flags.sx \
    examples/types/0129-types-tuple-operators.sx \
    examples/types/2317-types-any-global.sx \
    examples/types/2327-types-is-on-module-global.sx \
    examples/types/2328-types-value-over-imported-alias.sx \
    examples/types/2377-types-slice-literal-elements-coerce.sx \
    examples/types/2394-types-any-global-constants.sx \
    examples/types/2825-types-array-literal-element-order.sx \
    examples/basic/bitwise-builtins-and-runtime-ops.sx \
    examples/protocols/1961-protocols-comptime-probe.sx \
    examples/comptime/run-waits-for-a-later-group-to-declare-a-name-an-interface-method-with-no-return-type-reads.sx \
    examples/types/0885-types-type-switch-closure.sx \
    examples/types/a-compare-of-two-vectors-gives-one-bool-for-each-lane.sx \
    examples/generics/a-float-literal-widens-a-type-parameter-a-typed-integer-binds.sx \
    examples/generics/a-subslice-argument-binds-a-slice-parameter-to-its-element.sx \
    examples/protocols/a-compile-time-re-erasure-dispatches-through-the-vtable-it-finds.sx \
    examples/comptime/comptime-memcpy-respects-array-element-stride.sx \
    examples/comptime/a-pointer-to-a-narrow-union-member-at-compile-time-reads-its-own-bytes-after-a-wider-store.sx \
    examples/comptime/a-store-through-a-pointer-to-a-narrow-union-member-at-compile-time-keeps-the-wider-bytes.sx \
    examples/comptime/a-pointer-into-a-union-member-at-compile-time-reads-at-its-offset-after-another-member-is-stored.sx \
    examples/comptime/a-pointer-into-a-union-member-at-compile-time-stays-on-its-storage-when-the-whole-union-is-assigned.sx \
    examples/comptime/a-promoted-union-member-store-at-compile-time-keeps-the-bytes-around-it.sx \
    examples/comptime/a-union-literal-at-compile-time-can-name-two-members-of-one-anonymous-arm.sx \
    examples/comptime/an-index-store-through-a-slice-of-a-union-member-at-compile-time-writes-its-own-bytes-after-another-member-is-stored.sx \
    examples/comptime/an-interface-or-any-that-borrows-a-union-member-at-compile-time-reads-its-own-bytes-after-another-member-is-stored.sx \
    examples/comptime/a-pointer-taken-from-a-slice-of-a-union-member-at-compile-time-writes-its-own-bytes-after-another-member-is-stored.sx \
    examples/comptime/a-pointer-to-a-union-member-at-compile-time-keeps-its-member-type-after-another-member-is-stored.sx \
    examples/comptime/a-nested-field-of-an-any-at-compile-time-keeps-the-field-type.sx \
    examples/comptime/the-whole-host-cpu-at-compile-time-agrees-with-its-feature-fields.sx \
    examples/types/a-named-union-constant-initializes-a-global-and-a-struct-field.sx \
    examples/types/a-math-intrinsic-uses-its-destination-to-type-literal-operands.sx \
    examples/comptime/a-field-of-an-any-over-a-union-at-compile-time-reads-its-member-after-another-member-is-stored.sx \
    examples/comptime/an-interface-value-from-a-pointer-to-a-union-member-at-compile-time-borrows-the-member-after-a-pointer-member-is-stored.sx \
    examples/types/0194-types-union-literal-init.sx \
    examples/comptime/any-to-string-renders-a-string-and-a-float-at-compile-time.sx \
    examples/comptime/a-union-member-read-at-compile-time-gives-the-bytes-another-member-wrote.sx \
    examples/comptime/an-address-of-a-narrow-union-member-at-compile-time-keeps-the-wider-bytes.sx \
    examples/comptime/a-narrow-union-member-store-at-compile-time-keeps-the-bytes-after-it.sx \
    examples/comptime/a-union-member-store-at-compile-time-does-not-read-the-member-held-before.sx \
    examples/comptime/a-union-member-store-at-compile-time-can-take-its-value-from-another-member.sx \
    examples/comptime/a-field-store-into-a-union-member-at-compile-time-does-not-read-the-member-held-before.sx \
    examples/comptime/a-field-store-into-a-union-member-at-compile-time-can-take-its-value-from-another-member.sx \
    examples/comptime/a-property-setter-at-compile-time-evaluates-its-receiver-before-its-value.sx \
    examples/comptime/a-field-store-at-compile-time-evaluates-its-value-then-its-target-once.sx \
    examples/comptime/a-property-setter-on-a-union-member-at-compile-time-can-take-its-value-from-another-member.sx \
    examples/comptime/a-field-an-index-or-a-slice-of-a-null-checked-optional-at-compile-time-reaches-its-payload.sx \
    examples/comptime/2941-comptime-type-function-output-prints-on-every-run.sx \
    examples/comptime/a-type-function-call-is-a-type-value.sx \
    examples/comptime/a-type-function-instance-over-a-later-group-s-type-types-a-parameter.sx \
    examples/comptime/run-waits-for-a-later-group-to-declare-a-type-a-callee-s-type-function-parameter-builds-on.sx \
    examples/packs/0531-packs-pack-value-projection.sx \
    examples/packs/0532-packs-pack-spread-call.sx \
    examples/packs/0540-packs-pack-type-arg-spread.sx \
    examples/packs/0542-packs-mapper-projection-spread.sx \
    examples/packs/0534-packs-pack-type-projection.sx \
    examples/packs/0541-packs-pack-to-protocol-tuple.sx \
    examples/protocols/0414-protocols-generic-struct-protocol-erase.sx \
    examples/packs/0514-packs-pack-type-position.sx \
    examples/packs/0515-packs-pack-type-position-three.sx \
    examples/packs/0516-packs-pack-type-fnptr.sx \
    examples/types/2930-types-typed-constant-from-an-array-constant-element.sx \
    examples/types/struct-constant-member-takes-its-initializer-type.sx \
    examples/types/typed-constant-indexed-values.sx \
    examples/optionals/force-unwrap-of-a-narrowed-binding-initializing-an-inferred-declaration-warns.sx \
    examples/protocols/1983-protocols-expansion-run-iterable.sx \
    examples/protocols/1985-protocols-expansion-context-ready.sx \
    examples/types/2739-types-anonymous-spread-shape.sx \
    examples/types/type-member-constant-waits-for-a-call-constant.sx \
    examples/types/an-array-constant-holds-a-variant-with-a-payload.sx \
    examples/generics/a-return-binder-takes-its-type-from-a-value-that-does-not-read-it.sx \
    examples/generics/a-parameter-of-a-type-parameter-bound-to-void-holds-the-void-value.sx \
    examples/generics/a-void-initializer-binds-in-an-instance-that-binds-void.sx \
    examples/comptime/a-match-on-a-return-binder-selects-the-arm-of-its-alternative.sx \
    examples/comptime/a-return-binder-alternative-binds-its-captures-in-the-body.sx \
    examples/comptime/a-statement-match-on-a-return-binder-skips-an-alternative-no-arm-covers.sx \
    examples/comptime/run-block-returns-a-value-of-a-type-it-declares.sx \
    examples/generics/bare-return-binder-infers-from-the-body.sx \
    examples/generics/call-reads-the-instances-inferred-return.sx \
    examples/comptime/a-value-match-on-a-return-binder-covers-an-open-alternative-with-a-binder-arm.sx \
    examples/generics/0230-generics-instance-alias-canonical.sx \
    examples/generics/a-type-name-spells-each-generic-instance-it-holds-by-its-instance-name.sx \
    examples/modules/a-qualified-backtick-type-name-is-the-type-its-module-declares.sx \
    examples/protocols/the-sites-of-an-impl-for-backtick-i64-are-not-those-of-the-impl-for-i64.sx \
    examples/memory/0886-memory-anyraw-view.sx \
    examples/protocols/2001-protocols-escape-declared-global.sx \
    examples/protocols/2002-protocols-escape-temporaries.sx \
    examples/protocols/2003-protocols-escape-nested-recursion.sx \
    examples/protocols/2004-protocols-escape-allocator-handle.sx \
    examples/protocols/2155-protocols-context-vtable-field.sx \
    examples/comptime/an-interface-declared-from-a-pointer-at-compile-time-borrows-the-pointee.sx \
    examples/comptime/an-interface-field-at-compile-time-borrows-the-place-that-initializes-it.sx \
    examples/comptime/a-struct-literal-at-compile-time-uses-the-defaults-of-omitted-fields.sx \
    examples/comptime/a-reinterpretation-of-array-bytes-at-compile-time-preserves-the-value.sx \
    examples/comptime/an-optional-interface-returned-from-a-global-at-compile-time-borrows-the-global.sx \
    examples/generics/0201-generics-generic-struct.sx \
    examples/types/narrow-operation-computes-in-its-own-type-before-it-widens.sx \
    examples/types/2319-types-enum-else-member.sx \
    examples/types/a-type-declaration-reads-no-local-where-its-value-is-made.sx \
    examples/types/a-type-function-enum-keeps-its-payload-defaults.sx \
    examples/types/an-anonymous-enum-keeps-its-own-payload-defaults.sx \
    examples/types/an-enum-variant-takes-its-payload-default-in-empty-braces.sx \
    examples/types/payload-enum-equality-compares-the-payload.sx \
    examples/types/qualified-variant-without-its-payload-names-the-tag.sx \
    examples/types/a-variant-literal-builds-its-payload-in-the-slot.sx \
    examples/types/a-variant-literal-at-compile-time-takes-its-payload-default-in-empty-braces.sx \
    examples/types/a-variant-literal-at-compile-time-takes-the-default-of-its-payload-type.sx \
    examples/comptime/a-union-laid-out-by-the-pointer-width-leaves-compile-time-at-the-compiler-width.sx \
    examples/comptime/a-null-optional-union-leaves-compile-time-in-a-value-built-there.sx \
    examples/comptime/a-union-that-run-returns-leaves-compile-time-at-the-compiler-width.sx \
    "$work/boot_rt_checks.sx"; do
    rid="$(printf '%s' "$(basename "$src" .sx)" | tr '/.-' '___')"
    SX_STDLIB_PATH="$ROOT/library" "$SX_BIN" build "$src" -o "$work/rt_seed_${rid}" >/dev/null
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache "$src" -o "$work/rt_boot_${rid}" >/dev/null
    zrc=0
    zout="$("$work/rt_seed_${rid}")" || zrc=$?
    brc=0
    bout="$("$work/rt_boot_${rid}")" || brc=$?
    if [ "$zout" != "$bout" ] || [ "$zrc" != "$brc" ]; then
        echo "FAIL sx-boot runtime parity [$src]: seed=$zout (exit $zrc) boot=$bout (exit $brc)" >&2
        exit 1
    fi
    rt_ok=$((rt_ok + 1))
done

# Check every form of the compile-time union argument against its expected result.
cat > "$work/union_argument.sx" <<'EOF'
@import "modules/std.sx";

Inner :: struct { a: u32; b: usize; }
Mix :: union { s: Inner; pad: [16]u8; }

make :: () -> Mix {
    m : Mix = ---;
    m.s = .{ a = 1, b = 7 };
    m
}

M : Mix : .{ s = .{ a = 1, b = 7 } };
G :: @run make();

second :: ($m: Mix) -> usize { m.s.b }

main :: () {
    print("{}\n", second(.{ s = .{ a = 1, b = 7 } }));
    print("{}\n", second(M));
    print("{}\n", second(G));
    print("{}\n", second(make()));
}
EOF
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache "$work/union_argument.sx" -o "$work/union_argument" >/dev/null
"$work/union_argument" > "$work/union_argument.out"
diff -u <(printf '7\n7\n7\n7\n') "$work/union_argument.out"
rt_ok=$((rt_ok + 1))

# Compare warning output across SX generations.
for src in \
    examples/errors/receiver-channel-of-a-narrowed-copy-comes-from-the-payload.sx \
    examples/optionals/force-unwrap-of-a-narrowed-binding-initializing-an-inferred-declaration-warns.sx; do
    rid="$(printf '%s' "$(basename "$src" .sx)" | tr '/.-' '___')"
    SX_STDLIB_PATH="$ROOT/library" "$SX_BIN" build "$src" -o "$work/warn_seed_${rid}" 2> "$work/warn_seed_${rid}.err" >/dev/null
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache "$src" -o "$work/warn_boot_${rid}" 2> "$work/warn_boot_${rid}.err" >/dev/null
    if ! diff -u <(grep -v '^compiled: ' "$work/warn_seed_${rid}.err") <(grep -v '^compiled: ' "$work/warn_boot_${rid}.err") >&2; then
        echo "FAIL sx-boot warning parity [$src]: stderr differs from SX seed" >&2
        exit 1
    fi
    rt_ok=$((rt_ok + 1))
done

# sx-boot refuses a compile-time result that cannot leave compile time for the
# target, with the reason.
for spec in \
    "examples/diagnostics/2006-diagnostics-escape-global-interior.sx|escape: the value points into a global's compile-time state, which is discarded|" \
    "examples/diagnostics/2007-diagnostics-escape-unwalkable-layout.sx|escape: a referent with no layout ('*void') cannot be materialized — carry the concrete type|" \
    "examples/diagnostics/a-union-that-may-hold-an-address-stays-at-compile-time.sx|escape: a 'Slot' value cannot leave compile time: its member 'target' may hold an address, and the value does not say which member is live|" \
    "examples/diagnostics/a-union-literal-that-may-hold-an-address-stays-at-compile-time.sx|escape: a 'Slot' value cannot leave compile time: its member 'target' may hold an address, and the value does not say which member is live|" \
    "examples/diagnostics/a-union-laid-out-by-the-pointer-width-stays-at-compile-time-for-another-width.sx|escape: a 'Mix' value cannot leave compile time: its member 's' is laid out by the pointer width, which differs between the compiler and the target, and the value does not say which member is live|wasm32-unknown-emscripten" \
    "examples/diagnostics/a-zero-union-in-a-value-built-at-compile-time-stays-there-for-another-width.sx|escape: a 'Mix' value cannot leave compile time: its member 's' is laid out by the pointer width, which differs between the compiler and the target, and the value does not say which member is live|wasm32-unknown-emscripten" \
    "examples/diagnostics/a-union-that-run-returns-stays-at-compile-time-for-another-width.sx|escape: a 'Mix' value cannot leave compile time: its member 's' is laid out by the pointer width, which differs between the compiler and the target, and the value does not say which member is live|wasm32-unknown-emscripten"; do
    IFS='|' read -r src want tgt <<< "$spec"
    rid="$(printf '%s' "$(basename "$src" .sx)" | tr '/.-' '___')"
    if SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache ${tgt:+--target "$tgt"} "$src" -o "$work/escape_bad_${rid}" 2> "$work/escape_bad_${rid}.err"; then
        echo "FAIL escape refusal [$src]: sx-boot built it" >&2
        exit 1
    fi
    if ! grep -qF "$want" "$work/escape_bad_${rid}.err"; then
        echo "FAIL escape refusal [$src]: want \"$want\", got: $(cat "$work/escape_bad_${rid}.err")" >&2
        exit 1
    fi
    check_diagnostic "$src" ir "$tgt"
    rt_ok=$((rt_ok + 1))
done

# sx-boot keeps a zero union of a global that no compile-time code builds for a
# target of another pointer width.
src=examples/comptime/a-zero-union-leaves-compile-time-for-another-width-when-no-code-builds-it.sx
if ! SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target wasm32-unknown-emscripten "$src" -o "$work/escape_ok.ll" 2> "$work/escape_ok.err"; then
    echo "FAIL escape acceptance [$src]: $(cat "$work/escape_ok.err")" >&2
    exit 1
fi
rt_ok=$((rt_ok + 1))

# A failed build names the rejected operand, initializer or enum construction.
for spec in \
    "examples/diagnostics/an-initializer-in-a-function-called-only-at-compile-time-must-match-its-variable.sx|error: cannot initialize 'x' of type 'i64' with a value of type 'string'" \
    "examples/diagnostics/a-saturating-add-of-a-float-in-run-is-a-compile-error.sx|error: @mathSaturatingAdd expects an integer or integer vector, got 'f32'" \
    "examples/diagnostics/a-struct-literal-at-compile-time-needs-a-default-for-an-omitted-field.sx|error: field 'tag' of 'PhaseRing' is typed 'Phase', which has no default value" \
    "examples/diagnostics/a-struct-literal-needs-a-default-for-an-omitted-field.sx|error: field 'tag' of 'PhaseRing' is typed 'Phase', which has no default value" \
    "examples/diagnostics/an-empty-brace-variant-needs-a-payload-default.sx|error: variant 'phase' of 'Signal' writes no payload default, and 'Phase' has no default value" \
    "examples/diagnostics/a-compile-time-empty-brace-variant-needs-a-payload-default.sx|error: variant 'phase' of 'Signal' writes no payload default, and 'Phase' has no default value" \
    "examples/diagnostics/2321-diagnostics-enum-else-member-payload.sx|error: 'else' member can only be used for integer enums" \
    "examples/diagnostics/2323-diagnostics-enum-else-member-arity.sx|error: 'raw' takes the value it names: Desc.raw(v)"; do
    IFS='|' read -r src want <<< "$spec"
    rid="$(printf '%s' "$(basename "$src" .sx)" | tr '/.-' '___')"
    if SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache "$src" -o "$work/enum_bad_${rid}" 2> "$work/enum_bad_${rid}.err"; then
        echo "FAIL diagnostic [$src]: sx-boot built it" >&2
        exit 1
    fi
    if ! grep -qF "$want" "$work/enum_bad_${rid}.err"; then
        echo "FAIL diagnostic [$src]: want \"$want\", got: $(cat "$work/enum_bad_${rid}.err")" >&2
        exit 1
    fi
    rt_ok=$((rt_ok + 1))
done

# The generic call and its operand in the library both carry a source range.
for src in \
    examples/types/a-bit-scan-of-a-non-integer-is-a-compile-error.sx \
    examples/types/bit-mask-of-a-vector-that-is-not-of-bool-is-a-compile-error.sx \
    examples/std/bits-byte-swap-rejects-non-byte-widths.sx \
    examples/std/math-sqrt-rejects-integer.sx \
    examples/diagnostics/a-mask-of-more-than-64-boolean-lanes-is-an-error.sx \
    examples/diagnostics/1276-diagnostics-error-directive-generic.sx \
    examples/diagnostics/a-saturating-add-of-a-float-is-a-compile-error.sx \
    examples/diagnostics/an-overflow-add-of-an-integer-vector-is-a-compile-error.sx; do
    check_diagnostic "$src"
    rt_ok=$((rt_ok + 1))
done

# sx-boot refuses an @int width outside 1 to 64 and a signedness other than
# `.signed` or `.unsigned`, in a type and in compile-time evaluation, with the
# first diagnostic of the SX seed.
for src in \
    examples/diagnostics/a-128-bit-integer-type-is-a-compile-error.sx \
    examples/diagnostics/an-int-width-of-257-is-not-a-1-bit-integer.sx \
    examples/diagnostics/an-int-width-out-of-range-under-run-is-a-compile-error.sx \
    examples/diagnostics/an-int-signedness-other-than-signed-or-unsigned-is-a-compile-error.sx \
    examples/diagnostics/an-int-signedness-under-run-that-is-not-a-choice-is-a-compile-error.sx; do
    check_diagnostic "$src" first
    rt_ok=$((rt_ok + 1))
done

# The output of the build, the output of the program and its exit status match
# the SX seed.
for src in \
    examples/comptime/0647-comptime-pointee-reflection.sx \
    examples/comptime/an-index-through-a-pointer-to-a-string-byte-at-compile-time-reads-a-later-byte.sx \
    examples/comptime/print-and-format-at-compile-time-write-an-f32-field-at-its-own-precision.sx \
    examples/comptime/the-arm-of-if-comptime-active-calls-a-compile-time-only-intrinsic.sx \
    examples/comptime/a-function-that-only-the-arm-of-if-comptime-active-calls-can-call-a-compile-time-only-intrinsic.sx \
    examples/comptime/the-getter-of-the-comptime-scope-reads-through-a-scope-alias.sx \
    examples/errors/1034-errors-interp-frames.sx \
    examples/errors/a-run-constant-before-a-run-statement-takes-the-first-root-frame-number.sx \
    examples/types/modeled-conversion-views.sx \
    examples/closures/a-closure-of-a-function-pointer-constant-is-a-compile-time-constant.sx \
    examples/modules/0738-modules-comptime-arg-caller-context.sx \
    examples/comptime/a-body-reads-each-comptime-value-parameter-at-its-declared-type.sx \
    examples/protocols/a-compile-time-call-in-a-dispatched-method-fills-the-slot-of-another-vtable.sx \
    examples/comptime/inlined-body-names-its-own-scope.sx \
    examples/comptime/0899-comptime-method-call-boundaries.sx \
    examples/comptime/a-variant-argument-of-a-compile-time-enum-parameter-keeps-its-run-time-payload.sx \
    examples/comptime/a-math-builtin-on-a-vector-at-compile-time-works-on-each-lane.sx \
    examples/comptime/bit-not-of-a-bool-vector-at-compile-time-flips-each-lane.sx \
    examples/comptime/simd-select-min-max-and-reductions-run-at-compile-time.sx \
    examples/basic/a-byte-of-a-string-that-a-by-value-capture-holds-is-addressable.sx \
    examples/comptime/an-argument-to-an-optional-generic-parameter-at-compile-time-is-present.sx \
    examples/comptime/a-method-call-with-an-interface-first-parameter-borrows-the-receiver-at-compile-time.sx \
    examples/comptime/a-tuple-literal-of-names-fills-each-position-at-compile-time.sx \
    examples/comptime/memcmp-at-compile-time-compares-the-bytes-of-wider-elements.sx \
    examples/comptime/comptime-malloc-gives-a-block-at-a-multiple-of-an-alignment-above-4096.sx \
    examples/comptime/format-at-compile-time-writes-fixed-grouped-and-percent-numbers.sx \
    examples/errors/a-try-argument-binds-a-generic-parameter-to-the-value-type-of-the-call.sx; do
    rid="stage_$(printf '%s' "$(basename "$src" .sx)" | tr '/.-' '___')"
    for comp in seed boot; do
        if [ "$comp" = "seed" ]; then
            build_cmd=("$SX_BIN" build --opt 0)
        else
            build_cmd=("$work/sx-boot" build --no-cache --opt 0)
        fi
        if ! SX_STDLIB_PATH="$ROOT/library" "${build_cmd[@]}" "$src" -o "$work/${rid}_${comp}" > "$work/${rid}_${comp}.build" 2> "$work/${rid}_${comp}.build_err"; then
            echo "FAIL compile-time parity [$src]: $comp build failed: $(head -n 3 "$work/${rid}_${comp}.build_err" | tr '\n' ' ')" >&2
            exit 1
        fi
        set +e
        "$work/${rid}_${comp}" > "$work/${rid}_${comp}.out" 2> "$work/${rid}_${comp}.err"
        echo "$?" > "$work/${rid}_${comp}.rc"
        set -e
    done
    for part in build out err rc; do
        if ! cmp -s "$work/${rid}_seed.$part" "$work/${rid}_boot.$part"; then
            echo "FAIL compile-time parity [$src]: $part differs from SX seed" >&2
            diff -u "$work/${rid}_seed.$part" "$work/${rid}_boot.$part" >&2 || true
            exit 1
        fi
    done
    rt_ok=$((rt_ok + 1))
done

# A `@run` calls a C function of the process that runs the compiler.
for src in \
    examples/comptime/a-run-calls-a-c-function-with-three-fixed-arguments-and-a-variadic-one.sx \
    examples/comptime/a-run-of-a-shell-command-whose-child-the-kernel-reaped-raises-nochild.sx \
    examples/comptime/a-run-binds-a-c-string-that-a-c-function-gives-as-an-optional.sx; do
    base="$(basename "$src" .sx)"
    rid="$(printf '%s' "$base" | tr '/.-' '___')"
    want_out="$(cat "examples/comptime/expected/${base}.stdout")"
    want_err="$(cat "examples/comptime/expected/${base}.stderr")"
    want_rc="$(cat "examples/comptime/expected/${base}.exit")"
    for comp in seed boot; do
        if [ "$comp" = "seed" ]; then
            SX_STDLIB_PATH="$ROOT/library" "$SX_BIN" build --opt 0 "$src" -o "$work/host_${comp}_${rid}" >/dev/null
        else
            SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache --opt 0 "$src" -o "$work/host_${comp}_${rid}" >/dev/null
        fi
        set +e
        got_out="$("$work/host_${comp}_${rid}" 2> "$work/host_${comp}_${rid}.err")"
        got_rc=$?
        set -e
        got_err="$(cat "$work/host_${comp}_${rid}.err")"
        if [ "$got_out" != "$want_out" ] || [ "$got_err" != "$want_err" ] || [ "$got_rc" != "$want_rc" ]; then
            echo "FAIL host call [$src] ($comp): rc=$got_rc out=$got_out err=$got_err" >&2
            exit 1
        fi
    done
    rt_ok=$((rt_ok + 1))
done
for spec in \
    "examples/comptime/a-run-that-passes-a-float-to-a-c-function-fails.sx|comptime extern call \`printf\`: argument 2 has no host form" \
    "examples/diagnostics/2178-diagnostics-body-local-run-execution-bail.sx|symbol \`no_such_sx_comptime_sym\` not found via dlsym"; do
    IFS='|' read -r src want <<< "$spec"
    rid="$(printf '%s' "$(basename "$src" .sx)" | tr '/.-' '___')"
    if SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache "$src" -o "$work/host_bad_${rid}" 2> "$work/host_bad_${rid}.err"; then
        echo "FAIL host call [$src]: sx-boot built it" >&2
        exit 1
    fi
    if ! grep -qF "$want" "$work/host_bad_${rid}.err"; then
        echo "FAIL host call [$src]: want \"$want\", got: $(cat "$work/host_bad_${rid}.err")" >&2
        exit 1
    fi
    rt_ok=$((rt_ok + 1))
done
# A statically linked compiler has no dynamic loader: its `@run` finds no C function.
if [ "$HOST_OS" = "Linux" ]; then
    static_arch="x86_64"
    if [ "$(uname -m)" = "aarch64" ]; then static_arch="arm64"; fi
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build-native --arch "$static_arch" compiler/driver/main.sx -o "$work/sx-static"
    src=examples/comptime/a-run-calls-a-c-function-with-three-fixed-arguments-and-a-variadic-one.sx
    if SX_STDLIB_PATH="$ROOT/library" "$work/sx-static" build-native --arch "$static_arch" "$src" -o "$work/host_static" 2> "$work/host_static.err"; then
        echo "FAIL host call [$src]: the static compiler built it" >&2
        exit 1
    fi
    if ! grep -qF 'symbol `openat` not found via dlsym' "$work/host_static.err"; then
        echo "FAIL host call [$src]: static compiler: $(cat "$work/host_static.err")" >&2
        exit 1
    fi
    rt_ok=$((rt_ok + 1))
fi

type_src=examples/types/a-type-name-allocates-bytes-linear-in-its-length.sx
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --backend llvm --no-cache --opt 0 "$type_src" -o "$work/type_name" >/dev/null
"$work/type_name" > "$work/type_name.out"
diff -u "examples/types/expected/$(basename "$type_src" .sx).stdout" "$work/type_name.out"
rt_ok=$((rt_ok + 1))

cat > "$work/resident_read.sx" <<'SX'
Record :: struct { tag: i64; bytes: [128]u8; }
update :: (p: *Record) -> i64 { p.tag = 9; p.tag }
check :: (before: Record, after: i64) -> bool { before.tag == 4 and after == 9 }
main :: () -> i32 {
    item := Record{ tag = 4 };
    _ = @volatileLoad(Record, *item);
    if check(item, update(*item)) { return 0; }
    return 1;
}
SX
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --opt 0 "$work/resident_read.sx" -o "$work/resident_read.ll"
if ! grep -Eq 'call void @llvm[.]memcpy.*i1 true[)]' "$work/resident_read.ll"; then
    echo "FAIL sx-boot emit-ll: missing discarded volatile aggregate read" >&2
    exit 1
fi
SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --backend llvm --no-cache --opt 0 "$work/resident_read.sx" -o "$work/resident_read" >/dev/null
"$work/resident_read"
rt_ok=$((rt_ok + 1))

SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll examples/memory/1710-memory-volatile-load-store.sx -o "$work/boot_volatile.ll"
if ! grep -q 'load volatile' "$work/boot_volatile.ll" || ! grep -q 'store volatile' "$work/boot_volatile.ll"; then
    echo "FAIL sx-boot emit-ll volatile: missing load/store volatile" >&2
    exit 1
fi
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/boot_volatile.ll"
rt_ok=$((rt_ok + 1))

for d_src in \
    examples/diagnostics/a-field-by-index-of-a-union-has-no-addressable-struct-storage.sx \
    examples/diagnostics/1191-diagnostics-union-literal-overlap.sx \
    examples/diagnostics/a-union-literal-at-compile-time-that-names-two-overlapping-members-is-an-error.sx \
    examples/diagnostics/a-positional-union-literal-is-an-error.sx; do
    check_diagnostic "$d_src" host
    rt_ok=$((rt_ok + 1))
done

SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target aarch64-none examples/std/the-core-stdlib-builds-for-a-target-with-no-os-and-a-run-uses-the-evaluator.sx -o "$work/boot_noos.ll"
[ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/boot_noos.ll"
rt_ok=$((rt_ok + 1))
echo "llvm_parity [sx-boot runtime and emit-ll checks]: ${rt_ok}/${rt_ok} OK"

# Global asm, @section and @align through SX seed SIR -> sx-llvm and through sx-boot, against the SX seed backend.
placement_facts() {
    {
        grep -E '^module asm ' "$1" || true
        grep -E '^@[^ ]+ = .*, section "' "$1" | grep -v '^@llvm\.used ' | grep -oE 'section "[^"]*"' | sed 's/^/global /' || true
        grep -E '^define ' "$1" | sed -E 's/ !dbg ![0-9]+ \{$/ {/' | grep -oE '(section "[^"]*" )?(align [0-9]+ )?\{$' | grep -v '^{$' | sed 's/^/define /' || true
        grep -E '^@llvm\.used = ' "$1" | grep -oE 'ptr @[A-Za-z0-9_.]+' | sed 's/^/used /' || true
    } | LC_ALL=C sort
}
place_ok=0
for spec in \
    "macos|platform/1648-platform-asm-global.sx" \
    "macos|platform/1655-platform-asm-callback-into-sx.sx" \
    "macos|platform/1667-platform-wrapped-global-asm.sx" \
    "x86_64-windows-gnu|concurrency/1810-concurrency-fiber-switch-win64.sx" \
    "x86_64-linux|platform/align-and-section-place-boot-storage-and-code.sx"; do
    IFS='|' read -r p_tgt rel <<< "$spec"
    pid="place_$(printf '%s' "$rel" | tr '/.-' '___')"
    "$SX_BIN" ir --opt 0 --target "$p_tgt" "examples/$rel" > "$work/${pid}.seed.ll"
    "$SX_BIN" ir-bin --target "$p_tgt" "examples/$rel" -o "$work/${pid}.sir" >/dev/null
    "$work/sx-llvm" --target "$p_tgt" "$work/${pid}.sir" -o "$work/${pid}.sx.ll"
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll --target "$p_tgt" "examples/$rel" -o "$work/${pid}.boot.ll"
    want="$(placement_facts "$work/${pid}.seed.ll")"
    if [ -z "$want" ]; then
        echo "FAIL placement/$rel: the SX seed backend emits no module asm, section or align" >&2
        exit 1
    fi
    for side in sx boot; do
        got="$(placement_facts "$work/${pid}.${side}.ll")"
        if [ "$got" != "$want" ]; then
            echo "FAIL placement/$rel: $side module asm, section, align or @llvm.used differ from the SX seed backend" >&2
            diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") >&2 || true
            exit 1
        fi
        p_triple="$(sed -n 's/^target triple = "\(.*\)"$/\1/p' "$work/${pid}.${side}.ll")"
        [ -n "$OPT" ] && "$OPT" --passes=verify -disable-output "$work/${pid}.${side}.ll"
        "$CLANG" -Wno-override-module -target "$p_triple" -O0 -c "$work/${pid}.${side}.ll" -o /dev/null
        "$CLANG" -Wno-override-module -target "$p_triple" -O2 -c "$work/${pid}.${side}.ll" -o /dev/null
    done
    place_ok=$((place_ok + 1))
done

HOST_ARCH="$(uname -m)"
place_runs=()
if [ "$HOST_OS" = "Darwin" ] && [ "$HOST_ARCH" = "arm64" ]; then
    place_runs=(platform/1648-platform-asm-global.sx platform/1655-platform-asm-callback-into-sx.sx platform/1667-platform-wrapped-global-asm.sx)
elif [ "$HOST_OS" = "Linux" ] && [ "$HOST_ARCH" = "x86_64" ]; then
    place_runs=(platform/align-and-section-place-boot-storage-and-code.sx)
fi
for rel in ${place_runs[@]+"${place_runs[@]}"}; do
    pid="place_run_$(printf '%s' "$rel" | tr '/.-' '___')"
    "$SX_BIN" build "examples/$rel" -o "$work/${pid}.seed" >/dev/null
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build --no-cache "examples/$rel" -o "$work/${pid}.boot" >/dev/null
    set +e
    zout="$("$work/${pid}.seed")"
    zrc=$?
    bout="$("$work/${pid}.boot")"
    brc=$?
    set -e
    if [ "$zrc" -ne "$brc" ] || [ "$zout" != "$bout" ]; then
        echo "FAIL placement run/$rel: seed rc=$zrc out=$zout, boot rc=$brc out=$bout" >&2
        exit 1
    fi
    place_ok=$((place_ok + 1))
done

set +e
comptime_asm_out="$(SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll examples/platform/1654-platform-asm-global-comptime-call.sx -o "$work/place_1654.ll" 2>&1)"
comptime_asm_rc=$?
set -e
if [ "$comptime_asm_rc" -eq 0 ] || [[ "$comptime_asm_out" != *'comptime extern call: symbol `my_add` not found via dlsym'* ]]; then
    echo "FAIL placement/1654: sx-boot accepts a @run call of a global asm symbol: rc=$comptime_asm_rc out=$comptime_asm_out" >&2
    exit 1
fi
place_ok=$((place_ok + 1))

# Derive both driver and standalone LLVM diagnostics from the snapshots.
for spec in \
    "macos|examples/diagnostics/an-apple-target-names-a-section-segment-comma-section.sx|line" \
    "|examples/platform/section-item-nothing-exports-or-uses-is-dropped-with-a-warning.sx|excerpt"; do
    IFS='|' read -r d_tgt d_src d_form <<< "$spec"
    d_args=()
    [ -n "$d_tgt" ] && d_args=(--target "$d_tgt")
    expected="${d_src%/*}/expected/$(basename "$d_src" .sx)"
    expected_rc="$(<"$expected.exit")"
    boot_want="$(<"$expected.stderr")"
    if [ "$d_form" = line ]; then
        boot_want="$(awk '/^error: /{msg=$0} /^  --> /{print substr($0,7) ": " msg}' "$expected.stderr")"
    fi
    llvm_want="$(sed -En '/^(error|warning): /{s/^error: //;p;}' "$expected.stderr")"
    boot_rc=0
    llvm_rc=0
    boot_diag="$(SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" emit-ll ${d_args[@]+"${d_args[@]}"} "$d_src" -o "$work/place_diag.ll" 2>&1)" || boot_rc=$?
    "$SX_BIN" ir-bin ${d_args[@]+"${d_args[@]}"} "$d_src" -o "$work/place_diag.sir" >/dev/null
    llvm_diag="$("$work/sx-llvm" ${d_args[@]+"${d_args[@]}"} "$work/place_diag.sir" -o "$work/place_diag.sx.ll" 2>&1)" || llvm_rc=$?
    boot_diag="${boot_diag#sx-boot: }"
    # Serialized SIR names the global and function by their internal symbols.
    llvm_diag="$(printf '%s\n' "${llvm_diag#sx-llvm: }" | sed -E "s/global '__g_([[:alnum:]_]+)_[0-9]+'/global '\1'/; s/function '([[:alnum:]_]+)__[0-9]+'/function '\1'/")"
    if [ "$boot_rc" != "$expected_rc" ] || [ "$boot_diag" != "$boot_want" ]; then
        echo "FAIL placement diagnostics ($d_src): sx-boot rc=$boot_rc expected=$expected_rc" >&2
        diff -u <(printf '%s\n' "$boot_want") <(printf '%s\n' "$boot_diag") >&2 || true
        exit 1
    fi
    if [ "$llvm_rc" != "$expected_rc" ] || [ "$llvm_diag" != "$llvm_want" ]; then
        echo "FAIL placement diagnostics ($d_src): sx-llvm rc=$llvm_rc expected=$expected_rc" >&2
        diff -u <(printf '%s\n' "$llvm_want") <(printf '%s\n' "$llvm_diag") >&2 || true
        exit 1
    fi
    place_ok=$((place_ok + 1))
done
# The native compiler produces Linux ELF files on either host. Check the
# diagnostics without executing a binary built for another architecture.
cat > "$work/place_native.sx" <<'SX'
published : u64 @section(".data.boot") @export("published") = 0x3130544f4f425853;
table : u64 @section(".data.boot") = 0x3230544f4f425853;
exported :: () -> u64 @section(".text.boot") @export("exported") { return table; }
spare : u64 @section(".data.boot") = 11;
main :: () -> i32 {
    q : u8 = 1;
    return xx q;
}
SX
"$SX_BIN" ir --target x86_64-linux "$work/place_native.sx" >/dev/null 2> "$work/place_native_expected.err"
for native_arch in arm64 x86_64; do
    d_src=examples/platform/section-item-nothing-exports-or-uses-is-dropped-with-a-warning.sx
    want_err="examples/platform/expected/$(basename "$d_src" .sx).stderr"
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" run --arch "$native_arch" --compile-only "$d_src" 2> "$work/place_native.err"
    diff -u "$want_err" "$work/place_native.err"
    SX_STDLIB_PATH="$ROOT/library" "$work/sx-boot" build-native --arch "$native_arch" "$work/place_native.sx" -o "$work/place_native" 2> "$work/place_native.err"
    diff -u "$work/place_native_expected.err" "$work/place_native.err"
    # Both little-endian u64 values survive, one through its export and one
    # through the exported function that reads it.
    for marker in SXBOOT01 SXBOOT02; do
        if ! LC_ALL=C grep -aFq "$marker" "$work/place_native"; then
            echo "FAIL placement/$native_arch: missing $marker in native ELF" >&2
            exit 1
        fi
    done
    place_ok=$((place_ok + 1))
done
echo "llvm_parity [global asm, @section and @align]: ${place_ok}/${place_ok} OK"
