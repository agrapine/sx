#!/usr/bin/env python3
"""Writes results/latest.json and results/REPORT.md from the results of
HttpArena's benchmark.sh --save (results/<profile>/<conns>/<framework>.json):
sx against each other framework of the run, for each profile and connection
count. With --base-json, a competitor that has no result file gets its row
from an earlier latest.json."""
import argparse
import datetime
import json
import os
import re
import sys

# The profiles that offer a fixed request rate. On them every framework that
# holds the rate has the same RPS, so the rank comes from the CPU time per
# request (lower is better), as HttpArena's own score does.
FIXED_RATE = {"latency-10k", "latency-1m", "8gbit"}

# The profiles that score the size of the responses, as HttpArena's own score
# does: an entry's effective RPS is rps * (min bpr / bpr)^2, where bpr is its
# bytes per response and min bpr is the least bpr of the profile and
# connection count.
COMPRESSED = {"json-comp"}


def number(text, units):
    """The value of a text like '1.5ms' or '230MiB' in the base unit of
    `units`, or None."""
    if text is None:
        return None
    m = re.match(r"^\s*([0-9.]+)\s*([A-Za-zµ%/]*)\s*$", str(text))
    if not m:
        return None
    unit = m.group(2)
    if unit not in units:
        return None
    return float(m.group(1)) * units[unit]


LATENCY = {"ns": 1e-6, "us": 1e-3, "µs": 1e-3, "ms": 1.0, "s": 1000.0, "": 1.0}
MEMORY = {"B": 1 / 1048576, "KiB": 1 / 1024, "MiB": 1.0, "GiB": 1024.0, "kB": 1 / 1048.576,
          "MB": 1 / 1.048576, "GB": 1000 / 1.048576, "": 1.0}
# Bytes per second. HttpArena writes KB/s, MB/s and GB/s in powers of 1024.
BANDWIDTH = {"B/s": 1.0, "KB/s": 1024.0, "MB/s": 1024.0 ** 2, "GB/s": 1024.0 ** 3,
             "KiB/s": 1024.0, "MiB/s": 1024.0 ** 2, "GiB/s": 1024.0 ** 3}


def conns_order(conns):
    return int(conns) if conns.isdigit() else 0


def load(root, profiles, frameworks):
    """{profile: {conns: {framework: row}}} of each result file that exists."""
    out = {}
    for profile in profiles:
        pdir = os.path.join(root, "results", profile)
        if not os.path.isdir(pdir):
            continue
        for conns in sorted(os.listdir(pdir), key=conns_order):
            for fw in frameworks:
                path = os.path.join(pdir, conns, fw + ".json")
                if not os.path.isfile(path):
                    continue
                try:
                    raw = json.load(open(path))
                except (OSError, ValueError) as e:
                    print(f"report: cannot read {path}: {e}", file=sys.stderr)
                    continue
                row = {
                    "rps": raw.get("rps", 0),
                    "cpu_percent": number(raw.get("cpu"), {"%": 1.0}),
                    "p99_ms": number(raw.get("p99_latency"), LATENCY),
                    "avg_ms": number(raw.get("avg_latency"), LATENCY),
                    "rss_mib": number(raw.get("memory"), MEMORY),
                    "status_2xx": raw.get("status_2xx", 0),
                    "status_4xx": raw.get("status_4xx", 0),
                    "status_5xx": raw.get("status_5xx", 0),
                    "cpu_per_req_us": raw.get("cpu_per_req_us"),
                    "rate_ratio": raw.get("rate_ratio"),
                    "language": raw.get("language", ""),
                }
                if profile in COMPRESSED:
                    bandwidth = number(raw.get("bandwidth"), BANDWIDTH)
                    row["bpr"] = bandwidth / row["rps"] if bandwidth and row["rps"] else None
                out.setdefault(profile, {}).setdefault(conns, {})[fw] = row
    return out


