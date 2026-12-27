"""Exercise the installed SX language server through its editor protocol."""

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from contextlib import contextmanager
from http.client import parse_headers
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import no_crash_reports


ROOT = Path(__file__).resolve().parents[1]
SX = Path(os.environ.get("SX_BIN", ROOT / "bin/sx")).resolve()
LIBRARY = Path(os.environ.get("SX_STDLIB_PATH", ROOT / "library")).resolve()
MAIN = r'''@import "modules/std.sx";

Point :: struct {
    x: i64;
    y: i64;
}

add :: (a: i64, b: i64) -> i64 {
    return a + b;
}

main :: () {
    p := Point{ x = 1, y = 2 };
    total := add(p.x, p.y);
    print("{}\n", total + ANNOUNCED);
}

announce :: () -> i64 {
    print("compile time\n");
    return 0;
}

ANNOUNCED :: @run announce();

@import "app/view.sx";

uses :: () -> i64 => one();
'''


def position(source, marker, offset=0):
    before = source[:source.index(marker) + offset]
    return {"line": before.count("\n"), "character": len(before.rpartition("\n")[2])}


def span(source, name):
    return {"start": position(source, name), "end": position(source, name, len(name))}


def resident_kib(pid):
    status = Path(f"/proc/{pid}/status")
    if status.exists():
        return int(status.read_text().split("VmRSS:")[1].split()[0])
    return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)]))


def timed_out(signum, frame):
    raise TimeoutError("The language server did not finish the editor session")


