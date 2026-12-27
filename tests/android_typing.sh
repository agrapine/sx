#!/bin/bash
# What a user types on an Android emulator into the texts of a page
# (tests/typing_app.sx): with Gboard on the screen, whose suggestions and swiped
# words change the text, and whose return key breaks the line; and with a
# hardware keyboard, whose Return sends. Gboard can type a letter in the other
# case, and some versions compose each word, which the page logs in braces.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/android_typing.sh                  # on an emulator it makes and deletes
#   ./tests/android_typing.sh emulator-5554    # on that booted Pixel 7
#
# Skips where the host has no Android SDK, NDK or JDK.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

PACKAGE=co.swipelab.sxtyping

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
cleanup() {
    if [[ -n "$EMU" ]]; then
        "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1
        wait "$EMU" 2>/dev/null
    fi
    if [[ -n "$AVD" ]]; then
        "$AVDMANAGER" delete avd -n "$AVD" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target android tests/typing_app.sx -o "$WORK/libsxtyping.so" \
    --apk "$WORK/SxTyping.apk" --bundle-id "$PACKAGE" >/dev/null || exit 1

if [[ -z "$SERIAL" ]]; then
    # The newest image of a phone that the SDK holds.
    IMAGE=$(cd "$SDK" && ls -d system-images/android-*/google_apis*/arm64-v8a 2>/dev/null | sort -V | tail -1)
    if [[ -z "$IMAGE" ]]; then
        echo "skip: no system image with the Google APIs for arm64-v8a"
        exit 0
    fi
    AVD="sx-typing-$$"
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

device install -r "$WORK/SxTyping.apk" >/dev/null || exit 1
# Gboard shows beside the hardware keyboard of the emulator.
device shell settings put secure show_ime_with_hard_keyboard 1
device logcat -c
device shell am start -W -n "$PACKAGE/co.swipelab.sx.SxBasicActivity" >/dev/null

# A tap at a point of the screen in thirds of its pixels.
tap() {
    device shell input tap $(($1 * 3)) $(($2 * 3))
    sleep 0.4
}
T="162 571" E="90 571" H="215 623" RETURN="331 726"

# A finger swipes over the points $@ without a lift.
swipe() {
    {
        printf 'type= raw events\ncount= 1\nspeed= 1.0\nstart data >>\n'
        printf '%s\n' "$@" | awk '
            function point(action, x, y) { printf "DispatchPointer(1,1,%d,%.1f,%.1f,1.0,1.0,0,1.0,1.0,0,0)\nUserWait(16)\n", action, x * 3, y * 3 }
            NR == 1 { point(0, $1, $2) }
            NR > 1 { for (i = 1; i <= 12; i++) point(2, x + ($1 - x) * i / 12, y + ($2 - y) * i / 12) }
            { x = $1; y = $2 }
            END { point(1, x, y) }'
    } >"$WORK/swipe"
    device push "$WORK/swipe" /data/local/tmp/sxtyping >/dev/null 2>&1
    device shell monkey -p "$PACKAGE" -f /data/local/tmp/sxtyping 1 >/dev/null 2>&1
    sleep 1.5
}
# Keys of the hardware keyboard, held together.
keys() {
    if (($# > 1)); then device shell input keycombination "${@/#/KEYCODE_}"; else device shell input keyevent "KEYCODE_$1"; fi
    sleep 0.6
}

drew() { device logcat -d -v raw -s sxtyping | grep -q '^| | |'; }
typing() { device shell dumpsys input_method | grep -q 'mInputShown=true'; }

for _ in $(seq 150); do
    drew && break
    sleep 0.2
done
# The splash screen goes, and the page moves clear of the system bars. A touch
# that comes before that reaches no field.
for _ in $(seq 10); do
    sleep 2
    tap 180 118
    sleep 2
    typing && break
done
sleep 1
tap $T; tap $E; tap $H; tap $RETURN
swipe "215 623" "90 571" "321 623" "324 626" "305 571"
keys DPAD_LEFT
keys CTRL_LEFT DPAD_LEFT
keys CTRL_LEFT Z
keys CTRL_LEFT Y
keys ENTER
keys X

device logcat -d -v raw -s sxtyping | tr -d '\r{}' >"$WORK/lines"
WANT='| | T|
| | Te|
| | Teh|
| | Teh/|
| | Teh/Hello|
| | Teh/Hell|o
| | Teh/|Hello
| | |
| | Teh/Hello|
message sent Teh/Hello|
| | |
| | x|'
if ! awk 'BEGIN { n = at = 0 } NR == FNR { want[n++] = $0; next } at < n && tolower($0) == tolower(want[at]) { at++ } END { if (at < n) { print "missing: " want[at]; exit 1 } }' <(echo "$WANT") "$WORK/lines"; then
    cat "$WORK/lines"
    exit 1
fi
echo "typing: ok"
