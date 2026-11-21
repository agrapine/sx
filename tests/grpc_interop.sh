#!/bin/bash
# The gRPC interop run of std/grpc.sx. Builds the grpc-go server of
# tests/grpc-interop/server, starts it over cleartext HTTP/2 and over TLS,
# and runs tests/grpc-interop/client.sx against both. The client exits with 1
# where a check fails. It is not part of `zig build test`: it needs go,
# protoc and openssl on PATH, and the Go modules, which the first run
# downloads.
#
# Usage: bash tests/grpc_interop.sh
# Everything it builds goes under $GRPC_INTEROP_ROOT (default
# ~/.cache/sx-grpc-interop).
set -euo pipefail
cd "$(dirname "$0")/.."

ROOT=${GRPC_INTEROP_ROOT:-$HOME/.cache/sx-grpc-interop}
SX=${SX:-zig-out/bin/sx}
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
cp tests/grpc-interop/server/main.go tests/grpc-interop/server/go.mod tests/grpc-interop/server/go.sum "$BUILD/"
protoc -I tests/grpc-interop \
    --go_out="$BUILD/pb" --go_opt=paths=source_relative \
    --go-grpc_out="$BUILD/pb" --go-grpc_opt=paths=source_relative \
    tests/grpc-interop/interop.proto
(cd "$BUILD" && go build -o "$GOBIN/interop-server" .)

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

PORTS=$ROOT/ports
rm -f "$PORTS"
"$GOBIN/interop-server" -cert "$TLS/cert.pem" -key "$TLS/key.pem" > "$PORTS" &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true' EXIT
for _ in $(seq 100); do
    [ "$(wc -l < "$PORTS")" -ge 2 ] && break
    sleep 0.1
done

GRPC_INTEROP_H2C="127.0.0.1:$(sed -n 1p "$PORTS")" \
GRPC_INTEROP_TLS="127.0.0.1:$(sed -n 2p "$PORTS")" \
GRPC_INTEROP_CA="$TLS/ca.pem" \
    "$SX" run tests/grpc-interop/client.sx
