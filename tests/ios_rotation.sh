#!/bin/bash
# An app on an iPhone simulator turns to landscape, once drawing with Metal
# and once with GLES
# (examples/platform/a-uikit-rotation-resizes-the-content-with-the-window.sx).
# The app checks that each frame of the turn draws at a size between the
# old size and the new one, with its safe insets at the same point of the
# turn as its size. The simulator's screen is recorded through each
# turn, and tests/ios_rotation_screen.sx checks that each composite of the
# turn shows the app's square unstretched at the center of the screen.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_rotation.sh          # on an iPhone simulator it makes and deletes
#   ./tests/ios_rotation.sh <udid>   # on that booted iPhone simulator
#
# Skips where the host has no iOS simulator runtime or no ffmpeg.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/a-uikit-rotation-resizes-the-content-with-the-window.sx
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
for tool in ffmpeg ffprobe; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "skip: no $tool on this host"
        exit 0
    fi
done

SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
WORK="$(mktemp -d)"
UDID="${1:-}"
MADE=""
RECORDER=""
cleanup() {
    if [[ -n "$RECORDER" ]]; then
        kill -INT "$RECORDER" 2>/dev/null
        wait "$RECORDER" 2>/dev/null
    fi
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
"$SX" build tests/ios_rotation_screen.sx -o "$WORK/screen" >/dev/null || exit 1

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

STATUS=0
for gpu in metal gles; do
    echo "== $gpu"
    VIDEO="$WORK/$gpu.mp4"
    xcrun simctl io "$UDID" recordVideo --codec=h264 --force "$VIDEO" >"$WORK/$gpu.rec" 2>&1 &
    RECORDER=$!
    for _ in $(seq 100); do
        grep -q 'Recording started' "$WORK/$gpu.rec" && break
        sleep 0.1
    done
    OUT=$(SIMCTL_CHILD_SX_GPU=$gpu xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" 2>&1)
    kill -INT "$RECORDER"
    wait "$RECORDER"
    RECORDER=""
    printf '%s\n' "$OUT" | grep -v '^\(20[0-9-]* [0-9:.]* \|co\.swipelab\.\)'
    printf '%s\n' "$OUT" | grep -q '^rotation: ok' || STATUS=1

    # Half the recording's size measures the square to a fraction of a point.
    W=$(ffprobe -v error -select_streams v:0 -show_entries stream=width -of csv=p=0 "$VIDEO")
    H=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 "$VIDEO")
    W=$((W / 2))
    H=$((H / 2))
    ffmpeg -v fatal -y -i "$VIDEO" -fps_mode passthrough -vf "scale=$W:$H" \
        -f rawvideo -pix_fmt rgb24 "$WORK/$gpu.rgb" || exit 1
    "$WORK/screen" "$WORK/$gpu.rgb" "$W" "$H" || STATUS=1
    rm -f "$WORK/$gpu.rgb"
done
exit $STATUS
