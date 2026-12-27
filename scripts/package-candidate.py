#!/usr/bin/env python3
"""Package one verified self-hosted compiler for a local test.

Use the revision and compiler SHA-256 from the same verification run. A new
revision or compiler requires a new run before release. Packaging uses Python
3 and checks Git when run in a checkout. The smoke tests inspect dependencies
with otool or readelf. The installed compiler uses the host C and LLVM tools.
The optional --self-contained link also requires a Zig executable.
"""

import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tarfile
import tempfile

import no_crash_reports


ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    with path.open("rb") as stream:
        h = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def pack(archive, compiler):
    files = {"bin/sx": compiler}
    for path in [ROOT / "LICENSE", ROOT / "THIRD_PARTY_NOTICES.md", *sorted((ROOT / "library").rglob("*"))]:
        if path.is_file():
            files[path.relative_to(ROOT).as_posix()] = path

    with gzip.GzipFile(filename="", fileobj=archive, mode="wb", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w") as tar:
            for name, path in files.items():
                info = tarfile.TarInfo(name)
                info.mode = 0o755 if name == "bin/sx" else 0o644
                with path.open("rb") as stream:
                    info.size = os.fstat(stream.fileno()).st_size
                    tar.addfile(info, stream)
    return files


def check_lsp(run, source, library):
    text = source.read_text()
    document = {"uri": source.as_uri()}
    position = {"line": 1, "character": text.splitlines()[1].index("print")}
    requests = [
        {"id": 1, "method": "initialize", "params": {"processId": None, "rootUri": None, "capabilities": {}}},
        {"method": "initialized", "params": {}},
        {"method": "textDocument/didOpen", "params": {
            "textDocument": {**document, "languageId": "sx", "version": 1, "text": text}}},
        {"id": 3, "method": "textDocument/definition", "params": {"textDocument": document, "position": position}},
        {"id": 2, "method": "shutdown"},
        {"method": "exit"},
    ]
    data = b""
    for request in requests:
        body = json.dumps({"jsonrpc": "2.0", **request}).encode()
        data += f"Content-Length: {len(body)}\r\n\r\n".encode() + body
    output = run("sx", "lsp", stdin=data).stdout
    answers, diagnostics = {}, []
    while output:
        head, output = output.split(b"\r\n\r\n", 1)
        size = int(re.search(rb"(?i)Content-Length:\s*(\d+)", head)[1])
        message = json.loads(output[:size])
        output = output[size:]
        if "id" in message:
            answers[message["id"]] = message["result"]
        elif message.get("method") == "textDocument/publishDiagnostics":
            diagnostics.append(message["params"]["diagnostics"])
    require(diagnostics == [[]], f"LSP diagnostics for hello.sx: {diagnostics}")
    require(answers[3] and answers[3]["uri"].startswith(library.as_uri() + "/"),
            f"print resolved outside the installed library: {answers[3]}")
    require("capabilities" in answers[1] and answers[2] is None, "LSP initialization or shutdown failed")


def smoke(work, install, report):
    tools = work / "tools"
    tools.mkdir()
    # Restrict the search path even on a host with a system-wide Zig.
    for name in "cc c++ gcc g++ as ar ld ld.lld xcrun clang clang++ clang-22 opt opt-22".split():
        found = shutil.which(name, path=os.defpath)
        if found:
            (tools / name).symlink_to(found)
    env = {"HOME": str(work), "TMPDIR": str(work), "PATH": f"{install}/bin:{tools}"}
    for key, name in [("CLANG", "clang"), ("LLVM_OPT", "opt")]:
        exe = shutil.which(f"{name}-22", path=os.defpath) or shutil.which(name, path=os.defpath)
        if exe:
            env[key] = exe
    report["environment"] = env
    report["host_tools"] = {p.name: str(p.resolve()) for p in tools.iterdir()}
    require(shutil.which("sx", path=env["PATH"]) == str(install / "bin/sx"), "wrong sx on PATH")
    require(not shutil.which("zig", path=env["PATH"]), "found Zig on PATH")
    for path in [install / "libexec/zig/zig", install.parent / "zig-bundle/zig", work / "library", install.parent / "library"]:
        require(not path.exists(), f"unexpected tool or library at {path}")

    def run(*cmd, stdin=None, expect=0):
        proc = subprocess.run(cmd, input=stdin, capture_output=True, cwd=work, env=env, timeout=120)
        out, err = proc.stdout.decode(), proc.stderr.decode()
        report["checks"].append({"command": cmd, "exit": proc.returncode, "stdout": out, "stderr": err})
        require(proc.returncode == expect, f"{' '.join(cmd)} exited {proc.returncode}\n{out}{err}")
        return proc

    def dependencies(path):
        cmd = ["/usr/bin/otool", "-L"] if platform.system() == "Darwin" else ["/usr/bin/readelf", "-d"]
        entries = run(*cmd, str(path)).stdout.decode()
        report.setdefault("runtime_dependencies", {})[path.name] = entries

    def answer(*cmd, expected=b"42\n"):
        proc = run(*cmd)
        require(proc.stdout == expected, f"{' '.join(cmd)} printed {proc.stdout!r}")

    identity = run("sx", "--version").stdout.decode().strip()
    require(re.fullmatch(r"sx [0-9]+\.[0-9]+\.[0-9]+ build [0-9]+", identity), f"unexpected SX version {identity}")
    report["identity"] = identity
    dependencies(install / "bin/sx")
    if "CLANG" in env:
        run(env["CLANG"], "--version")
    (work / "hello.sx").write_text('@import "modules/std.sx";\nmain :: () { print("hello from release\\n"); }\n')
    hello = b"hello from release\n"
    ir = run("sx", "ir", "hello.sx")
    require(b"@main(" in ir.stdout, "IR has no main")
    alias = tools / "sx-link"
    alias.symlink_to(install / "bin/sx")
    run(str(alias), "ir", "hello.sx")
    answer("sx", "run", "hello.sx", expected=hello)
    run("sx", "build", "hello.sx", "-o", "hello")
    answer("./hello", expected=hello)
    dependencies(work / "hello")
    run("sx", "build", "--backend", "llvm", "--cpu", "native", "hello.sx", "-o", "native")
    answer("./native", expected=hello)
    run("sx", "asm", "hello.sx", "-o", "hello.s")
    require("main" in (work / "hello.s").read_text(), "assembly has no main")
    (work / "probe.test.sx").write_text('''@import "modules/std.sx";
@import "modules/std/test.sx";
@test("a sum") { try test.expectEqual(19 + 23, 42); }
''')
    test = run("sx", "test", "probe.test.sx")
    require(b"1 passed" in test.stdout + test.stderr, "the smoke test did not run")
    check_lsp(run, work / "hello.sx", install / "library")
    arch, machine = ("x86_64", 62) if platform.machine() in ("arm64", "aarch64") else ("arm64", 183)
    run("sx", "build-native", "--arch", arch, "hello.sx", "-o", "cross")
    with (work / "cross").open("rb") as binary:
        header = binary.read(20)
    require(header[:6] == b"\x7fELF\x02\x01" and int.from_bytes(header[18:20], "little") == machine,
            "cross-build did not emit the requested Linux ELF")

    (work / "probe.h").write_text("#include <stdint.h>\nint64_t add(int64_t, int64_t);\n")
    (work / "probe.c").write_text('#include "probe.h"\nint64_t add(int64_t a, int64_t b) { return a + b; }\n')
    (work / "c_probe.sx").write_text(r'''@import "modules/std.sx";
@import c { @include "probe.h"; @source "probe.c"; };
main :: () { print("{}\n", add(19, 23)); }
''')
    (work / "answer.cc").write_text('''#include <array>
#include <numeric>
extern "C" int sum(void) {
    std::array<int, 3> parts{20, 18, 4};
    return std::accumulate(parts.begin(), parts.end(), 0);
}
''')
    (work / "cpp_probe.sx").write_text(r'''@import "modules/std.sx";
lib :: @import c { @source "answer.cc"; };
sum :: () -> i32 @extern(lib);
main :: () { print("{}\n", sum()); }
''')
    for probe in ["c_probe.sx", "cpp_probe.sx"]:
        answer("sx", "run", "--backend", "llvm", probe)

    # The release smoke uses Zig for this link. A normal build above needs no Zig.
    link = run("sx", "build", "--self-contained", "hello.sx", "-o", "standalone", expect=1)
    require(b"no usable `zig`" in link.stderr, "unexpected --self-contained diagnostic")
    report["self_contained"] = "requires an external Zig linker"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", required=True, type=Path)
    parser.add_argument("--verified-sha256", required=True)
    parser.add_argument("--revision", required=True, help="full source SHA from the verification run")
    parser.add_argument("--out-dir", required=True, type=Path)
    args = parser.parse_args()
    require(re.fullmatch("[0-9a-f]{40}", args.revision), "expected a full source SHA")
    require(args.compiler.is_file(), f"missing compiler {args.compiler}")
    require(digest(args.compiler) == args.verified_sha256, "compiler differs from the verified input")
    if (ROOT / ".git").exists():
        head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        require(head == args.revision, "revision changed, verify the new compiler before packaging")
        changes = subprocess.check_output(["git", "status", "--porcelain", "--", "library", "compiler"], cwd=ROOT)
        require(not changes, "compiler or library changed since verification")

    system = platform.system().lower()
    require(system in ("darwin", "linux"), "the candidate supports Darwin and Linux")
    require(platform.machine() in ("arm64", "aarch64", "x86_64"), "unsupported host architecture")
    host = f"{system}-{platform.machine()}"
    args.out_dir.mkdir(parents=True, exist_ok=True)
    archive = args.out_dir / f"sx-candidate-{args.revision}-{host}.tar.gz"
    with archive.open("wb") as stream:
        files = pack(stream, args.compiler)
    checksum = digest(archive)
    Path(f"{archive}.sha256").write_text(f"{checksum}  {archive.name}\n")
    report = {"revision": args.revision, "host": host, "compiler_sha256": args.verified_sha256,
              "archive_sha256": checksum, "checks": [], "passed": False}
    try:
        with tempfile.TemporaryDirectory(prefix="sx-candidate-") as directory:
            tmp = Path(directory).resolve()
            work, install = tmp / "work", tmp / "install"
            work.mkdir()
            with tarfile.open(archive, "r:gz") as tar:
                tar.extractall(install)
            require(digest(install / "bin/sx") == args.verified_sha256, "installed compiler differs from verified input")
            require((install / "library/modules/std.sx").is_file(), "missing standard library")
            report["installed_files"] = {name: digest(install / name) for name in files}
            smoke(work, install, report)
        report["passed"] = True
    finally:
        Path(f"{archive}.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(f"{checksum}  {archive}")
    print(f"Smoke report in {archive}.json")
    print("Candidate checks passed. The --self-contained link needs an external Zig.")


if __name__ == "__main__":
    no_crash_reports.disable()
    main()
