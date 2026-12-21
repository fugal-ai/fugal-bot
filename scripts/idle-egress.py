"""TEST ONLY: what an idle bot connects to, for scripts/smoke.sh (D18 "idle egress
only the model host", T4a). Read-only; Python stdlib.

Run in the bot container while nobody uses the bot, the script on stdin:
  docker compose exec -T bot python3 -I - <seconds> <allowed host or IP>... < scripts/idle-egress.py

For <seconds> it reads the kernel's socket tables (/proc/net/tcp, tcp6, udp,
udp6) once a second and records every remote endpoint of an outgoing TCP
connection (SYN_SENT or ESTABLISHED to a port this container does not listen
on) and of every connected UDP socket. Loopback, the allowed hosts (names are
resolved here, e.g. "modelproxy") and inbound connections (to a port this
container listens on: the Webapp, the API, noVNC) are not counted.

Prints one JSON line {"seconds", "samples", "allowed", "seen", "unexpected"}
and exits 1 if anything unexpected was seen. A sample misses connections that
open and close within the same second; the window is long enough that a
periodic call home (update check, catalogue fetch, telemetry) would show.
"""

import ipaddress
import json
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


def table(name):
    try:
        with open(f"/proc/net/{name}") as f:
            next(f)
            for line in f:
                p = line.split()
                yield addr(p[1]), addr(p[2]), p[3]
    except OSError:
        return


def main():
    seconds = int(sys.argv[1])
    allowed = set()
    for h in sys.argv[2:]:
        try:
            allowed.update(socket.gethostbyname_ex(h)[2])
        except OSError:
            allowed.add(h)
    seen, samples = {}, 0
    t_end = time.time() + seconds
    while time.time() < t_end:
        samples += 1
        listening = {lp for proto in ("tcp", "tcp6") for (_, lp), _, st in table(proto) if st == "0A"}
        for proto in ("tcp", "tcp6"):
            for (_, lport), (rip, rport), st in table(proto):
                if st in ("01", "02") and lport not in listening:   # ESTABLISHED, SYN_SENT
                    seen.setdefault(f"tcp {rip}:{rport}", 0)
                    seen[f"tcp {rip}:{rport}"] += 1
        for proto in ("udp", "udp6"):
            for _, (rip, rport), _ in table(proto):
                if rport:
                    seen.setdefault(f"udp {rip}:{rport}", 0)
                    seen[f"udp {rip}:{rport}"] += 1
        time.sleep(1)

    def expected(key):
        ip = key.split(" ", 1)[1].rsplit(":", 1)[0]
        return ip in allowed or ipaddress.ip_address(ip).is_loopback

    unexpected = sorted(k for k in seen if not expected(k))
    print(json.dumps({"seconds": seconds, "samples": samples, "allowed": sorted(allowed),
                      "seen": dict(sorted(seen.items())), "unexpected": unexpected}))
    sys.exit(1 if unexpected else 0)


if __name__ == "__main__":
    main()
