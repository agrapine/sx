#!/bin/bash
# Builds the `io.Dispatch` example of the corpus for the iOS simulator, runs it
# in a simulator device of its own, and compares its output with the snapshot
# of the example. Run from the root of the repository, after building SX, on
# macOS with Xcode and an iOS simulator runtime. The device is deleted at the
# end.
set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"
name=the-tasks-of-an-io-dispatch-run-as-fibers-on-gcd-and-wait-on-dispatch-sources
work=$(mktemp -d)
"${SX_BIN:-$PWD/bin/sx}" build --target ios-sim "examples/concurrency/$name.sx" -o "$work/$name"
device=$(xcrun simctl create "sx-io-dispatch-$$" "iPhone 17")
trap 'xcrun simctl shutdown "$device" >/dev/null 2>&1 || true; xcrun simctl delete "$device" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b >/dev/null
xcrun simctl spawn "$device" "$work/$name" > "$work/out.txt"
if diff "$work/out.txt" "examples/concurrency/expected/$name.stdout"; then
    echo "the iOS simulator gives the snapshot of $name"
else
    echo "the iOS simulator output differs from the snapshot of $name"
    exit 1
fi
