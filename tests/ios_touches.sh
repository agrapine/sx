#!/bin/bash
# Touches the screen of a booted iPhone or iPad simulator, as fingers and the
# pointer of an iPad do, while an app runs there: through UIKit's gesture
# recognizers and the system's keyboard.
#
# Usage:
#   ./tests/ios_touches.sh <udid> <bundle id> '<touches>'
#
# The touches are lines, or parts between semicolons, in the points of the
# upright screen, from its right and its bottom edge where negative:
#   touch <x> <y> [<x> <y> <ms>]...   a finger goes down, moves to each further
#                                     point in its time, and lifts
#         [+ <ms> <x> <y> ...]...     another finger so long after the first, while
#                                     that is down
#   until <count> <word>              the app has written so many lines that begin with
#                                     the word, to the file that SX_TOUCHES_LOG names;
#                                     it has 30 seconds for them
#   key <name>                        a tap on a key of the keyboard: `key Return`
#   press <key> [<modifier>]...       a key of a hardware keyboard, by its name or
#                                     its character: `press left option shift`
#   type <text>                       the keys of a hardware keyboard for a text
#   hover <x> <y> [<x> <y> <ms>]...   the pointer of an iPad comes to a point, and to
#                                     each further one after its time
#   click <x> <y> [<x> <y> <ms>]...   its first button goes down there, and up at the
#                                     last point
#   menu <x> <y>                      a click of its second button
#   scroll <x> <y> <dx> <dy> <ms>     two fingers on a trackpad move the content under
#                                     the pointer so far in their time
#   wait <ms>
#
# It builds a UI test bundle in the runner of Xcode, which needs no project.

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

UDID="${1:?the simulator}"
BUNDLE_ID="${2:?the app}"
TOUCHES="${3:?the touches}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLATFORM="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)" || exit 1
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)" || exit 1
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

RUNNER="$WORK/Touches-Runner.app"
TEST="$RUNNER/PlugIns/Touches.xctest"
cp -R "$PLATFORM/Developer/Library/Xcode/Agents/XCTRunner.app" "$RUNNER" || exit 1
mv "$RUNNER/XCTRunner" "$RUNNER/Touches-Runner"
mkdir -p "$TEST"
plist() { /usr/libexec/PlistBuddy -c "$2" "$1" >/dev/null; }
plist "$RUNNER/Info.plist" "Set :CFBundleExecutable Touches-Runner"
plist "$RUNNER/Info.plist" "Set :CFBundleName Touches-Runner"
plist "$RUNNER/Info.plist" "Set :CFBundleIdentifier co.swipelab.sxtouches.xctrunner"
plist "$TEST/Info.plist" "Add :CFBundleExecutable string Touches"
plist "$TEST/Info.plist" "Add :CFBundleIdentifier string co.swipelab.sxtouches"
plist "$TEST/Info.plist" "Add :CFBundlePackageType string BNDL"

xcrun --sdk iphonesimulator clang -bundle -fobjc-arc -target "$(uname -m)-apple-ios17.0-simulator" -isysroot "$SDK" \
    -F "$PLATFORM/Developer/Library/Frameworks" -L "$PLATFORM/Developer/usr/lib" \
    -framework XCTest -framework XCUIAutomation -framework Foundation -framework CoreGraphics \
    "$ROOT_DIR/tests/ios_touches.m" -o "$TEST/Touches" || exit 1
codesign --force --sign - --timestamp=none "$TEST" >/dev/null 2>&1 || exit 1
codesign --force --sign - --timestamp=none "$RUNNER" >/dev/null 2>&1 || exit 1

RUN="$WORK/touches.xctestrun"
FRAMEWORKS="__PLATFORMS__/iPhoneSimulator.platform/Developer/Library/Frameworks:__PLATFORMS__/iPhoneSimulator.platform/Developer/Library/PrivateFrameworks"
for entry in \
    "TestBundlePath string __TESTHOST__/PlugIns/Touches.xctest" \
    "TestHostPath string __TESTROOT__/Touches-Runner.app" \
    "TestHostBundleIdentifier string co.swipelab.sxtouches.xctrunner" \
    "IsUITestBundle bool true" \
    "IsXCTRunnerHostedTestBundle bool true" \
    "UseUITargetAppProvidedByTests bool true" \
    "TestingEnvironmentVariables dict" \
    "TestingEnvironmentVariables:DYLD_FRAMEWORK_PATH string $FRAMEWORKS" \
    "TestingEnvironmentVariables:DYLD_LIBRARY_PATH string __PLATFORMS__/iPhoneSimulator.platform/Developer/usr/lib" \
    "TestingEnvironmentVariables:SX_TOUCHES_APP string $BUNDLE_ID" \
    "TestingEnvironmentVariables:SX_TOUCHES_LOG string ${SX_TOUCHES_LOG:-}" \
    "TestingEnvironmentVariables:SX_TOUCHES string $(tr '\n' ';' <<<"$TOUCHES")"; do
    plist "$RUN" "Add :Touches:$entry" || exit 1
done

if ! xcodebuild test-without-building -xctestrun "$RUN" -destination "id=$UDID" \
    -resultBundlePath "$WORK/result.xcresult" >"$WORK/log" 2>&1; then
    grep 'error:' "$WORK/log" || cat "$WORK/log"
    exit 1
fi
