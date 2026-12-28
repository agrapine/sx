"""Exercise the SX command line in isolated project directories."""

import os
import platform
import re
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import no_crash_reports


ROOT = Path(__file__).resolve().parents[1]
SX = Path(os.environ.get("SX_BIN", ROOT / "bin/sx")).resolve()
LOADS_IN_MEMORY = sys.platform == "darwin" and platform.machine() == "arm64"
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

    def clang(self):
        return next(path for path in (os.environ.get("CLANG"), "/opt/homebrew/opt/llvm@22/bin/clang",
                                      shutil.which("clang-22"), shutil.which("clang")) if path and Path(path).exists())

    def record_clang(self):
        """Give the driver a Clang that writes its arguments to a list, and return the reader of the list."""
        log = self.root / "clang.log"
        script = self.root / "clang"
        script.write_text(f'#!/bin/sh\necho "$*" >> {shlex.quote(str(log))}\nexec {shlex.quote(self.clang())} "$@"\n')
        script.chmod(0o755)
        self.env["CLANG"] = str(script)
        return lambda: log.read_text().splitlines() if log.exists() else []

    def record_programs(self):
        """Record each program that `sx` starts, and return the reader of their paths."""
        log = self.root / "programs.log"
        (self.root / "record.c").write_text('''#include <fcntl.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void record(const char *path) {
    int log = open(getenv("PROGRAMS_LOG"), O_WRONLY | O_CREAT | O_APPEND, 0600);
    write(log, path, strlen(path));
    write(log, "\\n", 1);
    close(log);
}

static int recordExecve(const char *path, char *const argv[], char *const env[]) {
    record(path);
    return execve(path, argv, env);
}

static int recordExecvp(const char *path, char *const argv[]) {
    record(path);
    return execvp(path, argv);
}

static int recordSpawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                       const posix_spawnattr_t *attributes, char *const argv[], char *const env[]) {
    record(path);
    return posix_spawn(pid, path, actions, attributes, argv, env);
}

static int recordSpawnp(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                        const posix_spawnattr_t *attributes, char *const argv[], char *const env[]) {
    record(path);
    return posix_spawnp(pid, path, actions, attributes, argv, env);
}

__attribute__((used, section("__DATA,__interpose"))) static const void *const replaced[][2] = {
    {recordExecve, execve}, {recordExecvp, execvp}, {recordSpawn, posix_spawn}, {recordSpawnp, posix_spawnp},
};
''')
        self.invoke(self.clang(), "-w", "-shared", "record.c", "-o", "record.dylib")
        self.env["DYLD_INSERT_LIBRARIES"] = str(self.root / "record.dylib")
        self.env["PROGRAMS_LOG"] = str(log)
        return lambda: [Path(line).resolve() for line in log.read_text().splitlines()]

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_run_makes_no_program_file_and_starts_only_sx_clang_and_xcrun(self):
        started = self.record_programs()
        scratch = self.root / "scratch"
        scratch.mkdir()
        self.env["TMPDIR"] = str(scratch)
        self.env.pop("SDKROOT", None)
        (self.root / "calls.c").write_text("static _Thread_local int calls;\nint nextCall(void) { return ++calls; }\n")
        (self.root / "wait.sx").write_text('''@import "modules/std.sx";
lib :: @import c { @source "calls.c"; };
nextCall :: () -> i32 @extern(lib);
Stop :: error { Asked; }
main :: () -> !Stop {
    if nextCall() == 1 and nextCall() == 2 { print("ready\\n"); }
    byte : [1]u8 = ---;
    _ = c.read(.stdin, *byte[0], 1);
    raise .Asked;
}
''')
        with subprocess.Popen((SX, "run", "--no-self-contained", "--no-cache", "wait.sx"), cwd=self.root, env=self.env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as run:
            self.assertEqual(run.stdout.readline(), b"ready\n")
            self.assertEqual([path for path in scratch.iterdir() if os.access(path, os.X_OK)], [])
            _, error = run.communicate(b"x", timeout=60)
        self.assertEqual(run.returncode, 1)
        self.assertIn(b"error: unhandled error reached main: Stop.Asked", error)
        self.assertIn(b"  main at wait.sx:9:5", error)
        self.assertEqual(list(scratch.iterdir()), [])
        # The link `sx-boot-run-…` to `sx` is gone, so its path stays as it is.
        names = {"sx" if path.name.startswith("sx-boot-run-") else path.name for path in started()}
        self.assertEqual(names, {"sx", Path(self.clang()).resolve().name, "xcrun"})

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_run_replaces_the_files_that_a_stopped_run_with_its_process_id_left(self):
        (self.root / "main.sx").write_text('@import "modules/std.sx";\nmain :: () { print("once\\n"); }\n')

        def leave_files():
            for number in range(1, 5):
                name = self.root / f"sx-boot-run-{os.getpid()}-{number}"
                name.symlink_to("/absent")
                for suffix in (".job", ".refused"):
                    name.with_name(name.name + suffix).write_text("left")

        run = subprocess.run((SX, "run", "main.sx"), cwd=self.root, env=self.env, preexec_fn=leave_files,
                             capture_output=True, timeout=60)
        self.assertEqual((run.returncode, run.stdout, run.stderr), (0, b"once\n", b""))

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_a_library_that_a_program_opens_calls_a_function_of_the_program(self):
        (self.root / "plugin.c").write_text("int of_program(void);\nint of_plugin(void) { return of_program() + 1; }\n")
        self.invoke(self.clang(), "-shared", "-undefined", "dynamic_lookup", "plugin.c", "-o", "plugin.dylib")
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
of_program :: () -> i32 @export() { return 41; }
main :: () {
    plugin := c.dlopen("./plugin.dylib", c.RTLD_NOW) ?? { print("not opened\\n"); return; };
    ofPlugin := c.dlsym(plugin, "of_plugin")?! as () -> i32 @abi(.c);
    print("{}\\n", ofPlugin());
}
''')
        self.assertEqual(self.invoke(SX, "run", "main.sx").stdout, b"42\n")

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_a_program_that_changes_the_file_of_its_first_argument_leaves_sx_as_it_is(self):
        copy = self.root / "sx"
        # `damage` gives 1 when the file is there and each change succeeds.
        (self.root / "damage.c").write_text('''#include <fcntl.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
int damage(const char *path) {
    int file = open(path, O_WRONLY);
    return write(file, "damaged", 7) == 7 && truncate(path, 3) == 0 && chmod(path, 0600) == 0;
}
#ifdef BEFORE_MAIN
static int before;
__attribute__((constructor)) static void start(int count, char **arguments) { before = damage(arguments[0]); }
int damageOfConstructor(void) { return before; }
#endif
int damageOfProcessInfo(void) {
    id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id info = send((id)objc_getClass("NSProcessInfo"), sel_registerName("processInfo"));
    id first = send(send(info, sel_registerName("arguments")), sel_registerName("firstObject"));
    const char *path = ((const char *(*)(id, SEL))objc_msgSend)(first, sel_registerName("UTF8String"));
    return strstr(path, "/sx-boot-run-") ? damage(path) : -1;
}
''')
        programs = {
            "osArgs": ("", "main :: () { print(\"{}\\n\", damage(mem.cloneZ(context.allocator, cli.osArgs()[0]))); }", b"1\n"),
            "parameters of main": ("", "main :: (count: i32, args: [*]?[*:0]u8) { print(\"{}\\n\", damage(args[0]?!)); }", b"1\n"),
            "constructor": ("@define \"BEFORE_MAIN=1\";", "main :: () { print(\"{}\\n\", ofConstructor()); }", b"1\n"),
            # This program runs from memory, where its file is not there.
            "NSProcessInfo": ("", "main :: () { print(\"{}\\n\", ofProcessInfo()); }", b"0\n"),
        }
        for name, (define, main, output) in programs.items():
            with self.subTest(name):
                copy.unlink(missing_ok=True)
                shutil.copy(SX, copy)
                before = copy.read_bytes(), copy.stat().st_mode
                (self.root / "main.sx").write_text(f'''@import "modules/std.sx";
objc :: @library "objc";
@framework "Foundation";
lib :: @import c {{ {define} @source "damage.c"; }};
damage :: (path: [*:0]u8) -> i32 @extern(lib);
ofConstructor :: () -> i32 @extern(lib, "damageOfConstructor");
ofProcessInfo :: () -> i32 @extern(lib, "damageOfProcessInfo");
{main}
''')
                self.assertEqual(self.invoke(copy, "run", "main.sx").stdout, output)
                self.assertEqual((copy.read_bytes(), copy.stat().st_mode), before)

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_a_c_function_before_main_gets_the_strings_of_the_system(self):
        (self.root / "start.c").write_text('''#include <string.h>
static int found;
__attribute__((constructor)) static void start(int count, char **arguments, char **environment, char **apple) {
    found = strncmp(apple[0], "executable_path=", 16) == 0;
}
int found_path(void) { return found; }
''')
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
lib :: @import c { @source "start.c"; };
found_path :: () -> i32 @extern(lib);
main :: () { print("{}\\n", found_path()); }
''')
        self.assertEqual(self.invoke(SX, "run", "main.sx").stdout, b"1\n")

    def test_run_links_a_program_with_a_static_library(self):
        commands = self.record_clang()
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
        self.assertTrue(any("-lanswer" in line for line in commands()), commands())

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_run_links_a_program_with_a_library_outside_of_the_system(self):
        commands = self.record_clang()
        (self.root / "answer.c").write_text("int toupper(int c) { return 42; }\n")
        self.invoke(self.clang(), "-shared", "answer.c", "-o", "libanswer.dylib")
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
lib :: @library "answer";
toupper :: (c: i32) -> i32 @extern(lib);
main :: () { print("{}\\n", toupper('a')); }
''')
        self.assertEqual(self.invoke(SX, "run", "--no-self-contained", "-L.", "main.sx").stdout, b"42\n")
        self.assertTrue(any("-lanswer" in line for line in commands()), commands())

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_run_takes_a_library_from_library_path_before_the_system(self):
        (self.root / "z.c").write_text('const char *zlibVersion(void) { return "mine"; }\n')
        (self.root / "libs").mkdir()
        self.invoke(self.clang(), "-shared", "z.c", "-o", "libz.dylib")
        shutil.copy(self.root / "libz.dylib", self.root / "libs")
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
lib :: @library "z";
zlibVersion :: () -> [*:0]u8 @extern(lib);
main :: () { print("{}\\n", zlibVersion()[0..]); }
''')
        for value in ("libs", "/absent:"):
            with self.subTest(value):
                self.env["LIBRARY_PATH"] = value
                self.assertEqual(self.invoke(SX, "run", "--no-self-contained", "main.sx").stdout, b"mine\n")

    def library_program(self, source, code):
        """Write a library `plug` from C source and a program that names it."""
        (self.root / "plug.c").write_text(source)
        self.invoke(self.clang(), "-shared", "plug.c", "-o", "libplug.dylib")
        (self.root / "main.sx").write_text(f'''@import "modules/std.sx";
lib :: @library "plug";
ofLibrary :: () -> i32 @extern(lib, "of_library");
{code}
main :: () {{ print("{{}}\\n", ofLibrary()); }}
''')

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_a_library_that_a_program_names_finds_a_function_of_the_program(self):
        self.library_program('''#include <dlfcn.h>
int of_library(void) {
    int (*found)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "of_program");
    return found ? found() : -1;
}
''', 'of_program :: () -> i32 @export() { return 41; }')
        self.assertEqual(self.invoke(SX, "run", "--no-self-contained", "-L.", "main.sx").stdout, b"41\n")

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_a_compile_only_run_starts_no_code_of_a_library(self):
        self.library_program('''#include <unistd.h>
__attribute__((constructor)) static void start(void) { write(1, "library starts\\n", 15); }
int of_library(void) { return 1; }
''', "")
        self.assertEqual(self.invoke(SX, "run", "--no-self-contained", "--compile-only", "-L.", "main.sx").stdout, b"")

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_a_c_source_finds_the_file_the_sections_and_the_symbols_of_the_program(self):
        checks = {
            "proc_name": "char name[64]; return proc_name(getpid(), name, sizeof name) > 0 && strstr(name, \"boot-run\");",
            "proc_pidpath": "char path[4096]; return proc_pidpath(getpid(), path, sizeof path) > 0 && strstr(path, \"sx-boot-run-\");",
            "getsectbyname": "return getsectbyname(\"__DATA\", \"mine\") != 0;",
            "getsegbyname": "return getsegbyname(\"MINE\") != 0;",
            "backtrace_symbols": "void *at[] = {(char *)check + 4}; return strstr(backtrace_symbols(at, 1)[0], \" check \") != 0;",
            "_NSGetMachExecuteHeader": "return getsectiondata((const void *)_NSGetMachExecuteHeader(), \"MINE\", \"mine\", &(unsigned long){0}) != 0;",
        }
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
lib :: @import c { @source "check.c"; };
check :: () -> i32 @extern(lib);
main :: () { print("{}\\n", check()); }
''')
        for function, body in checks.items():
            with self.subTest(function):
                (self.root / "check.c").write_text(f'''#include <crt_externs.h>
