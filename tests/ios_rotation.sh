#!/bin/bash
# An app on an iPhone simulator turns to landscape, and each frame of the
# turn draws at a size between the old size and the new one
# (examples/platform/a-uikit-rotation-resizes-each-frame-between-the-old-and-the-new-size.sx).
#
# Usage:
#   ./tests/ios_rotation.sh          # on an iPhone simulator it makes and deletes
#   ./tests/ios_rotation.sh <udid>   # on that booted iPhone simulator
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

SX="$ROOT_DIR/zig-out/bin/sx"
EXAMPLE=examples/platform/a-uikit-rotation-resizes-each-frame-between-the-old-and-the-new-size.sx
BUNDLE_ID=co.swipelab.sxrotation

if ! command -v xcrun >/dev/null 2>&1; then
    echo "skip: no xcrun on this host"
    exit 0
fi
RUNTIME=$(xcrun simctl list runtimes available 2>/dev/null | grep -o 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]*' | tail -1)
if [[ -z "$RUNTIME" ]]; then
    echo "skip: no iOS simulator runtime on this host"
    exit 0
fi

WORK="$(mktemp -d)"
UDID="${1:-}"
MADE=""
cleanup() {
    if [[ -n "$MADE" ]]; then
        xcrun simctl shutdown "$MADE" >/dev/null 2>&1
        xcrun simctl delete "$MADE" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target ios-sim "$EXAMPLE" -o "$WORK/SxRotation" \
    --bundle "$WORK/SxRotation.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
codesign --force --sign - --timestamp=none "$WORK/SxRotation.app" >/dev/null 2>&1 || exit 1

if [[ -z "$UDID" ]]; then
    # An iPhone the runtime takes.
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-[A-Za-z0-9-]*' | sort -r); do
        UDID=$(xcrun simctl create sx-rotation "$type" "$RUNTIME" 2>/dev/null) && break
    done
    if [[ -z "$UDID" ]]; then
        echo "no iPhone simulator could be made with $RUNTIME"
        exit 1
    fi
    MADE="$UDID"
    xcrun simctl boot "$UDID" || exit 1
    xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
fi

xcrun simctl install "$UDID" "$WORK/SxRotation.app" || exit 1
OUT=$(xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" 2>&1)
printf '%s\n' "$OUT" | grep -v '^\(20[0-9-]* [0-9:.]* \|co\.swipelab\.\)'
printf '%s\n' "$OUT" | grep -q '^rotation: ok'
