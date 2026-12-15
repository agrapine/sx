#!/usr/bin/env bash
# Full-source zero-Zig bootstrap and diverse double-compiling verification:
#   audit_hex0.sh -> hex0 -> hex2 -> k0 -> sx1 -> sx2 -> sx3
#   -> sx_boot_from_sx3 -> sx_self1 == sx_self2 == sx_gen_from_zig
#
# Usage:
#   [SX_BIN=/path/to/sx] [FULL_CHAIN_ARCHS="arm64 x86_64"] bash bootstrap/verify_full_chain.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SX_BIN="${SX_BIN:-${SX:-$ROOT/zig-out/bin/sx}}"
if [ ! -f "$SX_BIN" ] || [ ! -x "$SX_BIN" ]; then
    echo "verify_full_chain: SX_BIN is not an executable file: $SX_BIN" >&2
    exit 1
fi

ARM64_VM="${FULL_CHAIN_ARM64_VM:-${STAGE3_ARM64_VM:-sx-bench-mac}}"
X86_VM="${FULL_CHAIN_X86_VM:-${STAGE3_X86_VM:-sx-x86}}"

export SX_STDLIB_PATH="$ROOT/library"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sx_full_chain.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

assert_static_elf() {
    local path="$1" label="$2"
    local info
    info="$(file -b "$path")"
    case "$info" in
        *"ELF 64-bit"*"statically linked"*) ;;
        *) echo "FAIL [$label]: expected statically linked ELF64, got: $info" >&2; exit 1 ;;
    esac
}

