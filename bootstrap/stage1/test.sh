#!/usr/bin/env bash
# End-to-end Stage 0 -> Stage 1 verification:
#   audit_hex0.sh -> hex0 -> hex2 -> k0 -> sx1 -> compile/run stage1/tests/*.sx
# Verifies boot_lint --mini, static linking, negative rejection checks, and
# byte-for-byte exit code and stdout parity against the production sx compiler.
set -euo pipefail
source "$(dirname "$0")/../../scripts/no_crash_reports.sh"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S1="$ROOT/bootstrap/stage1"
SX_BIN="${SX_BIN:-$ROOT/bin/sx}"
ARM64_VM="${STAGE1_ARM64_VM:-${STAGE0_ARM64_VM:-sx-bench-mac}}"
X86_VM="${STAGE1_X86_VM:-${STAGE0_X86_VM:-sx-x86}}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sx_stage1_test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Enforce SX-Mini compliance on every Stage 1 SX-Tiny test.
"$SX_BIN" build --opt 2 "$ROOT/compiler/boot_lint.sx" -o "$TMP/boot_lint" >/dev/null
"$TMP/boot_lint" --mini "$S1"/tests/*.sx
echo "stage1: boot_lint --mini OK"

# Collect production sx oracle outputs.
TESTS=()
for t in "$S1"/tests/0[1-8]_*.sx; do
    base="$(basename "$t" .sx)"
    if [ "$base" = "07_helper" ] || [ "$base" = "07_start" ]; then continue; fi
    TESTS+=("$base")
    "$SX_BIN" build "$t" -o "$TMP/ref_$base" >/dev/null
    mkdir -p "$TMP/ref_run/$base"
    set +e
    (cd "$TMP/ref_run/$base" && "$TMP/ref_$base") >"$TMP/ref_${base}.out"
    rc=$?
    set -e
    echo "$rc" >"$TMP/ref_${base}.rc"
done

run_arch_script() {
    cat <<'EOS'
set -euo pipefail
ARCH="$1"
WORK="$(mktemp -d /tmp/sx_s1_run.XXXXXX)"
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

for bin in hex0 hex2 k0 sx1; do
    info="$(file -b "$WORK/$bin")"
    case "$info" in
        *"statically linked"*) ;;
        *) echo "FAIL: $ARCH/$bin is not statically linked: $info" >&2; exit 1 ;;
    esac
done

# Invalid and unsupported constructs exit non-zero.
for bad in \
    'main :: () -> i64 { x : MissingType = 0; return x; }' \
    'f :: (a: i64, b: i64) -> i64 { return a + b; } main :: () -> i64 { return f(1); }' \
    'main :: () -> i64 { break; return 0; }' \
    'S :: struct { a: i64 = 5; } main :: () -> i64 { s : S = .{}; return s.a; }' \
    'S :: struct { a: i64 = 0; b: i64 = 0; } g :: (s: S) -> i64 { return s.b; } main :: () -> i64 { s : S = .{}; s.b = 7; return g(s); }' \
    'S :: struct { a: i64 = 0; } f :: () -> S { s : S = .{}; return s; } main :: () -> i64 { s : S = f(); return s.a; }'
do
    set +e
    printf '%s\n' "$bad" | "$WORK/sx1" > "$WORK/bad.elf"
    brc=$?
    set -e
    if [ "$brc" -eq 0 ]; then
        echo "FAIL: $ARCH/sx1 accepted invalid program: $bad" >&2
        exit 1
    fi
done

echo "CHAIN $ARCH hex0=$(wc -c < "$WORK/hex0" | tr -d ' ') hex2=$(wc -c < "$WORK/hex2" | tr -d ' ') k0=$(wc -c < "$WORK/k0" | tr -d ' ') sx1=$(wc -c < "$WORK/sx1" | tr -d ' ')"

mkdir -p "$WORK/out" "$WORK/run"
NAMES=()
for t in stage1/tests/0[1-8]_*.sx; do
    base="$(basename "$t" .sx)"
    if [ "$base" = "07_helper" ] || [ "$base" = "07_start" ]; then continue; fi
    NAMES+=("${base}.out" "${base}.rc")
    (cd stage1/tests && "$WORK/sx1" < "$(basename "$t")") > "$WORK/out/$base"
    chmod +x "$WORK/out/$base"
    info="$(file -b "$WORK/out/$base")"
    case "$info" in
        *"statically linked"*) ;;
        *) echo "FAIL: $ARCH/$base is not statically linked: $info" >&2; exit 1 ;;
    esac
    mkdir -p "$WORK/run/$base"
    set +e
    (cd "$WORK/run/$base" && "$WORK/out/$base") > "$WORK/out/${base}.out"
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

if [ -n "${STAGE1_ARCHS:-}" ]; then
    ARCHS=($STAGE1_ARCHS)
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
