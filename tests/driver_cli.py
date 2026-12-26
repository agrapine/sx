"""Exercise the SX command line in isolated project directories."""

import os
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SX = Path(os.environ.get("SX_BIN", ROOT / "bin/sx")).resolve()
LIBRARY = Path(os.environ.get("SX_STDLIB_PATH", ROOT / "library")).resolve()


class Driver(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="sx-driver-")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.env = dict(os.environ, SX_STDLIB_PATH=str(LIBRARY), TMPDIR=str(self.root))

    def invoke(self, *args, status=0, data=None):
        result = subprocess.run(args, cwd=self.root, env=self.env, input=data, capture_output=True, timeout=60)
        self.assertEqual(result.returncode, status, f"{args}\n{result.stderr.decode()}")
        return result

    def test_no_arguments_prints_usage_and_succeeds(self):
        result = self.invoke(SX)
        self.assertTrue(result.stderr.startswith(b"Usage: sx "), result.stderr)

    def test_unknown_command_prints_usage_and_fails(self):
        result = self.invoke(SX, "biuld", "cli-error.sx", status=1)
        self.assertTrue(result.stderr.startswith(b"Usage: sx "), result.stderr)

    def test_imported_c_source_and_include_directory_changes(self):
        (self.root / "value.sx").write_text('''@import "modules/std.sx";
inline if true { @import "unit.sx"; }
@test("value") { try test.expectEqual(repro_value(), 1); }
''')
        (self.root / "unit.sx").write_text('''lib :: @import c {
    @include "inc/anchor.h";
    @source "value.c";
};
repro_value :: () -> i32 @extern(lib);
''')
        (self.root / "inc").mkdir()
        (self.root / "inc/anchor.h").write_text("int repro_value(void);\n")
        offset = self.root / "inc/offset.h"
        offset.write_text("#define OFFSET 0\n")
        source = self.root / "value.c"
        source.write_text('#include <offset.h>\nint repro_value(void) { return 1 + OFFSET; }\n')
        args = (SX, "test", "value.sx")
        self.invoke(*args)
        source.write_text('#include <offset.h>\nint repro_value(void) { return 2 + OFFSET; }\n')
        self.assertIn(b"actual: 2", self.invoke(*args, status=1).stderr)
        offset.write_text("#define OFFSET 1\n")
        self.assertIn(b"actual: 3", self.invoke(*args, status=1).stderr)

    def test_cached_run_checks_the_current_c_signature(self):
        (self.root / "main.sx").write_text(r'''@import "modules/std.sx";
lib :: @import c { @include "scale.h"; @source "scale.c"; };
main :: () { print("{}\n", lib.repro_scale(21)); }
''')
        header = self.root / "scale.h"
        source = self.root / "scale.c"
        header.write_text("int repro_scale(int x);\n")
        source.write_text('#include "scale.h"\nint repro_scale(int x) { return x * 2; }\n')
        args = (SX, "run", "--cache", "main.sx")
        self.assertEqual(self.invoke(*args).stdout, b"42\n")
        header.write_text("int repro_scale(int x, int y);\n")
        source.write_text('#include "scale.h"\nint repro_scale(int x, int y) { return x * y; }\n')
        error = self.invoke(*args, status=1).stderr
        self.assertIn(b"'repro_scale' expects 2 arguments, but 1 was given", error)

    def test_concurrent_builds_link_their_own_programs(self):
        def build(name, value):
            source = name + ".sx"
            (self.root / source).write_text(f"main :: () -> i32 {{ return {value}; }}\n")
            self.invoke(SX, "build", source, "-o", name)

        programs = {"first": 1, "second": 2}
        with ThreadPoolExecutor(max_workers=len(programs)) as workers:
            builds = [workers.submit(build, name, value) for name, value in programs.items()]
            for job in builds:
                job.result()
        for name, value in programs.items():
            self.invoke(self.root / name, status=value)

    def record_tools(self):
        """Give the driver a Clang and a Zig that write their arguments to a list, and return its reader."""
        log = self.root / "tools.log"
        clang = next(path for path in (os.environ.get("CLANG"), "/opt/homebrew/opt/llvm@22/bin/clang",
                                       shutil.which("clang-22"), shutil.which("clang")) if path and Path(path).exists())
        for name, tool in (("clang", clang), ("zig", "/usr/bin/false")):
            script = self.root / name
            script.write_text(f'#!/bin/sh\necho "{name} $*" >> {shlex.quote(str(log))}\nexec {shlex.quote(tool)} "$@"\n')
            script.chmod(0o755)
        self.env.update(CLANG=str(self.root / "clang"), SX_ZIG=str(self.root / "zig"))
        return lambda: log.read_text().splitlines() if log.exists() else []

    def test_run_makes_no_program_file_and_starts_only_sx_and_clang(self):
        tools = self.record_tools()
        scratch = self.root / "scratch"
        scratch.mkdir()
        self.env["TMPDIR"] = str(scratch)
        # The error trace is a C source of the program, with thread-local data.
        (self.root / "wait.sx").write_text('''@import "modules/std.sx";
Stop :: error { Asked; }
main :: () -> !Stop {
    print("ready\\n");
    byte : [1]u8 = ---;
    _ = c.read(.stdin, *byte[0], 1);
    raise .Asked;
}
''')
        with subprocess.Popen((SX, "run", "--no-cache", "wait.sx"), cwd=self.root, env=self.env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as run:
            self.assertEqual(run.stdout.readline(), b"ready\n")
            made = list(scratch.iterdir())
            programs = [path for path in made if os.access(path, os.X_OK)]
            self.assertEqual([path.resolve() for path in programs], [SX])
            _, error = run.communicate(b"x", timeout=60)
        self.assertEqual(run.returncode, 1)
        self.assertIn(b"error: unhandled error reached main: Stop.Asked", error)
        self.assertIn(b"  main at wait.sx:7:5", error)
        self.assertEqual(list(scratch.iterdir()), [])
        self.assertTrue(tools())
        for line in tools():
            self.assertTrue(line.startswith("clang ") and " -c " in line, line)

    def test_run_links_a_program_with_a_static_library(self):
        tools = self.record_tools()
        (self.root / "answer.c").write_text("int answer(void) { return 42; }\n")
        self.invoke(self.root / "clang", "-c", "answer.c", "-o", "answer.o")
        (self.root / "libs").mkdir()
        self.invoke("ar", "rcs", "libs/libanswer.a", "answer.o")
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
lib :: @library "answer";
answer :: () -> i32 @extern(lib);
main :: () { print("{}\\n", answer()); }
''')
        self.assertEqual(self.invoke(SX, "run", "--no-self-contained", "-Llibs", "main.sx").stdout, b"42\n")
        self.assertTrue(any("-lanswer" in line for line in tools()), tools())

    def test_run_gives_a_program_a_function_of_a_shared_library(self):
        tools = self.record_tools()
        (self.root / "answer.c").write_text("int answer(void) { return 42; }\n")
        name = "libanswer.dylib" if sys.platform == "darwin" else "libanswer.so"
        self.invoke(self.root / "clang", "-shared", "-fPIC", "answer.c", "-o", name)
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
lib :: @library "answer";
answer :: () -> i32 @extern(lib);
main :: () { print("{}\\n", answer()); }
''')
        self.assertEqual(self.invoke(SX, "run", "-L.", "main.sx").stdout, b"42\n")
        self.assertFalse(any("-lanswer" in line for line in tools()), tools())

    def test_run_reports_a_symbol_that_no_library_has(self):
        (self.root / "main.sx").write_text('''absent_function :: () -> i32 @extern();
main :: () -> i32 { return absent_function(); }
''')
        self.assertIn(b"absent_function", self.invoke(SX, "run", "main.sx", status=1).stderr)

    def test_a_program_reads_the_path_of_its_own_file(self):
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
main :: () {
    path : [1024]u8 = ---;
    n := try context.io.processExecutablePath(path[..]) catch { print("no path\\n"); return; };
    print("{}\\n", path[0..n]);
}
''')
        self.assertIn(b"sx-boot-run-", self.invoke(SX, "run", "main.sx").stdout)

    def test_sox_compile_only_writes_a_relocatable_object(self):
        (self.root / "app.sx").write_text('start :: () -> i64 @abi(.c) @export("_start") { return 7; }\n')
        self.invoke(SX, "build", "app.sx", "--target", "aarch64-sox", "--compile-only", "--opt", "2")
        header = (self.root / "app.o").read_bytes()
        self.assertEqual(header[:6], b"\x7fELF\x02\x01")
        et_rel, em_aarch64 = 1, 183
        self.assertEqual(struct.unpack_from("<HH", header, 16), (et_rel, em_aarch64))
        self.assertFalse((self.root / "app").exists())

    def test_batch_with_ignored_sigchld_keeps_target_diagnostics_separate(self):
        (self.root / "target.sx").write_text('''@import "modules/build.sx";
