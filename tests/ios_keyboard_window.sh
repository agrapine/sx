#!/bin/bash
# The chat of tests/ios_keyboard.sh in a window on an iPad, which the keyboard is
# wider than: first with the window as high as the screen, and then with the window
# moved down, so that it goes on under the screen. Fingers raise the keyboard and
# Return takes it away, and the chat checks in each frame that the page keeps to
# the keyboard (tests/ios_keyboard_chat.sx).
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_keyboard_window.sh          # on an iPad simulator it makes and deletes
#   ./tests/ios_keyboard_window.sh <udid>   # on that booted iPad simulator, whose
#                                           # apps show in windows
#
# Skips where the host has no simulator runtime that shows the chat in a window.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

BUNDLE_ID=co.swipelab.sxkeyboardwindow

if ! command -v xcrun >/dev/null 2>&1; then
    echo "skip: no xcrun on this host"
    exit 0
fi
# iPadOS 26 shows the chat, an app for the iPhone, in no window of its own.
RUNTIME=$(xcrun simctl list runtimes available 2>/dev/null | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+$' \
    | awk -F- '$2 >= 27' | tail -1)
if [[ -z "$RUNTIME" ]]; then
    echo "skip: no simulator runtime of iPadOS 27 or later on this host"
    exit 0
fi

SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
WORK="$(mktemp -d)"
UDID="${1:-}"
MADE=""
APP=""
cleanup() {
    if [[ -n "$APP" ]]; then
        kill "$APP" 2>/dev/null
        wait "$APP" 2>/dev/null
    fi
    if [[ -n "$MADE" ]]; then
        xcrun simctl shutdown "$MADE" >/dev/null 2>&1
        xcrun simctl delete "$MADE" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target ios-sim tests/ios_keyboard_chat.sx -o "$WORK/SxKeyboardChat" \
    --bundle "$WORK/chat.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
codesign --force --sign - --timestamp=none "$WORK/chat.app" >/dev/null 2>&1 || exit 1

if [[ -z "$UDID" ]]; then
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPad-Pro-11-[A-Za-z0-9-]*' | sort -r); do
        UDID=$(xcrun simctl create sx-keyboard-window "$type" "$RUNTIME" 2>/dev/null) && break
    done
    if [[ -z "$UDID" ]]; then
        echo "no iPad simulator could be made with $RUNTIME"
        exit 1
    fi
    MADE="$UDID"
    # The setting "Windowed Apps", which the home screen reads as it starts.
    for _ in 1 2; do
        xcrun simctl boot "$UDID" || exit 1
        xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
        [[ "$(xcrun simctl spawn "$UDID" defaults read com.apple.springboard SBChamoisWindowingEnabled 2>/dev/null)" == 1 ]] && break
        xcrun simctl spawn "$UDID" defaults write com.apple.springboard SBChamoisWindowingEnabled -bool YES
        xcrun simctl shutdown "$UDID"
    done
fi

# The first keyboard of a simulator shows a page about swiping instead.
xcrun simctl spawn "$UDID" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool YES
xcrun simctl install "$UDID" "$WORK/chat.app" || exit 1

STATUS=0
xcrun simctl launch --console-pty --terminate-running-process \
    "$UDID" "$BUNDLE_ID" >"$WORK/chat.log" 2>&1 &
APP=$!
# The window stands in the middle of the screen, 834 points wide, and is moved by
# its upper edge.
"$ROOT_DIR/tests/ios_touches.sh" "$UDID" "$BUNDLE_ID" "
    wait 3000
    touch 417 700 417 700 900
    wait 2500
    key Return
    wait 2500
    touch 417 10 417 10 300 437 206 1000
    wait 1500
    touch 417 700 417 700 900
    wait 2500
    key Return
    wait 2500" || STATUS=1
kill "$APP" 2>/dev/null
wait "$APP" 2>/dev/null
APP=""
# A window that is moved has a step too, over no keyboard.
grep '^step' "$WORK/chat.log" | grep -v 'covers 0\.0,' | tee "$WORK/steps"
if [[ $(grep -c ': ok' "$WORK/steps") -ne 4 ]] || grep -q FAILED "$WORK/chat.log"; then
    echo "the page does not keep to the keyboard twice up and twice down"
    STATUS=1
fi
# The part of the window under the screen counts as covered.
if ! awk '{ sub(/.*covers /, ""); covers[NR] = $0 + 0 } END { exit !(covers[3] > covers[1]) }' "$WORK/steps"; then
    echo "the keyboard covers no more of the window once it is moved down"
    STATUS=1
fi
exit $STATUS