def merge_base(data, base, profiles, frameworks):
    """Adds to `data` each row of `base` (the profiles of a latest.json) that
    `data` does not have, for each framework of `frameworks` but sx: an sx row
    of `base` belongs to an earlier sx commit."""
    for profile in profiles:
        for conns, rows in base.get(profile, {}).items():
            for fw in frameworks:
                if fw != "sx" and fw in rows:
                    data.setdefault(profile, {}).setdefault(conns, {}).setdefault(fw, rows[fw])
    for profile, by_conns in data.items():
        data[profile] = {c: by_conns[c] for c in sorted(by_conns, key=conns_order)}


def score_compressed(rows):
    """Sets the effective_rps of each row of `rows` from its bpr. A row with no
    bpr has no effective_rps."""
    least = min((r["bpr"] for r in rows.values() if r.get("bpr")), default=None)
    for r in rows.values():
        bpr = r.get("bpr")
        r["effective_rps"] = r["rps"] * (least / bpr) ** 2 if bpr and least else None


def ranked(profile, rows):
    """The frameworks of `rows`, best first."""
    if profile in COMPRESSED:
        def key(fw):
            eff = rows[fw].get("effective_rps")
            return (0 if eff is not None else 1, -(eff or 0), -rows[fw]["rps"])
    elif profile in FIXED_RATE:
        def key(fw):
            r = rows[fw]
            cost = r["cpu_per_req_us"]
            held = (r["rate_ratio"] or 0) >= 0.95
            return (0 if held else 1, cost if cost is not None else float("inf"), -r["rps"])
    else:
        def key(fw):
            return (-rows[fw]["rps"],)
    return sorted(rows, key=key)


