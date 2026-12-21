#!/bin/sh
# Offline test of the proxy's Caddyfile (proxy/entrypoint.sh) with the pinned Caddy image:
#   1. the rendered Caddyfile is valid in four modes: default; ENABLE_OPENAI_API=false with
#      HERMES_AUTH_STYLE=session-token; GATE_SSO=on with a public hostname; loopback upstreams;
#   2. with stub upstreams (a gate that lets everything through, a Webapp that answers
#      "webapp-stub"), every refused route gets the proxy's own 403, also %-encoded, with a
#      trailing slash or a dot segment, and the reads the Webapp needs still pass.
# No network (--network none), no Hermes, no secrets: the sign-in token is random, made inside
# the container's tmpfs and gone with it. Needs Docker and the Caddy image (proxy/Dockerfile's FROM).
#   sh scripts/proxy-rules-test.sh
set -eu

if [ "${PROXY_RULES_IN_CONTAINER:-}" != 1 ]; then
  root=$(cd "$(dirname "$0")/.." && pwd)
  img=$(sed -n 's/^FROM \(caddy@sha256:[0-9a-f]\{64\}\).*/\1/p' "$root/proxy/Dockerfile")
  [ -n "$img" ] || { echo "no pinned caddy image in proxy/Dockerfile" >&2; exit 2; }
  exec docker run --rm --network none --user 1001:1001 --read-only --memory 256m \
    --tmpfs /tmp:rw,exec,mode=1777,size=16m -e PROXY_RULES_IN_CONTAINER=1 \
    -v "$root/proxy/entrypoint.sh:/src/entrypoint.sh:ro" \
    -v "$root/scripts/proxy-rules-test.sh:/src/test.sh:ro" \
    --entrypoint sh "$img" /src/test.sh
fi

# ---- inside the Caddy container ------------------------------------------------------
fails=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }

head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n' > /tmp/hermes.token
export HERMES_TOKEN_FILE=/tmp/hermes.token ACCESS_PASSWORD=offline-test-password
export XDG_DATA_HOME=/tmp/data XDG_CONFIG_HOME=/tmp/config
# The entrypoint ends in `exec caddy run --config /tmp/Caddyfile`: this stand-in validates the
# file instead, or adds the stub upstreams to it and runs it.
mkdir -p /tmp/shim
cat > /tmp/shim/caddy <<'SHIM'
#!/bin/sh
[ "$1" = run ] || exec /usr/bin/caddy "$@"
if [ "$SHIM_MODE" = validate ]; then
  exec /usr/bin/caddy validate --config /tmp/Caddyfile --adapter caddyfile
fi
cat >> /tmp/Caddyfile <<'STUBS'
http://:9000 {
	bind 127.0.0.1
	respond /_gate/check 200
	respond 404
}
http://:9120 {
	bind 127.0.0.1
	respond "webapp-stub {method} {uri}" 200
}
http://:8642 {
	bind 127.0.0.1
	respond "api-stub" 200
}
http://:6080 {
	bind 127.0.0.1
	respond "desktop-stub" 200
}
STUBS
exec /usr/bin/caddy "$@"
SHIM
chmod 0755 /tmp/shim/caddy
export PATH="/tmp/shim:$PATH"

LOOPBACK="GATE_UPSTREAM=127.0.0.1:9000 GATEWAY_UPSTREAM=127.0.0.1:9120 API_UPSTREAM=127.0.0.1:8642 DESKTOP_UPSTREAM=127.0.0.1:6080 PROXY_LISTEN_HOST=127.0.0.1"
for mode in \
  "" \
  "ENABLE_OPENAI_API=false HERMES_AUTH_STYLE=session-token" \
  "GATE_SSO=on GATE_LOGIN_URL=https://example.com/bot/login GATE_PARENT_ORIGIN=https://example.com PUBLIC_HOSTNAME=bot-1.example.com BIND_ADDRESS=0.0.0.0" \
  "$LOOPBACK"; do
  # shellcheck disable=SC2086
  if out=$(timeout 60 env SHIM_MODE=validate $mode sh /src/entrypoint.sh 2>&1); then
    pass "caddy validate: ${mode:-default}"
  else
    fail "caddy validate: ${mode:-default}"; echo "$out" | tail -5
  fi
done