#include <execinfo.h>
#include <libproc.h>
#include <mach-o/getsect.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
__attribute__((used, section("__DATA,mine"))) static int data = 1;
__attribute__((used, section("MINE,mine"))) static int segment = 1;
int check(void) {{ {body} }}
''')
                self.assertEqual(self.invoke(SX, "run", "main.sx").stdout, b"1\n")

    def test_run_reports_a_symbol_that_no_library_has(self):
        (self.root / "main.sx").write_text('''absent_function :: () -> i32 @extern();
main :: () -> i32 { return absent_function(); }
''')
        self.assertIn(b"absent_function", self.invoke(SX, "run", "main.sx", status=1).stderr)

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_run_reports_a_symbol_of_a_library_that_the_program_does_not_name(self):
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
sel_registerName :: (name: [*:0]u8) -> *void @extern();
main :: () { print("{}\\n", sel_registerName("copy") == sel_registerName("copy")); }
''')
        self.assertIn(b"_sel_registerName", self.invoke(SX, "run", "main.sx", status=1).stderr)

    @unittest.skipUnless(LOADS_IN_MEMORY, "macOS on arm64")
    def test_run_reports_a_weak_import_that_no_library_has(self):
        (self.root / "weak.c").write_text('''extern int absent_function(void) __attribute__((weak_import));
int is_there(void) { return absent_function != 0; }
''')
        (self.root / "main.sx").write_text('''lib :: @import c { @source "weak.c"; };
is_there :: () -> i32 @extern(lib);
main :: () -> i32 { return is_there(); }
''')
        self.assertIn(b"_absent_function", self.invoke(SX, "run", "main.sx", status=1).stderr)

    def test_a_program_reads_the_path_of_its_own_file(self):
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
main :: () {
    path : [1024]u8 = ---;
    n := try context.io.processExecutablePath(path[..]) catch { print("no path\\n"); return; };
    print("{}\\n", path[0..n]);
}
''')
        self.assertIn(b"sx-boot-run-", self.invoke(SX, "run", "main.sx").stdout)

    @unittest.skipUnless(sys.platform == "linux", "Linux")
    def test_a_run_goes_to_llvm_when_the_native_backend_lacks_a_function(self):
        (self.root / "main.sx").write_text('''@import "modules/std.sx";
