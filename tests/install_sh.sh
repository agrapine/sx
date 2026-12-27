#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_SH="$ROOT_DIR/scripts/install.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sx-install-test.XXXXXX")"
SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

os="$(uname -s)"
arch="$(uname -m)"
case "$os" in
    Darwin) os="darwin" ;;
    Linux)  os="linux" ;;
    *) echo "error: unsupported OS '$os'" >&2; exit 1 ;;
esac
case "$arch" in
    arm64|aarch64) arch="arm64" ;;
    x86_64|amd64)  arch="x86_64" ;;
    *) echo "error: unsupported arch '$arch'" >&2; exit 1 ;;
esac
PLATFORM="${os}-${arch}"

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

make_archive() {
    local ver="$1"
    local out_dir="$2"
    local exit_code="${3:-0}"
    local stem="sx-${ver}-${PLATFORM}"
    local stage="$TMP_DIR/stage-${ver}"
    rm -rf "$stage"
    mkdir -p "$stage/$stem/bin" "$stage/$stem/library/modules"
    cat > "$stage/$stem/bin/sx" <<EOF
#!/bin/sh
if [ "${exit_code}" -ne 0 ]; then
    printf 'cannot execute sx %s\n' '${ver}' >&2
    exit ${exit_code}
fi
if [ "\${1:-}" = "--version" ]; then
    printf 'sx %s\n' '${ver}'
    exit 0
fi
printf 'stub %s %s\n' '${ver}' "\$*"
EOF
    chmod +x "$stage/$stem/bin/sx"
    printf '// stdlib %s\n' "$ver" > "$stage/$stem/library/modules/std.sx"
    printf '%s\n' "$ver" > "$stage/$stem/MARKER_${ver}"
    mkdir -p "$out_dir"
    COPYFILE_DISABLE=1 tar -czf "$out_dir/${stem}.tar.gz" -C "$stage" "$stem"
    printf '%s  %s.tar.gz\n' "$(sha256_file "$out_dir/${stem}.tar.gz")" "$stem" > "$out_dir/SHA256SUMS"
}

SITE="$TMP_DIR/site"
make_archive "0.1.0" "$SITE/releases/download/v0.1.0"
make_archive "0.2.0" "$SITE/releases/latest/download"
make_archive "0.3.0" "$SITE/releases/download/v0.3.0" 127

PORT_FILE="$TMP_DIR/port"
python3 - "$SITE" "$PORT_FILE" <<'PY' &
import functools, http.server, sys
site, port_file = sys.argv[1], sys.argv[2]
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=site))
with open(port_file, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY
SERVER_PID=$!

for _ in $(seq 1 50); do
    [ -s "$PORT_FILE" ] && break
    sleep 0.1
done
PORT="$(cat "$PORT_FILE")"
BASE_URL="http://127.0.0.1:${PORT}/releases"

# Clean install of latest into default ~/.local/{sx,bin}.
HOME_A="$TMP_DIR/home-a"
mkdir -p "$HOME_A"
out="$(HOME="$HOME_A" SX_RELEASE_URL="$BASE_URL" sh "$INSTALL_SH")"
printf '%s\n' "$out" | grep -qx 'sx 0.2.0'
[ -L "$HOME_A/.local/bin/sx" ]
[ "$(readlink "$HOME_A/.local/bin/sx")" = "$(cd "$HOME_A/.local/sx" && pwd)/bin/sx" ]
[ -f "$HOME_A/.local/sx/MARKER_0.2.0" ]
[ "$("$HOME_A/.local/bin/sx" --version)" = "sx 0.2.0" ]

# Pinned version without leading 'v' resolves tag v0.1.0 and replaces the old install.
out="$(HOME="$HOME_A" sh "$INSTALL_SH" --release-url "$BASE_URL" --version 0.1.0)"
printf '%s\n' "$out" | grep -qx 'sx 0.1.0'
[ -f "$HOME_A/.local/sx/MARKER_0.1.0" ]
[ ! -e "$HOME_A/.local/sx/MARKER_0.2.0" ]

# Checksum mismatch aborts with a non-zero exit and keeps the existing install.
printf '0000000000000000000000000000000000000000000000000000000000000000  sx-0.2.0-%s.tar.gz\n' \
    "$PLATFORM" > "$SITE/releases/latest/download/SHA256SUMS"
if HOME="$HOME_A" SX_RELEASE_URL="$BASE_URL" sh "$INSTALL_SH" >/dev/null 2>"$TMP_DIR/mismatch.err"; then
    echo "FAIL: install.sh exited 0 on checksum mismatch" >&2
    exit 1
fi
grep -q 'SHA256 checksum mismatch' "$TMP_DIR/mismatch.err"
[ -f "$HOME_A/.local/sx/MARKER_0.1.0" ]
[ "$("$HOME_A/.local/bin/sx" --version)" = "sx 0.1.0" ]

# Missing platform entry in SHA256SUMS aborts with a non-zero exit.
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  sx-0.2.0-other-arch.tar.gz\n' \
    > "$SITE/releases/latest/download/SHA256SUMS"
if HOME="$HOME_A" SX_RELEASE_URL="$BASE_URL" sh "$INSTALL_SH" >/dev/null 2>&1; then
    echo "FAIL: install.sh exited 0 when platform was absent from SHA256SUMS" >&2
    exit 1
fi

# Broken binary aborts before replacing the existing install.
if HOME="$HOME_A" SX_RELEASE_URL="$BASE_URL" sh "$INSTALL_SH" --version 0.3.0 >/dev/null 2>"$TMP_DIR/broken.err"; then
    echo "FAIL: install.sh exited 0 when staged binary failed to run" >&2
    exit 1
fi
[ -f "$HOME_A/.local/sx/MARKER_0.1.0" ]
[ ! -e "$HOME_A/.local/sx/MARKER_0.3.0" ]
[ "$("$HOME_A/.local/bin/sx" --version)" = "sx 0.1.0" ]

# Piped execution via sh < install.sh.
HOME_B="$TMP_DIR/home-b"
mkdir -p "$HOME_B"
out="$(HOME="$HOME_B" SX_RELEASE_URL="$BASE_URL" SX_VERSION=v0.1.0 sh < "$INSTALL_SH")"
printf '%s\n' "$out" | grep -qx 'sx 0.1.0'
[ "$("$HOME_B/.local/bin/sx" --version)" = "sx 0.1.0" ]
