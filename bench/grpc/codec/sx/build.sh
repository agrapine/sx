#!/bin/bash
# bench/grpc/build.sh copies the binaries into $GRPC_BENCH_ROOT/bin.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
source bench/grpc/build-sx.sh
build_grpc_sx bench/grpc/codec/sx/main.sx -o bench/grpc/codec/sx/codec-sx