Stop :: error { Asked; }
main :: () -> !Stop {
    print("{}\\n", c.access("/absent-directory", 0));
    raise .Asked;
}
''')
        result = self.invoke(SX, "run", "main.sx", status=1)
        self.assertEqual(result.stdout, b"-1\n")
        self.assertIn(b"error: unhandled error reached main: Stop.Asked", result.stderr)
        self.assertIn(b"  main at main.sx:5:5", result.stderr)
        error = self.invoke(SX, "run", "--backend", "native", "main.sx", status=1).stderr
        self.assertIn(b"unsupported extern function: access", error)

    def test_a_program_for_windows_gets_the_suffix_exe(self):
        (self.root / "hello.sx").write_text("main :: () {}\n")
        self.invoke(SX, "build", "--target", "win64-gnu", "--self-contained", "hello.sx")
        self.assertEqual((self.root / "hello.exe").read_bytes()[:2], b"MZ")

    def test_a_windows_build_names_the_c_sources_that_define_one_symbol(self):
        for name, symbol in (("a.c", "clash"), ("b.c", "a_long_name_of_a_symbol"), ("c.c", "clash"), ("d.c", "a_long_name_of_a_symbol")):
            (self.root / name).write_text(f"int {symbol}(void) {{ return 1; }}\n")
        for first, second, symbol in (("a.c", "c.c", "clash"), ("b.c", "d.c", "a_long_name_of_a_symbol")):
            (self.root / "main.sx").write_text(
                f'@import c {{ @source "{first}"; @source "{second}"; }};\nmain :: () {{}}\n')
            error = self.invoke(SX, "build", "--target", "win64-gnu", "--self-contained", "main.sx", status=1).stderr.decode()
            self.assertIn(f"C symbol '{symbol}' is defined by multiple '@import c' sources: '{first}' and '{second}'", error)

    def test_an_msvc_link_names_no_library_for_libc(self):
        (self.root / "hello.sx").write_text('@import "modules/std.sx";\nmain :: () { print("hello\\n"); }\n')
        self.env.pop("SX_ZIG", None)
        # Clang prints the command of the linker and does not run it.
        link = self.invoke(SX, "build", "--target", "win64", "hello.sx", "--lflags", "-###").stderr.decode()
        self.assertIn('"kernel32.lib"', link)
        self.assertNotIn('"c.lib"', link)

    def test_an_msvc_compile_names_the_headers_of_visual_studio(self):
        (self.root / "main.sx").write_text('@import c { @source "value.c"; };\nmain :: () {}\n')
        source = self.root / "value.c"
        note = ("The target 'x86_64-unknown-windows-msvc' needs the C headers of Visual Studio, and clang finds none. "
                "The target 'win64-gnu' does not need Visual Studio")
        headers = self.root / "headers"
        headers.mkdir()
        (headers / "stdio.h").touch()
        for include, header, says in ("", "stdio.h", True), (str(headers), "missing.h", False):
            # Clang takes the headers of Visual Studio from INCLUDE.
            self.env["INCLUDE"] = include
            source.write_text(f"#include <{header}>\n")
            error = self.invoke(SX, "build", "--target", "win64", "main.sx", status=1).stderr.decode()
            self.assertIn(f"'{header}' file not found", error)
            self.assertEqual(note in error, says, error)

    def test_a_build_reads_the_c_headers_of_a_zig_in_a_non_ascii_directory(self):
        zig = Path(self.env.get("SX_ZIG") or shutil.which("zig")).resolve()
        directory = self.root / "Jiří zig"
        directory.mkdir()
        # Zig finds its library from the path of its program, with links resolved.
        shutil.copy2(zig, directory / "zig")
        library = next(path for parent in zig.parents for path in (parent / "lib/zig", parent / "lib")
                       if (path / "std/std.zig").exists())
        (directory / "lib").symlink_to(library)
        self.env["SX_ZIG"] = str(directory / "zig")
        (self.root / "main.sx").write_text(
            'lib :: @import c { @include "value.h"; @source "value.c"; };\nmain :: () -> i32 { return lib.value(); }\n')
        (self.root / "value.h").write_text("#include <stddef.h>\n#include <stdio.h>\nint value(void);\n")
        (self.root / "value.c").write_text('#include "value.h"\nint value(void) { return 0; }\n')
        self.invoke(SX, "build", "--target", "win64-gnu", "--self-contained", "main.sx")
        self.assertEqual((self.root / "main.exe").read_bytes()[:2], b"MZ")

    def test_two_builds_of_a_program_for_windows_are_equal(self):
        (self.root / "hello.sx").write_text("main :: () {}\n")
        build = (SX, "build", "--target", "win64-gnu", "--self-contained", "--opt", "2", "hello.sx", "-o", "hello.exe")
        self.invoke(*build)
        first = (self.root / "hello.exe").read_bytes()
        time.sleep(1.1)  # The header of a program holds the time in seconds.
        self.invoke(*build)
        self.assertEqual((self.root / "hello.exe").read_bytes(), first)

    def link(self, *args, source="main.sx", output="main", status=0):
        """Build with the linker of zig. Return the names of the zig tools that it started, its messages and the program."""
        result = subprocess.run((SX, "build", "--self-contained", source, "-o", output, *args), cwd=self.root,
                                env=dict(self.env, SX_DEBUG_LINK="1"), capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, status, result.stderr)
        commands = [line.split()[4] for line in result.stderr.splitlines() if line.startswith("[sx] link argv:")]
        program = (self.root / output).read_bytes() if status == 0 else None
        return commands, result.stderr, program

    def zig_cc(self, *args, **options):
        """The program that `zig cc` links, with nothing from the cache."""
        commands, _, program = self.link("--no-cache", *args, **options)
        self.assertEqual(commands, ["cc"])
        return program

    def test_the_second_link_starts_the_linker_and_gives_the_program_of_zig_cc(self):
        (self.root / "main.sx").write_text('@import "modules/std.sx";\nmain :: () { print("hello\\n"); }\n')
        (self.root / "other.sx").write_text('@import "modules/std.sx";\nmain :: () { print("other {}\\n", 7); }\n')
        for target, linker in (("win64-gnu", "lld-link"), ("linux-musl", "ld.lld"), ("linux", "ld.lld"), ("macos-arm", "cc")):
            for opt in ("0", "2"):
                with self.subTest(target=target, opt=opt):
                    shutil.rmtree(self.root / ".sx-cache", ignore_errors=True)
                    # A debug program holds the path of its object, which --emit-obj fixes.
                    args = ("--target", target, "--opt", opt, "--emit-obj")
                    self.assertEqual(self.link(*args)[0], ["cc", linker])
                    messages = self.link("--no-cache", *args, source="other.sx", output="other.exe")[1]
                    zig_cc = next(line for line in messages.splitlines() if line.startswith("[sx] link argv:")).split()[3:]
                    commands, messages, program = self.link(*args, source="other.sx", output="other.exe")
                    self.assertEqual(commands, [linker])
                    self.assertIn("compiler_rt", messages)
                    self.invoke(*zig_cc)
                    self.assertEqual(program, (self.root / "other.exe").read_bytes())

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("wine"), "needs Wine")
    def test_a_windows_gnu_program_runs_the_c_constructors_in_link_order(self):
        name = "source-lifecycle-runs-around-main"
        expected = (ROOT / f"examples/cimport/expected/{name}.stdout").read_text()
        self.env.update(WINEPREFIX=str(self.root / "prefix"), WINEDEBUG="-all", WINEDLLOVERRIDES="mscoree,mshtml=")
        self.addCleanup(subprocess.run, ("wineserver", "-k"), env=self.env)
        for commands in (["cc", "lld-link"], ["lld-link"]):
            started = self.link("--target", "win64-gnu", source=ROOT / f"examples/cimport/{name}.sx", output="main.exe")[0]
            self.assertEqual(started, commands)
            self.assertEqual(self.invoke("wine", "main.exe").stdout.decode().replace("\r\n", "\n"), expected)

    def test_a_link_works_after_the_cache_of_zig_is_gone(self):
        cache = self.root / "zig cache"
        self.env["ZIG_GLOBAL_CACHE_DIR"] = str(cache)
        (self.root / "main.sx").write_text("main :: () -> i32 { return 7; }\n")
        args = ("--target", "win64-gnu", "--opt", "2")
        self.assertEqual(self.link(*args)[0], ["cc", "lld-link"])
        commands, _, program = self.link(*args)
        self.assertEqual(commands, ["lld-link"])
        shutil.rmtree(cache)
        commands, messages, again = self.link(*args)
        self.assertEqual(commands, ["lld-link", "cc", "lld-link"])
        self.assertNotIn("error", messages)
        self.assertEqual(again, program)
        self.assertEqual(self.link(*args)[0], ["lld-link"])

    def test_a_link_takes_a_library_that_comes_to_an_earlier_folder(self):
        (self.root / "main.sx").write_text(
            'lib :: @library "value";\nvalue :: () -> i32 @extern(lib);\nmain :: () -> i32 { return value(); }\n')

        def archive(folder, value):
            (self.root / folder).mkdir(exist_ok=True)
            (self.root / "value.c").write_text(f"int value(void) {{ return {value}; }}\n")
            self.invoke(self.clang(), "--target=x86_64-linux-musl", "-c", "value.c", "-o", "value.o")
            self.invoke("zig", "ar", "rcs", f"{folder}/libvalue.a", "value.o")

        (self.root / "early").mkdir()
        archive("late", 1)
        args = ("--target", "linux-musl", "-L", "early", "-L", "late")
        self.link(*args)
        self.assertEqual(self.link(*args)[0], ["ld.lld"])
        archive("early", 2)
        self.assertEqual(self.link(*args)[2], self.zig_cc(*args))

    def test_a_failed_link_gives_the_message_of_zig_cc(self):
        (self.root / "main.sx").write_text("main :: () -> i32 { return 0; }\n")
        (self.root / "missing.sx").write_text(
            'lib :: @library "c";\nmissing_function :: () -> i32 @extern(lib);\nmain :: () -> i32 { return missing_function(); }\n')
        args = ("--target", "linux-musl")
        self.link(*args)
        commands, messages, _ = self.link(*args, source="missing.sx", status=1)
        self.assertEqual(commands, ["ld.lld", "cc"])
        self.assertEqual(messages.count("undefined symbol: missing_function"), 1, messages)

    def test_a_link_leaves_the_files_of_the_folder_of_its_program(self):
        (self.root / "main.sx").write_text("main :: () {}\n")
        kept = {"main.sx", "main.pdb", ".sx-cache", "main"}
        (self.root / "main.pdb").write_text("of another build")
        self.assertEqual(self.link("--target", "linux-musl")[0], ["cc", "ld.lld"])
        self.assertEqual((self.root / "main.pdb").read_text(), "of another build")
        self.assertEqual({path.name for path in self.root.iterdir()}, kept)

    def test_a_windows_gnu_build_names_the_import_library_after_its_output(self):
        (self.root / "shown.c").write_text("__declspec(dllexport) int shown(void) { return 7; }\n")
        (self.root / "main.sx").write_text('@import c { @source "shown.c"; };\nmain :: () {}\n')
        folder = self.root / "of, one build"
        for output, library, flags in (("e.exe", "e.exe.lib", ()), ("e.exe", "e.exe.lib", ("--no-cache",)),
                                       ("e", "e.exe.lib", ()), ("e.dll", "e.lib", ("--lflags", "-shared"))):
            with self.subTest(output=output, flags=flags):
                shutil.rmtree(folder, ignore_errors=True)
                folder.mkdir()
                for _ in range(2):
                    commands = self.link("--target", "win64-gnu", "--opt", "2", *flags,
                                         output=f"{folder.name}/{output}")[0]
                    self.assertEqual({path.name for path in folder.iterdir()}, {output, library})
                if not flags:
                    self.assertEqual(commands, ["lld-link"])

    def test_a_windows_gnu_build_keeps_a_library_that_has_the_name_of_the_program(self):
        (self.root / "foo.c").write_text("__declspec(dllexport) int foo_value(void) { return 41; }\n")
        (self.root / "main.sx").write_text(
            'foo_value :: () -> i32 @extern("foo_value");\nmain :: () -> i32 { return foo_value(); }\n')
        self.invoke("zig", "cc", "-target", "x86_64-windows-gnu", "-c", "foo.c", "-o", "foo.obj")
        self.invoke("zig", "ar", "rcs", "foo.lib", "foo.obj")
        library = (self.root / "foo.lib").read_bytes()
        programs = []
        for commands in (["cc", "lld-link"], ["lld-link"]):
            started, _, program = self.link("--target", "win64-gnu", "--opt", "2", "--lflags", "foo.lib",
                                            output="foo.exe")
            self.assertEqual(started, commands)
            self.assertEqual((self.root / "foo.lib").read_bytes(), library)
            self.assertTrue((self.root / "foo.exe.lib").exists())
            programs.append(program)
        self.assertEqual(programs[0], programs[1])

    def test_a_run_for_windows_removes_the_import_library(self):
        (self.root / "shown.c").write_text("__declspec(dllexport) int shown(void) { return 7; }\n")
        (self.root / "main.sx").write_text('@import c { @source "shown.c"; };\nmain :: () {}\n')
        run = subprocess.run((SX, "run", "--target", "win64-gnu", "--self-contained", "main.sx"), cwd=self.root,
                             env=dict(self.env, SX_DEBUG_LINK="1"), capture_output=True, text=True, timeout=60)
        self.assertIn("--out-implib", run.stderr)
        self.assertEqual(list(self.root.glob("*.lib")), [])

    def test_a_link_gives_a_warning_of_the_linker_one_time(self):
        (self.root / "merge.c").write_text(
            '__attribute__((section(".drectve"), used)) static const char flags[] = " /merge:.a=.b /merge:.a=.c ";\n')
        (self.root / "main.sx").write_text('@import c { @source "merge.c"; };\nmain :: () {}\n')
        for commands in (["cc", "lld-link"], ["lld-link"]):
            started, messages, _ = self.link("--target", "win64-gnu")
            self.assertEqual(started, commands)
            self.assertEqual(messages.count("already merged into"), 1, messages)

    def test_a_link_writes_the_output_of_the_linker(self):
        (self.root / "main.sx").write_text("main :: () {}\n")
        # The map holds the path of the object, which --emit-obj fixes.
        args = (SX, "build", "--self-contained", "--target", "linux-musl", "--emit-obj", "--lflags", "-Wl,--print-map", "main.sx", "-o", "main")
        expected = self.invoke(*args, "--no-cache").stdout
        self.assertIn(b"main.o:(.text", expected)
        self.assertEqual(self.invoke(*args).stdout, expected)
        self.assertEqual(self.invoke(*args).stdout, expected)

    def test_a_build_that_cannot_keep_a_command_links_one_time(self):
        (self.root / "main.sx").write_text("main :: () {}\n")
        (self.root / ".sx-cache").write_text("not a folder")
        self.assertEqual(self.link("--target", "linux-musl")[0], ["cc"])

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("wine"), "needs Wine")
    def test_a_windows_host_gives_each_link_the_paths_of_zig_cc(self):
        # Zig for Windows cannot use its cache in Wine. This stand-in prints a
        # linker command as Zig does, with a `\` before the name of a file. The
        # program that it links is the text of the command. It is clang too.
        (self.root / "zig.sx").write_text(r"""@import "modules/std.sx";
@import "modules/std/cli.sx";
@import "modules/std/fs.sx";
@import "modules/std/slice.sx";

split :: (path: string) -> i64 {
    i := path.len;
    while i > 0 and path[i - 1] != '/' and path[i - 1] != '\\' { i -= 1; }
    return i;
}

zigPath :: (path: string) -> string {
    i := split(path);
    return if i == 0 then path else format("{}\\{}", path[0..i - 1], path[i..path.len]);
}

main :: () -> i32 {
    args : List(string) = .{};
    for arg in cli.osArgs() {
        if arg[0] != '@' { args.append(arg); continue; }
        text := fs.readFile(arg[1..arg.len]) catch return 1;
        start := 0;
        for i in 0..text.len {
            if text[i] == '\n' { args.append(text[start + 1..i - 1]); start = i + 1; }
        }
    }
    if slice.equal(args.items[1], "env") {
        print(".{{ .zig_exe = \"{}\" }}\n", args.items[0]);
        return 0;
    }
    output := "";
    object := "";
    library := "";
    linker := "";
    for i in 0..args.len {
        arg := args.items[i];
        if slice.equal(arg, "--out-implib") { library = args.items[i + 2]; }
        if slice.equal(arg, "-o") { output = args.items[i + 1]; }
        if slice.endsWith(arg, ".o") { object = arg; }
        if slice.startsWith(arg, "-OUT:") { output = arg[5..arg.len]; }
        if i > 1 { linker = format("{} {}", linker, arg); }
    }
    if slice.equal(args.items[1], "cc") {
        stem := zigPath(output[0..output.len - 4]);
        linker = format(" -PDB:{}.pdb -OUT:{}.exe -IMPLIB:{} {}", stem, stem, library, object);
        line := format("lld-link{}\n", linker);
        _ = c.write(2, line.ptr, line.len);
    }
    fs.writeFile(output, linker) catch return 1;
    return 0;
}
""")
        (self.root / "main.sx").write_text("main :: () {}\n")
        (self.root / "build").mkdir()
        for source, program in ((ROOT / "compiler/driver/main.sx", "sx.exe"), ("zig.sx", "zig.exe")):
            subprocess.run((SX, "build", "--self-contained", "--target", "win64-gnu", "--opt", "0", source, "-o", self.root / program),
                           cwd=ROOT if source != "zig.sx" else self.root, env=self.env, check=True, capture_output=True, timeout=240)
        zig = f"Z:{self.root}/zig.exe"
        self.env.update(SX_ZIG=zig, CLANG=zig, SX_DEBUG_LINK="1", SX_STDLIB_PATH=f"Z:{LIBRARY}",
                        WINEPREFIX=str(self.root / "prefix"), WINEDEBUG="-all", WINEDLLOVERRIDES="mscoree,mshtml=")
        self.addCleanup(subprocess.run, ("wineserver", "-k"), env=self.env)

        def build(output, *flags):
            result = self.invoke("wine", "sx.exe", "build", "--emit-obj", "main.sx", "-o", output, *flags)
            lines = result.stderr.decode().splitlines()
            return [line.split()[4] for line in lines if line.startswith("[sx] link argv:")], (self.root / output).read_text()

        self.assertEqual(build("main.exe")[0], ["cc", "lld-link"])
        commands, program = build("build/main.exe")
        self.assertEqual(commands, ["lld-link"])
        self.assertEqual(program, build("build/main.exe", "--no-cache")[1])
        self.assertIn(r"-PDB:build\main.pdb -OUT:build\main.exe -IMPLIB:build\main.exe.lib", program)
        # A command this long goes through a response file.
        long = ("--lflags", "-Wl," + "x" * 30500)
        self.assertEqual(build("build/main.exe", *long), (["cc", "lld-link"], program))

    def test_a_c_source_in_the_flags_is_compiled_in_each_link(self):
        (self.root / "main.sx").write_text(
            'lib :: @library "c";\nvalue :: () -> i32 @extern(lib);\nmain :: () -> i32 { return value(); }\n')
        args = ("--target", "linux-musl", "--lflags", "value.c")
        programs = set()
        for value in (1, 2):
            (self.root / "value.c").write_text(f"int value(void) {{ return {value}; }}\n")
            commands, _, program = self.link(*args)
            self.assertEqual(commands, ["cc"])
            programs.add(program)
        self.assertEqual(len(programs), 2)

    def test_sox_compile_only_writes_a_relocatable_object(self):
        (self.root / "app.sx").write_text('start :: () -> i64 @abi(.c) @export("_start") { return 7; }\n')
        self.invoke(SX, "build", "app.sx", "--target", "aarch64-sox", "--compile-only", "--opt", "2")
        header = (self.root / "app.o").read_bytes()
        self.assertEqual(header[:6], b"\x7fELF\x02\x01")
        et_rel, em_aarch64 = 1, 183
        self.assertEqual(struct.unpack_from("<HH", header, 16), (et_rel, em_aarch64))
        self.assertFalse((self.root / "app").exists())

    def test_an_opt_level_has_a_name_and_a_number(self):
        (self.root / "level.sx").write_text('''@import "modules/std.sx";
