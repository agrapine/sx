#!/usr/bin/env bash
# Build and package a self-contained sx release archive and its SHA256 checksum.

set -euo pipefail
source "$(dirname "$0")/no_crash_reports.sh"

usage() {
    cat >&2 <<'EOF'
Usage: scripts/package-release.sh --version <ver> --out-dir <dir> [options]

Options:
  --version <ver>       Release tag that matches the compiler version (optional v prefix)
  --out-dir <dir>       Output directory for the tarball and .sha256 file
  --platform <os-arch>  darwin-arm64 | darwin-x86_64 | linux-x86_64 | linux-arm64 |
                        windows-x86_64 (on Linux, with a zig on the PATH)
  --llvm-prefix <path>  LLVM 22 prefix (default: brew --prefix llvm@22 or /usr/lib/llvm-22)
  --windows-llvm <path> LLVM 22 for Windows x86_64, whose clang.exe and opt.exe the
                        Windows archive holds
  --emit-darwin-ir DIR  On Linux, also write the macOS seed IR for this CPU
  --darwin-ir DIR       On macOS, read the matching Linux build's seed IR
  --macos-min VERSION   Minimum macOS version of the installed compiler
  --no-smoke            Skip extracting and running the archive smoke test
EOF
    exit 1
}

VERSION=""
OUT_DIR=""
PLATFORM=""
LLVM_PREFIX=""
WINDOWS_LLVM=""
EMIT_DARWIN_IR=""
DARWIN_IR=""
MACOS_MIN=""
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
        --windows-llvm)
            WINDOWS_LLVM="${2:-}"; shift 2 ;;
        --emit-darwin-ir)
            EMIT_DARWIN_IR="${2:-}"; shift 2 ;;
        --darwin-ir)
            DARWIN_IR="${2:-}"; shift 2 ;;
        --macos-min)
            MACOS_MIN="${2:-}"; shift 2 ;;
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
[[ "$VERSION" =~ ^[0-9a-zA-Z][0-9a-zA-Z.+_-]*$ ]] || { echo "error: invalid release version" >&2; exit 1; }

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

case "$PLATFORM/$(detect_platform)" in
    "$PLATFORM/$PLATFORM"|windows-x86_64/linux-*) ;;
    *) echo "error: build on the release platform" >&2; exit 1 ;;
esac
case "$PLATFORM" in
    darwin-*) [ -n "$DARWIN_IR" ] && [ -n "$MACOS_MIN" ] && [ -z "$EMIT_DARWIN_IR" ] || usage ;;
    linux-*) [ -z "$DARWIN_IR" ] && [ -z "$MACOS_MIN" ] || usage ;;
    windows-*) [ -n "$WINDOWS_LLVM" ] && [ -z "$DARWIN_IR$MACOS_MIN$EMIT_DARWIN_IR" ] || usage ;;
