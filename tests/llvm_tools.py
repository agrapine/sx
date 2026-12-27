"""Check how SX and scripts/build-selfhost.sh find LLVM 22, and their errors without it."""

import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import no_crash_reports

SX = Path(os.environ.get("SX_BIN", ROOT / "bin/sx")).resolve()
ON_LINUX = sys.platform == "linux"
DEBIAN = "/usr/lib/llvm-22/bin"
DIRS = [DEBIAN] * ON_LINUX + ["/opt/homebrew/opt/llvm@22/bin", "/usr/local/opt/llvm@22/bin"]


class LlvmTools(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="sx-llvm-")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        # A copy outside of a `bin` directory does not search beside itself.
        self.sx = self.root / "sx"
        shutil.copy(SX, self.sx)
        (self.root / "main.sx").write_text("main :: () {}\n")
        self.path = self.root / "path"
        self.path.mkdir()
        for name in ("bash", "sh", "awk", "cat", "cmp", "cp", "dirname", "env", "file", "mkdir", "mktemp", "python3",
                     "rm", "sha256sum", "shasum", "uname"):
            if found := shutil.which(name):
                (self.path / name).symlink_to(found)
        self.env = {"PATH": str(self.path), "HOME": str(self.root), "TMPDIR": str(self.root),
                    "SX_STDLIB_PATH": str(ROOT / "library")}
        self.mounts = [f"mount -t tmpfs none {shlex.quote(os.path.realpath(path))}" for path in DIRS if os.path.isdir(path)]

    def tool(self, path, version, name="Debian clang"):
        """Write an LLVM tool that gives `version`, and fails with its own path for any other work."""
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f'#!/bin/sh\n[ "$1" = --version ] && echo "{name} version {version} (1)" && exit\n'
                        'echo "ran $0" >&2\nexit 1\n')
        path.chmod(0o755)
        return path

    def fails(self, *args):
        """The error of a command on a host where no directory of `DIRS` holds a tool."""
        if self.mounts:
            isolated = [shutil.which("unshare") or "unshare", "--user", "--map-root-user", "--mount", "/bin/sh", "-c"]
            hide = f"PATH={shlex.quote(os.environ['PATH'])}; " + " && ".join(self.mounts)
            if not ON_LINUX or subprocess.run([*isolated, hide], capture_output=True).returncode:
                self.skipTest("this host cannot hide its LLVM 22")
            args = [*isolated, f'{hide} && PATH={shlex.quote(self.env["PATH"])} && exec "$@"', "sh", *args]
        result = subprocess.run(args, cwd=self.root, env=self.env, capture_output=True, text=True, timeout=60)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        return result.stderr

    def build(self, *args):
        return self.fails(str(self.path / "bash"), str(ROOT / "scripts/build-selfhost.sh"),
                          "--output", str(self.root / "out/sx"), *args)

    def seed_build(self):
        """The error of a build from a seed with a wrong digest, which the script reads after it finds the tools."""
        return self.build("--seed", str(SX), "--sha256", "0" * 64)

    def script(self):
        error = self.build() if ON_LINUX else self.seed_build()
        self.assertFalse((self.root / "out").exists(), error)
        self.assertIn('Read "Building SX" in readme.md', error)
        return error

    def test_the_section_that_the_script_names_is_in_the_readme(self):
        self.assertIn("\n## Building SX\n", (ROOT / "readme.md").read_text())

    def test_the_script_names_the_tool_that_is_missing(self):
        error = self.script()
        self.assertIn("Missing clang of LLVM 22", error)
        for place in (*DIRS, "clang-22", "CLANG"):
            self.assertIn(place, error)

    @unittest.skipUnless(ON_LINUX, "the source build needs Linux")
    def test_a_build_from_the_source_names_a_missing_or_an_old_opt(self):
        self.tool(self.path / "clang-22", "22.1.8")
        error = self.script()
        self.assertIn("Missing opt of LLVM 22", error)
        self.assertIn("LLVM_OPT", error)
        opt = self.tool(self.path / "opt", "19.1.7")
        self.assertIn(f"opt is too old: {opt} is version 19.1.7", self.script())

    def test_the_script_names_the_version_and_the_path_of_an_old_clang(self):
        clang = self.tool(self.path / "clang", "19.1.7")
        self.assertIn(f"clang is too old: {clang} is version 19.1.7", self.script())
        self.assertIn(f"clang is too old: {clang} is version 19.1.7", self.seed_build())

    def test_a_build_from_a_seed_does_not_need_opt(self):
        self.tool(self.path / "clang-22", "22.1.8")
        self.assertIn("SX seed SHA-256 mismatch", self.seed_build())

    def test_a_build_from_a_seed_takes_the_clang_of_apple(self):
        self.tool(self.path / "clang", "21.0.0", "Apple clang")
        self.assertIn("SX seed SHA-256 mismatch", self.seed_build())

    @unittest.skipUnless(ON_LINUX, "the source build needs Linux")
    def test_a_build_from_the_source_needs_the_clang_of_llvm(self):
        clang = self.tool(self.path / "clang", "21.0.0", "Apple clang")
        self.assertIn(f"clang is too old: {clang} is version 21.0.0", self.script())

    def test_the_script_takes_the_tool_that_the_variable_names(self):
        self.tool(self.path / "clang-22", "22.1.8")
        self.env["CLANG"] = str(self.tool(self.root / "other/clang", "21.1.0"))
        self.assertIn(f"{self.env['CLANG']} is version 21.1.0", self.script())
        self.env["CLANG"] = "/absent/clang"
        self.assertIn("CLANG names /absent/clang", self.script())

    @unittest.skipUnless(ON_LINUX, "the source build needs Linux")
    def test_the_script_names_the_missing_file_command(self):
        for name in ("clang-22", "opt-22"):
            self.tool(self.path / name, "22.1.8")
        (self.path / "file").unlink(missing_ok=True)
        self.assertIn("Missing file", self.script())

    def commands(self):
        build = ("build", "--no-self-contained", "--backend", "llvm", "--no-cache", "main.sx", "-o", "main")
        run = ("run", "--no-self-contained", "--backend", "llvm", "--no-cache", "main.sx")
        return {build: ("clang", "CLANG"), run: ("clang", "CLANG"), ("ir", "--opt", "2", "main.sx"): ("opt", "LLVM_OPT")}

    def test_sx_names_the_tool_the_places_and_the_variable(self):
        for command, (name, variable) in self.commands().items():
            with self.subTest(command[0]):
                self.env[variable] = "/absent/tool"
                error = self.fails(str(self.sx), *command)
                self.assertIn(f"cannot find {name}: SX looked at /absent/tool ({variable}), in {', '.join(DIRS)}, "
                              f"and for {name}-22 and {name} on PATH.", error)
                self.assertIn(f"set {variable} to the path of {name}", error)

    def test_sx_takes_the_tool_of_llvm_22_before_another_on_the_path(self):
        for command, (name, _) in self.commands().items():
            with self.subTest(command[0]):
                self.tool(self.path / name, "19.1.7")
                versioned = self.tool(self.path / f"{name}-22", "22.1.8")
                self.assertIn(f"ran {versioned}", self.fails(str(self.sx), *command))

    @unittest.skipUnless(ON_LINUX, "the directory of the packages for Debian and Ubuntu")
    def test_the_directory_of_the_debian_packages_comes_before_the_path(self):
        for name in ("clang", "opt"):
            self.tool(self.root / "lib/llvm-22/bin" / name, "21.0.0")
            self.tool(self.path / f"{name}-22", "22.1.8")
        self.mounts.append(f"mount -t overlay overlay -o lowerdir={self.root}/lib:/usr/lib /usr/lib")
        self.assertIn(f"{DEBIAN}/clang is version 21.0.0", self.script())
        for command, (name, _) in self.commands().items():
            with self.subTest(command[0]):
                self.assertIn(f"ran {DEBIAN}/{name}", self.fails(str(self.sx), *command))


if __name__ == "__main__":
    no_crash_reports.disable()
    unittest.main()
