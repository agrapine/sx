#!/bin/bash
# Guards a build-output invariant: a passing `zig build test` prints the
# progress lines of the example sweep and nothing else.
#
# The Zig 0.16 build runner prints a step tree and `failed command: <cmd>` for a
# test binary that writes to stderr, even when every test passes and the build
# exits 0. Automated verifiers grep build output for failure words, so an
# unconditional `std.debug.print` in any `*.test.zig` turns every green build into
# a false failure. Test-time prints stay behind an env gate.
#
# The example sweep runs as the `corpus` executable, whose run inherits stdio. It
# prints `[corpus-run] examples: <done>/<total> done` at each twentieth of the
# examples, the last line at <total>/<total>. On a pipe the build runner prints
# nothing until it ends, so these lines keep a runner that kills a silent
# command from killing `zig build test`.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR" || exit 1

out="$(zig build test 2>&1)"
code=$?

if [ $code -ne 0 ]; then
    echo "FAIL: 'zig build test' exited $code"
    echo "$out"
    exit 1
fi

progress='^\[corpus-run\] examples: ([0-9]+)/([0-9]+) done$'
other="$(grep -Ev "$progress" <<<"$out")"
last="$(tail -n 1 <<<"$out")"

if [ -n "$other" ]; then
    echo "FAIL: 'zig build test' passed but wrote lines other than the sweep's progress:"
    echo "--- begin build output ---"
    echo "$out"
    echo "--- end build output ---"
    exit 1
fi

if ! [[ "$last" =~ $progress ]] || [ "${BASH_REMATCH[1]}" != "${BASH_REMATCH[2]}" ]; then
    echo "FAIL: 'zig build test' passed but its last line is not the sweep's last progress line:"
    echo "--- begin build output ---"
    echo "$out"
    echo "--- end build output ---"
    exit 1
fi

echo "PASS: 'zig build test' prints only the sweep's progress on success"
exit 0
