#!/usr/bin/env bash
# End-to-end Stage 0 -> Stage 1 -> Stage 2 -> Stage 3 verification:
#   audit_hex0.sh -> hex0 -> hex2 -> k0 -> sx1 -> sx2 -> sx3
# Verifies boot_lint compliance, static linking, sx3 self-compilation fixed point,
# negative rejection checks, byte-for-byte parity on all SX-Boot tests against
# production sx, and compiling/running unmodified boot_lint, sx-parse, and sx-native.
set -euo pipefail
source "$(dirname "$0")/../../scripts/no_crash_reports.sh"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S3="$ROOT/bootstrap/stage3"
SX_BIN="${SX_BIN:-${SX:-$ROOT/bin/sx}}"
ARM64_VM="${STAGE3_ARM64_VM:-${STAGE2_ARM64_VM:-${STAGE1_ARM64_VM:-${STAGE0_ARM64_VM:-sx-bench-mac}}}}"
X86_VM="${STAGE3_X86_VM:-${STAGE2_X86_VM:-${STAGE1_X86_VM:-${STAGE0_X86_VM:-sx-x86}}}}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sx_stage3_test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Enforce SX-Mini compliance on sx-3 sources and SX-Boot compliance on std_boot and tests.
"$SX_BIN" build --opt 2 "$ROOT/compiler/boot_lint.sx" -o "$TMP/boot_lint" >/dev/null
S3_SRCS=()
for f in "$S3"/*.sx; do
    if [ "$(basename "$f")" = "std_boot.sx" ]; then continue; fi
    S3_SRCS+=("$f")
done
"$TMP/boot_lint" --mini "${S3_SRCS[@]}"
"$TMP/boot_lint" --boot "$S3/std_boot.sx" "$S3"/tests/*.sx
echo "stage3: boot_lint (--mini on sx3, --boot on std_boot & tests) OK"

# Verify production sx compiles both Stage 3 entry points.
"$SX_BIN" build --opt 2 "$S3/sx3_arm64.sx" -o "$TMP/sx3_host_arm64" >/dev/null
"$SX_BIN" build --opt 2 "$S3/sx3_x86_64.sx" -o "$TMP/sx3_host_x86_64" >/dev/null
echo "stage3: production sx build of sx3 OK"

# Prepare deterministic violating fixture for boot_lint parity.
cat > "$TMP/lint_bad.sx" <<'EOF'
@import "modules/std.sx";
Foo :: interface { bar :: () -> i64; }
x :: @run { 1 };
EOF

# Collect production sx oracle outputs for boot_lint, sx-parse, and sx-native.
(cd "$ROOT" && "$TMP/boot_lint" compiler/boot_lint.sx compiler/backend/native/*.sx) >"$TMP/ref_lint_pass.out"
echo "$?" >"$TMP/ref_lint_pass.rc"
set +e
(cd "$TMP" && "$TMP/boot_lint" lint_bad.sx) >"$TMP/ref_lint_bad.out"
echo "$?" >"$TMP/ref_lint_bad.rc"
set -e

"$SX_BIN" build --opt 2 "$ROOT/compiler/frontend/main.sx" -o "$TMP/ref_sx_parse" >/dev/null
"$SX_BIN" build --opt 2 "$ROOT/compiler/backend/native/main.sx" -o "$TMP/ref_sx_native" >/dev/null
(cd "$ROOT" && "$TMP/ref_sx_parse" --dump-ast compiler/boot_lint.sx) >"$TMP/ref_parse_ast.out"
echo "$?" >"$TMP/ref_parse_ast.rc"
(cd "$ROOT" && "$TMP/ref_sx_parse" --dump-tokens compiler/boot_lint.sx) >"$TMP/ref_parse_toks.out"
echo "$?" >"$TMP/ref_parse_toks.rc"
mkdir -p "$TMP/sir"

# Collect production sx oracle outputs for all Stage 3 SX-Boot tests.
TESTS=()
for t in "$S3"/tests/[0-9][0-9]_*.sx; do
    base="$(basename "$t" .sx)"
    TESTS+=("$base")
    "$SX_BIN" build "$t" -o "$TMP/ref_$base" >/dev/null
    mkdir -p "$TMP/ref_run/$base"
    set +e
    if [ "$base" = "10_cli_args" ]; then
        (cd "$TMP/ref_run/$base" && "$TMP/ref_$base" --mode fast input.sx --verbose) >"$TMP/ref_${base}.out"
    else
        (cd "$TMP/ref_run/$base" && "$TMP/ref_$base") >"$TMP/ref_${base}.out"
    fi
    rc=$?
    set -e
    echo "$rc" >"$TMP/ref_${base}.rc"
done

run_arch_script() {
    cat <<'EOS'
set -euo pipefail
ARCH="$1"
WORK="$(mktemp -d /tmp/sx_s3_run.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
tar -xf - -C "$WORK"
cd "$WORK/bootstrap"

sh stage0/audit_hex0.sh "stage0/$ARCH/hex0.hex" "$WORK/hex0"
chmod +x "$WORK/hex0"
"$WORK/hex0" < "stage0/$ARCH/hex0.hex" > "$WORK/hex0_self"
cmp "$WORK/hex0" "$WORK/hex0_self"

"$WORK/hex0" < "stage0/$ARCH/hex2.hex0" > "$WORK/hex2"
chmod +x "$WORK/hex2"
"$WORK/hex2" < "stage0/$ARCH/k0.hex2" > "$WORK/k0"
chmod +x "$WORK/k0"
cat stage1/sx1_common.sx0 "stage1/emit_${ARCH}.sx0" | "$WORK/k0" > "$WORK/sx1"
chmod +x "$WORK/sx1"
(cd stage2 && "$WORK/sx1" < "sx2_${ARCH}.sx") > "$WORK/sx2"
chmod +x "$WORK/sx2"
(cd stage3 && "$WORK/sx2" < "sx3_${ARCH}.sx") > "$WORK/sx3"
chmod +x "$WORK/sx3"

# Verify sx-3 self-compiles to a bit-identical fixed point.
(cd stage3 && "$WORK/sx3" "sx3_${ARCH}.sx" -o "$WORK/sx3_self")
chmod +x "$WORK/sx3_self"
(cd stage3 && "$WORK/sx3_self" "sx3_${ARCH}.sx" -o "$WORK/sx3_self2")
cmp "$WORK/sx3_self" "$WORK/sx3_self2"

for bin in hex0 hex2 k0 sx1 sx2 sx3 sx3_self; do
    info="$(file -b "$WORK/$bin")"
    case "$info" in
        *"statically linked"*) ;;
        *) echo "FAIL: $ARCH/$bin is not statically linked: $info" >&2; exit 1 ;;
    esac
done

# Verify target-specific @host.os == .linux and @host.arch match this arch.
WANT_ARCH="aarch64"
if [ "$ARCH" = "x86_64" ]; then WANT_ARCH="x86_64"; fi
cat > "$WORK/host_check.sx" <<EOF
@import "modules/std.sx";
main :: () {
    osStr := inline match @host.os {
        case .linux: "linux";
        else: "other";
    };
    archStr := inline match @host.arch {
        case .aarch64: "aarch64";
        case .x86_64: "x86_64";
        else: "other";
    };
    print("{} {}\\n", osStr, archStr);
}
EOF
(cd "$WORK" && "$WORK/sx3" "$WORK/host_check.sx" -o "$WORK/host_check")
chmod +x "$WORK/host_check"
got_host="$("$WORK/host_check")"
if [ "$got_host" != "linux $WANT_ARCH" ]; then
    echo "FAIL: $ARCH @host mismatch: got '$got_host', want 'linux $WANT_ARCH'" >&2
    exit 1
fi

# Invalid and unsupported constructs must exit non-zero.
for bad in \
    'main :: () -> i64 { x : MissingType = 0; return x; }' \
    'main :: () -> i64 { return unknown_var; }' \
    'f :: (a: i64, b: i64) -> i64 { return a + b; } main :: () -> i64 { return f(1); }' \
    'main :: () -> i64 { x : i64 = 1; return x?!; }' \
    'main :: () -> i64 { x : ?i64 = 1; return x + 2; }' \
    'M :: enum { a; b; } main :: () -> i64 { m := M.a; return match m { case .a: 1; }; }' \
    'M :: enum { a; b; } main :: () -> i64 { m := M.a; match m { case .bogus: {} } return 0; }' \
    'M :: enum { a; b: i64; } main :: () -> i64 { m : M = .a; match m { case .a: |v| {} case .b: {} } return 0; }' \
    'E :: error { Bad; } main :: () -> i64 { raise E.Bad; }' \
    'E :: error { Bad; } f :: () -> !E { raise .Bad; } main :: () -> i64 { try f(); return 0; }' \
    'B :: struct ($T: Type) { v: T; } main :: () -> i64 { x : B(i64, i64) = .{}; return 0; }' \
    'id :: (x: $T) -> T { return x; } main :: () -> i64 { return id(1, 2); }' \
    'main :: () -> i64 { x : i64 = 1; return x ?? 2; }' \
    'main :: () -> i64 { x : i64 = 1; return x catch 2; }' \
    'main :: () -> i64 { x : i64 = 1; return try x; }' \
    'main :: () -> i64 { x := @run { 1 }; return x; }' \
    'main :: () -> i64 { x := @typeInfo(i64); return 0; }' \
    'A :: struct { b: B; } B :: struct { a: A; } main :: () -> i64 { return 0; }' \
    'main :: () -> i64 { break; return 0; }' \
    'main :: () { a : [2]i64 = .[1, 2]; for x, i in a { } }' \
    'main :: () -> i64 { t := .{ 10, 20 }; return t.0; }' \
    'main :: () -> i64 { return { if true then 1 }; }' \
    'mv :: () -> ?u32 { return 9; } main :: () -> i64 { v : u32 = 2; x := if v > 1 then v else mv(); return 0; }' \
    'mv :: () -> ?u32 { return 9; } main :: () -> i64 { v : u32 = 2; x := if v > 1 then v else if v > 0 then mv() else v; return 0; }'
do
    set +e
    printf '%s\n' "$bad" | "$WORK/sx3" > "$WORK/bad.elf" 2>/dev/null
    brc=$?
    set -e
    if [ "$brc" -eq 0 ]; then
        echo "FAIL: $ARCH/sx3 accepted invalid program: $bad" >&2
        exit 1
    fi
done

mkdir -p "$WORK/out" "$WORK/run"
NAMES=()
for t in stage3/tests/[0-9][0-9]_*.sx; do
    base="$(basename "$t" .sx)"
    NAMES+=("${base}.out" "${base}.rc")
    (cd "$WORK" && "$WORK/sx3" "bootstrap/$t" -o "$WORK/out/$base")
    chmod +x "$WORK/out/$base"
    info="$(file -b "$WORK/out/$base")"
    case "$info" in
        *"statically linked"*) ;;
        *) echo "FAIL: $ARCH/$base is not statically linked: $info" >&2; exit 1 ;;
    esac
    mkdir -p "$WORK/run/$base"
    set +e
    if [ "$base" = "10_cli_args" ]; then
        (cd "$WORK/run/$base" && "$WORK/out/$base" --mode fast input.sx --verbose) > "$WORK/out/${base}.out"
    else
        (cd "$WORK/run/$base" && "$WORK/out/$base") > "$WORK/out/${base}.out"
    fi
    rc=$?
    set -e
    echo "$rc" > "$WORK/out/${base}.rc"
done

# Compile and run the real unmodified compiler/boot_lint.sx with sx3.
(cd "$WORK" && "$WORK/sx3" compiler/boot_lint.sx -o "$WORK/boot_lint_sx3")
chmod +x "$WORK/boot_lint_sx3"
info="$(file -b "$WORK/boot_lint_sx3")"
case "$info" in
    *"statically linked"*) ;;
    *) echo "FAIL: $ARCH/boot_lint_sx3 is not statically linked: $info" >&2; exit 1 ;;
esac

NAMES+=("lint_pass.out" "lint_pass.rc" "lint_bad.out" "lint_bad.rc")
set +e
(cd "$WORK" && "$WORK/boot_lint_sx3" compiler/boot_lint.sx compiler/backend/native/*.sx) > "$WORK/out/lint_pass.out"
echo "$?" > "$WORK/out/lint_pass.rc"
set -e

mkdir -p "$WORK/lint_tmp"
cat > "$WORK/lint_tmp/lint_bad.sx" <<'EOF'
@import "modules/std.sx";
Foo :: interface { bar :: () -> i64; }
x :: @run { 1 };
EOF
set +e
(cd "$WORK/lint_tmp" && "$WORK/boot_lint_sx3" lint_bad.sx) > "$WORK/out/lint_bad.out"
echo "$?" > "$WORK/out/lint_bad.rc"
set -e

# Compile and run unmodified compiler/frontend/main.sx (sx-parse) with sx3.
(cd "$WORK" && "$WORK/sx3" compiler/frontend/main.sx -o "$WORK/sx-parse_sx3")
chmod +x "$WORK/sx-parse_sx3"
info="$(file -b "$WORK/sx-parse_sx3")"
case "$info" in
    *"statically linked"*) ;;
    *) echo "FAIL: $ARCH/sx-parse_sx3 is not statically linked: $info" >&2; exit 1 ;;
esac

NAMES+=("parse_ast.out" "parse_ast.rc" "parse_toks.out" "parse_toks.rc" "parse_check.rc")
set +e
(cd "$WORK" && "$WORK/sx-parse_sx3" --dump-ast compiler/boot_lint.sx) > "$WORK/out/parse_ast.out"
echo "$?" > "$WORK/out/parse_ast.rc"
(cd "$WORK" && "$WORK/sx-parse_sx3" --dump-tokens compiler/boot_lint.sx) > "$WORK/out/parse_toks.out"
echo "$?" > "$WORK/out/parse_toks.rc"
(cd "$WORK" && "$WORK/sx-parse_sx3" --check compiler/frontend/*.sx compiler/backend/native/*.sx) >/dev/null
echo "$?" > "$WORK/out/parse_check.rc"
set -e

# Compile and run unmodified compiler/backend/native/main.sx (sx-native) with sx3.
(cd "$WORK" && "$WORK/sx3" compiler/backend/native/main.sx -o "$WORK/sx-native_sx3")
chmod +x "$WORK/sx-native_sx3"
info="$(file -b "$WORK/sx-native_sx3")"
case "$info" in
    *"statically linked"*) ;;
    *) echo "FAIL: $ARCH/sx-native_sx3 is not statically linked: $info" >&2; exit 1 ;;
esac

(cd "$WORK" && "$WORK/sx-native_sx3" --arch "$ARCH" "sir/boot_lint.${ARCH}.sir" -o "$WORK/out/boot_lint_native.elf")
chmod +x "$WORK/out/boot_lint_native.elf"
info="$(file -b "$WORK/out/boot_lint_native.elf")"
case "$info" in
    *"statically linked"*) ;;
    *) echo "FAIL: $ARCH/boot_lint_native.elf is not statically linked: $info" >&2; exit 1 ;;
esac

NAMES+=("boot_lint_native.elf" "native_run.out" "native_run.rc")
set +e
(cd "$WORK" && "$WORK/out/boot_lint_native.elf" compiler/boot_lint.sx compiler/backend/native/*.sx) > "$WORK/out/native_run.out"
echo "$?" > "$WORK/out/native_run.rc"
set -e

echo "CHAIN $ARCH hex0=$(wc -c < "$WORK/hex0" | tr -d ' ') hex2=$(wc -c < "$WORK/hex2" | tr -d ' ') k0=$(wc -c < "$WORK/k0" | tr -d ' ') sx1=$(wc -c < "$WORK/sx1" | tr -d ' ') sx2=$(wc -c < "$WORK/sx2" | tr -d ' ') sx3=$(wc -c < "$WORK/sx3" | tr -d ' ') sx3_self=$(wc -c < "$WORK/sx3_self" | tr -d ' ') sx_parse=$(wc -c < "$WORK/sx-parse_sx3" | tr -d ' ') sx_native=$(wc -c < "$WORK/sx-native_sx3" | tr -d ' ')"
tar -cf - -C "$WORK/out" "${NAMES[@]}"
EOS
}

verify_arch() {
    local arch="$1" mode="$2" vm="$3"
    local triple="aarch64-linux-musl"
    if [ "$arch" = "x86_64" ]; then triple="x86_64-linux-musl"; fi

    "$SX_BIN" ir-bin --backend native --target "$triple" "$ROOT/compiler/boot_lint.sx" -o "$TMP/sir/boot_lint.${arch}.sir"
    "$TMP/ref_sx_native" --arch "$arch" "$TMP/sir/boot_lint.${arch}.sir" -o "$TMP/ref_native_${arch}.elf"

    local script
    script="$(run_arch_script)"

    mkdir -p "$TMP/res_$arch"
    if [ "$mode" = "local" ]; then
        COPYFILE_DISABLE=1 tar -cf - -C "$ROOT" bootstrap compiler -C "$TMP" sir \
            | bash -c "$script" _ "$arch" \
            > "$TMP/res_${arch}.stream"
    else
        if ! COPYFILE_DISABLE=1 tar -cf - -C "$ROOT" bootstrap compiler -C "$TMP" sir \
            | limactl shell "$vm" bash -c "$script" _ "$arch" \
            > "$TMP/res_${arch}.stream" 2>"$TMP/res_${arch}.err"; then
            cat "$TMP/res_${arch}.err" >&2
            return 1
        fi
    fi

    local chain_line
    chain_line="$(head -n 1 "$TMP/res_${arch}.stream")"
    tail -n +2 "$TMP/res_${arch}.stream" | tar -xf - -C "$TMP/res_$arch"

    local pass=0
    local total=${#TESTS[@]}
    for base in "${TESTS[@]}"; do
        local ref_rc got_rc
        ref_rc="$(cat "$TMP/ref_${base}.rc")"
        got_rc="$(cat "$TMP/res_${arch}/${base}.rc")"
        if [ "$ref_rc" != "$got_rc" ]; then
            echo "FAIL [$arch/$base]: exit $got_rc != ref $ref_rc" >&2
            return 1
        fi
        if ! cmp -s "$TMP/ref_${base}.out" "$TMP/res_${arch}/${base}.out"; then
            echo "FAIL [$arch/$base]: stdout differs from production sx" >&2
            diff -u "$TMP/ref_${base}.out" "$TMP/res_${arch}/${base}.out" >&2 || true
            return 1
        fi
        pass=$((pass + 1))
    done

    for lcase in lint_pass lint_bad; do
        local ref_rc got_rc
        ref_rc="$(cat "$TMP/ref_${lcase}.rc")"
        got_rc="$(cat "$TMP/res_${arch}/${lcase}.rc")"
        if [ "$ref_rc" != "$got_rc" ]; then
            echo "FAIL [$arch/boot_lint:$lcase]: exit $got_rc != ref $ref_rc" >&2
            return 1
        fi
        if ! cmp -s "$TMP/ref_${lcase}.out" "$TMP/res_${arch}/${lcase}.out"; then
            echo "FAIL [$arch/boot_lint:$lcase]: stdout differs from production sx" >&2
            diff -u "$TMP/ref_${lcase}.out" "$TMP/res_${arch}/${lcase}.out" >&2 || true
            return 1
        fi
    done

    for pcase in parse_ast parse_toks; do
        local ref_rc got_rc
        ref_rc="$(cat "$TMP/ref_${pcase}.rc")"
        got_rc="$(cat "$TMP/res_${arch}/${pcase}.rc")"
        if [ "$ref_rc" != "$got_rc" ]; then
            echo "FAIL [$arch/sx-parse:$pcase]: exit $got_rc != ref $ref_rc" >&2
            return 1
        fi
        if ! cmp -s "$TMP/ref_${pcase}.out" "$TMP/res_${arch}/${pcase}.out"; then
            echo "FAIL [$arch/sx-parse:$pcase]: stdout differs from production sx-parse" >&2
            diff -u "$TMP/ref_${pcase}.out" "$TMP/res_${arch}/${pcase}.out" | head -n 40 >&2 || true
            return 1
        fi
    done

    local check_rc
    check_rc="$(cat "$TMP/res_${arch}/parse_check.rc")"
    if [ "$check_rc" != "0" ]; then
        echo "FAIL [$arch/sx-parse:check]: exited $check_rc (expected 0)" >&2
        return 1
    fi

    if ! cmp -s "$TMP/ref_native_${arch}.elf" "$TMP/res_${arch}/boot_lint_native.elf"; then
        echo "FAIL [$arch/sx-native]: emitted ELF64 differs from production sx-native" >&2
        return 1
    fi

    local nref_rc ngot_rc
    nref_rc="$(cat "$TMP/ref_lint_pass.rc")"
    ngot_rc="$(cat "$TMP/res_${arch}/native_run.rc")"
    if [ "$nref_rc" != "$ngot_rc" ]; then
        echo "FAIL [$arch/sx-native:run]: exit $ngot_rc != ref $nref_rc" >&2
        return 1
    fi
    if ! cmp -s "$TMP/ref_lint_pass.out" "$TMP/res_${arch}/native_run.out"; then
        echo "FAIL [$arch/sx-native:run]: stdout differs from production boot_lint" >&2
        diff -u "$TMP/ref_lint_pass.out" "$TMP/res_${arch}/native_run.out" >&2 || true
        return 1
    fi

    echo "PASS [$arch]: $pass/$total tests + boot_lint + sx-parse + sx-native match sx ($chain_line)"
}

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"

if [ -n "${STAGE3_ARCHS:-}" ]; then
    ARCHS=($STAGE3_ARCHS)
elif [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_ARCH" in
        x86_64|amd64)  ARCHS=(x86_64) ;;
        aarch64|arm64) ARCHS=(arm64) ;;
        *) echo "Unsupported Linux arch: $HOST_ARCH" >&2; exit 1 ;;
    esac
else
    ARCHS=(arm64 x86_64)
fi

for arch in "${ARCHS[@]}"; do
    if [ "$HOST_OS" = "Linux" ]; then
        verify_arch "$arch" local ""
    elif [ "$arch" = "arm64" ]; then
        verify_arch arm64 vm "$ARM64_VM"
    else
        verify_arch x86_64 vm "$X86_VM"
    fi
done
