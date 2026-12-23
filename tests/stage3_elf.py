"""Check the static Linux executable that a Stage 3 compiler emits on any host."""

import struct
import sys
from pathlib import Path


ELF64 = struct.Struct("<16sHHIQQQIHHHHHH")
PROGRAM = struct.Struct("<IIQQQQQQ")
MACHINES = {"arm64": 183, "x86_64": 62}
ET_EXEC = 2
PT_LOAD, PT_DYNAMIC, PT_INTERP = 1, 2, 3


def check(arch, path):
    with path.open("rb") as binary:
        ident, kind, machine, _, _, offset, _, _, _, size, count, *_ = ELF64.unpack(binary.read(ELF64.size))
        if ident[:6] != b"\x7fELF\x02\x01" or kind != ET_EXEC or machine != MACHINES[arch]:
            raise SystemExit(f"{path} is not a little-endian 64-bit ELF executable for {arch}")
        if size != PROGRAM.size:
            raise SystemExit(f"{path} has an invalid ELF program header size of {size}")
        binary.seek(offset)
        segments = {PROGRAM.unpack(binary.read(size))[0] for _ in range(count)}
        if PT_LOAD not in segments or PT_DYNAMIC in segments or PT_INTERP in segments:
            raise SystemExit(f"{path} is not a static executable. Segment types are {sorted(segments)}")


if __name__ == "__main__":
    check(sys.argv[1], Path(sys.argv[2]))
