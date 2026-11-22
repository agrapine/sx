#!/bin/bash
# Builds the codec drivers, the servers, the load generator, the sx client,
# the sx server and the allocation counter of bench/BENCH-GRPC.md into
# $GRPC_BENCH_ROOT/bin.
# Run it inside the benchmark machine after bench/grpc/setup.sh:
#   bash bench/grpc/build.sh
set -euo pipefail
cd "$(dirname "$0")"

ROOT=${GRPC_BENCH_ROOT:-$HOME/grpc-bench}
BIN=$ROOT/bin
export PATH=$ROOT/opt/go/bin:$ROOT/opt/gobin:$HOME/.cargo/bin:$PATH
export PROTOC=$ROOT/opt/protobuf/bin/protoc
export CARGO_TARGET_DIR=$ROOT/build/cargo
export GOFLAGS=-buildvcs=false
mkdir -p "$BIN" pb

CMAKE_COMMON=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++)

"$PROTOC" -I proto \
    --go_out=pb --go_opt=paths=source_relative \
    --go-grpc_out=pb --go-grpc_opt=paths=source_relative \
    --go-vtproto_out=pb --go-vtproto_opt=paths=source_relative,features=marshal+unmarshal+size+unmarshal_unsafe \
    proto/bench.proto
go build -o "$BIN/gen" ./codec/gen
go build -o "$BIN/codec-go" ./codec/go
go build -o "$BIN/server-go" ./call/go

cargo build --release --locked
cp "$CARGO_TARGET_DIR/release/codec-prost" "$CARGO_TARGET_DIR/release/server-tonic" \
    "$CARGO_TARGET_DIR/release/loadgen" "$BIN/"

cmake -S codec -B "$ROOT/build/codec" "${CMAKE_COMMON[@]}" \
    -DPROTOBUF_PREFIX="$ROOT/opt/protobuf" -DPROTOBUF_SRC="$(echo "$ROOT"/src/protobuf-*)"
cmake --build "$ROOT/build/codec"
cp "$ROOT/build/codec/codec-upb" "$ROOT/build/codec/codec-upb-fasttable" \
    "$ROOT/build/codec/codec-protobuf-cpp" "$BIN/"

if [ ! -x codec/sx/codec-sx ]; then
    echo "build codec/sx/codec-sx on the host first: bash bench/grpc/codec/sx/build.sh" >&2
    exit 1
fi
cp codec/sx/codec-sx "$BIN/"

for f in client-sx server-sx; do
    if [ ! -x "call/sx/$f" ]; then
        echo "build call/sx/$f on the host first: bash bench/grpc/call/sx/build.sh" >&2
        exit 1
    fi
    cp "call/sx/$f" "$BIN/"
done

cmake -S call/cpp -B "$ROOT/build/call-cpp" "${CMAKE_COMMON[@]}" -DGRPC_PREFIX="$ROOT/opt/grpc"
cmake --build "$ROOT/build/call-cpp"
cp "$ROOT/build/call-cpp/server-cpp" "$BIN/"

clang -O2 -shared -fPIC -o "$BIN/alloc-count.so" call/alloc/count.c

echo "built into $BIN"
