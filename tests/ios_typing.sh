#!/bin/bash
# What a user types on an iPhone simulator into the texts of a page
# (tests/typing_app.sx): with the keyboard on the screen, whose corrections,
# suggestions and swiped words change the text, and which moves the caret by its
# space bar; a word that a long press selects; undo by a swipe of three fingers;
# a hardware keyboard, whose Return sends; and words that the input methods for
# Japanese and Korean compose, with each of the two.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/ios_typing.sh          # on an iPhone simulator it makes and deletes
#
# Skips where the host has no iOS simulator runtime.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1

BUNDLE_ID=co.swipelab.sxtyping

if ! command -v xcrun >/dev/null 2>&1; then
    echo "skip: no xcrun on this host"
    exit 0
fi
RUNTIME="${SX_IOS_RUNTIME:-$(xcrun simctl list runtimes available 2>/dev/null | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+$' | tail -1)}"
if [[ -z "$RUNTIME" ]]; then
    echo "skip: no iOS simulator runtime on this host"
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

"$SX" build --target ios-sim tests/typing_app.sx -o "$WORK/SxTyping" \
    --bundle "$WORK/SxTyping.app" --bundle-id "$BUNDLE_ID" >/dev/null || exit 1

# The touches are for a screen of 402 by 874 points.
UDID=$(xcrun simctl create sx-typing com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$RUNTIME") || exit 1
xcrun simctl boot "$UDID" || exit 1
xcrun simctl bootstatus "$UDID" -b >/dev/null || exit 1
xcrun simctl install "$UDID" "$WORK/SxTyping.app" || exit 1

# Sets a default of the keyboard.
keys() { xcrun simctl spawn "$UDID" defaults write com.apple.keyboard.preferences "$@"; }

# The first keyboard of a simulator shows a page about swiping instead.
keys DidShowContinuousPathIntroduction -bool YES

# The keyboard for the language $1 is the only one. The keyboard shows on the
# screen again after keys of a hardware one.
language() {
    xcrun simctl spawn "$UDID" defaults write -g AppleKeyboards -array "$1"
    keys KeyboardsCurrentAndNext -array "$1" "$1"
    keys AutomaticMinimizationEnabled -bool NO
    keys HardwareKeyboardLastSeen -bool NO
}

STATUS=0
# Plays the touches $2 on the app and checks that its log has the lines $3, in
# this order, among others. A correction can change the case of a letter. While
# the keyboard offers one it takes the touches on the text.
play() {
    echo "== $1"
    xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" >"$WORK/log" 2>&1 &
    APP=$!
    "$ROOT_DIR/tests/ios_touches.sh" "$UDID" "$BUNDLE_ID" "$2" || STATUS=1
    kill "$APP" 2>/dev/null
    wait "$APP" 2>/dev/null
    APP=""
    tr -d '\r' <"$WORK/log" >"$WORK/lines"
    [[ -n "${SX_TYPING_LOG:-}" ]] && cp "$WORK/lines" "$SX_TYPING_LOG.${1// /-}"
    if ! awk 'BEGIN { n = at = 0 } NR == FNR { if ($0 != "") want[n++] = $0; next } at < n && tolower($0) == tolower(want[at]) { at++ } END { if (at < n) { print "missing: " want[at]; exit 1 } }' \
        <(sed 's/^ *//' <<<"$3") "$WORK/lines"; then
        tail -20 "$WORK/lines"
        STATUS=1
    fi
}

NAME="200 87" NOTE="200 122" MESSAGE="200 152"

language "en_US@sw=QWERTY;hw=Automatic"
play "the keyboard on the screen" "
    wait 1500; touch $MESSAGE; wait 2500
    key T; wait 200; key e; key h; wait 300; key space; wait 500
    touch 240 665 111 611 250 356 665 350 356 665 100 312 611 250; wait 900
    key return; wait 500; key X; wait 300
    touch $NAME; wait 800; key B; wait 200; key o; wait 200; key Next:; wait 800; key Y; wait 300
    touch 200 772 200 772 700 140 772 500; wait 500; key z; wait 500
    touch 300 400 150 400 150 + 0 330 430 180 430 150 + 0 350 460 200 460 150; wait 800
    touch 200 169; wait 800; key space; wait 200; key o; wait 200; key k; wait 200; key space; wait 500; touch 25 152 25 152 800; wait 800" "
    | | Teh|
    | | The |
    | | The hello|
    | | The hello/|
    | | The hello/X|
    Bo| | The hello/X|
    name sent
    Bo| Y| The hello/X|
    Bo| z|Y The hello/X|
    Bo| |Y The hello/X|
    Bo| |Y The hello/X ok |
    Bo| |Y [The] hello/X ok "
play "a hardware keyboard" "
    wait 1500; touch $MESSAGE; wait 2500
    type one two; wait 300; press left option; wait 200; press right command; press return shift; wait 300
    type three; press up; wait 200; press left command shift; wait 200; press z command; wait 300
    press return; wait 500; press k command; wait 300" "
    | | One two|
    | | One |two
    | | One two|
    | | One two/|
    | | One two/three|
    | | One t|wo/three
    | | [One t]wo/three
    | | One two|
    message sent One two|
    | | |
    search"
language "ja_JP-Romaji@sw=QWERTY-Japanese;hw=Automatic"
play "Japanese" "
    wait 1500; touch $MESSAGE; wait 2500
    key n; wait 200; key i; wait 200; key h; wait 200; key o; wait 200; key n; wait 200; key g; wait 200; key o; wait 700
    touch 40 563; wait 600; key k; wait 200; key a; wait 500; touch $NOTE; wait 800; key a; wait 500
    touch $MESSAGE; wait 800; type nihonn; wait 600; press space; wait 600; press return; wait 600; press return; wait 500" "
    | | {にほんご|}
    | | 日本語|
    | | 日本語{か|}
    | {あ|} 日本語か|
    | あ| 日本語か{にほん|}
    | あ| 日本語か日本|
    message sent 日本語か日本|
    | あ| |"
language "ko_KR@sw=Korean;hw=Automatic"
play "Korean" "
    wait 1500; touch $MESSAGE; wait 2500
    touch 122 666; wait 250; touch 319 666; wait 250; touch 83 666; wait 250; touch 83 666; wait 250; touch 260 611; wait 250; touch 122 666; wait 400
    key delete; wait 400; type d; wait 500; press return; wait 500" "
    | | 안|
    | | 안녕|
    | | 안녀|
    | | 안녕|
    message sent 안녕|
    | | |"
# The keyboard types over the first syllable of a line with the line break in front.
play "Korean on a second line" "
    wait 1500; touch $MESSAGE; wait 2500
    touch 122 666; wait 250; touch 319 666; wait 250; touch 83 666; wait 400; touch 355 772; wait 400
    touch 122 666; wait 250; touch 319 666; wait 250; touch 83 666; wait 800" "
    | | 안|
    | | 안/|
    | | 안/안|"
exit $STATUS
