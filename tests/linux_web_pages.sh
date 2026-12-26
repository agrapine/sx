#!/usr/bin/env bash
# Two apps show web pages, each on a headless GNOME compositor of its own. Each
# prints `web pages: ok` when all holds.
#
# - examples/platform/an-app-on-linux-shows-web-pages-under-its-overlays.sx:
#   with SX_WEB_CHECK set, the app gives itself the events of a user and checks
#   the pixels of its window, what the pages hear, and that the processes of a
#   page end with it.
# - examples/platform/an-app-at-rest-on-linux-draws-what-its-web-page-does.sx:
#   the app counts the frames that its page gives it.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/linux_web_pages.sh
#
# Skips on a host without Mutter, WebKitGTK 4.1 or SDL 3.

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

EXAMPLES=(an-app-on-linux-shows-web-pages-under-its-overlays an-app-at-rest-on-linux-draws-what-its-web-page-does)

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

# The app has the runtime directory, the settings and the bus of its own
# session. The compositor ends with the app. The path of a socket holds 107
# bytes at most, so the directory has a short name.
check() {
    local dir=$WORK/$2
    mkdir -p "$dir/home"
    mkdir -m 700 "$dir/run"
    "$SX" build "examples/platform/$1.sx" -o "$dir/app" >"$dir/log" 2>&1 || return 1
    cd "$dir" || return 1
    env -u DISPLAY -u WAYLAND_DISPLAY HOME="$dir/home" XDG_RUNTIME_DIR="$dir/run" GSETTINGS_BACKEND=memory GIO_USE_VFS=local \
        timeout -k 5 110 dbus-run-session -- mutter --headless --wayland --no-x11 --wayland-display sx-pages \
        --virtual-monitor 1280x800 -- env SX_WEB_CHECK=1 timeout -k 5 90 "$dir/app" >"$dir/out" 2>"$dir/log"
    grep -q '^web pages: ok' "$dir/out"
}

checks=()
for i in "${!EXAMPLES[@]}"; do
    check "${EXAMPLES[$i]}" "$i" &
    checks+=($!)
done
failed=0
for i in "${!checks[@]}"; do
    wait "${checks[$i]}"
    ended=$?
    dir=$WORK/$i
    echo "${EXAMPLES[$i]}"
    [[ ! -f $dir/out ]] || cat "$dir/out"
    if [[ $ended != 0 ]]; then
        cat "$dir/log" >&2
        failed=1
    fi
done
exit $failed
