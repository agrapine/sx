#!/bin/bash
# End-to-end CLI verification for `sx test`:
# - @test discovery, recursive vs --shallow, imported @test exclusion
# - comptime parity (stage = .comptime / .both) and comptime panic trapping
# - memory leak detection + checkLeaks = false opt-out
# - worker crash recovery (SIGABRT) and timeout enforcement
# - golden files (missing -> --update-goldens -> pass -> mismatch diff)
# - --list, --filter (substring + glob + repeatable), --exclude, --exact, path::pattern
# - --direct, --no-run -o, standalone binary execution, and non-test build pruning
# - --self-contained for another system
# - --flag over the packages of a directory
# - no macOS crash report of a test

set -uo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SX="${SX_BIN:-${SX:-$ROOT_DIR/bin/sx}}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sx-test-cli.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

mkdir -p "$TMP/sub"

cat > "$TMP/sub/dep.sx" << 'EOF'
@import "modules/std.sx";

depVal :: () -> i64 => 41;

@test("dep test must not run unless targeted") {
    try test.fail("untargeted dependency @test should not execute");
}
EOF

cat > "$TMP/app.sx" << 'EOF'
@import "modules/std.sx";
@import "sub/dep.sx";

privScope :: scope {
    private secret :: (x: i64) -> i64 => x + 1;

    @test("private scope test", stage = .both) {
        try test.expectEqual(secret(depVal()), 42);
    }
}

@test("host isTest", stage = .comptime) {
    try test.expect(@host.isTest);
    try test.expect(@comptime.active);
}

@test("static skip", skip = "not enabled") {
    try test.fail("should be skipped");
}

@test("dynamic skip") {
    try test.skip("runtime skip");
}

@test("leak opt out", checkLeaks = false) {
    _ = mem.alloc(context.allocator, u8, 16);
}

main :: () -> i32 {
    if @host.isTest { return 99; }
    print("prod-main-ok\n");
    return 0;
}
EOF

cat > "$TMP/golden.sx" << 'EOF'
@import "modules/std.sx";

main :: () {
    print("second-main\n");
}

@test("golden text and bytes") {
    try test.expectGolden("hello\nworld\n", "expected/hello.txt");
    raw : [3]u8 = .[0x01, 0x02, 0xFF];
    try test.expectGoldenBytes(raw[0..3], "expected/raw.bin");
}
EOF

cat > "$TMP/bad.sx" << 'EOF'
@import "modules/std.sx";

@test("bad assert") {
    try test.expectEqual(1, 2);
}

@test("bad leak") {
    _ = mem.alloc(context.allocator, u8, 64);
}

@test("bad crash") {
    @panic("boom");
}

@test("survives crash") {
    try test.expectEqual(2 + 2, 4);
}

@test("bad timeout") {
    _ = c.usleep(2_500_000);
}

@test("bad comptime panic", stage = .comptime) {
    @panic("ct boom");
}
EOF

# 1. Passing file with imported dep excluded
out=$("$SX" test --verbose "$TMP/app.sx" 2>&1) || fail "app.sx should pass: $out"
grep -q "4 passed (2 comptime, 2 runtime)" <<<"$out" || fail "unexpected app.sx summary: $out"
grep -q "2 skipped" <<<"$out" || fail "expected 2 skipped: $out"
grep -q "dep test" <<<"$out" && fail "imported dep test should not have run: $out"

# 2. Pure comptime fast-path
out=$("$SX" test --verbose "$TMP/app.sx" --filter "host isTest" 2>&1) || fail "comptime-only filter failed: $out"
grep -q "1 passed" <<<"$out" || fail "expected 1 passed for comptime-only: $out"
grep -q "(comptime)" <<<"$out" || fail "expected (comptime) tag: $out"

# 3. --list + --shallow vs recursive + multi-file main isolation
shallow_cnt=$("$SX" test --list --shallow "$TMP" | wc -l | tr -d ' ')
rec_cnt=$("$SX" test --list "$TMP" | wc -l | tr -d ' ')
[[ "$shallow_cnt" == "12" ]] || fail "expected 12 shallow tests, got $shallow_cnt"
[[ "$rec_cnt" == "13" ]] || fail "expected 13 recursive tests, got $rec_cnt"

# 4. path::pattern shorthand + --exact + --exclude
out=$("$SX" test --list "$TMP/app.sx::privScope::*" 2>&1) || fail "path::pattern failed: $out"
[[ "$(echo "$out" | wc -l | tr -d ' ')" == "1" ]] || fail "expected 1 match for glob: $out"

out=$("$SX" test --list "$TMP/app.sx" --filter "skip" --exclude "dynamic" 2>&1) || fail "exclude failed: $out"
grep -q "static skip" <<<"$out" || fail "expected static skip: $out"
grep -q "dynamic skip" <<<"$out" && fail "dynamic skip should be excluded: $out"

