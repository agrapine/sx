"""Prints each run of run-call.sh whose window saw other processes of the host
use more than LIMIT percent of one core, from the log of hostload.sh.

    python3 bench/grpc/hostload.py hostload.log results/call.jsonl [LIMIT]
"""

import json
import sys


def main():
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    limit = float(sys.argv[3]) if len(sys.argv) == 4 else 300
    log = [tuple(map(float, line.split())) for line in open(sys.argv[1]) if len(line.split()) == 4]
    for line in open(sys.argv[2]):
        r = json.loads(line)
        start = float(r["start"])
        # The warmup is the 2 s that run-call.sh gives by default.
        end = start + 2 + float(r["seconds"])
        window = [other for t, _, _, other in log if start <= t <= end + 5]
        if window and max(window) > limit:
            print(f"{r['pass']} rep {r['rep']} {r['impl']} {r['transport']} cores={r['cores']} "
                  f"{r['load']} {r['kind']}: other processes {max(window):.0f}%")


if __name__ == "__main__":
    main()
