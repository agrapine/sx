#!/bin/bash
# An app on an iPhone simulator checks its bottom safe inset in each frame
# as the keyboard rises and hides and as the app turns with the keyboard up
# (examples/platform/a-uikit-app-keeps-its-content-over-the-keyboard-as-it-turns.sx).
# It runs once upright, and once as an app that supports landscape alone.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_keyboard.sh          # on an iPhone simulator it makes and deletes
#   ./tests/ios_keyboard.sh <udid>   # on that booted iPhone simulator
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/a-uikit-app-keeps-its-content-over-the-keyboard-as-it-turns.sx
BUNDLE_ID=co.swipelab.sxkeyboard

if ! command -v xcrun >/dev/null 2>&1; then
    echo "skip: no xcrun on this host"
    exit 0
fi
RUNTIME=$(xcrun simctl list runtimes available 2>/dev/null | grep -o 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]*' | tail -1)
if [[ -z "$RUNTIME" ]]; then
    echo "skip: no iOS simulator runtime on this host"
    exit 0
fi

SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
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

"$SX" build --target ios-sim "$EXAMPLE" -o "$WORK/SxKeyboard" \
    --bundle "$WORK/upright.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
cp -R "$WORK/upright.app" "$WORK/landscape.app"
/usr/libexec/PlistBuddy -c "Add :UISupportedInterfaceOrientations array" \
    -c "Add :UISupportedInterfaceOrientations:0 string UIInterfaceOrientationLandscapeRight" \
    "$WORK/landscape.app/Info.plist" || exit 1

if [[ -z "$UDID" ]]; then
    # An iPhone the runtime takes.
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-[A-Za-z0-9-]*' | sort -r); do
        UDID=$(xcrun simctl create sx-keyboard "$type" "$RUNTIME" 2>/dev/null) && break
    done
    if [[ -z "$UDID" ]]; then
        echo "no iPhone simulator could be made with $RUNTIME"
        exit 1
    fi
    MADE="$UDID"
    xcrun simctl boot "$UDID" || exit 1
    xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
fi

STATUS=0
for start in upright landscape; do
    echo "== $start"
    codesign --force --sign - --timestamp=none "$WORK/$start.app" >/dev/null 2>&1 || exit 1
    xcrun simctl install "$UDID" "$WORK/$start.app" || exit 1
    OUT=$(xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" 2>&1)
    printf '%s\n' "$OUT" | grep -v '^\(20[0-9-]* [0-9:.]* \|co\.swipelab\.\)'
    printf '%s\n' "$OUT" | grep -q '^keyboard: ok' || STATUS=1
done
exit $STATUS
