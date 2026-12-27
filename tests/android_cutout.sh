#!/bin/bash
# An app on an Android emulator that shows a display cutout
# (examples/platform/an-android-app-draws-under-the-display-cutout.sx) draws
# to the screen's edges. The emulator shows the hole-punch cutout of its
# overlay, in portrait. The safe insets the app logs clear the cutout's, and
# a screenshot shows the app's green over all of the cutout's band
# (tests/android_cutout_screen.sx).
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/android_cutout.sh                  # on an emulator it makes and deletes
#   ./tests/android_cutout.sh emulator-5554    # on that booted emulator
#
# Skips where the host has no Android SDK, NDK or JDK.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/an-android-app-draws-under-the-display-cutout.sx
PACKAGE=co.swipelab.sxcutout
IMAGE="system-images;android-34;google_apis;arm64-v8a"
OVERLAY=com.android.internal.display.cutout.emulation.hole

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$SDK" || ! -x "$SDK/platform-tools/adb" || ! -x "$SDK/emulator/emulator" ]]; then
    echo "skip: no Android SDK with platform-tools and the emulator"
    exit 0
fi
if [[ -z "${ANDROID_NDK_HOME:-}" || ! -d "${ANDROID_NDK_HOME:-}" ]]; then
    echo "skip: no Android NDK"
    exit 0
fi
if ! command -v javac >/dev/null 2>&1 && [[ ! -x "${JAVA_HOME:-}/bin/javac" ]]; then
    echo "skip: no JDK"
    exit 0
fi
ADB="$SDK/platform-tools/adb"
EMULATOR="$SDK/emulator/emulator"
AVDMANAGER="$SDK/cmdline-tools/latest/bin/avdmanager"

SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
WORK="$(mktemp -d)"
SERIAL="${1:-}"
AVD=""
EMU=""
# The rotation of a booted emulator, `free` or `lock <n>`, which the script
# puts back.
ROTATION=""
cleanup() {
    if [[ -n "$EMU" ]]; then
        "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1
        wait "$EMU" 2>/dev/null
    elif [[ -n "$ROTATION" ]]; then
        "$ADB" -s "$SERIAL" shell cmd overlay disable "$OVERLAY" >/dev/null 2>&1
        "$ADB" -s "$SERIAL" shell wm user-rotation $ROTATION >/dev/null 2>&1
    fi
    if [[ -n "$AVD" ]]; then
        "$AVDMANAGER" delete avd -n "$AVD" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target android "$EXAMPLE" -o "$WORK/libsxcutout.so" \
    --apk "$WORK/SxCutout.apk" --bundle-id "$PACKAGE" >/dev/null || exit 1
"$SX" build tests/android_cutout_screen.sx -o "$WORK/screen" >/dev/null || exit 1

if [[ -z "$SERIAL" ]]; then
    if [[ ! -d "$SDK/system-images/android-34/google_apis/arm64-v8a" ]]; then
        echo "skip: no $IMAGE"
        exit 0
    fi
    AVD="sx-cutout-$$"
    echo no | "$AVDMANAGER" create avd -n "$AVD" -k "$IMAGE" -d pixel_7 >/dev/null || exit 1
    # An even port no running emulator holds.
    PORT=5554
    while "$ADB" devices | grep -q "^emulator-$PORT"; do PORT=$((PORT + 2)); done
    SERIAL="emulator-$PORT"
    "$EMULATOR" -avd "$AVD" -port "$PORT" -no-window -no-audio -no-snapshot -no-boot-anim \
        -gpu swiftshader_indirect -no-metrics >"$WORK/emulator.log" 2>&1 &
    EMU=$!
    for _ in $(seq 300); do
        [[ "$("$ADB" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == "1" ]] && break
        kill -0 "$EMU" 2>/dev/null || break
        sleep 1
    done
    if [[ "$("$ADB" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" != "1" ]]; then
        echo "the emulator did not boot"
        tail -5 "$WORK/emulator.log"
        exit 1
    fi
fi

device() { "$ADB" -s "$SERIAL" "$@"; }

if [[ -z "$EMU" ]]; then
    ROTATION=$(device shell wm user-rotation | tr -d '\r')
fi
device install -r "$WORK/SxCutout.apk" >/dev/null || exit 1
device shell cmd overlay enable "$OVERLAY" || exit 1

device shell wm user-rotation lock 0
# The cutout's safe insets, Rect(left, top - right, bottom), once the display
# shows the cutout.
CL=0 CT=0 CR=0 CB=0
for _ in $(seq 50); do
    read -r CL CT CR CB < <(device shell dumpsys window displays \
        | grep -o 'DisplayCutout{insets=Rect([0-9]*, [0-9]* - [0-9]*, [0-9]*)' | head -1 \
        | sed 's/.*Rect(\([0-9]*\), \([0-9]*\) - \([0-9]*\), \([0-9]*\))/\1 \2 \3 \4/')
    ((CL + CT + CR + CB > 0)) && break
    sleep 0.2
done
echo "cutout: top $CT left $CL bottom $CB right $CR"
if ((CL + CT + CR + CB == 0)); then
    echo "the display shows no cutout"
    exit 1
fi
device logcat -c
device shell am start -n "$PACKAGE/co.swipelab.sx.SxBasicActivity" >/dev/null
# The app's frames settle once two logged in a row agree.
LINE=""
for _ in $(seq 150); do
    sleep 0.2
    LAST=$(device logcat -d -s sxcutout | grep -o 'frame [0-9]* [0-9]* insets [0-9 ]*' | tail -2 | tr -d '\r')
    [[ $(printf '%s\n' "$LAST" | wc -l) -eq 2 ]] || continue
    [[ $(printf '%s\n' "$LAST" | sort -u | wc -l) -eq 1 ]] || continue
    read -r _ W H _ TOP LEFT BOTTOM RIGHT <<<"$(printf '%s\n' "$LAST" | head -1)"
    LINE="$W by $H, safe insets top $TOP left $LEFT bottom $BOTTOM right $RIGHT"
    break
done
if [[ -z "$LINE" ]]; then
    echo "the app logged no settled frame"
    exit 1
fi
echo "app: $LINE"
STATUS=0
if ((TOP < CT || LEFT < CL || BOTTOM < CB || RIGHT < CR)); then
    echo "the app's safe insets do not clear the cutout"
    STATUS=1
fi
device exec-out screencap >"$WORK/screen.raw"
"$WORK/screen" "$WORK/screen.raw" "$CT" "$CL" "$CR" "$BOTTOM" || STATUS=1
device shell am force-stop "$PACKAGE"

exit $STATUS
