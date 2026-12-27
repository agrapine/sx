#!/bin/bash
# The HTTP/2 server interop run of http.Server. Runs the sx server of
# tests/h2-server-interop/server.sx, and the HTTP/2 client of Go's net/http
# from tests/h2-server-interop/client against it, over cleartext HTTP/2 and
# over TLS. The client exits with 1 where a check fails. It is not part of
# the corpus sweep: it needs go on PATH.
#
# Usage: bash tests/h2_server_interop.sh
set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"
cd "$(dirname "$0")/.."

ROOT=${H2_INTEROP_ROOT:-$HOME/.cache/sx-h2-server-interop}
SX="${SX_BIN:-${SX:-$PWD/bin/sx}}"
export GOFLAGS=-buildvcs=false GOTOOLCHAIN=${GOTOOLCHAIN:-auto}
mkdir -p "$ROOT"

(cd tests/h2-server-interop/client && go build -o "$ROOT/client" .)
"$SX" build --opt 2 tests/h2-server-interop/server.sx -o "$ROOT/server"

CERT=library/modules/std/http/testdata/tls-transport/cert.pem
PORTS=$ROOT/ports
rm -f "$PORTS"
H2_INTEROP_CERT=$CERT H2_INTEROP_KEY=library/modules/std/http/testdata/tls-transport/key.pem \
    "$ROOT/server" > "$PORTS" &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true' EXIT
for _ in $(seq 100); do
    [ -f "$PORTS" ] && [ "$(wc -l < "$PORTS")" -ge 2 ] && break
    sleep 0.1
done

"$ROOT/client" -plain "127.0.0.1:$(sed -n 1p "$PORTS")" -tls "127.0.0.1:$(sed -n 2p "$PORTS")" \
    -ca "$CERT" -host client-transport.test
