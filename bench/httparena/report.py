#!/usr/bin/env python3
"""Writes results/latest.json and results/REPORT.md from the results of
HttpArena's benchmark.sh --save (results/<profile>/<conns>/<framework>.json):
sx against each other framework of the run, for each profile and connection
count. With --base-json, a competitor that has no result file gets its row
from an earlier latest.json."""
import argparse
import datetime
import json
import math
import os
import re
import sys
import time

# The profiles that offer a fixed request rate, and the RPS that gets the full
# rate factor on each (95% of the offered rate). There the rank comes from the
# score of HttpArena's scripts/latency_score.py:
#   100 * min(1, rps / full rate) * (W_CPU * cpu + W_P99 * p99 + W_MEAN * mean)
# where, against the least value of the profile and connection count,
#   cpu  = least CPU time per request / CPU time per request
#   p99  = 1 - log10(p99 / least p99) / P99_DECADES, clamped to 0..1
#   mean = 1 - log10(mean / least mean) / MEAN_DECADES, clamped to 0..1
FIXED_RATE = {"latency-10k": 9_500.0, "latency-1m": 950_000.0, "8gbit": 47_500.0,
              "connections-1m": 237_500.0, "connections-1m-tls": 237_500.0}
W_CPU, W_P99, W_MEAN = 0.50, 0.25, 0.25
P99_DECADES, MEAN_DECADES = 3.0, 1.0

# The held-connection profiles of FIXED_RATE score what holding the fleet
# costs, with four equal terms in place of the three above:
#   100 * min(1, rps / full rate) * (cpu + mem + p50 + p99) / 4
# where mem = least peak RSS / peak RSS, and p50 is scored as p99 is.
HELD = {"connections-1m", "connections-1m-tls"}
H_CPU, H_MEM, H_P50, H_P99 = 0.25, 0.25, 0.25, 0.25

# The profiles that score the size of the responses, as HttpArena's own score
# does: an entry's effective RPS is rps * (min bpr / bpr)^2, where bpr is its
# bytes per response and min bpr is the least bpr of the profile and
# connection count. An entry with no bpr is unranked.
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
# Bytes per second. gcannon, the load generator of json-comp, writes KB/s, MB/s
# and GB/s in powers of 1024.
BANDWIDTH = {"B/s": 1.0, "KB/s": 1024.0, "MB/s": 1024.0 ** 2, "GB/s": 1024.0 ** 3,
             "KiB/s": 1024.0, "MiB/s": 1024.0 ** 2, "GiB/s": 1024.0 ** 3}


def conns_order(conns):
    return int(conns) if conns.isdigit() else 0


