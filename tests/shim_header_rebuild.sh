#!/bin/bash
# A change to clang_shim.h compiles clang_shim.o again.
#
# The shim is a standalone `zig c++` command, and the build cache hashes only
# the inputs the build names. src/llvm_api.zig imports the same header: a shim
# object compiled from an older header disagrees with the compiler on the
# structs the header declares.
#
# The check appends an `#error` to the header: a compile that runs again fails
# fast and writes no cache entry, so the restored header is a cache hit again.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR" || exit 1

HEADER="clang_shim.h"
SAVED="$(mktemp)"
cp -p "$HEADER" "$SAVED"
restore() {
    cp -p "$SAVED" "$HEADER"
    rm -f "$SAVED"
}
trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! zig build sx >/dev/null 2>&1; then
    echo "FAIL: zig build sx failed before the header change"
    exit 1
fi

printf '\n#error shim_header_rebuild\n' >> "$HEADER"
out="$(zig build sx --verbose 2>&1)"

if grep -q -- '-c [^ ]*clang_shim\.cpp' <<<"$out"; then
    echo "PASS: the clang_shim.h change compiled clang_shim.cpp again"
    exit 0
fi
echo "FAIL: the build did not compile clang_shim.cpp again after clang_shim.h changed"
exit 1
