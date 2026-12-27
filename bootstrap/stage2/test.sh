#!/usr/bin/env bash
# End-to-end Stage 0 -> Stage 1 -> Stage 2 verification:
#   audit_hex0.sh -> hex0 -> hex2 -> k0 -> sx1 -> sx2 -> compile/run stage2/tests/*.sx
# Verifies boot_lint --mini, static linking, sx2 self-compilation fixed point,
# negative rejection checks, and byte-for-byte exit code and stdout parity
# against the production sx compiler.
set -euo pipefail
source "$(dirname "$0")/../../scripts/no_crash_reports.sh"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S2="$ROOT/bootstrap/stage2"
SX_BIN="${SX_BIN:-$ROOT/bin/sx}"
ARM64_VM="${STAGE2_ARM64_VM:-${STAGE1_ARM64_VM:-${STAGE0_ARM64_VM:-sx-bench-mac}}}"
X86_VM="${STAGE2_X86_VM:-${STAGE1_X86_VM:-${STAGE0_X86_VM:-sx-x86}}}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sx_stage2_test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Enforce SX-Mini compliance on sx-2 sources (excluding rt.sx) and all tests.
"$SX_BIN" build --opt 2 "$ROOT/compiler/boot_lint.sx" -o "$TMP/boot_lint" >/dev/null
S2_SRCS=()
for f in "$S2"/*.sx; do
    if [ "$(basename "$f")" = "rt.sx" ]; then continue; fi
    S2_SRCS+=("$f")
done
"$TMP/boot_lint" --mini "${S2_SRCS[@]}" "$S2"/tests/*.sx
echo "stage2: boot_lint --mini OK"

# Verify production sx compiles both Stage 2 entry points.
"$SX_BIN" build --opt 2 "$S2/sx2_arm64.sx" -o "$TMP/sx2_host_arm64" >/dev/null
"$SX_BIN" build --opt 2 "$S2/sx2_x86_64.sx" -o "$TMP/sx2_host_x86_64" >/dev/null
echo "stage2: production sx build of sx2 OK"

# Collect production sx oracle outputs.
TESTS=()
for t in "$S2"/tests/[0-9][0-9]_*.sx; do
    base="$(basename "$t" .sx)"
    if [ "$base" = "09_lib" ]; then continue; fi
    TESTS+=("$base")
    "$SX_BIN" build "$t" -o "$TMP/ref_$base" >/dev/null
    mkdir -p "$TMP/ref_run/$base"
    set +e
    if [ "$base" = "07_cli_args" ]; then
        (cd "$TMP/ref_run/$base" && "$TMP/ref_$base" alpha beta 123) >"$TMP/ref_${base}.out"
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
WORK="$(mktemp -d /tmp/sx_s2_run.XXXXXX)"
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

# Verify sx-2 self-compiles to a bit-identical fixed point.
(cd stage2 && "$WORK/sx2" < "sx2_${ARCH}.sx") > "$WORK/sx2_self"
chmod +x "$WORK/sx2_self"
(cd stage2 && "$WORK/sx2_self" < "sx2_${ARCH}.sx") > "$WORK/sx2_self2"
cmp "$WORK/sx2_self" "$WORK/sx2_self2"

for bin in hex0 hex2 k0 sx1 sx2 sx2_self; do
    info="$(file -b "$WORK/$bin")"
    case "$info" in
        *"statically linked"*) ;;
        *) echo "FAIL: $ARCH/$bin is not statically linked: $info" >&2; exit 1 ;;
    esac
done

# Invalid and unsupported constructs must exit non-zero.
for bad in \
    'main :: () -> i64 { x : MissingType = 0; return x; }' \
    'main :: () -> i64 { return unknown_var; }' \
    'f :: (a: i64, b: i64) -> i64 { return a + b; } main :: () -> i64 { return f(1); }' \
    'main :: () -> i64 { break; return 0; }' \
    'main :: () -> i64 { continue; return 0; }' \
    'S :: struct { a: i64 = 0; } main :: () -> i64 { s : S = .{}; return s.missing; }' \
    'S :: struct { a: i64 = 0; } main :: () -> i64 { s : S = .{}; return s.nope(); }' \
    'S :: struct { a: i64 = 0; } main :: () -> i64 { s : S = .{ bad = 1 }; return s.a; }' \
    'main :: () -> i64 { x : i64 = 1; return x.*; }' \
    'main :: () -> i64 { x : i64 = 1; return x[0]; }' \
    'main :: () -> i64 { x : i64 = 1; p : *i64 = *x; s := p[0..]; return s.len; }' \
    'S :: struct { a: i64 = 0; } main :: () -> i64 { a : S = .{}; b : S = .{}; a += b; return 0; }' \
    'main :: () -> i64 { x := .{ a = 1 }; return 0; }' \
    'A :: struct { b: B; } B :: struct { a: A; } main :: () -> i64 { return 0; }' \
    'f :: () { return 1; } main :: () -> i64 { f(); return 0; }' \
    'S :: struct { a: i64 = 0; } main :: () -> i64 { a : S = .{}; b : S = .{}; c := a + b; return 0; }' \
    'S :: struct { a: i64 = 0; } main :: () -> i64 { s : S = .{}; if s { return 1; } return 0; }' \
    'f :: () -> i64 { return 1; } f :: () -> i64 { return 2; } main :: () -> i64 { return f(); }'
do
    set +e
    printf '%s\n' "$bad" | "$WORK/sx2" > "$WORK/bad.elf" 2>/dev/null
    brc=$?
    set -e
    if [ "$brc" -eq 0 ]; then
        echo "FAIL: $ARCH/sx2 accepted invalid program: $bad" >&2
        exit 1
    fi
done

echo "CHAIN $ARCH hex0=$(wc -c < "$WORK/hex0" | tr -d ' ') hex2=$(wc -c < "$WORK/hex2" | tr -d ' ') k0=$(wc -c < "$WORK/k0" | tr -d ' ') sx1=$(wc -c < "$WORK/sx1" | tr -d ' ') sx2=$(wc -c < "$WORK/sx2" | tr -d ' ') sx2_self=$(wc -c < "$WORK/sx2_self" | tr -d ' ')"

mkdir -p "$WORK/out" "$WORK/run"
NAMES=()
for t in stage2/tests/[0-9][0-9]_*.sx; do
    base="$(basename "$t" .sx)"
    if [ "$base" = "09_lib" ]; then continue; fi
    NAMES+=("${base}.out" "${base}.rc")
    (cd stage2/tests && "$WORK/sx2" < "$(basename "$t")") > "$WORK/out/$base"
    chmod +x "$WORK/out/$base"
    info="$(file -b "$WORK/out/$base")"
    case "$info" in
        *"statically linked"*) ;;
        *) echo "FAIL: $ARCH/$base is not statically linked: $info" >&2; exit 1 ;;
    esac
    mkdir -p "$WORK/run/$base"
    set +e
    if [ "$base" = "07_cli_args" ]; then
        (cd "$WORK/run/$base" && "$WORK/out/$base" alpha beta 123) > "$WORK/out/${base}.out"
    else
        (cd "$WORK/run/$base" && "$WORK/out/$base") > "$WORK/out/${base}.out"
    fi
    rc=$?
    set -e
    echo "$rc" > "$WORK/out/${base}.rc"
done

tar -cf - -C "$WORK/out" "${NAMES[@]}"
EOS
}

verify_arch() {
    local arch="$1" mode="$2" vm="$3"
    local script
    script="$(run_arch_script)"

    mkdir -p "$TMP/res_$arch"
    if [ "$mode" = "local" ]; then
        COPYFILE_DISABLE=1 tar -cf - -C "$ROOT" bootstrap \
            | bash -c "$script" _ "$arch" \
            > "$TMP/res_${arch}.stream"
    else
        if ! COPYFILE_DISABLE=1 tar -cf - -C "$ROOT" bootstrap \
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
    echo "PASS [$arch]: $pass/$total tests match sx ($chain_line)"
}

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"

if [ -n "${STAGE2_ARCHS:-}" ]; then
    ARCHS=($STAGE2_ARCHS)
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
