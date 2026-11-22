#!/bin/bash
# Builds the sx client and the sx server of the call benchmark for the
# benchmark machine on the macOS host, with the sx compiler of this checkout
# (zig build), into call/sx/client-sx and call/sx/server-sx.
# bench/grpc/build.sh copies them into $GRPC_BENCH_ROOT/bin.
#   bash bench/grpc/call/sx/build.sh
set -euo pipefail
cd "$(dirname "$0")/../../../.."
TARGET=${TARGET:-aarch64-linux-gnu}
./zig-out/bin/sx build --target "$TARGET" --self-contained --opt 3 \
    bench/grpc/call/sx/main.sx -o bench/grpc/call/sx/client-sx
./zig-out/bin/sx build --target "$TARGET" --self-contained --opt 3 \
    bench/grpc/call/sx/server.sx -o bench/grpc/call/sx/server-sx
