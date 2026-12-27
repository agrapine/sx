"""Check the self-hosted report reader against recorded benchmark data."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import no_crash_reports


ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "bench/grpc/results"
CODEC = RESULTS / "codec.jsonl"
CALL = RESULTS / "call.jsonl"


def records(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


class Report(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory(prefix="sx-report-")
        cls.addClassCleanup(work.cleanup)
        cls.report = Path(work.name) / "report"
        sx = os.environ.get("SX_BIN") or ROOT / "bin/sx"
        subprocess.run(
            [sx, "build", "--opt", "2", "bench/report.sx", "-o", cls.report],
            cwd=ROOT, env=dict(os.environ, SX_STDLIB_PATH=str(ROOT / "library")), check=True,
        )

    def fixture(self, rows, blank_lines=0):
        path = self.report.with_name("input.jsonl")
        lines = (json.dumps(row, separators=(",", ":")) + "\n" for row in rows)
        path.write_text("\n" * blank_lines + "".join(lines))
        return path

    def rejects(self, message, *args):
        result = subprocess.run([self.report, *args], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_missing_shape(self):
        codec = self.fixture(row for row in records(CODEC) if row["shape"] != "large")
        self.rejects("no lines for shape large", "--board", "codec", codec)

    def test_invalid_cores(self):
        rows = records(CALL)
        for row in rows:
            if row["cores"] == "4":
                row["cores"] = "four"
        self.rejects("invalid cores 'four'", CODEC, self.fixture(rows))

    def test_missing_codec_time(self):
        rows = records(CODEC)
        for row in rows:
            if (row["impl"], row["shape"], row["op"]) == ("sx", "small", "decode"):
                del row["ns"]
        self.rejects("missing ns", self.fixture(rows), CALL)

    def test_missing_client_memory(self):
        rows = records(RESULTS / "call-clients.jsonl")
        for row in rows:
            if row.get("client") == "sx":
                del row["client_hwm_kb"]
        self.rejects("missing client_hwm_kb", "--clients", self.fixture(rows))

    def test_line_number_includes_blank_lines(self):
        row = records(ROOT / "bench/results/httpz.jsonl")[0]
        del row["requests_per_s"]
        path = self.fixture([row], blank_lines=2)
        self.rejects(":3: missing requests_per_s", "--board", "http", path)


if __name__ == "__main__":
    no_crash_reports.disable()
    unittest.main()