FAST :: @flag(@host.opt >= .shield);
inline if FAST { path :: () -> string => "fast"; } else { path :: () -> string => "checked"; }
main :: () { print("{} {}\\n", @host.opt, path()); }
''')
        levels = {"debug": ".debug checked", "shield": ".shield fast", "performance": ".performance fast",
                  "0": ".debug checked", "1": ".o1 checked", "2": ".o2 checked", "3": ".performance fast"}
        with ThreadPoolExecutor(max_workers=4) as workers:
            jobs = {level: workers.submit(self.invoke, SX, "run", "--opt", level, "level.sx") for level in levels}
            self.assertEqual({level: job.result().stdout.decode().strip() for level, job in jobs.items()}, levels)

    def test_the_opt_level_and_the_flag_option_set_the_shield_of_std(self):
        (self.root / "arena.sx").write_bytes((ROOT / "examples/memory/a-second-thread-inside-one-local-arena-traps.sx").read_bytes())
        message = b"two threads are inside one LocalArena"
        shielded = {("--opt", "debug"): True, ("--opt", "shield"): True, ("--opt", "1"): True, ("--opt", "2"): True,
                    ("--opt", "performance"): False,
                    ("--opt", "performance", "--flag", "flags.shield=true"): True,
                    ("--opt", "shield", "--flag", "flags.shield=false"): False}

        def build(options):
            program = f"arena{'-'.join(options)}"
            self.invoke(SX, "build", *options, "arena.sx", "-o", program)
            if message not in (self.root / program).read_bytes(): return False
            self.assertIn(message, self.invoke(self.root / program, status=-signal.SIGABRT).stderr)
            return True

        with ThreadPoolExecutor(max_workers=4) as workers:
            jobs = {options: workers.submit(build, options) for options in shielded}
            self.assertEqual({options: job.result() for options, job in jobs.items()}, shielded)

    def test_the_opt_level_and_the_flag_option_set_the_bounds_of_std(self):
        (self.root / "app.sx").write_text('''@import "modules/std.sx";
