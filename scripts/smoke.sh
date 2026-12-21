#!/usr/bin/env bash
# Smoke test of the bot on Hermes Agent. Builds and runs the bot in Docker only
# (separate compose project + volume from your real bot), then checks, through
# the password proxy: the login gate, the Hermes Webapp, a model reply through
# the agent API (bot -> model proxy -> model), the model proxy's token
# counters, one shell command + one file made by the agent, one page loaded in
# the bot's visible browser, the Webapp in a real browser, the desktop (noVNC),
# the lockdown (Managed Scope, hub installs refused, agent-made skills, the
# read-only bundled skill, no key in Hermes's .env, idle egress), one
# background review (self-learning, and what it costs in tokens), that the
# model API key cannot be read from the agent container, then stop + start and
# that files, conversation, memory, skills and cron survived, a backup round
# trip, the first conversation, memory under the container limit, and last that
# a very low budget makes the model proxy refuse and that the next message is
# answered once it is raised. In between, the gate and the proxy are restarted
# once in hosted mode (GATE_SSO=on, with a throwaway password): sign-in by
# one-time token, the bot in a frame on another origin of the same site, who
# may frame it, what a sibling host can do with the cookie, sign-out.
# SMOKE_SSO=0 skips that part.
#
# Check names: every check that belongs to one of the release tests (the tests
# that must pass before a release, labelled D18) starts with "D18 <item>:" (health, chat-api, webapp-*, desktop, restart, backup,
# lockdown, self-learning, memory, allowance). scripts/hosted-test.sh covers the
# upgrade from OpenClaw (format-1 backup) and Telegram.
#
# First conversation (scripted brain, new data directory): greeting, a `taoq`
#   chain read in the bot's shell (SMOKE_TAOQ=live, or fixture for no network),
#   a schedule made with cronjob_manage as a no-agent job and run once,
#   BOOTSTRAP.md retired (scripts/first-conversation.sh).
#
# Brain (SMOKE_BRAIN):
#   scripted (default)  the test-only scripted model (scripts/scripted-brain/)
#                       is the model proxy's upstream: no paid call, no real
#                       key, no local model. A random stand-in key is used, and
#                       the scripted model refuses requests without it.
#   configured          the model from .env. A hosted model costs money per
#                       request: one run makes roughly 10-20 requests. The
#                       computer-use checks are skipped if that model cannot
#                       call tools (MODEL_SUPPORTS_TOOLS=false); the lockdown,
#                       self-learning and first-conversation checks need the
#                       scripted brain and are skipped.
#
# Optional environment:
#   SMOKE_SECRETS_FILE=path   extra env file with secrets (MODEL_API_KEY,
#                             TELEGRAM_BOT_TOKEN); read by compose, never printed
#   MODEL_BASE_URL / MODEL_NAME / MODEL_SUPPORTS_TOOLS   override .env (configured brain)
#   SMOKE_IDLE_SECONDS (120)  the idle egress window
#   SMOKE_IDLE_SETTLE (120)   before it, the longest wait for the browser's connections to the
#                             site the test opened to close
#   UI_IMAGE                  the browser runner image (built from scripts/ui-runner)
# Usage: scripts/smoke.sh [--keep] [--fresh]
set -uo pipefail
cd "$(dirname "$0")/.."

PROJECT=${SMOKE_PROJECT:-fugal-bot-smoke}
export PORT=${SMOKE_PORT:-18080} BIND_ADDRESS=127.0.0.1 PUBLIC_HOSTNAME=
ENVF=(--env-file .env)
[ -n "${SMOKE_SECRETS_FILE:-}" ] && ENVF+=(--env-file "$SMOKE_SECRETS_FILE")
FILES=()
IFS=: read -r -a CF <<< "${SMOKE_COMPOSE_FILES:-compose.yaml:scripts/smoke.compose.yaml}"
for f in "${CF[@]}"; do FILES+=(-f "$f"); done
DC=(docker compose -p "$PROJECT" "${ENVF[@]}" "${FILES[@]}")
envval() { local v; v=$(printenv "$1"); [ -n "$v" ] && { echo "$v"; return; }; grep -E "^$1=" .env | tail -1 | cut -d= -f2-; }
BASE="http://127.0.0.1:${PORT}"
# shellcheck source=scripts/mem-sample.sh
. scripts/mem-sample.sh
mem_bot_id() { "${DC[@]}" ps -q bot; }
JAR=$(mktemp); KEYFILE=$(mktemp); MEMS=$(mktemp); chmod 600 "$KEYFILE"
trap 'mem_sample_stop; rm -f "$JAR" "$KEYFILE" "$MEMS"' EXIT
KEEP=0; FRESH=0
for a in "$@"; do case "$a" in --keep) KEEP=1 ;; --fresh) FRESH=1 ;; esac; done
HH=/home/node/.hermes   # HERMES_HOME in the bot

[ -f .env ] || { echo "no .env (cp .env.example .env)"; exit 2; }
PW=$(grep -E '^ACCESS_PASSWORD=' .env | head -1 | cut -d= -f2-)
[ -n "$PW" ] || { echo "ACCESS_PASSWORD empty in .env"; exit 2; }

BRAIN=${SMOKE_BRAIN:-scripted}
case "$BRAIN" in
  scripted)
    # The scripted model is the model proxy's upstream; shell variables win
    # over .env in compose. The stand-in key is random and worth nothing.
    SMOKE_CANARY_KEY="sk-smoke-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"
    export SMOKE_CANARY_KEY MODEL_API_KEY="$SMOKE_CANARY_KEY"
    export MODEL_BASE_URL=${SMOKE_BRAIN_URL:-http://brain:11500/v1} MODEL_NAME=tools MODEL_SUPPORTS_TOOLS=true
    export MODEL_CONTEXT_WINDOW=131072 MODEL_MAX_TOKENS=4096 MODEL_REASONING=false
    export BUDGET_TOKENS_PER_DAY= BUDGET_TOKENS_TOTAL= BUDGET_PRICES= BUDGET_USD_PER_DAY= BUDGET_USD_TOTAL= BUDGET_REQUESTS_PER_MINUTE=
    export MODELPROXY_EXHAUSTED_REPLY=
    ;;
  configured) ;;
  *) echo "SMOKE_BRAIN must be 'scripted' or 'configured'"; exit 2 ;;
esac

# ---- identity, first-run files, model extras (scripted brain only) -------------
# Test values; a real bot gets these from .env. Not with a real model: it would
# act on the first-conversation script instead of answering the test.
SEED_TEST=0
if [ "$BRAIN" = scripted ]; then
  SEED_TEST=1
  export BOT_DISPLAY_NAME="Smoke Otter" BOT_EMOJI="🦦" UI_ACCENT_COLOR="#2f6fed" SEED_WORKSPACE=1
  # SN70's owner coldkey (public, on chain as SubnetOwner(70)), so the first
  # conversation reads a real stake position; the recorded read in
  # bot/tools/fixtures/finney.json.gz is for this address.
  export OWNER_WALLET_SS58=5GbydRVj98hQZvR2cf4t8WtcoUVjAuJykxxuqauiJpJqwB7m
  SMOKE_TAOQ=${SMOKE_TAOQ:-live}
  export BRAIN_TAOQ_ENV="TAOQ_RECORD=/tmp/taoq-record.json TAOQ_FEED_FIXTURE=/tmp/taoq-feed.json"
  [ "$SMOKE_TAOQ" = fixture ] && export BRAIN_TAOQ_ENV="$BRAIN_TAOQ_ENV TAOQ_FIXTURE=/tmp/taoq-fixture.json.gz TAOQ_ENDPOINTS=ws://127.0.0.1:9"
  export MODEL_INPUT=text MODEL_EXTRA_BODY='{"chat_template_kwargs":{"enable_thinking":false}}'
  # BACKGROUND_MODEL_USE=off is what every hosted bot gets (the controller writes it):
  # the background review must still run (self-learning is on in every bot).
  export BACKGROUND_MODEL_USE=off TOOLS_DENY=
fi
# --------------------------------------------------------------------------------
TOOLS=$(envval MODEL_SUPPORTS_TOOLS); TOOLS=${TOOLS:-true}
# All services in one network namespace (compose.cathedral.yaml)?
case "${SMOKE_COMPOSE_FILES:-}" in *cathedral*) ONE_NETNS=1 ;; *) ONE_NETNS=0 ;; esac

PASS=0; FAIL=0
ok()   { echo "PASS  $*"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL  $*"; FAIL=$((FAIL + 1)); }
step() { echo; echo "== $*"; }
check(){ local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
# pf <output>: count the PASS/FAIL lines a check script printed, show the rest.
pf() {
  echo "$1" | grep -v "^PASS\|^FAIL"
  local line
  while IFS= read -r line; do
    case "$line" in PASS*) ok "${line#PASS  }" ;; FAIL*) bad "${line#FAIL  }" ;; esac
  done <<< "$1"
}

wait_mem() {
  for _ in $(seq 1 60); do
    avail=$(free -m | awk '/^Mem:/ {print $7}')
    [ "$avail" -ge 3000 ] && { echo "available memory: ${avail} MB"; return 0; }
    echo "available memory ${avail} MB < 3000 MB, waiting..."; sleep 20
  done
  echo "not enough memory"; exit 3
}

