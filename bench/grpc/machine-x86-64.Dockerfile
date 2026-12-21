# Ubuntu 26.04 on x86-64 Linux. The source bootstrap checks each ELF
# executable with file. setup.sh uses sudo as ubuntu (uid 1000).
#   docker build -t grpc-bench -f bench/grpc/machine-x86-64.Dockerfile bench/grpc
FROM ubuntu:26.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    build-essential file clang lld cmake ninja-build git pkg-config python3 curl unzip util-linux openssl \
    sudo xz-utils iproute2 ca-certificates llvm-22-dev libclang-22-dev libclang-cpp22-dev clang-22 \
    libzstd-dev zlib1g-dev libxml2-dev libcurl4-openssl-dev libedit-dev >/dev/null
RUN echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ubuntu
USER ubuntu
