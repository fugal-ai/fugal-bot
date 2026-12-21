"""TEST ONLY: what an idle bot connects to, for scripts/smoke.sh (release test
"idle egress only the model host"). Python stdlib.

Run in the bot container while nobody uses the bot, the script on stdin:
  docker compose exec -T bot python3 -I - <seconds> <allowed host or IP>... \
      [--visited <host>...] [--settle <seconds>] < scripts/idle-egress.py

What it proves: with nobody using the bot, Hermes and its Chromium open no
outbound connection on their own except to the model endpoint.

For <seconds> it reads the kernel's socket tables (/proc/net/tcp, tcp6, udp,
udp6) five times a second, keeps only the sockets that belong to the bot's own
processes (their /proc/<pid>/fd links, "socket:[inode]"; in the host-network
layout the tables also hold other services' sockets), and records every remote
endpoint of an outgoing TCP connection (SYN_SENT or ESTABLISHED to a port the
bot does not listen on) and of every connected UDP socket. Loopback, the
allowed hosts (names are resolved here, e.g. "modelproxy") and inbound
connections (to a port the bot listens on: the Webapp, the API, noVNC) are
not counted.

Sites the test itself opened in the bot's browser (--visited, e.g. example.com)
are not unprompted traffic, but Chromium keeps an idle connection to them open
for a while. So before the window starts:
  1. the browser is put back on about:blank: through Chromium's DevTools
     endpoint on the bot's loopback (the endpoint the agent's browser tool
     drives), a blank tab is opened and every other page is closed;
  2. it waits, up to --settle seconds (default 120), until the bot holds no
     connection to the visited hosts' addresses (resolved here, IPv4 and IPv6);
  3. a connection to those addresses that is STILL open when the window starts
     is noted by its socket (inode) and reported as "carried", not
     "unexpected". Only those exact sockets are excused: a NEW connection to a
     visited host during the window, or any connection to anything else, fails.

Prints one JSON line {"seconds", "samples", "allowed", "listening", "seen",
"unexpected", "measured", "visited", "browser", "settle", "carried"} and exits 1
if anything unexpected was seen, or if it could not measure: the bot's own
listeners on 8642 and 9120 must be found among its sockets (an empty or
unreadable table never passes). A sample misses connections that open and
close within 0.2 s (an earlier 5 s poll missed a short search request); the
window is long enough that a periodic call home (update check, catalogue fetch,
telemetry) would show.
"""

import argparse
import ipaddress
import json
import os
import socket
import sys
import time
import urllib.request

TCP_ESTABLISHED, TCP_SYN_SENT, TCP_LISTEN = "01", "02", "0A"
BOT_LISTENERS = {8642, 9120}
TABLES = ("tcp", "tcp6", "udp", "udp6")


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


def read_tables():
    """{table name: its lines}; an unreadable table is empty."""
    out = {}
    for name in TABLES:
        try:
            with open(f"/proc/net/{name}") as f:
                out[name] = f.readlines()
        except OSError:
            out[name] = []
    return out


def parse_table(lines, owned):
    """Rows of one /proc/net table (header line first) whose inode is in `owned`:
    ((local ip, port), (remote ip, port), state, inode)."""
    out = []
    for line in lines[1:]:
        p = line.split()
        try:
            if len(p) > 9 and p[9] in owned:
                out.append((addr(p[1]), addr(p[2]), p[3], p[9]))
        except ValueError:
            continue
    return out


def sample(tables, owned):
    """One sample: the bot's listening TCP ports, and its outgoing connections as
    (proto, remote ip, remote port, inode)."""
    rows = {name: parse_table(tables.get(name, []), owned) for name in TABLES}
    listening = {lp for name in ("tcp", "tcp6") for (_, lp), _, st, _ in rows[name] if st == TCP_LISTEN}
    conns = []
    for name in ("tcp", "tcp6"):
        for (_, lport), (rip, rport), st, ino in rows[name]:
            if st in (TCP_ESTABLISHED, TCP_SYN_SENT) and lport not in listening:
                conns.append(("tcp", rip, rport, ino))
    for name in ("udp", "udp6"):
        for _, (rip, rport), _, ino in rows[name]:
            if rport:
                conns.append(("udp", rip, rport, ino))
    return listening, conns


def to_visited(conns, visited):
    """Inodes of the TCP connections to a visited address."""
    return {ino for proto, rip, _, ino in conns if proto == "tcp" and rip in visited}


def verdict(conn, allowed, visited, carried):
    """'expected' (loopback or an allowed host), 'carried' (this very socket to a site the
    test opened was already open when the window started) or 'unexpected'."""
    proto, rip, _, ino = conn
    if rip in allowed or ipaddress.ip_address(rip).is_loopback:
        return "expected"
    if proto == "tcp" and rip in visited and ino in carried:
        return "carried"
    return "unexpected"


