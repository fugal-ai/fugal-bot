"""TEST ONLY: what an idle bot connects to, for scripts/smoke.sh (D18 "idle egress
only the model host", T4a). Read-only; Python stdlib.

Run in the bot container while nobody uses the bot, the script on stdin:
  docker compose exec -T bot python3 -I - <seconds> <allowed host or IP>... < scripts/idle-egress.py

For <seconds> it reads the kernel's socket tables (/proc/net/tcp, tcp6, udp,
udp6) five times a second, keeps only the sockets that belong to the bot's own
processes (their /proc/<pid>/fd links, "socket:[inode]"; in the host-network
layout the tables also hold other services' sockets), and records every remote
endpoint of an outgoing TCP connection (SYN_SENT or ESTABLISHED to a port the
bot does not listen on) and of every connected UDP socket. Loopback, the
allowed hosts (names are resolved here, e.g. "modelproxy") and inbound
connections (to a port the bot listens on: the Webapp, the API, noVNC) are
not counted.

Prints one JSON line {"seconds", "samples", "allowed", "listening", "seen",
"unexpected", "measured"} and exits 1 if anything unexpected was seen, or if it
could not measure: the bot's own listeners on 8642 and 9120 must be found among
its sockets (an empty or unreadable table never passes). A sample misses connections that
open and close within 0.2 s (the spike's 5 s poll missed a short search request); the
window is long enough that a periodic call home (update check, catalogue fetch,
telemetry) would show.
"""

import ipaddress
import json
import os
import socket
import sys
import time


def addr(hexaddr):
    ip, port = hexaddr.split(":")
    raw = bytes.fromhex(ip)
    if len(raw) == 4:
        a = ipaddress.IPv4Address(raw[::-1])
    else:
        # /proc prints IPv6 as four little-endian 32-bit words.
        a = ipaddress.IPv6Address(b"".join(raw[i:i + 4][::-1] for i in range(0, 16, 4)))
        if a.ipv4_mapped:
            a = a.ipv4_mapped
    return str(a), int(port, 16)


def owned_inodes():
    """Socket inodes held open by the processes this user can see (the bot's own)."""
    out = set()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            for fd in os.listdir(f"/proc/{pid}/fd"):
                link = os.readlink(f"/proc/{pid}/fd/{fd}")
                if link.startswith("socket:["):
                    out.add(link[8:-1])
        except OSError:
            continue
    return out


def table(name, owned):
    try:
        with open(f"/proc/net/{name}") as f:
            next(f)
            for line in f:
                p = line.split()
                if p[9] in owned:
                    yield addr(p[1]), addr(p[2]), p[3]
    except (OSError, StopIteration, IndexError):
        return


def main():
    seconds = int(sys.argv[1])
    allowed = set()
    for h in sys.argv[2:]:
        try:
            allowed.update(socket.gethostbyname_ex(h)[2])
        except OSError:
            allowed.add(h)
    seen, samples, ever_listening = {}, 0, set()
    t_end = time.time() + seconds
    while time.time() < t_end:
        samples += 1
        owned = owned_inodes()
        listening = {lp for proto in ("tcp", "tcp6") for (_, lp), _, st in table(proto, owned) if st == "0A"}
        ever_listening |= listening
        for proto in ("tcp", "tcp6"):
            for (_, lport), (rip, rport), st in table(proto, owned):
                if st in ("01", "02") and lport not in listening:   # ESTABLISHED, SYN_SENT
                    seen.setdefault(f"tcp {rip}:{rport}", 0)
                    seen[f"tcp {rip}:{rport}"] += 1
        for proto in ("udp", "udp6"):
            for _, (rip, rport), _ in table(proto, owned):
                if rport:
                    seen.setdefault(f"udp {rip}:{rport}", 0)
                    seen[f"udp {rip}:{rport}"] += 1
        time.sleep(0.2)

    def expected(key):
        ip = key.split(" ", 1)[1].rsplit(":", 1)[0]
        return ip in allowed or ipaddress.ip_address(ip).is_loopback

    unexpected = sorted(k for k in seen if not expected(k))
    measured = {8642, 9120} <= ever_listening
    print(json.dumps({"seconds": seconds, "samples": samples, "allowed": sorted(allowed),
                      "listening": sorted(ever_listening), "seen": dict(sorted(seen.items())),
                      "unexpected": unexpected, "measured": measured}))
    sys.exit(1 if unexpected or not measured else 0)


if __name__ == "__main__":
    main()
