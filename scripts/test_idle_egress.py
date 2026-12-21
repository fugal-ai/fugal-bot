"""Unit tests for scripts/idle-egress.py: the socket-table parsing, which connections count
as unprompted traffic, the wait for the test's own browser connections to close, and the
DevTools reset (against a local stand-in server). Stdlib only; no container needed:
  python3 -I scripts/test_idle_egress.py
"""

import http.server
import importlib.util
import ipaddress
import json
import os
import threading
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("idle_egress", os.path.join(HERE, "idle-egress.py"))
ie = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ie)

HEADER = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
EXAMPLE_IP = "172.66.147.243"   # what example.com resolved to in a test room (Cloudflare)
EXAMPLE_IP6 = "2606:4700:10::ac42:93f3"
MODEL_IP = "10.0.0.5"


def hexaddr(ip, port):
    a = ipaddress.ip_address(ip)
    if a.version == 4:
        h = a.packed[::-1].hex().upper()
    else:
        # four little-endian 32-bit words, as /proc prints them
        h = "".join(a.packed[i:i + 4][::-1].hex().upper() for i in range(0, 16, 4))
    return f"{h}:{port:04X}"


def row(n, local, remote, state, inode):
    return (f"{n:4d}: {hexaddr(*local)} {hexaddr(*remote)} {state} 00000000:00000000 "
            f"00:00000000 00000000  1000        0 {inode} 1 0000000000000000 20 4 30 10 -1\n")


def tables(tcp=(), tcp6=(), udp=(), udp6=()):
    return {name: [HEADER] + [row(i, *r) for i, r in enumerate(rows)]
            for name, rows in (("tcp", tcp), ("tcp6", tcp6), ("udp", udp), ("udp6", udp6))}


LISTEN = [(("0.0.0.0", 8642), ("0.0.0.0", 0), "0A", "100"),
          (("0.0.0.0", 9120), ("0.0.0.0", 0), "0A", "101")]
OWNED = {"100", "101", "200", "201", "202", "203", "204", "205", "206"}


class Parse(unittest.TestCase):
    def test_addr_v4_v6_and_mapped(self):
        self.assertEqual(ie.addr(hexaddr("1.2.3.4", 443)), ("1.2.3.4", 443))
        self.assertEqual(ie.addr(hexaddr(EXAMPLE_IP6, 443)), (EXAMPLE_IP6, 443))
        self.assertEqual(ie.addr(hexaddr("::ffff:" + EXAMPLE_IP, 443)), (EXAMPLE_IP, 443))

    def test_sample_keeps_owned_outgoing_only(self):
        t = tables(tcp=LISTEN + [
            (("10.0.0.2", 8642), ("10.0.0.9", 51000), "01", "200"),   # inbound to the API: not counted
            (("10.0.0.2", 40000), (EXAMPLE_IP, 443), "01", "201"),    # outgoing, established
            (("10.0.0.2", 40001), ("9.9.9.9", 443), "02", "202"),     # outgoing, SYN_SENT
            (("10.0.0.2", 40002), ("8.8.8.8", 443), "06", "203"),     # TIME_WAIT: not a live connection
            (("10.0.0.2", 40003), ("7.7.7.7", 443), "01", "999"),     # another service's socket
        ], tcp6=[(("::", 40004), ("::ffff:" + EXAMPLE_IP, 443), "01", "204")],
            udp=[(("10.0.0.2", 5353), ("0.0.0.0", 0), "07", "205"),   # unconnected UDP: not counted
                 (("10.0.0.2", 5000), ("1.1.1.1", 53), "01", "206")])
        listening, conns = ie.sample(t, OWNED)
        self.assertEqual(listening, {8642, 9120})
        self.assertEqual(sorted(conns), sorted([
            ("tcp", EXAMPLE_IP, 443, "201"), ("tcp", "9.9.9.9", 443, "202"),
            ("tcp", EXAMPLE_IP, 443, "204"), ("udp", "1.1.1.1", 53, "206")]))

    def test_empty_or_garbled_table(self):
        self.assertEqual(ie.sample({}, OWNED), (set(), []))
        self.assertEqual(ie.parse_table([HEADER, "garbage\n", "  1: zz:zz 00:00 01 x x x 0 0 200\n"], OWNED), [])


