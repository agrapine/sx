#!/bin/bash
# Runs the codec benchmark of bench/BENCH-GRPC.md on the benchmark machine,
# after bench/grpc/build.sh. Each driver runs on CPU 0, REPEAT times, and
# appends one JSON line for each implementation, shape and operation to the
# results file (default results/codec.jsonl).
#   bash bench/grpc/run-codec.sh [results file]
set -euo pipefail
cd "$(dirname "$0")"

ROOT=${GRPC_BENCH_ROOT:-$HOME/grpc-bench}
BIN=$ROOT/bin
OUT=${1:-results/codec.jsonl}
REPEAT=${REPEAT:-3}
DRIVERS=${DRIVERS:-codec-upb codec-upb-fasttable codec-protobuf-cpp codec-prost codec-go codec-sx}
mkdir -p "$(dirname "$OUT")"

for rep in $(seq "$REPEAT"); do
    for driver in $DRIVERS; do
        taskset -c 0 "$BIN/$driver" codec/data | sed "s/^{/{\"rep\":\"$rep\",/" | tee -a "$OUT"
    done
done
