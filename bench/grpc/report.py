"""Prints the tables of bench/BENCH-GRPC.md from the results of run-codec.sh
and run-call.sh.

    python3 bench/grpc/report.py results/codec.jsonl results/call.jsonl

With --clients, prints a table of the clients of each load and kind of call
from the results of run-call.sh with CLIENTS="loadgen sx".

    python3 bench/grpc/report.py --clients results/call-clients.jsonl
"""

import json
import statistics
import sys
from collections import defaultdict

SHAPES = ["small", "nested", "numbers", "strings", "large"]
DECODERS = ["upb", "upb-alias", "upb-fasttable", "upb-fasttable-alias", "protobuf-cpp",
            "prost", "protobuf-go", "vtprotobuf", "vtprotobuf-unsafe", "sx"]
ENCODERS = ["upb", "protobuf-cpp", "prost", "protobuf-go", "vtprotobuf", "sx"]
SERVERS = ["cpp-cq", "cpp-callback", "tonic", "go", "sx"]
CLIENTS = ["loadgen", "sx"]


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


def clients(path):
    time = defaultdict(list)
    alloc = {}
    for line in open(path):
        r = json.loads(line)
        key = (r["load"], r["kind"], r["transport"], r["cores"], r["impl"], r.get("client", "loadgen"))
        if r["pass"] == "time":
            time[key].append(r)
        else:
            alloc[key] = r
    for load, flight in (("pingpong", "1 in flight"), ("saturated", "128 in flight")):
        for kind in ("unary", "stream"):
            keys = [k for k in time if k[0] == load and k[1] == kind]
            if not keys:
                continue
            print(f"\n{kind.capitalize()} calls, {load}, {flight}, by client:\n")
            print("| transport | cores | server | client | calls/s | spread | p50 µs | p99 µs | client CPU µs/call "
                  "| server CPU µs/call | server allocs/call | server bytes/call |")
            print("|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
            for transport in ("h2c", "tls"):
                cores = sorted({k[3] for k in keys if k[2] == transport}, key=int)
                for c in cores:
                    for impl in SERVERS:
                        for client in CLIENTS:
                            key = (load, kind, transport, c, impl, client)
                            if key not in time:
                                continue
                            rs = sorted(time[key], key=lambda r: r["calls_per_s"])
                            m = rs[len(rs) // 2]
                            spread = (rs[-1]["calls_per_s"] - rs[0]["calls_per_s"]) / m["calls_per_s"]
                            a = alloc.get(key)
                            allocs = f"{a['allocs_per_call']:.1f}" if a else "–"
                            abytes = f"{a['alloc_bytes_per_call']:,.0f}" if a else "–"
                            print(f"| {transport} | {c} | {impl} | {client} | {m['calls_per_s']:,.0f} | {spread:.0%} "
                                  f"| {m['p50_us']:,.1f} | {m['p99_us']:,.1f} "
                                  f"| {m['loadgen_cpu_s'] * 1e6 / m['calls']:.2f} | {m['server_cpu_us_per_call']:.2f} "
                                  f"| {allocs} | {abytes} |")
            sx = [r for k, rs in time.items() if k in keys and k[5] == "sx" for r in rs]
            if sx:
                print(f"\nThe sx client, {kind} calls, {load}, median over its time runs:\n")
                print("| allocations from context.allocator per call | their bytes per call | mallocs per call | peak RSS MiB |")
                print("|---:|---:|---:|---:|")
                med = lambda f: statistics.median(r[f] for r in sx)
                print(f"| {med('client_call_allocs_per_call'):.2f} | {med('client_call_alloc_bytes_per_call'):.0f} "
                      f"| {med('client_mallocs_per_call'):.4f} | {med('client_hwm_kb') / 1024:.1f} |")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--clients":
        clients(sys.argv[2])
    elif len(sys.argv) == 3:
        codec(sys.argv[1])
        calls(sys.argv[2])
    else:
        sys.exit(__doc__)
