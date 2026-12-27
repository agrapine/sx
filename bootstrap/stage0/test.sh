#!/usr/bin/env bash
# End-to-end Stage 0 verification:
#   audit_hex0.sh -> hex0 (self-reproduce) -> hex2 -> k0 -> compile/run tests/*.sx0
# Compares every test's exit code and stdout byte-for-byte against ref_sx0.sx.
set -euo pipefail
source "$(dirname "$0")/../../scripts/no_crash_reports.sh"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
S0="$ROOT/bootstrap/stage0"
SX_BIN="${SX_BIN:-$ROOT/bin/sx}"
ARM64_VM="${STAGE0_ARM64_VM:-sx-bench-mac}"
X86_VM="${STAGE0_X86_VM:-sx-x86}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sx_stage0_test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Build reference interpreter oracle.
"$SX_BIN" build "$S0/ref_sx0.sx" -o "$TMP/ref_sx0" >/dev/null

# Collect reference outputs for every test.
TESTS=()
for t in "$S0"/tests/*.sx0; do
    base="$(basename "$t" .sx0)"
    TESTS+=("$base")
    mkdir -p "$TMP/ref_run/$base"
    set +e
    (cd "$TMP/ref_run/$base" && "$TMP/ref_sx0" "$t") >"$TMP/ref_${base}.out"
    rc=$?
    set -e
    echo "$rc" >"$TMP/ref_${base}.rc"
done

run_arch_script() {
    local arch="$1"
    cat <<'EOS'
set -euo pipefail
ARCH="$1"
WORK="$(mktemp -d /tmp/sx_s0_run.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
tar -xf - -C "$WORK"
cd "$WORK/stage0"

sh ./audit_hex0.sh "$ARCH/hex0.hex" "$WORK/hex0"
chmod +x "$WORK/hex0"
"$WORK/hex0" < "$ARCH/hex0.hex" > "$WORK/hex0_self"
cmp "$WORK/hex0" "$WORK/hex0_self"

"$WORK/hex0" < "$ARCH/hex2.hex0" > "$WORK/hex2"
chmod +x "$WORK/hex2"
"$WORK/hex2" < "$ARCH/k0.hex2" > "$WORK/k0"
chmod +x "$WORK/k0"

for bin in hex0 hex2 k0; do
    info="$(file -b "$WORK/$bin")"
    case "$info" in
        *"statically linked"*) ;;
        *) echo "FAIL: $ARCH/$bin is not statically linked: $info" >&2; exit 1 ;;
    esac
done

if [ "$ARCH" = "arm64" ]; then
    # Armv8.0 baseline forbids FEAT_HBC BC.cond encodings ((word & 0xFF000010) == 0x54000010).
    for bin in hex0 hex2 k0; do
        od -An -tu1 -v "$WORK/$bin" | LC_ALL=C awk -v name="$ARCH/$bin" '
        function u16(o) { return b[o] + b[o+1]*256 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        END {
            if (n < 64) { print "FAIL: " name ": truncated ELF64 header"; exit 1 }
            e_entry = u64(24); e_phoff = u64(32); e_phentsize = u16(54); e_phnum = u16(56)
            scanned = 0; bad = 0
            for (i = 0; i < e_phnum; i++) {
                ph = e_phoff + i * e_phentsize
                if (ph + 56 > n) { print "FAIL: " name ": truncated program header"; exit 1 }
                p_type = u32(ph); p_flags = u32(ph + 4)
                p_offset = u64(ph + 8); p_vaddr = u64(ph + 16); p_filesz = u64(ph + 32)
                if (p_type != 1 || (p_flags % 2) != 1) continue
                start = p_offset
                if (e_entry >= p_vaddr && e_entry < p_vaddr + p_filesz) start = p_offset + (e_entry - p_vaddr)
                end = p_offset + p_filesz
                if (end > n) { print "FAIL: " name ": truncated PT_LOAD segment"; exit 1 }
                scanned++
                for (off = start; off + 3 < end; off += 4) {
                    if (b[off+3] == 84 && (int(b[off] / 16) % 2) == 1) {
                        printf "FAIL: %s: BC.cond encoding 0x%08x at file offset 0x%x\n", name, u32(off), off
                        bad++
                    }
                }
            }
            if (scanned == 0) { print "FAIL: " name ": no executable PT_LOAD segment"; exit 1 }
            if (bad > 0) exit 1
        }' >&2
    done
fi

echo "SEED $ARCH hex0=$(wc -c < "$WORK/hex0" | tr -d ' ') hex2=$(wc -c < "$WORK/hex2" | tr -d ' ') k0=$(wc -c < "$WORK/k0" | tr -d ' ')"

mkdir -p "$WORK/out" "$WORK/run"
for t in tests/*.sx0; do
    base="$(basename "$t" .sx0)"
    "$WORK/k0" < "$t" > "$WORK/out/$base"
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

tar -cf - -C "$WORK/out" $(for t in tests/*.sx0; do b="$(basename "$t" .sx0)"; echo "${b}.out ${b}.rc"; done)
EOS
}

verify_arch() {
    local arch="$1"
    local mode="$2"
    local vm="$3"
    local script
    script="$(run_arch_script "$arch")"

    mkdir -p "$TMP/res_$arch"
    if [ "$mode" = "local" ]; then
        COPYFILE_DISABLE=1 tar -cf - -C "$ROOT/bootstrap" stage0 \
            | bash -c "$script" _ "$arch" \
            > "$TMP/res_${arch}.stream"
    else
        if ! COPYFILE_DISABLE=1 tar -cf - -C "$ROOT/bootstrap" stage0 \
            | limactl shell "$vm" bash -c "$script" _ "$arch" \
            > "$TMP/res_${arch}.stream" 2>"$TMP/res_${arch}.err"; then
            cat "$TMP/res_${arch}.err" >&2
            return 1
        fi
    fi

    # First line is SEED summary; remainder is tar stream.
    local seed_line
    seed_line="$(head -n 1 "$TMP/res_${arch}.stream")"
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
            echo "FAIL [$arch/$base]: stdout differs from ref_sx0" >&2
            diff -u "$TMP/ref_${base}.out" "$TMP/res_${arch}/${base}.out" >&2 || true
            return 1
        fi
        pass=$((pass + 1))
    done
    echo "PASS [$arch]: $pass/$total tests match ref_sx0 ($seed_line)"
}

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"

if [ -n "${STAGE0_ARCHS:-}" ]; then
    ARCHS=($STAGE0_ARCHS)
elif [ "$HOST_OS" = "Linux" ]; then
    case "$HOST_ARCH" in
        x86_64)  ARCHS=(x86_64) ;;
        aarch64) ARCHS=(arm64) ;;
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
