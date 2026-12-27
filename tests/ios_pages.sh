#!/bin/bash
# An app of three pages on an iPhone simulator (tests/ios_pages_app.sx) is swiped
# back by fingers (tests/ios_touches.sh), and tests/ios_pages_check.sx checks each
# frame that it logs: a slow drag that comes home and one that goes, a flick, a
# drag back and forth, a page that is let go and taken again by another finger
# as it leaves, and two swipes right after each other. A drag up the left edge
# scrolls the list. Another finger does nothing while one has the page. A tap on
# the page below, right after the page over it was let go, reaches it. The
# keyboard of a field stays while a finger has its page and as the page comes
# home, and goes with the page.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_pages.sh          # on an iPhone simulator it makes and deletes
#   ./tests/ios_pages.sh <udid>   # on that booted iPhone simulator
#
# The touches fit a screen of 375 by 667 points, the smallest of a phone with iOS 26.
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

BUNDLE_ID=co.swipelab.sxpages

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
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target ios-sim tests/ios_pages_app.sx -o "$WORK/SxPages" \
    --bundle "$WORK/SxPages.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
codesign --force --sign - --timestamp=none "$WORK/SxPages.app" >/dev/null 2>&1 || exit 1
"$SX" build tests/ios_pages_check.sx -o "$WORK/check" >/dev/null || exit 1

if [[ -z "$UDID" ]]; then
    # An iPhone the runtime takes.
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-[A-Za-z0-9-]*' | sort -r); do
        UDID=$(xcrun simctl create sx-pages "$type" "$RUNTIME" 2>/dev/null) && break
    done
    if [[ -z "$UDID" ]]; then
        echo "no iPhone simulator could be made with $RUNTIME"
        exit 1
    fi
    MADE="$UDID"
    xcrun simctl boot "$UDID" || exit 1
    xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
fi

# The first keyboard of a simulator shows a page about swiping instead.
xcrun simctl spawn "$UDID" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool YES
xcrun simctl install "$UDID" "$WORK/SxPages.app" || exit 1

STATUS=0
# Plays the touches $2 on the app and checks that the swipes become $3 and that
# the log holds the lines $4.
play() {
    echo "== $1"
    xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" >"$WORK/log" 2>&1 &
    APP=$!
    "$ROOT_DIR/tests/ios_touches.sh" "$UDID" "$BUNDLE_ID" "$2" || STATUS=1
    kill "$APP" 2>/dev/null
    wait "$APP" 2>/dev/null
    APP=""
    tr -d '\r' <"$WORK/log" | grep '^[WTSFKR] ' >"$WORK/lines"
    [[ -n "${SX_PAGES_LOG:-}" ]] && cp "$WORK/lines" "$SX_PAGES_LOG.${1// /-}"
    "$WORK/check" <"$WORK/lines" | tee "$WORK/checked"
    grep -qx "pages: ok$3" "$WORK/checked" || { echo "expected: ok$3"; STATUS=1; }
    if [[ -n "${4:-}" ]]; then
        GOT=$(grep '^[KR] ' "$WORK/lines" | paste -sd, -)
        echo "$GOT"
        [[ "$GOT" == "$4" ]] || { echo "expected: $4"; STATUS=1; }
    fi
}

play "one finger" "
    wait 1500
    touch 10 500 120 500 900 120 500 200
    wait 1200
    touch 10 500 200 520 900 200 520 200
    wait 2500
    touch 10 500 130 500 100
    wait 2500
    touch 10 500 260 480 400 60 520 300 310 500 300 180 500 150
    wait 1200
    touch 12 600 30 550 60 90 300 300
    wait 1000" " kept gone gone kept" ""
play "fingers right after each other" "
    wait 1500
    touch 10 500 200 500 220
    touch 370 500 320 500 80 60 500 300
    wait 1500
    touch 10 500 170 500 200
    touch 10 500 170 500 200
    wait 3500
    touch 10 500 170 500 200
    touch 40 600
    wait 2500
    touch 10 500 170 520 900 + 400 300 300 300 100 300
    wait 1500" " gone kept gone gone gone gone" "R Task 1"
play "the keyboard" "
    wait 1500
    touch 200 125
    wait 1500
    touch 10 400 100 400 600 100 400 200
    wait 1200
    touch 10 400 250 400 600 250 400 200
    wait 1500" " kept gone" "K up,K down"
exit $STATUS
