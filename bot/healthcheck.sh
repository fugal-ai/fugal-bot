#!/bin/sh
# Healthy = Hermes's agent API answers /health with {"status":"ok"} (no key needed) AND its web
# chat answers /api/status (public in Hermes) with 200 AND the desktop bridge serves noVNC. Each is
# probed on the address it is bound to, never assumed to be loopback: API_BIND / WEBAPP_BIND (the
# container's own address in compose.yaml, 127.0.0.1 in the Cathedral layout); the agent API is on
# 127.0.0.1 when ENABLE_OPENAI_API=false (the same rule as start-hermes.sh).
set -eu
api="${API_BIND:-127.0.0.1}"
[ "${ENABLE_OPENAI_API:-}" = "false" ] && api=127.0.0.1
web="${WEBAPP_BIND:-127.0.0.1}"
vnc="${NOVNC_LISTEN:-127.0.0.1:6080}"
vnc_host="${vnc%:*}"
case "$vnc_host" in "" | 0.0.0.0) vnc_host=127.0.0.1 ;; esac
vnc_port="${vnc##*:}"

fail() { echo "unhealthy: $*" >&2; exit 1; }
code() { curl -q -s -o /dev/null -w '%{http_code}' --max-time 5 "$1" 2>/dev/null || true; }

body=$(curl -q -s -f --max-time 5 "http://$api:8642/health" 2>/dev/null || true)
printf '%s' "$body" | grep -q '"status": *"ok"' || fail "agent API http://$api:8642/health did not answer {\"status\":\"ok\"}"
c=$(code "http://$web:9120/api/status")
[ "$c" = 200 ] || fail "web chat http://$web:9120/api/status answered ${c:-nothing}"
c=$(code "http://$vnc_host:$vnc_port/vnc.html")
[ "$c" = 200 ] || fail "desktop http://$vnc_host:$vnc_port/vnc.html answered ${c:-nothing}"
