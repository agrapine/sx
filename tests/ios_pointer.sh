#!/bin/bash
# An app on an iPad simulator under a trackpad, a mouse and a hardware keyboard,
# first over the whole screen and then in a window with its buttons: a list and a
# title (examples/platform/an-ipad-app-follows-the-trackpad-…), whose lines this
# checks. XCUIAutomation sends no wheel that clicks.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_pointer.sh          # on an iPad simulator it makes and deletes
#
# SX_IOS_RUNTIME names the runtime, else it is the latest one. Skips where the host
# has no simulator runtime of iPadOS 26 or later.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

BUNDLE_ID=co.swipelab.sxpointer
EXAMPLE=examples/platform/an-ipad-app-follows-the-trackpad-and-lays-its-title-beside-the-buttons-of-its-window.sx

if ! command -v xcrun >/dev/null 2>&1; then
    echo "skip: no xcrun on this host"
    exit 0
fi
RUNTIME="${SX_IOS_RUNTIME:-$(xcrun simctl list runtimes available 2>/dev/null | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+$' \
    | awk -F- '$2 >= 26' | tail -1)}"
if [[ -z "$RUNTIME" ]]; then
    echo "skip: no simulator runtime of iPadOS 26 or later on this host"
    exit 0
fi

SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
WORK="$(mktemp -d)"
UDID=""
APP=""
cleanup() {
    if [[ -n "$APP" ]]; then
        kill "$APP" 2>/dev/null
        wait "$APP" 2>/dev/null
    fi
    if [[ -n "$UDID" ]]; then
        xcrun simctl shutdown "$UDID" >/dev/null 2>&1
        xcrun simctl delete "$UDID" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target ios-sim "$EXAMPLE" -o "$WORK/SxPointer" \
    --bundle "$WORK/SxPointer.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1

for type in $(xcrun simctl list devicetypes | grep -o 'com\.apple\.CoreSimulator\.SimDeviceType\.iPad-Pro-11-[A-Za-z0-9-]*' | sort -r); do
    UDID=$(xcrun simctl create sx-pointer "$type" "$RUNTIME" 2>/dev/null) && break
done
if [[ -z "$UDID" ]]; then
    echo "no iPad simulator could be made with $RUNTIME"
    exit 1
fi
xcrun simctl boot "$UDID" || exit 1
xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
xcrun simctl install "$UDID" "$WORK/SxPointer.app" || exit 1

xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" >"$WORK/log" 2>&1 &
APP=$!
STATUS=0
# The first event of the pointer only shows it. The last touch drags the corner of
# the window from that of the screen.
"$ROOT_DIR/tests/ios_touches.sh" "$UDID" "$BUNDLE_ID" "
    wait 2000
    hover 300 500 310 500 200; wait 500
    hover 300 500 100 290 300 100 290 900; wait 700
    scroll 300 600 0 -200 400; wait 2500
    click 100 300; wait 500
    menu 100 300; wait 700; click 700 1000; wait 700
    press down; wait 300; press up; wait 300
    touch -4 -4 -4 -4 100 500 900 600; wait 1500
    hover 400 500 420 500 300 830 500 300; wait 700" || STATUS=1
kill "$APP" 2>/dev/null
wait "$APP" 2>/dev/null
APP=""
tr -d '\r' <"$WORK/log" >"$WORK/lines"
[[ -n "${SX_POINTER_LOG:-}" ]] && cp "$WORK/lines" "$SX_POINTER_LOG"
# The lines that the log has in this order, among others.
if ! awk 'BEGIN { n = at = 0 } NR == FNR { want[n++] = "^" $0 "$"; next } at < n && $0 ~ want[at] { at++ } END { if (at < n) { print "missing: " want[at]; exit 1 } }' - "$WORK/lines" <<'EOF'
window 834.0 wide, no buttons, content from 32.0
row 5 lit
1 over the page
no row lit
0 over the page
list at 1[0-9][0-9]
list at [3-9][0-9][0-9]
row [0-9]+ opens
1 over the page
0 over the page
row 1 marked
row 0 marked
window [0-9.]+ wide, buttons to 66.0,53.0, content from 53.0
row [0-9]+ lit
no row lit
EOF
then
    tail -60 "$WORK/lines"
    STATUS=1
fi
exit $STATUS
