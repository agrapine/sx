#!/bin/bash
# An app on an iPhone simulator
# (examples/platform/a-page-grows-with-the-text-size-that-the-user-set.sx) hears each
# text size that the user picks while it runs and shows nothing that moves. The script
# picks three, as the Settings app does, and compares the factors and the heights that
# the app logs.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_text_size.sh          # on an iPhone simulator it makes and deletes
#   ./tests/ios_text_size.sh <udid>   # on that booted iPhone simulator
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/a-page-grows-with-the-text-size-that-the-user-set.sx
BUNDLE_ID=co.swipelab.sxtextsize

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
# The size that the simulator had.
BEFORE=""
cleanup() {
    if [[ -n "$APP" ]]; then
        kill "$APP" 2>/dev/null
        wait "$APP" 2>/dev/null
    fi
    if [[ -n "$MADE" ]]; then
        xcrun simctl shutdown "$MADE" >/dev/null 2>&1
        xcrun simctl delete "$MADE" >/dev/null 2>&1
    elif [[ -n "$BEFORE" ]]; then
        xcrun simctl ui "$UDID" content_size "$BEFORE" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target ios-sim "$EXAMPLE" -o "$WORK/SxTextSize" \
    --bundle "$WORK/SxTextSize.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1
codesign --force --sign - --timestamp=none "$WORK/SxTextSize.app" >/dev/null 2>&1 || exit 1

if [[ -z "$UDID" ]]; then
    # An iPhone the runtime takes.
    for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPhone-[A-Za-z0-9-]*' | sort -r); do
        UDID=$(xcrun simctl create sx-text-size "$type" "$RUNTIME" 2>/dev/null) && break
    done
    if [[ -z "$UDID" ]]; then
        echo "no iPhone simulator could be made with $RUNTIME"
        exit 1
    fi
    MADE="$UDID"
    xcrun simctl boot "$UDID" || exit 1
    xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
fi

xcrun simctl install "$UDID" "$WORK/SxTextSize.app" || exit 1

BEFORE=$(xcrun simctl ui "$UDID" content_size)

xcrun simctl ui "$UDID" content_size large || exit 1
xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" >"$WORK/log" 2>&1 &
APP=$!

lines() { tr -d '\r' <"$WORK/log" | grep '^text size'; }

# Waits until the app logged $1 sizes.
heard() {
    for _ in $(seq 200); do
        [[ $(lines | wc -l) -ge $1 ]] && return
        kill -0 "$APP" 2>/dev/null || return
        sleep 0.1
    done
}
heard 1
n=1
for size in extra-extra-extra-large accessibility-extra-extra-extra-large large; do
    # The app rests by then.
    sleep 1
    xcrun simctl ui "$UDID" content_size "$size" || exit 1
    n=$((n + 1))
    heard $n
done

EXPECTED="text size 1.0: a line of 17.0 points in a row of 44.0
text size 1.318: a line of 22.4 points in a row of 58.0
text size 2.818: a line of 47.9 points in a row of 124.0
text size 1.0: a line of 17.0 points in a row of 44.0"
echo "$(lines)"
if [[ "$(lines)" != "$EXPECTED" ]]; then
    printf 'text size: failed, expected\n%s\n' "$EXPECTED"
    exit 1
fi
echo "text size: ok"