main :: () { inline if @host.os == .linux { x: i64 = "bad"; } }
''')
        records = bytearray()
        expected = bytearray()
        for target, status in [("macos", 0), ("x86_64-linux", 1), ("macos", 0)]:
            job = ["ir-dump", "--target", target, "target.sx"]
            result = self.invoke(SX, *job, status=status)
            if status:
                self.assertIn(b"cannot initialize 'x' of type 'i64'", result.stderr)
            records.extend(("\0".join([str(len(job)), *job]) + "\0").encode())
            expected.extend(f"exit {status} {len(result.stdout)} {len(result.stderr)}\n".encode())
            expected.extend(result.stdout)
            expected.extend(result.stderr)
        # Some shells restore SIGCHLD when they exec the command.
        launch = """import os, signal, sys
signal.signal(signal.SIGCHLD, signal.SIG_IGN)
os.execv(sys.argv[1], sys.argv[1:])
"""
        batch = self.invoke(sys.executable, "-c", launch, SX, "--batch", data=records)
        self.assertEqual(batch.stdout, expected)

    def test_rerun_command_selects_only_the_failing_test(self):
        (self.root / "suite.sx").write_text('''@import "modules/std.sx";
@test("it's wrong") { try test.expectEqual(1, 2); }
@test("it's right") { try test.expectEqual(1, 1); }
''')
        first = self.invoke(SX, "test", "suite.sx", status=1)
        command = first.stderr.decode().split("run it again: ", 1)[1].splitlines()[0]
        args = shlex.split(command)
        self.assertEqual(args, ["sx", "test", "suite.sx::it's wrong", "--exact"])
        again = self.invoke(SX, *args[1:], status=1)
        self.assertIn("0 passed · 1 failed", again.stderr.decode())


if __name__ == "__main__":
    unittest.main()
