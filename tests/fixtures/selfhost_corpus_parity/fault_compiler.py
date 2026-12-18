#!/usr/bin/env python3
"""A candidate compiler for the self-test of tests/selfhost_corpus_parity.py.

It runs the compiler at $SX_FAULT_REFERENCE with the same arguments, except
where the fault that $SX_FAULT names changes the result for one fixture. A
native fault changes the fixture that $SX_FAULT_FIXTURE names.

The reference has no backend choice: `--backend llvm` is dropped, and
`build-native` and `ir-bin --arch` become a build and an ir-bin for Linux.
"""

import os
import signal
import sys
import time

FAULT = os.environ.get("SX_FAULT", "none")
REFERENCE = os.environ["SX_FAULT_REFERENCE"]
TARGET = os.environ.get("SX_FAULT_FIXTURE", "prints-a-greeting")
# The working directory is the root of a checkout mirror.
EXPECTED_STDERR = "tests/fixtures/selfhost_corpus_parity/examples/diagnostics/expected/refuses-a-string-for-an-integer.stderr"

args = sys.argv[1:]
command = args[0] if args else ""
compile_only = "--compile-only" in args
source = next((a for a in args if a.endswith(".sx")), "")
fixture = os.path.basename(source)[: -len(".sx")]
llvm = "--backend" in args
if llvm:
    at = args.index("--backend")
    del args[at : at + 2]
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
    with open(EXPECTED_STDERR) as f:
        leave(1, err=f.read())
if FAULT == "reject-nonzero-exit" and fixture == "exits-with-three":
    leave(3, out="failing with three\n")
if FAULT == "wrong-diagnostic" and fixture == "refuses-a-string-for-an-integer":
    leave(1, err="error: an injected diagnostic\n")
if FAULT == "reformat-diagnostic" and fixture == "refuses-a-string-for-an-integer":
    with open(EXPECTED_STDERR) as f:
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
    os.kill(os.getpid(), signal.SIGSEGV)
if FAULT == "panic" and fixture == "prints-a-greeting":
    leave(1, err="panic: injected\n")
if FAULT == "hang" and fixture == "prints-a-greeting":
    time.sleep(3600)
if FAULT in ("native-reject", "native-and-llvm-reject") and fixture == TARGET:
    if native:
        leave(1, err="sx-boot: native backend does not support an injected feature; use --backend llvm\n")
    if FAULT == "native-and-llvm-reject" and command in ("build", "ir", "run"):
        leave(1, err=f"sx-boot: {source}:1:1: error: injected rejection of the LLVM backend\n")
if FAULT == "native-wrong-output" and fixture == TARGET and native and command == "run" and not compile_only:
    leave(0, out="hello, miscompiled\n")

if command in ("build-native", "ir-bin") and "--arch" in args:
    at = args.index("--arch")
    cpu = "aarch64" if args[at + 1] == "arm64" else args[at + 1]
    del args[at : at + 2]
    if command == "build-native":
        args = ["build", "--target", f"{cpu}-linux-gnu", "--self-contained"] + args[1:]
    else:
        args = ["ir-bin", "--target", f"{cpu}-linux"] + args[1:]

os.execv(REFERENCE, [REFERENCE] + args)
