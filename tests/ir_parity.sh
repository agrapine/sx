#!/bin/bash
# Compares two compilers' `sx ir-dump` over every corpus entry
# (`examples/<category>/<name>.sx`): stdout, stderr and exit status.
#
# Usage:
#   bash tests/ir_parity.sh <base-sx> <base-library> <head-sx> <head-library>
#
# A mangled name embeds the absolute path of its source file, so each side's
# library is copied to one path before that side's pass. SX_PARITY_JOBS sets
# the number of parallel jobs (default 8). Exits 1 when any entry differs.

set -euo pipefail

if [ $# -ne 4 ]; then
    echo "usage: bash tests/ir_parity.sh <base-sx> <base-library> <head-sx> <head-library>" >&2
    exit 2
fi

for sx in "$1" "$3"; do
    if [ ! -f "$sx" ] || [ ! -x "$sx" ]; then
        echo "ir_parity: $sx is not an executable file" >&2
        exit 2
    fi
done

base_sx="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
base_lib="$(cd "$2" && pwd)"
head_sx="$(cd "$(dirname "$3")" && pwd)/$(basename "$3")"
head_lib="$(cd "$4" && pwd)"
jobs="${SX_PARITY_JOBS:-8}"

cd "$(dirname "$0")/.."

work="$(mktemp -d "${TMPDIR:-/tmp}/sx-ir-parity.XXXXXX")"
trap 'rm -rf "$work"' EXIT

find examples -mindepth 2 -maxdepth 2 -name '*.sx' ! -type d | LC_ALL=C sort > "$work/entries"
total=$(wc -l < "$work/entries" | tr -d ' ')

# pass <side> <sx> <library>: dumps every entry into $work/<side>/.
pass() {
    local side=$1 sx=$2 lib=$3 start=$SECONDS
    rm -rf "$work/library"
    cp -R "$lib" "$work/library"
    sed 's|/[^/]*$||' "$work/entries" | sort -u | while read -r dir; do
        mkdir -p "$work/$side/$dir"
    done
    tr '\n' '\0' < "$work/entries" | SX_STDLIB_PATH="$work/library" xargs -0 -n 1 -P "$jobs" \
        "$BASH" -c 'out="$2/${3%.sx}"; "$1" ir-dump "$3" > "$out.out" 2> "$out.err" < /dev/null; echo $? > "$out.exit"' \
        _ "$sx" "$work/$side"
    echo "ir_parity: $side: $total entries in $((SECONDS - start)) s"
}

pass base "$base_sx" "$base_lib"
pass head "$head_sx" "$head_lib"

differ=0
while read -r entry; do
    b="$work/base/${entry%.sx}"
    h="$work/head/${entry%.sx}"
    if cmp -s "$b.exit" "$h.exit" && cmp -s "$b.err" "$h.err" && cmp -s "$b.out" "$h.out"; then
        continue
    fi
    differ=$((differ + 1))
    echo "$entry"
    if ! cmp -s "$b.exit" "$h.exit"; then
        echo "  exit: base $(cat "$b.exit"), head $(cat "$h.exit")"
    fi
    for stream in err out; do
        if ! cmp -s "$b.$stream" "$h.$stream"; then
            echo "  std$stream:"
            diff -U0 "$b.$stream" "$h.$stream" | tail -n +3 | head -n 10 | sed 's/^/    /' || true
        fi
    done
done < "$work/entries"

echo "ir_parity: $differ of $total entries differ"
[ "$differ" -eq 0 ]
