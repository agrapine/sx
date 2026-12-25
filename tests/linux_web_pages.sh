#!/usr/bin/env bash
# An app on a headless GNOME compositor shows three web pages in its layout
# (examples/platform/an-app-on-linux-shows-web-pages-under-its-overlays.sx).
# With SX_WEB_CHECK set, the app gives itself the events of a user and checks
# the pixels of its window, what the pages hear, and that the processes of a
# page end with it. It prints `web pages: ok` when all holds.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/linux_web_pages.sh
#
# Skips on a host without Mutter, WebKitGTK 4.1 or SDL 3.

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

EXAMPLE=examples/platform/an-app-on-linux-shows-web-pages-under-its-overlays.sx

if [[ $(uname -s) != Linux ]]; then
    echo "skip: this host is not Linux"
    exit 0
fi
for tool in mutter dbus-run-session; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "skip: no $tool on this host"
        exit 0
    fi
done
LIBRARIES=$(PATH="$PATH:/sbin:/usr/sbin" ldconfig -p)
for library in libwebkit2gtk-4.1.so.0 libSDL3.so; do
    if [[ $LIBRARIES != *"$library"* ]]; then
        echo "skip: no $library on this host"
        exit 0
    fi
done

SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$SX" build "$EXAMPLE" -o "$WORK/pages" >/dev/null || exit 1

# The app has the runtime directory, the settings and the bus of its own
# session. The compositor ends with the app.
mkdir -m 700 "$WORK/run" "$WORK/home"
cd "$WORK" || exit 1
OUT=$(env -u DISPLAY -u WAYLAND_DISPLAY HOME="$WORK/home" XDG_RUNTIME_DIR="$WORK/run" GSETTINGS_BACKEND=memory GIO_USE_VFS=local \
    timeout -k 5 110 dbus-run-session -- mutter --headless --wayland --no-x11 --wayland-display sx-pages \
    --virtual-monitor 1280x800 -- env SX_WEB_CHECK=1 timeout -k 5 90 "$WORK/pages" 2>"$WORK/log")
printf '%s\n' "$OUT"
if ! printf '%s\n' "$OUT" | grep -q '^web pages: ok'; then
    cat "$WORK/log" >&2
    exit 1
fi