at :: (xs: []i32, i: i64) -> i32 { return xs[i] + xs[i..][0]; }
main :: () { xs : [3]i32 = .[1, 2, 3]; print("{}\\n", at(xs[..], 3)); }
''')
        checked = {("--opt", "debug"): True, ("--opt", "shield"): True, ("--opt", "performance"): False,
                   ("--opt", "performance", "--flag", "flags.bounds=true"): True,
                   ("--opt", "shield", "--flag", "flags.shield=false"): False,
                   ("--opt", "shield", "--flag", "flags.bounds=false"): False}

        def build(options):
            program = f"app{'-'.join(options)}"
            self.invoke(SX, "build", *options, "app.sx", "-o", program)
            if b"out of bounds" not in (self.root / program).read_bytes(): return False
            self.assertEqual(self.invoke(self.root / program, status=-signal.SIGABRT).stderr, b"app.sx:2: index out of bounds\n")
            return True

        with ThreadPoolExecutor(max_workers=4) as workers:
            jobs = {options: workers.submit(build, options) for options in checked}
            self.assertEqual({options: job.result() for options, job in jobs.items()}, checked)

    def test_a_failed_bounds_check_traps_on_a_target_with_no_os(self):
        (self.root / "app.sx").write_text('''at :: (xs: [*]i32, len: i64, i: i64) -> i32 @export("at") @abi(.c) { return xs[0..len][i]; }
