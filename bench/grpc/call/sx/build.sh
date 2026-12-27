#!/bin/bash
# bench/grpc/build.sh copies the binaries into $GRPC_BENCH_ROOT/bin.
set -euo pipefail
source "$(dirname "$0")/../../../../scripts/no_crash_reports.sh"
cd "$(dirname "$0")/../../../.."
source bench/grpc/build-sx.sh
build_grpc_sx bench/grpc/call/sx/main.sx -o bench/grpc/call/sx/client-sx
build_grpc_sx bench/grpc/call/sx/server.sx -o bench/grpc/call/sx/server-sx
