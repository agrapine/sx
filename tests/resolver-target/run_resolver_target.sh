#!/bin/bash
# Resolver-target xfail harness.
#
# A match needs reclassification into the passing corpus.
#
# SX_BIN=/path/to/sx bash tests/resolver-target/run_resolver_target.sh

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SX="${SX_BIN:?Set SX_BIN to a self-hosted compiler}"
EXP_DIR="$SCRIPT_DIR/expected"
TIMEOUT=10

normalize() {
    sed -E \
        -e 's/0x[0-9a-f]{4,}/0xADDR/g' \
        -e 's#(/[^[:space:]]*)?/examples/#examples/#g'
}

if [[ ! -x "$SX" ]]; then
    echo "error: SX_BIN is not executable: $SX" >&2
    exit 2
fi

TMP_ERR="$(mktemp)"
trap 'rm -f "$TMP_ERR"' EXIT

XFAIL=0      # currently-failing as expected
LEAKED=0     # unexpectedly matches target -> must be reclassified baseline-green
MISSING=0

for exit_file in "$EXP_DIR"/*.exit; do
    [[ -e "$exit_file" ]] || continue
    name=$(basename "$exit_file" .exit)

    sx_file="$SCRIPT_DIR/cases/${name}.sx"
    if [[ ! -f "$sx_file" ]]; then
        printf '  %-55s MISSING-SOURCE\n' "$name"
        MISSING=$((MISSING + 1))
        continue
    fi

    actual_out=$(timeout "$TIMEOUT" "$SX" run "$sx_file" 2>"$TMP_ERR" | normalize)
    actual_exit=${PIPESTATUS[0]}
    actual_err=$(normalize < "$TMP_ERR")

    target_exit=$(cat "$exit_file")
    if [[ -f "$EXP_DIR/${name}.stdout" ]]; then
        target_out=$(normalize < "$EXP_DIR/${name}.stdout")
        target_err=$(normalize < "$EXP_DIR/${name}.stderr")
        if [[ "$actual_exit" == "$target_exit" && "$actual_out" == "$target_out" && "$actual_err" == "$target_err" ]]; then
            matches=1
        else
            matches=0
        fi
    else
        # A spec-only target (e6br5) has no exact bytes to diff — its target is
        # prose in `<name>.target.md`. Exit alone is far too weak a match: this
        # case exits 1 for its diagnosed form AND for any unrelated compile
        # error, so a bit-rotted source scored LEAKED while never reaching the
        # behaviour under test. Require the spec's signature in stderr too;
        # `<name>.target.grep` holds that substring.
        matches=0
        if [[ "$actual_exit" == "$target_exit" ]]; then
            grep_file="$EXP_DIR/${name}.target.grep"
            if [[ -f "$grep_file" ]]; then
                pat=$(cat "$grep_file")
                if printf '%s' "$actual_err" | grep -qF "$pat"; then matches=1; fi
            else
                printf '  %-55s SPEC-NO-GREP (add %s.target.grep)\n' "$name" "$name"
                MISSING=$((MISSING + 1))
                continue
            fi
        fi
    fi

    if [[ $matches -eq 1 ]]; then
        printf '  %-55s LEAKED (matches target on base -> reclassify baseline-green)\n' "$name"
        LEAKED=$((LEAKED + 1))
    else
        printf '  %-55s xfail (base exit=%s, target exit=%s)\n' "$name" "$actual_exit" "$target_exit"
        XFAIL=$((XFAIL + 1))
    fi
done

echo "$XFAIL xfail (expected), $LEAKED leaked, $MISSING missing-source"
[[ $LEAKED -eq 0 && $MISSING -eq 0 ]]
