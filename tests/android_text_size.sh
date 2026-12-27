#!/bin/bash
# An app on an Android emulator
# (examples/platform/a-page-grows-with-the-text-size-that-the-user-set.sx) hears each
# font size that the user picks while it runs and shows nothing that moves, and Android
# does not start it again. The script picks three, as the Settings app does, and compares
# the factors and the heights that the app logs.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/android_text_size.sh                  # on an emulator it makes and deletes
#   ./tests/android_text_size.sh emulator-5554    # on that booted emulator
#
# Skips where the host has no Android SDK, NDK or JDK.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

PACKAGE=co.swipelab.sxtextsize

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
# The font size that a booted emulator had.
BEFORE=""
cleanup() {
    if [[ -n "$EMU" ]]; then
        "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1
        wait "$EMU" 2>/dev/null
    elif [[ -n "$BEFORE" ]]; then
        "$ADB" -s "$SERIAL" shell settings put system font_scale "$BEFORE" >/dev/null 2>&1
    fi
    if [[ -n "$AVD" ]]; then
        "$AVDMANAGER" delete avd -n "$AVD" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target android examples/platform/a-page-grows-with-the-text-size-that-the-user-set.sx -o "$WORK/libsxtextsize.so" \
    --apk "$WORK/SxTextSize.apk" --bundle-id "$PACKAGE" >/dev/null || exit 1

if [[ -z "$SERIAL" ]]; then
    # The newest image of a phone that the SDK holds.
    IMAGE=$(cd "$SDK" && ls -d system-images/android-*/google_apis*/arm64-v8a 2>/dev/null | sort -V | tail -1)
    if [[ -z "$IMAGE" ]]; then
        echo "skip: no system image with the Google APIs for arm64-v8a"
        exit 0
    fi
    AVD="sx-text-size-$$"
    echo no | "$AVDMANAGER" create avd -n "$AVD" -k "${IMAGE//\//;}" -d pixel_7 >/dev/null 2>&1 || exit 1
    # An even port no running emulator holds.
    PORT=5554
    while "$ADB" devices | grep -q "^emulator-$PORT"; do PORT=$((PORT + 2)); done
    SERIAL="emulator-$PORT"
    "$EMULATOR" -avd "$AVD" -port "$PORT" -no-window -no-audio -no-snapshot -no-boot-anim \
        -gpu host -no-metrics >"$WORK/emulator.log" 2>&1 &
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

BEFORE=$(device shell settings get system font_scale | tr -d '\r')
[[ "$BEFORE" == null ]] && BEFORE=1.0

device install -r "$WORK/SxTextSize.apk" >/dev/null || exit 1
device shell settings put system font_scale 1.0
device shell am force-stop "$PACKAGE"
device logcat -c
device shell am start -W -n "$PACKAGE/co.swipelab.sx.SxBasicActivity" >/dev/null
PID=$(device shell pidof "$PACKAGE" | tr -d '\r')

lines() { device logcat -d -v raw -s sxtextsize | tr -d '\r' | grep '^text size'; }

# Waits until the app logged $1 sizes.
heard() {
    for _ in $(seq 100); do
        [[ $(lines | wc -l) -ge $1 ]] && return
        sleep 0.2
    done
}
heard 1
n=1
for size in 1.3 2.0 1.0; do
    # The app rests by then.
    sleep 1
    device shell settings put system font_scale "$size"
    n=$((n + 1))
    heard $n
done

EXPECTED="text size 1.0: a line of 17.0 points in a row of 44.0
text size 1.3: a line of 22.1 points in a row of 57.2
text size 2.0: a line of 34.0 points in a row of 88.0
text size 1.0: a line of 17.0 points in a row of 44.0"
echo "$(lines)"
if [[ "$(lines)" != "$EXPECTED" ]]; then
    printf 'text size: failed, expected\n%s\n' "$EXPECTED"
    exit 1
fi
if [[ "$(device shell pidof "$PACKAGE" | tr -d '\r')" != "$PID" ]]; then
    echo "text size: failed, the app started again"
    exit 1
fi
echo "text size: ok"