esac
[ -z "$WINDOWS_LLVM" ] || [ "${PLATFORM%%-*}" = windows ] || usage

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
        linux-*|windows-*)
            LLVM_PREFIX="/usr/lib/llvm-22"
            ;;
    esac
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FULL_VERSION=$(awk -F'"' '/^SX_VERSION / { print $2 }' "$ROOT_DIR/compiler/driver/version.sx")
if ! [[ "$FULL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+\ build\ [0-9]+$ ]] || [ "${FULL_VERSION%% *}" != "$VERSION" ]; then
    echo "error: release tag $VERSION does not match SX $FULL_VERSION" >&2
    exit 1
fi
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sx-package.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

ARCHIVE_STEM="sx-${VERSION}-${PLATFORM}"
STAGE_PARENT="$WORK_DIR/stage"
STAGE="$STAGE_PARENT/$ARCHIVE_STEM"
mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/licenses"
export CLANG="$LLVM_PREFIX/bin/clang"
export LLVM_OPT="$LLVM_PREFIX/bin/opt"
if [ ! -x "$CLANG" ]; then CLANG="$LLVM_PREFIX/bin/clang-22"; fi
if [ ! -x "$LLVM_OPT" ]; then LLVM_OPT="$LLVM_PREFIX/bin/opt-22"; fi
EXE=""
case "$PLATFORM" in windows-*) EXE=".exe" ;; esac
DARWIN_TARGET="${PLATFORM#*-}-apple-darwin"

echo "Building sx ${FULL_VERSION} for ${PLATFORM}..."
if [ -n "$DARWIN_IR" ]; then
    [ "$(cat "$DARWIN_IR/revision")" = "$(git -C "$ROOT_DIR" rev-parse HEAD)" ] || {
        echo "error: macOS seed belongs to another revision" >&2; exit 1
    }
    (cd "$DARWIN_IR" && shasum -a 256 -c driver.ll.sha256)
    grep -Fxq "target triple = \"$DARWIN_TARGET\"" "$DARWIN_IR/driver.ll" || {
        echo "error: expected $DARWIN_TARGET seed IR" >&2; exit 1
    }
    export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"
    "$CLANG" -Wno-override-module -O2 "$DARWIN_IR/driver.ll" \
        "$ROOT_DIR/library/vendors/sx_trace_runtime/sx_trace.c" -o "$WORK_DIR/seed"
    (cd "$ROOT_DIR" && SX_STDLIB_PATH="$ROOT_DIR/library" "$WORK_DIR/seed" build \
        --backend llvm --no-cache --no-self-contained --opt 2 --flag flags.shield=false --lflags "-Wl,-rpath,@loader_path/../lib" \
        compiler/driver/main.sx -o "$STAGE/bin/sx")
elif [ -n "$EXE" ]; then
    bash "$ROOT_DIR/scripts/build-selfhost.sh" --output "$WORK_DIR/sx"
    (cd "$ROOT_DIR" && SX_STDLIB_PATH="$ROOT_DIR/library" "$WORK_DIR/sx" build \
        --no-cache --target win64-gnu --self-contained --opt 2 --flag flags.shield=false \
        compiler/driver/main.sx -o "$STAGE/bin/sx.exe")
    TOOLS_PREFIX="$LLVM_PREFIX"
    CLANG="$WINDOWS_LLVM/bin/clang.exe"
    LLVM_OPT="$WINDOWS_LLVM/bin/opt.exe"
    LLVM_PREFIX="$WINDOWS_LLVM"
else
    bash "$ROOT_DIR/scripts/build-selfhost.sh" --output "$STAGE/bin/sx"
    if [ -n "$EMIT_DARWIN_IR" ]; then
        mkdir -p "$EMIT_DARWIN_IR"
        EMIT_DARWIN_IR="$(cd "$EMIT_DARWIN_IR" && pwd)"
        (cd "$ROOT_DIR" && SX_STDLIB_PATH="$ROOT_DIR/library" "$STAGE/bin/sx" emit-ll \
            --target "$DARWIN_TARGET" compiler/driver/main.sx -o "$EMIT_DARWIN_IR/driver.ll")
        git -C "$ROOT_DIR" rev-parse HEAD > "$EMIT_DARWIN_IR/revision"
        (cd "$EMIT_DARWIN_IR" && sha256sum driver.ll > driver.ll.sha256)
    fi
fi

printf '%s\n' "$FULL_VERSION" > "$STAGE/VERSION"
cp -R "$ROOT_DIR/library" "$STAGE/library"
cp -L "$CLANG" "$STAGE/bin/clang$EXE"
cp -L "$LLVM_OPT" "$STAGE/bin/opt$EXE"
EXECUTABLES=("$STAGE/bin/sx$EXE" "$STAGE/bin/clang$EXE" "$STAGE/bin/opt$EXE")
chmod u+w "${EXECUTABLES[@]}"
[ -x "${EXECUTABLES[0]}" ] || { echo "error: missing ${EXECUTABLES[0]}" >&2; exit 1; }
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

macos_notices() {
    local prefix="$1" file dest
    if [ -d "$prefix/conda-meta" ]; then
        # The Intel build collects licenses from the extracted Conda packages.
        if [ ! -d "$STAGE/licenses/conda" ]; then
            cp -R "$prefix/licenses" "$STAGE/licenses/conda"
        fi
        return
    fi
    dest="$STAGE/licenses/$(basename "$prefix")"
    if [ -d "$dest" ]; then return; fi
    for file in "$prefix"/LICENSE* "$prefix"/COPYING* "$prefix"/NOTICE*; do
        [ -f "$file" ] || continue
        mkdir -p "$dest"
        cp "$file" "$dest/"
    done
    [ -d "$dest" ] || { echo "error: no license in $prefix" >&2; exit 1; }
}

macos_rpaths() {
    otool -l "$1" | awk '$1 == "cmd" && $2 == "LC_RPATH" {found=1; next} found && $1 == "path" {print $2; found=0}'
}

bundle_macos_libs() {
    local -a queue=("${EXECUTABLES[@]}")
    # Clang passes libLTO to the linker without loading it as a dependency.
    if [ -f "$LLVM_PREFIX/lib/libLTO.dylib" ]; then
        cp -L "$LLVM_PREFIX/lib/libLTO.dylib" "$STAGE/lib/"
        chmod u+w "$STAGE/lib/libLTO.dylib"
        queue+=("$STAGE/lib/libLTO.dylib")
    fi
    local -a origin_dirs=()
    local file
    for file in "${queue[@]}"; do origin_dirs+=("$LLVM_PREFIX/lib"); done
    macos_notices "$LLVM_PREFIX"
    local runtime="$LLVM_PREFIX/lib/clang/22/lib/darwin/libclang_rt.osx.a"
    if [ -f "$runtime" ]; then
        mkdir -p "$STAGE/lib/clang/22/lib/darwin"
        cp "$runtime" "$STAGE/lib/clang/22/lib/darwin/"
    fi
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
                macos_notices "$(dirname "$(dirname "$resolved")")"
                cp -L "$resolved" "$STAGE/lib/$base"
                chmod u+w "$STAGE/lib/$base"
                queue+=("$STAGE/lib/$base")
                origin_dirs+=("$(dirname "$resolved")")
            fi
        done < <(otool -L "$current" | tail -n +2 | awk '{print $1}')
    done

    local target rpath needed self_id
    for target in "${queue[@]}"; do
        self_id=""
        needed='@loader_path/../lib'
        if [[ "$target" == *.dylib ]]; then
            self_id="$(otool -D "$target" | sed -n '2p' | awk '{print $1}')"
            needed='@loader_path'
        fi
        while IFS= read -r dep; do
            [ -n "$dep" ] && [ "$dep" != "$self_id" ] || continue
            case "$dep" in
                /usr/lib/*|/System/Library/*|@rpath/*) continue ;;
            esac
            install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$target"
        done < <(otool -L "$target" | tail -n +2 | awk '{print $1}')
        if [ -n "$self_id" ]; then
            install_name_tool -id "@rpath/$(basename "$target")" "$target"
        fi
        local kept=0
        while IFS= read -r rpath; do
            if [ "$rpath" = "$needed" ] && [ "$kept" -eq 0 ]; then
                kept=1
            else
                install_name_tool -delete_rpath "$rpath" "$target"
            fi
        done < <(macos_rpaths "$target")
        if [ "$kept" -eq 0 ]; then
            install_name_tool -add_rpath "$needed" "$target"
        fi
        codesign --force --sign - "$target" >/dev/null 2>&1
        [ "$(macos_rpaths "$target")" = "$needed" ] || {
            echo "error: $target must use LC_RPATH $needed" >&2; exit 1
        }
    done

    local bin="$STAGE/bin/sx"
    local want_minos
    want_minos="$(normalize_macos_version "$MACOS_MIN")"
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

    for target in "${queue[@]}"; do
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

linux_notice() {
    local path pkg
    path="$(readlink -f "$1")"
    pkg="$(dpkg-query -S "$path" 2>/dev/null || dpkg-query -S "${path#/usr}")"
    pkg="${pkg%%:*}"
    mkdir -p "$STAGE/licenses/$pkg"
    cp -L "/usr/share/doc/$pkg/copyright" "$STAGE/licenses/$pkg/"
}

bundle_linux_libs() {
    for tool in readelf ldd patchelf; do
        command -v "$tool" >/dev/null 2>&1 || {
            echo "error: required tool '$tool' not found on PATH" >&2
            exit 1
        }
    done

    local -a queue=("${EXECUTABLES[@]}")
    linux_notice "$CLANG"
    linux_notice "$LLVM_OPT"
    linux_notice "$CLANG_INCLUDE_SRC/stddef.h"
    cp -R /usr/share/common-licenses "$STAGE/licenses/"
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

            linux_notice "$resolved"
            cp -L "$resolved" "$STAGE/lib/$soname"
            chmod u+w "$STAGE/lib/$soname"
            queue+=("$STAGE/lib/$soname")
        done < <(readelf -d "$current" | sed -n 's/.*(NEEDED).*Shared library: \[\(.*\)\].*/\1/p')
    done

    local exe
    for exe in "${EXECUTABLES[@]}"; do
        patchelf --force-rpath --set-rpath '$ORIGIN/../lib' "$exe"
    done
    for lib in "$STAGE/lib"/*.so*; do
        [ -f "$lib" ] || continue
        patchelf --force-rpath --set-rpath '$ORIGIN' "$lib"
    done

    # Verify with an empty LD_LIBRARY_PATH that every non-base library loads from $STAGE/lib.
    local stage_real verify_out
    stage_real="$(cd "$STAGE" && pwd -P)"
    for exe in "${EXECUTABLES[@]}"; do
        verify_out="$(LD_LIBRARY_PATH="" ldd "$exe")"
        if printf '%s\n' "$verify_out" | grep -q 'not found'; then
            echo "error: unresolved shared library in $exe:" >&2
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
    done
}

# Windows itself must hold each DLL that an executable of the archive loads.
check_windows_imports() {
    local exe dll
    for exe in "${EXECUTABLES[@]}"; do
        while IFS= read -r dll; do
            case "$(printf '%s' "$dll" | tr '[:upper:]' '[:lower:]')" in
                advapi32.dll|api-ms-win-*|bcrypt.dll|dbghelp.dll|iphlpapi.dll|kernel32.dll|ntdll.dll|ole32.dll|oleaut32.dll|shell32.dll|user32.dll|version.dll|ws2_32.dll) ;;
                *) echo "error: $exe loads '$dll', which Windows does not hold" >&2; exit 1 ;;
            esac
        done < <("$TOOLS_PREFIX/bin/llvm-readobj" --coff-imports "$exe" | awk '$1 == "Name:" { print $2 }')
    done
}

case "$PLATFORM" in
    darwin-*) bundle_macos_libs ;;
    linux-*)  bundle_linux_libs ;;
    windows-*)
        check_windows_imports
        linux_notice "$TOOLS_PREFIX/bin/clang"
        ;;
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

if [ -n "$EXE" ]; then
    echo "The smoke test of the Windows archive runs on Windows."
elif [ "$RUN_SMOKE" -eq 1 ]; then
    unset CLANG LLVM_OPT SX_ZIG SDKROOT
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
    if [ "$got_version" != "sx ${FULL_VERSION}" ]; then
        echo "error: expected 'sx ${FULL_VERSION}', got '${got_version}'" >&2
        exit 1
    fi

    (
        cd "$SMOKE/work"
        unset SX_STDLIB_PATH LD_LIBRARY_PATH DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH
        "$SMOKE/bin/sx" ir --opt 2 hello.sx > hello.ll
        grep -q '@main(' hello.ll
        "$SMOKE/bin/sx" build --no-cache --no-self-contained hello.sx -o host
        [ "$(./host)" = "hello from release" ]
        "$SMOKE/bin/sx" build --no-cache --opt 2 hello.sx -o hello
        [ "$(./hello)" = "hello from release" ]
    )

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

    if ! (cd "$SMOKE/work" && env -u SX_STDLIB_PATH -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "$SMOKE/bin/sx" test probe.test.sx); then
        echo "error: sx test of the release smoke test failed" >&2
        exit 1
    fi
fi

echo "Packaged: $ARCHIVE_FILE"
cat "$CHECKSUM_FILE"
