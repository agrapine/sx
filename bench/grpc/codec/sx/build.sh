#!/bin/bash
# Builds the sx codec driver for the benchmark machine on the macOS host, with
# the sx compiler of this checkout (zig build), into codec/sx/codec-sx.
# bench/grpc/build.sh copies it into $GRPC_BENCH_ROOT/bin.
#   bash bench/grpc/codec/sx/build.sh
set -euo pipefail
cd "$(dirname "$0")/../../../.."
TARGET=${TARGET:-aarch64-linux-gnu}
./zig-out/bin/sx build --target "$TARGET" --self-contained --opt 3 \
    bench/grpc/codec/sx/main.sx -o bench/grpc/codec/sx/codec-sx