def tally(samples, allowed, visited, carried):
    """Over the window's samples (each a list of connections): how often each endpoint was
    seen, how often a carried socket was, and the endpoints that were ever unexpected."""
    seen, carried_seen, bad = {}, {}, set()
    for conns in samples:
        for c in conns:
            key = f"{c[0]} {c[1]}:{c[2]}"
            seen[key] = seen.get(key, 0) + 1
            v = verdict(c, allowed, visited, carried)
            if v == "carried":
                carried_seen[key] = carried_seen.get(key, 0) + 1
            elif v == "unexpected":
                bad.add(key)
    return dict(sorted(seen.items())), dict(sorted(carried_seen.items())), sorted(bad)


def resolve(hosts):
    """Every address of each name (IPv4 and IPv6); an unresolvable entry is kept as given."""
    out = set()
    for h in hosts:
        try:
            for ai in socket.getaddrinfo(h, None, proto=socket.IPPROTO_TCP):
                out.add(str(ipaddress.ip_address(ai[4][0].split("%")[0])))
        except (OSError, ValueError):
            out.add(h)
    return out


def devtools_ports():
    """DevTools ports of the bot's Chromium: DevToolsActivePort in the user-data-dir of each
    running process started with --remote-debugging-port."""
    dirs = set()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                argv = f.read().decode(errors="replace").split("\0")
        except OSError:
            continue
        if any(a.startswith("--remote-debugging-port") for a in argv):
            dirs.update(a.split("=", 1)[1] for a in argv if a.startswith("--user-data-dir="))
    ports = set()
    for d in dirs:
        try:
            with open(os.path.join(d, "DevToolsActivePort")) as f:
                port = f.readline().strip()
        except OSError:
            continue
        if port.isdigit():
            ports.add(int(port))
    return sorted(ports)


def blank_browser(ports=None):
    """Open an about:blank tab and close every other page, through the DevTools endpoint.
    Returns a short description for the report."""
    ports = devtools_ports() if ports is None else ports
    if not ports:
        return "no Chromium running"
    done = []
    for port in ports:
        def call(path, method="GET"):
            req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method)
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.read()
        try:
            pages = [t for t in json.loads(call("/json/list")) if t.get("type") == "page"]
            if not any(t.get("url") == "about:blank" for t in pages):
                call("/json/new?about:blank", method="PUT")
            closed = [t for t in pages if t.get("url") != "about:blank"]
            for t in closed:
                call("/json/close/" + t["id"])
            done.append(f"port {port}: closed {len(closed)} page(s), about:blank open")
        except (OSError, ValueError, KeyError) as e:
            done.append(f"port {port}: could not reset ({type(e).__name__}: {e})")
    return "; ".join(done)


def settle(visited, limit, take=lambda: sample(read_tables(), owned_inodes())[1],
           sleep=time.sleep, clock=time.monotonic):
    """Wait until the bot holds no TCP connection to a visited address, up to `limit` seconds.
    Returns (seconds waited, cleared?)."""
    t0 = clock()
    while to_visited(take(), visited):
        if clock() - t0 >= limit:
            return round(clock() - t0, 1), False
        sleep(1)
    return round(clock() - t0, 1), True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("seconds", type=int)
    ap.add_argument("allowed", nargs="*")
    ap.add_argument("--visited", nargs="+", default=[])
    ap.add_argument("--settle", type=int, default=120)
    args = ap.parse_args()

    allowed = resolve(args.allowed)
    visited = resolve(args.visited) - allowed
    browser, settled, carried = None, None, set()
    if args.visited:
        browser = blank_browser()
        waited, cleared = settle(visited, args.settle)
        settled = {"seconds": waited, "cleared": cleared}
        carried = to_visited(sample(read_tables(), owned_inodes())[1], visited)

    window, ever_listening = [], set()
    t_end = time.time() + args.seconds
    while time.time() < t_end:
        listening, conns = sample(read_tables(), owned_inodes())
        ever_listening |= listening
        window.append(conns)
        time.sleep(0.2)
    seen, carried_seen, unexpected = tally(window, allowed, visited, carried)

    measured = BOT_LISTENERS <= ever_listening
    print(json.dumps({"seconds": args.seconds, "samples": len(window), "allowed": sorted(allowed),
                      "listening": sorted(ever_listening), "seen": seen,
                      "unexpected": unexpected, "measured": measured,
                      "visited": sorted(visited), "browser": browser, "settle": settled,
                      "carried": carried_seen}))
    sys.exit(1 if unexpected or not measured else 0)


if __name__ == "__main__":
    main()