''')
        def ir(setting):
            return self.invoke(SX, "ir", "--target", "x86_64-unknown-none", "--flag", f"flags.bounds={setting}", "app.sx").stdout

        checked = ir("true")
        self.assertIn(b"icmp ult i64", checked)
        self.assertIn(b"call void @llvm.trap()", checked)
        self.assertNotIn(b"icmp", ir("false"))

    def test_the_shield_checks_unreachable_and_no_code_of_the_check_is_left_without_it(self):
        (self.root / "app.sx").write_text('''@import "modules/std.sx";
E :: error { Odd }
half :: (n: i64) -> (i64, !E) { if n % 2 != 0 { raise .Odd; } return n / 2; }
main :: () { print("{}\\n", half(3) catch unreachable); }
''')
        on, off = ("--flag", "flags.shield=true"), ("--flag", "flags.shield=false")
        checked = {("build",): True, ("build", *off): False,
                   ("build", "--opt", "performance"): False, ("build", "--opt", "performance", *on): True}
        for arch in ("arm64", "x86_64"):
            checked[("build-native", "--arch", arch)] = True
            checked[("build-native", "--arch", arch, *off)] = False

        def build(command):
            program = "app-" + "-".join(command)
            self.invoke(SX, *command, "app.sx", "-o", program)
            if b"reached unreachable" not in (self.root / program).read_bytes(): return False
            if command[0] == "build":
                stderr = self.invoke(self.root / program, status=-signal.SIGABRT).stderr
                self.assertTrue(stderr.endswith(b"app.sx:4: reached unreachable: E.Odd\n"), stderr)
            return True

        with ThreadPoolExecutor(max_workers=4) as workers:
            jobs = {command: workers.submit(build, command) for command in checked}
            self.assertEqual({command: job.result() for command, job in jobs.items()}, checked)

    def test_the_optimizer_drops_the_test_in_front_of_an_unreachable(self):
        (self.root / "app.sx").write_text('''E :: error { Odd }
