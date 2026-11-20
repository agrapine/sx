"""Prints the tables of bench/BENCH-GRPC.md from the results of run-codec.sh
and run-call.sh.

    python3 bench/grpc/report.py results/codec.jsonl results/call.jsonl
"""

import json
import statistics
import sys
from collections import defaultdict

SHAPES = ["small", "nested", "numbers", "strings", "large"]
DECODERS = ["upb", "upb-alias", "upb-fasttable", "upb-fasttable-alias", "protobuf-cpp",
            "prost", "protobuf-go", "vtprotobuf", "vtprotobuf-unsafe", "sx"]
ENCODERS = ["upb", "protobuf-cpp", "prost", "protobuf-go", "vtprotobuf", "sx"]
SERVERS = ["cpp-cq", "cpp-callback", "tonic", "go"]


def ns(v):
    return f"{v:.1f}" if v < 100 else f"{v:,.0f}"


def codec(path):
    runs = defaultdict(list)
    size = {}
    for line in open(path):
        r = json.loads(line)
        runs[r["op"], r["shape"], r["impl"]].append(r["ns"])
        size[r["shape"]] = r["bytes"]
    for op, impls in (("decode", DECODERS), ("encode", ENCODERS)):
        print(f"\n{op.capitalize()}, ns for one message (median of the runs):\n")
        print("| shape | bytes | " + " | ".join(impls) + " |")
        print("|---|---:|" + "---:|" * len(impls))
        for shape in SHAPES:
            cells = {i: statistics.median(runs[op, shape, i]) for i in impls if runs[op, shape, i]}
            best = min(cells.values())
            row = ["–" if v is None else f"**{ns(v)}**" if v == best else ns(v)
                   for v in (cells.get(i) for i in impls)]
            print(f"| {shape} | {size[shape]:,} | " + " | ".join(row) + " |")


def calls(path):
    time = defaultdict(list)
    alloc = {}
    for line in open(path):
        r = json.loads(line)
        key = (r["load"], r["kind"], r["transport"], r["cores"], r["impl"])
        if r["pass"] == "time":
            time[key].append(r)
        else:
            alloc[key] = r
    for load in ("pingpong", "saturated"):
        for kind in ("unary", "stream"):
            keys = [k for k in time if k[0] == load and k[1] == kind]
            if not keys:
                continue
            in_flight = time[keys[0]][0]["in_flight"]
            print(f"\n{kind.capitalize()} calls, {load}, {in_flight} in flight:\n")
            print("| transport | cores | server | calls/s | spread | p50 µs | p99 µs | CPU µs/call "
                  "| allocs/call | bytes/call | peak RSS MiB |")
            print("|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|")
            for transport in ("h2c", "tls"):
                cores = sorted({k[3] for k in keys}, key=int)
                for c in cores:
                    for impl in SERVERS:
                        key = (load, kind, transport, c, impl)
                        if key not in time:
                            continue
                        rs = sorted(time[key], key=lambda r: r["calls_per_s"])
                        m = rs[len(rs) // 2]
                        spread = (rs[-1]["calls_per_s"] - rs[0]["calls_per_s"]) / m["calls_per_s"]
                        a = alloc.get(key)
                        allocs = f"{a['allocs_per_call']:.1f}" if a else "–"
                        abytes = f"{a['alloc_bytes_per_call']:,.0f}" if a else "–"
                        print(f"| {transport} | {c} | {impl} | {m['calls_per_s']:,.0f} | {spread:.0%} "
                              f"| {m['p50_us']:,.1f} "
                              f"| {m['p99_us']:,.1f} | {m['server_cpu_us_per_call']:.2f} | {allocs} | {abytes} "
                              f"| {m['server_hwm_kb'] / 1024:.1f} |")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    codec(sys.argv[1])
    calls(sys.argv[2])
