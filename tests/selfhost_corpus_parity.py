#!/usr/bin/env python3
"""Check sx-boot against the example snapshots, with an optional reference comparison.

Usage:
  python3 tests/selfhost_corpus_parity.py [--reference SX | --candidate-only] [--candidate SX_BOOT]
      [--examples DIR] [--jobs N] [--timeout SECONDS] [--filter PATTERN]...
      [--report FILE] [--keep-scratch]
  python3 tests/selfhost_corpus_parity.py --self-test [--reference SX]

In comparison mode the reference builds compiler/driver/main.sx unless you give
--candidate. In --candidate-only mode only the supplied compiler runs. Exit 1
with a compiler diagnostic denotes a rejected program. An unhandled error at
main is a runtime result. Diagnostic and normalized IR differences fail the check.
Exit status 0 requires a match on every eligible example in the selection.
"""

import argparse
import base64
import concurrent.futures
import dataclasses
import fnmatch
import inspect
import io
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from dataclasses import dataclass, field
from typing import NamedTuple, Optional

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORPUS_RUNNER = os.path.join(ROOT, "src", "corpus_run.test.zig")
SANDBOX = ".sx-tmp"
# Checkout entries a compiler mirror does not link: each mirror owns its own.
MIRROR_PRIVATE = {".git", ".zig-cache", "zig-out", ".sx-cache", SANDBOX}

# The `.build` directives this tool applies, per struct of src/corpus_run.test.zig.
MANIFEST_SCHEMA = {
    "BuildConfig": {
        "aot", "target", "cpu", "opt", "bundle", "apk", "host_os", "host_arch",
        "compile_only", "absent_symbols", "expect_symbols", "self_contained",
        "soft_open_file_limit", "serial", "ir_expect", "ir_forbid",
    },
    "BundleCheck": {"app", "expect", "executable_holds", "holds"},
    "FileHolds": {"file", "bytes"},
    "ApkCheck": {"bundle_id", "expect"},
}

IR_SNAPSHOT_EXCLUSION = "exact reference snapshot: the .ir file holds the LLVM text of the Zig reference, and zig build test checks it"
IR_EXPECT_EXCLUSION = "exact reference text: ir_expect holds names of the LLVM text of the Zig reference, and the tool applies it to the reference only"
LLVM_AS_EXCLUSION = "LLVM module verification: no llvm-as of LLVM 22 on this host"
NATIVE_RESTRICTION = "the native backend of sx-boot rejects the source, and the LLVM backend of sx-boot agrees with the expected files"


def normalize_arch(arch):
    a = arch.lower()
    if a in ("arm64", "aarch64"):
        return "aarch64"
    if a in ("amd64", "x86_64"):
        return "x86_64"
    return a


HOST_OS = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}.get(platform.system(), platform.system().lower())
HOST_ARCH = normalize_arch(platform.machine())


def read_text(path):
    try:
        with open(path, "rb") as f:
            return f.read().decode("utf-8", "surrogateescape")
    except FileNotFoundError:
        return None


# ---------------------------------------------------------------------------
# The fixture audit also checks the target rules of the frozen runner.

class TableError(Exception):
    pass


def zig_if_chain(source, name, test, fallback):
    """The rules of the Zig function `name`, in order: ([key, ...], value) pairs.

    Each rule is a line `if (<test> or <test> ...) return "<value>";`, where `test`
    is the text of one test with `{}` in place of its string literal. The only
    other lines are `const` aliases and a last `return <fallback>;`.
    """
    m = re.search(r"^fn " + re.escape(name) + r"\([^\n]*\{\n(.*?)^\}", source, re.S | re.M)
    if m is None:
        raise TableError(f"src/corpus_run.test.zig has no function {name}")
    rules = []
    ended = False
    for raw in m.group(1).splitlines():
        line = raw.split("//", 1)[0].strip()
        if not line or re.fullmatch(r"const \w+ = [\w.]+(\(\w+\))?;", line):
            continue
        rule = re.fullmatch(r'if \((.*)\) return "([^"\\]*)";', line)
        if not ended and line == f"return {fallback};":
            ended = True
            continue
        keys = re.findall(r'"([^"\\]*)"', rule.group(1)) if rule else []
        if ended or not keys or rule.group(1) != " or ".join(test.format(f'"{k}"') for k in keys):
            raise TableError(f"{name} of src/corpus_run.test.zig has a line that this tool cannot read: {line!r}")
        rules.append((keys, rule.group(2)))
    if not ended:
        raise TableError(f"{name} of src/corpus_run.test.zig does not end with 'return {fallback};'")
    return rules


def target_tables(source):
    """The target shorthands, the OS rules of a triple, and the host OS of each category."""
    shorthands = {}
    for keys, triple in zig_if_chain(source, "expandTargetShorthand", "eql(u8, raw, {})", "raw"):
        for k in keys:
            shorthands.setdefault(k, triple)
    os_rules = zig_if_chain(source, "tripleOsName", "has(u8, triple, {}) != null", "null")
    category_os = {}
    for keys, os_name in zig_if_chain(source, "categoryHostOs", "std.mem.eql(u8, base, {})", "null"):
        for k in keys:
            category_os.setdefault(k, os_name)
    return shorthands, os_rules, category_os


with open(os.path.join(ROOT, "tests", "corpus_targets.json")) as f:
    targets = json.load(f)
SHORTHANDS = targets["shorthands"]
TRIPLE_OS_RULES = [tuple(rule) for rule in targets["triple_os"]]
CATEGORY_HOST_OS = targets["category_os"]


# ---------------------------------------------------------------------------
# Expected-file semantics of src/corpus_run.test.zig.

def normalize_std(text):
    """`normalizeStd`: an address after a non-alphanumeric character becomes 0xADDR."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        boundary = i == 0 or not text[i - 1].isalnum()
        if boundary and text.startswith("0x", i):
            j = i + 2
            while j < n and text[j] in "0123456789abcdef":
                j += 1
            digits = j - (i + 2)
            after_at = i > 0 and text[i - 1] == "@"
            if (after_at and digits > 0) or digits >= 8:
                out.append("0xADDR")
                i = j
                continue
        out.append(text[i])
        i += 1
    return "".join(out)


def trim_nl(text):
    return text.rstrip("\n")


def expand_target(raw):
    return SHORTHANDS.get(raw, raw)


def triple_os(triple):
    for keys, os_name in TRIPLE_OS_RULES:
        if any(k in triple for k in keys):
            return os_name
    return None


def category_host_os(category):
    return CATEGORY_HOST_OS.get(category)


def host_matches_target(value, host):
    triple = expand_target(value)
    if "-" not in triple:
        return False
    return normalize_arch(triple.split("-", 1)[0]) == host.arch and triple_os(triple) == host.os


def rosetta_runs_target(value, host):
    if host.os != "macos" or host.arch != "aarch64":
        return False
    triple = expand_target(value)
    if "-" not in triple or normalize_arch(triple.split("-", 1)[0]) != "x86_64" or triple_os(triple) != "macos":
        return False
    return os.path.exists("/Library/Apple/usr/libexec/oah/libRosettaRuntime")


def host_os_matches(name, host):
    return ("macos" if name == "darwin" else name) == host.os


def is_simulator_target(value):
    triple = expand_target(value)
    return "ios" in triple and "simulator" in triple


def tool_available(argv):
    try:
        return subprocess.run(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


class HostTools:
    """The host of the plan, and what it offers to the gated examples, probed once on first use."""

    def __init__(self, os_name=None, arch=None):
        self.os = os_name or HOST_OS
        self.arch = arch or HOST_ARCH
        self._lock = threading.Lock()
        self._cache = {}

    def _probe(self, key, fn):
        with self._lock:
            if key not in self._cache:
                self._cache[key] = fn()
            return self._cache[key]

    def android(self):
        def probe():
            sdk = any(os.environ.get(k) and os.path.exists(os.environ[k]) for k in ("ANDROID_HOME", "ANDROID_SDK_ROOT"))
            if not sdk:
                sdk = os.path.exists(os.path.expanduser("~/Library/Android/sdk"))
            return sdk and tool_available(["javac", "-version"])
        return self._probe("android", probe)

    def ios_simulator(self):
        return self._probe("ios-sim", lambda: tool_available(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"]))

    def nm(self):
        return self._probe("nm", lambda: shutil.which("nm") is not None)

    def llvm_as(self):
        def probe():
            for prefix in ("/opt/homebrew/opt/llvm@22", "/usr/local/opt/llvm@22", "/usr/lib/llvm-22"):
                path = os.path.join(prefix, "bin", "llvm-as")
                if os.access(path, os.X_OK):
                    return path
            return shutil.which("llvm-as-22")
        return self._probe("llvm-as", probe)


def sandbox_path(rel):
    """`SandboxPath.parse`: a relative path strictly inside .sx-tmp, with no `.` or `..` part."""
    if not rel.startswith(SANDBOX + "/"):
        return None
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts[1:]):
        return None
    return rel


def manifest_error(cfg):
    """The first directive the tool does not know, as a message, or None."""
    if not isinstance(cfg, dict):
        return "the manifest is not a JSON object"
    for key in cfg:
        if key not in MANIFEST_SCHEMA["BuildConfig"]:
            return f"unknown directive '{key}'"
    for key, struct in (("bundle", "BundleCheck"), ("apk", "ApkCheck")):
        sub = cfg.get(key)
        if sub is None:
            continue
        if not isinstance(sub, dict):
            return f"'{key}' is not an object"
        for k in sub:
            if k not in MANIFEST_SCHEMA[struct]:
                return f"unknown field '{key}.{k}'"
    for held in (cfg.get("bundle") or {}).get("holds", []):
        for k in held:
            if k not in MANIFEST_SCHEMA["FileHolds"]:
                return f"unknown field 'bundle.holds.{k}'"
    return None


def zig_struct_fields(source, struct):
    """The field names of `const <struct> = struct { ... };` in Zig source."""
    m = re.search(r"^const " + re.escape(struct) + r" = struct \{\n(.*?)^\};", source, re.S | re.M)
    if m is None:
        return None
    return set(re.findall(r"^    ([a-z_]+): ", m.group(1), re.M))


# ---------------------------------------------------------------------------
# Corpus discovery.

@dataclass
class Example:
    category: str
    name: str
    rel: str
    exp_dir: str
    cfg: dict = field(default_factory=dict)
    cfg_error: Optional[str] = None
    exit_raw: Optional[str] = None
    out_raw: Optional[str] = None
    err_raw: Optional[str] = None
    has_ir: bool = False


def pattern_matches(pattern, rel):
    if any(c in pattern for c in "*?["):
        return fnmatch.fnmatchcase(rel, pattern)
    return pattern in rel


def discover(examples_dir, filters):
    """Every `<cat>/<name>.sx` directly in a category directory, in sorted order."""
    items = []
    for category in sorted(os.listdir(examples_dir)):
        cat_dir = os.path.join(examples_dir, category)
        if category == "expected" or not os.path.isdir(cat_dir):
            continue
        exp_dir = os.path.join(cat_dir, "expected")
        for entry in sorted(os.listdir(cat_dir)):
            src = os.path.join(cat_dir, entry)
            if not entry.endswith(".sx") or os.path.isdir(src):
                continue
            rel = os.path.relpath(src, ROOT)
            if filters and not any(pattern_matches(p, rel) for p in filters):
                continue
            name = entry[: -len(".sx")]
            ex = Example(category, name, rel, exp_dir)
            raw = read_text(os.path.join(exp_dir, name + ".build"))
            if raw is not None:
                try:
                    ex.cfg = json.loads(raw)
                    ex.cfg_error = manifest_error(ex.cfg)
                except json.JSONDecodeError as e:
                    ex.cfg_error = f"invalid JSON ({e})"
            ex.exit_raw = read_text(os.path.join(exp_dir, name + ".exit"))
            ex.out_raw = read_text(os.path.join(exp_dir, name + ".stdout"))
            ex.err_raw = read_text(os.path.join(exp_dir, name + ".stderr"))
            ex.has_ir = os.path.exists(os.path.join(exp_dir, name + ".ir"))
            items.append(ex)
    return items


# ---------------------------------------------------------------------------
# The plan of one example: what is built and run, or why it is excluded.

@dataclass
class Plan:
    mode: Optional[str] = None  # "run", "aot", "ir" or "apk"
    excluded: Optional[str] = None
    corpus_error: Optional[str] = None
    no_exec: bool = False
    simulator_bundle: bool = False
    cross_self_contained: bool = False
    candidate_only: bool = False
    excluded_checks: list = field(default_factory=list)  # (reason, detail or None)


def make_plan(ex, host, candidate_only=False):
    plan = Plan(candidate_only=candidate_only)
    cfg = ex.cfg
    if ex.cfg_error:
        plan.corpus_error = f"invalid .build manifest: {ex.cfg_error}"
        return plan
    bundle = cfg.get("bundle")
    if bundle is not None and sandbox_path(bundle.get("app", "")) is None:
        plan.corpus_error = f"the bundle '{bundle.get('app')}' is outside {SANDBOX}/"
        return plan
    checks_ir = cfg.get("ir_expect") is not None or cfg.get("ir_forbid") is not None
    if checks_ir and ex.has_ir:
        plan.corpus_error = "an example with ir_expect or ir_forbid keeps an .ir snapshot"
        return plan
    if ex.exit_raw is None:
        plan.corpus_error = "no .exit snapshot"
        return plan
    if bundle is not None and host.os != "macos":
        plan.excluded = "bundle smoke test: macOS host only"
        return plan
    if cfg.get("apk") is not None and not host.android():
        plan.excluded = "no Android SDK or JDK"
        return plan
    want_os = cfg.get("host_os") or category_host_os(ex.category)
    if want_os and not host_os_matches(want_os, host):
        plan.excluded = f"{want_os}-host only"
        return plan
    if cfg.get("host_arch") and normalize_arch(cfg["host_arch"]) != host.arch:
        plan.excluded = f"{cfg['host_arch']}-host only"
        return plan
    aot = bool(cfg.get("aot"))
    if cfg.get("self_contained") and not aot:
        plan.corpus_error = "self_contained requires aot"
        return plan
    if cfg.get("soft_open_file_limit") is not None and not aot:
        plan.corpus_error = "soft_open_file_limit requires aot"
        return plan
    target = cfg.get("target")
    plan.simulator_bundle = bundle is not None and target is not None and is_simulator_target(target)
    if plan.simulator_bundle and not host.ios_simulator():
        plan.excluded = "no iPhoneSimulator SDK"
        return plan
    if target is not None:
        runs_here = host_matches_target(target, host) or (aot and rosetta_runs_target(target, host))
    else:
        runs_here = not cfg.get("compile_only")
    plan.cross_self_contained = bool(cfg.get("self_contained")) and aot and not runs_here
    ir_only = not plan.simulator_bundle and not plan.cross_self_contained and not runs_here
    plan.no_exec = ir_only or plan.cross_self_contained
    if cfg.get("apk") is not None:
        plan.mode = "apk"
    elif ir_only:
        if not ex.has_ir and not cfg.get("compile_only") and not checks_ir:
            plan.corpus_error = f"cross-target example (target={target}) needs an .ir snapshot, ir_expect or ir_forbid, or compile_only"
            return plan
        if ex.has_ir and cfg.get("compile_only"):
            plan.corpus_error = "a compile_only example keeps an .ir snapshot"
            return plan
        plan.mode = "ir"
    elif aot:
        plan.mode = "aot"
    else:
        plan.mode = "run"
    if ex.has_ir and not candidate_only:
        plan.excluded_checks.append((IR_SNAPSHOT_EXCLUSION, None))
    if checks_ir_module(ex, plan) and not host.llvm_as():
        plan.excluded_checks.append((LLVM_AS_EXCLUSION, None))
    if (cfg.get("absent_symbols") or cfg.get("expect_symbols")) and not host.nm():
        plan.excluded_checks.append(("symbol check: no nm on this host", None))
    return plan


def checks_ir_module(ex, plan):
    """Whether each compiler's LLVM module of the example gets the structural checks."""
    cfg = ex.cfg
    return (plan.mode == "ir" or (plan.candidate_only and ex.has_ir)
            or (plan.mode in ("run", "aot") and (cfg.get("ir_expect") is not None or cfg.get("ir_forbid") is not None)))


