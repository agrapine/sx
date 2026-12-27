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
    "${CLANG:-clang-22}" -O2 "$work/driver.ll" library/vendors/sx_trace_runtime/sx_trace.c -lm -o "$work/sx"
    "$work/sx" build-native --arch "$arch" "$driver" -o "$work/check"
    cmp "$work/sx_self2" "$work/check"
fi
"$work/sx" --version
echo "Host compiler SHA-256 $(sha "$work/sx")"
mv -f "$work/sx" "$out"
