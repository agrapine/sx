#!/usr/bin/env bash
# --fast checks the host compiler. --quick also checks the corpus.
# The default adds device and debugger checks. --reference audits the frozen implementation.
set -euo pipefail

cd "$(dirname "$0")/.."
mode=${1:---all}
case "$mode" in
    --fast|--quick|--all|--reference) ;;
    *) echo "usage: tests/run_all.sh [--fast|--quick|--reference]" >&2; exit 2 ;;
esac
export SX_STDLIB_PATH="$PWD/library"
work=$(mktemp -d "${TMPDIR:-/tmp}/sx-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
work=$(cd "$work" && pwd -P)
export SX_BIN="$work/sx"
if [[ $mode == --reference ]]; then
    zig build
    export SX_BIN="$PWD/zig-out/bin/sx"
else
    args=(--output "$SX_BIN")
    if [ -n "${SX_SEED:-}" ] || [ -n "${SX_SEED_SHA256:-}" ]; then
        args+=(--seed "${SX_SEED:?Set SX_SEED}" --sha256 "${SX_SEED_SHA256:?Set SX_SEED_SHA256}")
    fi
    bash scripts/build-selfhost.sh "${args[@]}"
fi

failed=()
check() {
    local name=$1
    shift
    printf '\n=== %s ===\n' "$name"
    if ! "$@"; then
        printf 'FAIL %s\n' "$name" >&2
        failed+=("$name")
    fi
}

if [[ $mode == --reference ]]; then
    check "reference unit tests, corpus and LSP" bash tests/no_build_noise.sh
    check "shim header rebuild" bash tests/shim_header_rebuild.sh
    check "macOS libc headers" bash tests/macos_bundled_libc.sh
    check "JIT symbol retention" bash tests/jit_symbols_retained.sh
    zig build
    check "self-hosted driver build" "$SX_BIN" build compiler/driver/main.sx -o "$work/sx-boot"
else
    "$SX_BIN" build --backend llvm --no-cache compiler/boot_lint.sx -o "$work/lint"
    find compiler -name '*.sx' | LC_ALL=C sort > "$work/sources"
    sources=()
    while IFS= read -r source; do sources+=("$source"); done < "$work/sources"
    check "compiler source lint" "$work/lint" --boot "${sources[@]}"
    for arch in arm64 x86_64; do
        "$SX_BIN" build --backend llvm --no-cache "bootstrap/stage3/sx3_$arch.sx" -o "$work/sx3-$arch"
        check "Stage 3 driver build for $arch" "$work/sx3-$arch" compiler/driver/main.sx -o "$work/bootstrap-$arch"
    done
    for source in bootstrap/stage3/tests/[0-9][0-9]_*.sx; do
        check "host build of ${source##*/}" "$SX_BIN" build --no-cache "$source" -o "$work/stage3-test"
    done
    check "installed tools" bash tests/selfhost_release.sh
fi

check "resolver targets" bash tests/resolver-target/run_resolver_target.sh
check "installer checksum" bash tests/install_sh.sh
check "test CLI" bash tests/sx_test_cli.sh
check "library" "$SX_BIN" test --no-cache library

if [[ $mode == --quick || $mode == --all ]]; then
    report=${SX_CORPUS_REPORT:-$work/corpus.json}
    check "example snapshots" python3 tests/selfhost_corpus_parity.py --candidate-only \
        --candidate "$SX_BIN" --report "$report" --jobs "${SX_JOBS:-8}"
fi

if [[ $mode == --all || $mode == --reference ]]; then
    check "debug stepping" bash tests/debug_stepping_smoke.sh
    check "iOS rotation" bash tests/ios_rotation.sh
    check "iOS VoiceOver" bash tests/ios_voiceover.sh
    check "iOS web pages" bash tests/ios_web_pages.sh
    check "Android TalkBack" bash tests/android_talkback.sh
    check "Android cutout" bash tests/android_cutout.sh
fi
if (( ${#failed[@]} )); then
    printf 'Failed check: %s\n' "${failed[@]}" >&2
    exit 1
fi
