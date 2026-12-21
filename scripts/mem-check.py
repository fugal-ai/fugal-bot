"""TEST ONLY: the bot container's memory use, for the "D18 memory" checks of
scripts/smoke.sh and scripts/hosted-test.sh. Read-only; Python stdlib.

Run in the bot container, the script on stdin:
  docker compose exec -T bot python3 -I - < scripts/mem-check.py

Reads cgroup v2 (memory.max, memory.peak, memory.current, memory.events oom_kill)
or, where the room has cgroup v1 (Cathedral rooms do), memory.limit_in_bytes,
memory.max_usage_in_bytes, memory.usage_in_bytes and memory.oom_control
oom_kill. Prints one JSON line {"cgroup", "limit", "peak", "usage", "oom_kill"};
a value it could not read is null.
Exits 0 when limit, peak and oom_kill were read, oom_kill is 0 and the peak is
under the limit; 1 when they were read and one of those is not so; 3 when the
peak or the OOM count cannot be read (gVisor's cgroup v1 has neither file: Step
4, BOARD.md Log 19). On 3 the caller must decide from other evidence
(scripts/mem-sample.sh: usage sampled through the suite, Docker's OOMKilled flag
and restart count), never pass on nothing.
"""

import json
import sys

ROOT = "/sys/fs/cgroup"


def read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return None


def number(v):
    return int(v) if v is not None and v.isdigit() else None


def field(text, key):
    for line in (text or "").splitlines():
        k, _, v = line.partition(" ")
        if k == key:
            return number(v.strip())
    return None


def main():
    out = {"cgroup": "none", "limit": None, "peak": None, "usage": None, "oom_kill": None}
    if read(f"{ROOT}/memory.max") is not None:
        out.update(cgroup="v2", limit=number(read(f"{ROOT}/memory.max")), peak=number(read(f"{ROOT}/memory.peak")),
                   usage=number(read(f"{ROOT}/memory.current")),
                   oom_kill=field(read(f"{ROOT}/memory.events"), "oom_kill"))
    else:
        base = f"{ROOT}/memory" if read(f"{ROOT}/memory/memory.limit_in_bytes") is not None else ROOT
        if read(f"{base}/memory.limit_in_bytes") is not None:
            out.update(cgroup="v1", limit=number(read(f"{base}/memory.limit_in_bytes")),
                       peak=number(read(f"{base}/memory.max_usage_in_bytes")),
                       usage=number(read(f"{base}/memory.usage_in_bytes")),
                       oom_kill=field(read(f"{base}/memory.oom_control"), "oom_kill"))
    print(json.dumps(out))
    if out["peak"] is None or out["oom_kill"] is None:
        sys.exit(3)
    ok = out["limit"] is not None and out["oom_kill"] == 0 and out["peak"] < out["limit"]
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
