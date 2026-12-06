#!/usr/bin/env bash
# Build and package a self-contained sx release archive and its SHA256 checksum.

set -euo pipefail

usage() {
    cat >&2 <<'EOF'
Usage: scripts/package-release.sh --version <ver> --out-dir <dir> [options]

Options:
  --version <ver>       Release version (leading 'v' is stripped)
  --out-dir <dir>       Output directory for the tarball and .sha256 file
  --platform <os-arch>  darwin-arm64 | darwin-x86_64 | linux-x86_64 | linux-arm64
  --llvm-prefix <path>  LLVM 22 prefix (default: brew --prefix llvm@22 or /usr/lib/llvm-22)
  --target <triple>     Optional Zig -Dtarget value
  --cpu <name>          Zig -Dcpu value (default: baseline)
  --optimize <mode>     Zig -Doptimize mode (default: ReleaseFast)
  --no-smoke            Skip extracting and running the archive smoke test
EOF
    exit 1
}

VERSION=""
OUT_DIR=""
PLATFORM=""
LLVM_PREFIX=""
ZIG_TARGET=""
ZIG_CPU="baseline"
OPTIMIZE="ReleaseFast"
RUN_SMOKE=1

while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            VERSION="${2:-}"; shift 2 ;;
        --out-dir)
            OUT_DIR="${2:-}"; shift 2 ;;
        --platform)
            PLATFORM="${2:-}"; shift 2 ;;
        --llvm-prefix)
            LLVM_PREFIX="${2:-}"; shift 2 ;;
        --target)
            ZIG_TARGET="${2:-}"; shift 2 ;;
        --cpu)
            ZIG_CPU="${2:-}"; shift 2 ;;
        --optimize)
            OPTIMIZE="${2:-}"; shift 2 ;;
        --no-smoke)
            RUN_SMOKE=0; shift ;;
        -h|--help)
            usage ;;
        *)
            echo "error: unknown argument '$1'" >&2
            usage ;;
    esac
done

[ -n "$VERSION" ] || { echo "error: --version is required" >&2; usage; }
[ -n "$OUT_DIR" ] || { echo "error: --out-dir is required" >&2; usage; }

VERSION="${VERSION#v}"

detect_platform() {
    local os arch
    os="$(uname -s)"
    arch="$(uname -m)"
    case "$os" in
        Darwin) os="darwin" ;;
        Linux)  os="linux" ;;
        *) echo "error: unsupported OS '$os'" >&2; exit 1 ;;
    esac
    case "$arch" in
        arm64|aarch64) arch="arm64" ;;
        x86_64|amd64)  arch="x86_64" ;;
        *) echo "error: unsupported architecture '$arch'" >&2; exit 1 ;;
    esac
    printf '%s-%s\n' "$os" "$arch"
}

if [ -z "$PLATFORM" ]; then
    PLATFORM="$(detect_platform)"
fi

case "$PLATFORM" in
    darwin-arm64|darwin-x86_64|linux-x86_64|linux-arm64) ;;
    *)
        echo "error: unsupported platform '$PLATFORM'" >&2
        exit 1 ;;
esac

if [ -z "$LLVM_PREFIX" ]; then
    case "$PLATFORM" in
        darwin-*)
            if command -v brew >/dev/null 2>&1; then
                LLVM_PREFIX="$(brew --prefix llvm@22)"
            elif [ -d /opt/homebrew/opt/llvm@22 ]; then
                LLVM_PREFIX="/opt/homebrew/opt/llvm@22"
            else
                LLVM_PREFIX="/usr/local/opt/llvm@22"
            fi
            ;;
        linux-*)
            LLVM_PREFIX="/usr/lib/llvm-22"
            ;;
    esac
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sx-package.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

ARCHIVE_STEM="sx-${VERSION}-${PLATFORM}"
STAGE_PARENT="$WORK_DIR/stage"
STAGE="$STAGE_PARENT/$ARCHIVE_STEM"
mkdir -p "$STAGE/lib"

