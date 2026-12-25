#!/usr/bin/env bash
# --fast checks the host compiler. --quick also checks the examples that the
# change can reach, which are all of them when it touches the compiler.
# The default checks every example, and adds device and debugger checks.
set -euo pipefail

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

if [[ $(uname -s) == Darwin ]]; then
    websocket=library/modules/std/http/websocket
    trap 'kill "$monitor" 2>/dev/null; rm -rf "$work" "${websocket}_base.test.sx"' EXIT
    git show f45ecc4f9:"$websocket.test.sx" > "${websocket}_base.test.sx"
    "$SX_BIN" test --no-run --no-cache -o "$work/base" "${websocket}_base.test.sx" &
    base=$!
    "$SX_BIN" test --no-run --no-cache -o "$work/head" "$websocket.test.sx"
    wait "$base"
    python3 -c '
import time
while True:
    a = time.monotonic(); time.sleep(0.01); d = time.monotonic() - a
    if d > 0.1: print("STALL", time.strftime("%H:%M:%S"), round(d * 1000), "ms", flush=True)
' > "$work/stalls" &
    monitor=$!
    stress() {
        local name=$1 runs=$2 jobs=$3 start=$SECONDS
        mkdir "$work/$name.logs"
        export bin="$work/$name" logs="$work/$name.logs"
        seq "$runs" | xargs -P "$jobs" -I{} bash -c \
            's=$(date +%T); "$bin" > "$logs/{}" 2>&1 && rm "$logs/{}" || echo "RUN {} from $s to $(date +%T)" >> "$logs/{}"'
        echo "STRESS $name: $(ls "$logs" | wc -l) of $runs runs failed, $jobs at a time, $((SECONDS - start)) s, $(uptime)"
        cat "$logs"/* 2>/dev/null | grep -aE 'FAIL|CRASH|TIMEOUT|assertion|unhandled|expected:|actual:|^RUN' | head -80
    }
    uptime
    stress base 1500 8
    stress head 1500 8
    kill "$monitor"
    echo "STALLS $(wc -l < "$work/stalls")"
    sort -k3 -n -r "$work/stalls" | head -30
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

"$SX_BIN" build --backend llvm --no-cache compiler/boot_lint.sx -o "$work/lint"
find compiler -name '*.sx' | LC_ALL=C sort > "$work/sources"
sources=()
while IFS= read -r source; do sources+=("$source"); done < "$work/sources"
check "compiler source lint" "$work/lint" --boot "${sources[@]}"
for arch in arm64 x86_64; do
    "$SX_BIN" build --backend llvm --no-cache "bootstrap/stage3/sx3_$arch.sx" -o "$work/sx3-$arch"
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
check "benchmark report" python3 bench/test_report.py
check "editor session" python3 tests/selfhost_lsp.py Editor
check "trace runtime" "$SX_BIN" test --no-cache tests/runtime_trace.test.sx
check "library conversions" "$SX_BIN" test --no-cache tests/library_source.test.sx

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
    check "iOS VoiceOver" bash tests/ios_voiceover.sh
    check "iOS web pages" bash tests/ios_web_pages.sh
    check "Android TalkBack" bash tests/android_talkback.sh
    check "Android cutout" bash tests/android_cutout.sh
fi
if (( ${#failed[@]} )); then
    printf 'Failed check: %s\n' "${failed[@]}" >&2
    exit 1
fi
