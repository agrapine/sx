#!/usr/bin/env python3
"""Runs report.py on fixture result files: python3 bench/httparena/test_report.py"""
import json
import os
import subprocess
import sys
import tempfile
import unittest

REPORT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "report.py")


def raw(rps, **fields):
    """A result file of benchmark.sh --save."""
    r = {"rps": rps, "cpu": "50%", "p99_latency": "1.5ms", "avg_latency": "0.5ms",
         "memory": "10MiB", "status_2xx": rps * 5, "language": "X", "bandwidth": "0"}
    r.update(fields)
    return r


def row(rps, **fields):
    """A row of latest.json."""
    r = {"rps": rps, "cpu_percent": 50.0, "p99_ms": 1.5, "avg_ms": 0.5, "rss_mib": 10.0,
         "status_2xx": rps * 5, "status_4xx": 0, "status_5xx": 0,
         "cpu_per_req_us": None, "rate_ratio": None, "language": "X"}
    r.update(fields)
    return r


class Report(unittest.TestCase):
    def run_report(self, results, base=None, profiles="baseline,json-h2c", digests=None, mtime=None):
        """latest.json and REPORT.md of report.py on `results`
        ({profile: {conns: {fw: rps or the JSON value of the result file}}}).
        `mtime` is the time of each result file."""
        with tempfile.TemporaryDirectory() as d:
            for profile, by_conns in results.items():
                for conns, rows in by_conns.items():
                    os.makedirs(os.path.join(d, "arena", "results", profile, conns))
                    for fw, result in rows.items():
                        path = os.path.join(d, "arena", "results", profile, conns, fw + ".json")
                        with open(path, "w") as f:
                            json.dump(raw(result) if isinstance(result, int) else result, f)
                        if mtime is not None:
                            os.utime(path, (mtime, mtime))
            args = [sys.executable, REPORT, "--httparena", os.path.join(d, "arena"),
                    "--out", os.path.join(d, "out"), "--profiles", profiles,
                    "--frameworks", "sx proa actix", "--sx-commit", "new"]
            if base is not None:
                with open(os.path.join(d, "base.json"), "w") as f:
                    json.dump({"meta": {}, "summary": [], "profiles": base}, f)
                args += ["--base-json", os.path.join(d, "base.json")]
            if digests is not None:
                with open(os.path.join(d, "digests.json"), "w") as f:
                    json.dump(digests, f)
                args += ["--image-digests", os.path.join(d, "digests.json")]
            subprocess.run(args, check=True)
            with open(os.path.join(d, "out", "latest.json")) as f, open(os.path.join(d, "out", "REPORT.md")) as g:
                return json.load(f), g.read()

    @staticmethod
    def summary(latest):
        return {(e["profile"], e["connections"]): e for e in latest["summary"]}

    def test_composite_sums_the_families_against_the_best_of_each_profile(self):
        latest, report = self.run_report(
            {"baseline": {"4096": {"sx": 200, "proa": 100}, "16384": {"sx": 1, "proa": 900}},
             "baseline-h3": {"64": {"sx": 50, "proa": 100}},
             "echo-ws": {"512": {"sx": 300, "actix": 600}}},
            profiles="baseline,baseline-h3,echo-ws")
        families, overall = latest["composite"]["families"], latest["composite"]["overall"]
        self.assertAlmostEqual(families["h1"]["sx"], 1000.0)
        self.assertAlmostEqual(families["h1"]["proa"], 500.0)
        self.assertAlmostEqual(families["h3"]["sx"], 500.0)
        self.assertAlmostEqual(families["ws"]["actix"], 1000.0)
        self.assertAlmostEqual(overall["sx"], 2000.0)
        self.assertAlmostEqual(overall["proa"], 1500.0)
        self.assertAlmostEqual(overall["actix"], 1000.0)
        self.assertIn("League: flagship/emerging\n\n| # | Framework |", report)
        self.assertIn("| 1 | **sx** | 1,000 | 0 | 500 | 0 | 500 | 2,000 |", report)

    def test_composite_scores_async_at_the_24000_connections_of_zen(self):
        latest, _ = self.run_report({"async": {"24000": {"sx": 300, "proa": 600}}}, profiles="async")
        self.assertAlmostEqual(latest["composite"]["families"]["h1"]["sx"], 500.0)

    def test_composite_weighs_a_weight_group_by_its_scored_profiles(self):
        latest, _ = self.run_report({"json-tls": {"4096": {"sx": 100, "proa": 100}}}, profiles="json-tls")
        self.assertAlmostEqual(latest["composite"]["overall"]["sx"], 500.0)

    def test_measured_at_is_utc_iso8601(self):
        out, _ = self.run_report({"baseline": {"512": {"sx": 100}}})
        self.assertRegex(out["meta"]["measured_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")

    def test_base_json_gives_only_missing_competitor_rows(self):
        out, _ = self.run_report(
            {"baseline": {"512": {"sx": 100, "actix": 300}}},
            base={"baseline": {"512": {"proa": row(200), "actix": row(2)},
                               "4096": {"proa": row(400)}},
                  "json-h2c": {"512": {"actix": row(500)}}})
        p = out["profiles"]
        self.assertEqual(p["baseline"]["512"]["actix"]["rps"], 300)
        self.assertEqual(p["baseline"]["512"]["proa"]["rps"], 200)
        self.assertEqual(p["baseline"]["4096"], {"proa": row(400)})
        self.assertEqual(p["json-h2c"], {"512": {"actix": row(500)}})
        self.assertEqual(self.summary(out)[("baseline", 512)]["sx_rank"], 3)

    def test_sx_row_comes_only_from_a_result_file(self):
        out, report = self.run_report(
            {"baseline": {"512": {"sx": 100}}, "json-h2c": {"512": {"actix": 500}}},
            base={"baseline": {"512": {"sx": row(1, sx_commit="old")}},
                  "json-h2c": {"512": {"sx": row(3, sx_commit="old")}}})
        p = out["profiles"]
        self.assertEqual(p["baseline"]["512"]["sx"]["rps"], 100)
        self.assertEqual(p["baseline"]["512"]["sx"]["sx_commit"], "new")
        self.assertEqual(list(p["json-h2c"]["512"]), ["actix"])
        h2c = self.summary(out)[("json-h2c", 512)]
        self.assertNotIn("sx_rank", h2c)
        self.assertNotIn("sx_rps", h2c)
        self.assertIn("| json-h2c | 512 | not run | - | actix | 500 | - |", report)

    def test_json_comp_ranks_by_effective_rps(self):
        out, _ = self.run_report(
            {"json-comp": {"512": {"sx": raw(100, bandwidth="97.66KB/s"),
                                   "proa": raw(200, bandwidth="390.63KB/s")}}},
            profiles="json-comp")
        rows = out["profiles"]["json-comp"]["512"]
        self.assertAlmostEqual(rows["sx"]["bpr"], 1000, delta=1)
        self.assertAlmostEqual(rows["proa"]["bpr"], 2000, delta=1)
        self.assertAlmostEqual(rows["sx"]["effective_rps"], 100, delta=0.5)
        self.assertAlmostEqual(rows["proa"]["effective_rps"], 50, delta=0.5)
        e = self.summary(out)[("json-comp", 512)]
        self.assertEqual(e["sx_rank"], 1)
        self.assertAlmostEqual(e["sx_vs_leader"], 1.0)

    def test_json_comp_row_without_bpr_is_unranked(self):
        out, report = self.run_report(
            {"json-comp": {"4096": {"sx": raw(1, bandwidth="1.00KB/s"),
                                    "proa": raw(1_000_000, bandwidth="0")}}},
            profiles="json-comp")
        rows = out["profiles"]["json-comp"]["4096"]
        self.assertEqual(rows["sx"]["bpr"], 1024)
        self.assertIsNone(rows["proa"]["bpr"])
        self.assertIsNone(rows["proa"]["effective_rps"])
        e = self.summary(out)[("json-comp", 4096)]
        self.assertEqual((e["entries"], e["scorable"], e["unranked"]), (2, 1, 1))
        self.assertEqual((e["sx_rank"], e["leader"], e["leader_rps"]), (1, "sx", 1))
        self.assertIn("| json-comp | 4096 | 1 | 1 of 1 scorable (1 unranked) | sx | 1 | 1.00 |", report)
        self.assertIn("| unranked | proa | 1,000,000 |", report)

    def test_fixed_rate_ranks_by_upstream_score(self):
        # Least CPU time per request 8, least p99 0.1 ms, least mean 0.05 ms,
        # and 9500 RPS for the full rate factor.
        out, report = self.run_report(
            {"latency-10k": {"1024": {
                "sx": raw(9979, cpu_per_req_us=10.0, p99_latency="10ms", avg_latency="1ms", rate_ratio=0.9979),
                "proa": raw(9979, cpu_per_req_us=12.0, p99_latency="100us", avg_latency="50us", rate_ratio=0.9979),
                "actix": raw(4750, cpu_per_req_us=8.0, p99_latency="100us", avg_latency="50us", rate_ratio=0.5),
            }}},
            profiles="latency-10k")
        rows = out["profiles"]["latency-10k"]["1024"]
        # 100 * (0.5 * 8/10 + 0.25 * (1 - log10(100) / 3) + 0.25 * 0)
        self.assertAlmostEqual(rows["sx"]["score"], 100 * (0.4 + 0.25 / 3))
        # 100 * (0.5 * 8/12 + 0.25 + 0.25)
        self.assertAlmostEqual(rows["proa"]["score"], 100 * (1 / 3 + 0.5))
        # 100 * 4750/9500 * (0.5 + 0.25 + 0.25)
        self.assertAlmostEqual(rows["actix"]["score"], 50)
        e = self.summary(out)[("latency-10k", 1024)]
        self.assertEqual((e["sx_rank"], e["leader"], e["scorable"]), (3, "proa", 3))
        self.assertAlmostEqual(e["sx_vs_leader"], 0.58)
        self.assertIn("| 3 | **sx** | 9,979 | 50.0% | 10.000 ms | 10.0 MiB | 49,895 | 1.000 ms | 10.000 | 99.8% | 48.3 |",
                      report)

    def test_held_connections_score_cpu_memory_p50_and_p99(self):
        # Least CPU time per request 4, least RSS 100 MiB, least p50 0.1 ms,
        # least p99 1 ms, and 237,500 RPS for the full rate factor.
        out, report = self.run_report(
            {"connections-1m": {"1000000": {
                "sx": raw(249_000, cpu_per_req_us=4.0, memory="200MiB", p50_latency="1ms",
                          p99_latency="1ms", rate_ratio=0.996),
                "proa": raw(249_000, cpu_per_req_us=8.0, memory="100MiB", p50_latency="100us",
                            p99_latency="100ms", rate_ratio=0.996),
                "actix": raw(118_750, cpu_per_req_us=4.0, memory="100MiB", p50_latency="100us",
                             p99_latency="1ms", rate_ratio=0.475),
            }}},
            profiles="connections-1m")
        rows = out["profiles"]["connections-1m"]["1000000"]
        # 100 * (0.25 * 1 + 0.25 * 100/200 + 0.25 * (1 - log10(10) / 3) + 0.25 * 1)
        self.assertAlmostEqual(rows["sx"]["score"], 25 * (1 + 0.5 + 2 / 3 + 1))
        # 100 * (0.25 * 4/8 + 0.25 * 1 + 0.25 * 1 + 0.25 * (1 - log10(100) / 3))
        self.assertAlmostEqual(rows["proa"]["score"], 25 * (0.5 + 1 + 1 + 1 / 3))
        # 100 * 118750/237500 * 1
        self.assertAlmostEqual(rows["actix"]["score"], 50)
        e = self.summary(out)[("connections-1m", 1000000)]
        self.assertEqual((e["sx_rank"], e["leader"]), (1, "sx"))
        self.assertIn("| 1 | **sx** | 249,000 | 50.0% | 1.000 ms | 200.0 MiB | 1,245,000 | 1.000 ms | 4.000 | 99.6% | 79.2 |",
                      report)

    def test_rows_keep_their_provenance(self):
        runs = [{"run": 1, "rps": 90, "p99_latency": "2ms", "avg_latency": "0.6ms", "cpu": "40%",
                 "memory": "9MiB", "status_2xx": 450, "status_4xx": 0, "status_5xx": 0, "bandwidth": "0"},
                {"run": 2, "rps": 100, "p99_latency": "1.5ms", "avg_latency": "0.5ms", "cpu": "50%",
                 "memory": "10MiB", "status_2xx": 500, "status_4xx": 0, "status_5xx": 0, "bandwidth": "0"}]
        proa = row(200, measured_at="2026-11-27T08:00:00Z", image_digest="sha256:proa")
        out, report = self.run_report(
            {"baseline": {"512": {"sx": raw(100, runs=runs), "actix": 300}}},
            base={"baseline": {"512": {"proa": proa}}},
            digests={"sx": "sha256:sx", "actix": "sha256:actix"},
            mtime=1_800_000_000)
        rows = out["profiles"]["baseline"]["512"]
        self.assertEqual(rows["proa"], proa)
        self.assertEqual(rows["sx"]["measured_at"], "2027-01-15T08:00:00Z")
        self.assertEqual(rows["sx"]["image_digest"], "sha256:sx")
        self.assertEqual(rows["sx"]["sx_commit"], "new")
        self.assertEqual([(r["run"], r["rps"], r["p99_ms"]) for r in rows["sx"]["runs"]],
                         [(1, 90, 2.0), (2, 100, 1.5)])
        self.assertEqual(rows["actix"]["image_digest"], "sha256:actix")
        self.assertNotIn("sx_commit", rows["actix"])
        self.assertIn("| 2 | proa | 200 | 50.0% | 1.50 ms | 10.0 MiB | 1,000 | 2026-11-27 |", report)

    def test_result_file_that_is_not_an_object_is_skipped(self):
        out, report = self.run_report({"baseline": {"512": {"sx": 100, "actix": [300]}}})
        self.assertEqual(list(out["profiles"]["baseline"]["512"]), ["sx"])
        self.assertIn("| baseline | 512 | 100 | 1 of 1 | sx | 100 | 1.00 |", report)

    def test_null_rps_counts_as_zero(self):
        out, report = self.run_report(
            {"json-comp": {"512": {"sx": raw(100, bandwidth="97.66KB/s"),
                                   "actix": dict(raw(0, bandwidth="1.00KB/s"), rps=None)}}},
            profiles="json-comp")
        actix = out["profiles"]["json-comp"]["512"]["actix"]
        self.assertEqual((actix["rps"], actix["bpr"], actix["effective_rps"]), (0, None, None))
        self.assertIn("| unranked | actix | 0 |", report)

    def test_unranked_rows_with_null_rps_sort_as_zero(self):
        out, report = self.run_report(
            {"json-comp": {"512": {"sx": raw(100, bandwidth="97.66KB/s")}}},
            base={"json-comp": {"512": {"proa": dict(row(0), rps=None), "actix": row(5)}}},
            profiles="json-comp")
        e = self.summary(out)[("json-comp", 512)]
        self.assertEqual((e["entries"], e["scorable"], e["unranked"]), (3, 1, 2))
        self.assertLess(report.index("| unranked | actix | 5 |"), report.index("| unranked | proa | - |"))

    def test_runs_that_is_not_a_list_is_not_read(self):
        out, _ = self.run_report({"baseline": {"512": {"sx": raw(100, runs=None),
                                                       "actix": raw(300, runs={"run": 1, "rps": 300})}}})
        rows = out["profiles"]["baseline"]["512"]
        self.assertEqual((rows["sx"]["rps"], rows["actix"]["rps"]), (100, 300))
        self.assertNotIn("runs", rows["sx"])
        self.assertNotIn("runs", rows["actix"])


if __name__ == "__main__":
    unittest.main()
