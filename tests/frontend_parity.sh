#!/bin/bash
# Parity and determinism gate for the self-hosted SX frontend (`compiler/frontend/`).
#
# Usage:
#   SX_BIN=/path/to/sx bash tests/frontend_parity.sh
#
# Runs boot_lint on compiler/frontend/*.sx, compiles sx-parse, parses all
# library/**/*.sx and compiler/**/*.sx files, checks 100% parse parity against
# production sx on all examples/*/*.sx files, and verifies --dump-ast
# determinism on representative complex files.

set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SX_BIN="${SX_BIN:-${SX:-$ROOT/bin/sx}}"
if [ ! -f "$SX_BIN" ] || [ ! -x "$SX_BIN" ]; then
    echo "frontend_parity: SX_BIN is not an executable file: $SX_BIN" >&2
    exit 2
fi

tmp_base="${TMPDIR:-/tmp}"
work="$(mktemp -d "${tmp_base%/}/sx-frontend-parity.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# 1. Lint compiler/frontend/*.sx in SX-Boot mode.
"$SX_BIN" build --opt 2 compiler/boot_lint.sx -o "$work/boot_lint" >/dev/null
"$work/boot_lint" compiler/frontend/*.sx
frontend_count=$(find compiler/frontend -maxdepth 1 -name '*.sx' | wc -l | tr -d ' ')
echo "frontend_parity: boot_lint OK ($frontend_count files in compiler/frontend/)"

# 2. Build the self-hosted frontend CLI driver.
"$SX_BIN" build --opt 2 compiler/frontend/main.sx -o "$work/sx-parse" >/dev/null
echo "frontend_parity: built sx-parse OK"

# 3. Parse all library/**/*.sx and compiler/**/*.sx (must achieve 100% pass).
find library -name '*.sx' ! -type d | LC_ALL=C sort > "$work/library.list"
find compiler -name '*.sx' ! -type d | LC_ALL=C sort > "$work/compiler.list"
cat "$work/library.list" "$work/compiler.list" > "$work/core.list"

lib_total=$(wc -l < "$work/library.list" | tr -d ' ')
comp_total=$(wc -l < "$work/compiler.list" | tr -d ' ')
core_total=$(wc -l < "$work/core.list" | tr -d ' ')

"$work/sx-parse" --batch < "$work/core.list" > "$work/core.out"
core_ok=$(grep -c '^OK ' "$work/core.out" || true)
core_err=$(grep -c '^ERR ' "$work/core.out" || true)
if [ "$core_err" -ne 0 ] || [ "$core_ok" -ne "$core_total" ]; then
    echo "frontend_parity: FAIL library/compiler parse ($core_ok/$core_total OK, $core_err ERR)" >&2
    grep '^ERR ' "$work/core.out" >&2 || true
    exit 1
fi
echo "frontend_parity: library ($lib_total) + compiler ($comp_total) = $core_ok/$core_total OK (0 failures)"

# 4. Parse all examples/*/*.sx and verify exact parity against production sx.
find examples -mindepth 2 -maxdepth 2 -name '*.sx' ! -type d | LC_ALL=C sort > "$work/examples.list"

python3 - "$SX_BIN" "$work/sx-parse" "$work/examples.list" "$work" <<'PY'
import os
import re
import subprocess
import sys
import threading
import time

sx_bin, sx_parse, list_path, work_dir = sys.argv[1:5]
with open(list_path, "r") as f:
    examples = [line.rstrip("\n") for line in f if line.strip()]

# Run sx-parse --batch across all examples.
t0 = time.monotonic()
sp = subprocess.run(
    [sx_parse, "--batch"],
    input="\n".join(examples) + "\n",
    text=True,
    capture_output=True,
    check=True,
)
sp_elapsed = time.monotonic() - t0

sp_res = {}
for line in sp.stdout.splitlines():
    if line.startswith("OK "):
        sp_res[line[3:]] = ("OK", "", "")
    elif line.startswith("ERR "):
        rest = line[4:]
        path, diag = rest.split(": ", 1)
        loc, msg = diag.split(": ", 1)
        sp_res[path] = ("ERR", loc, msg)