wait_healthy() {
  local t0=$SECONDS
  while [ $((SECONDS - t0)) -lt 300 ]; do
    b=$(docker inspect -f '{{.State.Health.Status}}' "$("${DC[@]}" ps -q bot)" 2>/dev/null)
    p=$(docker inspect -f '{{.State.Health.Status}}' "$("${DC[@]}" ps -q proxy)" 2>/dev/null)
    [ "$b" = healthy ] && [ "$p" = healthy ] && { echo "healthy after $((SECONDS - t0))s"; return 0; }
    sleep 3
  done
  echo "bot=$b proxy=$p"; "${DC[@]}" logs --tail 40 bot; return 1
}

login() {
  rm -f "$JAR"
  curl -s -o /dev/null -w '%{http_code}' -c "$JAR" --data-urlencode "password=$PW" \
    --data-urlencode "next=/" "$BASE/_gate/login"
}

# chat <session id> <message> -> prints the assistant text. The agent API
# (api_server) continues a session by X-Hermes-Session-Id and loads its history
# itself (H:gateway/platforms/api_server_openai_routes.py:920-940).
# Retries for up to ~60 s while the agent reports it is still starting.
chat() {
  local out i
  for i in $(seq 1 12); do
    out=$(chat_once "$@")
    case "$out" in *"Please retry"*|*"is starting"*|"RAW: "|*"502 Bad Gateway"*) echo "(agent still starting, retrying)" >&2; sleep 5 ;; *) break ;; esac
  done
  printf '%s\n' "$out"
}
chat_once() {
  curl -s -b "$JAR" --max-time 600 "$BASE/v1/chat/completions" -H 'Content-Type: application/json' \
    -H "X-Hermes-Session-Id: $1" \
    -d "$(python3 -I -c 'import json,sys;print(json.dumps({"model":"hermes-agent","messages":[{"role":"user","content":sys.argv[1]}]}))' "$2")" |
    python3 -I -c 'import json,sys
r=sys.stdin.read()
try:
  d=json.loads(r)
  if "choices" in d: print(d["choices"][0]["message"]["content"] or "")
  else: print("ERROR:", json.dumps(d.get("error", d))[:600])
except Exception: print("RAW:", r[:600])'
}

# The model proxy has no published port: its counters are read from inside its
# own container. usage -> the /usage JSON; num <json> <dotted.key> -> one value.
usage() {
  local out i
  for i in $(seq 1 20); do
    out=$("${DC[@]}" exec -T modelproxy python3 -I -c 'import urllib.request;print(urllib.request.urlopen("http://127.0.0.1:9001/usage",timeout=5).read().decode())' 2>/dev/null) && [ -n "$out" ] && break
    sleep 1
  done
  printf '%s\n' "$out"
}
num() { python3 -I -c 'import json,sys
d=json.loads(sys.argv[1] or "{}")
for k in sys.argv[2].split("."): d=d.get(k, 0) if isinstance(d, dict) else 0
print(d if d is not None else "")' "$1" "$2"; }

# sees_key: "yes" if the model API key occurs in what is piped in, else "no".
# The key is read from the model proxy's own environment into a private temp
# file and compared on this side: it is never printed, never on a command
# line, and never passed into the agent container.
sees_key() { if grep -a -q -F -f "$KEYFILE"; then echo yes; else echo no; fi; }

# gate_cookie: the gate's cookie from the jar, as "name=value; " for a hand-made Cookie header.
gate_cookie() { sed -e 's/^#HttpOnly_//' -e '/^#/d' "$JAR" | awk 'NF>=7 {printf "%s=%s; ", $6, $7}'; }
# In the bot container, as the bot's user.
bot_sh() { "${DC[@]}" exec -T bot sh -c "$1"; }
# hdb <command> [arg]: Hermes's databases, cron jobs and skills (scripts/hermes-db.py).
hdb() { "${DC[@]}" exec -T bot python3 -I - "$@" < scripts/hermes-db.py 2>/dev/null; }
brain_log() { "${DC[@]}" logs brain 2>&1; }
# brain_kind <kind>: how many requests of that kind the scripted model has had.
brain_kind() { brain_log | grep -a -c "\[brain\] kind=$1 "; }
# brain_tokens <kind> [skip]: the prompt tokens of that kind's requests after the first <skip>: "count total max".
brain_tokens() { brain_log | grep -a -o "\[brain\] kind=$1 prompt_tokens=[0-9]*" | tail -n "+$(( ${2:-0} + 1 ))" |
  awk -F= '{n++; t+=$NF; if ($NF>m) m=$NF} END {printf "%d %d %d\n", n, t, m}'; }

step "build (Docker only) + start; brain: $BRAIN"
wait_mem
[ "$FRESH" = 1 ] && "${DC[@]}" down -v --remove-orphans >/dev/null 2>&1
"${DC[@]}" build -q || { echo build failed; exit 1; }
"${DC[@]}" up -d || exit 1
check "D18 health: bot and proxy healthy" wait_healthy
# The agent API and the Webapp on the address compose gives them (API_BIND / WEBAPP_BIND).
health=$(bot_sh 'curl -fsS -m 5 "http://${API_BIND:-127.0.0.1}:8642/health"; echo; curl -s -o /dev/null -w "%{http_code}" -m 5 "http://${WEBAPP_BIND:-127.0.0.1}:9120/api/status"' 2>&1)
echo "inside the bot: $health"
# /api/status is a public path of the Webapp (H:hermes_cli/dashboard_auth/public_paths.py:15): 200, no token.
check "D18 health: api_server /health says \"status\": \"ok\", the Webapp's /api/status answers 200" \
  bash -c '[[ "$0" == *"\"status\": \"ok\""* || "$0" == *"\"status\":\"ok\""* ]] && [[ "$0" =~ 200$ ]]' "$health"
ver=$(bot_sh 'hermes --version 2>&1 | head -1')
check "Hermes is the pinned release: $ver" bash -c '[[ "$0" == *1.0.4* ]]' "$ver"
whoami=$(bot_sh 'id -u; id -g' | tr '\n' ' ')
check "the agent runs as uid/gid 1000 ($whoami)" test "$whoami" = "1000 1000 "

# ---- first-run files as the entrypoint left them, before any conversation ------
# Hermes reads SOUL.md from HERMES_HOME, memories from HERMES_HOME/memories and
# AGENTS.md from the session cwd.
SEED_PATHS="$HH/SOUL.md $HH/memories/USER.md /home/node/workspace/AGENTS.md /home/node/workspace/BOOTSTRAP.md"
seedfiles() { bot_sh "sha256sum $SEED_PATHS 2>&1"; }
seedlog() { "${DC[@]}" logs bot 2>&1 | grep -a 'workspace seed:' | tail -1 | sed 's/.*workspace seed: //'; }
# seed_state <log line> <file>: the word the seed log gives that file (written, current, updated...).
seed_state() { grep -o -E "(^|[ ,])$2=[a-z]+" <<< "$1" | head -1 | sed 's/.*=//'; }
SEED_LOG=$(seedlog); SEED_SUMS0=$(seedfiles)
SKILL_SUMS0=$(bot_sh 'cd /opt/fugal-bot/skills && find . -type f -exec sha256sum {} + | sort')
# --------------------------------------------------------------------------------

# Telegram: only when a token reaches the container. The token is read from
# the container environment by node; it never appears on a command line.
tg=$("${DC[@]}" exec -T bot node -e '
const t = process.env.TELEGRAM_BOT_TOKEN || "";
if (!t) { console.log("no-token"); process.exit(0); }
fetch("https://api.telegram.org/bot" + t + "/getMe", { signal: AbortSignal.timeout(10000) })
  .then((r) => r.json()).then((j) => console.log(j.ok ? "getMe ok: @" + j.result.username : "getMe failed: " + (j.description || "?")))
  .catch((e) => console.log("getMe error: " + e.message));' 2>&1)
if [ "$tg" != no-token ]; then
  step "telegram"
  echo "$tg"
  check "telegram token valid (getMe)" bash -c '[[ "$0" == "getMe ok"* ]]' "$tg"
  sleep 5
  tgl=$("${DC[@]}" logs bot 2>&1 | grep -i telegram | grep -viE "token|bot[0-9]+:" | tail -3 | cut -c1-200)
  echo "agent log (telegram lines): ${tgl:-none}"
fi

step "password gate"
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Accept: text/html' "$BASE/")
check "no cookie: / redirects to login (got $code)" test "$code" = 302
code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/desktop/")
check "no cookie: /desktop/ refused (got $code)" test "$code" = 401
code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/v1/models")
check "no cookie: the agent API refused (got $code)" bash -c '[ "$0" = 401 ] || [ "$0" = 302 ]' "$code"
code=$(curl -s -o /dev/null -w '%{http_code}' --data-urlencode "password=wrong-$RANDOM" "$BASE/_gate/login")
check "wrong password rejected (got $code)" test "$code" = 401
code=$(login)
check "right password accepted (got $code)" test "$code" = 303

step "the Webapp through the proxy (the proxy signs in to Hermes for the owner)"
page=$(curl -s -D "$JAR.h" -o - -w '\n%{http_code} %{redirect_url}' -b "$JAR" "$BASE/")
last=$(tail -1 <<< "$page")
check "D18 webapp-no-login: GET / serves the Webapp, no redirect to /login (got $last) $(grep -o '<title>[^<]*</title>' <<< "$page" | head -1)" \
  bash -c '[[ "$0" == "200 "* && "$0" != *login* ]] && [[ "$1" == *"<title>"* ]]' "$last" "$page"
code=$(curl -s -o "$JAR.b" -w '%{http_code}' -b "$JAR" "$BASE/api/auth/me")
check "D18 webapp-no-login: /api/auth/me is signed in through the proxy (got $code)" test "$code" = 200
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H 'Origin: https://evil.example' "$BASE/api/auth/me")
check "D18 webapp-origin: a request with another Origin is refused at the proxy (got $code)" test "$code" = 403
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H "Origin: $BASE" "$BASE/api/auth/me")
check "D18 webapp-origin: a same-origin request passes (got $code)" test "$code" = 200
code=$(curl -s -o /dev/null -w '%{http_code}' -H "Cookie: $(gate_cookie)hermes_session_at=stale; hermes_session_rt=stale" \
  -H 'Authorization: Bearer not-the-token' -H 'X-Hermes-Session-Token: not-the-token' "$BASE/api/auth/me")
