#!/bin/bash
# End-to-end CLI verification for `sx test`:
# - @test discovery, recursive vs --shallow, imported @test exclusion
# - comptime parity (stage = .comptime / .both) and comptime panic trapping
# - memory leak detection + checkLeaks = false opt-out
# - worker crash recovery (SIGABRT) and timeout enforcement
# - golden files (missing -> --update-goldens -> pass -> mismatch diff)
# - --list, --filter (substring + glob + repeatable), --exclude, --exact, path::pattern
# - --direct, --no-run -o, standalone binary execution, and non-test build pruning

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SX="$ROOT_DIR/zig-out/bin/sx"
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
    try test.expect(@isComptime());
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
echo "$out" | grep -q "4 passed (2 comptime, 2 runtime)" || fail "unexpected app.sx summary: $out"
echo "$out" | grep -q "2 skipped" || fail "expected 2 skipped: $out"
echo "$out" | grep -q "dep test" && fail "imported dep test should not have run: $out"

# 2. Pure comptime fast-path
out=$("$SX" test --verbose "$TMP/app.sx" --filter "host isTest" 2>&1) || fail "comptime-only filter failed: $out"
echo "$out" | grep -q "1 passed" || fail "expected 1 passed for comptime-only: $out"
echo "$out" | grep -q "(comptime)" || fail "expected (comptime) tag: $out"

# 3. --list + --shallow vs recursive + multi-file main isolation
shallow_cnt=$("$SX" test --list --shallow "$TMP" | wc -l | tr -d ' ')
rec_cnt=$("$SX" test --list "$TMP" | wc -l | tr -d ' ')
[[ "$shallow_cnt" == "12" ]] || fail "expected 12 shallow tests, got $shallow_cnt"
[[ "$rec_cnt" == "13" ]] || fail "expected 13 recursive tests, got $rec_cnt"

# 4. path::pattern shorthand + --exact + --exclude
out=$("$SX" test --list "$TMP/app.sx::privScope::*" 2>&1) || fail "path::pattern failed: $out"
[[ "$(echo "$out" | wc -l | tr -d ' ')" == "1" ]] || fail "expected 1 match for glob: $out"

out=$("$SX" test --list "$TMP/app.sx" --filter "skip" --exclude "dynamic" 2>&1) || fail "exclude failed: $out"
echo "$out" | grep -q "static skip" || fail "expected static skip: $out"
echo "$out" | grep -q "dynamic skip" && fail "dynamic skip should be excluded: $out"

out=$("$SX" test --list "$TMP/app.sx" --exact --filter "dynamic skip" 2>&1) || fail "exact failed: $out"
[[ "$(echo "$out" | wc -l | tr -d ' ')" == "1" ]] || fail "expected 1 match for --exact: $out"

# 5. Goldens: missing -> update -> pass -> diff
if "$SX" test "$TMP/golden.sx" >/dev/null 2>&1; then
    fail "missing golden should fail"
fi
out=$("$SX" test --update-goldens "$TMP/golden.sx" 2>&1) || fail "update-goldens failed: $out"
echo "$out" | grep -q "2 goldens updated" || fail "expected 2 goldens updated: $out"
out=$("$SX" test "$TMP/golden.sx" 2>&1) || fail "golden pass check failed: $out"
printf 'hello\nCHANGED\n' > "$TMP/expected/hello.txt"
out=$("$SX" test "$TMP/golden.sx" 2>&1)
rc=$?
[[ $rc -ne 0 ]] || fail "golden mismatch should fail"
echo "$out" | grep -q "CHANGED" || fail "expected line diff in golden mismatch: $out"

# 6. Failures: assert, leak, crash + worker respawn, timeout, comptime panic
out=$("$SX" test --verbose --jobs 1 --timeout 1 "$TMP/bad.sx" 2>&1)
rc=$?
[[ $rc -ne 0 ]] || fail "bad.sx should exit non-zero"
echo "$out" | grep -q "FAIL  \[comptime\] bad comptime panic" || fail "expected comptime panic failure: $out"
echo "$out" | grep -q "FAIL  bad assert" || fail "expected bad assert failure: $out"
echo "$out" | grep -q "LEAK  bad leak" || fail "expected bad leak failure: $out"
echo "$out" | grep -q "CRASH bad crash" || fail "expected bad crash failure: $out"
echo "$out" | grep -q "PASS  survives crash" || fail "worker should respawn and pass survives crash: $out"
echo "$out" | grep -q "TIME  bad timeout" || fail "expected timeout failure: $out"
echo "$out" | grep -q "1 passed · 5 failed" || fail "unexpected failure summary: $out"

# 7. --direct and --no-run -o standalone binary
"$SX" test --direct "$TMP/app.sx" --filter "leak opt out" >/dev/null 2>&1 || fail "--direct failed"
"$SX" test --no-run -o "$TMP/runner_bin" "$TMP/app.sx" >/dev/null 2>&1 || fail "--no-run failed"
out=$("$TMP/runner_bin" --filter "private scope" 2>&1) || fail "standalone runner binary failed: $out"
echo "$out" | grep -q "1 passed" || fail "unexpected standalone output: $out"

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
echo "$out" | grep -q "1 failed" || fail "expected 1 failed after static skips: $out"
echo "$out" | grep -q "2 skipped" || fail "expected 2 skipped: $out"

echo "sx test CLI checks passed"
