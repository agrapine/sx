#!/usr/bin/env bash
# --fast checks the host compiler. --quick also checks the examples that the
# change can reach, which are all of them when it touches the compiler.
# The default checks every example, and adds device and debugger checks.
set -euo pipefail
source "$(dirname "$0")/../scripts/no_crash_reports.sh"

cd "$(dirname "$0")/.."
mode=${1:---all}
case "$mode" in
    --fast|--quick|--all) ;;
    *) echo "usage: tests/run_all.sh [--fast|--quick|--all]" >&2; exit 2 ;;
esac
export SX_STDLIB_PATH="$PWD/library"
work=$(mktemp -d "${TMPDIR:-/tmp}/sx-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
work=$(cd "$work" && pwd -P)
export SX_BIN="$work/sx"
args=(--output "$SX_BIN")
if [ -n "${SX_SEED:-}" ] || [ -n "${SX_SEED_SHA256:-}" ]; then
    args+=(--seed "${SX_SEED:?Set SX_SEED}" --sha256 "${SX_SEED_SHA256:?Set SX_SEED_SHA256}")
fi
bash scripts/build-selfhost.sh "${args[@]}"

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

"$SX_BIN" build --opt 2 --backend llvm --no-cache compiler/boot_lint.sx -o "$work/lint"
find compiler -name '*.sx' | LC_ALL=C sort > "$work/sources"
sources=()
while IFS= read -r source; do sources+=("$source"); done < "$work/sources"
check "compiler source lint" "$work/lint" --boot "${sources[@]}"
for arch in arm64 x86_64; do
    "$SX_BIN" build --opt 2 --backend llvm --no-cache "bootstrap/stage3/sx3_$arch.sx" -o "$work/sx3-$arch"
    check "Stage 3 driver build for $arch" "$work/sx3-$arch" compiler/driver/main.sx -o "$work/bootstrap-$arch"
    check "Stage 3 ELF for $arch" python3 tests/stage3_elf.py "$arch" "$work/bootstrap-$arch"
done
for source in bootstrap/stage3/tests/[0-9][0-9]_*.sx; do
    check "host build of ${source##*/}" "$SX_BIN" build --no-cache "$source" -o "$work/stage3-test"
done
native_generations() {
    "$SX_BIN" build-native --arch "$1" compiler/driver/main.sx -o "$work/native-1" &&
        "$work/native-1" build-native --arch "$1" compiler/driver/main.sx -o "$work/native-2" &&
        cmp "$work/native-1" "$work/native-2"
}
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) check "native compiler generations" native_generations x86_64 ;;
    Linux/aarch64) check "native compiler generations" native_generations arm64 ;;
esac
check "installed tools" bash tests/selfhost_release.sh
check "driver CLI" python3 tests/driver_cli.py
check "LLVM tools" python3 tests/llvm_tools.py
check "benchmark report" python3 bench/test_report.py
check "editor session" python3 tests/selfhost_lsp.py Editor
check "trace runtime" "$SX_BIN" test --no-cache tests/runtime_trace.test.sx
check "library conversions" "$SX_BIN" test --no-cache tests/library_source.test.sx
check "linear states" "$SX_BIN" test --no-cache tests/linear_states.test.sx

check "resolver targets" bash tests/resolver-target/run_resolver_target.sh
check "installer checksum" bash tests/install_sh.sh
check "test CLI" bash tests/sx_test_cli.sh
check "library" "$SX_BIN" test --no-cache library

if [[ $mode == --quick || $mode == --all ]]; then
    check "example choice" python3 tests/example_reach.py --self-test
    part=()
    if [[ $mode == --quick ]]; then
        python3 tests/example_reach.py --list "$work/examples"
        [[ ! -e "$work/examples" ]] || part=(--list "$work/examples")
    fi
    if (( ${#part[@]} == 0 )); then
        check "editor examples" python3 tests/selfhost_lsp.py Corpus
    fi
    report=${SX_CORPUS_REPORT:-$work/corpus.json}
    check "example snapshots" python3 tests/selfhost_corpus_parity.py \
        --candidate "$SX_BIN" --report "$report" --jobs "${SX_JOBS:-8}" ${part[@]+"${part[@]}"}
fi

if [[ $mode == --all ]]; then
    check "debug stepping" bash tests/debug_stepping_smoke.sh
    check "iOS rotation" bash tests/ios_rotation.sh
    check "iOS keyboard" bash tests/ios_keyboard.sh
    check "iOS keyboard over a window" bash tests/ios_keyboard_window.sh
    check "iOS typing" bash tests/ios_typing.sh
    check "iOS pointer" bash tests/ios_pointer.sh
    check "iOS pages" bash tests/ios_pages.sh
    check "iOS text size" bash tests/ios_text_size.sh
    check "iOS VoiceOver" bash tests/ios_voiceover.sh
    check "iOS web pages" bash tests/ios_web_pages.sh
    check "Linux web pages" bash tests/linux_web_pages.sh
    check "Linux AT-SPI" bash tests/linux_atspi.sh
    check "Windows package" bash tests/windows_package.sh
    check "Android TalkBack" bash tests/android_talkback.sh
    check "Android cutout" bash tests/android_cutout.sh
    check "Android Back" bash tests/android_back.sh
    check "Android typing" bash tests/android_typing.sh
    check "Android pages" bash tests/android_pages.sh
    check "Android text size" bash tests/android_text_size.sh
fi
if [[ $(uname -s) == Darwin ]]; then
    # 9aaefde10 is the parent on master, where a position is not in the text.
    before_fails() {
        cp -R library "$work/before" &&
            git show 9aaefde10:library/modules/platform/uikit_app.sx > "$work/before/modules/platform/uikit_app.sx" || return 1
        SX_STDLIB_PATH="$work/before" "$SX_BIN" test --no-cache "$work/before/modules/platform/uikit_app.test.sx" > "$work/before.log" 2>&1
        local status=$?
        cat "$work/before.log"
        [[ $status != 0 ]] && grep -q "out of bounds" "$work/before.log"
    }
    check "old positions before the change" before_fails
    check "UIKit view" "$SX_BIN" test --no-cache --verbose library/modules/platform/uikit_app.test.sx
    check "iOS typing" bash tests/ios_typing.sh
fi
if (( ${#failed[@]} )); then
    printf 'Failed check: %s\n' "${failed[@]}" >&2
    exit 1
fi