BUILD_ARGS=(
    "-Doptimize=${OPTIMIZE}"
    "-Dcpu=${ZIG_CPU}"
    "-Dversion=${VERSION}"
    "-Dllvm-prefix=${LLVM_PREFIX}"
    "--prefix" "$STAGE"
)
if [ -n "$ZIG_TARGET" ]; then
    BUILD_ARGS+=("-Dtarget=${ZIG_TARGET}")
fi

echo "Building sx ${VERSION} for ${PLATFORM}..."
(cd "$ROOT_DIR" && zig build "${BUILD_ARGS[@]}")

[ -x "$STAGE/bin/sx" ] || { echo "error: missing $STAGE/bin/sx" >&2; exit 1; }
[ -f "$STAGE/library/modules/std.sx" ] || { echo "error: missing $STAGE/library/modules/std.sx" >&2; exit 1; }

cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$STAGE/"

CLANG_INCLUDE_SRC="${LLVM_PREFIX}/lib/clang/22/include"
[ -f "$CLANG_INCLUDE_SRC/stddef.h" ] || {
    echo "error: clang builtin headers not found at $CLANG_INCLUDE_SRC" >&2
    exit 1
}
mkdir -p "$STAGE/lib/clang/22"
cp -R "$CLANG_INCLUDE_SRC" "$STAGE/lib/clang/22/include"

