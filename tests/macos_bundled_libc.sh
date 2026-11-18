#!/bin/bash
# On a macOS host, `zig build` compiles nothing against the host SDK's headers.
#
# sx, its shims and zig's libc++ compile against the macOS libc zig bundles. A
# build that reads the SDK's headers breaks on every SDK whose headers need a
# newer clang than zig bundles: zig 0.16.0 cannot compile its libc++ against
# the macOS 27.2 SDK. An `xcrun` first on PATH answers an SDK whose include
# directory is empty, so any compile that searches it fails. Its libraries are
# the host SDK's, which the link of zig's build runner reads.

set -uo pipefail

if [ "$(uname -s)" != Darwin ]; then
    echo "SKIP: needs a macOS host"
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR" || exit 1

HOST_SDK="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" || exit 1
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SDK="$WORK/MacOSX.sdk"
mkdir -p "$SDK/usr/include" "$WORK/bin"
ln -s "$HOST_SDK/usr/lib" "$SDK/usr/lib"
for entry in System SDKSettings.json SDKSettings.plist; do
    ln -s "$HOST_SDK/$entry" "$SDK/$entry"
done
cat > "$WORK/bin/xcrun" <<EOF
#!/bin/sh
[ "\$*" = "--sdk macosx --show-sdk-path" ] && { echo "$SDK"; exit 0; }
exec /usr/bin/xcrun "\$@"
EOF
chmod +x "$WORK/bin/xcrun"

if ! out=$(PATH="$WORK/bin:$PATH" zig build -p "$WORK/out" 2>&1); then
    echo "FAIL: zig build reads the host SDK's headers"
    /usr/bin/grep -m5 -E "error|not found" <<<"$out"
    exit 1
fi
echo "PASS: zig build reads no header of the host SDK"
