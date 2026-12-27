#!/bin/bash
# The gRPC interop run of std/grpc.sx, over cleartext HTTP/2 and over TLS:
#   1. tests/grpc-interop/client.sx against the grpc-go server of
#      tests/grpc-interop/server.
#   2. tests/grpc-interop/client.sx against the sx server of
#      tests/grpc-interop/server.sx.
#   3. The grpc-go client of tests/grpc-interop/goclient against the sx
#      server.
# Each client exits with 1 where a check fails, and the run stops there. It
# is not part of the corpus sweep: it needs go, protoc and openssl on PATH,
# and the Go modules, which the first run downloads.
#
# Usage: bash tests/grpc_interop.sh
# Everything it builds goes under $GRPC_INTEROP_ROOT (default
# ~/.cache/sx-grpc-interop).
set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"
cd "$(dirname "$0")/.."

ROOT=${GRPC_INTEROP_ROOT:-$HOME/.cache/sx-grpc-interop}
SX="${SX_BIN:-${SX:-$PWD/bin/sx}}"
PROTOC_GEN_GO_VERSION=v1.36.12
PROTOC_GEN_GO_GRPC_VERSION=v1.6.2
export GOBIN=$ROOT/bin GOFLAGS=-buildvcs=false GOTOOLCHAIN=${GOTOOLCHAIN:-auto}
export PATH=$GOBIN:$PATH
mkdir -p "$GOBIN" "$ROOT/tls"

[ -x "$GOBIN/protoc-gen-go" ] || go install "google.golang.org/protobuf/cmd/protoc-gen-go@$PROTOC_GEN_GO_VERSION"
[ -x "$GOBIN/protoc-gen-go-grpc" ] || go install "google.golang.org/grpc/cmd/protoc-gen-go-grpc@$PROTOC_GEN_GO_GRPC_VERSION"

BUILD=$ROOT/build
rm -rf "$BUILD"
mkdir -p "$BUILD/pb"
mkdir -p "$BUILD/goclient"
cp tests/grpc-interop/server/main.go tests/grpc-interop/server/go.mod tests/grpc-interop/server/go.sum "$BUILD/"
cp tests/grpc-interop/goclient/main.go "$BUILD/goclient/"
protoc -I tests/grpc-interop \
    --go_out="$BUILD/pb" --go_opt=paths=source_relative \
    --go-grpc_out="$BUILD/pb" --go-grpc_opt=paths=source_relative \
    tests/grpc-interop/interop.proto
(cd "$BUILD" && go build -o "$GOBIN/interop-server" . && go build -o "$GOBIN/interop-client" ./goclient)

TLS=$ROOT/tls
if [ ! -f "$TLS/cert.pem" ]; then
    EC=(-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes)
    openssl req -x509 "${EC[@]}" -days 3650 -subj /CN=interop-ca \
        -keyout "$TLS/ca-key.pem" -out "$TLS/ca.pem" 2>/dev/null
    openssl req "${EC[@]}" -subj /CN=localhost -keyout "$TLS/key.pem" -out "$TLS/cert.csr" 2>/dev/null
    printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' \
        > "$TLS/leaf.ext"
    openssl x509 -req -in "$TLS/cert.csr" -CA "$TLS/ca.pem" -CAkey "$TLS/ca-key.pem" -CAcreateserial \
        -days 3650 -extfile "$TLS/leaf.ext" -out "$TLS/cert.pem" 2>/dev/null
fi

PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done' EXIT

# Starts a server that prints its cleartext port and its TLS port, one to a
# line, into the file $1.
start() {
    local ports=$1
    shift
    rm -f "$ports"
    "$@" > "$ports" &
    PIDS+=($!)
    for _ in $(seq 100); do
        [ -f "$ports" ] && [ "$(wc -l < "$ports")" -ge 2 ] && return
        sleep 0.1
    done
    echo "the server $1 printed no ports" >&2
    exit 1
}

GO_PORTS=$ROOT/go-ports
start "$GO_PORTS" "$GOBIN/interop-server" -cert "$TLS/cert.pem" -key "$TLS/key.pem"
echo "== the sx client and the grpc-go server"
GRPC_INTEROP_H2C="127.0.0.1:$(sed -n 1p "$GO_PORTS")" \
GRPC_INTEROP_TLS="127.0.0.1:$(sed -n 2p "$GO_PORTS")" \
GRPC_INTEROP_CA="$TLS/ca.pem" \
    "$SX" run tests/grpc-interop/client.sx

"$SX" build --opt 2 tests/grpc-interop/server.sx -o "$ROOT/bin/interop-server-sx"
SX_PORTS=$ROOT/sx-ports
GRPC_INTEROP_CERT="$TLS/cert.pem" GRPC_INTEROP_KEY="$TLS/key.pem" start "$SX_PORTS" "$ROOT/bin/interop-server-sx"
echo "== the sx client and the sx server"
GRPC_INTEROP_H2C="127.0.0.1:$(sed -n 1p "$SX_PORTS")" \
GRPC_INTEROP_TLS="127.0.0.1:$(sed -n 2p "$SX_PORTS")" \
GRPC_INTEROP_CA="$TLS/ca.pem" \
    "$SX" run tests/grpc-interop/client.sx

echo "== the grpc-go client and the sx server"
"$GOBIN/interop-client" -h2c "127.0.0.1:$(sed -n 1p "$SX_PORTS")" -tls "127.0.0.1:$(sed -n 2p "$SX_PORTS")" -ca "$TLS/ca.pem"
