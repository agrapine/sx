FROM debian:bookworm-slim AS tools
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl ca-certificates gnupg \
    && curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | gpg --dearmor -o /usr/share/keyrings/llvm.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/llvm.gpg] https://apt.llvm.org/bookworm/ llvm-toolchain-bookworm-22 main" > /etc/apt/sources.list.d/llvm.list \
    && apt-get update && apt-get install -y --no-install-recommends \
    clang-22 llvm-22 lld-22 g++ git libatomic1 \
    && apt-get purge -y gnupg && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*
ENV CLANG=/usr/lib/llvm-22/bin/clang LLVM_OPT=/usr/lib/llvm-22/bin/opt

FROM tools AS build
RUN apt-get update && apt-get install -y --no-install-recommends file
WORKDIR /src
COPY bootstrap/ bootstrap/
COPY compiler/ compiler/
COPY library/ library/
COPY scripts/build-selfhost.sh scripts/no_crash_reports.sh scripts/
RUN bash scripts/build-selfhost.sh --output /opt/sx/bin/sx

FROM tools
COPY --from=build /opt/sx/bin/sx /opt/sx/bin/sx
COPY library/ /opt/sx/library/
COPY LICENSE THIRD_PARTY_NOTICES.md /opt/sx/
# Forgejo actions (checkout, upload-artifact) and the npm builds of jobs run on
# this bare binary; a job that runs npm brings its own.
COPY --from=node:26.3.0-bookworm-slim@sha256:3fe807a03a4436e7bc76b7e84e6861899cd75c9028ae99bc00581940141ae150 /usr/local/bin/node /usr/local/bin/node
ENV PATH="/opt/sx/bin:/usr/lib/llvm-22/bin:${PATH}" SX_STDLIB_PATH=/opt/sx/library

RUN set -eu; \
    work="$(mktemp -d)"; cd "$work"; export HOME="$work"; unset SX_STDLIB_PATH; \
    sx --version; ld.lld --version; lld-link --version; \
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
    sx build --no-cache --opt 2 hello.sx -o hello; \
    result="$(./hello)"; test "$result" = ok; \
    cd /; rm -rf "$work"