if len(sp_res) != len(examples):
    print(f"frontend_parity: sx-parse output count {len(sp_res)} != {len(examples)}", file=sys.stderr)
    sys.exit(1)

# Production sx parser oracle via top-level `}\n` probe in parallel --batch workers.
# A syntactically valid file finishes parseRoot and reports "expected identifier at
# top level" at probe_line:1. A file ending in a valid top-level declaration without
# a trailing semicolon reports a parse error at probe_line:1 and is confirmed with
# `;\n}\n`. Any file that fails earlier in production sx is a genuine parse error.
jobs = max(1, min(8, os.cpu_count() or 4))

def run_sx_batch(paths):
    if not paths:
        return {}
    shards = [paths[i::jobs] for i in range(min(jobs, len(paths)))]
    out = {}
    errors = []
    lock = threading.Lock()

    def worker(shard):
        proc = subprocess.Popen(
            [sx_bin, "--batch"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        try:
            for p in shard:
                req = f"2\0ir-dump\0{p}\0".encode("utf-8")
                proc.stdin.write(req)
                proc.stdin.flush()
                header = proc.stdout.readline().decode("utf-8").strip()
                if not header:
                    raise RuntimeError(f"sx --batch worker closed before answering {p}")
                kind, code, out_len, err_len = header.split()
                _ = proc.stdout.read(int(out_len))
                err = proc.stdout.read(int(err_len)).decode("utf-8", errors="replace")
                with lock:
                    out[p] = (int(code) if kind == "exit" else -1, err)
        except Exception as exc:
            with lock:
                errors.append(exc)
        finally:
            proc.stdin.close()
            proc.wait()

    threads = [threading.Thread(target=worker, args=(s,)) for s in shards]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if errors:
        raise errors[0]
    return out

probe_dir = os.path.normpath(os.path.join(work_dir, "probes"))
os.makedirs(probe_dir, exist_ok=True)
probe1_map = {}
for idx, path in enumerate(examples):
    with open(path, "rb") as f:
        raw = f.read()
    line_count = raw.count(b"\n") + (0 if raw.endswith(b"\n") or len(raw) == 0 else 1)
    sep = b"" if (raw.endswith(b"\n") or len(raw) == 0) else b"\n"
    probe_line = line_count + 1
    pp = os.path.join(probe_dir, f"p1_{idx}.sx")
    with open(pp, "wb") as f:
        f.write(raw + sep + b"}\n")
    probe1_map[pp] = (path, probe_line, raw, sep, idx)

p1_results = run_sx_batch(sorted(probe1_map.keys()))

def err_at_line_col(err, line, col):
    m = re.search(r"--> .*:(\d+):(\d+)", err)
    return m is not None and int(m.group(1)) == line and int(m.group(2)) == col

probe2_map = {}
definitely_err = []
for pp, (orig, pline, raw, sep, idx) in probe1_map.items():
    _, err = p1_results[pp]
    if "expected identifier at top level" in err and err_at_line_col(err, pline, 1):
        continue
    if err_at_line_col(err, pline, 1) and "an '@intrinsic' declaration has no body" not in err:
        pp2 = os.path.join(probe_dir, f"p2_{idx}.sx")
        with open(pp2, "wb") as f:
            f.write(raw + sep + b";\n}\n")
        probe2_map[pp2] = (orig, pline + 1)
        continue
    definitely_err.append(orig)

if probe2_map:
    p2_results = run_sx_batch(sorted(probe2_map.keys()))
    for pp2, (orig, pline2) in probe2_map.items():
        _, err = p2_results[pp2]
        if "expected identifier at top level" in err and err_at_line_col(err, pline2, 1):
            continue
        definitely_err.append(orig)

# Fetch exact production line:col and message on the parse-error subset.
orig_results = run_sx_batch(sorted(definitely_err))
oracle_errs = {}
for orig in sorted(definitely_err):
    _, err = orig_results[orig]
    m = re.search(r"--> .*:(\d+:\d+)", err)
    loc = m.group(1) if m else ""
    first = err.splitlines()[0] if err else ""
    msg = first[len("error: "):] if first.startswith("error: ") else first
    oracle_errs[orig] = (loc, msg)

sp_errs = {p for p, (st, _, _) in sp_res.items() if st == "ERR"}
or_errs = set(oracle_errs.keys())

false_rej = sorted(sp_errs - or_errs)
false_acc = sorted(or_errs - sp_errs)
loc_diffs = []
msg_diffs = []
for p in sorted(sp_errs & or_errs):
    sp_loc = sp_res[p][1]
    sp_msg = sp_res[p][2]
    or_loc = oracle_errs[p][0]
    or_msg = oracle_errs[p][1]
    if not or_loc or sp_loc != or_loc:
        loc_diffs.append((p, sp_loc, or_loc or "<missing>"))
    if sp_msg != or_msg:
        msg_diffs.append((p, sp_msg, or_msg))

valid_count = len(examples) - len(or_errs)
err_count = len(or_errs)
print(
    f"frontend_parity: examples {len(examples)} total "
    f"({valid_count} valid OK, {err_count} parse-error ERR, "
    f"{len(false_rej)} false rejections, {len(false_acc)} false acceptances, "
    f"{len(loc_diffs)} location mismatches, {len(msg_diffs)} message mismatches) in {sp_elapsed:.3f}s"
)

if false_rej:
    print("FALSE REJECTIONS:", file=sys.stderr)
    for p in false_rej:
        print(f"  {p}: {sp_res[p][1]}: {sp_res[p][2]}", file=sys.stderr)
if false_acc:
    print("FALSE ACCEPTANCES:", file=sys.stderr)
    for p in false_acc:
        print(f"  {p}: {oracle_errs[p][0]}: {oracle_errs[p][1]}", file=sys.stderr)
if loc_diffs:
    print("LOCATION MISMATCHES:", file=sys.stderr)
    for p, sp_loc, or_loc in loc_diffs:
        print(f"  {p}: sx-parse={sp_loc} production={or_loc}", file=sys.stderr)
if msg_diffs:
    print("MESSAGE MISMATCHES:", file=sys.stderr)
    for p, sp_msg, or_msg in msg_diffs:
        print(f"  {p}:", file=sys.stderr)
        print(f"    sx-parse:   {sp_msg}", file=sys.stderr)
        print(f"    production: {or_msg}", file=sys.stderr)

if false_rej or false_acc or loc_diffs or msg_diffs:
    sys.exit(1)
PY

# 5. Verify --dump-ast determinism and CLI mode exit behavior.
for f in compiler/boot_lint.sx compiler/ir/sir.sx library/modules/std.sx; do
    "$work/sx-parse" --dump-ast "$f" > "$work/ast_a.txt"
    "$work/sx-parse" --dump-ast "$f" > "$work/ast_b.txt"
    if [ ! -s "$work/ast_a.txt" ] || ! cmp -s "$work/ast_a.txt" "$work/ast_b.txt"; then
        echo "frontend_parity: FAIL --dump-ast determinism on $f" >&2
        exit 1
    fi
    bytes=$(wc -c < "$work/ast_a.txt" | tr -d ' ')
    echo "frontend_parity: --dump-ast deterministic OK ($f, $bytes bytes)"
done

"$work/sx-parse" --check compiler/boot_lint.sx compiler/ir/sir.sx library/modules/std.sx
"$work/sx-parse" --dump-tokens compiler/boot_lint.sx > "$work/tokens.txt"
if [ ! -s "$work/tokens.txt" ]; then
    echo "frontend_parity: FAIL --dump-tokens produced empty output" >&2
    exit 1
fi
if "$work/sx-parse" --check examples/diagnostics/1287-diagnostics-named-aggregate-separator-dot.sx >/dev/null 2>&1; then
    echo "frontend_parity: FAIL --check accepted syntax error file" >&2
    exit 1
fi
echo "frontend_parity: CLI modes (--check, --dump-tokens, --dump-ast, --batch) OK"
echo "frontend_parity: ALL CHECKS PASSED"
