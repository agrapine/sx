#!/usr/bin/env python3
"""Stand-in for SX in the corpus harness self-test.

The copy installed as sx in the test mirror injects SX_FAULT. The original
script supplies the expected behavior for native versus LLVM sweep checks.
SX_FAULT_SHELL names the shell of the programs that it builds.
"""

import os
import platform
import signal
import sys
import time
from pathlib import Path

FAULT = os.environ.get("SX_FAULT", "none") if Path(__file__).name == "sx" else "none"
TARGET = os.environ.get("SX_FAULT_FIXTURE", "prints-a-greeting")

args = sys.argv[1:]
command = args[0] if args else ""
compile_only = "--compile-only" in args
source = next((a for a in args if a.endswith(".sx")), "")
fixture = os.path.basename(source)[: -len(".sx")]
llvm = "--backend" in args
expected = Path(source).parent / "expected" / (fixture + ".stderr")
# Like sx-boot on a Linux host: `run` without a target uses the native backend.
native = command == "build-native" or (command == "run" and not llvm and "--target" not in args)


def leave(code, out="", err=""):
    sys.stdout.write(out)
    sys.stderr.write(err)
    sys.stdout.flush()
    sys.stderr.flush()
    os._exit(code)


if FAULT == "reject-all" and source:
    leave(1, err=f"error: injected rejection of {source}\n")
if FAULT == "reject-valid" and fixture == TARGET:
    leave(1, err="error: injected rejection of a valid program\n")
if FAULT == "accept-invalid" and fixture == "refuses-a-string-for-an-integer":
    if command == "build":
        out = args[args.index("-o") + 1]
        with open(out, "w") as f:
            f.write("#!/bin/sh\nexit 1\n")
        os.chmod(out, 0o755)
        leave(0)
    if compile_only:
        leave(0)
    with open(expected) as f:
        leave(1, err=f.read())
if FAULT == "reject-nonzero-exit" and fixture == "exits-with-three":
    leave(3, out="failing with three\n")
if FAULT == "wrong-diagnostic" and fixture == "refuses-a-string-for-an-integer":
    leave(1, err="error: an injected diagnostic\n")
if FAULT == "reformat-diagnostic" and fixture == "refuses-a-string-for-an-integer":
    with open(expected) as f:
        leave(1, err=f"{source}:2:15: {f.readline()}")
if FAULT == "program-signal" and command == "run" and not compile_only and fixture == "prints-a-greeting":
    leave(139, out="hello\n")
if FAULT == "wrong-output" and command == "run" and not compile_only:
    if fixture == "prints-a-greeting":
        leave(0, out="hello, other\n")
    if fixture == "exits-with-three":
        leave(4, out="failing with three\n")
if FAULT == "no-output-file" and command == "build" and fixture == "builds-an-executable":
    leave(0, err="compiled: nothing\n")
if FAULT == "unstartable-output" and command == "build" and fixture == "builds-an-executable":
    out = args[args.index("-o") + 1]
    with open(out, "w") as f:
        f.write("not a program\n")
    os.chmod(out, 0o755)
    leave(0)
if FAULT == "crash" and fixture == "prints-a-greeting":
    os.kill(os.getpid(), signal.SIGKILL)
if FAULT == "panic" and fixture == "prints-a-greeting":
    leave(1, err="panic: injected\n")
if FAULT == "hang" and fixture == "prints-a-greeting":
    time.sleep(3600)
if fixture == TARGET and native:
    if FAULT in ("native-va-start", "native-jni-msg-send"):
        opcode = FAULT[len("native-"):].replace("-", "_")
        leave(1, err=f"sx-boot: unsupported opcode: {opcode}\n")
    if FAULT == "native-error":
        leave(1, err="error: injected type error\n")
    if FAULT == "native-silent":
        leave(1)
    if FAULT == "native-spawn-error":
        leave(1, err="sx-boot: failed to spawn compiled executable\n")
if fixture == TARGET and FAULT == "native-bad-run" and not llvm:
    if native and not compile_only:
        leave(3, out="wrong answer\n")
    if command == "build":
        leave(1, err="sx-boot: unsupported builtin: injected\n")
if FAULT in ("native-reject", "native-and-llvm-reject") and fixture == TARGET:
    if native:
        leave(1, err="sx-boot: native backend does not support an injected feature; use --backend llvm\n")
    if FAULT == "native-and-llvm-reject" and command in ("build", "ir", "run"):
        leave(1, err=f"sx-boot: {source}:1:1: error: injected rejection of the LLVM backend\n")
if FAULT == "native-wrong-output" and fixture == TARGET and native and command == "run" and not compile_only:
    leave(0, out="hello, miscompiled\n")
if FAULT == "native-signal-build-rejects" and fixture == TARGET:
    if native and command == "run" and not compile_only:
        os.kill(os.getpid(), signal.SIGKILL)
    if command == "build" and not llvm:
        leave(1, err="sx-boot: native backend does not support an injected feature; use --backend llvm\n")
if FAULT == "build-hang" and fixture == "exits-with-three" and command == "build":
    time.sleep(3600)
if command == "ir":
    if FAULT == "ir-empty":
        leave(0)
    if FAULT == "ir-forbidden-only":
        leave(0, out="@injected.forbidden\n")
    target = args[args.index("--target") + 1] if "--target" in args else f"{platform.machine()}-unknown-{sys.platform}"
    name = "entry" if FAULT == "ir-lacks-expected" else "main"
    module = f'target triple = "{target}"\ndefine i32 @{name}() {{ ret i32 0 }}\n'
    if FAULT == "ir-invalid":
        module += "this line is not LLVM\n"
    leave(0, out=module)

if (fixture == "refuses-a-string-for-an-integer"
        or (fixture == "reads-the-host-cpu-whole" and command != "build")
        or (fixture == "links-two-definitions-of-one-c-symbol" and not compile_only and command != "ir-bin")):
    leave(1, err=expected.read_text())
if compile_only or command == "ir-bin":
    leave(0)

if command == "run":
    if fixture == "prints-a-greeting":
        leave(0, out="hello\n")
    if fixture == "exits-with-three":
        leave(3, out="failing with three\n")
    if fixture == "runs-for-ever-without-safety-checks":
        leave(128 + signal.SIGABRT, err=expected.read_text())
    raise ValueError(f"unhandled run fixture: {fixture}")

if command in ("build", "build-native"):
    program = "exit 0"
    if fixture == "builds-an-executable":
        program = "echo built ahead of time"
    elif fixture == "runs-for-ever-without-safety-checks":
        program = "kill -ABRT $$" if "--opt" in args and args[args.index("--opt") + 1] == "0" else "exec sleep 60"
    elif fixture == "ends-after-three-seconds":
        program = "sleep 3\necho ended after three seconds"
    elif fixture == "ends-by-the-abort-signal":
        program = "kill -ABRT $$"
    elif fixture == "reads-a-file-of-the-checkout":
        program = "test -s tests/fixtures/selfhost_corpus_parity/reads-a-file-of-the-checkout.sx && echo read a file of the checkout"
    elif fixture == "writes-a-file-in-its-working-directory":
        program = "printf written > sx-sweep-written && echo wrote a file"
    out = Path(args[args.index("-o") + 1])
    out.write_text(f"#!{os.environ['SX_FAULT_SHELL']}\n{program}\n")
    out.chmod(0o755)
    leave(0)

raise ValueError(f"unhandled compiler command: {args}")
