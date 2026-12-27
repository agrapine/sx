#!/bin/bash
# An app on an Android emulator whose views say what they are
# (examples/platform/talkback-reads-activates-and-scrolls-what-an-android-app-says.sx)
# is checked by its own instrumentation with TalkBack running: the
# instrumentation dumps the window as UI Automator does, which lists each node
# by its text, in order, and through accessibility actions activates a button
# and a switch, types into a field and turns a page of a list each way. It
# asks this script for a touch, which the emulator's touchscreen sends through
# touch exploration, and checks that TalkBack's cursor lands on the node under
# it. It then turns TalkBack off and checks that the nodes go. It turns
# TalkBack on again while the app's UI thread holds, drops the publication
# behind the change of touch exploration, and checks that the app runs on and
# hears none of the change. With TalkBack off from the start, the app checks
# that its first frames say and publish nothing, and the UI Automator dump
# lists none of its nodes.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/android_talkback.sh                  # on an emulator it makes and deletes
#   ./tests/android_talkback.sh emulator-5554    # on that booted emulator
#
# Skips where the host has no Android SDK, NDK or JDK.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

EXAMPLE=examples/platform/talkback-reads-activates-and-scrolls-what-an-android-app-says.sx
PACKAGE=co.swipelab.sxtalkback
IMAGE="system-images;android-34;google_apis;arm64-v8a"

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
INST=""
cleanup() {
    if [[ -n "$INST" ]]; then
        kill "$INST" 2>/dev/null
        wait "$INST" 2>/dev/null
    fi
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

"$SX" build --target android "$EXAMPLE" -o "$WORK/libsxtalkback.so" \
    --apk "$WORK/SxTalkBack.apk" --bundle-id "$PACKAGE" >/dev/null || exit 1

if [[ -z "$SERIAL" ]]; then
    if [[ ! -d "$SDK/system-images/android-34/google_apis/arm64-v8a" ]]; then
        echo "skip: no $IMAGE"
        exit 0
    fi
    AVD="sx-talkback-$$"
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

if ! device shell pm list packages com.google.android.marvin.talkback | grep -q talkback; then
    echo "no TalkBack on $SERIAL"
    exit 1
fi
device install -r "$WORK/SxTalkBack.apk" >/dev/null || exit 1
# TalkBack asks for leave to notify as it starts the first time, in a dialog
# over the app.
device shell pm grant com.google.android.marvin.talkback android.permission.POST_NOTIFICATIONS

STATUS=0

echo "== TalkBack on"
device shell am instrument -w -r "$PACKAGE/$PACKAGE.SxTalkBackCheck" >"$WORK/check.log" 2>&1 &
INST=$!
# The check asks for a touch that touch exploration sees, which only the
# emulator's touchscreen sends: pressed, held past a tap, and let go.
TOUCHED=""
while kill -0 "$INST" 2>/dev/null; do
    if [[ -z "$TOUCHED" ]] && grep -q '^INSTRUMENTATION_STATUS: explore=' "$WORK/check.log"; then
        read -r X Y < <(grep '^INSTRUMENTATION_STATUS: explore=' "$WORK/check.log" | head -1 | sed 's/.*explore=//' | tr -d '\r')
        device emu event mouse "$X" "$Y" 0 1 >/dev/null
        sleep 0.8
        device emu event mouse "$X" "$Y" 0 0 >/dev/null
        TOUCHED=1
    fi
    sleep 0.2
done
wait "$INST"
INST=""
tr -d '\r' <"$WORK/check.log" | sed -n '/^INSTRUMENTATION_RESULT: found=/,/^INSTRUMENTATION_RESULT: talkback=/p' \
    | grep -v '^INSTRUMENTATION_RESULT: dump=' | sed 's/^INSTRUMENTATION_RESULT: found=//'
grep -q '^INSTRUMENTATION_RESULT: talkback=ok' "$WORK/check.log" || STATUS=1

# The dump lists the nodes by their text, in order.
WANT="Settings|Count 0|Add one|Alerts|Name|Password|Volume, 40%|Upload, 25%|Week|Month|Year|0 of 4 characters|Row 1|Row 2"
GOT=$(grep '^INSTRUMENTATION_RESULT: dump=' "$WORK/check.log" | grep -o ' text="[^"]*"' \
    | sed 's/ text="\(.*\)"/\1/' | grep -v '^$' | head -14 | paste -sd '|' -)
echo "dump lists: $GOT"
[[ "$GOT" == "$WANT" ]] || { echo "the dump does not list $WANT"; STATUS=1; }

echo "== TalkBack off"
device shell am force-stop "$PACKAGE"
device logcat -c
device shell am start -n "$PACKAGE/$PACKAGE.SxApp" --es check frames >/dev/null
for _ in $(seq 300); do
    device logcat -d -s sxtalkback | grep -q 'frames: \(ok\|failed\)' && break
    sleep 0.2
done
device logcat -d -s sxtalkback | grep -o 'frame .*\|frames: .*' | tail -3
device logcat -d -s sxtalkback | grep -q 'frames: ok' || STATUS=1
device shell uiautomator dump /sdcard/sx-talkback.xml >/dev/null
if device shell cat /sdcard/sx-talkback.xml | grep -q 'text="Settings"'; then
    echo "UI Automator lists a node with TalkBack off"
    STATUS=1
else
    echo "UI Automator lists no node with TalkBack off"
fi
device shell rm -f /sdcard/sx-talkback.xml
device shell am force-stop "$PACKAGE"

exit $STATUS