def fmt(v, digits=0, suffix=""):
    if v is None:
        return "-"
    if digits == 0:
        return f"{v:,.0f}{suffix}"
    return f"{v:,.{digits}f}{suffix}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--httparena", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--profiles", required=True)
    ap.add_argument("--frameworks", required=True)
    ap.add_argument("--httparena-sha", default="")
    ap.add_argument("--sx-commit", default="")
    ap.add_argument("--host", default="")
    ap.add_argument("--server-cpus", default="")
    ap.add_argument("--loadgen-cpus", default="")
    ap.add_argument("--threads", default="")
    ap.add_argument("--runs", default="")
    ap.add_argument("--duration", default="")
    ap.add_argument("--base-json", help="a latest.json that gives each competitor row "
                    "that has no result file under --httparena")
    a = ap.parse_args()

    profiles = [p for p in a.profiles.split(",") if p]
    frameworks = a.frameworks.split()
    data = load(a.httparena, profiles, frameworks)
    if a.base_json:
        with open(a.base_json) as f:
            merge_base(data, json.load(f)["profiles"], profiles, frameworks)
    for profile in COMPRESSED:
        for rows in data.get(profile, {}).values():
            score_compressed(rows)

    measured_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    meta = {
        "measured_at": measured_at,
        "host": a.host, "httparena_sha": a.httparena_sha, "sx_commit": a.sx_commit,
        "server_cpus": a.server_cpus, "loadgen_cpus": a.loadgen_cpus, "threads": a.threads,
        "runs": a.runs, "duration": a.duration, "frameworks": frameworks, "profiles": profiles,
    }
    summary = []
    for profile in profiles:
        for conns, rows in data.get(profile, {}).items():
            order = ranked(profile, rows)
            entry = {"profile": profile, "connections": int(conns), "entries": len(order),
                     "leader": order[0], "leader_rps": rows[order[0]]["rps"]}
            if "sx" in rows:
                entry["sx_rank"] = order.index("sx") + 1
                entry["sx_rps"] = rows["sx"]["rps"]
                lead, own = rows[order[0]], rows["sx"]
                if profile in FIXED_RATE:
                    cost, lead_cost = own["cpu_per_req_us"], lead["cpu_per_req_us"]
                    entry["sx_vs_leader"] = (lead_cost / cost) if cost and lead_cost else None
                elif profile in COMPRESSED:
                    eff, lead_eff = own["effective_rps"], lead["effective_rps"]
                    entry["sx_vs_leader"] = (eff / lead_eff) if eff is not None and lead_eff else None
                else:
                    entry["sx_vs_leader"] = (own["rps"] / lead["rps"]) if lead["rps"] else None
            summary.append(entry)

    os.makedirs(a.out, exist_ok=True)
    with open(os.path.join(a.out, "latest.json"), "w") as f:
        json.dump({"meta": meta, "summary": summary, "profiles": data}, f, indent=2, sort_keys=True)
        f.write("\n")

    lines = ["# HttpArena: sx against the top 10 entries", ""]
    lines.append(f"Host `{a.host}`, HttpArena `{a.httparena_sha[:12]}`, sx `{a.sx_commit[:12]}`. "
                 f"Server CPUs `{a.server_cpus}`, load generator CPUs `{a.loadgen_cpus}`, "
                 f"{a.threads} load generator threads, best of {a.runs} runs of {a.duration}. "
                 "bench/httparena/README.md says how the run is made.")
    lines.append("")
    lines.append("On `latency-10k`, `latency-1m` and `8gbit` the load generator offers a fixed rate. "
                 "There the rank comes from the CPU time per request of the entries that held 95% of the rate, "
                 "and `sx / leader` is the CPU time per request of the leader divided by that of sx. "
                 "On `json-comp` the rank comes from the effective RPS, `rps * (min B/resp / B/resp)^2`, "
                 "where B/resp is the bytes per response, and `sx / leader` is the effective RPS of sx "
                 "divided by that of the leader. "
                 "On the other profiles `sx / leader` is the RPS of sx divided by that of the leader.")
    lines.append("")
    lines.append("## Summary")
    lines.append("")
    lines.append("| Profile | Conns | sx RPS | sx rank | Leader | Leader RPS | sx / leader |")
    lines.append("|---|---:|---:|---:|---|---:|---:|")
    for e in summary:
        if "sx_rank" in e:
            lines.append(f"| {e['profile']} | {e['connections']} | {fmt(e['sx_rps'])} | {e['sx_rank']} of {e['entries']} | "
                         f"{e['leader']} | {fmt(e['leader_rps'])} | {fmt(e['sx_vs_leader'], 2) if e['sx_vs_leader'] is not None else '-'} |")
        else:
            lines.append(f"| {e['profile']} | {e['connections']} | not run | - | {e['leader']} | {fmt(e['leader_rps'])} | - |")
    missing = [p for p in profiles if p not in data]
    if missing:
        lines.append("")
        lines.append("No result: " + ", ".join(f"`{p}`" for p in missing) + ".")
    for profile in profiles:
        for conns, rows in data.get(profile, {}).items():
            lines.append("")
            lines.append(f"## {profile}, {conns} connections")
            lines.append("")
            fixed = profile in FIXED_RATE
            compressed = profile in COMPRESSED
            head = "| # | Framework | RPS | CPU% | p99 | RSS | 2xx |"
            rule = "|---:|---|---:|---:|---:|---:|---:|"
            if fixed:
                head += " CPU µs/req | Rate held |"
                rule += "---:|---:|"
            if compressed:
                head += " B/resp | Effective RPS |"
                rule += "---:|---:|"
            lines.append(head)
            lines.append(rule)
            for i, fw in enumerate(ranked(profile, rows), 1):
                r = rows[fw]
                name = f"**{fw}**" if fw == "sx" else fw
                row = (f"| {i} | {name} | {fmt(r['rps'])} | {fmt(r['cpu_percent'], 1, '%')} | "
                       f"{fmt(r['p99_ms'], 2, ' ms')} | {fmt(r['rss_mib'], 1, ' MiB')} | {fmt(r['status_2xx'])} |")
                if fixed:
                    ratio = r["rate_ratio"]
                    row += f" {fmt(r['cpu_per_req_us'], 3)} | {fmt(ratio * 100 if ratio is not None else None, 1, '%')} |"
                if compressed:
                    row += f" {fmt(r.get('bpr'))} | {fmt(r.get('effective_rps'))} |"
                lines.append(row)
    with open(os.path.join(a.out, "REPORT.md"), "w") as f:
        f.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