class Session(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="sx-editor-")
        self.addCleanup(work.cleanup)
        self.home = Path(work.name).resolve()

    def send(self, method, params, **fields):
        body = json.dumps(dict(jsonrpc="2.0", method=method, params=params, **fields)).encode()
        self.server.stdin.write(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
        self.server.stdin.flush()

    def receive(self):
        headers = parse_headers(self.server.stdout)
        self.assertIn("Content-Length", headers)
        size = int(headers["Content-Length"])
        return json.loads(self.server.stdout.read(size))

    def request(self, method, params):
        self.sequence += 1
        self.send(method, params, id=self.sequence)
        answer = self.receive()
        self.assertEqual(answer["id"], self.sequence)
        self.assertNotIn("error", answer)
        return answer["result"]

    @contextmanager
    def editor(self, root, executable=SX, *, env=None):
        if env is None:
            env = {"SX_STDLIB_PATH": str(LIBRARY)}
        with subprocess.Popen([executable, "lsp"], cwd=self.home, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as self.server:
            try:
                self.sequence = 0
                params = {"capabilities": {}}
                if root:
                    params["rootUri"] = root.as_uri()
                init = self.request("initialize", params)
                self.send("initialized", {})
                yield init["capabilities"]
                self.assertIsNone(self.request("shutdown", None))
                self.send("exit", None)
                self.assertEqual(self.server.wait(timeout=10), 0)
            finally:
                if self.server.poll() is None:
                    self.server.kill()

    def open_document(self, path):
        doc = {"uri": path.as_uri(), "version": 1, "languageId": "sx", "text": path.read_text()}
        self.send("textDocument/didOpen", {"textDocument": doc})

    def diagnostics(self, path, text=None, version=1):
        doc = {"uri": path.as_uri(), "version": version}
        if text is None:
            self.open_document(path)
        else:
            self.send("textDocument/didChange", {"textDocument": doc, "contentChanges": [{"text": text}]})
        note = self.receive()
        self.assertEqual(note["method"], "textDocument/publishDiagnostics")
        self.assertEqual(note["params"]["uri"], doc["uri"])
        return note["params"]["diagnostics"]


class Corpus(Session):
    def check_file(self, path):
        self.open_document(path)
        document = {"textDocument": {"uri": path.as_uri()}}
        # A check can publish errors in imports and clear diagnostics for earlier files.
        self.sequence += 1
        self.send("textDocument/documentSymbol", document, id=self.sequence)
        seen = False
        while True:
            msg = self.receive()
            if "id" in msg:
                self.assertEqual(msg["id"], self.sequence)
                self.assertNotIn("error", msg)
                break
            self.assertEqual(msg["method"], "textDocument/publishDiagnostics")
            seen |= msg["params"]["uri"] == path.as_uri()
            for diag in msg["params"]["diagnostics"]:
                self.assertNotIn("the compiler check", diag["message"])
        self.assertTrue(seen, "no diagnostics for the open file")
        self.send("textDocument/didClose", document)

    def test_examples(self):
        paths = sorted((ROOT / "examples").glob("*/*.sx"))
        self.assertTrue(paths)
        with self.editor(ROOT):
            for path in paths:
                signal.alarm(120)
                try:
                    self.check_file(path)
                except Exception as exc:
                    self.fail(f"{path}: {exc}")
        print(f"Language server checked {len(paths)} examples")


class Editor(Session):
    def setUp(self):
        super().setUp()
        self.project = self.home / "project"
        (self.project / "app").mkdir(parents=True)
        (self.project / "lib").mkdir()
        (self.project / "app/view.sx").write_text('@import "lib/util.sx";\n')
        (self.project / "lib/util.sx").write_text("one :: () -> i64 { return 1; }\n")
        self.main = self.project / "main.sx"
        self.main.write_text(MAIN)

    def query(self, method, marker, offset):
        return self.request("textDocument/" + method, {
            "textDocument": {"uri": self.main.as_uri()},
            "position": position(MAIN, marker, offset),
        })

    def test_workspace(self):
        with self.editor(self.project) as caps:
            self.assertEqual(caps["textDocumentSync"]["change"], 1)
            self.assertTrue(caps["hoverProvider"])
            self.assertTrue(caps["definitionProvider"])
            self.assertIn(".", caps["completionProvider"]["triggerCharacters"])
            self.assertEqual(self.diagnostics(self.main), [])
            broken = MAIN.replace("add(p.x, p.y)", "add(p.x, missing)")
            errors = self.diagnostics(self.main, broken, 2)
            self.assertEqual(len(errors), 1)
            self.assertEqual(errors[0]["message"], "undefined identifier: missing")
            self.assertEqual(errors[0]["range"], span(broken, "missing"))
            self.assertEqual(self.diagnostics(self.main, MAIN, 3), [])

            labels = [item["label"] for item in self.query("completion", "add(", 2)]
            self.assertEqual(labels[0], "add")
            self.assertTrue(all(label.startswith("ad") for label in labels))
            hover = self.query("hover", "add(", 1)
            self.assertEqual(hover["contents"]["value"], "```sx\nadd :: (a: i64, b: i64) -> i64\n```")
            local = self.query("definition", "add(", 1)
            self.assertEqual(local["uri"], self.main.as_uri())
            self.assertEqual(local["range"], span(MAIN, "add"))
            imported = self.query("definition", "print(", 1)
            self.assertTrue(imported["uri"].endswith("/modules/std.sx"))
            nested = self.query("definition", "one()", 1)
            self.assertEqual(nested["uri"], (self.project / "lib/util.sx").as_uri())

    def test_module_without_entry_point(self):
        module = self.home / "module.sx"
        source = '@import "modules/std.sx";\ntwice :: (v: i64) -> i64 { return v * 2; }\n'
        module.write_text(source)
        with self.editor(None):
            self.assertEqual(self.diagnostics(module), [])
            self.assertEqual(len(self.diagnostics(module, source.replace("}", ""), 2)), 1)

    def test_memory_after_repeated_queries(self):
        with self.editor(self.project):
            def queries():
                self.assertEqual(self.query("completion", "add(", 2)[0]["label"], "add")
                self.assertIn("print", self.query("hover", "print(", 1)["contents"]["value"])

            queries()
            before = resident_kib(self.server.pid)
            for _ in range(300):
                queries()
            self.assertLessEqual(resident_kib(self.server.pid) - before, 16 * 1024, "RSS growth in KiB")

    def test_relative_executable_finds_library_without_environment(self):
        tools = self.home / "install"
        (tools / "bin").mkdir(parents=True)
        shutil.copy2(SX, tools / "bin/sx")
        (tools / "library").symlink_to(LIBRARY, target_is_directory=True)
        (self.home / "bin").mkdir()
        (self.home / "bin/sx").symlink_to(tools / "bin/sx")
        with self.editor(self.project, "bin/sx", env={}):
            self.assertEqual(self.diagnostics(self.main), [])
            expected = (tools / "library/modules/std.sx").as_uri()
            self.assertEqual(self.query("definition", "print(", 1)["uri"], expected)


if __name__ == "__main__":
    no_crash_reports.disable()
    signal.signal(signal.SIGALRM, timed_out)
    signal.alarm(120)
    unittest.main()