# shellcheck disable=SC2086
env SHIM_MODE=run $LOOPBACK sh /src/entrypoint.sh >/tmp/caddy.log 2>&1 &
i=0
until printf 'GET /_proxy/health HTTP/1.0\r\nHost: 127.0.0.1:8081\r\n\r\n' | nc -w 2 127.0.0.1 8081 2>/dev/null | grep -q '^ok'; do
  i=$((i + 1)); [ "$i" -gt 50 ] && { cat /tmp/caddy.log; echo "FAIL  the proxy did not start"; exit 1; }; sleep 0.2
done

# One raw request (paths go out exactly as written: no client-side normalising). The pause
# keeps nc's sending side open: a client that closes it at once looks gone to Caddy, which then
# cancels the proxied request (499).
req() {
  { printf '%s %s HTTP/1.1\r\nHost: 127.0.0.1:8443\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}' "$1" "$2"
    sleep 0.3; } | nc -w 5 127.0.0.1 8443 2>/dev/null | tr -d '\r'
}

# block = the proxy's own 403; pass = the request reached the Webapp stub.
while read -r want method path; do
  case "$want" in ""|\#*) continue ;; esac
  out=$(req "$method" "$path")
  code=$(printf '%s\n' "$out" | head -1 | cut -d' ' -f2)
  case "$want" in
    block) case "$out" in *"not available in Fugal Bot"*) [ "$code" = 403 ] && { pass "403  $method $path"; continue; } ;; esac ;;
    pass) case "$out" in *"webapp-stub"*) [ "$code" = 200 ] && { pass "pass $method $path"; continue; } ;; esac ;;
  esac
  fail "want $want: $method $path (got ${code:-no answer})"
