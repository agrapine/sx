#!/usr/bin/env bash
# Assistive technology has an app on a headless GNOME compositor with an
# accessibility bus: examples/platform/orca-reads-and-acts-on-what-an-sdl-app-on-linux-says.sx.
# tests/linux_atspi.py drives it with the client library of AT-SPI in one session,
# and has Orca read it in another. Each prints `at-spi: ok` when all holds.
#
# Usage:
#   export SX_BIN=/path/to/sx
#   ./tests/linux_atspi.sh
#
# Skips on a host without Mutter, SDL 3 or the client library of AT-SPI, and what
# Orca reads on a host without Orca.

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

EXAMPLE=orca-reads-and-acts-on-what-an-sdl-app-on-linux-says

if [[ $(uname -s) != Linux ]]; then
    echo "skip: this host is not Linux"
    exit 0
fi
for tool in mutter dbus-daemon dbus-run-session python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "skip: no $tool on this host"
        exit 0
    fi
done
LIBRARIES=$(PATH="$PATH:/sbin:/usr/sbin" ldconfig -p)
if [[ $LIBRARIES != *libSDL3.so* ]]; then
    echo "skip: no libSDL3.so on this host"
    exit 0
fi
if ! python3 -c 'import gi; gi.require_version("Atspi", "2.0"); from gi.repository import Atspi' 2>/dev/null; then
    echo "skip: no client library of AT-SPI for Python on this host"
    exit 0
fi

modes=(client)
# A user has one Orca at a time.
if ! command -v orca >/dev/null 2>&1; then
    echo "skip: no Orca on this host"
elif pgrep -u "$(id -u)" -x orca >/dev/null; then
    echo "skip: an Orca of this user runs already"
else
    modes+=(orca)
fi

SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$SX" build "examples/platform/$EXAMPLE.sx" -o "$WORK/app" >"$WORK/log" 2>&1 || {
    cat "$WORK/log" >&2
    exit 1
}

# The app has the runtime directory, the settings and the buses of its own
# session, and the compositor ends with the check. The accessibility bus is a
# dbus-daemon: a dbus-broker needs the systemd of the user.
check() {
    local dir=$WORK/$1
    mkdir -p "$dir/home"
    mkdir -m 700 "$dir/run"
    # shellcheck disable=SC2016
    env -u DISPLAY -u WAYLAND_DISPLAY HOME="$dir/home" XDG_RUNTIME_DIR="$dir/run" GSETTINGS_BACKEND=memory GIO_USE_VFS=local \
        ATSPI_DBUS_IMPLEMENTATION=dbus-daemon \
        timeout -k 5 90 dbus-run-session -- mutter --headless --wayland --no-x11 --wayland-display sx-atspi \
        --virtual-monitor 1280x800 -- bash -c '"$1" & app=$!; python3 "$2" "$3" "$4"; kill $app' \
        _ "$WORK/app" tests/linux_atspi.py "$1" "$dir/orca.log" >"$dir/out" 2>"$dir/log"
    grep -q '^at-spi: ok' "$dir/out"
}

checks=()
for mode in "${modes[@]}"; do
    check "$mode" &
    checks+=($!)
done
failed=0
for i in "${!checks[@]}"; do
    wait "${checks[$i]}"
    ended=$?
    dir=$WORK/${modes[$i]}
    echo "${modes[$i]}"
    cat "$dir/out"
    if [[ $ended != 0 ]]; then
        cat "$dir/log" >&2
        failed=1
    fi
done
exit $failed
