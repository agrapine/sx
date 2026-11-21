#!/bin/bash
# Builds the sx client of the call benchmark for the benchmark machine on the
# macOS host, with the sx compiler of this checkout (zig build), into
# call/sx/client-sx. bench/grpc/build.sh copies it into $GRPC_BENCH_ROOT/bin.
#   bash bench/grpc/call/sx/build.sh
set -euo pipefail
cd "$(dirname "$0")/../../../.."
./zig-out/bin/sx build --target aarch64-linux-gnu --self-contained --opt 3 \
    bench/grpc/call/sx/main.sx -o bench/grpc/call/sx/client-sx