def normalize_ir(text):
    """`normalizeIr` of src/corpus_run.test.zig."""
    out = []
    for line in text.split("\n"):
        if line.startswith(("; ModuleID =", "source_filename =", "target datalayout =", "target triple =", "!")) \
                or re.match(r"attributes #[0-9]+ = \{", line):
            continue
        line = re.sub(r"(, | )!dbg ![0-9]+", "", line)
        line = re.sub(r"\$span\$[0-9]+_[0-9]+\$decl\$[0-9]+", "$span$N_N$decl$N", line)
        out.append(re.sub(r"%([a-z]+)[0-9]+", r"%\1N", line))
    return "\n".join(out)


def target_flags(cfg):
    flags = []
    for key in ("target", "cpu", "opt"):
        if cfg.get(key) is not None:
            flags += [f"--{key}", str(cfg[key])]
    return flags


# ---------------------------------------------------------------------------
# Running one compiler on one example.

@dataclass
class Proc:
    exit: int
    stdout: str
    stderr: str
    signal: Optional[str] = None
    timeout: bool = False


def run_proc(argv, cwd, env, timeout):
    p = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    try:
        out, err = p.communicate(timeout=timeout)
        timed_out = False
    except subprocess.TimeoutExpired:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        out, err = p.communicate()
        timed_out = True
    rc = p.returncode
    sig = None
    if rc < 0:
        sig = signal.Signals(-rc).name if -rc in signal.Signals._value2member_map_ else f"signal {-rc}"
        rc = 128 + (-rc)
    return Proc(rc, out.decode("utf-8", "surrogateescape"), err.decode("utf-8", "surrogateescape"), sig, timed_out)


@dataclass
class Observation:
    """What one compiler did with one example."""
    compile: Optional[Proc] = None
    accepted: bool = False
    run: Optional[Proc] = None
    probe: Optional[Proc] = None  # the build after a run that exits nonzero
    rejection: Optional[Proc] = None  # the process whose diagnostic rejects the source
    ir_expect_lacks: list = field(default_factory=list)
    exit: int = 0
    stdout: str = ""
    stderr: str = ""
    artifacts: list = field(default_factory=list)  # (label, detail)
    backend: Optional[str] = None


class Side:
    """One compiler with its private mirror of the checkout."""

    def __init__(self, label, compiler, mirror, timeout):
        self.label = label
        self.compiler = compiler
        self.mirror = mirror
        self.timeout = timeout
        self.env = dict(os.environ)
        self.env["TMPDIR"] = os.path.join(mirror, ".tmp")
        self.env["SX_STDLIB_PATH"] = os.path.join(mirror, "library")

    def sx(self, args):
        return run_proc([self.compiler] + args, self.mirror, self.env, self.timeout)

    def exec(self, argv):
        return run_proc(argv, self.mirror, self.env, self.timeout)


def make_mirror(path, compiler_src):
    """A directory that links each checkout entry but owns its scratch, cache and sandbox."""
    os.makedirs(path)
    for entry in os.listdir(ROOT):
        if entry in MIRROR_PRIVATE:
            continue
        os.symlink(os.path.join(ROOT, entry), os.path.join(path, entry))
    for d in (".bin", ".tmp", SANDBOX):
        os.makedirs(os.path.join(path, d))
    dst = os.path.join(path, ".bin", "sx")
    if compiler_src is not None:
        shutil.copy2(compiler_src, dst)
    return dst


def remove_tree(path):
    shutil.rmtree(path, ignore_errors=True)
    if os.path.lexists(path):
        os.remove(path)


def bundle_failures(side, ex, exe_rel):
    bc = ex.cfg["bundle"]
    app = os.path.join(side.mirror, bc["app"])
    found = []
    try:
        for entry in bc.get("expect", []):
            if not os.path.lexists(os.path.join(app, entry)):
                found.append(("missing-artifact", f"bundle lacks '{entry}' under {bc['app']}"))
        if bc.get("executable_holds"):
            data = read_text(os.path.join(app, exe_rel))
            if data is None:
                found.append(("missing-artifact", f"bundle executable '{exe_rel}' is unreadable"))
            else:
                for held in bc["executable_holds"]:
                    if held not in data:
                        found.append(("missing-artifact", f"bundle executable '{exe_rel}' does not hold '{held}'"))
        for held in bc.get("holds", []):
            data = read_text(os.path.join(app, held["file"]))
            if data is None:
                found.append(("missing-artifact", f"bundle file '{held['file']}' is unreadable"))
                continue
            for b in held["bytes"]:
                if b not in data:
                    found.append(("missing-artifact", f"bundle file '{held['file']}' does not hold '{b}'"))
    finally:
        remove_tree(app)
    return found


def nm_has_symbol(nm_out, sym):
    for line in nm_out.splitlines():
        toks = line.split()
        if not toks:
            continue
        name = toks[-1]
        if (name[1:] if name.startswith("_") else name) == sym:
            return True
    return False


def symbol_failures(side, ex, host, bin_path):
    cfg = ex.cfg
    if not (cfg.get("absent_symbols") or cfg.get("expect_symbols")) or not host.nm():
        return []
    r = side.exec(["nm", bin_path])
    if r.exit != 0:
        return [("missing-artifact", f"nm failed on the binary: {first_line(r.stderr)}")]
    found = []
    for sym in cfg.get("absent_symbols") or []:
        if nm_has_symbol(r.stdout, sym):
            found.append(("forbidden-symbol", f"'{sym}' is in the binary's symbols but must be absent"))
    for sym in cfg.get("expect_symbols") or []:
        if not nm_has_symbol(r.stdout, sym):
            found.append(("missing-artifact", f"'{sym}' is missing from the binary's symbols"))
    return found


def ended_by_signal(proc):
    return proc.signal is not None or signal_name(proc.exit) is not None


def clean_rejection(proc):
    """Whether `proc` is a compiler that ended by itself with a nonzero exit: a diagnostic, not a crash."""
    return proc is not None and proc.exit != 0 and compiler_crash(proc) is None


def after_front_output(stderr, front_stderr):
    """A successful ir-bin can print compile-time output and warnings before a backend diagnostic."""
    if front_stderr and stderr.startswith(front_stderr):
        return stderr[len(front_stderr):]
    return stderr


def native_restriction(stderr):
    """Only an explicit backend limitation permits an LLVM retry."""
    return re.fullmatch(
        r"sx-boot: (?:unsupported (?:builtin|llvm intrinsic|extern function|extern global|global asm): .+"
        # The diagnostic includes the assembly template. A new diagnostic must not extend it.
        r"|unsupported inline_asm: .+(?:\n[ \t]+[^\s:]+(?:[ \t].*)?)*"
        r"|unsupported opcode: (?:va_start|jni_msg_send)"
        r"|native backend does not support .+(?:; use|[.] Use build) --backend llvm)",
        stderr.strip(),
    ) is not None


def module_platform(triple):
    # The corpus runner groups Android with Linux for host selection. LLVM
    # modules must also agree on the platform ABI, including simulator builds.
    if "android" in triple:
        return "android"
    if "uefi" in triple:
        return "uefi"
    if "none" in triple or "sox" in triple or triple == "wasm32-unknown-unknown":
        return "none"
    if is_simulator_target(triple):
        return "ios-simulator"
    if "wasi" in triple:
        return "wasi"
    return triple_os(triple)


def same_target(triple, want):
    arch = normalize_arch(triple.split("-", 1)[0])
    platform = module_platform(triple)
    if want is None:
        return arch == HOST_ARCH and platform == HOST_OS
    # These shorthands are accepted by the driver but the corpus host
    # selector leaves them unexpanded.
    want = {"android": "aarch64-linux-android", "android-arm64": "aarch64-linux-android",
            "android-x86_64": "x86_64-linux-android", "ios-sim-x86": "x86_64-apple-ios-simulator",
            "linux-musl": "x86_64-linux-musl", "linux-musl-arm": "aarch64-linux-musl"}.get(want, want)
    if platform is None or platform != module_platform(want) or arch != normalize_arch(want.split("-", 1)[0]):
        return False
    return all(abi not in want or abi in triple for abi in ("-musl", "-gnu", "-msvc"))


def ir_module_failures(side, ex, host, proc, exact):
    """The structural defects of the LLVM module that `proc` printed, and the ir_expect strings that it lacks.

    With `exact`, a lacking ir_expect string is a defect too.
    """
    text = proc.stdout
    if not text.strip():
        return [("missing-artifact", "sx ir exited 0 and printed no LLVM module")], []
    found = []
    triple = re.search(r'^target triple = "([^"]*)"', text, re.M)
    want = expand_target(ex.cfg["target"]) if ex.cfg.get("target") is not None else None
    if triple is None:
        found.append(("invalid-module", "the LLVM module has no target triple"))
    elif not same_target(triple.group(1), want):
        found.append(("invalid-module", f"the LLVM module is for {triple.group(1)}, not for {want or 'this machine'}"))
    if re.search(r"^define ", text, re.M) is None:
        found.append(("invalid-module", "the LLVM module defines no function"))
    llvm_as = host.llvm_as()
    if llvm_as:
        path = os.path.join(side.mirror, SANDBOX, f"ir_{ex.category}__{ex.name}.ll")
        try:
            with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
                f.write(text)
            r = side.exec([llvm_as, path, "-o", os.devnull])
        finally:
            remove_tree(path)
        if r.exit != 0 or r.timeout:
            found.append(("invalid-module", f"llvm-as rejects the LLVM module: {first_line(r.stderr)}"))
    ir = normalize_ir(text + proc.stderr)
    for bad in ex.cfg.get("ir_forbid") or []:
        if bad in ir:
            found.append(("ir-forbid", f"the LLVM module holds '{bad}', which ir_forbid excludes"))
    lacks = [w for w in ex.cfg.get("ir_expect") or [] if w not in ir]
    if exact:
        found += [("ir-expect", f"the LLVM module lacks '{w}'") for w in lacks]
    return found, lacks


