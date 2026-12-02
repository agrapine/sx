#!/bin/bash
# Compares std gzip and std brotli with libdeflate and libbrotlienc on
# HttpArena-shaped JSON, web assets and incompressible bytes.
#
# Usage: bash bench/compress/run.sh [reps]
# Requires: python3, cc, libdeflate, libbrotlienc, libbrotlidec.
#
# Each row gives the bytes of one response, the encode and decode speed in
# MB/s, the heap allocations of one SX call, and the effective score
# mbps * (refBytes / bytes)^2 against the C reference of the same row.

set -e
cd "$(dirname "$0")/../.."
REPS=${1:-2000}
OUT=.sx-tmp/bench-compress
mkdir -p "$OUT"
python3 bench/compress/payloads.py "$OUT/payloads"
cc -O2 -o "$OUT/ref" bench/compress/ref.c -ldeflate -lbrotlienc -lbrotlidec
./zig-out/bin/sx build --opt 3 --cpu native -o "$OUT/sx" bench/compress/sx.sx
NAMES="json-4k json-12k json-32k html css js binary"
"$OUT/ref" "$OUT/payloads" "$REPS" $NAMES > "$OUT/ref.txt"
"$OUT/sx" "$OUT/payloads" "$REPS" $NAMES > "$OUT/sx.txt"
python3 - "$OUT/ref.txt" "$OUT/sx.txt" <<'PY'
import sys
ref = {}
for line in open(sys.argv[1]):
    lib, codec, name, size, n, enc, dec = line.split()
    ref[(codec, name)] = (int(n), float(enc), float(dec))
print("| payload | codec | bytes | ref bytes | enc MB/s | ref enc MB/s | dec MB/s | ref dec MB/s | allocs/call | score | ref score |")
print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
for line in open(sys.argv[2]):
    _, codec, name, size, n, enc, dec, allocs = line.split()
    rn, renc, rdec = ref[(codec, name)]
    n, enc, dec = int(n), float(enc), float(dec)
    score = enc * (rn / n) ** 2
    print("| %s | %s | %d | %d | %.0f | %.0f | %.0f | %.0f | %s | %.0f | %.0f |" % (name, codec, n, rn, enc, renc, dec, rdec, allocs, score, renc))
PY