class Verdict(unittest.TestCase):
    allowed, visited = {MODEL_IP}, {EXAMPLE_IP, EXAMPLE_IP6}

    def v(self, conn, carried=frozenset()):
        return ie.verdict(conn, self.allowed, self.visited, carried)

    def test_loopback_and_model_expected(self):
        self.assertEqual(self.v(("tcp", "127.0.0.1", 8080, "1")), "expected")
        self.assertEqual(self.v(("tcp", "::1", 8080, "1")), "expected")
        self.assertEqual(self.v(("tcp", MODEL_IP, 8080, "1")), "expected")

    def test_only_the_carried_socket_to_a_visited_site_is_excused(self):
        self.assertEqual(self.v(("tcp", EXAMPLE_IP, 443, "201"), {"201"}), "carried")
        self.assertEqual(self.v(("tcp", EXAMPLE_IP6, 443, "204"), {"204"}), "carried")
        # a new socket to the same site during the window
        self.assertEqual(self.v(("tcp", EXAMPLE_IP, 443, "300"), {"201"}), "unexpected")
        # with nothing carried, a visited site is like any other host
        self.assertEqual(self.v(("tcp", EXAMPLE_IP, 443, "201")), "unexpected")
        # UDP to a visited address (QUIC) is never excused
        self.assertEqual(self.v(("udp", EXAMPLE_IP, 443, "201"), {"201"}), "unexpected")
        # anything else
        self.assertEqual(self.v(("tcp", "142.250.1.1", 443, "201"), {"201"}), "unexpected")

    def test_tally_window(self):
        carried = {"201"}
        quiet = [[("tcp", EXAMPLE_IP, 443, "201"), ("tcp", MODEL_IP, 8080, "210")]] * 3 + [[]] * 5
        seen, kept, bad = ie.tally(quiet, self.allowed, self.visited, carried)
        self.assertEqual(bad, [])
        self.assertEqual(kept, {f"tcp {EXAMPLE_IP}:443": 3})
        self.assertEqual(seen, {f"tcp {EXAMPLE_IP}:443": 3, f"tcp {MODEL_IP}:8080": 3})
        # the browser reconnects to the visited site mid-window, and something phones home
        noisy = quiet + [[("tcp", EXAMPLE_IP, 443, "301")], [("tcp", "142.250.1.1", 443, "302")]]
        _, kept, bad = ie.tally(noisy, self.allowed, self.visited, carried)
        self.assertEqual(bad, sorted([f"tcp {EXAMPLE_IP}:443", "tcp 142.250.1.1:443"]))
        self.assertEqual(kept, {f"tcp {EXAMPLE_IP}:443": 3})

    def test_to_visited(self):
        conns = [("tcp", EXAMPLE_IP, 443, "1"), ("udp", EXAMPLE_IP, 443, "2"), ("tcp", "9.9.9.9", 443, "3")]
        self.assertEqual(ie.to_visited(conns, self.visited), {"1"})


class Settle(unittest.TestCase):
    def run_settle(self, takes, limit):
        now = [0.0]
        seq = iter(takes)
        last = [[]]

        def take():
            last[0] = next(seq, last[0])
            return last[0]

        def sleep(s):
            now[0] += s
        return ie.settle({EXAMPLE_IP}, limit, take=take, sleep=sleep, clock=lambda: now[0])

    def test_clears_when_the_keep_alive_closes(self):
        open_ = [("tcp", EXAMPLE_IP, 443, "201")]
        self.assertEqual(self.run_settle([open_] * 7 + [[]], 120), (7.0, True))

    def test_nothing_to_wait_for(self):
        self.assertEqual(self.run_settle([[("tcp", MODEL_IP, 8080, "1")]], 120), (0.0, True))

    def test_bounded(self):
        self.assertEqual(self.run_settle([[("tcp", EXAMPLE_IP, 443, "201")]], 5), (5.0, False))


class FakeDevTools(http.server.BaseHTTPRequestHandler):
    pages = []
    calls = []

    def log_message(self, *a):
        pass

    def reply(self, body):
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.calls.append(("GET", self.path))
        if self.path == "/json/list":
            return self.reply(self.pages)
        if self.path.startswith("/json/close/"):
            tid = self.path.rsplit("/", 1)[1]
            self.pages[:] = [p for p in self.pages if p["id"] != tid]
            return self.reply("Target is closing")
        self.send_error(404)

    def do_PUT(self):
        self.calls.append(("PUT", self.path))
        if self.path == "/json/new?about:blank":
            p = {"id": "BLANK", "type": "page", "url": "about:blank"}
            self.pages.append(p)
            return self.reply(p)
        self.send_error(405)


class BlankBrowser(unittest.TestCase):
    def setUp(self):
        self.srv = http.server.HTTPServer(("127.0.0.1", 0), FakeDevTools)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        FakeDevTools.calls = []

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()

    def test_opens_blank_and_closes_the_test_page(self):
        FakeDevTools.pages = [{"id": "A", "type": "page", "url": "https://example.com/"},
                              {"id": "W", "type": "service_worker", "url": "https://example.com/sw.js"}]
        out = ie.blank_browser([self.srv.server_port])
        self.assertIn("closed 1 page(s), about:blank open", out)
        self.assertEqual([p["url"] for p in FakeDevTools.pages if p["type"] == "page"], ["about:blank"])
        # the blank tab is opened before the last page closes, so the browser window stays up
        self.assertLess(FakeDevTools.calls.index(("PUT", "/json/new?about:blank")),
                        FakeDevTools.calls.index(("GET", "/json/close/A")))

    def test_already_blank(self):
        FakeDevTools.pages = [{"id": "B", "type": "page", "url": "about:blank"}]
        self.assertIn("closed 0 page(s)", ie.blank_browser([self.srv.server_port]))
        self.assertEqual(FakeDevTools.calls, [("GET", "/json/list")])

    def test_unreachable_or_absent(self):
        self.assertEqual(ie.blank_browser([]), "no Chromium running")
        port = self.srv.server_port
        self.tearDown()
        self.assertIn("could not reset", ie.blank_browser([port]))
        self.setUp()


if __name__ == "__main__":
    unittest.main()
