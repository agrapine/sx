#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || $2 != /* || ! -d $2 ]]; then
    echo "Usage: bash bootstrap/build-from-source.sh <arm64|x86_64> <absolute-work-directory>" >&2
    exit 2
fi
ARCH="$1"
WORK="$2"
case "$(uname -s)/$ARCH" in
    Linux/arm64|Linux/x86_64) ;;
    *) echo "Use Linux with arm64 or x86_64 for the source bootstrap." >&2; exit 2 ;;
esac

assert_static() {
    local p="$1" name="$2"
    local info
    info="$(file -b "$p")"
    case "$info" in
        *"ELF 64-bit"*"statically linked"*) ;;
        *) echo "FAIL [$ARCH/$name]: expected statically linked ELF64, got: $info" >&2; exit 1 ;;
    esac
}

export SX_STDLIB_PATH="$PWD/library"
cd ./bootstrap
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
(cd ./stage2 && "$WORK/sx1" < "sx2_${ARCH}.sx") > "$WORK/sx2"
chmod +x "$WORK/sx2"
(cd ./stage3 && "$WORK/sx2" < "sx3_${ARCH}.sx") > "$WORK/sx3"
chmod +x "$WORK/sx3"

for bin in hex0 hex2 k0 sx1 sx2 sx3; do
    assert_static "$WORK/$bin" "$bin"
done

cd ..
"$WORK/sx3" compiler/driver/main.sx -o "$WORK/sx_boot_from_sx3"
chmod +x "$WORK/sx_boot_from_sx3"
assert_static "$WORK/sx_boot_from_sx3" "sx_boot_from_sx3"

"$WORK/sx_boot_from_sx3" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx_self1"
chmod +x "$WORK/sx_self1"
assert_static "$WORK/sx_self1" "sx_self1"

"$WORK/sx_self1" build-native --arch "$ARCH" compiler/driver/main.sx -o "$WORK/sx_self2"
chmod +x "$WORK/sx_self2"
assert_static "$WORK/sx_self2" "sx_self2"

cmp "$WORK/sx_self1" "$WORK/sx_self2"
