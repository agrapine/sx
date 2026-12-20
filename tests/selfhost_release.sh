#!/usr/bin/env bash
# Resolve the installed compiler through a user symlink, outside the source tree.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/sx-release.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/install/bin"
cp "${SX_BIN:?Set SX_BIN to a self-hosted compiler}" "$work/install/bin/sx"
ln -s "$root/library" "$work/install/library"
ln -s "$work/install/bin/sx" "$work/sx"
cd "$work"
unset CLANG LLVM_OPT SX_STDLIB_PATH
[[ $(./sx --version) = 'sx-boot '* ]]
printf '1.2.3\n' > install/VERSION
test "$(./sx -V)" = 'sx 1.2.3'
printf 'main :: () {}\n' > main.sx
for tool in clang opt; do
    printf '#!/bin/sh\necho %s >> "$PWD/tools"\nexit 1\n' "$tool" > "install/bin/$tool"
    chmod +x "install/bin/$tool"
done
if ./sx ir --opt 2 main.sx > /dev/null 2>&1; then exit 1; fi
grep -qx opt tools
if ./sx build --backend llvm --no-self-contained --no-cache main.sx -o main > /dev/null 2>&1; then exit 1; fi
grep -qx clang tools
printf '#!/bin/sh\necho override >> "$PWD/tools"\nexit 1\n' > override
chmod +x override
if LLVM_OPT="$PWD/override" ./sx ir --opt 2 main.sx > /dev/null 2>&1; then exit 1; fi
grep -qx override tools