out=$("$SX" test --list "$TMP/app.sx" --exact --filter "dynamic skip" 2>&1) || fail "exact failed: $out"
[[ "$(echo "$out" | wc -l | tr -d ' ')" == "1" ]] || fail "expected 1 match for --exact: $out"

# 5. Goldens: missing -> update -> pass -> diff
if "$SX" test "$TMP/golden.sx" >/dev/null 2>&1; then
    fail "missing golden should fail"
fi
out=$("$SX" test --update-goldens "$TMP/golden.sx" 2>&1) || fail "update-goldens failed: $out"
grep -q "2 goldens updated" <<<"$out" || fail "expected 2 goldens updated: $out"
out=$("$SX" test "$TMP/golden.sx" 2>&1) || fail "golden pass check failed: $out"
printf 'hello\nCHANGED\n' > "$TMP/expected/hello.txt"
out=$("$SX" test "$TMP/golden.sx" 2>&1)
rc=$?
[[ $rc -ne 0 ]] || fail "golden mismatch should fail"
grep -q "CHANGED" <<<"$out" || fail "expected line diff in golden mismatch: $out"

# 6. Failures: assert, leak, crash + worker respawn, timeout, comptime panic
out=$("$SX" test --verbose --jobs 1 --timeout 1 "$TMP/bad.sx" 2>&1)
rc=$?
[[ $rc -ne 0 ]] || fail "bad.sx should exit non-zero"
grep -q "FAIL  \[comptime\] bad comptime panic" <<<"$out" || fail "expected comptime panic failure: $out"
grep -q "FAIL  bad assert" <<<"$out" || fail "expected bad assert failure: $out"
grep -q "LEAK  bad leak" <<<"$out" || fail "expected bad leak failure: $out"
grep -q "CRASH bad crash" <<<"$out" || fail "expected bad crash failure: $out"
grep -q "PASS  survives crash" <<<"$out" || fail "worker should respawn and pass survives crash: $out"
grep -q "TIME  bad timeout" <<<"$out" || fail "expected timeout failure: $out"
grep -q "1 passed · 5 failed" <<<"$out" || fail "unexpected failure summary: $out"

# 7. --direct and --no-run -o standalone binary
"$SX" test --direct "$TMP/app.sx" --filter "leak opt out" >/dev/null 2>&1 || fail "--direct failed"
"$SX" test --no-run -o "$TMP/runner_bin" "$TMP/app.sx" >/dev/null 2>&1 || fail "--no-run failed"
out=$("$TMP/runner_bin" --filter "private scope" 2>&1) || fail "standalone runner binary failed: $out"
grep -q "1 passed" <<<"$out" || fail "unexpected standalone output: $out"

# 8. Non-test build (`sx build`) prunes @test and sets @host.isTest == false
"$SX" build --opt 0 "$TMP/app.sx" -o "$TMP/app_prod" >/dev/null 2>&1 || fail "sx build on file with @test failed"
prod_out=$("$TMP/app_prod") || fail "prod binary exited non-zero"
[[ "$prod_out" == "prod-main-ok" ]] || fail "expected prod-main-ok, got '$prod_out'"

# 9. Leading static skips do not prevent subsequent tests from running
cat > "$TMP/skip_order.sx" << 'EOF'
@import "modules/std.sx";

@test("first skip", skip = "x") {}
@test("second skip", skip = "y") {}
@test("runs after skips") {
    try test.fail("reached after skips");
}
EOF
out=$("$SX" test --jobs 1 "$TMP/skip_order.sx" 2>&1)
rc=$?
[[ $rc -ne 0 ]] || fail "failing test after static skips must exit non-zero: $out"
grep -q "1 failed" <<<"$out" || fail "expected 1 failed after static skips: $out"
grep -q "2 skipped" <<<"$out" || fail "expected 2 skipped: $out"

# 10. currentTestFile is optional: helper goldens resolve from the test file when set and fall back to site.file when null
cat > "$TMP/sub/golden_helper.sx" << 'EOF'
@import "modules/std.sx";

checkFromHelper :: (text: string, rel: string) -> !test.TestError {
    try test.expectGolden(text, rel);
}
EOF

cat > "$TMP/golden_state.sx" << 'EOF'
@import "modules/std.sx";
@import "sub/golden_helper.sx";

