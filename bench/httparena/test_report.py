#!/usr/bin/env python3
"""Runs report.py on fixture result files: python3 bench/httparena/test_report.py"""
import json
import os
import subprocess
import sys
import tempfile
import unittest

REPORT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "report.py")


def raw(rps, bandwidth="0"):
    return {"rps": rps, "cpu": "50%", "p99_latency": "1.5ms", "avg_latency": "0.5ms",
            "memory": "10MiB", "status_2xx": rps * 5, "language": "X", "bandwidth": bandwidth}


def row(rps):
    return {"rps": rps, "cpu_percent": 50.0, "p99_ms": 1.5, "avg_ms": 0.5, "rss_mib": 10.0,
            "status_2xx": rps * 5, "status_4xx": 0, "status_5xx": 0,
            "cpu_per_req_us": None, "rate_ratio": None, "language": "X"}


class Report(unittest.TestCase):
    def run_report(self, results, base=None, profiles="baseline,json-h2c"):
        """latest.json of report.py on `results` ({profile: {conns: {fw: rps}}},
        or {fw: (rps, bandwidth)})."""
        with tempfile.TemporaryDirectory() as d:
            for profile, by_conns in results.items():
                for conns, rows in by_conns.items():
                    os.makedirs(os.path.join(d, "arena", "results", profile, conns))
                    for fw, result in rows.items():
                        with open(os.path.join(d, "arena", "results", profile, conns, fw + ".json"), "w") as f:
                            json.dump(raw(*result) if isinstance(result, tuple) else raw(result), f)
            args = [sys.executable, REPORT, "--httparena", os.path.join(d, "arena"),
                    "--out", os.path.join(d, "out"), "--profiles", profiles,
                    "--frameworks", "sx proa actix"]
            if base is not None:
                with open(os.path.join(d, "base.json"), "w") as f:
                    json.dump({"meta": {}, "summary": [], "profiles": base}, f)
                args += ["--base-json", os.path.join(d, "base.json")]
            subprocess.run(args, check=True)
            with open(os.path.join(d, "out", "latest.json")) as f:
                return json.load(f)

    def test_measured_at_is_utc_iso8601(self):
        out = self.run_report({"baseline": {"512": {"sx": 100}}})
        self.assertRegex(out["meta"]["measured_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")

    def test_base_json_gives_only_missing_competitor_rows(self):
        out = self.run_report(
            {"baseline": {"512": {"sx": 100, "actix": 300}}},
            base={"baseline": {"512": {"sx": row(1), "proa": row(200), "actix": row(2)},
                               "4096": {"proa": row(400)}},
                  "json-h2c": {"512": {"sx": row(3), "actix": row(500)}}})
        p = out["profiles"]
        self.assertEqual(p["baseline"]["512"]["sx"]["rps"], 100)
        self.assertEqual(p["baseline"]["512"]["actix"]["rps"], 300)
        self.assertEqual(p["baseline"]["512"]["proa"]["rps"], 200)
        self.assertEqual(p["baseline"]["4096"], {"proa": row(400)})
        self.assertEqual(p["json-h2c"], {"512": {"actix": row(500)}})
        summary = {(e["profile"], e["connections"]): e for e in out["summary"]}
        self.assertEqual(summary[("baseline", 512)]["sx_rank"], 3)
        self.assertNotIn("sx_rank", summary[("json-h2c", 512)])

    def test_json_comp_ranks_by_effective_rps(self):
        out = self.run_report(
            {"json-comp": {"512": {"sx": (100, "97.66KB/s"), "proa": (200, "390.63KB/s")}}},
            profiles="json-comp")
        rows = out["profiles"]["json-comp"]["512"]
        self.assertAlmostEqual(rows["sx"]["bpr"], 1000, delta=1)
        self.assertAlmostEqual(rows["proa"]["bpr"], 2000, delta=1)
        self.assertAlmostEqual(rows["sx"]["effective_rps"], 100, delta=0.5)
        self.assertAlmostEqual(rows["proa"]["effective_rps"], 50, delta=0.5)
        summary = {(e["profile"], e["connections"]): e for e in out["summary"]}
        self.assertEqual(summary[("json-comp", 512)]["sx_rank"], 1)
        self.assertAlmostEqual(summary[("json-comp", 512)]["sx_vs_leader"], 1.0)


if __name__ == "__main__":
    unittest.main()
