FROM debian:bookworm-slim AS tools
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl ca-certificates gnupg \
    && curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | gpg --dearmor -o /usr/share/keyrings/llvm.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/llvm.gpg] https://apt.llvm.org/bookworm/ llvm-toolchain-bookworm-22 main" > /etc/apt/sources.list.d/llvm.list \
    && apt-get update && apt-get install -y --no-install-recommends \
    clang-22 llvm-22 g++ git libatomic1 \
    && apt-get purge -y gnupg && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*
ENV CLANG=/usr/lib/llvm-22/bin/clang LLVM_OPT=/usr/lib/llvm-22/bin/opt

FROM tools AS build
RUN apt-get update && apt-get install -y --no-install-recommends file
WORKDIR /src
COPY bootstrap/ bootstrap/
COPY compiler/ compiler/
COPY library/ library/
COPY scripts/build-selfhost.sh scripts/
RUN bash scripts/build-selfhost.sh --output /opt/sx/bin/sx

# Self-contained links use the Zig toolchain. The SX bootstrap has no access to it.
FROM tools AS linker
ENV ZIG_VERSION=0.16.0
RUN apt-get update && apt-get install -y --no-install-recommends xz-utils \
    && case "$(uname -m)" in \
        x86_64) sha=70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00 ;; \
        aarch64) sha=ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17 ;; \
        *) exit 1 ;; \
    esac \
    && curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-$(uname -m)-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz \
    && echo "$sha  /tmp/zig.tar.xz" | sha256sum -c - \
    && mkdir -p /opt/zig && tar -xJf /tmp/zig.tar.xz --strip-components=1 -C /opt/zig

FROM tools
COPY --from=linker /opt/zig /opt/zig
COPY --from=build /opt/sx/bin/sx /opt/sx/bin/sx
COPY library/ /opt/sx/library/
COPY LICENSE THIRD_PARTY_NOTICES.md /opt/sx/
# Forgejo actions (checkout, upload-artifact) and the npm builds of jobs run on
# this bare binary; a job that runs npm brings its own.
COPY --from=node:26.3.0-bookworm-slim@sha256:3fe807a03a4436e7bc76b7e84e6861899cd75c9028ae99bc00581940141ae150 /usr/local/bin/node /usr/local/bin/node
ENV PATH="/opt/sx/bin:/opt/zig:${PATH}" \
    SX_STDLIB_PATH=/opt/sx/library \
    SX_ZIG=/opt/zig/zig

RUN set -eu; \
    work="$(mktemp -d)"; cd "$work"; export HOME="$work"; unset SX_STDLIB_PATH; \
    sx --version; \
    printf '%s\n' 'int answer(void);' > answer.h; \
    printf '%s\n' 'int add(int a, int b) { return a + b; }' > add.c; \
    printf '%s\n' '#include <string>' 'extern "C" int add(int, int);' \
        'extern "C" int answer(void) { return add(std::stoi("40"), 2); }' > answer.cc; \
    printf '%s\n' '@import "modules/std.sx";' \
        '@import c { @include "answer.h"; @source "add.c"; @source "answer.cc"; };' \
        'main :: () { print("{}", answer()); }' > probe.sx; \
    sx ir --no-self-contained --opt 2 probe.sx > probe.ll; grep -q '@main(' probe.ll; \
    sx build --no-self-contained --no-cache --opt 2 probe.sx -o probe; \
    result="$(./probe)"; test "$result" = 42; \
    printf '%s\n' '@import "modules/std.sx";' 'main :: () { print("ok"); }' > hello.sx; \
    result="$(sx run hello.sx)"; test "$result" = ok; \
    sx build --self-contained --no-cache hello.sx -o hello; \
    result="$(./hello)"; test "$result" = ok; \
    cd /; rm -rf "$work"
