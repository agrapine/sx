#!/bin/bash
# Set SX_SEED and SX_SEED_SHA256 for the macOS fast gate. Set SX_GAME to
# override the sibling game checkout or SX_BIN to select the game compiler.
#
# Exits 0 if all gates pass; non-zero on any failure.
# Screenshots saved to /tmp/sx-game-{macos,iossim,android}.png.

set -e
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT=$(cd "$(dirname "$0")/.." && pwd)
GAME=$(cd "${SX_GAME:-"$ROOT/../game"}" && pwd)
export SX_STDLIB_PATH="$ROOT/library"
cd "$ROOT"

echo "── 1/4 prepare the host compiler ─────────────────────"
if [ -n "${SX_BIN:-}" ]; then
    SX=$(command -v "$SX_BIN")
    case "$SX" in /*) ;; *) SX="$PWD/$SX" ;; esac
else
    SX="$ROOT/bin/sx"
    args=(--output "$SX")
    if [ -n "${SX_SEED:-}" ] || [ -n "${SX_SEED_SHA256:-}" ]; then
        args+=(--seed "${SX_SEED:?Set SX_SEED}" --sha256 "${SX_SEED_SHA256:?Set SX_SEED_SHA256}")
    fi
    bash scripts/build-selfhost.sh "${args[@]}"
fi
"$SX" --version

echo "── 2/4 check SX ──────────────────────────────────────"
bash tests/run_all.sh --fast

echo "── 3/4 chess: cross-build for all 3 platforms ────────"
# Builds must be serial — sx writes to .sx-tmp/ which would race in parallel.
cd "$GAME"
"$SX" build main.sx                        > /tmp/sx-game-macos-build.log 2>&1 \
    || { echo "macOS build failed:"; cat /tmp/sx-game-macos-build.log; exit 1; }
echo "  macOS    OK"
"$SX" build --target ios-sim main.sx       > /tmp/sx-game-iossim-build.log 2>&1 \
    || { echo "iOS sim build failed:"; cat /tmp/sx-game-iossim-build.log; exit 1; }
echo "  iOS sim  OK"
"$SX" build --target android main.sx       > /tmp/sx-game-android-build.log 2>&1 \
    || { echo "Android build failed:"; cat /tmp/sx-game-android-build.log; exit 1; }
echo "  Android  OK"

echo "── 4/4 chess: launch + screenshot on each platform ───"

# macOS — direct binary launch
./sx-out/macos/SxChess > /tmp/sx-game-macos-run.log 2>&1 &
PID=$!
sleep 5
if ps -p $PID > /dev/null; then
    screencapture -x /tmp/sx-game-macos.png
    kill "$PID" 2>/dev/null
    wait "$PID" 2>/dev/null || true
    echo "  macOS    screenshot saved: /tmp/sx-game-macos.png"
else
    echo "  macOS    process exited early; log:"
    cat /tmp/sx-game-macos-run.log
    exit 1
fi

# iOS sim — requires booted simulator
if xcrun simctl list devices booted 2>/dev/null | grep -q "Booted"; then
    xcrun simctl install booted "$GAME/sx-out/ios/SxChess.app" > /dev/null 2>&1
    xcrun simctl launch booted co.swipelab.sxchess > /dev/null 2>&1
    sleep 5
    xcrun simctl io booted screenshot /tmp/sx-game-iossim.png > /dev/null 2>&1
    echo "  iOS sim  screenshot saved: /tmp/sx-game-iossim.png"
else
    echo "  iOS sim  SKIPPED (no booted simulator)"
fi

# Android — requires connected device. Needs 6s+ for the side panel to render.
if adb devices 2>/dev/null | grep -q "device$"; then
    adb install -r "$GAME/sx-out/android/sxchess.apk" > /dev/null 2>&1
    adb shell am force-stop co.swipelab.sxchess > /dev/null 2>&1
    adb shell am start -n co.swipelab.sxchess/.SxApp > /dev/null 2>&1
    sleep 6
    adb exec-out screencap -p > /tmp/sx-game-android.png 2>/dev/null
    echo "  Android  screenshot saved: /tmp/sx-game-android.png"
else
    echo "  Android  SKIPPED (no connected device)"
fi

cd "$ROOT"
echo ""
echo "═══ all gates pass ═════════════════════════════════════"
echo "screenshots: /tmp/sx-game-{macos,iossim,android}.png"