@test("optional currentTestFile selects test file or falls back to site file") {
    try test.expect(@typeEq(@typeOf(test.state.currentTestFile), ?string));
    prev : ?string = test.state.currentTestFile;
    try test.expect(prev != null);
    try checkFromHelper("from-helper\n", "expected/helper.txt");
    test.state.currentTestFile = null;
    defer { test.state.currentTestFile = prev; }
    try checkFromHelper("from-site\n", "expected/site.txt");
}
EOF
out=$("$SX" test --update-goldens "$TMP/golden_state.sx" 2>&1) || fail "golden_state update failed: $out"
grep -q "2 goldens updated" <<<"$out" || fail "expected 2 goldens updated for golden_state: $out"
[[ -f "$TMP/expected/helper.txt" ]] || fail "expected helper golden under test file directory"
[[ -f "$TMP/sub/expected/site.txt" ]] || fail "expected fallback golden under helper file directory"
out=$("$SX" test "$TMP/golden_state.sx" 2>&1) || fail "golden_state pass check failed: $out"

# 11. SX_UPDATE_PIXELS writes PNG goldens and counts them in the runner summary
cat > "$TMP/golden_png.sx" << 'EOF'
@import "modules/std.sx";

@test("SX_UPDATE_PIXELS counts updated PNG goldens") {
    px : [16]u8 = .[
        255, 0, 0, 255,   0, 255, 0, 255,
        0, 0, 255, 255,   255, 255, 255, 255,
    ];
    buf := string{ ptr = *px[0], len = 16 };
    try test.expectGoldenPng(buf, 2, 2, "expected/patch.png");
}
EOF
if env -u SX_UPDATE_PIXELS "$SX" test "$TMP/golden_png.sx" >/dev/null 2>&1; then
    fail "missing PNG golden should fail"
fi
out=$(SX_UPDATE_PIXELS=1 "$SX" test "$TMP/golden_png.sx" 2>&1) || fail "SX_UPDATE_PIXELS update failed: $out"
[[ -f "$TMP/expected/patch.png" ]] || fail "SX_UPDATE_PIXELS did not write PNG"
grep -q "1 golden updated" <<<"$out" || fail "expected '1 golden updated' under SX_UPDATE_PIXELS: $out"
out=$(env -u SX_UPDATE_PIXELS "$SX" test "$TMP/golden_png.sx" 2>&1) || fail "PNG golden rerun failed: $out"
grep -q "updated" <<<"$out" && fail "unexpected golden updated count on clean rerun: $out"

# 12. --self-contained links the test binary of another system with zig
"$SX" test --target win64-gnu --self-contained --no-run -o "$TMP/runner.exe" "$TMP/app.sx" >/dev/null 2>&1 || fail "--self-contained failed for win64-gnu"
[[ "$(head -c 2 "$TMP/runner.exe")" == "MZ" ]] || fail "--self-contained wrote no Windows program"

# 13. --flag takes a name that one package has, and refuses a name that no package has before a test runs
mkdir -p "$TMP/flags/on" "$TMP/flags/none"
cat > "$TMP/flags/on/on.sx" << 'EOF'
@import "modules/std.sx";

LOG :: @flag(false);
@test("LOG is on") { try test.expect(LOG); }
EOF
cat > "$TMP/flags/none/none.sx" << 'EOF'
@import "modules/std.sx";

@test("no flag") { try test.expect(true); }
EOF
out=$("$SX" test --flag LOG=true "$TMP/flags" 2>&1) || fail "--flag of one package failed: $out"
grep -q "2 packages: 2 passed" <<<"$out" || fail "expected both packages to pass: $out"
out=$("$SX" test --flag LOGS=true "$TMP/flags" 2>&1) && fail "--flag with a name of no package should fail: $out"
[[ "$out" == "error: '--flag LOGS' matches no flag of the packages
note: the flag 'LOG' at $TMP/flags/on/on.sx:3 has a near name" ]] || fail "unexpected output for a --flag of no package: $out"

# 14. The runner itself stops the macOS crash report of a test
if [ "$(uname -s)" = Darwin ]; then
    name="sx-crash-$$-$(date +%s)"
    cat > "$TMP/crash.sx" << 'EOF'
@import "modules/std.sx";

@test("crash") { @panic("boom"); }
EOF
    "$SX" test --no-run -o "$TMP/$name" "$TMP/crash.sx" >/dev/null 2>&1 || fail "--no-run failed for a test that crashes"
    PYTHONPATH="$ROOT_DIR/scripts" python3 - "$TMP/$name" << 'EOF' || fail "a test that crashes makes a crash report"
import signal, subprocess, sys, time
from pathlib import Path
import no_crash_reports as guard

guard.Mach().set_crash_port(guard.MACH_PORT_NULL)
workers = subprocess.run([sys.argv[1]], capture_output=True, text=True)
direct = subprocess.run([sys.argv[1], "--direct"], capture_output=True, text=True)
if "CRASH crash" not in workers.stdout + workers.stderr or direct.returncode != -signal.SIGABRT:
    sys.exit(f"expected two crashes: {workers} {direct}")
time.sleep(10)
sys.exit("\n".join(guard.reports_of(Path(sys.argv[1]).name)) or 0)
EOF
fi

echo "sx test CLI checks passed"
