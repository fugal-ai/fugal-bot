# shellcheck shell=bash
# TEST ONLY: the bot container's memory through a test suite, for the "D18 memory"
# checks of scripts/smoke.sh and scripts/hosted-test.sh when the container's own
# cgroup files cannot tell the peak or an OOM kill (gVisor's cgroup v1 in a
# Cathedral room has no memory.max_usage_in_bytes and no oom_control: Step 4,
# BOARD.md Log 19). Sourced; needs docker and python3 on the host.
#
#   mem_sample_start <samples file> <function printing the bot's container id>
#       every 5 s: `docker stats` memory use, else memory.usage_in_bytes /
#       memory.current read inside the container; records the container's id,
#       Docker's restart count and its memory limit at the start
#   mem_sample_stop
#   mem_verdict <mem-check.py JSON> <its exit status>
#       prints one line and returns 0 only on evidence: mem-check said ok (0); or
#       it could not read the peak (3) and at least one sample was taken, the
#       sampled peak is under the limit (cgroup's, else Docker's), Docker says
#       OOMKilled=false, and the container and its restart count are the ones
#       at the start. Anything unreadable fails.

MEM_SAMPLES= MEM_SAMPLER= MEM_ID0= MEM_RESTARTS0= MEM_IDF=

mem_bytes() {   # <docker stats MemUsage, e.g. "123.4MiB / 2.5GiB">: the bytes in use, or nothing
  python3 -I -c 'import re,sys
m = re.match(r"\s*([0-9.]+)\s*([KMGT]?i?B)", sys.argv[1] or "")
u = {"B": 1, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12, "KiB": 1024, "MiB": 1024**2, "GiB": 1024**3, "TiB": 1024**4}
print(int(float(m.group(1)) * u[m.group(2)]) if m and m.group(2) in u and float(m.group(1)) > 0 else "")' "$1" 2>/dev/null
}

mem_usage_now() {   # <container id>
  local b
  b=$(mem_bytes "$(timeout 20 docker stats --no-stream --format '{{.MemUsage}}' "$1" 2>/dev/null | head -1)")
  [ -n "$b" ] || b=$(timeout 20 docker exec "$1" sh -c 'cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null || cat /sys/fs/cgroup/memory.usage_in_bytes 2>/dev/null || cat /sys/fs/cgroup/memory.current 2>/dev/null' 2>/dev/null | tr -dc 0-9)
  [ "${b:-0}" -gt 0 ] 2>/dev/null && echo "$b"
}

mem_sample_start() {
  MEM_SAMPLES=$1 MEM_IDF=$2
  : > "$MEM_SAMPLES"
  MEM_ID0=$("$MEM_IDF" 2>/dev/null | head -1)
  MEM_RESTARTS0=$(docker inspect -f '{{.RestartCount}}' "$MEM_ID0" 2>/dev/null)
  (
    while :; do
      id=$("$MEM_IDF" 2>/dev/null | head -1)
      if [ -n "$id" ]; then b=$(mem_usage_now "$id"); [ -n "$b" ] && echo "$b" >> "$MEM_SAMPLES"; fi
      sleep 5
    done
  ) >/dev/null 2>&1 &
  MEM_SAMPLER=$!
}

mem_sample_stop() {
  [ -n "$MEM_SAMPLER" ] && { kill "$MEM_SAMPLER" 2>/dev/null; wait "$MEM_SAMPLER" 2>/dev/null; }
  MEM_SAMPLER=
  return 0
}

mem_verdict() {   # <mem-check JSON> <its exit status>
  local json=$1 rc=$2 id ins now
  if [ "$rc" = 0 ]; then echo "cgroup: $json"; return 0; fi
  if [ "$rc" != 3 ]; then echo "cgroup says no: $json"; return 1; fi
  id=$("$MEM_IDF" 2>/dev/null | head -1)
  ins=$(docker inspect -f '{{.State.OOMKilled}} {{.RestartCount}} {{.HostConfig.Memory}}' "$id" 2>/dev/null)
  now=$(mem_usage_now "$id")
  [ -n "$now" ] && echo "$now" >> "$MEM_SAMPLES"
  python3 -I -c 'import json,sys
cg = json.loads(sys.argv[1]) if sys.argv[1].lstrip().startswith("{") else {}
samples = [int(l) for l in open(sys.argv[2]).read().split() if l.isdigit()] if sys.argv[2] else []
ins = sys.argv[3].split()
id0, id1, r0 = sys.argv[4], sys.argv[5], sys.argv[6]
limit = cg.get("limit") or (int(ins[2]) if len(ins) == 3 and ins[2].isdigit() and int(ins[2]) > 0 else None)
peak = max(samples) if samples else None
v = {"cgroup": cg.get("cgroup"), "samples": len(samples), "sampled_peak": peak, "limit": limit,
     "oom_killed": ins[0] if ins else None, "restarts": f"{r0} -> {ins[1] if len(ins) > 1 else None}",
     "same_container": bool(id0) and id0 == id1}
ok = (peak is not None and limit is not None and peak < limit and len(ins) == 3 and ins[0] == "false"
      and r0 != "" and ins[1] == r0 and v["same_container"])
print(("sampled (cgroup has no peak or OOM count): " if ok else "FAIL, sampled: ") + json.dumps(v))
sys.exit(0 if ok else 1)' "$json" "$MEM_SAMPLES" "$ins" "$MEM_ID0" "$id" "$MEM_RESTARTS0"
}