def observe(side, ex, plan, host, extra_flags=(), exact=False):
    """What `side` does with the example. `exact` applies the exact reference text of the manifest."""
    obs = observe_program(side, ex, plan, host, extra_flags)
    if not obs.accepted or not checks_ir_module(ex, plan):
        return obs
    proc = obs.compile if plan.mode == "ir" else side.sx(["ir", ex.rel, "--opt", "0"] + target_flags(ex.cfg))
    if proc.exit != 0 or compiler_crash(proc):
        obs.artifacts.append(("missing-artifact", f"sx ir exited {proc.exit}: {first_line(proc.stderr)}"))
        return obs
    found, obs.ir_expect_lacks = ir_module_failures(side, ex, host, proc, exact or plan.candidate_only)
    obs.artifacts += found
    if plan.candidate_only and ex.has_ir:
        expected = read_text(os.path.join(ex.exp_dir, ex.name + ".ir"))
        actual = proc.stdout if plan.mode == "ir" else proc.stdout + proc.stderr
        want, got = trim_nl(normalize_ir(expected)), trim_nl(normalize_ir(actual))
        if want != got:
            obs.artifacts.append(("ir-mismatch", first_diff([("IR", want, got)])))
    return obs


def observe_program(side, ex, plan, host, extra_flags):
    cfg = ex.cfg
    flags = target_flags(cfg) + list(extra_flags)
    obs = Observation()
    key = f"{ex.category}__{ex.name}"
    if plan.mode == "apk":
        apk = os.path.join(side.mirror, SANDBOX, f"apk_{key}.apk")
        so = os.path.join(side.mirror, SANDBOX, f"libsxapk_{key}.so")
        try:
            obs.compile = side.sx(["build", "--target", "android", "--apk", apk, "--bundle-id",
                                   cfg["apk"]["bundle_id"], "-o", so, ex.rel])
            obs.accepted = obs.compile.exit == 0 and not obs.compile.timeout
            obs.exit, obs.stderr = obs.compile.exit, trim_nl(normalize_std(obs.compile.stderr))
            if obs.accepted:
                listing = side.exec(["unzip", "-l", apk])
                if listing.exit != 0:
                    obs.artifacts.append(("missing-artifact", "the build wrote no readable .apk"))
                else:
                    for entry in cfg["apk"]["expect"]:
                        if entry not in listing.stdout:
                            obs.artifacts.append(("missing-artifact", f"the .apk lacks '{entry}'"))
        finally:
            for p in (apk, so):
                for suffix in ("", ".stage", ".assets", ".unaligned", ".aligned"):
                    remove_tree(p + suffix)
        return obs
    if plan.mode == "ir":
        obs.compile = side.sx(["ir", ex.rel, "--opt", "0"] + flags)
        obs.accepted = obs.compile.exit == 0 and not obs.compile.timeout
        obs.exit, obs.stdout, obs.stderr = obs.compile.exit, "", trim_nl(normalize_std(obs.compile.stderr))
        if not obs.accepted:
            obs.rejection = obs.compile
        return obs
    if plan.mode == "aot":
        bin_path = os.path.join(side.mirror, SANDBOX, f"aot_{key}")
        argv = ["build", ex.rel, "-o", bin_path] + flags
        if cfg.get("self_contained"):
            argv.append("--self-contained")
        if cfg.get("soft_open_file_limit") is not None:
            script = f"ulimit -S -n {int(cfg['soft_open_file_limit'])} && exec \"$@\""
            obs.compile = side.exec(["/bin/sh", "-c", script, "sh", side.compiler] + argv)
        else:
            obs.compile = side.sx(argv)
        try:
            obs.accepted = obs.compile.exit == 0 and not obs.compile.timeout
            if not obs.accepted:
                obs.rejection = obs.compile
                obs.exit, obs.stdout, obs.stderr = obs.compile.exit, "", trim_nl(normalize_std(obs.compile.stderr))
                return obs
            if not os.path.exists(bin_path):
                obs.artifacts.append(("missing-artifact", "the build exited 0 and wrote no output file"))
                return obs
            if cfg.get("bundle") is not None:
                exe_rel = os.path.basename(bin_path) if plan.simulator_bundle else os.path.join("Contents/MacOS", os.path.basename(bin_path))
                obs.artifacts += bundle_failures(side, ex, exe_rel)
            obs.artifacts += symbol_failures(side, ex, host, bin_path)
            if plan.simulator_bundle or plan.cross_self_contained:
                obs.exit, obs.stdout, obs.stderr = 0, "", ""
                return obs
            try:
                obs.run = side.exec([bin_path])
            except OSError as e:
                obs.artifacts.append(("missing-artifact", f"the build wrote a file that does not start as a program: {e.strerror}"))
                return obs
            obs.exit = obs.run.exit
            obs.stdout = trim_nl(normalize_std(obs.run.stdout))
            obs.stderr = trim_nl(normalize_std(obs.run.stderr))
            return obs
        finally:
            remove_tree(bin_path)
    obs.compile = side.sx(["run", ex.rel, "--compile-only"] + flags)
    obs.accepted = obs.compile.exit == 0 and not obs.compile.timeout
    if not obs.accepted:
        obs.rejection = obs.compile
        obs.exit = obs.compile.exit
        obs.stdout = trim_nl(normalize_std(obs.compile.stdout))
        obs.stderr = trim_nl(normalize_std(obs.compile.stderr))
        return obs
    obs.run = side.sx(["run", ex.rel] + flags)
    obs.exit = obs.run.exit
    obs.stdout = trim_nl(normalize_std(obs.run.stdout))
    obs.stderr = trim_nl(normalize_std(obs.run.stderr))
    if obs.run.exit != 0 and not obs.run.timeout:
        # `run --compile-only` of the Zig reference stops before the C sources
        # and the link. A source that fails there is invalid, though the run
        # reports it: a build of the program tells the two apart. A run that
        # ends with a signal is a program that ran.
        probe = os.path.join(side.mirror, SANDBOX, f"link_{key}")
        try:
            obs.probe = side.sx(["build", ex.rel, "-o", probe] + flags)
        finally:
            remove_tree(probe)
        if clean_rejection(obs.probe) and not ended_by_signal(obs.run):
            obs.accepted = False
            obs.rejection = obs.probe
    return obs


# ---------------------------------------------------------------------------
# Checking one observation against the expected files.

def first_line(text, limit=200):
    for line in text.splitlines():
        if line.strip():
            return line.strip()[:limit]
    return ""


def compiler_crash(proc):
    if proc is None:
        return None
    if proc.timeout:
        return "compiler-timeout"
    if proc.signal is not None:
        return "compiler-signal"
    if re.search(r"(^|\n)(thread \d+ )?panic[:(]", proc.stderr):
        return "compiler-panic"
    return None


def expected_of(ex, plan):
    exp_exit = int(ex.exit_raw.strip())
    exp_out = trim_nl(normalize_std(ex.out_raw or ""))
    exp_err = trim_nl(normalize_std(ex.err_raw or ""))
    want_exit = 0 if plan.no_exec and exp_err == "" else exp_exit
    return want_exit, exp_out, exp_err


def stream_diffs(ex, plan, obs):
    """How `obs` differs from the expected files: (what, expected, actual) triples."""
    if plan.mode == "apk":
        return [] if obs.exit == 0 else [("exit", "0", str(obs.exit))]
    want_exit, exp_out, exp_err = expected_of(ex, plan)
    diffs = []
    if obs.exit != want_exit:
        diffs.append(("exit", str(want_exit), str(obs.exit)))
    if not plan.no_exec and obs.stdout != exp_out:
        diffs.append(("stdout", exp_out, obs.stdout))
    if obs.stderr != exp_err:
        diffs.append(("stderr", exp_err, obs.stderr))
    return diffs


def first_error(text):
    for line in text.splitlines():
        at = line.find("error:")
        if at >= 0:
            return line[at:].strip()
    return None


def signal_name(code):
    n = code - 128
    return signal.Signals(n).name if n in signal.Signals._value2member_map_ else None


def snapshot_accepts(ex, plan):
    """Distinguish source diagnostics from nonzero program exits in the expected files."""
    if plan.mode == "apk":
        return True
    code, _, err = expected_of(ex, plan)
    if code != 1 or not err:
        return True
    # A failable main can exit 1 with an error trace. A comptime panic
    # starts with a source location and has no "error:" prefix.
    if err.startswith("error: unhandled error reached main:"):
        return True
    return re.search(r"^(?:error:|.+\.sx:\d+:)", err, re.M) is None


def classify(ex, plan, obs, ref_obs):
    """Check the observed phase and streams against the selected expectations."""
    diffs = stream_diffs(ex, plan, obs)
    crash = compiler_crash(obs.compile)
    # A panic that the expected files hold is a diagnostic of the example.
    if crash == "compiler-timeout" or (crash and (diffs or obs.artifacts)):
        return [(crash, f"{obs.compile.signal or ''} {first_line(obs.compile.stderr)}".strip())]
    labels = []
    accepted = ref_obs.accepted if ref_obs is not None else None
    if plan.candidate_only:
        accepted = snapshot_accepts(ex, plan)
    if accepted is True and not obs.accepted:
        labels.append(("false-rejection", first_line(obs.compile.stderr) or f"exit {obs.compile.exit}"))
    elif accepted is False and obs.accepted:
        detail = ("the snapshot requires a compiler diagnostic" if plan.candidate_only else
                  "the reference rejects this source and this compiler accepts it")
        labels.append(("false-acceptance", detail))
    elif not obs.accepted and diffs:
        expected_err = trim_nl(normalize_std(ex.err_raw or ""))
        want = first_error(expected_err) or first_line(expected_err, None)
        got = first_line(obs.stderr, None)
        if want and got.endswith(want) and not any(d[0] == "exit" for d in diffs):
            labels.append(("diagnostic-format", f"the same first message, another rendering: {first_diff(diffs)}"))
        elif want:
            labels.append(("wrong-diagnostic", f"expected {want[:160]!r}, got {got[:160]!r}"))
        else:
            labels.append(("wrong-diagnostic", first_diff(diffs)))
    labels += obs.artifacts
    if obs.accepted and not labels:
        run = obs.run
        if run is not None and run.timeout:
            labels.append(("run-timeout", "the program ran past the timeout"))
        elif run is not None and ref_obs is not None and ref_obs.run is not None and run.signal != ref_obs.run.signal:
            labels.append(("run-signal", f"termination differs: {run.signal or 'normal exit'} vs {ref_obs.run.signal or 'normal exit'}"))
        elif run is not None and run.exit > 128 and signal_name(run.exit) and any(d[0] == "exit" for d in diffs):
            labels.append(("run-signal", f"the program ended with exit {run.exit} ({signal_name(run.exit)}): {first_diff(diffs)}"))
        elif any(d[0] == "exit" for d in diffs):
            labels.append(("exit-mismatch", first_diff(diffs)))
        elif diffs:
            labels.append(("output-mismatch", first_diff(diffs)))
    if obs.probe is not None:
        crash = compiler_crash(obs.probe)
        if crash:
            labels.append((crash, f"the build after the run: {obs.probe.signal or ''} {first_line(obs.probe.stderr)}".strip()))
        elif obs.probe.exit != 0 and obs.accepted:
            labels.append(("build-rejection", f"the run ended with exit {obs.run.exit}, and the build rejects the source: "
                                              f"{first_line(obs.probe.stderr) or 'exit ' + str(obs.probe.exit)}"))
    return labels


def first_diff(diffs):
    what, want, got = diffs[0]
    if what == "exit":
        return f"exit: expected {want}, got {got}"
    w, g = want.splitlines(), got.splitlines()
    for i in range(max(len(w), len(g))):
        a = w[i] if i < len(w) else "<end>"
        b = g[i] if i < len(g) else "<end>"
        if a != b:
            return f"{what} line {i + 1}: expected {a[:160]!r}, got {b[:160]!r}"
    return f"{what} differs"


# ---------------------------------------------------------------------------
# The comparison of one example.

@dataclass
class Result:
    rel: str
    status: str  # "pass", "fail", "reference-failure", "corpus-error", "excluded"
    reason: str = ""
    labels: list = field(default_factory=list)
    reference_labels: list = field(default_factory=list)
    excluded_checks: list = field(default_factory=list)
    reference_phase: Optional[str] = None
    candidate_phase: Optional[str] = None
    candidate_backend: Optional[str] = None


def phase(obs):
    if obs.accepted:
        return "accepted" if obs.run is None else "ran"
    return "rejected"


