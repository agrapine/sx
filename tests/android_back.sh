#!/bin/bash
# An app of three pages (tests/back_app.sx) goes back on an Android emulator, by the
# Back gesture from the left edge and by the button. The page lies as far as the
# gesture is in each frame, comes home when the user takes it back, and goes when they
# let go. A dialog and the keyboard close before a page moves, also where the app
# began to take Back under the keyboard. From the first page Back leaves the app, and
# only there does the system show what lies under the app during the gesture.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/android_back.sh                  # on an emulator it makes and deletes
#   ./tests/android_back.sh emulator-5554    # on that booted emulator
#
# Skips where the host has no Android SDK, NDK or JDK. The gesture needs Android 14: on
# an emulator with an older one the button alone goes back.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

PACKAGE=co.swipelab.sxback
GESTURES=com.android.internal.systemui.navbar.gestural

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
# Whether the script turned on the gestures of a booted emulator.
TURNED=""
cleanup() {
    if [[ -n "$EMU" ]]; then
        "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1
        wait "$EMU" 2>/dev/null
    elif [[ -n "$TURNED" ]]; then
        "$ADB" -s "$SERIAL" shell cmd overlay disable "$GESTURES" >/dev/null 2>&1
    fi
    if [[ -n "$AVD" ]]; then
        "$AVDMANAGER" delete avd -n "$AVD" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target android tests/back_app.sx -o "$WORK/libsxback.so" \
    --apk "$WORK/SxBack.apk" --bundle-id "$PACKAGE" >/dev/null || exit 1

if [[ -z "$SERIAL" ]]; then
    # The newest image of a phone that the SDK holds.
    IMAGE=$(cd "$SDK" && ls -d system-images/android-*/google_apis*/arm64-v8a 2>/dev/null | sort -V | tail -1)
    if [[ -z "$IMAGE" ]]; then
        echo "skip: no system image with the Google APIs for arm64-v8a"
        exit 0
    fi
    AVD="sx-back-$$"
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

API=$(device shell getprop ro.build.version.sdk | tr -d '\r')
if device shell cmd overlay list 2>/dev/null | tr -d '\r' | grep -q "^\[ \] $GESTURES$"; then
    device shell cmd overlay enable "$GESTURES" || exit 1
    TURNED=yes
fi
device install -r "$WORK/SxBack.apk" >/dev/null || exit 1
DENSITY=$(device shell wm density | tr -d '\r' | grep -o '[0-9]*' | tail -1)

STATUS=0
fail() { echo "FAILED: $1"; STATUS=1; }

log() { device logcat -d -v raw -s sxback | tr -d '\r' | grep '^[WPBSFKDEL]\( \|$\)'; }
# What happened since the last step but for the frames and the steps of the gesture. The
# system lets the gesture lag behind the finger, so where the finger lifts at once the
# page may not get to `ready`. A finger that starts at the edge can take the page of the
# app before the system takes the finger.
happened() { log | grep -v '^[WF] \|^B [0-9]\|^S ready' | paste -sd, - | sed 's/^S began,S kept,*//'; }
# Waits until $2 happened, and nothing more.
expect() {
    local got
    for _ in $(seq 50); do
        got=$(happened)
        [[ "$got" == "$2" ]] && break
        sleep 0.2
    done
    sleep 0.5
    got=$(happened)
    echo "$1: $got"
    [[ "$got" == "$2" ]] || fail "expected: $2"
}

launch() {
    device shell am force-stop "$PACKAGE"
    device logcat -c
    device shell am start -W -n "$PACKAGE/co.swipelab.sx.SxBasicActivity" >/dev/null
    expect "the app starts" "P 3"
    WIDTH=$(log | sed -n 's/^W //p' | tail -1)
    # The window slides in.
    sleep 1
}

px() { awk "BEGIN { print int($1 * $DENSITY / 160) }"; }
tap() { device logcat -c; device shell input tap "$(px "$1")" "$(px "$2")"; }
hold() { device logcat -c; device shell input swipe "$(px "$1")" "$(px "$2")" "$(px "$1")" "$(px "$2")" 900; }
press() { device logcat -c; device shell input keyevent KEYCODE_BACK; }
# A finger goes from the left edge to each of the places $1, in points, and stays there.
pull() {
    device logcat -c
    local moves=""
    for x in $1; do moves+="input motionevent MOVE $(px "$x") $(px 500);"; done
    device shell "input motionevent DOWN 1 $(px 500); $moves"
}
lift() { device shell input motionevent UP "$(px "$1")" "$(px 500)"; }
# Goes back by the gesture, or by the button where Android tells of no gesture.
back() {
    if [[ "$API" -lt 34 ]]; then press; return; fi
    pull "10 30 60 100 140 180"
    lift 180
}

# Each frame has the page as far as the gesture is, and then on its way home or out.
frames() {
    log | awk -v goes="$1" -v width="$WIDTH" '
        $1 == "B" && $2 ~ /^[0-9]/ { far = $2; held = 1; moves += 1 }
        $1 == "B" && $2 !~ /^[0-9]/ { held = 0; ended = 1; last = far * width }
        $1 == "F" && held { off = $2 - far * width; if (off < 0) off = -off; if (off > most) most = off }
        $1 == "F" && ended { if (goes ? $2 < last - 0.05 : $2 > last + 0.05) turns = 1; last = $2 }
        END {
            printf "%d steps of the gesture, the page at most %.2f points off%s\n", moves, most, turns ? ", and it turns round" : ""
            exit !(moves > 4 && most < 0.05 && !turns)
        }' || fail "the page does not follow the gesture"
}

# Whether the app covers the left edge of the screen. Its pages are red and green.
covered() {
    device exec-out screencap >"$WORK/screen"
    local width height
    read -r width height <<<"$(od -An -td4 -N8 "$WORK/screen")"
    read -r red green blue <<<"$(od -An -tu1 -j $((16 + (height * 6 / 10 * width + 8) * 4)) -N3 "$WORK/screen")"
    [[ "$red" -gt 150 && "$blue" -lt 80 ]]
}
front() { device shell dumpsys window | tr -d '\r' | grep mCurrentFocus | grep -q "$PACKAGE/"; }

launch
if [[ "$API" -ge 34 ]]; then
    # The system takes gestures only some time after its boot.
    for _ in $(seq 30); do
        pull "10 30 60 100 60 4"
        lift 4
        sleep 1
        log | grep -q '^B cancelled' && break
    done
    launch
    pull "10 30 60 100 140 180"
    sleep 0.5
    covered || fail "the system shows what lies under the app, which takes Back"
    device shell "input motionevent MOVE $(px 90) $(px 500); input motionevent MOVE $(px 4) $(px 500)"
    lift 4
    expect "the user takes the gesture back" "S began,B cancelled,S kept"
    frames 0
    back
    expect "the user goes back by the gesture" "S began,B done,S popped,P 2,S gone"
    frames 1
else
    press
    expect "the user goes back by the button" "B done,S popped,P 2,S gone"
fi
press
expect "the user goes back by the button" "B done,S popped,P 1,S gone"
if [[ "$API" -ge 35 ]]; then
    pull "10 30 60 100 140 180"
    sleep 0.5
    covered && fail "the system shows nothing under the app, which takes no Back"
    device shell "input motionevent MOVE $(px 90) $(px 500); input motionevent MOVE $(px 4) $(px 500)"
    lift 4
    expect "the user stays in the app" ""
    front || fail "the app went"
fi
back
expect "the user leaves the app from the first page" "L"
front && fail "the app stays in front"

launch
tap 48 182
expect "a dialog opens" "D open"
back
expect "Back closes the dialog" "B done,D closed"
press
expect "and then moves the page" "B done,S popped,P 2,S gone"
tap 48 242
expect "the page is edited" "E on"
back
expect "Back ends the edit" "B done,E off"
tap 200 122
expect "a field takes the focus" "K up"
back
expect "Back closes the keyboard" "K down"
hold 60 296
sleep 1
back
expect "Back closes the toolbar of a selected text" ""
press
expect "and then moves the page" "B done,S popped,P 1,S gone"

tap 200 122
expect "the first page is edited once the keyboard is up" "K up,E on"
press
expect "Back closes the keyboard" "K down"
press
expect "Back ends the edit" "B done,E off"
press
expect "Back leaves the app" "L"
front && fail "the app stays in front"

[[ "$STATUS" == 0 ]] && echo "back: ok"
exit $STATUS
