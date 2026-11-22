# The x86-64 benchmark machine of bench/BENCH-GRPC.md: Ubuntu 26.04 in a
# container on an x86-64 Linux host. It also holds the toolchain of the sx
# compiler (zig 0.16.0 and LLVM 22). Its user ubuntu (uid 1000) runs sudo with
# no password, as setup.sh needs.
#   docker build -t grpc-bench -f bench/grpc/machine-x86-64.Dockerfile bench/grpc
FROM ubuntu:26.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    build-essential clang lld cmake ninja-build git pkg-config python3 curl unzip util-linux openssl \
    sudo xz-utils iproute2 ca-certificates llvm-22-dev libclang-22-dev libclang-cpp22-dev clang-22 \
    libzstd-dev zlib1g-dev libxml2-dev libcurl4-openssl-dev libedit-dev >/dev/null
RUN curl -sSL https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz | tar -xJ -C /opt \
    && ln -s /opt/zig-x86_64-linux-0.16.0/zig /usr/local/bin/zig
RUN echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ubuntu
USER ubuntu
