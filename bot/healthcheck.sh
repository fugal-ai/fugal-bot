#!/bin/sh
# Healthy = Hermes's agent API answers /health (no key needed) AND its web chat answers AND the
# desktop bridge serves noVNC. Each is probed on the address it is bound to (API_BIND, WEBAPP_BIND:
# the container's own address in compose.yaml, 127.0.0.1 in the Cathedral layout), never assumed
# to be loopback.
#
# The web chat is checked for liveness only: /api/status answers 200, or 401 when the sign-in gate
# is on (it is whenever the page has a public origin). Sign-in itself is the proxy's test.
set -eu
api="${API_BIND:-127.0.0.1}"
web="${WEBAPP_BIND:-127.0.0.1}"
vnc="${NOVNC_LISTEN:-127.0.0.1:6080}"
vnc_host="${vnc%:*}"
case "$vnc_host" in "" | 0.0.0.0) vnc_host=127.0.0.1 ;; esac
vnc_port="${vnc##*:}"

fail() { echo "unhealthy: $*" >&2; exit 1; }
code() { curl -q -s -o /dev/null -w '%{http_code}' --max-time 5 "$1" 2>/dev/null || true; }

c=$(code "http://$api:8642/health")
[ "$c" = 200 ] || fail "agent API http://$api:8642/health answered ${c:-nothing}"
c=$(code "http://$web:9120/api/status")
case "$c" in 200 | 401) ;; *) fail "web chat http://$web:9120/api/status answered ${c:-nothing}" ;; esac
c=$(code "http://$vnc_host:$vnc_port/vnc.html")
[ "$c" = 200 ] || fail "desktop http://$vnc_host:$vnc_port/vnc.html answered ${c:-nothing}"