# Enforce SX-Mini on stage3 compiler sources and SX-Boot on std_boot and compiler/.
"$SX_BIN" build "$ROOT/compiler/boot_lint.sx" -o "$TMP/prod_boot_lint" >/dev/null
S3_MINI_SRCS=()
for f in "$ROOT"/bootstrap/stage3/*.sx; do
    if [ "$(basename "$f")" = "std_boot.sx" ]; then continue; fi
    S3_MINI_SRCS+=("$f")
done
"$TMP/prod_boot_lint" --mini "${S3_MINI_SRCS[@]}"
"$TMP/prod_boot_lint" --boot "$ROOT/bootstrap/stage3/std_boot.sx"
COMPILER_FILES=()
while IFS= read -r f; do
    COMPILER_FILES+=("$f")
done < <(cd "$ROOT" && find compiler -name '*.sx' | sort)
(cd "$ROOT" && "$TMP/prod_boot_lint" --boot "${COMPILER_FILES[@]}")
echo "full_chain: boot_lint OK (stage3 --mini, std_boot + ${#COMPILER_FILES[@]} compiler/*.sx --boot)"

# Build production Zig-compiled sx_gen0 oracle and smoke test oracles.
"$SX_BIN" build "$ROOT/compiler/driver/main.sx" -o "$TMP/sx_gen0" >/dev/null

SMOKE_EXAMPLES=(
    "examples/basic/0010-basic-basic.sx"
    "examples/basic/0046-basic-int-formatter-extremes.sx"
)
for ex in "${SMOKE_EXAMPLES[@]}"; do
    base="$(basename "$ex" .sx)"
    "$SX_BIN" build "$ROOT/$ex" -o "$TMP/ref_$base" >/dev/null
    set +e
    "$TMP/ref_$base" >"$TMP/ref_${base}.out"
    echo "$?" >"$TMP/ref_${base}.rc"
    set -e
done

run_arch_script() {
    cat <<'EOS'
set -euo pipefail
ARCH="$1"
TRIPLE="$2"
WORK="$(mktemp -d /tmp/sx_full_chain_run.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
tar -xf - -C "$WORK"

assert_static() {
    local p="$1" name="$2"
    local info
    info="$(file -b "$p")"
    case "$info" in
        *"ELF 64-bit"*"statically linked"*) ;;
        *) echo "FAIL [$ARCH/$name]: expected statically linked ELF64, got: $info" >&2; exit 1 ;;
    esac
}

cd "$WORK/bootstrap"

# Stage 0 -> Stage 1 -> Stage 2 -> Stage 3 (zero Zig, zero external compiler, zero libc).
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

for bin in hex0 hex2 k0 sx1 sx2 sx3; do
    assert_static "$WORK/$bin" "$bin"
done

cd "$WORK"
export SX_STDLIB_PATH="$WORK/library"

# Stage 3 compiles full self-hosted compiler/driver/main.sx -> sx_boot_from_sx3.
"$WORK/sx3" compiler/driver/main.sx -o "$WORK/sx_boot_from_sx3"
chmod +x "$WORK/sx_boot_from_sx3"
assert_static "$WORK/sx_boot_from_sx3" "sx_boot_from_sx3"

# Self-compilation fixed point: sx_boot_from_sx3 -> sx_self1 -> sx_self2.
"$WORK/sx_boot_from_sx3" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx_self1"
chmod +x "$WORK/sx_self1"
assert_static "$WORK/sx_self1" "sx_self1"

"$WORK/sx_self1" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx_self2"
chmod +x "$WORK/sx_self2"
assert_static "$WORK/sx_self2" "sx_self2"

cmp "$WORK/sx_self1" "$WORK/sx_self2"

# Smoke-check sx_self2 in parallel: boot_lint, representative binaries, and deterministic emit-ll.
mkdir -p "$WORK/out"
SMOKE_PIDS=()
"$WORK/sx_self2" build-native --arch "$ARCH" compiler/boot_lint.sx -o "$WORK/boot_lint_self2" &
SMOKE_PIDS+=($!)
"$WORK/sx_self2" build-native --arch "$ARCH" examples/basic/0010-basic-basic.sx -o "$WORK/smoke_0010-basic-basic" &
SMOKE_PIDS+=($!)
"$WORK/sx_self2" build-native --arch "$ARCH" examples/basic/0046-basic-int-formatter-extremes.sx -o "$WORK/smoke_0046-basic-int-formatter-extremes" &
SMOKE_PIDS+=($!)
"$WORK/sx_self2" emit-ll --target "$TRIPLE" compiler/boot_lint.sx -o "$WORK/out/boot_lint.ll" &
SMOKE_PIDS+=($!)
"$WORK/sx_self2" emit-ll --target "$TRIPLE" compiler/boot_lint.sx -o "$WORK/boot_lint_2.ll" &
SMOKE_PIDS+=($!)
for spid in "${SMOKE_PIDS[@]}"; do
    wait "$spid"
done

chmod +x "$WORK/boot_lint_self2"
assert_static "$WORK/boot_lint_self2" "boot_lint_self2"

COMP_FILES=()
while IFS= read -r f; do
    COMP_FILES+=("$f")
done < <(find compiler -name '*.sx' | sort)
"$WORK/boot_lint_self2" --boot "${COMP_FILES[@]}"

printf 'bad :: () -> i32 { return @run 1; }\n' > "$WORK/bad_lint.sx"
set +e
"$WORK/boot_lint_self2" --boot "$WORK/bad_lint.sx" >/dev/null 2>&1
bad_rc=$?
set -e
if [ "$bad_rc" -eq 0 ]; then
    echo "FAIL [$ARCH/boot_lint_self2]: unexpectedly accepted @run fixture" >&2
    exit 1
fi

OUT_NAMES=("sx_self1" "boot_lint.ll")
for ex in examples/basic/0010-basic-basic.sx examples/basic/0046-basic-int-formatter-extremes.sx; do
    base="$(basename "$ex" .sx)"
    chmod +x "$WORK/smoke_$base"
    assert_static "$WORK/smoke_$base" "smoke_$base"
    set +e
    "$WORK/smoke_$base" > "$WORK/out/${base}.out"
    echo "$?" > "$WORK/out/${base}.rc"
    set -e
    OUT_NAMES+=("${base}.out" "${base}.rc")
done

cmp "$WORK/out/boot_lint.ll" "$WORK/boot_lint_2.ll"
grep -q "target triple = \"$TRIPLE\"" "$WORK/out/boot_lint.ll"
grep -q "define " "$WORK/out/boot_lint.ll"

cp "$WORK/sx_self1" "$WORK/out/sx_self1"

h_self1="$(sha256sum "$WORK/sx_self1" | awk '{print $1}')"
h_self2="$(sha256sum "$WORK/sx_self2" | awk '{print $1}')"
echo "META arch=$ARCH comp_files=${#COMP_FILES[@]} hex0=$(wc -c < "$WORK/hex0" | tr -d ' ') hex2=$(wc -c < "$WORK/hex2" | tr -d ' ') k0=$(wc -c < "$WORK/k0" | tr -d ' ') sx1=$(wc -c < "$WORK/sx1" | tr -d ' ') sx2=$(wc -c < "$WORK/sx2" | tr -d ' ') sx3=$(wc -c < "$WORK/sx3" | tr -d ' ') sx_boot_from_sx3=$(wc -c < "$WORK/sx_boot_from_sx3" | tr -d ' ') sx_self1=$(wc -c < "$WORK/sx_self1" | tr -d ' ') sx_self2=$(wc -c < "$WORK/sx_self2" | tr -d ' ') sha_self1=$h_self1 sha_self2=$h_self2 ll_bytes=$(wc -c < "$WORK/out/boot_lint.ll" | tr -d ' ')"
tar -cf - -C "$WORK/out" "${OUT_NAMES[@]}"
EOS
}

verify_arch() {
    local arch="$1" mode="$2" vm="$3"
    local triple="aarch64-unknown-linux-gnu"
    if [ "$arch" = "x86_64" ]; then triple="x86_64-unknown-linux-gnu"; fi

    # Produce host DDC oracle and LLVM IR oracle from Zig-built sx_gen0.
    (cd "$ROOT" && "$TMP/sx_gen0" build-native --arch "$arch" compiler/driver/main.sx -o "$TMP/sx_gen_from_zig_${arch}")
    assert_static_elf "$TMP/sx_gen_from_zig_${arch}" "sx_gen_from_zig_${arch}"
    (cd "$ROOT" && "$TMP/sx_gen0" emit-ll --target "$triple" compiler/boot_lint.sx -o "$TMP/ref_boot_lint_${arch}.ll")

    local script
    script="$(run_arch_script)"

    local tar_opts=()
    if [ "$HOST_OS" = "Darwin" ]; then
        tar_opts+=(--no-xattrs)
    fi

    mkdir -p "$TMP/res_$arch"
    if [ "$mode" = "local" ]; then
        COPYFILE_DISABLE=1 tar "${tar_opts[@]}" -cf - -C "$ROOT" \
            bootstrap compiler library "${SMOKE_EXAMPLES[@]}" \
            | bash -c "$script" _ "$arch" "$triple" \
            > "$TMP/res_${arch}.stream"
    else
        if ! COPYFILE_DISABLE=1 tar "${tar_opts[@]}" -cf - -C "$ROOT" \
            bootstrap compiler library "${SMOKE_EXAMPLES[@]}" \
            | limactl shell "$vm" bash -c "$script" _ "$arch" "$triple" \
            > "$TMP/res_${arch}.stream" 2>"$TMP/res_${arch}.err"; then
            cat "$TMP/res_${arch}.err" >&2
            return 1
        fi
    fi

    local meta_line
    meta_line="$(head -n 1 "$TMP/res_${arch}.stream")"
    tail -n +2 "$TMP/res_${arch}.stream" | tar -xf - -C "$TMP/res_$arch"

    # Diverse Double-Compiling proof: zero-Zig hex0-bootstrapped sx_self1 == Zig-built sx_gen_from_zig.
    local h_zig h_self1
    h_zig="$(sha256_file "$TMP/sx_gen_from_zig_${arch}")"
    h_self1="$(sha256_file "$TMP/res_${arch}/sx_self1")"
    if ! cmp -s "$TMP/sx_gen_from_zig_${arch}" "$TMP/res_${arch}/sx_self1"; then
        echo "FAIL [$arch/DDC]: sx_self1 ($h_self1) != sx_gen_from_zig ($h_zig)" >&2
        return 1
    fi

    # Smoke-check parity against production sx.
    for ex in "${SMOKE_EXAMPLES[@]}"; do
        local base ref_rc got_rc
        base="$(basename "$ex" .sx)"
        ref_rc="$(cat "$TMP/ref_${base}.rc")"
        got_rc="$(cat "$TMP/res_${arch}/${base}.rc")"
        if [ "$ref_rc" != "$got_rc" ]; then
            echo "FAIL [$arch/smoke:$base]: exit $got_rc != ref $ref_rc" >&2
            return 1
        fi
        if ! cmp -s "$TMP/ref_${base}.out" "$TMP/res_${arch}/${base}.out"; then
            echo "FAIL [$arch/smoke:$base]: stdout differs from production sx" >&2
            diff -u "$TMP/ref_${base}.out" "$TMP/res_${arch}/${base}.out" >&2 || true
            return 1
        fi
    done

    # LLVM 22 IR parity against production-built sx_gen0.
    if ! cmp -s "$TMP/ref_boot_lint_${arch}.ll" "$TMP/res_${arch}/boot_lint.ll"; then
        echo "FAIL [$arch/emit-ll]: sx_self2 LLVM IR differs from sx_gen0" >&2
        diff -u "$TMP/ref_boot_lint_${arch}.ll" "$TMP/res_${arch}/boot_lint.ll" | head -n 40 >&2 || true
        return 1
    fi

    echo "PASS [$arch]: ZERO-ZIG FULL-SOURCE BOOTSTRAP + DDC BIT-IDENTICAL FIXED POINT"
    echo "  $meta_line"
    echo "  DDC sha256(sx_self1 == sx_self2 == sx_gen_from_zig) = $h_zig ($(wc -c < "$TMP/sx_gen_from_zig_${arch}" | tr -d ' ') B)"
    echo "  smoke: boot_lint (${#COMPILER_FILES[@]} files + reject), 0010-basic-basic, 0046-basic-int-formatter-extremes, emit-ll ($triple) OK"
}

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"

if [ -n "${FULL_CHAIN_ARCHS:-}" ]; then
    ARCHS=($FULL_CHAIN_ARCHS)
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
