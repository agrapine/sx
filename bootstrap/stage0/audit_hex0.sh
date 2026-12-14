#!/bin/sh
# Builds an executable hex0 seed from an annotated .hex listing with POSIX
# awk + printf alone (no compiler, no assembler, no binary blob in git).
# Uses octal escapes with POSIX printf so bytes >= 0x80 are never UTF-8 encoded.
#
# Usage:
#   sh bootstrap/stage0/audit_hex0.sh <hex0.hex> <out_bin>

set -eu

if [ $# -ne 2 ]; then
    echo "usage: sh bootstrap/stage0/audit_hex0.sh <hex0.hex> <out_bin>" >&2
    exit 2
fi

src="$1"
out="$2"

oct=$(LC_ALL=C awk '
BEGIN {
    for (i = 0; i < 10; i++) hex[sprintf("%d", i)] = i;
    hex["A"]=10; hex["B"]=11; hex["C"]=12; hex["D"]=13; hex["E"]=14; hex["F"]=15;
    hex["a"]=10; hex["b"]=11; hex["c"]=12; hex["d"]=13; hex["e"]=14; hex["f"]=15;
    have = 0; hi = 0;
}
{
    sub(/[#;].*$/, "");
    n = length($0);
    for (i = 1; i <= n; i++) {
        c = substr($0, i, 1);
        if (c in hex) {
            if (!have) { hi = hex[c] * 16; have = 1; }
            else { printf "\\%03o", hi + hex[c]; have = 0; }
        }
    }
}' "$src")
# /usr/bin/printf interprets \000 as a raw NUL byte reliably across shells.
env printf -- "$oct" > "$out"
chmod 755 "$out"
