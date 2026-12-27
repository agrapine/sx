#!/bin/bash
# An app of three pages on an Android emulator (tests/ios_pages_app.sx) is swiped
# back by a finger, which monkey plays, and tests/ios_pages_check.sx checks each
# frame that it logs: a slow drag that comes home and one that goes, a flick, a
# drag back and forth, a page that is let go and taken again as it leaves, and a
# drag up the left edge, which scrolls the list. A tap on the page below, while
# the page over it leaves, reaches it. The keyboard of a field stays while a
# finger has its page and as the page comes home, and goes with the page. The
# system shows its buttons, since its own Back gesture starts at the left edge.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/android_pages.sh                  # on an emulator it makes and deletes
#   ./tests/android_pages.sh emulator-5554    # on that booted emulator
#
# Skips where the host has no Android SDK, NDK or JDK.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

PACKAGE=co.swipelab.sxpages
BUTTONS=com.android.internal.systemui.navbar.threebutton
PHONE=pixel_7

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
# Whether the script turned on the buttons of a booted emulator.
TURNED=""
cleanup() {
    if [[ -n "$EMU" ]]; then
        "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1
        wait "$EMU" 2>/dev/null
    elif [[ -n "$TURNED" ]]; then
        "$ADB" -s "$SERIAL" shell cmd overlay disable "$BUTTONS" >/dev/null 2>&1
    fi
    if [[ -n "$AVD" ]]; then
        "$AVDMANAGER" delete avd -n "$AVD" >/dev/null 2>&1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

"$SX" build --target android tests/ios_pages_app.sx -o "$WORK/libsxpages.so" \
    --apk "$WORK/SxPages.apk" --bundle-id "$PACKAGE" >/dev/null || exit 1
"$SX" build tests/ios_pages_check.sx -o "$WORK/check" >/dev/null || exit 1

if [[ -z "$SERIAL" ]]; then
    # The newest image of a phone that the SDK holds.
    IMAGE=$(cd "$SDK" && ls -d system-images/android-*/google_apis*/arm64-v8a 2>/dev/null | sort -V | tail -1)
    if [[ -z "$IMAGE" ]]; then
        echo "skip: no system image with the Google APIs for arm64-v8a"
        exit 0
    fi
    AVD="sx-pages-$$"
    echo no | "$AVDMANAGER" create avd -n "$AVD" -k "${IMAGE//\//;}" -d "$PHONE" >/dev/null 2>&1 || exit 1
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

if device shell cmd overlay list | tr -d '\r' | grep -q "^\[ \] $BUTTONS$"; then
    device shell cmd overlay enable "$BUTTONS" || exit 1
    TURNED=yes
fi
if [[ -n "$AVD" ]]; then
    # Some seconds after the boot the emulator turns on the overlay of its phone,
    # and Android then makes each Activity again.
    for _ in $(seq 300); do
        device shell cmd overlay list | tr -d '\r' | grep -q "^\[x\] com.android.internal.emulation.$PHONE$" && break
        sleep 0.2
    done
fi
device install -r "$WORK/SxPages.apk" >/dev/null || exit 1
DENSITY=$(device shell wm density | tr -d '\r' | grep -o '[0-9]*' | tail -1)

# Writes the monkey script of the touches $1, the lines of tests/ios_touches.sh
# in points from the left and the top. The finger moves each 16 ms.
monkey_script() {
    tr ';' '\n' <<<"$1" | awk -v scale="$(awk "BEGIN { print $DENSITY / 160 }")" '
        function point(action, x, y) {
            printf "DispatchPointer(%d,%d,%d,%.2f,%.2f,1.0,1.0,0,1.0,1.0,0,0)\n", down, down, action, x * scale, y * scale
        }
        BEGIN { print "type= raw events\ncount= 1\nspeed= 1.0\nstart data >>" }
        $1 == "wait" { printf "UserWait(%d)\n", $2 }
        $1 == "touch" {
            down += 1
            x = $2; y = $3
            point(0, x, y)
            for (i = 4; i + 2 <= NF; i += 3) {
                n = int($(i + 2) / 16 + 0.5)
                for (k = 1; k <= n; k++) {
                    print "UserWait(16)"
                    point(2, x + ($i - x) * k / n, y + ($(i + 1) - y) * k / n)
                }
                x = $i; y = $(i + 1)
            }
            print "UserWait(2)"
            point(1, x, y)
        }'
}

STATUS=0
# Plays the touches $2 on the app and checks that the swipes become $3 and that
# the log holds the lines $4.
play() {
    echo "== $1"
    monkey_script "$2" >"$WORK/script"
    device push "$WORK/script" /data/local/tmp/sxpages >/dev/null 2>&1 || exit 1
    device shell am force-stop "$PACKAGE"
    device logcat -c
    device shell am start -W -n "$PACKAGE/co.swipelab.sx.SxBasicActivity" >/dev/null
    # The app logs its width with the first frame.
    for _ in $(seq 150); do
        device logcat -d -v raw -s sxpages | grep -q '^W ' && break
        sleep 0.2
    done
    device shell monkey -p "$PACKAGE" -f /data/local/tmp/sxpages 1 >"$WORK/monkey" 2>&1 || { tail -5 "$WORK/monkey"; STATUS=1; }
    device logcat -d -v raw -s sxpages | tr -d '\r' | grep '^[WTSFKR] ' >"$WORK/lines"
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
    touch 10 500 125 500 48
    wait 2500
    touch 10 500 260 480 400 60 520 300 310 500 300 180 500 150
    wait 1200
    touch 12 700 30 650 60 90 400 300
    wait 1000" " kept gone gone kept" ""
play "a finger right after another" "
    wait 1500
    touch 10 500 200 500 220
    wait 150
    touch 380 500 330 500 80 60 500 300
    wait 1500
    touch 10 500 200 500 220
    wait 50
    touch 10 500 200 500 220
    wait 5000
    touch 10 500 200 500 220
    wait 60
    touch 40 600
    wait 1500" " gone kept gone gone gone" "R Task 1"
play "the keyboard" "
    wait 1500
    touch 200 125
    wait 2500
    touch 10 400 100 400 600 100 400 200
    wait 1200
    touch 10 400 250 400 600 250 400 200
    wait 1500" " kept gone" "K up,K down"
exit $STATUS