def utc(seconds):
    return datetime.datetime.fromtimestamp(seconds, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def metrics(profile, raw):
    """The numbers of a result of benchmark.sh, or of one of its runs."""
    m = {
        "rps": raw.get("rps") or 0,
        "cpu_percent": number(raw.get("cpu"), {"%": 1.0}),
        "p99_ms": number(raw.get("p99_latency"), LATENCY),
        "p50_ms": number(raw.get("p50_latency"), LATENCY),
        "avg_ms": number(raw.get("avg_latency"), LATENCY),
        "rss_mib": number(raw.get("memory"), MEMORY),
        "status_2xx": raw.get("status_2xx", 0),
        "status_4xx": raw.get("status_4xx", 0),
        "status_5xx": raw.get("status_5xx", 0),
        "cpu_per_req_us": raw.get("cpu_per_req_us"),
        "rate_ratio": raw.get("rate_ratio"),
        "bandwidth": raw.get("bandwidth"),
    }
    if profile in COMPRESSED:
        bandwidth = number(raw.get("bandwidth"), BANDWIDTH)
        m["bpr"] = bandwidth / m["rps"] if bandwidth and m["rps"] else None
    return m


def load(root, profiles, frameworks, sx_commit, digests):
    """{profile: {conns: {framework: row}}} of each result file that exists.
    The measured_at of a row is the time that benchmark.sh wrote its file."""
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
                    with open(path) as f:
                        raw = json.load(f)
                except (OSError, ValueError) as e:
                    print(f"report: cannot read {path}: {e}", file=sys.stderr)
                    continue
                if not isinstance(raw, dict):
                    print(f"report: {path} is not a JSON object", file=sys.stderr)
                    continue
                row = metrics(profile, raw)
                row["language"] = raw.get("language", "")
                row["measured_at"] = utc(os.path.getmtime(path))
                row["image_digest"] = digests.get(fw)
                if fw == "sx":
                    row["sx_commit"] = sx_commit
                if isinstance(raw.get("runs"), list):
                    row["runs"] = [dict(metrics(profile, run), run=run.get("run")) for run in raw["runs"]]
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
        r["effective_rps"] = r["rps"] * (least / bpr) ** 2 if bpr else None


def clamp(v):
    return min(1.0, max(0.0, v))


def linear(value, best):
    return clamp(best / value) if value and best else 0.0


def decades(value, best, span):
    return clamp(1.0 - math.log10(max(value, best) / best) / span) if value and best else 0.0


def score_fixed_rate(profile, rows):
    """Sets the score of each row of `rows`, against the least values of
    `rows`."""
    def least(key):
        return min((r[key] for r in rows.values() if r.get(key)), default=None)
    cpu, p99, mean = least("cpu_per_req_us"), least("p99_ms"), least("avg_ms")
    mem, p50 = least("rss_mib"), least("p50_ms")
    for r in rows.values():
        if profile in HELD:
            quality = (H_CPU * linear(r.get("cpu_per_req_us"), cpu)
                       + H_MEM * linear(r.get("rss_mib"), mem)
                       + H_P50 * decades(r.get("p50_ms"), p50, P99_DECADES)
                       + H_P99 * decades(r.get("p99_ms"), p99, P99_DECADES))
        else:
            quality = (W_CPU * linear(r.get("cpu_per_req_us"), cpu)
                       + W_P99 * decades(r.get("p99_ms"), p99, P99_DECADES)
                       + W_MEAN * decades(r.get("avg_ms"), mean, MEAN_DECADES))
        r["score"] = 100.0 * clamp((r["rps"] or 0) / FIXED_RATE[profile]) * quality


def value(profile, row):
    """The number that `row` ranks on (more is better), or None when the row
    has none."""
    if profile in COMPRESSED:
        return row["effective_rps"]
    if profile in FIXED_RATE:
        return row["score"]
    return row["rps"]


def ranked(profile, rows):
    """The frameworks of `rows` that have a rank, best first, and the
    frameworks that have none, by RPS."""
    order = sorted((fw for fw in rows if value(profile, rows[fw]) is not None),
                   key=lambda fw: -value(profile, rows[fw]))
    unranked = sorted((fw for fw in rows if value(profile, rows[fw]) is None),
                      key=lambda fw: -(rows[fw]["rps"] or 0))
    return order, unranked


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
    ap.add_argument("--sx-commit", required=True)
    ap.add_argument("--httparena-sha", default="")
    ap.add_argument("--host", default="")
    ap.add_argument("--server-cpus", default="")
    ap.add_argument("--loadgen-cpus", default="")
    ap.add_argument("--threads", default="")
    ap.add_argument("--runs", default="")
    ap.add_argument("--duration", default="")
    ap.add_argument("--base-json", help="a latest.json that gives each competitor row "
                    "that has no result file under --httparena")
    ap.add_argument("--image-digests", help="a JSON object that gives the image digest "
                    "of each framework that has a result file")
    a = ap.parse_args()

    profiles = [p for p in a.profiles.split(",") if p]
    frameworks = a.frameworks.split()
    digests = {}
    if a.image_digests:
        with open(a.image_digests) as f:
            digests = json.load(f)
    data = load(a.httparena, profiles, frameworks, a.sx_commit, digests)
    if a.base_json:
        with open(a.base_json) as f:
            merge_base(data, json.load(f)["profiles"], profiles, frameworks)
    for profile, by_conns in data.items():
        for rows in by_conns.values():
            if profile in COMPRESSED:
                score_compressed(rows)
            elif profile in FIXED_RATE:
                score_fixed_rate(profile, rows)

    meta = {
        "measured_at": utc(time.time()),
        "host": a.host, "httparena_sha": a.httparena_sha, "sx_commit": a.sx_commit,
        "server_cpus": a.server_cpus, "loadgen_cpus": a.loadgen_cpus, "threads": a.threads,
        "runs": a.runs, "duration": a.duration, "frameworks": frameworks, "profiles": profiles,
    }
    summary = []
    for profile in profiles:
        for conns, rows in data.get(profile, {}).items():
            order, unranked = ranked(profile, rows)
            entry = {"profile": profile, "connections": int(conns), "entries": len(rows),
                     "scorable": len(order), "unranked": len(unranked)}
            if order:
                entry["leader"] = order[0]
                entry["leader_rps"] = rows[order[0]]["rps"]
            if "sx" in rows:
                entry["sx_rps"] = rows["sx"]["rps"]
            if "sx" in order:
                entry["sx_rank"] = order.index("sx") + 1
                lead = value(profile, rows[order[0]])
                entry["sx_vs_leader"] = value(profile, rows["sx"]) / lead if lead else None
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
                 "There the rank comes from the score of HttpArena's `scripts/latency_score.py`: "
                 "`100 * min(1, rps / (95% of the rate)) * (0.50 * CPU + 0.25 * p99 + 0.25 * mean)`. "
                 "CPU is the least CPU time per request of the table divided by that of the entry. "
                 "p99 falls from 1 to 0 over 3 decades above the least p99 of the table, "
                 "and mean over 1 decade above the least mean latency. "
                 "`connections-1m` and `connections-1m-tls` hold a million connections at 250,000 RPS, "
                 "and score `100 * min(1, rps / 237,500) * (0.25 * CPU + 0.25 * RSS + 0.25 * p50 + 0.25 * p99)`. "
                 "RSS is the least peak RSS of the table divided by that of the entry, "
                 "and p50 falls over 3 decades as p99 does. "
                 "`sx / leader` is the score of sx divided by that of the leader. "
                 "On `json-comp` the rank comes from the effective RPS, `rps * (min B/resp / B/resp)^2`, "
                 "where B/resp is the bytes per response, and `sx / leader` is the effective RPS of sx "
                 "divided by that of the leader. An entry with no B/resp is unranked, and the rank of sx "
                 "counts only the scorable entries. "
                 "On the other profiles `sx / leader` is the RPS of sx divided by that of the leader. "
                 "Measured is the UTC date of the measurement of a row.")
    lines.append("")
    lines.append("## Summary")
    lines.append("")
    lines.append("| Profile | Conns | sx RPS | sx rank | Leader | Leader RPS | sx / leader |")
    lines.append("|---|---:|---:|---:|---|---:|---:|")
    for e in summary:
        leader = f"{e['leader']} | {fmt(e['leader_rps'])}" if "leader" in e else "- | -"
        if "sx_rank" in e:
            of = (f"{e['scorable']} scorable ({e['unranked']} unranked)" if e["unranked"]
                  else f"{e['entries']}")
            lines.append(f"| {e['profile']} | {e['connections']} | {fmt(e['sx_rps'])} | {e['sx_rank']} of {of} | "
                         f"{leader} | {fmt(e['sx_vs_leader'], 2)} |")
        elif "sx_rps" in e:
            lines.append(f"| {e['profile']} | {e['connections']} | {fmt(e['sx_rps'])} | unranked | {leader} | - |")
        else:
            lines.append(f"| {e['profile']} | {e['connections']} | not run | - | {leader} | - |")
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
            held = profile in HELD
            compressed = profile in COMPRESSED
            head = "| # | Framework | RPS | CPU% | p99 | RSS | 2xx |"
            rule = "|---:|---|---:|---:|---:|---:|---:|"
            if fixed:
                head += f" {'p50' if held else 'Mean'} | CPU µs/req | Rate held | Score |"
                rule += "---:|---:|---:|---:|"
            if compressed:
                head += " B/resp | Effective RPS |"
                rule += "---:|---:|"
            head += " Measured |"
            rule += "---|"
            lines.append(head)
            lines.append(rule)
            order, unranked = ranked(profile, rows)
            places = [(str(i), fw) for i, fw in enumerate(order, 1)] + [("unranked", fw) for fw in unranked]
            for place, fw in places:
                r = rows[fw]
                name = f"**{fw}**" if fw == "sx" else fw
                row = (f"| {place} | {name} | {fmt(r['rps'])} | {fmt(r['cpu_percent'], 1, '%')} | "
                       f"{fmt(r['p99_ms'], 3 if fixed else 2, ' ms')} | {fmt(r['rss_mib'], 1, ' MiB')} | {fmt(r['status_2xx'])} |")
                if fixed:
                    ratio = r["rate_ratio"]
                    middle = r.get("p50_ms") if held else r["avg_ms"]
                    row += (f" {fmt(middle, 3, ' ms')} | {fmt(r['cpu_per_req_us'], 3)} | "
                            f"{fmt(ratio * 100 if ratio is not None else None, 1, '%')} | {fmt(r['score'], 1)} |")
                if compressed:
                    row += f" {fmt(r.get('bpr'))} | {fmt(r['effective_rps'])} |"
                measured = r.get("measured_at")
                row += f" {measured[:10] if measured else '-'} |"
                lines.append(row)
    with open(os.path.join(a.out, "REPORT.md"), "w") as f:
        f.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