def compare_example(ex, ref, cand, host):
    plan = make_plan(ex, host, candidate_only=ref is None)
    if plan.corpus_error:
        return Result(ex.rel, "corpus-error", plan.corpus_error)
    if plan.excluded:
        return Result(ex.rel, "excluded", plan.excluded)
    if plan.mode != "apk":
        try:
            expected_of(ex, plan)
        except ValueError:
            return Result(ex.rel, "corpus-error", f"unparseable .exit '{ex.exit_raw.strip()}'")
    ref_obs = observe(ref, ex, plan, host, exact=True) if ref is not None else None
    cand_obs = observe(cand, ex, plan, host)
    res = Result(ex.rel, "pass", excluded_checks=list(plan.excluded_checks), candidate_phase=phase(cand_obs))
    if ref_obs is not None:
        res.reference_phase = phase(ref_obs)
        res.reference_labels = classify(ex, plan, ref_obs, None)
        if ex.cfg.get("ir_expect") and checks_ir_module(ex, plan) and cand_obs.accepted:
            lacks = cand_obs.ir_expect_lacks
            res.excluded_checks.append((IR_EXPECT_EXCLUSION, "sx-boot holds each string" if not lacks else
                                        f"sx-boot lacks {len(lacks)} of {len(ex.cfg['ir_expect'])}: " + ", ".join(repr(w) for w in lacks)))
    res.labels = classify(ex, plan, cand_obs, ref_obs)
    # Linux host programs use the native backend. Only an explicit backend
    # limitation on a valid program permits a retry with LLVM.
    native = host.os == "linux" and plan.mode == "run" and ex.cfg.get("target") is None
    native_error = None
    if (native and [label for label, _ in res.labels] == ["false-rejection"]
            and cand_obs.rejection is cand_obs.compile and clean_rejection(cand_obs.compile)):
        native_error = cand_obs.compile.stderr
        if not native_restriction(native_error):
            arch = "arm64" if host.arch == "aarch64" else host.arch
            front = cand.sx(["ir-bin", "--arch", arch, ex.rel, "-o", os.devnull])
            if front.exit == 0 and not front.timeout and front.stdout == cand_obs.compile.stdout:
                native_error = after_front_output(native_error, front.stderr)
    if native_error is not None and native_restriction(native_error):
        native_detail = first_line(native_error)
        llvm_obs = observe(cand, ex, plan, host, ["--backend", "llvm"])
        llvm_labels = classify(ex, plan, llvm_obs, ref_obs)
        if llvm_labels:
            res.labels = [("false-rejection", f"{native_detail}; the LLVM backend does not cover it: "
                                              f"{llvm_labels[0][0]}: {llvm_labels[0][1]}")]
        else:
            res.candidate_backend = "llvm"
            res.candidate_phase = phase(llvm_obs)
            res.excluded_checks.append((NATIVE_RESTRICTION, native_detail))
            res.labels = []
    if res.reference_labels:
        res.status = "reference-failure"
    elif res.labels:
        res.status = "fail"
    return res


# ---------------------------------------------------------------------------
# The whole corpus.

