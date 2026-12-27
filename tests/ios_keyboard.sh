#!/bin/bash
# An app on an iPhone simulator checks its bottom safe inset in each frame
# as the keyboard rises and hides and as the app turns with the keyboard up
# (examples/platform/a-uikit-app-keeps-its-content-over-the-keyboard-as-it-turns.sx).
# It runs once upright, and once as an app that supports landscape alone.
#
# Then a chat with a composer (tests/ios_keyboard_chat.sx) checks each of its
# frames while fingers touch it (tests/ios_touches.sh): the composer keeps to
# the keyboard at its first opening, as Return closes it, as it opens under a
# finger that rests on the messages, and as a finger flicks it away or drags it
# down and up again and lets go in the middle, and the messages keep to the
# finger. It runs again under Reduce Motion, and once more where the user
# prefers cross-fades, which fade the keyboard in and out in its place.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_keyboard.sh          # on an iPhone simulator it makes and deletes
#   ./tests/ios_keyboard.sh <udid>   # on that booted iPhone simulator
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/a-uikit-app-keeps-its-content-over-the-keyboard-as-it-turns.sx
BUNDLE_ID=co.swipelab.sxkeyboard
CHAT_ID=co.swipelab.sxkeyboardchat

if ! command -v xcrun >/dev/null 2>&1; then
    echo "skip: no xcrun on this host"
    exit 0
fi
RUNTIME=$(xcrun simctl list runtimes available 2>/dev/null | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+$' | tail -1)
if [[ -z "$RUNTIME" ]]; then
    echo "skip: no iOS simulator runtime on this host"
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
    elif [[ -n "$UDID" ]]; then
        motion NO NO
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

# Sets Reduce Motion and the cross-fades in place of slides, as the Settings
# app does, and tells the simulator's processes.
motion() {
    xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility ReduceMotionEnabled -bool "$1"
    xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility ReduceMotionReduceSlideTransitionsPreference -bool "$2"
    xcrun simctl spawn "$UDID" notifyutil -p com.apple.accessibility.cache.reduce.motion \
        -p com.apple.accessibility.cache.reduce.motion.reduce.slide.transitions >/dev/null
}

"$SX" build --target ios-sim "$EXAMPLE" -o "$WORK/SxKeyboard" \
    --bundle "$WORK/upright.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
"$SX" build --target ios-sim tests/ios_keyboard_chat.sx -o "$WORK/SxKeyboardChat" \
    --bundle "$WORK/chat.app" --bundle-id "$CHAT_ID" >/dev/null || exit 1
cp -R "$WORK/upright.app" "$WORK/landscape.app"
/usr/libexec/PlistBuddy -c "Add :UISupportedInterfaceOrientations array" \
    -c "Add :UISupportedInterfaceOrientations:0 string UIInterfaceOrientationLandscapeRight" \
    "$WORK/landscape.app/Info.plist" || exit 1

if [[ -z "$UDID" ]]; then
    # The newest iPhone that the runtime takes, which has a home indicator.
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-[A-Za-z0-9-]*'); do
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

# Sets a default of the keyboard.
keys() { xcrun simctl spawn "$UDID" defaults write com.apple.keyboard.preferences "$@"; }

# The first keyboard of a simulator shows a page about swiping instead.
keys DidShowContinuousPathIntroduction -bool YES

STATUS=0
for start in upright landscape; do
    echo "== $start"
    codesign --force --sign - --timestamp=none "$WORK/$start.app" >/dev/null 2>&1 || exit 1
    xcrun simctl install "$UDID" "$WORK/$start.app" || exit 1
    OUT=$(xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" 2>&1)
    printf '%s\n' "$OUT" | grep -v '^\(20[0-9-]* [0-9:.]* \|co\.swipelab\.\)'
    grep -q '^keyboard: ok' <<<"$OUT" || STATUS=1
done

codesign --force --sign - --timestamp=none "$WORK/chat.app" >/dev/null 2>&1 || exit 1
xcrun simctl install "$UDID" "$WORK/chat.app" || exit 1

# The composer is 56 points from the bottom, with a home indicator or without.
# iOS holds back a touch that is nearer to the edge.
chat() {
    echo "== chat, $1"
    motion "$2" "$3"
    # The touches come with a hardware keyboard, which hides the one on the screen.
    keys AutomaticMinimizationEnabled -bool NO
    keys HardwareKeyboardLastSeen -bool NO
    SIMCTL_CHILD_SX_STEPS=6 xcrun simctl launch --console-pty --terminate-running-process \
        "$UDID" "$CHAT_ID" >"$WORK/chat.log" 2>&1 &
    APP=$!
    # A touch waits until the app is through with the step before.
    SX_TOUCHES_LOG="$WORK/chat.log" "$ROOT_DIR/tests/ios_touches.sh" "$UDID" "$CHAT_ID" "
        until 1 reduce
        touch 150 -56
        until 1 step
        key Return
        until 2 step
        touch 150 250 150 250 900
        until 3 step
        touch 150 250 150 -200 700 150 -200 100 150 -270 250 150 -270 250
        until 4 step
        touch 150 250 150 -150 200
        until 5 step
        touch 150 -56
        until 6 step" || STATUS=1
    kill -0 "$APP" 2>/dev/null && sleep 2
    kill "$APP" 2>/dev/null
    wait "$APP" 2>/dev/null
    APP=""
    grep '^\(reduce motion\|step\|chat\)' "$WORK/chat.log"
    grep -q '^chat: ok' "$WORK/chat.log" || STATUS=1
}
chat "all motion" NO NO
chat "less motion" YES NO
chat "cross-fades" YES YES
exit $STATUS
