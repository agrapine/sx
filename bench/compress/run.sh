#!/bin/bash
# Compares std gzip and std brotli with libdeflate and libbrotlienc on
# HttpArena-shaped JSON, web assets and incompressible bytes.
#
# Usage: bash bench/compress/run.sh [reps]
# Requires: python3, cc, libdeflate, libbrotlienc, libbrotlidec.
#
# Each row gives the bytes of one response, the encode and decode speed in
# MB/s, the heap allocations of all the warm SX calls of the row, and the
# effective score mbps * (refBytes / bytes)^2 against the C reference of
# the same row. The C reference of Brotli is the faster of a one-shot
# BrotliEncoderCompress and a new instance with the size hint that
# allocates from a warm arena, both at lgwin 16 for a response that fits it,
# in the generic mode for the binary payload. Both sides check the decoded
# bytes. The checksum rows give CRC-32 MB/s as encode and Adler-32 MB/s as
# decode.

set -e
source "$(dirname "$0")/../../scripts/no_crash_reports.sh"
cd "$(dirname "$0")/../.."
REPS=${1:-2000}
OUT=.sx-tmp/bench-compress
mkdir -p "$OUT"
python3 bench/compress/payloads.py "$OUT/payloads"
cc -O3 -march=native -o "$OUT/ref" bench/compress/ref.c -ldeflate -lbrotlienc -lbrotlidec
SX_STDLIB_PATH="$PWD/library" "${SX_BIN:-bin/sx}" build --opt 3 --cpu native -o "$OUT/sx" bench/compress/sx.sx
NAMES="json-ha-25 json-ha-40 json-ha-50 json-1k json-4k json-12k json-32k json-128k html css js binary"
# Interleaved rounds per payload; each side keeps its best round.
: > "$OUT/ref.txt"
: > "$OUT/sx.txt"
for name in $NAMES; do
    for round in 1 2 3; do
        "$OUT/ref" "$OUT/payloads" "$REPS" "$name" >> "$OUT/ref.txt"
        "$OUT/sx" "$OUT/payloads" "$REPS" "$name" >> "$OUT/sx.txt"
    done
done
python3 - "$OUT/ref.txt" "$OUT/sx.txt" <<'PY'
import sys
def best(path, sx):
    rows = {}
    for line in open(path):
        f = line.split()
        key = (f[1], f[2])
        n, enc, dec = int(f[4]), float(f[5]), float(f[6])
        allocs = f[7] if sx else "-"
        old = rows.get(key)
        if old:
            enc, dec = max(enc, old[1]), max(dec, old[2])
        rows[key] = (n, enc, dec, allocs)
    return rows
ref, sx = best(sys.argv[1], False), best(sys.argv[2], True)
print("| payload | codec | bytes | ref bytes | enc MB/s | ref enc MB/s | dec MB/s | ref dec MB/s | allocs/call | score | ref score |")
print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
for key, (n, enc, dec, allocs) in sx.items():
    rn, renc, rdec, _ = ref[key]
    score = enc * (rn / n) ** 2
    print("| %s | %s | %d | %d | %.0f | %.0f | %.0f | %.0f | %s | %.0f | %.0f |" % (key[1], key[0], n, rn, enc, renc, dec, rdec, allocs, score, renc))
# HttpArena json-comp scores a response by (minBpr / bpr)^2, with about 150
# bytes of HTTP head on each response. The mean over its three shapes.
print()
print("| json-comp codec | SX B/resp | ref B/resp | SX enc MB/s | ref enc MB/s | SX score | ref score |")
print("|---|---:|---:|---:|---:|---:|---:|")
shapes = ["json-ha-25", "json-ha-40", "json-ha-50"]
codecs = sorted({k[0] for k in sx if k[0] != "checksum"})
mean = {}
for codec in codecs:
    for side, rows in (("sx", sx), ("ref", ref)):
        if all((codec, s) in rows for s in shapes):
            b = sum(rows[(codec, s)][0] for s in shapes) / 3 + 150
            e = sum(rows[(codec, s)][1] for s in shapes) / 3
            mean[(codec, side)] = (b, e)
smallest = min(b for b, _ in mean.values())
for codec in codecs:
    if (codec, "sx") in mean and (codec, "ref") in mean:
        sb, se = mean[(codec, "sx")]
        rb, re = mean[(codec, "ref")]
        print("| %s | %.0f | %.0f | %.0f | %.0f | %.0f | %.0f |" % (codec, sb, rb, se, re, se * (smallest / sb) ** 2, re * (smallest / rb) ** 2))
PY