normalize_macos_version() {
    local ver="$1"
    if [[ "$ver" =~ ^[0-9]+$ ]]; then
        printf '%s.0\n' "$ver"
    elif [[ "$ver" =~ ^([0-9]+\.[0-9]+)\.0$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        printf '%s\n' "$ver"
    fi
}

expected_macos_minos() {
    local triple="$1"
    case "$triple" in
        *macos.*)
            local rest="${triple#*macos.}"
            rest="${rest%%...*}"
            rest="${rest%%-*}"
            normalize_macos_version "$rest"
            ;;
    esac
}

resolve_macos_dep() {
    local dep="$1"
    local origin_dir="$2"
    local base
    base="$(basename "$dep")"
    if [ -f "$LLVM_PREFIX/lib/$base" ]; then
        printf '%s\n' "$LLVM_PREFIX/lib/$base"
        return 0
    fi
    if [ -n "$origin_dir" ] && [ -f "$origin_dir/$base" ]; then
        printf '%s\n' "$origin_dir/$base"
        return 0
    fi
    if [ -f "$dep" ]; then
        printf '%s\n' "$dep"
        return 0
    fi
    return 1
}

bundle_macos_libs() {
    local -a queue=("$STAGE/bin/sx")
    local -a origin_dirs=("$LLVM_PREFIX/lib")
    local idx=0

    while [ $idx -lt ${#queue[@]} ]; do
        local current="${queue[$idx]}"
        local origin_dir="${origin_dirs[$idx]}"
        idx=$((idx + 1))

        local self_id=""
        if [[ "$current" == *.dylib ]]; then
            self_id="$(otool -D "$current" | sed -n '2p' | awk '{print $1}')"
        fi

        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            [ "$dep" != "$self_id" ] || continue
            case "$dep" in
                /usr/lib/*|/System/Library/*) continue ;;
            esac

            local base resolved
            base="$(basename "$dep")"
            if [ ! -f "$STAGE/lib/$base" ]; then
                resolved="$(resolve_macos_dep "$dep" "$origin_dir")" || {
                    echo "error: cannot resolve macOS library '$dep' (referenced by $current)" >&2
                    exit 1
                }
                cp -L "$resolved" "$STAGE/lib/$base"
                chmod u+w "$STAGE/lib/$base"
                queue+=("$STAGE/lib/$base")
                origin_dirs+=("$(dirname "$resolved")")
            fi
        done < <(otool -L "$current" | tail -n +2 | awk '{print $1}')
    done

    local bin="$STAGE/bin/sx"
    chmod u+w "$bin"
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        case "$dep" in
            /usr/lib/*|/System/Library/*|@rpath/*) continue ;;
        esac
        install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$bin"
    done < <(otool -L "$bin" | tail -n +2 | awk '{print $1}')

    for lib in "$STAGE/lib"/*.dylib; do
        [ -f "$lib" ] || continue
        local base
        base="$(basename "$lib")"
        local self_id
        self_id="$(otool -D "$lib" | sed -n '2p' | awk '{print $1}')"
        install_name_tool -id "@rpath/$base" "$lib"
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            [ "$dep" != "$self_id" ] || continue
            [ "$dep" != "@rpath/$base" ] || continue
            case "$dep" in
                /usr/lib/*|/System/Library/*|@rpath/*) continue ;;
            esac
            install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$lib"
        done < <(otool -L "$lib" | tail -n +2 | awk '{print $1}')

        local has_loader_path=0
        while IFS= read -r rpath; do
            [ -n "$rpath" ] || continue
            case "$rpath" in
                @loader_path)
                    if [ "$has_loader_path" -eq 0 ]; then
                        has_loader_path=1
                    else
                        install_name_tool -delete_rpath "$rpath" "$lib"
                    fi
                    ;;
                @loader_path/../lib)
                    if [ "$has_loader_path" -eq 0 ]; then
                        install_name_tool -rpath "$rpath" "@loader_path" "$lib"
                        has_loader_path=1
                    else
                        install_name_tool -delete_rpath "$rpath" "$lib"
                    fi
                    ;;
                *)
                    install_name_tool -delete_rpath "$rpath" "$lib" ;;
            esac
        done < <(otool -l "$lib" | awk '$1 == "cmd" && $2 == "LC_RPATH" {found=1; next} found && $1 == "path" {print $2; found=0}')
    done

    for lib in "$STAGE/lib"/*.dylib; do
        [ -f "$lib" ] || continue
        codesign --force --sign - "$lib" >/dev/null 2>&1
    done
    codesign --force --sign - "$bin" >/dev/null 2>&1

    # Verify LC_RPATH, deployment floor, and that every @rpath target is bundled.
    otool -l "$bin" | awk '$1 == "cmd" && $2 == "LC_RPATH" {found=1; next} found && $1 == "path" {print $2; found=0}' \
        | grep -qx '@loader_path/../lib' || {
        echo "error: $bin is missing LC_RPATH @loader_path/../lib" >&2
        exit 1
    }

    local want_minos
    want_minos="$(expected_macos_minos "$ZIG_TARGET")"
    if [ -n "$want_minos" ]; then
        local actual_minos
        actual_minos="$(otool -l "$bin" | awk '
            $1 == "cmd" && $2 == "LC_BUILD_VERSION" { in_bv = 1; next }
            in_bv && $1 == "cmd" { in_bv = 0 }
            in_bv && $1 == "minos" { print $2; exit }
        ')"
        actual_minos="$(normalize_macos_version "$actual_minos")"
        if [ "$actual_minos" != "$want_minos" ]; then
            echo "error: $bin has minos '${actual_minos:-missing}', expected '${want_minos}'" >&2
            exit 1
        fi
    fi

    for target in "$bin" "$STAGE/lib"/*.dylib; do
        [ -f "$target" ] || continue
        local skip_first=2
        [[ "$target" == *.dylib ]] && skip_first=3
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            case "$dep" in
                /usr/lib/*|/System/Library/*) ;;
                @rpath/*)
                    local needed="${dep#@rpath/}"
                    [ -f "$STAGE/lib/$needed" ] || {
                        echo "error: missing bundled library '$needed' required by $target" >&2
                        exit 1
                    }
                    ;;
                *)
                    echo "error: non-portable library path '$dep' remains in $target" >&2
                    exit 1
                    ;;
            esac
        done < <(otool -L "$target" | tail -n +"$skip_first" | awk '{print $1}')
    done
}

is_linux_base_lib() {
    case "$1" in
        linux-vdso.so.*|ld-linux*.so.*|libc.so.*|libm.so.*|libdl.so.*|librt.so.*|libpthread.so.*|libresolv.so.*|libutil.so.*|libanl.so.*|libnss_*.so.*|libgcc_s.so.*|libstdc++.so.*)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

bundle_linux_libs() {
    for tool in readelf ldd patchelf; do
        command -v "$tool" >/dev/null 2>&1 || {
            echo "error: required tool '$tool' not found on PATH" >&2
            exit 1
        }
    done

    local -a queue=("$STAGE/bin/sx")
    local idx=0

    while [ $idx -lt ${#queue[@]} ]; do
        local current="${queue[$idx]}"
        idx=$((idx + 1))

        local ldd_out
        ldd_out="$(LD_LIBRARY_PATH="$LLVM_PREFIX/lib:$STAGE/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$current")"

        while IFS= read -r soname; do
            [ -n "$soname" ] || continue
            if is_linux_base_lib "$soname"; then
                continue
            fi
            if [ -f "$STAGE/lib/$soname" ]; then
                continue
            fi

            local resolved=""
            if [ -f "$LLVM_PREFIX/lib/$soname" ]; then
                resolved="$LLVM_PREFIX/lib/$soname"
            else
                resolved="$(printf '%s\n' "$ldd_out" | awk -v name="$soname" '$1 == name && $2 == "=>" && $3 != "not" {print $3; exit}')"
            fi
            [ -n "$resolved" ] && [ -f "$resolved" ] || {
                echo "error: cannot resolve Linux library '$soname' (referenced by $current)" >&2
                exit 1
            }

            cp -L "$resolved" "$STAGE/lib/$soname"
            chmod u+w "$STAGE/lib/$soname"
            queue+=("$STAGE/lib/$soname")
        done < <(readelf -d "$current" | sed -n 's/.*(NEEDED).*Shared library: \[\(.*\)\].*/\1/p')
    done

    patchelf --force-rpath --set-rpath '$ORIGIN/../lib' "$STAGE/bin/sx"
    for lib in "$STAGE/lib"/*.so*; do
        [ -f "$lib" ] || continue
        patchelf --force-rpath --set-rpath '$ORIGIN' "$lib"
    done

    # Verify with an empty LD_LIBRARY_PATH that every non-base library loads from $STAGE/lib.
    local stage_real verify_out
    stage_real="$(cd "$STAGE" && pwd -P)"
    verify_out="$(LD_LIBRARY_PATH="" ldd "$STAGE/bin/sx")"
    if printf '%s\n' "$verify_out" | grep -q 'not found'; then
        echo "error: unresolved shared library in packaged bin/sx:" >&2
        printf '%s\n' "$verify_out" >&2
        exit 1
    fi
    while IFS= read -r line; do
        local soname resolved
        soname="$(printf '%s\n' "$line" | awk '{print $1}')"
        resolved="$(printf '%s\n' "$line" | awk '$2 == "=>" {print $3}')"
        [ -n "$resolved" ] || continue
        if is_linux_base_lib "$soname"; then
            continue
        fi
        local resolved_real
        resolved_real="$(readlink -f "$resolved")"
        case "$resolved_real" in
            "$stage_real/lib/"*) ;;
            *)
                echo "error: non-base library '$soname' resolved outside bundle: $resolved ($resolved_real)" >&2
                exit 1
                ;;
        esac
    done <<< "$verify_out"
}

case "$PLATFORM" in
    darwin-*) bundle_macos_libs ;;
    linux-*)  bundle_linux_libs ;;
esac

ARCHIVE_FILE="$OUT_DIR/${ARCHIVE_STEM}.tar.gz"
CHECKSUM_FILE="${ARCHIVE_FILE}.sha256"

COPYFILE_DISABLE=1 tar -czf "$ARCHIVE_FILE" -C "$STAGE_PARENT" "$ARCHIVE_STEM"

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$OUT_DIR" && sha256sum "$(basename "$ARCHIVE_FILE")") > "$CHECKSUM_FILE"
elif command -v shasum >/dev/null 2>&1; then
    (cd "$OUT_DIR" && shasum -a 256 "$(basename "$ARCHIVE_FILE")") > "$CHECKSUM_FILE"
else
    echo "error: neither sha256sum nor shasum found" >&2
    exit 1
fi

if [ "$RUN_SMOKE" -eq 1 ]; then
    SMOKE="$WORK_DIR/smoke"
    mkdir -p "$SMOKE/install" "$SMOKE/bin" "$SMOKE/work"
    tar -xzf "$ARCHIVE_FILE" --strip-components=1 -C "$SMOKE/install"
    ln -sf "$SMOKE/install/bin/sx" "$SMOKE/bin/sx"

    cat > "$SMOKE/work/hello.sx" <<'EOF'
@import "modules/std.sx";

main :: () {
    print("hello from release\n");
}
EOF

    cat > "$SMOKE/work/probe.h" <<'EOF'
#include <stddef.h>
#include <stdint.h>
int64_t sx_release_add(int64_t a, int64_t b);
EOF

    cat > "$SMOKE/work/probe.c" <<'EOF'
#include "probe.h"
int64_t sx_release_add(int64_t a, int64_t b) { return a + b; }
EOF

    cat > "$SMOKE/work/c_probe.sx" <<'EOF'
@import "modules/std.sx";
@import c {
    @include "probe.h";
    @source "probe.c";
};

main :: () {
    print("{}\n", sx_release_add(19, 23));
}
EOF

    cat > "$SMOKE/work/answer.cc" <<'EOF'
#include <array>
#include <numeric>

extern "C" int sx_release_cpp_sum(void) {
    std::array<int, 3> parts{20, 18, 4};
    return std::accumulate(parts.begin(), parts.end(), 0);
}
EOF

    cat > "$SMOKE/work/cpp_probe.sx" <<'EOF'
@import "modules/std.sx";

lib :: @import c {
    @source "answer.cc";
};

sx_release_cpp_sum :: () -> i32 @extern(lib);

main :: () {
    print("{}\n", sx_release_cpp_sum());
}
EOF

    cat > "$SMOKE/work/probe.test.sx" <<'EOF'
@import "modules/std.sx";
@import "modules/std/test.sx";

@test("a block of a test reads as written") {
    block := mem.alloc(context.allocator, u8, 2);
    defer mem.free(context.allocator, block);
    block[0] = 40;
    block[1] = 2;
    try test.expectEqual(block[0] + block[1], 42 as u8);
}
EOF

    got_version="$(env -u SX_STDLIB_PATH -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "$SMOKE/bin/sx" --version)"
    if [ "$got_version" != "sx ${VERSION}" ]; then
        echo "error: expected 'sx ${VERSION}', got '${got_version}'" >&2
        exit 1
    fi

    got_hello="$(cd "$SMOKE/work" && env -u SX_STDLIB_PATH -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "$SMOKE/bin/sx" run hello.sx)"
    if [ "$got_hello" != "hello from release" ]; then
        echo "error: expected 'hello from release', got '${got_hello}'" >&2
        exit 1
    fi

    got_c="$(cd "$SMOKE/work" && env -u SX_STDLIB_PATH -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "$SMOKE/bin/sx" run c_probe.sx)"
    if [ "$got_c" != "42" ]; then
        echo "error: expected '42' from C import smoke test, got '${got_c}'" >&2
        exit 1
    fi

    got_cpp="$(cd "$SMOKE/work" && env -u SX_STDLIB_PATH -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "$SMOKE/bin/sx" run cpp_probe.sx)"
    if [ "$got_cpp" != "42" ]; then
        echo "error: expected '42' from C++ import smoke test, got '${got_cpp}'" >&2
        exit 1
    fi

    # The link of a self-contained build runs the zig on PATH.
    (cd "$SMOKE/work" && env -u SX_STDLIB_PATH -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "$SMOKE/bin/sx" build --self-contained hello.sx -o hello >/dev/null)
    got_self_contained="$(env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH "$SMOKE/work/hello")"
    if [ "$got_self_contained" != "hello from release" ]; then
        echo "error: expected 'hello from release' from the self-contained build, got '${got_self_contained}'" >&2
        exit 1
    fi

    if ! (cd "$SMOKE/work" && env -u SX_STDLIB_PATH -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "$SMOKE/bin/sx" test probe.test.sx); then
        echo "error: sx test of the release smoke test failed" >&2
        exit 1
    fi
fi

echo "Packaged: $ARCHIVE_FILE"
cat "$CHECKSUM_FILE"
