#!/usr/bin/env bash
# Resolve the installed compiler through a user symlink, outside the source tree.
set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/sx-release.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/install/bin"
cp "${SX_BIN:?Set SX_BIN to a self-hosted compiler}" "$work/install/bin/sx"
ln -s "$root/library" "$work/install/library"
ln -s "$work/install/bin/sx" "$work/sx"
cd "$work"
unset CLANG LLVM_OPT SX_STDLIB_PATH
version=$(awk -F'"' '/^SX_VERSION / { print $2 }' "$root/compiler/driver/version.sx")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+\ build\ [0-9]+$ ]]
test "$(./sx --version)" = "sx $version"
test "$(./sx -V)" = "sx $version"
python3 - "$version" <<'PYTHON'
import json, subprocess, sys
def frame(method, request_id):
    body = json.dumps(dict(jsonrpc="2.0", id=request_id, method=method, params={})).encode()
    return f"Content-Length: {len(body)}\r\n\r\n".encode() + body

messages = frame("initialize", 1) + frame("shutdown", 2) + frame("exit", None)
output = subprocess.check_output(["./sx", "lsp"], input=messages, timeout=15)
header, body = output.split(b"\r\n\r\n", 1)
size = int(header.split(b":", 1)[1])
info = json.loads(body[:size])["result"]["serverInfo"]
assert info == {"name": "sx", "version": sys.argv[1]}, info
PYTHON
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
