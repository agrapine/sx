#!/bin/bash
# Installs the toolchains and the libraries of bench/BENCH-GRPC.md on the
# benchmark machine (bench/grpc/machine.yaml). Run it inside the machine:
#   bash bench/grpc/setup.sh
# Everything goes under $GRPC_BENCH_ROOT (default ~/grpc-bench).
set -euo pipefail

GO_VERSION=1.27.4
RUST_VERSION=1.100.0
PROTOBUF_VERSION=36.2
GRPC_VERSION=1.85.3
PROTOC_GEN_GO_VERSION=v1.36.12
PROTOC_GEN_GO_GRPC_VERSION=v1.6.2
VTPROTOBUF_VERSION=v0.6.1-0.20240319094008-0393e58bdf10

ROOT=${GRPC_BENCH_ROOT:-$HOME/grpc-bench}
JOBS=$(nproc)
case $(uname -m) in
    aarch64) GO_ARCH=arm64 ;;
    x86_64) GO_ARCH=amd64 ;;
esac
mkdir -p "$ROOT/src" "$ROOT/build" "$ROOT/opt"

sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    build-essential clang lld cmake ninja-build git pkg-config python3 curl unzip util-linux openssl

if [ ! -x "$ROOT/opt/go/bin/go" ]; then
    curl -sSL "https://go.dev/dl/go$GO_VERSION.linux-$GO_ARCH.tar.gz" | tar -xz -C "$ROOT/opt"
fi

if [ ! -x "$HOME/.cargo/bin/rustup" ]; then
    curl -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal --default-toolchain "$RUST_VERSION"
fi
"$HOME/.cargo/bin/rustup" toolchain install "$RUST_VERSION" --profile minimal

# cmake 4 refuses the cmake_minimum_required of some bundled gRPC dependencies.
CMAKE_COMMON=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++
    -DCMAKE_CXX_STANDARD=17 -DCMAKE_POLICY_VERSION_MINIMUM=3.5)

PROTOBUF_SRC="$ROOT/src/protobuf-$PROTOBUF_VERSION"
if [ ! -x "$ROOT/opt/protobuf/bin/protoc" ]; then
    [ -d "$PROTOBUF_SRC" ] || curl -sSL \
        "https://github.com/protocolbuffers/protobuf/releases/download/v$PROTOBUF_VERSION/protobuf-$PROTOBUF_VERSION.tar.gz" \
        | tar -xz -C "$ROOT/src"
    cmake -S "$PROTOBUF_SRC" -B "$ROOT/build/protobuf" "${CMAKE_COMMON[@]}" \
        -DCMAKE_INSTALL_PREFIX="$ROOT/opt/protobuf" \
        -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_LIBUPB=ON -Dprotobuf_WITH_ZLIB=OFF
    cmake --build "$ROOT/build/protobuf" -j "$JOBS"
    cmake --install "$ROOT/build/protobuf"
fi

GRPC_SRC="$ROOT/src/grpc-$GRPC_VERSION"
if [ ! -f "$ROOT/opt/grpc/lib/cmake/grpc/gRPCConfig.cmake" ]; then
    [ -d "$GRPC_SRC" ] || git clone -q --depth 1 --branch "v$GRPC_VERSION" \
        --recurse-submodules --shallow-submodules https://github.com/grpc/grpc "$GRPC_SRC"
    cmake -S "$GRPC_SRC" -B "$ROOT/build/grpc" "${CMAKE_COMMON[@]}" \
        -DCMAKE_INSTALL_PREFIX="$ROOT/opt/grpc" \
        -DgRPC_INSTALL=ON -DgRPC_BUILD_TESTS=OFF -DgRPC_BUILD_CODEGEN=ON \
        -DgRPC_BUILD_GRPC_CSHARP_PLUGIN=OFF -DgRPC_BUILD_GRPC_NODE_PLUGIN=OFF \
        -DgRPC_BUILD_GRPC_OBJECTIVE_C_PLUGIN=OFF -DgRPC_BUILD_GRPC_PHP_PLUGIN=OFF \
        -DgRPC_BUILD_GRPC_PYTHON_PLUGIN=OFF -DgRPC_BUILD_GRPC_RUBY_PLUGIN=OFF \
        -Dprotobuf_BUILD_TESTS=OFF -DABSL_PROPAGATE_CXX_STD=ON
    cmake --build "$ROOT/build/grpc" -j "$JOBS"
    cmake --install "$ROOT/build/grpc"
    rm -rf "$ROOT/build/grpc"
fi

export GOBIN="$ROOT/opt/gobin"
export PATH="$ROOT/opt/go/bin:$PATH"
go install "google.golang.org/protobuf/cmd/protoc-gen-go@$PROTOC_GEN_GO_VERSION"
go install "google.golang.org/grpc/cmd/protoc-gen-go-grpc@$PROTOC_GEN_GO_GRPC_VERSION"
go install "github.com/planetscale/vtprotobuf/cmd/protoc-gen-go-vtproto@$VTPROTOBUF_VERSION"

echo "setup done: $ROOT"