def http_slots():
    return max(1, min(8, (os.cpu_count() or 4) // 3))


def run_corpus(examples, ref, cand, jobs, host, progress=True):
    results = [None] * len(examples)
    http = threading.Semaphore(http_slots())
    done = [0]
    lock = threading.Lock()

    def one(i):
        ex = examples[i]
        try:
            if ex.category == "http":
                with http:
                    results[i] = compare_example(ex, ref, cand, host)
            else:
                results[i] = compare_example(ex, ref, cand, host)
        except Exception as e:  # noqa: BLE001 - one example's tool error must not hide the others
            results[i] = Result(ex.rel, "corpus-error", f"internal tool error: {type(e).__name__}: {e}")
        with lock:
            done[0] += 1
            if progress and (done[0] % 200 == 0 or done[0] == len(examples)):
                print(f"selfhost_corpus_parity: {done[0]}/{len(examples)} examples done", file=sys.stderr, flush=True)

    pooled = [i for i, ex in enumerate(examples) if not ex.cfg.get("serial")]
    serial = [i for i, ex in enumerate(examples) if ex.cfg.get("serial")]
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        list(pool.map(one, pooled))
    for i in serial:
        one(i)
    return results


def summarize(results, filtered, host, out=sys.stdout, candidate_only=False):
    """Print the report. Returns True for a clean verdict."""
    by_status = {}
    for r in results:
        by_status.setdefault(r.status, []).append(r)
    fails = by_status.get("fail", [])
    ref_fails = by_status.get("reference-failure", [])
    corpus_errors = by_status.get("corpus-error", [])
    excluded = by_status.get("excluded", [])
    passed = by_status.get("pass", [])

    label_counts = {}
    for r in fails:
        for label, _ in r.labels:
            label_counts[label] = label_counts.get(label, 0) + 1

    def p(line=""):
        print(line, file=out)

    if fails:
        p(f"== sx-boot disagrees with the expected files: {len(fails)} examples ==")
        for r in fails:
            ref = "" if candidate_only else f"reference {r.reference_phase}, "
            p(f"FAIL {r.rel}: {ref}sx-boot {r.candidate_phase}")
            for label, detail in r.labels:
                p(f"    {label}: {detail}")
    if ref_fails:
        p(f"== the reference disagrees with the expected files: {len(ref_fails)} examples ==")
        for r in ref_fails:
            agree = "sx-boot agrees with the expected files" if not r.labels else "sx-boot: " + ", ".join(l for l, _ in r.labels)
            p(f"REFERENCE {r.rel}: {agree}")
            for label, detail in r.reference_labels:
                p(f"    {label}: {detail}")
    if corpus_errors:
        p(f"== corpus errors: {len(corpus_errors)} examples ==")
        for r in corpus_errors:
            p(f"CORPUS {r.rel}: {r.reason}")
    if excluded:
        p(f"== excluded examples: {len(excluded)} ==")
        reasons = {}
        for r in excluded:
            reasons.setdefault(r.reason, []).append(r.rel)
        for reason in sorted(reasons):
            p(f"excluded ({reason}): {len(reasons[reason])}")
            for rel in reasons[reason]:
                p(f"    {rel}")
    checks = {}
    for r in results:
        for reason, detail in r.excluded_checks:
            checks.setdefault(reason, []).append(f"{r.rel}: {detail}" if detail else r.rel)
    if checks:
        p("== excluded checks of compared examples ==")
        for c in sorted(checks):
            p(f"excluded check ({c}): {len(checks[c])}")
            for line in checks[c]:
                p(f"    {line}")

    phases = {}
    for r in passed + fails:
        key = r.candidate_phase if candidate_only else f"{r.reference_phase}/{r.candidate_phase}"
        phases[key] = phases.get(key, 0) + 1
    p()
    p(f"selfhost_corpus_parity: host {host.os}-{host.arch}")
    ref = "" if candidate_only else f"reference failures: {len(ref_fails)}  "
    p(f"  examples: {len(results)}  compared: {len(passed) + len(fails) + len(ref_fails)}  "
      f"pass: {len(passed)}  sx-boot failures: {len(fails)}  {ref}"
      f"corpus errors: {len(corpus_errors)}  excluded: {len(excluded)}")
    if label_counts:
        p("  sx-boot failure labels: " + ", ".join(f"{k}={label_counts[k]}" for k in sorted(label_counts)))
    title = "sx-boot" if candidate_only else "reference/sx-boot"
    p(f"  {title} phases: " + ", ".join(f"{k}={phases[k]}" for k in sorted(phases)))
    clean = not fails and not ref_fails and not corpus_errors and (len(passed) > 0)
    if filtered:
        p(f"verdict: {'subset agrees' if clean else 'FAIL'} (a filtered run gives no corpus verdict)")
    else:
        p(f"verdict: {'clean' if clean else 'FAIL'}")
    return clean


def write_report(path, results, meta):
    doc = dict(meta)
    doc["examples"] = [
        {
            "example": r.rel,
            "status": r.status,
            "reason": r.reason or None,
            "reference_phase": r.reference_phase,
            "candidate_phase": r.candidate_phase,
            "candidate_backend": r.candidate_backend,
            "labels": [{"label": l, "detail": d} for l, d in r.labels],
            "reference_labels": [{"label": l, "detail": d} for l, d in r.reference_labels],
            "excluded_checks": [{"check": c, "detail": d} for c, d in r.excluded_checks],
        }
        for r in results
    ]
    with open(path, "w") as f:
        json.dump(doc, f, indent=1)
        f.write("\n")


def build_candidate(ref_side, dst):
    r = ref_side.sx(["build", "compiler/driver/main.sx", "-o", dst])
    if r.exit != 0 or r.timeout or not os.path.exists(dst):
        sys.stderr.write(r.stdout + r.stderr)
        raise SystemExit(f"selfhost_corpus_parity: the reference did not build sx-boot from compiler/driver/main.sx (exit {r.exit})")


def compare(args, examples_dir, filters, candidate, report=None, progress=True, out=sys.stdout, host=None):
    """Run the comparison. Returns (clean, results)."""
    # The compilers print a path under the working directory relative to it,
    # and the working directory is canonical: so is each path the tool gives.
    scratch = os.path.realpath(tempfile.mkdtemp(prefix="sx-corpus-parity."))
    try:
        ref = None
        if args.reference is not None:
            ref_bin = make_mirror(os.path.join(scratch, "reference"), args.reference)
            ref = Side("reference", ref_bin, os.path.dirname(os.path.dirname(ref_bin)), args.timeout)
        cand_bin = make_mirror(os.path.join(scratch, "candidate"), candidate)
        cand = Side("sx-boot", cand_bin, os.path.dirname(os.path.dirname(cand_bin)), args.timeout)
        if candidate is None:
            build_candidate(ref, cand_bin)
            if progress:
                print("selfhost_corpus_parity: built sx-boot from compiler/driver/main.sx", file=sys.stderr, flush=True)
        examples = discover(examples_dir, filters)
        if progress:
            print(f"selfhost_corpus_parity: {len(examples)} examples, {args.jobs} jobs", file=sys.stderr, flush=True)
        host = host or HostTools()
        results = run_corpus(examples, ref, cand, args.jobs, host, progress)
        clean = summarize(results, bool(filters), host, out, candidate_only=ref is None)
        if report:
            write_report(report, results, {
                "host": f"{host.os}-{host.arch}",
                "reference": args.reference,
                "candidate": candidate or "sx-boot built from compiler/driver/main.sx",
                "examples_dir": os.path.relpath(examples_dir, ROOT),
                "filters": filters,
                "verdict": ("clean" if clean else "fail") if not filters else ("subset agrees" if clean else "fail"),
            })
        return clean, results
    finally:
        if args.keep_scratch:
            print(f"selfhost_corpus_parity: scratch kept at {scratch}", file=sys.stderr)
        else:
            shutil.rmtree(scratch, ignore_errors=True)


# ---------------------------------------------------------------------------
# The native corpus sweep of tests/selfhost_core_parity.sh: the class of the
# native build of one example, the run of the programs on Linux, and the check
# of each result.

class ProgramRun(NamedTuple):
    rc: Optional[int]  # the exit code, 128 + the signal number for a signal, None past the timeout
    out: bytes  # the stdout
    seconds: float  # the wall time of the run
    signal: Optional[int] = None  # the number of the signal that ended the program
    err: bytes = b""


def run_program(path, timeout):
    """The ProgramRun of the program at `path`, which runs for at most `timeout` seconds."""
    start = time.monotonic()
    try:
        r = subprocess.run([path], capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as e:
        return ProgramRun(None, e.stdout or b"", time.monotonic() - start, err=e.stderr or b"")
    seconds = time.monotonic() - start
    if r.returncode < 0:
        return ProgramRun(128 - r.returncode, r.stdout, seconds, -r.returncode, r.stderr)
    return ProgramRun(r.returncode, r.stdout, seconds, err=r.stderr)


# `python3 -c SWEEP_RUNNER <suffix> <timeout>` reads a tar.gz of programs on
# stdin, runs each file that ends in `.<suffix>` with run_program, one after
# the other, and prints {file name without the suffix: [exit code or null,
# base64 stdout, seconds, signal or null, base64 stderr]}.
SWEEP_RUNNER = ("import base64, io, json, os, subprocess, sys, tarfile, tempfile, time\n"
                "from typing import NamedTuple, Optional\n\n"
                + inspect.getsource(ProgramRun) + "\n\n" + inspect.getsource(run_program) + """
sfx = "." + sys.argv[1]
timeout = float(sys.argv[2])
with tempfile.TemporaryDirectory() as td:
    with tarfile.open(fileobj=io.BytesIO(sys.stdin.buffer.read()), mode="r:gz") as tf:
        tf.extractall(td)
    res = {}
    for name in sorted(os.listdir(td)):
        if not name.endswith(sfx):
            continue
        p = os.path.join(td, name)
        os.chmod(p, 0o755)
        run = run_program(p, timeout)
        res[name[: -len(sfx)]] = [run.rc, base64.b64encode(run.out).decode(), run.seconds, run.signal,
                                      base64.b64encode(run.err).decode()]
    print(json.dumps(res))
""")


def run_text(run):
    """The end of the ProgramRun `run`: timeout, signal N, or the exit code."""
    if run.rc is None:
        return "timeout"
    return str(run.rc) if run.signal is None else f"signal {run.signal}"


@dataclass
class SweepTools:
    reference: str
    sx_boot: str
    arch: str  # the --arch of sx-boot build-native: "arm64" or "x86_64"
    host_os: str  # "linux" builds the programs for the host, another host cross-builds them
    elf_dir: str
    oracle_dir: str
    cwd: Optional[str] = None
    env: Optional[dict] = None
    native_timeout: float = 25.0  # seconds for one build-native
    vm: str = ""  # the Lima VM that runs the programs on a host that is not Linux
    run_timeout: float = 15.0  # seconds for one program of sx-boot
    reference_run_timeout: float = 15.0  # seconds for one program of the reference
    retry_timeout: float = 120.0  # seconds for each program of both compilers when one ran past its first limit

    def cpu(self):
        return "aarch64" if self.arch == "arm64" else "x86_64"

    def run(self, argv, timeout=180):
        return subprocess.run(argv, cwd=self.cwd, env=self.env, capture_output=True, text=True, timeout=timeout)

    def run_programs(self, programs, timeout=None):
        """The ProgramRun of each program of `programs` ({key: path}), on Linux: here on a Linux host, else in the VM.
        The programs run one after the other in the checkout, where an example finds the files that it reads:
        the VM mounts the checkout at its physical path."""
        sfx = "." + self.arch
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tf:
            for key, path in programs.items():
                tf.add(path, arcname=key + sfx)
        workdir = self.cwd or os.getcwd()
        runner = ["python3", "-c", SWEEP_RUNNER, self.arch, str(timeout or self.run_timeout)]
        cmd = runner if self.host_os == "linux" else ["limactl", "shell", "--workdir", workdir, self.vm, "--"] + runner
        proc = subprocess.run(cmd, cwd=workdir, input=buf.getvalue(), capture_output=True)
        if proc.returncode != 0:
            where = workdir if self.host_os == "linux" else f"{workdir} of the VM {self.vm}, which must mount the checkout at that path"
            raise RuntimeError(f"the program runner exited {proc.returncode} in {where}: {proc.stderr.decode('utf-8', 'replace').strip()}")
        return {key: ProgramRun(rc, base64.b64decode(out), seconds, sig, base64.b64decode(err))
                for key, (rc, out, seconds, sig, err) in json.loads(proc.stdout).items()}


@dataclass
class SweepOutcome:
    kind: str  # crash, false_reject, uncovered_restriction, invalid_accept, missing_output, reject, skip, accept or restricted
    category: str
    name: str
    detail: str = ""
    code: int = 0
    exp_rc: int = 0
    exp_out: str = ""
    exp_err: str = ""
    runs: bool = False  # the VM runs the ELF of the example
    src: str = ""
    triple: Optional[str] = None  # the target of the program of each compiler, for an outcome that runs
    flags: list = field(default_factory=list)  # the program_flags of the build of each compiler


def program_flags(cfg):
    """The flags of the program build of an example with the manifest `cfg`, as the corpus builds it: the `cpu` and the
    `opt` of the manifest. With no `opt`, an aot example takes the default of `sx build`, and another example the
    default of `sx run`."""
    opt = cfg.get("opt")
    if opt is None:
        opt = "default" if cfg.get("aot") else "0"
    flags = ["--opt", str(opt)]
    if cfg.get("cpu") is not None:
        flags += ["--cpu", str(cfg["cpu"])]
    return flags


def linux_target(value):
    triple = expand_target(value)
    return triple_os(triple) == "linux" and "android" not in triple


def sweep_exclusion(category, cfg, cpu):
    """Why the expected files of an example do not hold what a Linux program of `cpu` observes, or None."""
    want_os = cfg.get("host_os") or category_host_os(category)
    if want_os is not None and want_os != "linux":
        return f"{want_os}-host only"
    if cfg.get("host_arch") is not None and normalize_arch(cfg["host_arch"]) != cpu:
        return f"{cfg['host_arch']}-host only"
    if cfg.get("bundle") is not None:
        return "an .app bundle"
    if cfg.get("apk") is not None:
        return "an .apk"
    target = cfg.get("target")
    if target is not None:
        if not linux_target(target):
            return f"target {target} is not a Linux target"
        if normalize_arch(expand_target(target).split("-", 1)[0]) != cpu:
            return f"target {target} is not an {cpu} target"
    return None


def sweep_classify(tools, category, name, src, exp_dir):
    cfg = {}
    raw = read_text(os.path.join(exp_dir, name + ".build"))
    if raw is not None:
        try:
            cfg = json.loads(raw)
        except json.JSONDecodeError:
            pass
    key = f"{category}__{name}"
    elf = os.path.join(tools.elf_dir, f"{key}.{tools.arch}")
    compile_only = bool(cfg.get("compile_only"))

    flags = program_flags(cfg)

    def outcome(kind, detail="", code=0, **kw):
        return SweepOutcome(kind, category, name, detail, code, src=src, **kw)

    r = tools.run([tools.sx_boot, "build-native", "--arch", tools.arch, src, "-o", elf] + flags, tools.native_timeout)
    if r.returncode < 0 or r.returncode >= 128 or "unexpected type kind" in r.stderr or "panic:" in r.stderr.lower():
        return outcome("crash", r.stderr.strip()[:200], r.returncode)
    why = sweep_exclusion(category, cfg, tools.cpu())
    if why is not None:
        return outcome("skip", why)
    triple = expand_target(cfg["target"]) if cfg.get("target") is not None else f"{tools.cpu()}-linux-gnu"
    exp_raw = read_text(os.path.join(exp_dir, name + ".exit"))
    exp_rc = int(exp_raw.strip()) if exp_raw and exp_raw.strip() else 0
    exp_err = trim_nl(read_text(os.path.join(exp_dir, name + ".stderr")) or "")
    exp_out = read_text(os.path.join(exp_dir, name + ".stdout")) or ""

    # A compile_only example is checked by `sx ir`: the corpus builds no
    # program of it, so no link or C source of the program takes part.
    compile_flags = target_flags({**cfg, "target": triple})

    def reference_front():
        return tools.run([tools.reference, "ir-bin", "--target", f"{tools.cpu()}-linux", src,
                          "-o", os.path.join(tools.oracle_dir, key + ".front.sir")])

    def llvm_build():
        if compile_only:
            return tools.run([tools.sx_boot, "ir", src, "--opt", "0"] + compile_flags)
        cmd = [tools.sx_boot, "build", "--backend", "llvm", src, "-o", elf] + flags
        if tools.host_os != "linux":
            cmd[4:4] = ["--target", triple, "--self-contained"]
        return tools.run(cmd)

    def expected_rejection(proc):
        if proc.returncode != 1 or exp_rc != 1 or not exp_err:
            return False
        return (first_error(proc.stderr) or first_line(proc.stderr, None)) == (first_error(exp_err) or first_line(exp_err, None))

    restriction = None
    if r.returncode != 0:
        native_err = first_line(r.stderr)
        if compile_only:
            ref = tools.run([tools.reference, "ir", src, "--opt", "0"] + compile_flags)
        else:
            ref = reference_program(tools, src, triple, os.path.join(tools.oracle_dir, key + ".linux"), flags)
        # A nonzero .exit and stderr can describe a program that runs and panics.
        # The reference reports some source errors only at link time or in run.
        rejected = expected_rejection(ref)
        if not rejected and ref.returncode == 1 and exp_rc == 1 and exp_err:
            rejected = expected_rejection(reference_front())
            if not rejected and not compile_only and not cfg.get("aot"):
                rejected = expected_rejection(tools.run([tools.reference, "run", "--compile-only", src] + compile_flags))
        boot_front = tools.run([tools.sx_boot, "ir-bin", "--arch", tools.arch, src, "-o", elf + ".sir"])
        if boot_front.returncode != 0:
            # `sx build` loads modules/build.sx and the modules it imports,
            # and ir-bin does not: the reference build can accept a source
            # that both ir-bin frontends reject.
            if ref.returncode == 0:
                rejected = expected_rejection(reference_front())
            if rejected and r.returncode == 1 and native_err and boot_front.returncode == 1 and boot_front.stderr.strip():
                return outcome("reject", code=r.returncode)
            return outcome("false_reject", f"ir-bin: {first_line(boot_front.stderr) or native_err}", boot_front.returncode)
        if rejected and expected_rejection(r):
            return outcome("reject", code=r.returncode)
        diagnostic = after_front_output(r.stderr, boot_front.stderr) if r.stdout == boot_front.stdout else r.stderr
        native_err = first_line(diagnostic)
        if r.returncode != 1 or not native_restriction(diagnostic):
            return outcome("false_reject", f"build-native: {native_err or 'no diagnostic'}", r.returncode)
        if ref.returncode != 0 and not rejected:
            return outcome("skip", f"the reference does not build it for {triple}: {first_line(ref.stderr)}")
        cover = llvm_build()
        if rejected:
            if expected_rejection(cover):
                return outcome("reject", code=cover.returncode)
            if cover.returncode == 0:
                return outcome("invalid_accept", first_line(ref.stderr), ref.returncode)
            return outcome("uncovered_restriction", first_line(cover.stderr), cover.returncode)
        if compile_only:
            if cover.returncode != 0 or trim_nl(normalize_std(cover.stderr)) != normalize_std(exp_err):
                return outcome("uncovered_restriction", f"native: {native_err} | llvm: {first_line(cover.stderr)}", cover.returncode)
            return outcome("restricted", f"{native_err} | the LLVM backend lowers it for {triple} (compile_only)")
        if cover.returncode != 0 or not os.path.exists(elf):
            return outcome("uncovered_restriction",
                           f"native: {native_err} | llvm: {first_line(cover.stderr) or 'no output file'}", cover.returncode)
        restriction = f"{native_err} | the LLVM backend builds it for {triple}, and the VM runs it"
    if compile_only:
        if exp_rc != 0 or exp_err:
            rp = tools.run([tools.reference, "ir", src, "--opt", "0"] + compile_flags)
            if rp.returncode != 0:
                return outcome("invalid_accept", first_line(rp.stderr or rp.stdout), rp.returncode)
        return outcome("skip", "compile_only: the corpus does not run it")
    oracle_built = False
    oracle_bin = os.path.join(tools.oracle_dir, key)
    if exp_rc != 0 or exp_err:
        if tools.host_os == "linux":
            rp = tools.run([tools.reference, "build", src, "-o", oracle_bin] + flags, 30)
            oracle_built = True
        else:
            rp = tools.run([tools.reference, "ir-bin", "--target", f"{tools.cpu()}-linux", src, "-o", oracle_bin + ".sir"], 30)
        if rp.returncode != 0:
            return outcome("invalid_accept", first_line(rp.stderr or rp.stdout), rp.returncode)
    if not os.path.exists(elf):
        if not oracle_built:
            rp = tools.run([tools.reference, "build", src, "-o", oracle_bin] + flags, 30)
            if rp.returncode != 0:
                if tools.host_os != "linux":
                    rp_lin = tools.run([tools.reference, "ir-bin", "--target", f"{tools.cpu()}-linux", src, "-o", oracle_bin + ".sir"], 30)
                    if rp_lin.returncode == 0:
                        return outcome("skip", "the reference builds it for Linux only, and build-native wrote no file")
                return outcome("invalid_accept", first_line(rp.stderr or rp.stdout), rp.returncode)
        if os.path.exists(oracle_bin):
            return outcome("missing_output", "sx-boot exited 0 with no output file while sx wrote one")
        return outcome("skip", "neither compiler writes an output file")
    return outcome("restricted" if restriction is not None else "accept", restriction or "",
                   exp_rc=exp_rc, exp_out=exp_out, exp_err=exp_err, runs=True, triple=triple, flags=flags)


def reference_program(tools, src, triple, out, flags):
    """Build the reference program of `src` at `out` with `flags`: for the host on a Linux host, else self-contained
    for `triple`."""
    cmd = [tools.reference, "build", src, "-o", out] + flags
    if tools.host_os != "linux":
        cmd[2:2] = ["--target", triple, "--self-contained"]
    return tools.run(cmd)


def run_again(tools, boot_elf, oracle_bin):
    """The ProgramRun of the sx-boot program and of the reference program, run one after the other with the limit
    tools.retry_timeout."""
    again = tools.run_programs({"boot": boot_elf, "prod": oracle_bin}, tools.retry_timeout)
    return again["boot"], again["prod"]


def normalized_stream(data):
    return trim_nl(normalize_std(data.decode("utf-8", "surrogateescape")))


def same_run(a, b, norm=lambda out: out):
    """A signal is distinct from a normal exit with the same shell status."""
    return (a.rc == b.rc and a.signal == b.signal and norm(a.out) == norm(b.out)
            and normalized_stream(a.err) == normalized_stream(b.err))


def retry_text(tools, first_boot, first_prod, boot, prod):
    return (f"first pass: boot_rc={run_text(first_boot)} with a limit of {tools.run_timeout:g} s, "
            f"prod_rc={run_text(first_prod)} with a limit of {tools.reference_run_timeout:g} s | "
            f"run again with a limit of {tools.retry_timeout:g} s: "
            f"boot_rc={run_text(boot)} in {boot.seconds:.1f} s, prod_rc={run_text(prod)} in {prod.seconds:.1f} s")


def retry_change(first_boot, first_prod, boot, prod, norm=lambda out: out):
    """The text of the first program that ended in the first pass and gives another result in the retry, or None."""
    for who, first, last in (("sx-boot", first_boot, boot), ("reference", first_prod, prod)):
        if first.rc is not None and not same_run(first, last, norm):
            return (f"the {who} program gives another result in the retry: first pass {run_text(first)} "
                    f"{first.out[:100]!r} stderr={first.err[:100]!r}, retry {run_text(last)} "
                    f"{last.out[:100]!r} stderr={last.err[:100]!r}")
    return None


def parity_failure(tools, got, ref, rerun, expected_exit=None):
    """The failure text of an extra parity case, or None, and the retry text, or None. `got` and `ref` are the
    first-pass ProgramRuns of the sx-boot program and of the reference program. When one of them ran past its first
    limit, `rerun()` gives the ProgramRuns of both programs run again with the limit tools.retry_timeout. The case
    fails when a program runs past the retry limit, when a program that ended in the first pass gives another result
    in the retry, or when the two programs do not give the same result."""
    retry = None
    if got.rc is None or ref.rc is None:
        first_got, first_ref = got, ref
        got, ref = rerun()
        retry = retry_text(tools, first_got, first_ref, got, ref)
        if got.rc is None or ref.rc is None:
            return "a program runs past the retry limit", retry
        change = retry_change(first_got, first_ref, got, ref)
        if change is not None:
            return change, retry
    if not same_run(got, ref):
        return (f"boot_rc={run_text(got)} oracle_rc={run_text(ref)} boot_out={got.out!r} oracle_out={ref.out!r} "
                f"boot_err={got.err!r} oracle_err={ref.err!r}", retry)
    if got.signal is not None and got.rc != expected_exit:
        return f"unexpected signal {got.signal} ends both programs", retry
    return None, retry


@dataclass
class SweepVerdict:
    kind: str  # match, shared, mismatch, signal or incomplete
    text: Optional[str] = None  # the results that differ, for a verdict that is not a match
    retry: Optional[str] = None  # the first-pass results and the retry results, when a program ran past its first limit


def sweep_verdict(tools, o, got):
    """The verdict on `got`, the ProgramRun of the sx-boot program of `o`:
    - match: the result agrees with the expected files.
    - shared: the reference program gives the same result, and the result ends with no signal or with the expected one.
    - signal: a signal that the expected files do not hold ends the program of each compiler, or ends one of the two
      programs in a first pass that a retry follows.
    - mismatch: the two programs do not give the same result, a program that ended in the first pass gives another
      result in the retry, or the reference does not build its program.
    - incomplete: a program runs past tools.retry_timeout.
    When one of the two programs runs past its first limit, both run again with the limit tools.retry_timeout. A
    retry is a match only when the retry results of both programs agree with the expected files. The reference builds
    its program for the target of the sx-boot program, and the program runs where that one runs."""
    def text(run):
        return run.out.decode("utf-8", errors="surrogateescape")

    def agrees(run):
        if (run.rc == o.exp_rc and normalized_stream(run.out) == trim_nl(normalize_std(o.exp_out))
                and normalized_stream(run.err) == trim_nl(normalize_std(o.exp_err))):
            return True
        return (tools.host_os != "linux" and run.rc == 0 and run.out == b"skipped (not macos)\n"
                and not run.err)

    def unexpected_signal(run):
        return run.signal is not None and run.rc != o.exp_rc

    # A .exit value alone cannot distinguish exit(134) from SIGABRT.
    # For such codes also compare the status of the direct reference child.
    if agrees(got) and not signal_name(got.rc):
        return SweepVerdict("match")

    def expected(run):
        return (f"boot_rc={run_text(run)} exp_rc={o.exp_rc} boot_out={text(run)[:100]!r} exp_out={o.exp_out[:100]!r} "
                f"boot_err={run.err[:100]!r} exp_err={o.exp_err[:100]!r}")

    def both(boot, prod):
        return f"{expected(boot)} prod_rc={run_text(prod)} prod_out={text(prod)[:100]!r}"

    key = f"{o.category}__{o.name}"
    oracle_bin = os.path.join(tools.oracle_dir, key)
    rp = reference_program(tools, o.src, o.triple, oracle_bin, o.flags)
    if rp.returncode != 0:
        return SweepVerdict("mismatch", f"prod build failed ({rp.returncode}): "
                                        f"{first_line(rp.stderr, 120) or first_line(rp.stdout, 120)} | {expected(got)}")
    ref = tools.run_programs({key: oracle_bin}, tools.reference_run_timeout)[key]
    retry = None
    if got.rc is None or ref.rc is None:
        first_got, first_ref = got, ref
        got, ref = run_again(tools, os.path.join(tools.elf_dir, f"{key}.{tools.arch}"), oracle_bin)
        retry = retry_text(tools, first_got, first_ref, got, ref)
        for who, first in (("sx-boot", first_got), ("reference", first_ref)):
            if unexpected_signal(first):
                return SweepVerdict("signal", f"signal {first.signal} ends the {who} program in the first pass | "
                                              f"{both(got, ref)}", retry)
        if got.rc is None or ref.rc is None:
            return SweepVerdict("incomplete", f"a program runs past the retry limit | {both(got, ref)}", retry)
        change = retry_change(first_got, first_ref, got, ref, normalized_stream)
        if change is not None:
            return SweepVerdict("mismatch", f"{change} | {expected(got)}", retry)
    if agrees(got) and agrees(ref) and got.signal == ref.signal:
        return SweepVerdict("match", retry=retry)
    if not same_run(got, ref, normalized_stream):
        return SweepVerdict("mismatch", f"boot_rc={run_text(got)} prod_rc={run_text(ref)} "
                                        f"boot_out={text(got)[:100]!r} prod_out={text(ref)[:100]!r} "
                                        f"prod_err={ref.err[:100]!r} | {expected(got)}", retry)
    if unexpected_signal(got):
        return SweepVerdict("signal", f"signal {got.signal} ends the program of each compiler: {both(got, ref)}", retry)
    return SweepVerdict("shared", f"{'exit' if got.rc != o.exp_rc else 'output'}: {both(got, ref)}", retry)


# ---------------------------------------------------------------------------
# Self-test on isolated fixtures.

FIXTURES = os.path.join(ROOT, "tests", "fixtures", "selfhost_corpus_parity")


def self_test(args):
    import io

    failures = []

    def check(cond, what):
        if cond:
            print(f"ok   {what}")
        else:
            print(f"FAIL {what}", file=sys.stderr)
            failures.append(what)

    source = read_text(CORPUS_RUNNER)
    check(target_tables(source) == (SHORTHANDS, TRIPLE_OS_RULES, CATEGORY_HOST_OS),
          "the corpus selects the same host and cross targets as the frozen runner")
    for struct, keys in MANIFEST_SCHEMA.items():
        fields = zig_struct_fields(source, struct)
        check(fields == keys, f"the tool applies each field of {struct} in src/corpus_run.test.zig "
                              f"(tool only: {sorted(keys - (fields or set()))}, runner only: {sorted((fields or set()) - keys)})")

    check(normalize_std("at 0xdeadbeef and @0x1f") == "at 0xADDR and @0xADDR", "an address becomes 0xADDR")
    check(normalize_std("1080x2400 0x1f") == "1080x2400 0x1f", "a number next to an x and a short hex value stay")
    check(same_target("aarch64-unknown-linux-android21", expand_target("android"))
          and not same_target("x86_64-unknown-linux-gnu", expand_target("aarch64-linux-gnu"))
          and not same_target("aarch64-unknown-linux-gnu", expand_target("android"))
          and not same_target("x86_64-unknown-linux-android21", expand_target("android"))
          and not same_target("arm64-apple-ios15.0", expand_target("ios-sim"))
          and same_target("wasm32-unknown-unknown", "wasm32-none")
          and not same_target("wasm32-unknown-emscripten", "wasm32-none")
          and not same_target("wasm32-unknown-wasi", "wasm32-none")
          and not same_target("x86_64-unknown-none-elf", expand_target("x86_64-uefi"))
          and same_target("x86_64-unknown-none-elf", expand_target("x86_64-sox")),
          "a module triple names the target of a shorthand and the CPU of a full target")

    fault = os.path.join(FIXTURES, "fault_compiler.py")
    examples_dir = os.path.join(FIXTURES, "examples")

    synthetic = (
        "fn expandTargetShorthand(raw: []const u8) []const u8 {\n"
        "    const eql = std.mem.eql;\n"
        '    if (eql(u8, raw, "linux-arm") or eql(u8, raw, "arm-linux")) return "aarch64-linux-gnu";\n'
        "    return raw;\n"
        "}\n"
        "fn tripleOsName(triple: []const u8) ?[]const u8 {\n"
        "    const has = std.mem.indexOf;\n"
        '    if (has(u8, triple, "linux") != null) return "linux"; // a comment\n'
        "    return null;\n"
        "}\n"
        "fn categoryHostOs(rel_prefix: []const u8) ?[]const u8 {\n"
        "    const base = std.fs.path.basename(rel_prefix);\n"
        '    if (std.mem.eql(u8, base, "ffi-win")) return "windows";\n'
        "    return null;\n"
        "}\n"
    )
    check(target_tables(synthetic) == ({"linux-arm": "aarch64-linux-gnu", "arm-linux": "aarch64-linux-gnu"},
                                       [(["linux"], "linux")], {"ffi-win": "windows"}),
          "the target tables come from the functions of src/corpus_run.test.zig")
    try:
        target_tables(synthetic.replace('    if (has(u8, triple, "linux")', '    if (std.mem.endsWith(u8, triple, "-elf")) return "freestanding";\n    if (has(u8, triple, "linux")'))
        check(False, "a function line of another shape stops the tool")
    except TableError as e:
        check("tripleOsName" in str(e), "a function line of another shape stops the tool")

    def run_with(mode, timeout=None, host_os=None, candidate_only=None):
        env_before = os.environ.get("SX_FAULT")
        os.environ["SX_FAULT"] = mode
        os.environ["SX_FAULT_REFERENCE"] = os.path.abspath(args.reference)
        opts = argparse.Namespace(**vars(args))
        if candidate_only:
            opts.reference = None
        if timeout is not None:
            opts.timeout = timeout
        try:
            buf = io.StringIO()
            filters = [candidate_only] if candidate_only else []
            clean, results = compare(opts, examples_dir, filters, fault, progress=False, out=buf, host=HostTools(host_os))
            return clean, {os.path.basename(r.rel)[: -len(".sx")]: r for r in results}, buf.getvalue()
        finally:
            if env_before is None:
                os.environ.pop("SX_FAULT", None)
            else:
                os.environ["SX_FAULT"] = env_before

    def labels(r):
        return [l for l, _ in r.labels]

    for mode, name, label in [
        ("accept-invalid", "refuses-a-string-for-an-integer", "false-acceptance"),
        ("reject-nonzero-exit", "exits-with-three", "false-rejection"),
        ("wrong-diagnostic", "refuses-a-string-for-an-integer", "wrong-diagnostic"),
        ("ir-lacks-expected", "lowers-for-another-target", "ir-expect"),
    ]:
        clean, res, _ = run_with(mode, candidate_only=name)
        check(not clean and res[name].reference_phase is None and labels(res[name]) == [label],
              f"candidate-only mode detects {label} from the snapshots")
    clean, res, _ = run_with("native-reject", host_os="linux", candidate_only="prints-a-greeting")
    check(clean and res["prints-a-greeting"].candidate_backend == "llvm",
          "candidate-only mode verifies a native limitation with LLVM")
    with tempfile.TemporaryDirectory() as expected:
        ex = discover(examples_dir, ["lowers-for-another-target"])[0]
        ex = dataclasses.replace(ex, exp_dir=expected, has_ir=True, cfg={"target": ex.cfg["target"]})
        with open(os.path.join(expected, ex.name + ".ir"), "w") as f:
            f.write("stale IR")
        mirror = os.path.join(expected, "candidate")
        side = Side("sx-boot", make_mirror(mirror, args.reference), mirror, args.timeout)
        result = compare_example(ex, None, side, HostTools())
        check(labels(result) == ["ir-mismatch"], "candidate-only mode checks a normalized .ir snapshot")

    clean, res, text = run_with("none")
    check(clean, "a candidate that is the reference gives a clean verdict")
    check(res["prints-a-greeting"].status == "pass" and res["prints-a-greeting"].reference_phase == "ran",
          "a valid program runs on both compilers")
    check(res["exits-with-three"].status == "pass" and res["exits-with-three"].candidate_phase == "ran",
          "a valid program that exits nonzero runs and is not a rejection")
    check(res["refuses-a-string-for-an-integer"].status == "pass" and res["refuses-a-string-for-an-integer"].candidate_phase == "rejected",
          "an invalid source is a rejection on both compilers")
    late = res["links-two-definitions-of-one-c-symbol"]
    check(late.status == "pass" and late.reference_phase == "rejected",
          "a source that only the link rejects is a rejection, though the reference compiles it with run --compile-only")
    check(res["runs-on-another-host-only"].status == "excluded" and "host only" in res["runs-on-another-host-only"].reason,
          "a host-gated example is excluded with its reason")
    check("excluded (" in text and "runs-on-another-host-only" in text, "the report lists each excluded example")
    lowered = res["lowers-for-another-target"]
    check(lowered.status == "pass" and lowered.candidate_phase == "accepted"
          and (IR_EXPECT_EXCLUSION, "sx-boot holds each string") in lowered.excluded_checks,
          "a valid LLVM module of another target passes, and the report gives the ir_expect strings of the candidate")

    clean, res, text = run_with("reject-valid")
    check(not clean, "a false rejection fails the verdict")
    check(labels(res["prints-a-greeting"]) == ["false-rejection"], "a rejected valid program is a false rejection")
    check("FAIL tests/fixtures/selfhost_corpus_parity/examples/basic/prints-a-greeting.sx" in text and "injected rejection" in text,
          "the report names the example and the diagnostic of the false rejection")

    clean, res, _ = run_with("accept-invalid")
    check(not clean, "a false acceptance fails the verdict")
    check(labels(res["refuses-a-string-for-an-integer"]) == ["false-acceptance"],
          "an accepted invalid source is a false acceptance, though its streams copy the diagnostic")

    clean, res, _ = run_with("reject-nonzero-exit")
    check(not clean and labels(res["exits-with-three"]) == ["false-rejection"],
          "a rejection that copies the streams of a valid program that exits nonzero is a false rejection")

    clean, res, _ = run_with("wrong-diagnostic")
    check(not clean and labels(res["refuses-a-string-for-an-integer"]) == ["wrong-diagnostic"],
          "a different diagnostic of a rejected source is a wrong diagnostic")

    clean, res, _ = run_with("reformat-diagnostic")
    check(not clean and labels(res["refuses-a-string-for-an-integer"]) == ["diagnostic-format"],
          "the same first error in another rendering is a diagnostic format difference")

    clean, res, _ = run_with("program-signal")
    check(not clean and labels(res["prints-a-greeting"]) == ["run-signal"], "a program that ends with a signal is a run signal")

    clean, res, _ = run_with("wrong-output")
    check(not clean and labels(res["prints-a-greeting"]) == ["output-mismatch"], "a different stdout is an output mismatch")
    check(labels(res["exits-with-three"]) == ["exit-mismatch"], "a different exit code is an exit mismatch")

    clean, res, _ = run_with("no-output-file")
    check(not clean and labels(res["builds-an-executable"]) == ["missing-artifact"],
          "a build that exits 0 and writes no file is a missing artifact")

    clean, res, _ = run_with("unstartable-output")
    check(not clean and labels(res["builds-an-executable"]) == ["missing-artifact"]
          and "does not start" in res["builds-an-executable"].labels[0][1],
          "a build that writes a file that does not start as a program is a missing artifact")

    scratch = os.path.realpath(tempfile.mkdtemp(prefix="sx-corpus-parity-start."))
    try:
        unstartable = os.path.join(scratch, "sx")
        with open(unstartable, "w") as f:
            f.write("not a compiler\n")
        clean, results = compare(args, examples_dir, [], unstartable, progress=False, out=io.StringIO())
        compared = [r for r in results if r.status != "excluded"]
        check(not clean and compared and all(r.status == "corpus-error" and "internal tool error" in r.reason for r in compared),
              "a compiler that does not start gives corpus errors, not rejections")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    clean, res, _ = run_with("crash")
    check(not clean and labels(res["prints-a-greeting"]) == ["compiler-signal"], "a compiler that ends with a signal is a crash")

    clean, res, _ = run_with("panic")
    check(not clean and labels(res["prints-a-greeting"]) == ["compiler-panic"], "a compiler panic is a crash")

    clean, res, _ = run_with("hang", timeout=5)
    check(not clean and labels(res["prints-a-greeting"]) == ["compiler-timeout"], "a compiler past the timeout is a timeout")

    clean, res, _ = run_with("reject-all")
    check(not clean and all(r.status in ("fail", "excluded") for r in res.values()),
          "a candidate that accepts fewer programs gets no clean verdict")

    # On a Linux host, `sx-boot run` uses the native backend.
    clean, res, text = run_with("native-reject", host_os="linux")
    greeting = res["prints-a-greeting"]
    check(clean and greeting.candidate_backend == "llvm"
          and any(c == NATIVE_RESTRICTION and "injected feature" in d for c, d in greeting.excluded_checks)
          and NATIVE_RESTRICTION in text,
          "a native-only rejection of a source that the reference accepts is an excluded check that the LLVM backend covers")
    for fault_name in ("native-va-start", "native-jni-msg-send"):
        clean, res, _ = run_with(fault_name, host_os="linux")
        check(clean and res["prints-a-greeting"].candidate_backend == "llvm",
              f"{fault_name} requires LLVM coverage")
    asm = "sx-boot: unsupported inline_asm:     leaq 1(%rdi), %rax\n    ret\n"
    check(native_restriction(asm), "a multiline assembly template needs LLVM coverage")
    for extra in ("error: invalid input", "    error: invalid input", "sx-boot: failed to spawn compiled executable"):
        check(not native_restriction(asm + extra), "a second diagnostic remains a failure")
    check(not native_restriction("sx-boot: unsupported opcode: injected"),
          "other unsupported opcodes remain failures")
    clean, res, _ = run_with("native-wrong-output", host_os="linux")
    check(not clean and labels(res["prints-a-greeting"]) == ["output-mismatch"] and not res["prints-a-greeting"].excluded_checks,
          "a wrong output of the native backend stays a failure, though the LLVM backend agrees")
    for fault_name in ("reject-valid", "native-error", "native-silent", "native-spawn-error", "native-bad-run"):
        clean, res, _ = run_with(fault_name, host_os="linux")
        greeting = res["prints-a-greeting"]
        check(not clean and labels(greeting) == ["false-rejection"] and not greeting.excluded_checks,
              f"{fault_name} stays a failure even if an explicit LLVM build succeeds")
    clean, res, _ = run_with("native-and-llvm-reject", host_os="linux")
    check(not clean and labels(res["prints-a-greeting"]) == ["false-rejection"]
          and "the LLVM backend does not cover it" in res["prints-a-greeting"].labels[0][1],
          "an explicit native limitation still requires a successful LLVM check")
    clean, res, _ = run_with("native-signal-build-rejects", host_os="linux")
    greeting = res["prints-a-greeting"]
    check(not clean and labels(greeting) == ["run-signal", "build-rejection"] and not greeting.excluded_checks,
          "a native run that ends with a signal is a failure, though the build then rejects the source and the LLVM backend agrees")

    clean, res, _ = run_with("build-hang", timeout=5)
    check(not clean and labels(res["exits-with-three"]) == ["compiler-timeout"],
          "a build past the timeout after a run that exits nonzero is a timeout")

    clean, res, _ = run_with("ir-empty")
    check(not clean and labels(res["lowers-for-another-target"]) == ["missing-artifact"],
          "an sx ir that exits 0 and prints no module is a missing artifact")
    clean, res, _ = run_with("ir-forbidden-only")
    lowered = labels(res["lowers-for-another-target"])
    check(not clean and "invalid-module" in lowered and "ir-forbid" in lowered,
          "an sx ir that prints only the text that ir_forbid excludes is an invalid module that holds it")
    if HostTools().llvm_as():
        clean, res, _ = run_with("ir-invalid")
        lowered = res["lowers-for-another-target"]
        check(not clean and labels(lowered) == ["invalid-module"] and "llvm-as" in lowered.labels[0][1],
              "a module that llvm-as rejects is an invalid module")
    else:
        check(any(c == LLVM_AS_EXCLUSION for c, _ in res["lowers-for-another-target"].excluded_checks),
              "without llvm-as, the report gives the module verification as an excluded check")
    clean, res, _ = run_with("ir-lacks-expected")
    lowered = res["lowers-for-another-target"]
    check(clean and any(c == IR_EXPECT_EXCLUSION and d.startswith("sx-boot lacks 1 of 1") for c, d in lowered.excluded_checks),
          "an ir_expect string that the candidate lacks is an excluded check of exact reference text")

    class ScriptedTools(SweepTools):
        """Each build succeeds, and each call of run_programs gives the next tuple of ProgramRuns of `script`."""
        def __init__(self, *script):
            super().__init__("sx", "sx-boot", "arm64", "linux", "elf", "oracle")
            self.script = list(script)

        def run(self, argv, timeout=180):
            return subprocess.CompletedProcess(argv, 0, "", "")

        def run_programs(self, programs, timeout=None):
            return dict(zip(programs, self.script.pop(0)))

    warning = "warning: no error returned\n  --> example.sx:2:1\n"
    limitation = "sx-boot: native backend does not support linking C runtime shims. Use build --backend llvm\n"
    for front in (warning, "read: short+tail\n"):
        check(native_restriction(after_front_output(front + limitation, front)),
              "a native limitation can follow the output of ir-bin")
    check(not native_restriction(after_front_output(warning + limitation, "warning: another message\n"))
          and not native_restriction(after_front_output(warning + "error: unrelated\n" + limitation, warning)),
          "different warnings and additional errors cannot be stripped to allow an LLVM retry")

    class FailedBuild(ScriptedTools):
        def run(self, argv, timeout=180):
            if argv[1] == "ir-bin":
                return subprocess.CompletedProcess(argv, 0, "", "")
            return subprocess.CompletedProcess(argv, 1, "", "error: toolchain unavailable")

    spin = "runs-for-ever-without-safety-checks"
    failed = sweep_classify(FailedBuild(), "basic", spin, spin + ".sx", os.path.join(examples_dir, "basic", "expected"))
    check(failed.kind == "false_reject", "a build failure is not an expected runtime panic")

    ok = ProgramRun(0, b"ok\n", 0.1)
    other = ProgramRun(0, b"other\n", 0.1)
    late = ProgramRun(None, b"", 10.0)
    segv = ProgramRun(128 + signal.SIGSEGV, b"", 0.1, signal.SIGSEGV)
    exits_like_segv = ProgramRun(128 + signal.SIGSEGV, b"", 0.1)
    prints_ok = SweepOutcome("accept", "basic", "prints-ok", src="prints-ok.sx", exp_rc=0, exp_out="ok\n", runs=True,
                             triple="aarch64-linux-gnu", flags=["--opt", "0"])

    def verdict(got, ref, again=None):
        return sweep_verdict(ScriptedTools((ref,), *([again] if again else [])), prints_ok, got)

    check(verdict(ok._replace(out=b" ok \n"), ok).kind == "mismatch", "spaces in the program output matter")
    short_hex = dataclasses.replace(prints_ok, exp_out="0xdead\n")
    v = sweep_verdict(ScriptedTools((ok._replace(out=b"0xdead\n"),)), short_hex, ok._replace(out=b"0xbeef\n"))
    check(v.kind == "mismatch", "short hexadecimal numbers in the output keep their values")
    noisy = ok._replace(err=b"unexpected failure\n")
    check(verdict(noisy, ok).kind == "mismatch", "unexpected stderr from only one program fails the sweep")
    check(verdict(noisy, noisy).kind == "shared", "an identical extra diagnostic is a shared difference")

    v = verdict(late, late, (ok, ok))
    check(v.kind == "match" and v.retry is not None, "both programs run past the first limit and agree with the expected files in the retry")
    v = verdict(late, ok, (ok, segv))
    check(v.kind == "mismatch" and "the reference program gives another result in the retry" in v.text,
          "a retry is no match when the reference program, which agreed in the first pass, ends by a signal in the retry")
    v = verdict(late, late, (ok, other))
    check(v.kind == "mismatch" and "prod_out='other\\n'" in v.text,
          "a retry is no match when only the sx-boot program agrees with the expected files")
    v = verdict(segv, late, (ok, ok))
    check(v.kind == "signal" and v.text.startswith(f"signal {signal.SIGSEGV} ends the sx-boot program in the first pass"),
          "a signal that ends the sx-boot program in the first pass fails the check when both programs agree in the retry")
    v = verdict(other, late, (ok, ok))
    check(v.kind == "mismatch" and v.text.startswith("the sx-boot program gives another result in the retry"),
          "a result of the first pass that the retry does not give fails the check")
    v = verdict(exits_like_segv, segv)
    check(v.kind == "mismatch" and f"boot_rc={128 + signal.SIGSEGV} prod_rc=signal {signal.SIGSEGV}" in v.text,
          "a program that exits with 128 + a signal number differs from a program that the signal ends")

    def parity(got, ref, again=None):
        return parity_failure(ScriptedTools(), got, ref, lambda: again)

    failure, retry = parity(ok, late, (ok, ok))
    check(failure is None and retry is not None, "an extra parity case agrees when the reference program alone runs past its first limit and both agree in the retry")
    failure, _ = parity(exits_like_segv, segv)
    check(failure is not None, "an extra parity case fails when one program exits with 128 + a signal number and the other ends by the signal")
    failure, _ = parity(segv, late, (ok, ok))
    check(failure is not None and failure.startswith("the sx-boot program gives another result in the retry"),
          "an extra parity case fails on a signal of the first pass that the retry does not give")

    failure, _ = parity(segv, segv)
    check(failure is not None, "two unexpected segmentation faults do not establish parity")
    abort_run = ProgramRun(128 + signal.SIGABRT, b"", 0.1, signal.SIGABRT)
    failure, _ = parity_failure(ScriptedTools(), abort_run, abort_run, lambda: None, expected_exit=abort_run.rc)
    check(failure is None, "the expected abort of both programs is a valid result")
    failure, _ = parity(noisy, ok)
    check(failure is not None, "the programs of an extra case must agree on stderr")

    # The native sweep of tests/selfhost_core_parity.sh, in a private mirror.
    scratch = os.path.realpath(tempfile.mkdtemp(prefix="sx-corpus-parity-sweep."))
    try:
        mirror = os.path.join(scratch, "mirror")
        boot = make_mirror(mirror, fault)
        for d in ("elf", "oracle"):
            os.makedirs(os.path.join(scratch, d))
        # The fault compiler runs build-native as a self-contained build of the reference.
        # With a cold cache, that build first compiles the C library of the target.
        tools = SweepTools(args.reference, boot, "arm64" if HOST_ARCH == "aarch64" else HOST_ARCH, HOST_OS,
                           os.path.join(scratch, "elf"), os.path.join(scratch, "oracle"), cwd=mirror,
                           native_timeout=args.timeout)

        def sweep(mode, rel):
            category, file = rel.split("/")
            name = file[: -len(".sx")]
            tools.env = dict(os.environ, SX_FAULT=mode, SX_FAULT_REFERENCE=args.reference, SX_FAULT_FIXTURE=name,
                             TMPDIR=os.path.join(mirror, ".tmp"), SX_STDLIB_PATH=os.path.join(mirror, "library"))
            src = os.path.relpath(os.path.join(examples_dir, category, file), ROOT)
            return sweep_classify(tools, category, name, src, os.path.join(examples_dir, category, "expected"))

        o = sweep("none", "basic/prints-a-greeting.sx")
        check(o.kind == "accept" and o.runs and o.flags == ["--opt", "0"],
              "the sweep runs a program that the native backend builds, and both compilers build it at the opt of sx run")
        o = sweep("none", "basic/builds-an-executable.sx")
        check(o.flags == ["--opt", "default"], "both compilers build the program of an aot example at the opt of sx build")
        o = sweep("native-reject", "basic/prints-a-greeting.sx")
        check(o.kind == "restricted" and o.runs and "injected feature" in o.detail,
              "the sweep runs a program that only the native backend rejects with the LLVM backend")
        o = sweep("reject-valid", "basic/prints-a-greeting.sx")
        check(o.kind == "false_reject" and "injected rejection" in o.detail,
              "the sweep fails on a program that sx-boot ir-bin rejects and the reference accepts")
        for fault_name in ("native-silent", "native-error", "native-spawn-error"):
            o = sweep(fault_name, "basic/prints-a-greeting.sx")
            check(o.kind == "false_reject", f"the native sweep cannot retry {fault_name} as an LLVM restriction")
        o = sweep("native-and-llvm-reject", "basic/prints-a-greeting.sx")
        check(o.kind == "uncovered_restriction", "the sweep fails on a native restriction that the LLVM backend does not build")
        o = sweep("none", "diagnostics/refuses-a-string-for-an-integer.sx")
        check(o.kind == "reject", "the sweep counts a source that both compilers reject")
        o = sweep("none", "cimport/links-two-definitions-of-one-c-symbol.sx")
        check(o.kind == "reject", "both compilers report the expected error after ir-bin")
        o = sweep("reject-valid", "cimport/links-two-definitions-of-one-c-symbol.sx")
        check(o.kind == "reject", "the reference can report a source error at a later stage than sx-boot")
        o = sweep("native-spawn-error", "cimport/links-two-definitions-of-one-c-symbol.sx")
        check(o.kind == "false_reject", "a driver failure does not establish a late rejection")
        o = sweep("native-reject", "cimport/links-two-definitions-of-one-c-symbol.sx")
        check(o.kind == "reject", "the LLVM retry must confirm the expected link error")
        o = sweep("native-reject", "diagnostics/reads-the-host-cpu-whole.sx")
        check(o.kind == "reject",
              "a source that the reference build accepts and both ir-bin frontends reject is a rejection of both compilers")
        o = sweep("native-reject", "basic/runs-on-another-host-only.sx")
        check(o.kind == "skip" and o.detail == "windows-host only", "the sweep skips a host-gated example with its reason")
        o = sweep("none", "basic/runs-on-another-host-only.sx")
        check(o.kind == "skip" and o.detail == "windows-host only" and not o.runs,
              "the sweep skips a host-gated example that the native backend builds")
        o = sweep("none", "basic/is-compiled-and-not-run.sx")
        check(o.kind == "skip" and o.detail.startswith("compile_only"), "the sweep does not run a compile_only example")
        o = sweep("reject-valid", "basic/is-compiled-and-not-run.sx")
        check(o.kind == "false_reject", "the sweep fails on a false rejection of a compile_only example")
        o = sweep("native-reject", "basic/is-compiled-and-not-run.sx")
        check(o.kind == "restricted" and not o.runs and "lowers it" in o.detail,
              "a native restriction of a compile_only example has the LLVM backend as its coverage")
        o = sweep("native-and-llvm-reject", "basic/is-compiled-and-not-run.sx")
        check(o.kind == "uncovered_restriction",
              "the sweep fails on a native restriction of a compile_only example that the LLVM backend does not lower")

        # With host_os "linux", the reference builds each program of these checks for the host, and it runs here.
        spin = "runs-for-ever-without-safety-checks"
        spin_key = f"basic__{spin}"
        spin_exp = os.path.join(examples_dir, "basic", "expected", spin)
        spin_src = os.path.relpath(os.path.join(examples_dir, "basic", spin + ".sx"), ROOT)
        spin_exe = os.path.join(tools.elf_dir, f"{spin_key}.{tools.arch}")
        here = SweepTools(args.reference, boot, tools.arch, "linux", tools.elf_dir, tools.oracle_dir, cwd=mirror,
                          env=dict(os.environ, TMPDIR=os.path.join(mirror, ".tmp"), SX_STDLIB_PATH=os.path.join(mirror, "library")),
                          run_timeout=30.0, reference_run_timeout=30.0, retry_timeout=30.0)
        hasty = dataclasses.replace(here, run_timeout=1.0, reference_run_timeout=1.0, retry_timeout=1.0)
        patient = dataclasses.replace(hasty, retry_timeout=30.0)
        built = here.run([args.reference, "build", spin_src, "-o", spin_exe])
        try:
            ran = hasty.run_programs({spin_key: spin_exe})
        except RuntimeError as e:
            ran = {spin_key: ProgramRun(0, str(e).encode(), 0.0)}
        check(built.returncode == 0 and ran[spin_key].rc is None and ran[spin_key].out == b"",
              "the sweep gives no exit code to a program that runs past the timeout")
        o = SweepOutcome("accept", "basic", spin, src=spin_src, exp_rc=int(read_text(spin_exp + ".exit")),
                         exp_out=read_text(spin_exp + ".stdout") or "", runs=True, flags=["--opt", "default"])
        v = sweep_verdict(hasty, o, ran[spin_key])
        check(v.kind == "incomplete" and "run again with a limit of 1 s: boot_rc=timeout" in (v.retry or "")
              and "prod_rc=timeout" in v.retry,
              "a program that runs past the retry limit, as the reference program does, is an incomplete check")
        v = sweep_verdict(hasty, dataclasses.replace(o, flags=program_flags({})), ran[spin_key])
        check(v.kind == "incomplete" and o.exp_rc == 128 + signal.SIGABRT
              and f"prod_rc=signal {signal.SIGABRT} in " in (v.retry or ""),
              "a program that runs past the retry limit is an incomplete check, though the reference program "
              "that the flags of the example build ends by the expected signal")

        def fixture(name, exp_rc, exp_out):
            src = os.path.relpath(os.path.join(FIXTURES, name + ".sx"), ROOT)
            exe = os.path.join(tools.elf_dir, f"fixture__{name}.{tools.arch}")
            built = here.run([args.reference, "build", src, "-o", exe])
            check(built.returncode == 0, f"the reference builds the fixture {name}")
            return SweepOutcome("accept", "fixture", name, src=src, exp_rc=exp_rc, exp_out=exp_out, runs=True), exe

        slow, slow_exe = fixture("ends-after-three-seconds", 0, "ended after three seconds\n")
        first = patient.run_programs({"slow": slow_exe})["slow"]
        v = sweep_verdict(patient, slow, first)
        check(first.rc is None and v.kind == "match"
              and (v.retry or "").startswith("first pass: boot_rc=timeout with a limit of 1 s, prod_rc=timeout")
              and "run again with a limit of 30 s: boot_rc=0 in " in v.retry,
              "a program that runs past its first limit runs again on both compilers, and the retry result is its result")

        reader = "reads-a-file-of-the-checkout"
        reader_exe = os.path.join(tools.elf_dir, f"{reader}.{tools.arch}")
        built = here.run([args.reference, "build", os.path.relpath(os.path.join(FIXTURES, reader + ".sx"), ROOT), "-o", reader_exe])
        ran = here.run_programs({reader: reader_exe})
        check(built.returncode == 0 and (ran[reader].rc, ran[reader].out) == (0, b"read a file of the checkout\n"),
              "the sweep runs each program in the checkout, where it reads a file by its path from the checkout root")

        shutil.copy(reader_exe, slow_exe)
        v = sweep_verdict(patient, slow, ran[reader])
        check(v.kind == "mismatch" and (v.retry or "").startswith("first pass: boot_rc=0 with a limit of 1 s, prod_rc=timeout")
              and v.text.startswith("boot_rc=0 prod_rc=0 boot_out='read a file of the checkout\\n' prod_out='ended after three seconds\\n'"),
              "when the reference program alone runs past its first limit, both programs run again and their results differ")

        abort, abort_exe = fixture("ends-by-the-abort-signal", 0, "")
        got = here.run_programs({"abort": abort_exe})["abort"]
        v = sweep_verdict(here, abort, got)
        check(got.signal == signal.SIGABRT and v.kind == "signal" and v.text.startswith(f"signal {signal.SIGABRT} ends"),
              "a signal that ends the program of each compiler and that the expected files do not hold is a signal verdict")
        v = sweep_verdict(here, dataclasses.replace(abort, exp_rc=128 + signal.SIGABRT), got)
        check(v.kind == "match", "a signal that the expected files and the reference hold is a match")
        exited = got._replace(signal=None)
        v = sweep_verdict(here, dataclasses.replace(abort, exp_rc=exited.rc), exited)
        check(v.kind == "mismatch", "a normal exit with the same numeric status as a signal is a mismatch")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    print(f"selfhost_corpus_parity self-test: {'FAIL' if failures else 'OK'} ({len(failures)} failures)",
          file=sys.stderr if failures else sys.stdout)
    return not failures


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--reference", help="the Zig reference compiler (default: $SX_BIN, else zig-out/bin/sx)")
    mode.add_argument("--candidate-only", action="store_true",
                      help="require --candidate and check it directly against all eligible snapshots, including .ir and ir_expect")
    ap.add_argument("--candidate", help="the sx-boot to check (default: build compiler/driver/main.sx with the reference)")
    ap.add_argument("--examples", default=os.path.join(ROOT, "examples"), help="the corpus root (default: examples/)")
    ap.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 4) - 2))
    ap.add_argument("--timeout", type=float, default=180.0, help="seconds per compile and per program run")
    ap.add_argument("--filter", action="append", default=[],
                    help="a glob or substring of the repo-relative example path (repeatable): the run gives no corpus verdict")
    ap.add_argument("--report", help="write the result of each example to this JSON file")
    ap.add_argument("--keep-scratch", action="store_true")
    ap.add_argument("--self-test", action="store_true", help="check the tool on the fixtures in tests/fixtures/selfhost_corpus_parity")
    args = ap.parse_args()

    if args.candidate_only:
        if not args.candidate or args.self_test:
            ap.error("--candidate-only requires --candidate and excludes --self-test")
        if not (os.path.isfile(args.candidate) and os.access(args.candidate, os.X_OK)):
            ap.error(f"the candidate is not an executable file: {args.candidate}")
    else:
        if args.reference is None:
            args.reference = os.environ.get("SX_BIN") or os.path.join(ROOT, "zig-out", "bin", "sx")
        if not (os.path.isfile(args.reference) and os.access(args.reference, os.X_OK)):
            raise SystemExit(f"selfhost_corpus_parity: the reference is not an executable file: {args.reference}")
        args.reference = os.path.abspath(args.reference)
    if args.self_test:
        return 0 if self_test(args) else 1
    candidate = os.path.abspath(args.candidate) if args.candidate else None
    examples_dir = os.path.abspath(args.examples)
    if os.path.relpath(examples_dir, ROOT).startswith(".."):
        raise SystemExit("selfhost_corpus_parity: --examples must be inside the checkout")
    clean, _ = compare(args, examples_dir, args.filter, candidate, args.report)
    return 0 if clean else 1


if __name__ == "__main__":
    sys.exit(main())
