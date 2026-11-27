#!/bin/bash
# Every check in one place — "is the baseline healthy?".
#
# A check not wired into a routine command rots unnoticed, so every one of them
# runs from here: the debug-stepping smoke, the resolver-target harness, and a
# non-Debug link.
#
# Usage:
#   ./tests/run_all.sh            # everything that runs unattended
#   ./tests/run_all.sh --quick    # skip the multi-optimize-mode rebuilds
#
# NOT included (need an environment this can't assume): cross_compile.sh (cross
# toolchains) and stress-http.sh (long-running load). Run those by hand.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR" || exit 1

QUICK=0
[[ "${1:-}" == "--quick" ]] && QUICK=1

PASS=0
FAIL=0
FAILED_NAMES=""

run_check() {
    local name="$1"; shift
    printf '\n=== %s ===\n' "$name"
    if "$@"; then
        PASS=$((PASS + 1)); printf '  -> ok\n'
    else
        FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES $name"; printf '  -> FAILED\n'
    fi
}

printf '=== build (Debug) ===\n'
if ! zig build; then
    echo "FATAL: zig build failed"
    exit 1
fi
echo "  -> ok"

# `zig build test` is the sole regression runner: unit tests + the example
# corpus + the LSP sweep all live in it. no_build_noise.sh runs it and also
# asserts it stays silent on success.
run_check "tests + corpus (quiet on success)" ./tests/no_build_noise.sh
run_check "corpus ignores an ambient stdlib"  ./tests/stdlib_pairing.sh
run_check "shim compile carries the target"   ./tests/shim_target_flags.sh
run_check "macOS build reads no SDK header"   ./tests/macos_bundled_libc.sh
run_check "std file as the entry"             ./tests/std_file_as_entry.sh
run_check "resolver-target xfail set"         ./tests/resolver-target/run_resolver_target.sh
run_check "wasm32 function values"            ./tests/wasm_function_values.sh
run_check "ir-dump honours --target"          ./tests/ir_dump_target.sh
run_check "install.sh verifies SHA256"        ./tests/install_sh.sh
run_check "sx test CLI & runner"              ./tests/sx_test_cli.sh
run_check "stdlib tests (sx test)"            ./zig-out/bin/sx test library/modules/std
run_check "gpu tests (sx test)"               ./zig-out/bin/sx test library/modules/gpu
run_check "ui tests (sx test)"                ./zig-out/bin/sx test library/modules/ui
run_check "platform tests (sx test)"          ./zig-out/bin/sx test library/modules/platform

if [[ $QUICK -eq 0 ]]; then
    # Rebuilds in every optimize mode. Debug-only testing is how both the
    # UBSan link break and the dead-stripped dlsym symbols stayed invisible.
    run_check "JIT dlsym symbols retained" ./tests/jit_symbols_retained.sh
    # The mode sweep leaves `zig-out/bin/sx` non-Debug and the lldb smoke drives
    # that binary; this restores Debug for it, and the tree keeps it afterwards.
    zig build >/dev/null 2>&1
    # Skips itself cleanly when the host cannot run a debugger.
    run_check "debug stepping (lldb)"      ./tests/debug_stepping_smoke.sh
    # Makes, boots and deletes an iPhone simulator; skips itself cleanly
    # when the host has no iOS simulator runtime.
    run_check "iOS rotation (simulator)"   ./tests/ios_rotation.sh
    run_check "iOS VoiceOver (simulator)"  ./tests/ios_voiceover.sh
    # Makes, boots and deletes an Android emulator; skips itself cleanly
    # when the host has no Android SDK, NDK or JDK.
    run_check "Android TalkBack (emulator)" ./tests/android_talkback.sh
fi

printf '\n========================================\n'
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -ne 0 ]] && printf 'failed:%s\n' "$FAILED_NAMES"
printf '========================================\n'

exit $(( FAIL != 0 ))
