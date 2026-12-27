#!/bin/bash
# Compares two compilers' `sx ir-dump` over every corpus entry
# (`examples/<category>/<name>.sx`): stdout, stderr and exit status.
#
# Usage:
#   bash tests/ir_parity.sh <base-sx> <base-library> <head-sx> <head-library>
#
# A mangled name embeds the absolute path of its source file, so each side's
# library is copied to one path before that side's pass. SX_PARITY_JOBS sets
# the number of parallel `--batch` workers (default 8). SX_PARITY_CATEGORIES
# restricts the pass to a space-separated list of category directory names.
# Exits 1 when any entry differs.

set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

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

if [ -n "${SX_PARITY_CATEGORIES:-}" ]; then
    : > "$work/entries"
    for cat in $SX_PARITY_CATEGORIES; do
        find "examples/$cat" -mindepth 1 -maxdepth 1 -name '*.sx' ! -type d >> "$work/entries"
    done
    LC_ALL=C sort -o "$work/entries" "$work/entries"
else
    find examples -mindepth 2 -maxdepth 2 -name '*.sx' ! -type d | LC_ALL=C sort > "$work/entries"
fi
total=$(wc -l < "$work/entries" | tr -d ' ')

# pass <side> <sx> <library>: dumps every entry into $work/<side>/ via --batch workers.
pass() {
    local side=$1 sx=$2 lib=$3 start=$SECONDS
    rm -rf "$work/library"
    cp -R "$lib" "$work/library"
    sed 's|/[^/]*$||' "$work/entries" | sort -u | while read -r dir; do
        mkdir -p "$work/$side/$dir"
    done
    SX_STDLIB_PATH="$work/library" python3 - "$sx" "$work/$side" "$work/entries" "$jobs" <<'PY'
import os, subprocess, sys, threading

sx_exe, out_root, entries_path, jobs_str = sys.argv[1:5]
jobs = max(1, int(jobs_str))
with open(entries_path, "r") as f:
    entries = [line.rstrip("\n") for line in f if line.strip()]

shards = [entries[i::jobs] for i in range(min(jobs, max(1, len(entries))))]
errors = []

def run_shard(shard):
    if not shard:
        return
    proc = subprocess.Popen(
        [sx_exe, "--batch"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
    )
    try:
        for entry in shard:
            req = f"2\0ir-dump\0{entry}\0".encode("utf-8")
            proc.stdin.write(req)
            proc.stdin.flush()
            header = proc.stdout.readline().decode("utf-8").strip()
            if not header:
                raise RuntimeError(f"batch worker closed before answering {entry}")
            kind, code, out_len, err_len = header.split()
            out_bytes = proc.stdout.read(int(out_len))
            err_bytes = proc.stdout.read(int(err_len))
            stem = os.path.join(out_root, entry[:-3])
            with open(stem + ".out", "wb") as f:
                f.write(out_bytes)
            with open(stem + ".err", "wb") as f:
                f.write(err_bytes)
            status = code if kind == "exit" else f"signal:{code}"
            with open(stem + ".exit", "w") as f:
                f.write(status + "\n")
    except Exception as exc:
        errors.append(exc)
    finally:
        proc.stdin.close()
        proc.wait()

threads = [threading.Thread(target=run_shard, args=(s,)) for s in shards]
for t in threads:
    t.start()
for t in threads:
    t.join()
if errors:
    raise errors[0]
PY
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