done <<'CASES'
# install, update and fetch routes, every method
block POST /api/skills/hub/install
block GET /api/skills/hub/search
block POST /api/hermes/update
block POST /api/mcp/catalog/install
block POST /api/messaging/telegram/onboarding/start
block POST /api/tools/toolsets/browser/post-setup
block POST /api/memory/providers/honcho/setup
block PUT /api/messaging/platforms/telegram
block PUT /api/tools/toolsets/web
pass GET /api/messaging/platforms
pass GET /api/tools/toolsets
# settings that write ~/.hermes/.env or auth.json: write methods only
block PUT /api/env
block DELETE /api/env
block PUT /api/env/
block PUT /api/%65nv
block PUT /api/x/../env
block PATCH /api/env
pass GET /api/env
pass POST /api/env/reveal
block PUT /api/tools/toolsets/web/env
block PUT /api/tools/toolsets/web/env/
block PUT /api/tools/toolsets/web%2Fenv
block PUT /api/tools/toolsets/web/%65nv
pass PUT /api/tools/toolsets/web/provider
block PUT /api/memory/providers/holographic/config
block PUT /api/memory/providers/holographic/config/
block PUT /api/memory/providers/holographic/c%6Fnfig
pass GET /api/memory/providers/holographic/config
pass GET /api/memory/providers
block POST /api/providers/custom-endpoints
block POST /api/providers/custom-endpoints/
block DELETE /api/providers/custom-endpoints/bot
pass GET /api/providers/custom-endpoints
block PUT /api/config/raw
block PUT /api/config/raw/
block PUT /api/config/r%61w
pass GET /api/config/raw
pass GET /api/config
block POST /api/providers/oauth/openai-codex/start
block POST /api/providers/oauth/nous/submit
block POST /api/providers/oauth/nous/st%61rt
pass GET /api/providers/oauth
pass GET /api/providers/oauth/nous/poll/s1
block DELETE /api/providers/oauth/nous
block DELETE /api/providers/oauth/sessions/s1
block DELETE /api/providers/oauth/nous/accounts/e1
pass GET /api/providers/oauth/nous/accounts
pass GET /api/providers/oauth/nous/handoff
# the model picker and the shared-metrics consent: write methods only
block POST /api/model/set
block POST /api/model/set/
block POST /api/model/s%65t
pass GET /api/model/info
pass GET /api/model/options
block PUT /api/shared-metrics/consent
block PUT /api/shared-metrics/consent/
block PUT /api/shared-metrics/c%6Fnsent
pass GET /api/shared-metrics/consent
# local models, the messaging relay and platform tests, gateway connections, web access:
# write methods only
block POST /api/local-models/sideload
block POST /api/local-models/server
block POST /api/local-models/activate
block POST /api/local-models/eject
block POST /api/local-models/download/pause
block DELETE /api/local-models/models/m1
block POST /api/local-m%6Fdels/sideload
pass GET /api/local-models/status
pass GET /api/local-models/hardware
pass GET /api/local-models/catalog
pass GET /api/local-models/jobs
pass GET /api/local-models/search?q=qwen
block POST /api/messaging/platforms/telegram/test
block POST /api/messaging/relay/telegram/link
block DELETE /api/messaging/relay/telegram/accounts/42
block POST /api/messaging/r%65lay/telegram/link
pass GET /api/messaging/relay
pass GET /api/messaging/relay/link/abc
pass GET /api/messaging/platforms/signature
block POST /api/gateway-connections
block DELETE /api/gateway-connections/c1
block POST /api/gateway-connections/launch-mode
block POST /api/gateway-connections/last-used
block POST /api/gateway-connections/c1/primary
block POST /api/gateway-connections/c1/test
block POST /api/gateway-connections/c1/oauth/start
block POST /api/gateway-connections/c1/ssh
block POST /api/gateway-c%6Fnnections/c1/test
pass GET /api/gateway-connections/c1/oauth
pass GET /api/gateway-connections/c1/ssh
block POST /api/webapp-access/start
block POST /api/webapp-access/stop
block POST /api/webapp-access/restart
pass GET /api/webapp-access/status
block POST /api/credentials/pool
block DELETE /api/credentials/pool/openrouter/1
pass GET /api/credentials/pool
# MCP servers: write methods only
block POST /api/mcp/servers
block POST /api/mcp/servers/
block PUT /api/mcp/servers
block DELETE /api/mcp/servers/fetch
block PUT /api/mcp/servers/fetch/enabled
block PUT /api/mcp/servers/fetch/tools
block POST /api/mcp/servers/fetch/test
block POST /api/mcp/servers/fetch/auth
block DELETE /api/mcp/oauth/flows/abc
block POST /api/m%63p/servers
block POST /api/mcp/%73ervers
pass GET /api/mcp/servers
pass GET /api/mcp/catalog
# cloud, pairing, imports: every method
block GET /api/cloud/machines
block POST /api/cloud/machines/refresh
block POST /api/cloud/agents/a1/start
block GET /api/cloud
block GET /api/cloud/
block GET /api/cl%6Fud/agents
block GET /api/pairing
block GET /api/pairing/
block POST /api/pairing/approve
block POST /api/pairing/clear-pending
block POST /api/p%61iring/revoke
block POST /api/ops/import
block POST /api/ops/import/
block POST /api/ops/import-upload
block POST /api/ops/%69mport
block POST /api/profiles/import
block POST /api/profiles/import/
block POST /api/profiles/%69mport
block POST /api/ops/transfer/chunk
block POST /api/ops/transfer/restore
block POST /api/ops/transfer/restore/
block POST /api/ops/tr%61nsfer/chunk
pass GET /api/ops/backup/chunk
block POST /api/ops/debug-share
block POST /api/ops/debug-share/
block POST /api/ops/debug%2Dshare
# Hermes's own gateway restart and backend move: every method
block POST /api/gateway/restart
block POST /api/gateway/start
block POST /api/gateway/stop
block POST /api/gateway/drain
block POST /api/gateway/restart/
block POST /api/gateway/r%65start
block GET /api/gateway/migrate/plan
block POST /api/gateway/migrate
block POST /api/gateway/migrate/
block GET /api/gateway/migrate/backends/plan
block GET /api/gateway/migrate/backends/status
block POST /api/gateway/migrate/backends/apply
block POST /api/gateway/migrate/backends/restore
pass GET /api/gateway-connections
pass GET /api/gateway/status
pass POST /api/ops/backup
pass GET /api/profiles
pass POST /api/profiles/work/export
# neighbours the patterns must not catch
pass PUT /api/config
pass POST /api/gateway/restarted
pass POST /api/ops/debug-shares
pass GET /api/envx
pass PUT /api/environment
pass GET /api/mcpx
pass GET /api/pairings-help
pass GET /api/cloudy
pass POST /api/ops/importer
pass POST /api/model/settings
pass POST /api/messaging/relayed
pass POST /api/local-modelsx
pass POST /api/gateway-connectionsx
pass PUT /api/model/moa
pass PUT /api/curator/paused
pass GET /
CASES

if [ "$fails" -gt 0 ]; then echo "$fails check(s) failed"; exit 1; fi
echo "all proxy rule checks passed"
