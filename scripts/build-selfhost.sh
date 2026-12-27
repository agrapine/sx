#!/usr/bin/env bash
# Build the host driver from the Linux source bootstrap or a pinned SX seed.
set -euo pipefail
source "$(dirname "$0")/no_crash_reports.sh"

usage() {
    echo 'usage: bash scripts/build-selfhost.sh [--output FILE] [--seed FILE --sha256 HEX]' >&2
    exit 2
}

out="$(dirname "$0")/../bin/sx"
seed= digest=
while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || usage
    case "$1" in
        --output) out=$2 ;;
        --seed) seed=$2 ;;
        --sha256) digest=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$out" ] || usage
case "$out" in /*) ;; *) out=$PWD/$out ;; esac
if [ -n "$seed" ]; then
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || usage
    case "$seed" in /*) ;; *) seed=$PWD/$seed ;; esac
else
    [ -z "$digest" ] || usage
fi

cd "$(dirname "$0")/.."
export SX_STDLIB_PATH="$PWD/library"
case "$(uname -m)" in
    x86_64) arch=x86_64; cpu=x86_64 ;;
    aarch64|arm64) arch=arm64; cpu=aarch64 ;;
    *) echo "Unsupported CPU: $(uname -m)" >&2; exit 1 ;;
esac
case "$(uname -s)" in
    Linux) triple="$cpu-unknown-linux-gnu" ;;
    Darwin) [ -n "$seed" ] || { echo 'macOS requires --seed and --sha256' >&2; exit 2; } ;;
    *) echo "Unsupported host: $(uname -s)" >&2; exit 1 ;;
esac
sha() {
    if command -v sha256sum >/dev/null; then
        sha256sum < "$1" | awk '{print $1}'
    else
        shasum -a 256 < "$1" | awk '{print $1}'
    fi
}

stop() {
    printf '%s\n' "$1" 'Read "Building SX" in readme.md for the tools that the build needs.' >&2
    exit 1
}
llvm_dirs=(/opt/homebrew/opt/llvm@22/bin /usr/local/opt/llvm@22/bin)
[ "$(uname -s)" != Linux ] || llvm_dirs=(/usr/lib/llvm-22/bin "${llvm_dirs[@]}")
# Set the variable $2 to the path of the LLVM tool $1.
find_llvm() {
    local name=$1 variable=$2 path= dir output version
    if [ -n "${!variable:-}" ]; then
        path=$(command -v "${!variable}") || stop "Missing $name of LLVM 22: $variable names ${!variable}, which is not a program."
    else
        for dir in "${llvm_dirs[@]}"; do
            if [ -x "$dir/$name" ]; then path=$dir/$name; break; fi
        done
        [ -n "$path" ] || path=$(command -v "$name-22" || command -v "$name") ||
            stop "Missing $name of LLVM 22: it is not in ${llvm_dirs[*]}, and PATH has no $name-22 or $name. Install LLVM 22, or set $variable to the path of $name."
    fi
    output=$("$path" --version 2>&1) || stop "$name does not run: $path --version gives: $output"
    [[ "$output" =~ version\ ([0-9]+)([0-9.]*) ]] || stop "Cannot read the version of $name: $path --version gives: $output"
    version=${BASH_REMATCH[1]}${BASH_REMATCH[2]}
    # Apple numbers its Clang apart from LLVM.
    [[ -n "$seed" && "$output" == "Apple clang "* ]] || [ "${BASH_REMATCH[1]}" -ge 22 ] ||
        stop "$name is too old: $path is version $version, and SX needs version 22. Install LLVM 22, or set $variable to the path of its $name."
    export "$variable=$path"
}
find_llvm clang CLANG
if [ -z "$seed" ]; then
    find_llvm opt LLVM_OPT
    command -v file >/dev/null || stop 'Missing file: PATH has no program with this name.'
fi

[ ! -d "$out" ] || usage
mkdir -p "$(dirname "$out")"
work=$(mktemp -d "$(dirname "$out")/.sx-build.XXXXXX")
trap 'rm -rf "$work"' EXIT
driver=compiler/driver/main.sx
if [ -n "$seed" ]; then
    cp "$seed" "$work/seed"
    [ "$(sha "$work/seed")" = "$digest" ] || { echo 'SX seed SHA-256 mismatch' >&2; exit 1; }
    case "$("$work/seed" --version)" in
        'sx-boot '*|'sx '*" build "[0-9]*) ;;
        *) echo 'Expected a self-hosted SX seed' >&2; exit 1 ;;
    esac
    "$work/seed" build --backend llvm --no-self-contained --no-cache --opt 2 --flag flags.shield=false "$driver" -o "$work/sx"
else
    bash bootstrap/build-from-source.sh "$arch" "$work"
    echo "Source bootstrap $arch SHA-256 $(sha "$work/sx_self2")"
    "$work/sx_self2" emit-ll --target "$triple" "$driver" -o "$work/driver.ll"
    "$CLANG" -O2 "$work/driver.ll" library/vendors/sx_trace_runtime/sx_trace.c -lm -o "$work/sx"
    "$work/sx" build-native --arch "$arch" "$driver" -o "$work/check"
    cmp "$work/sx_self2" "$work/check"
fi
"$work/sx" --version
echo "Host compiler SHA-256 $(sha "$work/sx")"
mv -f "$work/sx" "$out"