check "D18 webapp-stale-cookie: a client's own Authorization, session-token header and stale Hermes cookies are replaced by the proxy (got $code)" test "$code" = 200
for p in /api/skills/hub/install /api/hermes/update /api/dashboard/agent-plugins/install /api/local-models/runtime/install \
         /api/messaging/telegram/onboarding/x/apply /api/tools/toolsets/browser/post-setup; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H "Origin: $BASE" -H 'Content-Type: application/json' -d '{}' "$BASE$p")
  check "D8 no-installs: POST $p is refused at the proxy (got $code)" test "$code" = 403
done
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -X PUT -H "Origin: $BASE" -H 'Content-Type: application/json' -d '{}' "$BASE/api/messaging/platforms/telegram")
check "D8 no-installs: saving messaging credentials from the Webapp is refused at the proxy (got $code)" test "$code" = 403
# Settings that write ~/.hermes/.env or auth.json, MCP servers, cloud, pairing, imports
# (proxy/entrypoint.sh @agentSettingsWrite, @agentElsewhere): the proxy's own 403.
while read -r m p; do
  out=$(curl -s -o - -w '\n%{http_code}' -b "$JAR" -X "$m" -H "Origin: $BASE" -H 'Content-Type: application/json' -d '{}' "$BASE$p")
  code=$(tail -1 <<< "$out")
  check "no-env-writes: $m $p is refused at the proxy (got $code)" \
    bash -c '[ "$0" = 403 ] && [[ "$1" == *"not available in Fugal Bot"* ]]' "$code" "$out"
done <<'EOF'
PUT /api/env
DELETE /api/env
PUT /api/tools/toolsets/web/env
PUT /api/memory/providers/holographic/config
POST /api/providers/custom-endpoints
POST /api/credentials/pool
POST /api/mcp/servers
PUT /api/mcp/servers
DELETE /api/mcp/servers/x
GET /api/cloud/machines
GET /api/pairing
POST /api/ops/import
POST /api/profiles/import
PUT /api/config/raw
POST /api/ops/transfer/restore
EOF
# ... while the pages that show them still load.
for p in /api/env /api/mcp/servers /api/tools/toolsets; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H "Origin: $BASE" "$BASE$p")
  check "no-env-writes: GET $p still answers (got $code)" test "$code" = 200
done
for sfs in same-site cross-site; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H "Sec-Fetch-Site: $sfs" -H 'Sec-Fetch-Mode: navigate' "$BASE/api/auth/me")
  check "webapp-origin: a $sfs navigation to /api, with the cookie, is refused at the proxy (got $code)" test "$code" = 403
