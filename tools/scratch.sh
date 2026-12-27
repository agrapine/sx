#!/bin/bash
# Compare the output and exit status of sx run with the built executable.
#   tools/scratch.sh < example.sx
set -eu
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SX=${SX_BIN:-"$ROOT/bin/sx"}
export SX_STDLIB_PATH="$ROOT/library"
work=$(mktemp -d "${TMPDIR:-/tmp}/sx-scratch.XXXXXX")
trap 'rm -rf "$work"' EXIT
cat > "$work/snippet.sx"

run_status=0
"$SX" run "$work/snippet.sx" > "$work/run.log" 2>&1 || run_status=$?
"$SX" build "$work/snippet.sx" -o "$work/snippet"
build_status=0
"$work/snippet" > "$work/build.log" 2>&1 || build_status=$?

echo "sx run exited with $run_status"
cat "$work/run.log"
echo "The built executable exited with $build_status"
cat "$work/build.log"
diff -u "$work/run.log" "$work/build.log"
test "$run_status" -eq "$build_status"
