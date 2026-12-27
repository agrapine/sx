#!/bin/bash
# An app on an iPhone simulator whose views say what they are
# (examples/platform/voiceover-reads-activates-and-scrolls-what-a-uikit-app-says.sx)
# checks itself with VoiceOver on: it finds each element by its label, in
# order, activates a button and a switch, types into a field and turns a page
# of a list each way. The script then turns VoiceOver off, and the app checks
# that its elements go. With VoiceOver off from the start, the app checks
# that its first frames say and publish nothing. An announcement of the app is
# said to its end by VoiceOver itself, which the simulator runs without a sound.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_voiceover.sh          # on an iPhone simulator it makes and deletes
#   ./tests/ios_voiceover.sh <udid>   # on that booted iPhone simulator
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/voiceover-reads-activates-and-scrolls-what-a-uikit-app-says.sx
BUNDLE_ID=co.swipelab.sxvoiceover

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
        xcrun simctl spawn "$UDID" defaults delete com.apple.Accessibility VoiceOverTouchEnabled >/dev/null 2>&1
        xcrun simctl spawn "$UDID" defaults delete com.apple.Accessibility ApplicationAccessibilityEnabled >/dev/null 2>&1
        for key in VoiceOverTouchVolume VoiceOverSoundVolume VoiceOverTouchUserHasReadNoHomeButtonGestureDescription VoiceOverTouchUsageConfirmed; do
            xcrun simctl spawn "$UDID" defaults delete com.apple.Accessibility $key >/dev/null 2>&1
        done
        xcrun simctl spawn "$UDID" launchctl stop com.apple.VoiceOverTouch >/dev/null 2>&1
        xcrun simctl spawn "$UDID" notifyutil -p com.apple.accessibility.cache.vot >/dev/null 2>&1
        xcrun simctl spawn "$UDID" notifyutil -p com.apple.accessibility.cache.app.ax >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target ios-sim "$EXAMPLE" -o "$WORK/SxVoiceOver" \
    --bundle "$WORK/SxVoiceOver.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
codesign --force --sign - --timestamp=none "$WORK/SxVoiceOver.app" >/dev/null 2>&1 || exit 1

if [[ -z "$UDID" ]]; then
    # An iPhone the runtime takes.
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-[A-Za-z0-9-]*' | sort -r); do
        UDID=$(xcrun simctl create sx-voiceover "$type" "$RUNTIME" 2>/dev/null) && break
    done
    if [[ -z "$UDID" ]]; then
        echo "no iPhone simulator could be made with $RUNTIME"
        exit 1
    fi
    MADE="$UDID"
    xcrun simctl boot "$UDID" || exit 1
    xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
fi

xcrun simctl install "$UDID" "$WORK/SxVoiceOver.app" || exit 1

# Runs VoiceOver itself, which says to the app what it said to its end. It runs at the
# volume 0, so this Mac is silent, and as for a user who has read how to go home, so
# its first dialog does not cover the app.
start_voiceover() {
    xcrun simctl spawn "$UDID" launchctl start com.apple.VoiceOverTouch
    for _ in $(seq 100); do
        xcrun simctl spawn "$UDID" launchctl list | grep -q '^[0-9].*com\.apple\.VoiceOverTouch$' && return
        sleep 0.1
    done
}

# Sets VoiceOver on or off, as the Settings app does, and tells the
# simulator's processes.
voiceover() {
    xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility VoiceOverTouchEnabled -bool "$1"
    xcrun simctl spawn "$UDID" notifyutil -p com.apple.accessibility.cache.vot
}

# UIKit loads its accessibility into the app, as it does under VoiceOver on
# a device.
xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility ApplicationAccessibilityEnabled -bool YES
xcrun simctl spawn "$UDID" notifyutil -p com.apple.accessibility.cache.app.ax

# Drops the simulator's lines from the app's output.
own() {
    grep -v '^\(20[0-9-]* [0-9:.]* \|co\.swipelab\.\)' "$1"
}

STATUS=0

echo "== VoiceOver on"
for key in VoiceOverTouchVolume VoiceOverSoundVolume; do
    xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility $key -float 0
done
for key in VoiceOverTouchUserHasReadNoHomeButtonGestureDescription VoiceOverTouchUsageConfirmed; do
    xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility $key -bool YES
done
voiceover YES
start_voiceover
SIMCTL_CHILD_SX_CHECK=voiceover xcrun simctl launch --console-pty --terminate-running-process \
    "$UDID" "$BUNDLE_ID" >"$WORK/on.log" 2>&1 &
APP=$!
for _ in $(seq 600); do
    grep -q '^voiceover: turn it off' "$WORK/on.log" && break
    kill -0 "$APP" 2>/dev/null || break
    sleep 0.1
done
voiceover NO
wait "$APP"
APP=""
own "$WORK/on.log"
grep -q '^voiceover: ok' "$WORK/on.log" || STATUS=1

echo "== VoiceOver off"
SIMCTL_CHILD_SX_CHECK=frames xcrun simctl launch --console-pty --terminate-running-process \
    "$UDID" "$BUNDLE_ID" >"$WORK/off.log" 2>&1
own "$WORK/off.log" | tail -2
grep -q '^frames: ok' "$WORK/off.log" || STATUS=1

exit $STATUS
