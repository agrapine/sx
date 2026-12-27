#!/bin/bash
# An app on an iPhone simulator shows three web pages over its layout
# (examples/platform/a-uikit-app-shows-web-pages-in-its-layout.sx). With
# SX_WEB_CHECK set, the app checks that each page loads, answers a message
# through the script it injects, and gives a snapshot of its colours, and
# that each WKWebView lies over the frame of its region at its scale. It
# prints `web pages: ok` when all holds.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_web_pages.sh                 # on an iPhone simulator it makes and deletes
#   ./tests/ios_web_pages.sh <udid>          # on that booted iPhone simulator
#   ./tests/ios_web_pages.sh <udid> <png>    # and writes a screenshot of the app to <png>
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/a-uikit-app-shows-web-pages-in-its-layout.sx
BUNDLE_ID=co.swipelab.sxweb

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
SHOT="${2:-}"
MADE=""
cleanup() {
    if [[ -n "$MADE" ]]; then
        xcrun simctl shutdown "$MADE" >/dev/null 2>&1
        xcrun simctl delete "$MADE" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target ios-sim "$EXAMPLE" -o "$WORK/SxWeb" \
    --bundle "$WORK/SxWeb.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
codesign --force --sign - --timestamp=none "$WORK/SxWeb.app" >/dev/null 2>&1 || exit 1

if [[ -z "$UDID" ]]; then
    # An iPhone the runtime takes.
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-[A-Za-z0-9-]*' | sort -r); do
        UDID=$(xcrun simctl create sx-web-pages "$type" "$RUNTIME" 2>/dev/null) && break
    done
    if [[ -z "$UDID" ]]; then
        echo "no iPhone simulator could be made with $RUNTIME"
        exit 1
    fi
    MADE="$UDID"
    xcrun simctl boot "$UDID" || exit 1
    xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
fi

xcrun simctl install "$UDID" "$WORK/SxWeb.app" || exit 1

# Sets VoiceOver on or off, as the Settings app does, and tells the
# simulator's processes.
voiceover() {
    xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility VoiceOverTouchEnabled -bool "$1"
    xcrun simctl spawn "$UDID" notifyutil -p com.apple.accessibility.cache.vot >/dev/null
}

OUT=$(SIMCTL_CHILD_SX_WEB_CHECK=1 xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" 2>&1)
printf '%s\n' "$OUT" | grep -v '^\(20[0-9-]* [0-9:.]* \|co\.swipelab\.\)'
STATUS=0
grep -q '^web pages: ok' <<<"$OUT" || STATUS=1

echo "== VoiceOver on"
voiceover YES
OUT=$(SIMCTL_CHILD_SX_WEB_CHECK=1 xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" 2>&1)
voiceover NO
grep '^VoiceOver reads\|^web pages' <<<"$OUT"
grep -q '^VoiceOver reads' <<<"$OUT" && grep -q '^web pages: ok' <<<"$OUT" || STATUS=1

if [[ -n "$SHOT" ]]; then
    xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" >/dev/null || exit 1
    sleep 4
    xcrun simctl io "$UDID" screenshot "$SHOT" >/dev/null 2>&1 || STATUS=1
fi
exit $STATUS