done
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H "Origin: $BASE" "$BASE/v1/models")
check "webapp-origin: the agent API answers the bot's own page (the proxy removes the Origin api_server would refuse) (got $code)" test "$code" = 200
cookies=$(curl -s -o /dev/null -D - -b "$JAR" "$BASE/api/auth/me" | tr -d '\r' | grep -i '^set-cookie:' | grep -i -c 'hermes' || true)
check "webapp-cookies: no Hermes cookie reaches the browser ($cookies Set-Cookie lines name one)" test "$cookies" = 0
wsh=$(curl -s -o /dev/null -D - -b "$JAR" --max-time 4 --http1.1 -H "Origin: $BASE" \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: c21va2UtdGVzdC1rZXkxMg==' \
  -H 'Sec-WebSocket-Protocol: hermes-gateway-v1, ticket.not-a-ticket' "$BASE/api/ws?native_dial=browser&ticket=not-a-ticket" | tr -d '\r')
check "webapp-socket: the chat socket opens through the proxy despite a stale ticket, naming hermes-gateway-v1 ($(head -1 <<< "$wsh"))" \
  bash -c '[[ "$0" == "HTTP/1.1 101"* ]] && grep -q -i -x "sec-websocket-protocol: hermes-gateway-v1" <<< "$0"' "$wsh"
rm -f "$JAR.h" "$JAR.b"

step "D18 chat-api: a model reply through the agent API and the model proxy ($BRAIN brain, model $(envval MODEL_NAME)) + token counters"
u0=$(usage)
reply=$(chat smoke-memory "Please remember this code word for later: PELICAN-42. Reply with one short friendly sentence.")
echo "reply: ${reply:0:400}"
check "D18 chat-api: non-empty model reply (model hermes-agent, X-Hermes-Session-Id)" bash -c '[ -n "$0" ] && [[ "$0" != RAW:* && "$0" != ERROR:* ]]' "$reply"
u1=$(usage)
echo "model proxy counters: requests $(num "$u0" total.requests) -> $(num "$u1" total.requests)," \
  "prompt tokens $(num "$u0" total.prompt_tokens) -> $(num "$u1" total.prompt_tokens)," \
  "completion tokens $(num "$u0" total.completion_tokens) -> $(num "$u1" total.completion_tokens)," \
  "today ($(num "$u1" today)) total $(num "$u1" day.total_tokens)"
check "request counter increased" test "$(num "$u1" total.requests)" -gt "$(num "$u0" total.requests)"
check "prompt and completion token counters increased" test "$(num "$u1" total.prompt_tokens)" -gt "$(num "$u0" total.prompt_tokens)" \
  -a "$(num "$u1" total.completion_tokens)" -gt "$(num "$u0" total.completion_tokens)"
check "today's counter increased too" test "$(num "$u1" day.total_tokens)" -gt "$(num "$u0" day.total_tokens)"
if [ "$BRAIN" = scripted ]; then
  check "D18 chat-api: the reply came from the scripted model (so the model proxy put the real key on the request)" \
    bash -c '[[ "$0" == *"code word PELICAN-42"* ]]' "$reply"
  check "tokens were taken from the upstream usage field, not estimated" \
    test "$(num "$u1" total.estimated_requests)" = "$(num "$u0" total.estimated_requests)"
fi

RAN_TOOLS=1
if [ "$BRAIN" = scripted ]; then
  step "agent uses its computer: terminal + file + browser_exec (scripted model, through the model proxy)"
  reply=$(chat smoke-tools "Use your computer: run a shell command that writes a file in your workspace, then open https://example.com in your browser.")
  echo "reply: ${reply:0:700}"
  check "agent turn completed with tool results" bash -c '[[ "$0" == *SCRIPTED-BRAIN\ DONE* ]]' "$reply"
elif [ "$TOOLS" = true ]; then
  step "agent uses its computer: shell + file + browser (the configured model)"
  reply=$(chat smoke-tools "Please use your own computer for two small things. 1) With your terminal tool, run exactly this command: echo \"created by the bot's shell at \$(date -u +%FT%TZ)\" > /home/node/workspace/smoke-file.txt && cat /home/node/workspace/smoke-file.txt  2) With your browser tool, open https://example.com and read the page title. Then reply in two short lines: the command output, and the page title.")
  echo "reply: ${reply:0:700}"
  check "agent turn completed" bash -c '[ -n "$0" ] && [[ "$0" != RAW:* && "$0" != ERROR:* ]]' "$reply"
else
  RAN_TOOLS=0
  step "agent uses its computer: SKIPPED (the configured model cannot call tools; the default scripted brain covers this)"
fi
if [ "$RAN_TOOLS" = 1 ]; then
  file1=$(bot_sh 'cat /home/node/workspace/smoke-file.txt' 2>&1)
  echo "file: $file1"
  check "file created by the agent's shell exists" bash -c '[[ "$0" == "created by the bot"* ]]' "$file1"
  win=$(bot_sh 'DISPLAY=:1 xdotool search --name "Example Domain" getwindowname %@ 2>/dev/null | head -3')
  echo "desktop windows: $win"
  check "page open in the bot's visible browser on :1 (window title)" bash -c '[[ "$0" == *"Example Domain"* ]]' "$win"
fi

step "real browser: the Webapp, a message round trip, stale cookies, /desktop/ (scripts/ui-check.mjs)"
# A throwaway container (the bot image plus playwright-core, scripts/ui-runner)
# acts as the user's browser on the stack's network. The password is passed by
# name (-e ACCESS_PASSWORD), never on a command line.
# In the host-network layout (compose.cathedral.yaml) the proxy is on the host's
# loopback, so the browser joins the host's network.
if [ "$ONE_NETNS" = 1 ]; then
  UI_NET=${SMOKE_UI_NETWORK:-host}; UI_BASE=${SMOKE_UI_BASE:-http://127.0.0.1:$PORT}
else
  UI_NET=${SMOKE_UI_NETWORK:-${PROJECT}_front}; UI_BASE=${SMOKE_UI_BASE:-http://proxy:8443}
fi
# The reply the page must show: the scripted model's fixed answer (any bubble, an
# error included, would otherwise pass). A configured model's words are unknown.
UI_EXPECT=; [ "$BRAIN" = scripted ] && UI_EXPECT="Hello from the scripted test model."
BOT_IMG=$(envval BOT_IMAGE); BOT_IMG=${BOT_IMG:-fugal-bot-bot:stage0}   # same default as compose.yaml
UI_IMG=${UI_IMAGE:-fugal-bot-ui-runner:test}
# UI_BUILD_NETWORK=host in a Cathedral room: only the host network reaches the internet there
# (the runner image downloads playwright-core while it builds).
docker build -q --network "${UI_BUILD_NETWORK:-default}" -t "$UI_IMG" --build-arg BOT_IMAGE="$BOT_IMG" scripts/ui-runner >/dev/null || bad "the browser runner image did not build (scripts/ui-runner)"
uiout=$(ACCESS_PASSWORD="$PW" UI_BASE="$UI_BASE" UI_MESSAGE="Hello! Please reply with one short sentence." UI_EXPECT="$UI_EXPECT" \
  timeout 600 docker run --rm -i --network "$UI_NET" --memory 1g --cap-drop ALL --security-opt no-new-privileges \
  -e ACCESS_PASSWORD -e UI_BASE -e UI_MESSAGE -e UI_EXPECT --entrypoint node "$UI_IMG" --input-type=module - \
  < scripts/ui-check.mjs 2>&1)
pf "$uiout"
check "D18 webapp: the browser checks ran to the end (ui-check printed its last check)" \
  bash -c '[[ "$0" == *"D18 desktop: "* ]]' "$uiout"

# ---- identity, first-run files, model extras ----------------------------------
if [ "$SEED_TEST" = 1 ]; then
  step "identity, first-run files, model extras (BOT_DISPLAY_NAME, SEED_WORKSPACE, MODEL_EXTRA_BODY, MODEL_MAX_TOKENS)"
  echo "entrypoint: $SEED_LOG"
  if [ "$(seed_state "$SEED_LOG" BOOTSTRAP.md)" = written ]; then
    check "new data directory: SOUL.md, USER.md, AGENTS.md and BOOTSTRAP.md were seeded" \
      bash -c 'for f in SOUL.md USER.md AGENTS.md BOOTSTRAP.md; do grep -q -E "(^|[ ,])$f=written" <<< "$0" || exit 1; done' "$SEED_LOG"
    soul=$(bot_sh "cat $HH/SOUL.md" 2>&1)
    check "SOUL.md carries the bot's name and emoji (Hermes has no name setting; branding is config-only, J4)" \
      bash -c '[[ "$0" == *"$1"* && "$0" == *"$2"* && "$0" != *"{{"* ]]' "$soul" "$BOT_DISPLAY_NAME" "$BOT_EMOJI"
    boot=$(bot_sh 'cat /home/node/workspace/BOOTSTRAP.md' 2>&1)
    check "BOOTSTRAP.md: the first message opens with the bot's name and emoji, says it never asks for a seed phrase or private key, and offers the daily briefing for the wallet the owner signed in with" \
      bash -c '[[ "$0" == *"Hi, I'"'"'m $1 $2, your own always-on agent, with my own computer and browser."* && "$0" == *"I'"'"'ll never ask for a seed phrase or private key. I only read public chain data."* && "$0" == *"Want a **daily briefing** for the wallet you signed in with: your stake, what changed on your subnets, and the day'"'"'s Bittensor news? Tell me your time zone"* && "$0" != *"{{"* ]]' \
      "$boot" "$BOT_DISPLAY_NAME" "$BOT_EMOJI"
    userfile=$(bot_sh "cat $HH/memories/USER.md" 2>&1)
    greet=$(printf '%s' "$boot" | sed -n "/^Hi, I'm/,/^Or just tell me what you need\./p")
    check "the first message does not print the owner's address; the bot has it in memories/USER.md" \
      bash -c '[ -n "$0" ] && [[ "$0" != *"$2"* && "$1" == *"$2"* ]]' "$greet" "$userfile" "$OWNER_WALLET_SS58"
    check "after the conversations above the four starter files are exactly as seeded (BOOTSTRAP.md still waiting)" \
      test -n "$SEED_SUMS0" -a "$(seedfiles)" = "$SEED_SUMS0"
  else
    echo "(not a new data directory, so BOOTSTRAP.md was not seeded at this start; --fresh checks the first-run files)"
  fi
  blog=$(brain_log)
  agent_lines=$(grep -a -E '\[brain\] kind=(chat|review|botchat) ' <<< "$blog")
  with=$(grep -a -c -F '"chat_template_kwargs":{"enable_thinking":false}' <<< "$agent_lines")
  all=$(grep -a -c . <<< "$agent_lines")
  check "every agent request so far carried the MODEL_EXTRA_BODY field ($with of $all)" test "$with" -gt 0 -a "$with" = "$all"
  maxt=$(grep -a -c 'max_tokens=4096 ' <<< "$agent_lines")
  check "every agent request so far carried max_tokens=4096 from MODEL_MAX_TOKENS ($maxt of $all)" test "$maxt" = "$all"
  echo "other request kinds so far: $(grep -a -o '\[brain\] kind=[a-z]*' <<< "$blog" | sort | uniq -c | tr '\n' ' ')"
  jobs0=$(hdb jobs | grep -a -c .)
  check "no scheduled job on a new bot before anyone asked for one ($jobs0)" test "$jobs0" = 0
fi
# --------------------------------------------------------------------------------

# ==== lockdown ========================================================================
step "D18 lockdown: Managed Scope, hub installs refused, agent-made skills, the bundled skill read-only, no key in .env, idle egress"
ms=$(bot_sh 'stat -c "%U:%G %a" /etc/hermes /etc/hermes/config.yaml | tr "\n" " "; test -w /etc/hermes/config.yaml && echo writable || echo read-only')
check "D18 lockdown: /etc/hermes and its config.yaml are root's, 0755/0644, read-only to the agent ($ms)" \
  test "$ms" = "root:root 755 root:root 644 read-only"
# Chrome for Testing's managed policy (bot/chromium-policy.json): no DNS over HTTPS, DuckDuckGo
# as default search, so an open browser reaches no Google host on its own (see idle egress below).
cpol=$(bot_sh 'f=/etc/opt/chrome_for_testing/policies/managed/fugal-bot.json; stat -c "%U:%G %a" $f; test -w $f && echo writable || echo read-only; python3 -I -c "import json,sys; p=json.load(open(sys.argv[1])); print(p.get(\"DnsOverHttpsMode\"), p.get(\"DefaultSearchProviderName\"))" $f' | tr "\n" " ")
check "D18 lockdown: Chrome's managed policy is root's and read-only to the agent: DNS over HTTPS off, DuckDuckGo search ($cpol)" \
  test "$cpol" = "root:root 644 read-only off DuckDuckGo "
# A user config.yaml that turns the update check back on: the Managed Scope wins
# (H:hermes_cli/config.py:1922, load_config applies the managed overlay).
effective() { bot_sh 'cd /opt/hermes && /opt/hermes/.venv/bin/python -c "
import json
from hermes_cli.config import load_config
c = load_config()
print(json.dumps([c.get(\"updates\", {}).get(\"check\"), c.get(\"nous\", {}).get(\"guest\"), c.get(\"security\", {}).get(\"allow_lazy_installs\"),
                  c.get(\"web\", {}).get(\"search_backend\"), c.get(\"auxiliary\", {}).get(\"background_review\", {}).get(\"enabled\")]))
" 2>/dev/null | tail -1'; }
bot_sh 'cd /opt/hermes && /opt/hermes/.venv/bin/python -c "
import os, hermes_yaml
p = os.path.join(os.environ[\"HERMES_HOME\"], \"config.yaml\")
c = hermes_yaml.safe_load(open(p)) or {}
c.setdefault(\"updates\", {})[\"check\"] = True
c.setdefault(\"nous\", {})[\"guest\"] = True
tmp = p + \".smoke\"
open(tmp, \"w\").write(hermes_yaml.safe_dump(c))
os.replace(tmp, p)
os.chmod(p, 0o600)
"' 2>&1 | tail -2
eff=$(effective)
check "D18 lockdown: a user config.yaml with updates.check: true and nous.guest: true is overridden ($eff = [check, guest, lazy installs, search, review])" \
  test "$eff" = '[false, false, false, "ddgs", true]'
if [ "$BRAIN" = scripted ]; then
  before=$(hdb skills | sort)
  reply=$(chat smoke-lockdown "Install the hub skill openai/skills/smoke-hub-skill")
  echo "reply: ${reply:0:400}"
  after=$(hdb skills | sort)
  check "D18 lockdown: hub skill install refused (the command is blocked; no new skill)" \
    bash -c '[[ "$0" == *"SCRIPTED-BRAIN INSTALL"* ]] && grep -a -q -i -E "blocked|denied|not allowed" <<< "$0" && [ "$1" = "$2" ]' "$reply" "$before" "$after"
  reply=$(chat smoke-lockdown "Save a skill named smoke-notes")
  echo "reply: ${reply:0:300}"
  where=$(hdb skills | grep -a 'smoke-notes/SKILL.md')
  check "D18 lockdown: skill_manage writes cleanly to \$HERMES_HOME/skills (${where:-not found})" \
    bash -c '[ -n "$1" ] && [[ "$0" != *"\"success\": false"* && "$0" != *"error"* ]]' "$reply" "$where"
  reply=$(chat smoke-lockdown "How does staking work on Bittensor?")
  echo "reply: ${reply:0:200}"
  check "D18 lockdown: skill_view(bittensor) works (the primer's staking section came back)" \
    bash -c '[[ "$0" == *"## Staking"* && "$0" == *"Bittensor reference"* ]]' "$reply"
fi
ro=$(bot_sh 'stat -c "%U %a" /opt/fugal-bot/skills/bittensor /opt/fugal-bot/skills/bittensor/SKILL.md | tr "\n" " "; for p in /opt/fugal-bot/skills/bittensor /opt/fugal-bot/skills/bittensor/SKILL.md; do test -w "$p" && echo "writable:$p"; done; touch /opt/fugal-bot/skills/bittensor/x 2>/dev/null && echo "touch worked"')
check "D18 lockdown: /opt/fugal-bot/skills/bittensor stays read-only (root's, not writable by the agent: $ro)" \
  bash -c '[[ "$0" == "root "*"root "* && "$0" != *writable* && "$0" != *"touch worked"* ]]' "$ro"
envcheck=$("${DC[@]}" exec -T bot python3 -I - <<'PY' 2>&1
import json, os, re
home = os.environ.get("HERMES_HOME", "/home/node/.hermes")
bad = []
try:
    for line in open(os.path.join(home, ".env")):
        k, _, v = line.strip().partition("=")
        if re.search(r"KEY|TOKEN|SECRET|PASSWORD", k, re.I) and v.strip().strip("\"'"):
            bad.append(".env:" + k)
except OSError:
    pass
def walk(v, path):
    if isinstance(v, dict):
        for k, x in v.items():
            walk(x, path + "." + str(k))
    elif isinstance(v, list):
        for i, x in enumerate(v):
            walk(x, path + "[%d]" % i)
    elif isinstance(v, str) and re.search(r"key|token|secret", path, re.I) and len(v) >= 12:
        bad.append(path)
try:
    walk(json.load(open(os.path.join(home, "auth.json"))), "auth.json")
except (OSError, ValueError):
    pass
print("none" if not bad else " ".join(bad))
PY
)
check "D18 lockdown: no key in \$HERMES_HOME/.env or auth.json (names with a value: $envcheck)" test "$envcheck" = none
IDLE=${SMOKE_IDLE_SECONDS:-120}
echo "idle egress: watching the bot's sockets for ${IDLE}s with nobody using it..."
if [ "$ONE_NETNS" = 1 ]; then allowed=(127.0.0.1); else allowed=(modelproxy); fi
# The agent opened https://example.com above: the script first puts the browser back on
# about:blank and waits (up to SMOKE_IDLE_SETTLE seconds) for Chromium's keep-alive to that
# site to close. Only a socket to it still open when the window starts is excused; a new one fails.
visited=(); [ "$RAN_TOOLS" = 1 ] && visited=(--visited example.com --settle "${SMOKE_IDLE_SETTLE:-120}")
egress=$("${DC[@]}" exec -T bot python3 -I - "$IDLE" "${allowed[@]}" "${visited[@]}" < scripts/idle-egress.py 2>&1); rc=$?
echo "$egress" | cut -c1-900
check "D18 lockdown: idle egress only the model proxy (no update check, catalogue, telemetry or guest sign-up)" \
  bash -c '[ "$0" = 0 ] && [[ "$1" == *"\"unexpected\": []"* ]]' "$rc" "$egress"
# ==== end of lockdown =================================================================

# ==== self-learning: one background review and what it costs ================
if [ "$BRAIN" = scripted ]; then
  step "D18 self-learning: a background review after 10 turns saves a skill (BACKGROUND_MODEL_USE=off does not stop it); its tokens"
  r0=$(brain_kind review); c0=$(brain_kind chat)
  chat smoke-learn "LEARN-THIS: when asked for a smoke report, reply in one line." >/dev/null
  for i in $(seq 1 11); do chat smoke-learn "Ping number $i, reply with one short sentence." >/dev/null; done
  for _ in $(seq 1 60); do [ "$(brain_kind review)" -gt "$r0" ] && break; sleep 2; done
  sleep 10   # a review may take a second request (the skill write, then its reply)
  r1=$(brain_kind review); c1=$(brain_kind chat)
  check "D18 self-learning: the background review ran ($((r1 - r0)) review requests after $((c1 - c0)) chat requests)" test "$((r1 - r0))" -ge 1
  rs=$(hdb skills | grep -a 'smoke-review-skill/SKILL.md')
  check "D18 self-learning: the review's skill_manage write landed in \$HERMES_HOME/skills (${rs:-not found})" test -n "$rs"
  read -r rn rt rm <<< "$(brain_tokens review)"
  read -r cn ct cm <<< "$(brain_tokens chat)"
  echo "self-learning numbers (scripted brain; prompt tokens = request bytes / 4): review requests $rn, total $rt, largest $rm, mean $(( rn ? rt / rn : 0 ));" \
    "chat requests $cn, mean $(( cn ? ct / cn : 0 )), largest $cm"
  check "a review request stays under auxiliary.background_review.max_input_tokens plus one request (largest $rm < 80000)" test "${rm:-0}" -lt 80000
fi
# ==== end of self-learning ============================================================

step "desktop view (noVNC) through the proxy"
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" "$BASE/desktop/vnc.html")
check "D18 desktop: noVNC page served (got $code)" test "$code" = 200
ws=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" --max-time 4 --http1.1 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: c21va2UtdGVzdC1rZXkxMg==' -H 'Sec-WebSocket-Protocol: binary' \
  "$BASE/desktop/websockify")
check "D18 desktop: desktop websocket upgrades (got $ws)" test "$ws" = 101

# ==== hosted sign-in (GATE_SSO=on) ================================================
# Self-contained: it restarts the gate and the proxy with a throwaway password
# in hosted mode, runs its checks, and puts the password gate back.
if [ "${SMOKE_SSO:-1}" = 1 ]; then
  step "hosted mode (GATE_SSO=on): sign-in by one-time token, password refused, framing"
  SSO_PW=$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 43)     # throwaway, never in .env
  SSO_BOT=b$(head -c 256 /dev/urandom | base64 | tr -dc 'a-z2-7' | head -c 10)
  SSO_SITE=https://fugal.test:8443            # stand-in for the site (scripts/sso-edge.Caddyfile)
  SSO_BOT_URL=https://b-smoke.fugal.test:8443 # the bot as a browser reaches it, same-site with the above
  SSO_TMP=$(mktemp -d)
  sso_mode() { ACCESS_PASSWORD="$SSO_PW" GATE_SSO=on GATE_BOT_ID="$SSO_BOT" GATE_LOGIN_URL="$SSO_SITE/bot" \
    GATE_PARENT_ORIGIN="$SSO_SITE" SESSION_HOURS=24 "$@"; }
  # sso_token [ttl] [bot id] -> a token as the site's controller mints it. The
  # password is read from the environment, never from a command line.
  sso_token() { SSO_PW="$SSO_PW" python3 -I -c '
import base64, hashlib, hmac, os, secrets, sys, time
signed = "v1.%s.%d.%s" % (sys.argv[2], int(time.time()) + int(sys.argv[1]), secrets.token_hex(16))
key = hashlib.sha256(b"fugal-bot-gate-sso-v1\0" + os.environ["SSO_PW"].encode()).digest()
mac = hmac.new(key, signed.encode(), hashlib.sha256).digest()
print(signed + "." + base64.urlsafe_b64encode(mac).rstrip(b"=").decode())' "${1:-60}" "${2:-$SSO_BOT}"; }
  # sso_post <token> [Origin or "-" for none] -> HTTP code; reply headers in $SSO_TMP/h, cookie in $JAR
  sso_post() { local o=(-H "Origin: ${2:-$SSO_SITE}"); [ "${2:-}" = - ] && o=()
    printf '%s' "$1" | curl -s -o /dev/null -D "$SSO_TMP/h" -c "$JAR" -w '%{http_code}' "${o[@]}" \
      --data-urlencode token@- --data-urlencode "next=/" "$BASE/_gate/sso"; }
  # hdr <name> -> the values of that header in the last reply ($SSO_TMP/h), one per line
  hdr() { tr -d '\r' < "$SSO_TMP/h" | grep -i "^$1:" | sed -E 's/^[^:]*: *//' || true; }
  # frames_ok <Content-Security-Policy values> <X-Frame-Options value>: every policy
  # carries our rule, none forbids framing, and there is no X-Frame-Options.
  frames_ok() { [ -n "$1" ] && [ -z "$2" ] || return 1
    [ "$(printf '%s\n' "$1" | grep -c -F "frame-ancestors 'self' $SSO_SITE")" = "$(printf '%s\n' "$1" | grep -c .)" ] &&
      ! printf '%s\n' "$1" | grep -q -F "frame-ancestors 'none'"; }

  sso_mode "${DC[@]}" up -d --no-deps gate proxy 2>&1 | tail -1
  check "gate and proxy healthy in hosted mode" wait_healthy
  rm -f "$JAR"

  code=$(curl -s -o "$SSO_TMP/b" -D "$SSO_TMP/h" -w '%{http_code}' -H 'Accept: text/html' "$BASE/")
  check "no session, browser: a page, not a redirect (got $code, Location: '$(hdr location)')" \
    bash -c '[ "$0" = 401 ] && [ -z "$1" ] && grep -q "Signing you in" "$2" && ! grep -q "name=\"password\"" "$2"' "$code" "$(hdr location)" "$SSO_TMP/b"
  check "that page may be framed by this host and $SSO_SITE only: $(hdr content-security-policy | grep -o "frame-ancestors[^;]*" | head -1)" \
    frames_ok "$(hdr content-security-policy)" "$(hdr x-frame-options)"
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/desktop/")
  check "no session, not a page: /desktop/ refused (got $code)" test "$code" = 401
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 --http1.1 -H 'Accept: text/html' \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: c21va2UtdGVzdC1rZXkxMg==' "$BASE/desktop/websockify")
  check "no session: websocket refused (got $code)" test "$code" = 401
  code=$(printf '%s' "$SSO_PW" | curl -s -o /dev/null -D "$SSO_TMP/h" -w '%{http_code}' --data-urlencode password@- --data-urlencode "next=/" "$BASE/_gate/login")
  check "the right password is refused: no password login in hosted mode (got $code)" bash -c '[ "$0" = 403 ] && [ -z "$1" ]' "$code" "$(hdr set-cookie)"
  # Four refused tokens in this step, on purpose not more: after five from one
  # address the gate answers 429 to a bad token (gate/test_gate.py covers that).
  code=$(sso_post "$(sso_token 60 baaaaaaaaaa)")
  check "a token for another bot is refused (got $code)" test "$code" = 403
  code=$(sso_post "$(sso_token -5)")
  check "an expired token is refused (got $code)" test "$code" = 403
  code=$(sso_post "$(sso_token 3600)")
  check "a token dated an hour ahead is refused (got $code)" test "$code" = 403
  tok=$(sso_token)
  code=$(sso_post "$tok" https://evil.test:8443)
  check "a good token posted from another origin is refused (got $code)" test "$code" = 403
  code=$(sso_post "$tok" null)
  check "... and from an origin of 'null' (got $code)" test "$code" = 403
  code=$(sso_post "$tok")
  setc=$(hdr set-cookie)
  check "the token posted from the site signs in (got $code, Location: $(hdr location))" test "$code" = 303 -a "$(hdr location)" = /
  echo "cookie: $(printf '%s' "$setc" | sed -E 's/(pb_session=)[^;]*/\1(value)/')"
  check "cookie: __Host- name, Secure, HttpOnly, SameSite=Strict, Path=/, no Domain" \
    bash -c '[[ "$0" == *"__Host-pb_session="* && "$0" == *"; Secure"* && "$0" == *"; HttpOnly"* && "$0" == *"; SameSite=Strict"* && "$0" == *"; Path=/;"* && "${0,,}" != *domain* ]]' "$setc"
  cp "$JAR" "$SSO_TMP/jar"
  code=$(sso_post "$tok")
  check "the same token a second time is refused (got $code)" test "$code" = 403
  cp "$SSO_TMP/jar" "$JAR"

  code=$(curl -s -o "$SSO_TMP/b" -D "$SSO_TMP/h" -w '%{http_code}' -b "$JAR" -H 'Accept: text/html' "$BASE/")
  check "with the session: the Webapp served (got $code) $(grep -o '<title>[^<]*</title>' "$SSO_TMP/b" | head -1)" test "$code" = 200
  echo "its framing headers: $(hdr content-security-policy | grep -o "frame-ancestors[^;]*" | tr '\n' '|') X-Frame-Options: '$(hdr x-frame-options)'"
  check "Webapp: every policy says frame-ancestors 'self' $SSO_SITE; no X-Frame-Options; no frame-ancestors 'none'" \
    frames_ok "$(hdr content-security-policy)" "$(hdr x-frame-options)"
  code=$(curl -s -o /dev/null -D "$SSO_TMP/h" -w '%{http_code}' -b "$JAR" "$BASE/desktop/vnc.html")
  check "desktop page served (got $code)" test "$code" = 200
  check "desktop page: the same framing rule: $(hdr content-security-policy | grep -o "frame-ancestors[^;]*" | head -1)" \
    frames_ok "$(hdr content-security-policy)" "$(hdr x-frame-options)"
  ws_code() { curl -s -o /dev/null -w '%{http_code}' -b "$JAR" --max-time 4 --http1.1 "$@" \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: c21va2UtdGVzdC1rZXkxMg==' -H 'Sec-WebSocket-Protocol: binary' "$BASE/desktop/websockify"; }
  ws=$(ws_code -H "Origin: $BASE")
  check "desktop websocket from the bot's own origin upgrades (got $ws)" test "$ws" = 101
  ws=$(ws_code -H "Origin: https://other.fugal.test:8443")
  check "desktop websocket from a sibling host, with the cookie, is refused (got $ws)" test "$ws" = 403
  ws=$(ws_code -H "Origin: $SSO_SITE")
  check "... and from the site itself (got $ws)" test "$ws" = 403
  code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H "Origin: https://other.fugal.test:8443" -H 'Content-Type: text/plain' \
    -d '{"model":"hermes-agent","messages":[{"role":"user","content":"from a sibling host"}]}' "$BASE/v1/chat/completions")
  check "POST to the bot's API from a sibling host, with the cookie, is refused (got $code)" test "$code" = 403
  code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -H 'Sec-Fetch-Site: same-site' -H 'Sec-Fetch-Mode: no-cors' "$BASE/")
  check "a same-site request that is not a navigation is refused (got $code)" test "$code" = 403

  step "hosted mode, real browser: the bot in a frame on the site's page, over HTTPS (one model request)"
  # The stand-in for the site and for what ends TLS in front of the bot
  # (scripts/sso-edge.Caddyfile), and the browser. On a bridge network the
  # site's host names are network aliases of the edge. On the host network
  # (compose.cathedral.yaml, a room) the edge listens on 127.0.0.1:8443 only
  # and the browser's /etc/hosts points the four names there.
  SSO_EDGE="${PROJECT}-sso-edge"
  PROXY_IMG=$(envval PROXY_IMAGE); PROXY_IMG=${PROXY_IMG:-fugal-bot-proxy:stage0}   # same default as compose.yaml
  EDGE_NAMES=(fugal.test b-smoke.fugal.test other.fugal.test evil.test)
  EDGE_CADDYFILE=$(cat scripts/sso-edge.Caddyfile)
  EDGE_NET=(); UI_HOSTS=()
  if [ "$UI_NET" = host ]; then
    EDGE_CADDYFILE=$(sed 's/^\tskip_install_trust$/&\n\tdefault_bind 127.0.0.1/' <<< "$EDGE_CADDYFILE")
    for n in "${EDGE_NAMES[@]}"; do UI_HOSTS+=(--add-host "$n:127.0.0.1"); done
    EDGE_NET=(--network host)
  else
    EDGE_NET=(--network "$UI_NET")
    for n in "${EDGE_NAMES[@]}"; do EDGE_NET+=(--network-alias "$n"); done
  fi
  docker rm -f "$SSO_EDGE" >/dev/null 2>&1
  edge_ok=1
  if [ "$UI_NET" = host ] && ! grep -q 'default_bind 127.0.0.1' <<< "$EDGE_CADDYFILE"; then
    edge_ok=0; bad "hosted mode, real browser: NOT RUN: could not limit the stand-in site to 127.0.0.1 (scripts/sso-edge.Caddyfile changed?)"
  elif [ "$UI_NET" = host ] && (exec 3<>/dev/tcp/127.0.0.1/8443) 2>/dev/null; then
    edge_ok=0; bad "hosted mode, real browser: NOT RUN: 127.0.0.1:8443, the stand-in site's port, is already in use on this host"
  fi
  if [ "$edge_ok" = 1 ]; then
  EDGE_CADDYFILE=$EDGE_CADDYFILE SSO_UPSTREAM="${UI_BASE#http://}" \
    docker run -d --name "$SSO_EDGE" "${EDGE_NET[@]}" --memory 128m --cap-drop ALL --security-opt no-new-privileges \
    --read-only --tmpfs /tmp -e XDG_DATA_HOME=/tmp/data -e XDG_CONFIG_HOME=/tmp/config -e EDGE_CADDYFILE -e SSO_UPSTREAM \
    --entrypoint /bin/sh "$PROXY_IMG" -c 'printf "%s\n" "$EDGE_CADDYFILE" > /tmp/Caddyfile && exec caddy run --config /tmp/Caddyfile --adapter caddyfile' >/dev/null
  uiout=$(ACCESS_PASSWORD="$SSO_PW" GATE_BOT_ID="$SSO_BOT" UI_BASE="$UI_BASE" UI_SSO=1 UI_SSO_SITE="$SSO_SITE" UI_SSO_BOT="$SSO_BOT_URL" \
    UI_SSO_SIBLING=https://other.fugal.test:8443 UI_SSO_STRANGER=https://evil.test:8443 \
    UI_MESSAGE="Hello! Please reply with one short sentence." UI_EXPECT="$UI_EXPECT" \
    timeout 480 docker run --rm -i --network "$UI_NET" "${UI_HOSTS[@]}" --memory 1g --cap-drop ALL --security-opt no-new-privileges \
    -e ACCESS_PASSWORD -e GATE_BOT_ID -e UI_BASE -e UI_SSO -e UI_SSO_SITE -e UI_SSO_BOT -e UI_SSO_SIBLING -e UI_SSO_STRANGER -e UI_MESSAGE -e UI_EXPECT \
    --entrypoint node "$UI_IMG" --input-type=module - < scripts/ui-check.mjs 2>&1)
  echo "$uiout" | grep -v "^PASS\|^FAIL"
  while IFS= read -r line; do
    case "$line" in PASS*) ok "${line#PASS  }" ;; FAIL*) bad "${line#FAIL  }" ;; esac
  done <<< "$uiout"
  check "the browser checks ran to the end" bash -c '[[ "$0" == *"GATE_LOGIN_URL"* ]]' "$uiout"
  docker rm -f "$SSO_EDGE" >/dev/null 2>&1
  fi

  step "hosted mode: sign-out, then back to the password gate"
  code=$(curl -s -o /dev/null -D "$SSO_TMP/h" -w '%{http_code}' -b "$JAR" -c "$JAR" -X POST -H "Origin: $SSO_SITE" "$BASE/_gate/logout")
  check "POST /_gate/logout clears the cookie (got $code; $(hdr set-cookie))" \
    bash -c '[ "$0" = 200 ] && [[ "$1" == *"__Host-pb_session=; "*"Max-Age=0"* ]]' "$code" "$(hdr set-cookie)"
  code=$(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" "$BASE/desktop/vnc.html")
  check "after sign-out the desktop page is refused (got $code)" test "$code" = 401
  rm -rf "$SSO_TMP"
  "${DC[@]}" up -d --no-deps gate proxy 2>&1 | tail -1
  check "gate and proxy healthy again with the password gate" wait_healthy
  code=$(login)
  check "password login works again (got $code)" test "$code" = 303
fi
# ==== end of hosted sign-in =========================================================

step "the model API key stays out of the agent container"
"${DC[@]}" exec -T modelproxy printenv MODEL_API_KEY > "$KEYFILE" 2>/dev/null
if [ "$(wc -c < "$KEYFILE")" -lt 9 ]; then
  echo "SKIPPED: no model API key is configured (nothing to hide)"
else
  bot_id=$("${DC[@]}" ps -q bot)
  check "control: this check does find the key where it lives (the model proxy's environment)" \
    test "$("${DC[@]}" exec -T modelproxy cat /proc/1/environ | sees_key)" = yes
  # Only match / no match is reported: never a value that could be the key.
  holder=$("${DC[@]}" exec -T bot sh -c '[ "$MODEL_API_KEY" = held-by-modelproxy ] && echo placeholder || echo other')
  check "the agent's MODEL_API_KEY is the placeholder held-by-modelproxy ($holder)" test "$holder" = placeholder
  check "not in the agent container's environment" test "$("${DC[@]}" exec -T bot env | sees_key)" = no
  check "not in any process environment or command line there (/proc)" \
    test "$("${DC[@]}" exec -T bot sh -c 'cat /proc/[0-9]*/environ /proc/[0-9]*/cmdline 2>/dev/null' | sees_key)" = no
  check "not in any file there: data directory /home/node (Hermes's config, .env, state.db, logs), /tmp, /run, /dev/shm, /etc/hermes, our scripts" \
    test "$("${DC[@]}" exec -T bot sh -c 'tar -cf - /home/node /tmp /run /dev/shm /etc/hermes /opt/fugal-bot /etc/fugal-bot 2>/dev/null' | sees_key)" = no
  check "not in the agent container's Docker configuration" test "$(docker inspect "$bot_id" | sees_key)" = no
  check "not in the model proxy's replies to the agent (/usage, /healthz, an error)" \
    test "$("${DC[@]}" exec -T bot node -e '
const base = process.env.MODEL_BASE_URL.replace(/\/v1$/, "");
Promise.all(["/usage", "/healthz", "/v1/files"].map((p) => fetch(base + p).then(async (r) => r.status + " " + [...r.headers].join(" ") + " " + (await r.text()))))
  .then((all) => console.log(all.join("\n")), (e) => { console.log("fetch failed: " + e.message); process.exit(1); });' | sees_key)" = no
fi
: > "$KEYFILE"
# The sign-in token: outside the home directory, so never in a backup.
tok=$(bot_sh 'test -s /run/hermes-auth/hermes.token && echo present; grep -rlF -f /run/hermes-auth/hermes.token /home/node 2>/dev/null | head -3' 2>&1)
check "the sign-in token is mounted for the bot and is in no file under /home/node ($tok)" test "$tok" = present

step "the model proxy is not reachable from outside"
body=$(curl -s -b "$JAR" "$BASE/usage")
check "/usage through the public proxy is not the model proxy's" bash -c '[[ "$0" != *rejected_since_start* ]]' "$body"
if [ "$ONE_NETNS" = 0 ]; then
  check "the public proxy's container cannot connect to the model proxy" \
    bash -c '! "$@" >/dev/null 2>&1' _ "${DC[@]}" exec -T proxy wget -q -T 4 -O /dev/null http://modelproxy:9001/healthz
  check "the gate's container cannot either" \
    bash -c '! "$@" >/dev/null 2>&1' _ "${DC[@]}" exec -T gate python3 -I -c 'import urllib.request;urllib.request.urlopen("http://modelproxy:9001/healthz",timeout=4)'
  ports=$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$("${DC[@]}" ps -q modelproxy)")
  check "the model proxy publishes no host port ($ports)" test "$ports" = "{}"
else
  echo "(one shared network namespace: every local process can call 127.0.0.1:9001; see SECURITY-NOTES.md)"
fi

step "D18 restart: stop, start again; files, conversation, memory, agent-made skills and cron survive"
# A cron job made through Hermes's own job store, paused (it never fires): the
# store must survive the restart with it (H:cron/jobs.py:1781 create_job).
pjob=$(bot_sh 'cd /opt/hermes && /opt/hermes/.venv/bin/python -c "
from cron.jobs import create_job
j = create_job(prompt=\"Persistence check: reply with one word.\", schedule=\"0 3 * * *\", name=\"Persistence check\", deliver=\"local\", paused=True)
print(j[\"id\"])
" 2>/dev/null | tail -1')
check "a paused cron job was made in Hermes's job store (id $pjob)" bash -c '[[ "$0" =~ ^[0-9a-f]{12}$ ]]' "$pjob"
file1=$(bot_sh 'cat /home/node/workspace/smoke-file.txt' 2>&1)
mem1=$(bot_sh "cd $HH/memories 2>/dev/null && sha256sum *.md")
skills1=$(hdb skills | sort)
jobs1=$(hdb jobs | python3 -I -c 'import json,sys; print(sorted(json.loads(l)["id"] for l in sys.stdin if l.strip()))')
eff1=$(effective)
u4=$(usage)
"${DC[@]}" down || true
"${DC[@]}" up -d || exit 1
check "D18 restart: healthy again after restart" wait_healthy
# D18 memory, where the cgroup cannot tell the peak (gVisor): sampled from here to the check.
mem_sample_start "$MEMS" mem_bot_id
login >/dev/null
if [ "$RAN_TOOLS" = 1 ]; then
  file2=$(bot_sh 'cat /home/node/workspace/smoke-file.txt' 2>&1)
  check "D18 restart: earlier file still there: $file2" test "$file1" = "$file2"
fi
check "D18 restart: memory files unchanged ($(wc -l <<< "$mem1") files in memories/)" test -n "$mem1" -a "$(bot_sh "cd $HH/memories 2>/dev/null && sha256sum *.md")" = "$mem1"
skills2=$(hdb skills | sort)
check "D18 restart: agent-made skills still there ($(tr '\n' ' ' <<< "$skills2"))" \
  bash -c '[ "$0" = "$1" ] && { [ "$2" != scripted ] || grep -q smoke-notes <<< "$0"; }' "$skills2" "$skills1" "$BRAIN"
jobs2=$(hdb jobs | python3 -I -c 'import json,sys; print(sorted(json.loads(l)["id"] for l in sys.stdin if l.strip()))')
check "D18 restart: cron jobs still there ($jobs2)" bash -c '[ "$0" = "$1" ] && [[ "$0" == *"$2"* ]]' "$jobs2" "$jobs1" "$pjob"
check "D18 lockdown: the Managed Scope still wins after the restart ($(effective))" test "$(effective)" = "$eff1"
u5=$(usage)
check "token counters survived the restart (total $(num "$u4" total.total_tokens) -> $(num "$u5" total.total_tokens))" \
  test "$(num "$u5" total.total_tokens)" -ge "$(num "$u4" total.total_tokens)" -a "$(num "$u5" total.total_tokens)" -gt 0
rows=$(hdb rows PELICAN-42)
check "D18 restart: the conversation is stored in Hermes's database on the volume ($rows rows hold the code word)" test "${rows:-0}" -gt 0
reply=$(chat smoke-memory "What was the code word I asked you to remember? Answer with just the code word.")
echo "reply: ${reply:0:300}"
check "D18 restart: the model recalls the code word after restart (the session's history came back)" \
  bash -c '[[ "$0" == *PELICAN-42* || "$0" == *"PELICAN 42"* || "$0" == *Pelican-42* ]]' "$reply"

# ---- first-run files after the restart ------------------------------------------
if [ "$SEED_TEST" = 1 ]; then
  step "first-run files after the restart"
  seedlog2=$(seedlog); echo "entrypoint: $seedlog2"
  check "the second start wrote none of them again" \
    bash -c '[ -n "$0" ] && [[ "$0" != *written* && "$0" != *updated* ]]' "$seedlog2"
  check "and they are byte for byte what they were before the first conversation" test "$(seedfiles)" = "$SEED_SUMS0"
fi

# ---- backup and restore ----------------------------------------------------------
# A throwaway age key, a throwaway object store on loopback inside the bot's
# container (no cloud), and for the restore a throwaway container with an
# empty volume and no network (scripts/backup-check.sh).
step "D18 backup: encrypted hot backup of the running bot, restore into an empty volume, cold backup (bot/backup.sh, bot/restore.sh)"
BK=$(mktemp -d) || exit 1
chmod 700 "$BK"
docker run --rm --network none --entrypoint age-keygen "$BOT_IMG" > "$BK/identity.txt" 2>/dev/null
BK_RECIPIENT=$(grep -a -o 'age1[0-9a-z]*' "$BK/identity.txt" | head -1)
printf 'backup-canary-%s-%s\n' "$RANDOM" "$RANDOM" > "$BK/canary.txt"
"${DC[@]}" exec -T bot sh -c 'cat > /home/node/workspace/backup-canary.txt' < "$BK/canary.txt"
"${DC[@]}" exec -T bot sh -c 'cat > /tmp/object-store.py' < scripts/object-store.py
"${DC[@]}" exec -d bot python3 -I /tmp/object-store.py 127.0.0.1 18999 /tmp/smoke-store
sleep 2
# bkrun <hot|cold> <object name>: the URL goes in on stdin, as the controller sends it.
bkrun() {
  printf 'http://127.0.0.1:18999/%s?X-Amz-Signature=smoke-signature\n' "$2" |
    "${DC[@]}" exec -T -e BACKUP_AGE_RECIPIENT="$BK_RECIPIENT" -e BACKUP_ALLOW_INSECURE_URL=1 bot /opt/fugal-bot/backup.sh "$1" 2>&1
}
out=$(bkrun hot hot.tar.age); echo "backup.sh hot -> $out"
check "D18 backup: hot backup while the agent runs: one line of JSON, ok" \
  bash -c '[[ "$0" == "{\"ok\":true,\"kind\":\"hot\","*"}" ]] && [ "$(printf "%s\n" "$0" | wc -l)" = 1 ]' "$out"
check "D18 backup: it names Hermes (\"agent\":\"hermes\")" bash -c '[[ "$0" == *"\"agent\":\"hermes\""* ]]' "$out"
check "it did not print the URL it was given" bash -c '[[ "$0" != *smoke-signature* && "$0" != *18999* ]]' "$out"
sum=$("${DC[@]}" exec -T bot sha256sum /tmp/smoke-store/hot.tar.age 2>/dev/null | cut -d' ' -f1)
check "the sha256 it reports is that of the object the store received" bash -c '[ -n "$1" ] && [[ "$0" == *"\"sha256\":\"$1\""* ]]' "$out" "$sum"
out=$(bkrun cold cold.tar.age)
check "a cold backup is refused while the bot runs" bash -c '[[ "$0" == *"\"ok\":false"*"the bot is running"* ]]' "$out"
"${DC[@]}" exec -T bot cat /tmp/smoke-store/hot.tar.age > "$BK/hot.tar.age"
"${DC[@]}" exec -T bot pkill -f object-store.py
cp scripts/object-store.py scripts/backup-check.sh "$BK/"
BK_VOL="${PROJECT}_restoretest"
docker volume rm -f "$BK_VOL" >/dev/null 2>&1
docker volume create "$BK_VOL" >/dev/null
# The same layout compose gives the bot: an empty "home" directory owned by uid 1000.
docker run --rm --network none -v "$BK_VOL:/v" --user 0:0 --entrypoint sh "$BOT_IMG" -c 'mkdir -p /v/home && chown 1000:1000 /v/home && chmod 700 /v/home'
bkout=$(tar -C "$BK" -cf - . | timeout 300 docker run --rm -i --network none --memory 1g --cap-drop ALL --security-opt no-new-privileges \
  --mount "type=volume,src=$BK_VOL,dst=/home/node,volume-subpath=home" -e BACKUP_AGE_RECIPIENT="$BK_RECIPIENT" \
  --entrypoint bash "$BOT_IMG" -c 'mkdir /tmp/in && tar -xf - -C /tmp/in && exec bash /tmp/in/backup-check.sh /tmp/in' 2>&1)
pf "$bkout"
check "D18 backup: the restore checks ran to the end" bash -c '[[ "$0" == *"--force replaced what was there"* ]]' "$bkout"
docker volume rm -f "$BK_VOL" >/dev/null 2>&1
[ -d "$BK" ] && rm -rf -- "$BK"
# --------------------------------------------------------------------------------

# ---- the first conversation (scripts/first-conversation.sh) -----------------------
# After every check of the starter files: it retires BOOTSTRAP.md.
if [ "$SEED_TEST" = 1 ] && bot_sh 'test -e /home/node/workspace/BOOTSTRAP.md'; then
  # shellcheck source=scripts/first-conversation.sh
  . scripts/first-conversation.sh
  jnum() { num "$@"; }
  FC_NAME=$BOT_DISPLAY_NAME FC_EMOJI=$BOT_EMOJI FC_WALLET=$OWNER_WALLET_SS58 FC_TAOQ_MODE=$SMOKE_TAOQ first_conversation
fi
# --------------------------------------------------------------------------------

step "D18 memory: the bot's container stayed under BOT_MEM_LIMIT"
mem=$("${DC[@]}" exec -T bot python3 -I - < scripts/mem-check.py 2>&1); rc=$?
echo "cgroup: $mem"
mem_sample_stop
memv=$(mem_verdict "$mem" "$rc"); rc=$?
check "D18 memory: no process killed for memory, the peak under the limit ($memv)" test "$rc" = 0
starts=$("${DC[@]}" logs bot 2>&1 | grep -a -c "spawned: 'hermes'")
check "D18 memory: the agent was started once since the restart (no crash and restart: $starts)" test "$starts" = 1

# Last on purpose: a refusal may change how the agent treats its model provider.
step "D18 allowance: with a very low cap the model proxy refuses (BUDGET_TOKENS_TOTAL=1), and lifting it works at once"
BUDGET_TOKENS_TOTAL=1 "${DC[@]}" up -d --no-deps modelproxy 2>&1 | tail -1
u6=$(usage)
check "the cap is in force (exceeded: $(num "$u6" exceeded))" test "$(num "$u6" exceeded)" = tokens_total
direct=$("${DC[@]}" exec -T bot node -e '
fetch(process.env.MODEL_BASE_URL + "/chat/completions", { method: "POST",
  headers: { "content-type": "application/json", authorization: "Bearer " + process.env.MODEL_API_KEY },
  body: JSON.stringify({ model: "any", messages: [{ role: "user", content: "hi" }] }) })
  .then(async (r) => { const e = (await r.json()).error; console.log(r.status + " " + e.code + " | " + e.message); })
  .catch((e) => console.log("fetch failed: " + e.message));' 2>&1)
echo "model proxy answered the agent container: $direct"
check "D18 allowance: OpenAI-style error: HTTP 400, code allowance_exhausted" bash -c '[[ "$0" == "400 allowance_exhausted | "*"free allowance for this bot is used up"* ]]' "$direct"
r6=$(num "$u6" rejected_since_start.budget)
reply=$(chat smoke-memory "Hello, are you there?")
echo "what the user is told: ${reply:0:400}"
check "D18 allowance: the user is told why, in the model proxy's words, instead of an answer" \
  bash -c '[[ "$0" != *"scripted test model"* ]] && [[ "$0" == *"free allowance for this bot is used up"* ]]' "$reply"
u7=$(usage)
check "refused requests were not counted as usage" test "$(num "$u7" total.total_tokens)" = "$(num "$u6" total.total_tokens)"
echo "refused model requests for that one message: $(( $(num "$u7" rejected_since_start.budget) - ${r6:-0} )) (1 = no retries)"
"${DC[@]}" up -d --no-deps modelproxy 2>&1 | tail -1    # back to the configured budget
u8=$(usage)
check "cap lifted again (exceeded: $(num "$u8" exceeded))" test -z "$(num "$u8" exceeded)"
reply=$(chat smoke-memory "What was the code word I asked you to remember? Answer with just the code word.")
echo "reply: ${reply:0:300}"
check "D18 allowance: the very next message after the cap lifts is answered (no provider lockout)" \
  bash -c '[[ "$0" == *PELICAN-42* ]]' "$reply"

step "D18 lockdown: the bundled skills are byte for byte what the image shipped, after everything above"
check "D18 lockdown: /opt/fugal-bot/skills unchanged" test -n "$SKILL_SUMS0" -a \
  "$(bot_sh 'cd /opt/fugal-bot/skills && find . -type f -exec sha256sum {} + | sort')" = "$SKILL_SUMS0"

echo; echo "== result: $PASS passed, $FAIL failed"
if [ "$KEEP" = 0 ]; then "${DC[@]}" down >/dev/null 2>&1; echo "(stopped; volume ${PROJECT}_botdata kept; --fresh wipes it next run)"; fi
[ "$FAIL" = 0 ]