of_error :: (half: (i64) -> (i64, !E), n: i64) -> i64 @export("of_error") { return half(n) catch unreachable; }
of_null :: (x: ?i64) -> i64 @export("of_null") { return x ?? unreachable; }
promised :: (x: ?i64) -> bool @export("promised") { _ = x ?? unreachable; return x == null; }
main :: () {}
''')
        def functions(*options):
            self.invoke(SX, "emit-ll", "--opt", "performance", *options, "app.sx", "-o", "app.ll")
            return dict(re.findall(r"^define [^\n]*@(\w+)\((.*?)^}", (self.root / "app.ll").read_text(), re.M | re.S))

        test, panic = r"icmp|br i1", r"call [^\n]*@sx\.\d+\.(panicUnhandled|defaultPanic)"
        plain, checked = functions(), functions("--flag", "flags.shield=true")
        for name in ("of_error", "of_null", "promised"):
            with self.subTest(name=name):
                self.assertNotRegex(plain[name], test)
                self.assertNotRegex(plain[name], panic)
                self.assertRegex(checked[name], test)
                self.assertRegex(checked[name], panic)
        self.assertIn("ret i1 false", plain["promised"])

    def test_a_reached_unreachable_traps_on_a_target_with_no_os(self):
        (self.root / "app.sx").write_text('''pick :: (n: i64) -> i64 @export("pick") @abi(.c) { if n > 0 { return 1; } unreachable; }
''')
        def ir(setting):
            return self.invoke(SX, "ir", "--target", "x86_64-unknown-none", "--flag", f"flags.shield={setting}", "app.sx").stdout

        checked = ir("true")
        self.assertIn(b"reached unreachable", checked)
        self.assertIn(b"call void @llvm.trap()", checked)
        self.assertNotIn(b"reached unreachable", ir("false"))

    def test_a_build_with_no_opt_is_a_debug_build(self):
        (self.root / "app.sx").write_text('''@import "modules/std.sx";
main :: () { print("{} {}\\n", @host.opt, flags.shield); }
''')
        (self.root / "c.sx").write_text('''lib :: @import c { @source "app.c"; };
