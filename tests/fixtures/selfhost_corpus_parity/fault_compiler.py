#!/usr/bin/env python3
"""A candidate compiler for the self-test of tests/selfhost_corpus_parity.py.

It runs the compiler at $SX_FAULT_REFERENCE with the same arguments, except
where the fault that $SX_FAULT names changes the result for one fixture.
"""

import os
import signal
import sys
import time

FAULT = os.environ.get("SX_FAULT", "none")
REFERENCE = os.environ["SX_FAULT_REFERENCE"]
# The working directory is the root of a checkout mirror.
EXPECTED_STDERR = "tests/fixtures/selfhost_corpus_parity/examples/diagnostics/expected/refuses-a-string-for-an-integer.stderr"

args = sys.argv[1:]
command = args[0] if args else ""
compile_only = "--compile-only" in args
source = next((a for a in args if a.endswith(".sx")), "")
fixture = os.path.basename(source)[: -len(".sx")]


def leave(code, out="", err=""):
    sys.stdout.write(out)
    sys.stderr.write(err)
    sys.stdout.flush()
    sys.stderr.flush()
    os._exit(code)


if FAULT == "reject-all" and source:
    leave(1, err=f"error: injected rejection of {source}\n")
if FAULT == "reject-valid" and fixture == "prints-a-greeting":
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
if FAULT == "crash" and fixture == "prints-a-greeting":
    os.kill(os.getpid(), signal.SIGSEGV)
if FAULT == "panic" and fixture == "prints-a-greeting":
    leave(1, err="panic: injected\n")
if FAULT == "hang" and fixture == "prints-a-greeting":
    time.sleep(3600)

os.execv(REFERENCE, [REFERENCE] + args)