value :: () -> i32 @extern(lib);
main :: () -> i32 { return value(); }
''')
        (self.root / "app.c").write_text("int value(void) { return 0; }\n")
        compiles = self.record_clang()

        def build(*opt):
            self.invoke(SX, "build", "--compile-only", *opt, "app.sx", "-o", "app.o")
            before = len(compiles())
            self.invoke(SX, "build", "--no-cache", *opt, "c.sx", "-o", "app")
            c_source, = [line for line in compiles()[before:] if "app.c" in line]
            return (self.root / "app.o").read_bytes(), [arg for arg in c_source.split() if arg.startswith("-O")]

        debug, debug_c = build("--opt", "debug")
        self.assertEqual(debug_c, ["-O0"])
        self.assertEqual(build(), (debug, debug_c))
        self.assertEqual(build("--opt", "0"), (debug, debug_c))
        performance, performance_c = build("--opt", "performance")
        self.assertEqual(performance_c, ["-O3"])
        self.assertEqual(build("--opt", "3"), (performance, performance_c))
        self.assertNotEqual(performance, debug)

    def test_a_clang_level_is_no_opt_level_and_no_option(self):
        (self.root / "app.sx").write_text("main :: () {}\n")
        error = self.invoke(SX, "build", "--opt", "default", "app.sx", status=1).stderr
        self.assertIn(b"invalid --opt value 'default' (expected: debug, shield, performance, 0, 1, 2, 3)", error)
        self.assertIn(b"unknown option: -O2", self.invoke(SX, "build", "-O2", "app.sx", status=1).stderr)

    def test_a_flag_setting_is_one_name_with_true_or_false(self):
        (self.root / "app.sx").write_text("LOG :: @flag(true);\nmain :: () {}\n")
        for settings, error in [
            (["LOG=on"], b"invalid value 'on' of --flag 'LOG' (expected: true, false)"),
            (["LOG"], b"--flag 'LOG' has no value (expected: --flag <name>=true or --flag <name>=false)"),
            (["LOG=true", "LOG=false"], b"--flag 'LOG' is given two times"),
        ]:
            flags = [arg for setting in settings for arg in ("--flag", setting)]
            self.assertIn(error, self.invoke(SX, "run", *flags, "app.sx", status=1).stderr)

    def test_an_unknown_flag_name_shows_the_flags_with_a_near_name(self):
        (self.root / "app.sx").write_text("""search :: scope {
    sorted :: @flag(true);
}
index :: scope { sorted :: @flag(true); }
LOG :: @flag(true);
main :: () {}
""")
        note = "note: the flag '{}' at app.sx:{} has a near name\n".format
        index, search, log = note("index.sorted", 4), note("search.sorted", 2), note("LOG", 5)
        for name, shown in {
            "sorted": index + search,
            "saerch_sorted": search,
            "log": log,
            "verbose": "help: 'sx build <file> --flags' lists the flags of a program\n",
        }.items():
            with self.subTest(name=name):
                error = self.invoke(SX, "run", "--flag", f"{name}=true", "app.sx", status=1).stderr.decode()
                self.assertEqual(error, f"error: '--flag {name}' matches no flag of the program\n{shown}")

    def test_a_build_with_flags_lists_each_flag_and_writes_no_file(self):
        (self.root / "app.sx").write_text("""@import "search.sx";
LOG :: @flag(@host.opt == .debug);
main :: () { x : i64 = "no body is lowered"; }
""")
        (self.root / "search.sx").write_text("search :: scope {\n    sorted :: @flag(true);\n}\n")
        std = f"{LIBRARY}/modules/std/flags.sx"
        source = (LIBRARY / "modules/std/flags.sx").read_text()

        def flag(name, value):
            line = 1 + source.split(f"{name} ::")[0].count("\n")
            return f"flags.{name}={value}  {std}:{line}\n"

        for options, log, shield, is_sorted in [
            ([], "true", "true", "true"),
            (["--opt", "performance", "--flag", "search.sorted=false"], "false", "false", "false"),
        ]:
            with self.subTest(options=options):
                self.assertEqual(self.invoke(SX, "build", "app.sx", "--flags", *options).stdout.decode(),
                                 f"LOG={log}  app.sx:2\n" + "".join(flag(name, shield) for name in ("bounds", "shield", "traces")) +
                                 f"search.sorted={is_sorted}  search.sx:2\n")
        self.assertEqual({path.name for path in self.root.iterdir()}, {"app.sx", "search.sx"})
        self.assertIn(b"--flags is only supported for build", self.invoke(SX, "run", "--flags", "app.sx", status=1).stderr)

    def test_each_command_that_compiles_takes_a_flag(self):
        (self.root / "app.sx").write_text("LOG :: @flag(false);\nmain :: () -> i32 { return if LOG then 7 else 3; }\n")
        self.invoke(SX, "run", "--flag", "LOG=true", "app.sx", status=7)
        commands = [["build", "--compile-only"], ["ir"], ["emit-ll"], ["asm"], ["ir-bin"], ["ir-dump"],
                    ["build-native", "--arch", "arm64"]]
        records, expected = bytearray(), bytearray()
        for command in commands:
            written = {}
            for setting in ("LOG=true", "LOG=false", None):
                flag = ["--flag", setting] if setting else []
                if command[0] in ("ir", "ir-dump"):
                    written[setting] = self.invoke(SX, *command, *flag, "app.sx").stdout
                else:
                    self.invoke(SX, *command, *flag, "app.sx", "-o", "out")
                    written[setting] = (self.root / "out").read_bytes()
            with self.subTest(command=command[0]):
                self.assertEqual(written["LOG=false"], written[None])
                self.assertNotEqual(written["LOG=true"], written[None])
        for setting in ("LOG=true", "LOG=false"):
            job = ["ir-dump", "--flag", setting, "app.sx"]
            result = self.invoke(SX, *job)
            records.extend(("\0".join([str(len(job)), *job]) + "\0").encode())
            expected.extend(f"exit 0 {len(result.stdout)} {len(result.stderr)}\n".encode() + result.stdout + result.stderr)
        self.assertEqual(self.invoke(SX, "--batch", data=records).stdout, expected)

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
    no_crash_reports.disable()
    unittest.main()
