#!/usr/bin/env bash
# Hosted-mode test: the bot as a site runs it for an owner, from the files of
# the room bundle only. Docker only, the test-only scripted model, no paid
# call, no real key or token, nothing from your .env.
#
# What it does, in a throwaway directory that stands in for the room:
#   app/    compose.yaml, compose.cathedral.yaml, compose.hosted.yaml and a
#           .env written the way a controller writes it (every value comes
#           from that file: compose runs with an otherwise empty environment
#           and with --no-build, so nothing else of this repository is used
#           by the three files);
#   data/   DATA_DIR (bind mounts, as in a room);
#   store/  a local stand-in for the presigned-URL object storage;
#   restore/identity.txt   where the age identity is put for the restore.
# The services share one network namespace instead of the real host network
# (scripts/hosted-test.compose.yaml), and GATE_SSO=on.
#
# Checks (those that belong to a release test are named "D18 <item>:"):
# sign-in by a one-time token posted as a form, the password refused, the
# sign-in token files outside the home directory and in no log, a chat round
# trip through the agent API (model hermes-agent, X-Hermes-Session-Id) with the
# scripted model through the bot's own model proxy, the agent's shell and
# browser, the Hermes Webapp in a real browser inside a frame on the site's
# page, the starter files, /desktop/, who may frame the bot; then a hot backup,
# a cold backup through the compose "backup" service, the stack removed and
# DATA_DIR deleted, a restore through the compose "restore" service, a new
# start, and that a file and a conversation from before the backup are back.
# Then the first conversation (scripts/first-conversation.sh): the greeting,
# the daily briefing accepted, a no-agent schedule made with cronjob_manage and
# run once, BOOTSTRAP.md retired; a hotkey watch; a chain question that names a
# dashboard site, answered with taoq instead of the browser. Then Telegram on
# (a stand-in Bot API, scripts/telegram-stub.py, reached through
# telegram.extra.base_url): the allow-listed owner's schedule request arrives
# the Telegram way and makes the job; another Telegram user reaches no model
# and is offered nothing (no pairing). Last, the upgrade from OpenClaw (D18
# upgrade-from-openclaw): the previous release (OpenClaw) runs a first
# conversation and one schedule, takes a hot (format 1) backup, and the new
# image restores it into an empty DATA_DIR and migrates it at its first start:
# identity, memory and the schedule survive, old chats are exported or skipped
# (either is allowed), and a second start changes nothing.
#
# NOT run here: the "tunnel" service (a Cloudflare named tunnel needs a real
# token). Its definition is only checked with `docker compose config`.
#
# Usage: scripts/hosted-test.sh [--keep] [--no-build]
#   BOT_IMAGE, MODELPROXY_IMAGE, GATE_IMAGE, PROXY_IMAGE, BRAIN_IMAGE   image
#     names to build and run (defaults as in the compose files; the proxy is
#     built from proxy/Dockerfile.nocap, as published)
#   --no-build: nothing of the product is built; the four images are used as
#     named (pulled if missing), e.g. the digests of an `images` workflow run:
#       BOT_IMAGE=ghcr.io/fugal-ai/fugal-bot@sha256:... MODELPROXY_IMAGE=... \
#       GATE_IMAGE=... PROXY_IMAGE=... scripts/hosted-test.sh --no-build
#     Only the test-only scripted model is built, if it is not there yet.
#   HOSTED_TEST_PROJECT (fugal-bot-hostedtest), HOSTED_TEST_PORT (18097)
#   HOSTED_TEST_TAOQ=live (default: the first conversation reads finney, needs
#     the network) | fixture (a recorded read; no network for the chain tool)
#   The upgrade from OpenClaw needs the previous release:
#   BOT_IMAGE_PREV, PROXY_IMAGE_PREV   its bot and proxy images (gate and model
#     proxy are unchanged; the new ones are used)
#   HOSTED_TEST_PREV_BUNDLE   a directory with its room bundle (compose.yaml,
#     compose.cathedral.yaml, compose.hosted.yaml; images.env is read for the
#     two images when they are not set); without it the compose files are taken
#     from HOSTED_TEST_PREV_REF
#   HOSTED_TEST_PREV_REF (b53f6b6, the last OpenClaw commit of feat/hosted): its
#     test overlays and its scripted model (which speaks OpenClaw's tools)
#   HOSTED_TEST_UPGRADE=skip leaves the upgrade out (it is then reported NOT RUN,
#     and a release must not ship on such a run)
set -uo pipefail
cd "$(dirname "$0")/.."
REPO=$PWD

PROJECT=${HOSTED_TEST_PROJECT:-fugal-bot-hostedtest}
PORT=${HOSTED_TEST_PORT:-18097}
BOT_IMG=${BOT_IMAGE:-fugal-bot-bot:stage0}
MODELPROXY_IMG=${MODELPROXY_IMAGE:-fugal-bot-modelproxy:stage0}
GATE_IMG=${GATE_IMAGE:-fugal-bot-gate:stage0}
PROXY_IMG=${PROXY_IMAGE:-fugal-bot-proxy:stage0}
BRAIN_IMG=${BRAIN_IMAGE:-fugal-bot-scripted-brain:test}
KEEP=0; BUILD=1
for a in "$@"; do case "$a" in --keep) KEEP=1 ;; --no-build) BUILD=0 ;; *) echo "unknown option $a"; exit 2 ;; esac; done

BASE="http://127.0.0.1:${PORT}"
SITE=https://fugal.test:8443                 # stand-in for the site (scripts/sso-edge.Caddyfile)
BOT_URL=https://b-smoke.fugal.test:8443      # the bot as a browser reaches it, same-site with it
STORE=http://127.0.0.1:18999                 # the object store, on the stack's loopback
SIGNATURE=hosted-test-signature              # stands for the secret part of a presigned URL
NAME="Smoke Otter"; EMOJI="🦦"; ACCENT="#2f6fed"
EXTRA_BODY='{"chat_template_kwargs":{"enable_thinking":false}}'
# The owner's address: SN70's owner coldkey (public, on chain as SubnetOwner(70)),
# so the first conversation reads a real stake position. The recorded read in
# bot/tools/fixtures/finney.json.gz is for this address.
WALLET=5GbydRVj98hQZvR2cf4t8WtcoUVjAuJykxxuqauiJpJqwB7m
TAOQ_MODE=${HOSTED_TEST_TAOQ:-live}
EDGE="${PROJECT}-sso-edge"
UI_IMG=${UI_IMAGE:-fugal-bot-ui-runner:test}
HH=/home/node/.hermes   # HERMES_HOME in the bot

HT=$(mktemp -d "${TMPDIR:-/tmp}/fugal-bot-hosted-test.XXXXXX") || exit 1
chmod 700 "$HT"
APP=$HT/app; DATA=$HT/data; JAR=$HT/jar
mkdir "$APP" "$HT/store" "$HT/restore" "$HT/tmp"

PASS=0; FAIL=0
ok()   { echo "PASS  $*"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL  $*"; FAIL=$((FAIL + 1)); }
step() { echo; echo "== $*"; }
check(){ local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
pf() {   # count the PASS/FAIL lines a check script printed, show the rest
  echo "$1" | grep -v "^PASS\|^FAIL"
  local line
  while IFS= read -r line; do
    case "$line" in PASS*) ok "${line#PASS  }" ;; FAIL*) bad "${line#FAIL  }" ;; esac
  done <<< "$1"
}

# Compose as the room runs it: in the app directory, which holds the compose
# files and .env, and with nothing else in the environment.
CLEAN=(PATH="$PATH" HOME="$HOME")
for v in DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG XDG_RUNTIME_DIR; do
  [ -n "${!v:-}" ] && CLEAN+=("$v=${!v}")
done
dc() { (cd "$APP" && exec env -i "${CLEAN[@]}" docker compose -p "$PROJECT" "$@"); }
# The previous release (OpenClaw) for the upgrade test, in a project and directory of its own.
dcu() { (cd "$HT/upgrade/app" && exec env -i "${CLEAN[@]}" docker compose -p "${PROJECT}-upgrade" "$@"); }
# The three files of the bundle alone, as `up` would see them in a room.
dc_room() { (cd "$APP" && exec env -i "${CLEAN[@]}" COMPOSE_FILE=compose.yaml:compose.cathedral.yaml:compose.hosted.yaml \
  COMPOSE_PROFILES=hosted docker compose -p "$PROJECT" "$@"); }
# A throwaway root shell for files that belong to the containers' users.
as_root() { docker run --rm --network none --user 0:0 --cap-drop ALL --cap-add DAC_OVERRIDE --cap-add CHOWN --cap-add FOWNER \
  --security-opt no-new-privileges -v "$HT:/t" --entrypoint sh "$BRAIN_IMG" -c "$1"; }
# The bot's home directory on disk, read as the bot's user (the bot may be stopped).
in_home() { docker run --rm --network none --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges \
  -v "$DATA/home:/h:ro" --entrypoint sh "$BRAIN_IMG" -c "$1" 2>&1; }

# shellcheck source=scripts/mem-sample.sh
. "$REPO/scripts/mem-sample.sh"
mem_bot_id() { dc ps -q bot; }

cleanup() {
  mem_sample_stop
  if [ "$KEEP" = 1 ]; then
    echo "(kept: project $PROJECT, directory $HT; remove with: docker compose -p $PROJECT down -v, then delete the directory as root)"
    return
  fi
  docker rm -f "$EDGE" >/dev/null 2>&1
  [ -f "$APP/.env" ] && dc --profile backup --profile restore --profile hosted down -v --remove-orphans >/dev/null 2>&1
  [ -f "$HT/upgrade/app/.env" ] && dcu --profile backup --profile restore --profile hosted down -v --remove-orphans >/dev/null 2>&1
  as_root 'rm -rf /t/data /t/store /t/restore /t/upgrade' >/dev/null 2>&1
  rm -rf -- "$HT"
}
trap cleanup EXIT

wait_mem() {
  local avail
  for _ in $(seq 1 60); do
    avail=$(free -m | awk '/^Mem:/ {print $7}')
    [ "$avail" -ge 3000 ] && { echo "available memory: ${avail} MB"; return 0; }
    echo "available memory ${avail} MB < 3000 MB, waiting..."; sleep 20
  done
  echo "not enough memory"; exit 3
}
HEALTHY_S=
wait_healthy() {   # [compose function, default dc]
  local c=${1:-dc} t0=$SECONDS b= p=
  while [ $((SECONDS - t0)) -lt 600 ]; do
    b=$(docker inspect -f '{{.State.Health.Status}}' "$("$c" ps -q bot)" 2>/dev/null)
    p=$(docker inspect -f '{{.State.Health.Status}}' "$("$c" ps -q proxy)" 2>/dev/null)
    [ "$b" = healthy ] && [ "$p" = healthy ] && { HEALTHY_S=$((SECONDS - t0)); echo "healthy after ${HEALTHY_S}s"; return 0; }
    sleep 3
  done
  echo "bot=$b proxy=$p"; "$c" logs --tail 40 bot; return 1
}

# token [ttl] [bot id] -> a token as the site's controller mints it. The
# signing secret is read from the environment, never from a command line.
token() { SSO_PW="$GATE_PW" python3 -I -c '
import base64, hashlib, hmac, os, secrets, sys, time
signed = "v1.%s.%d.%s" % (sys.argv[2], int(time.time()) + int(sys.argv[1]), secrets.token_hex(16))
key = hashlib.sha256(b"fugal-bot-gate-sso-v1\0" + os.environ["SSO_PW"].encode()).digest()
mac = hmac.new(key, signed.encode(), hashlib.sha256).digest()
print(signed + "." + base64.urlsafe_b64encode(mac).rstrip(b"=").decode())' "${1:-60}" "${2:-$BOT_ID}"; }
# sso_post <token> [Origin] -> HTTP code; reply headers in $HT/h, cookie in $JAR
sso_post() { printf '%s' "$1" | curl -s -o /dev/null -D "$HT/h" -c "$JAR" -w '%{http_code}' -H "Origin: ${2:-$SITE}" \
  --data-urlencode token@- --data-urlencode "next=/" "$BASE/_gate/sso"; }
hdr() { tr -d '\r' < "$HT/h" | grep -i "^$1:" | sed -E 's/^[^:]*: *//' || true; }
# frames_ok <Content-Security-Policy values> <X-Frame-Options value>: every policy
# names this host and the site and nothing else, and there is no X-Frame-Options.
frames_ok() { [ -n "$1" ] && [ -z "$2" ] || return 1
  [ "$(printf '%s\n' "$1" | grep -c -E "frame-ancestors 'self' ${SITE//./\\.}(;|\$)")" = "$(printf '%s\n' "$1" | grep -c .)" ]; }

# chat <session id> <message> -> the assistant's text, through the agent API
# (api_server: model hermes-agent, the session continued by X-Hermes-Session-Id,
# H:gateway/platforms/api_server_openai_routes.py:920-940).
chat() {
  local out i
  for i in $(seq 1 12); do
    out=$(curl -s -b "$JAR" --max-time 600 "$BASE/v1/chat/completions" -H 'Content-Type: application/json' \
      -H "X-Hermes-Session-Id: $1" \
      -d "$(python3 -I -c 'import json,sys;print(json.dumps({"model":"hermes-agent","messages":[{"role":"user","content":sys.argv[1]}]}))' "$2")" |
      python3 -I -c 'import json,sys
r=sys.stdin.read()
try:
  d=json.loads(r)
  if "choices" in d: print(d["choices"][0]["message"]["content"] or "")
  else: print("ERROR:", json.dumps(d.get("error", d))[:600])
except Exception: print("RAW:", r[:600])')
    case "$out" in *"Please retry"*|*"is starting"*|"RAW: "|*"502 Bad Gateway"*) echo "(agent still starting, retrying)" >&2; sleep 5 ;; *) break ;; esac
  done
  printf '%s\n' "$out"
}
usage() {
  local out i
  for i in $(seq 1 20); do
    out=$(dc exec -T modelproxy python3 -I -c 'import urllib.request;print(urllib.request.urlopen("http://127.0.0.1:9001/usage",timeout=5).read().decode())' 2>/dev/null) && [ -n "$out" ] && break
    sleep 1
  done
  printf '%s\n' "$out"
}
jget() { python3 -I -c 'import json,sys
try: d=json.loads(sys.argv[1])
except Exception: d={}
for k in sys.argv[2].split("."): d=d.get(k, "") if isinstance(d, dict) else ""
print(d)' "$1" "$2"; }
one_json_line() { [ "$(printf '%s\n' "$1" | wc -l)" = 1 ] && [[ "$1" == "{\"ok\":"*"}" ]]; }
wait_store() {   # the stand-in storage answers (404 for a name it does not hold)
  for _ in $(seq 1 40); do
    dc exec -T store python3 -I -c 'import urllib.request, urllib.error
try: urllib.request.urlopen("http://127.0.0.1:18999/none", timeout=2)
except urllib.error.HTTPError: pass' 2>/dev/null && return 0
    sleep 0.5
  done
  echo "the object store did not start"; return 1
}
# The starter files where Hermes reads them (SOUL.md and memories/USER.md in HERMES_HOME, the rest in the workspace).
SEED_PATHS="$HH/SOUL.md $HH/memories/USER.md /home/node/workspace/AGENTS.md /home/node/workspace/BOOTSTRAP.md"
seedfiles() { dc exec -T bot sh -c "sha256sum $SEED_PATHS 2>&1"; }
seedlog() { dc logs bot 2>&1 | grep -a 'workspace seed:' | tail -1 | sed 's/.*workspace seed: //'; }
# In the bot container, as the bot's user; Hermes's state (scripts/hermes-db.py); the scripted model's log.
bot_sh() { dc exec -T bot sh -c "$1"; }
hdb() { dc exec -T bot python3 -I - "$@" < "$REPO/scripts/hermes-db.py" 2>/dev/null; }
brain_log() { dc logs brain 2>&1; }
# rendered <python expression on c>: a value of the user config.yaml the renderer wrote.
rendered() { dc exec -T bot sh -c 'cd /opt/hermes && /opt/hermes/.venv/bin/python -c "
import json, os, sys, hermes_yaml
c = hermes_yaml.safe_load(open(os.path.join(os.environ[\"HERMES_HOME\"], \"config.yaml\"))) or {}
print(json.dumps(eval(sys.argv[1], {\"c\": c}), separators=(\",\", \":\")))
" "$0"' "$1" 2>&1 | tail -1; }
# agent_env <NAME>: that variable in the running agent's own environment (supervisord's
# program, not `docker exec`), or empty; NO-AGENT-PROCESS when the gateway is not found.
# The gateway's command line is `python -P -c <code> gateway run` (Hermes's bin/hermes shim) and
# its comm "hermes": `pgrep -f "hermes gateway run"` matched only this exec's own shell.
agent_env() { dc exec -T bot sh -c '
p=$(for d in /proc/[0-9]*; do
  [ "$(stat -c %u "$d" 2>/dev/null)" = 1000 ] && [ "$(cat "$d/comm" 2>/dev/null)" = hermes ] || continue
  [ "$(tr "\0" "\n" < "$d/cmdline" 2>/dev/null | tail -n 2 | tr "\n" " ")" = "gateway run " ] && echo "${d#/proc/}"
done | sort -n | head -1)
[ -n "$p" ] || { echo NO-AGENT-PROCESS; exit 0; }
tr "\0" "\n" < "/proc/$p/environ" | sed -n "s/^$0=//p"' "$1" 2>/dev/null; }

# COMPOSE_PROFILES=hosted is left out of this .env, and only that: it would
# start the tunnel, which cannot connect with a made-up token. The token must
# still be set, because compose.hosted.yaml refuses to be read without one.
# ---- the room: app directory, .env, age key ------------------------------------
step "the room: three compose files, a .env as a controller writes it"
cp compose.yaml compose.cathedral.yaml compose.hosted.yaml "$APP/"
GATE_PW=$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 43)     # throwaway
BOT_ID=b$(head -c 256 /dev/urandom | base64 | tr -dc 'a-z2-7' | head -c 10)
CANARY_KEY="sk-smoke-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"    # stand-in model key
# The age key pair is made with the bot image's own age-keygen, so only after
# the images exist (built below, or pulled for --no-build); until then .env
# holds a placeholder for the public key.
RECIPIENT=age1-placeholder-replaced-once-the-images-exist
( umask 077; cat > "$APP/.env" <<EOF
# ---- layout ----
COMPOSE_FILE=compose.yaml:compose.cathedral.yaml:compose.hosted.yaml:$REPO/scripts/smoke.compose.yaml:$REPO/scripts/hosted-test.compose.yaml
DATA_DIR=$DATA
BIND_ADDRESS=127.0.0.1
PORT=$PORT
PUBLIC_HOSTNAME=
BOT_IMAGE=$BOT_IMG
MODELPROXY_IMAGE=$MODELPROXY_IMG
GATE_IMAGE=$GATE_IMG
PROXY_IMAGE=$PROXY_IMG
BOT_MEM_LIMIT=4g
TZ=UTC
# ---- access ----
ACCESS_PASSWORD=$GATE_PW
GATE_SSO=on
GATE_BOT_ID=$BOT_ID
GATE_LOGIN_URL=$SITE/bot
GATE_PARENT_ORIGIN=
SESSION_HOURS=24
# ---- model ----
MODEL_BASE_URL=http://127.0.0.1:11500/v1
MODEL_API_KEY=$CANARY_KEY
MODEL_NAME=tools
MODEL_CONTEXT_WINDOW=131072
MODEL_MAX_TOKENS=4096
MODEL_REASONING=false
MODEL_SUPPORTS_TOOLS=true
MODEL_INPUT=text
MODEL_EXTRA_BODY=$EXTRA_BODY
# ---- identity ----
BOT_DISPLAY_NAME=$NAME
BOT_EMOJI=$EMOJI
UI_ACCENT_COLOR=$ACCENT
SEED_WORKSPACE=1
OWNER_WALLET_SS58=$WALLET
BACKGROUND_MODEL_USE=off
TOOLS_DENY=
EXEC_MODE=full
# ---- plumbing ----
TELEGRAM_BOT_TOKEN=
TELEGRAM_ALLOWED_USER_IDS=
TUNNEL_TOKEN=not-a-real-token-the-tunnel-is-not-started
BACKUP_AGE_RECIPIENT=$RECIPIENT
RESTORE_IDENTITY_FILE=$HT/restore/identity.txt
# ---- this test only ----
SMOKE_CANARY_KEY=$CANARY_KEY
BRAIN_IMAGE=$BRAIN_IMG
BRAIN_TAOQ_ENV=TAOQ_RECORD=/tmp/taoq-record.json TAOQ_FEED_FIXTURE=/tmp/taoq-feed.json$([ "$TAOQ_MODE" = fixture ] && echo " TAOQ_FIXTURE=/tmp/taoq-fixture.json.gz TAOQ_ENDPOINTS=ws://127.0.0.1:9")
HOSTED_TEST_UID=$(id -u):$(id -g)
HOSTED_TEST_STORE_SCRIPT=$REPO/scripts/object-store.py
HOSTED_TEST_STORE_DIR=$HT/store
HOSTED_TEST_TELEGRAM_SCRIPT=$REPO/scripts/telegram-stub.py
HOSTED_TEST_TELEGRAM_API_ROOT=
EOF
)

if [ "$BUILD" = 1 ]; then
  wait_mem
  (cd "$REPO" && env -i "${CLEAN[@]}" docker compose -p "$PROJECT" --env-file "$APP/.env" -f compose.yaml -f compose.cathedral.yaml \
    -f compose.hosted.yaml -f scripts/smoke.compose.yaml -f scripts/hosted-test.compose.yaml build -q) || { echo "build failed"; exit 1; }
else
  # --no-build: the four images as published (e.g. BOT_IMAGE=ghcr.io/...@sha256:...
  # from a CI run), pulled when missing. Only the test-only scripted model is
  # built here (a small Python image, from this checkout, so it matches the
  # checks below).
  for img in "$BOT_IMG" "$MODELPROXY_IMG" "$GATE_IMG" "$PROXY_IMG"; do
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null || { echo "cannot pull $img"; exit 1; }
  done
  docker build -q -t "$BRAIN_IMG" scripts/scripted-brain >/dev/null || { echo "cannot build the scripted model"; exit 1; }
fi
# The age key pair. The identity goes where the restore reads it, readable by
# uid 1000 only; the bot only ever gets the public key.
RECIPIENT=$(docker run --rm --network none --user 0:0 --cap-drop ALL --cap-add DAC_OVERRIDE --cap-add CHOWN --cap-add FOWNER \
  -v "$HT/restore:/k" --entrypoint sh "$BOT_IMG" -c \
  'umask 077 && age-keygen -o /k/identity.txt 2>/dev/null && chown 1000:1000 /k/identity.txt && age-keygen -y /k/identity.txt')
check "an age key pair for this bot was made (public key ${RECIPIENT:0:12}...)" bash -c '[[ "$0" =~ ^age1[0-9a-z]{58}$ ]]' "$RECIPIENT"
[[ "$RECIPIENT" =~ ^age1[0-9a-z]{58}$ ]] || { echo "no age key, stopping"; exit 1; }
sed -i "s/^BACKUP_AGE_RECIPIENT=.*/BACKUP_AGE_RECIPIENT=$RECIPIENT/" "$APP/.env"

# ---- what the three files say, before anything runs ----------------------------
step "the three compose files with the profile \"hosted\" (docker compose config)"
cfg=$(dc_room config --format json 2>"$HT/tmp/config.err") || { cat "$HT/tmp/config.err"; bad "docker compose config failed"; cfg='{}'; }
allcfg=$(dc_room --profile backup --profile restore config --format json 2>/dev/null) || allcfg='{}'
cfgcheck=$(DATA="$DATA" IDENTITY="$HT/restore/identity.txt" NAME="$NAME" ACCENT="$ACCENT" EXTRA_BODY="$EXTRA_BODY" EMOJI="$EMOJI" \
  python3 -I -c '
import json, os, sys
cfg, allcfg = json.loads(sys.argv[1]), json.loads(sys.argv[2])
def line(ok, text): print(("PASS  " if ok else "FAIL  ") + text)
names = sorted(cfg.get("services", {}))
line(names == ["bot", "gate", "modelproxy", "proxy", "tunnel", "volume-init"],
     "`up` with the profile starts exactly: " + ", ".join(names))
extra = sorted(set(allcfg.get("services", {})) - set(names))
line(extra == ["backup", "restore"], "declared but never started by `up`: " + ", ".join(extra))
t = cfg.get("services", {}).get("tunnel", {})
cmd = t.get("command") or []
line(cmd == ["tunnel", "--no-autoupdate", "--metrics", "127.0.0.1:2000", "run", "--protocol", "http2"]
     and t.get("network_mode") == "host" and "TUNNEL_TOKEN" in (t.get("environment") or {})
     and "@sha256:" in t.get("image", ""),
     "tunnel: a named tunnel (run --protocol http2), token from the environment only, metrics on loopback, image pinned by digest")
line(not any("not-a-real-token" in str(c) for c in cmd), "tunnel: the token is not on its command line")
env = cfg.get("services", {}).get("bot", {}).get("environment") or {}
want = {"BOT_DISPLAY_NAME": os.environ["NAME"], "BOT_EMOJI": os.environ["EMOJI"], "UI_ACCENT_COLOR": os.environ["ACCENT"],
        "MODEL_EXTRA_BODY": os.environ["EXTRA_BODY"], "SEED_WORKSPACE": "1", "BACKGROUND_MODEL_USE": "off"}
wrong = [k for k, v in want.items() if env.get(k) != v]
line(not wrong, "values with a space, a #, an emoji and JSON reach the bot from .env unchanged" + (": NOT " + ", ".join(wrong) if wrong else ""))
# Every bind mount comes from DATA_DIR or is the restore identity; no build is needed.
binds, others = [], []
for name, s in allcfg.get("services", {}).items():
    for v in s.get("volumes") or []:
        (binds if v.get("type") == "bind" else others).append((name, v.get("source", "")))
data, ident = os.environ["DATA"], os.environ["IDENTITY"]
stray = [b for b in binds if not (b[1] == data or b[1].startswith(data + "/") or b[1] == ident)]
line(binds and not stray and not others,
     "every mount is a directory under DATA_DIR or the restore identity file (%d mounts)" % len(binds)
     + (": NOT " + str(stray + others) if stray or others else ""))
images = {n: s.get("image", "") for n, s in allcfg.get("services", {}).items()}
line(all(images.values()), "every service names an image, so `up --no-build` needs no source tree")
b, r = allcfg.get("services", {}).get("backup", {}), allcfg.get("services", {}).get("restore", {})
bm = [v for v in b.get("volumes") or [] if v.get("target") == "/home/node"]
line(b.get("entrypoint") == ["/opt/fugal-bot/backup.sh"] and b.get("command") == ["cold"] and b.get("user") == "1000:1000"
     and len(bm) == 1 and bm[0].get("read_only") is True and bm[0].get("source") == data + "/home"
     and not b.get("read_only") and not b.get("tmpfs")
     and sorted(b.get("environment") or {}) == ["BACKUP_AGE_RECIPIENT", "BACKUP_UPLOAD_TIMEOUT", "HOME", "TZ"],
     "backup: backup.sh cold as uid 1000, the home directory read-only, scratch space on disk (no tmpfs), no secret but the public key")
line(r.get("entrypoint") == ["/opt/fugal-bot/restore.sh"] and r.get("command") == ["/run/restore/identity.txt"] and r.get("user") == "1000:1000"
     and "ACCESS_PASSWORD" not in (r.get("environment") or {}) and "volume-init" in (r.get("depends_on") or {}),
     "restore: restore.sh as uid 1000 with the identity file mounted, after volume-init")
' "$cfg" "$allcfg" 2>&1)
pf "$cfgcheck"
echo "NOT RUN: the tunnel service (a Cloudflare named tunnel needs a real token); it is left out of this start."
missing=$(for v in $(grep -ho '\${[A-Z_0-9]*' compose.yaml compose.cathedral.yaml compose.hosted.yaml | tr -d '${' | sort -u); do
  grep -q -E "^# ?$v=|^$v=" .env.example || printf '%s ' "$v"; done)
check "every variable the three files read is described in .env.example${missing:+ (missing: $missing)}" test -z "$missing"
dupes=$(grep -o -E '^[A-Z_0-9]+=' .env.example | sort | uniq -d | tr '\n' ' ')
check ".env.example sets no variable twice${dupes:+ (twice: $dupes)}" test -z "$dupes"

# ---- start ---------------------------------------------------------------------
step "start from the app directory: docker compose up -d --no-build (GATE_SSO=on, scripted model)"
wait_mem
# The five files must make one valid project, or nothing below can work.
dc config --quiet 2>"$HT/tmp/project.err" || { cat "$HT/tmp/project.err"; bad "the five compose files do not make a valid project"; echo "== result: $PASS passed, $FAIL failed"; exit 1; }
dc up -d --no-build 2>&1 | tail -3
check "bot and proxy healthy" wait_healthy
START1=$HEALTHY_S
wait_store
SEED_LOG=$(seedlog); SEED_SUMS0=$(seedfiles)
echo "entrypoint: $SEED_LOG"
check "new data directory: SOUL.md, USER.md, AGENTS.md and BOOTSTRAP.md were seeded" \
  bash -c 'for f in SOUL.md USER.md AGENTS.md BOOTSTRAP.md; do grep -q -E "(^|[ ,])$f=written" <<< "$0" || exit 1; done' "$SEED_LOG"
# /api/status is a public path of the Webapp (H:hermes_cli/dashboard_auth/public_paths.py:15): 200, no token.
check "D18 health: api_server /health says \"status\": \"ok\", the Webapp's /api/status answers 200 (127.0.0.1:8642, :9120)" \
  bash -c '[[ "$0" == *"\"status\": \"ok\""* || "$0" == *"\"status\":\"ok\""* ]] && [ "$1" = 200 ]' \
  "$(bot_sh 'curl -fsS -m 5 http://127.0.0.1:8642/health' 2>&1)" "$(bot_sh 'curl -s -o /dev/null -w "%{http_code}" -m 5 http://127.0.0.1:9120/api/status' 2>&1)"
layout=$(as_root 'cd /t/data && stat -c "%n %u:%g %a" hermes-auth home proxy modelproxy 2>&1' | tr '\n' ' ')
check "DATA_DIR layout: $layout" test "$layout" = "hermes-auth 0:1000 750 home 1000:1000 700 proxy 1001:1001 700 modelproxy 1002:1002 700 "
toks=$(as_root 'cd /t/data && stat -c "%n %u:%g %a" proxy/hermes.token hermes-auth/hermes.token 2>&1 | tr "\n" " "; cmp -s proxy/hermes.token hermes-auth/hermes.token && echo same; grep -c -E "^[A-Za-z0-9_-]{43}$" proxy/hermes.token')
check "the sign-in token: two copies, 0400, the proxy's and the bot's user, the same 43-character value ($toks)" \
  test "$toks" = "proxy/hermes.token 1001:1001 400 hermes-auth/hermes.token 1000:1000 400 same
1"
# token_nowhere: the token is in no container log, in no docker inspect of the proxy or the bot,
# and in no file under DATA_DIR/home (so never in a backup). Compared in a root shell, never printed.
token_nowhere() {
  local f=$HT/tmp/seen
  { dc logs 2>&1; docker inspect "$(dc ps -q proxy)" "$(dc ps -q bot)" 2>&1; } > "$f"
  as_root 'test -s /t/data/proxy/hermes.token || { echo "no token file"; exit 0; }; grep -a -q -F -f /t/data/proxy/hermes.token /t/tmp/seen && echo "in a log or docker inspect"; grep -a -r -l -F -f /t/data/proxy/hermes.token /t/data/home 2>/dev/null | head -3; true'
  rm -f "$f"
}
where=$(token_nowhere)
check "the sign-in token is in no log, no docker inspect of the proxy or the bot, no file under DATA_DIR/home${where:+ (found: $where)}" test -z "$where"
rc_off=$(rendered 'c.get("telegram")'); tg_env=$(agent_env TELEGRAM_ALLOWED_USERS)
check "Telegram off: no telegram section in config.yaml, no allowlist in the agent's environment ($rc_off, '${tg_env}')" \
  test "$rc_off" = null -a -z "$tg_env"
cfgv=$(rendered '[c["model"]["provider"], c["providers"]["bot"]["base_url"], c["providers"]["bot"]["key_env"], c["webapp"]["host"], c["webapp"]["port"], c["approvals"]["mode"], c["approvals"]["cron_mode"], c["terminal"]["cwd"]]')
check "rendered config.yaml: provider bot at the model proxy, key by name only, Webapp on 127.0.0.1:9120, EXEC_MODE=full approvals, cwd the workspace ($cfgv)" \
  test "$cfgv" = '["bot","http://127.0.0.1:9001/v1","MODEL_API_KEY","127.0.0.1",9120,"off","approve","/home/node/workspace"]'

# ---- sign-in -------------------------------------------------------------------
step "sign-in: a one-time token posted as a form; no password"
code=$(curl -s -o "$HT/b" -D "$HT/h" -w '%{http_code}' -H 'Accept: text/html' "$BASE/")
check "no session: a \"Signing you in\" page, no password field, no redirect (got $code)" \
  bash -c '[ "$0" = 401 ] && [ -z "$1" ] && grep -q "Signing you in" "$2" && ! grep -q "name=\"password\"" "$2"' "$code" "$(hdr location)" "$HT/b"
code=$(printf '%s' "$GATE_PW" | curl -s -o /dev/null -w '%{http_code}' --data-urlencode password@- --data-urlencode "next=/" "$BASE/_gate/login")
check "the signing secret is refused as a password (got $code)" test "$code" = 403
code=$(sso_post "$(token 60 baaaaaaaaaa)")
check "a token for another bot is refused (got $code)" test "$code" = 403
tok=$(token)
code=$(sso_post "$tok" https://evil.test:8443)
check "a good token posted from another origin is refused (got $code)" test "$code" = 403
code=$(sso_post "$tok")
setc=$(hdr set-cookie)
check "the token posted from the site's origin signs in (got $code, Location: $(hdr location))" test "$code" = 303 -a "$(hdr location)" = /
check "cookie: __Host-pb_session, Secure, HttpOnly, SameSite=Strict, Path=/, no Domain" \
  bash -c '[[ "$0" == *"__Host-pb_session="* && "$0" == *"; Secure"* && "$0" == *"; HttpOnly"* && "$0" == *"; SameSite=Strict"* && "$0" == *"; Path=/;"* && "${0,,}" != *domain* ]]' "$setc"
cp "$JAR" "$HT/jar.keep"
code=$(sso_post "$tok")
check "the same token a second time is refused (got $code)" test "$code" = 403
cp "$HT/jar.keep" "$JAR"

# ---- chat, tools ---------------------------------------------------------------
step "D18 chat-api: page -> gate -> agent API -> the bot's model proxy -> scripted model"
u0=$(usage)
reply=$(chat hosted-memory "Please remember this code word for later: OSPREY-77. Reply with one short friendly sentence.")
echo "reply: ${reply:0:300}"
check "D18 chat-api: the scripted model answered (so the model proxy put the real key on the request)" bash -c '[[ "$0" == *"code word OSPREY-77"* ]]' "$reply"
u1=$(usage)
check "the model proxy counted it (requests $(jget "$u0" total.requests) -> $(jget "$u1" total.requests), tokens $(jget "$u0" total.total_tokens) -> $(jget "$u1" total.total_tokens))" \
  test "$(jget "$u1" total.requests)" -gt "$(jget "$u0" total.requests)" -a "$(jget "$u1" total.total_tokens)" -gt "$(jget "$u0" total.total_tokens)"
reply=$(chat hosted-tools "Use your computer: run a shell command that writes a file in your workspace, then open https://example.com in your browser.")
echo "reply: ${reply:0:400}"
check "the agent used its shell and its browser" bash -c '[[ "$0" == *SCRIPTED-BRAIN\ DONE* ]]' "$reply"
check "the shell command ran (its file is in the reply, no tool error)" \
  bash -c '[[ "$0" == *"created by the bot'"'"'s shell"* && "$0" != *'"'"'"status": "error"'"'"'* ]]' "$reply"
blog=$(dc logs brain 2>&1)
agent_lines=$(grep -a -E '\[brain\] kind=(chat|review|botchat) ' <<< "$blog")
with=$(grep -a -c -F '"chat_template_kwargs":{"enable_thinking":false}' <<< "$agent_lines"); all=$(grep -a -c . <<< "$agent_lines")
check "every agent request carried the MODEL_EXTRA_BODY field from .env ($with of $all)" test "$with" -gt 0 -a "$with" = "$all"
check "every agent request carried max_tokens=4096 from MODEL_MAX_TOKENS ($(grep -a -c 'max_tokens=4096 ' <<< "$agent_lines") of $all)" \
  test "$(grep -a -c 'max_tokens=4096 ' <<< "$agent_lines")" = "$all"
printenv GATE_PW CANARY_KEY > "$HT/tmp/secrets"
dc exec -T bot sh -c 'env; cat /proc/[0-9]*/environ /proc/[0-9]*/cmdline 2>/dev/null' > "$HT/tmp/botenv" 2>/dev/null
check "the agent's container holds neither the signing secret nor the model key (environment, process list)" \
  bash -c '[ -s "$1" ] && ! grep -a -q -F -f "$0" "$1"' "$HT/tmp/secrets" "$HT/tmp/botenv"
rm -f "$HT/tmp/secrets" "$HT/tmp/botenv"

# ---- framing, desktop ----------------------------------------------------------
step "framing and desktop, by request"
code=$(curl -s -o "$HT/b" -D "$HT/h" -w '%{http_code}' -b "$JAR" -H 'Accept: text/html' "$BASE/")
check "with the session: the web chat is served (got $code) $(grep -o '<title>[^<]*</title>' "$HT/b" | head -1)" test "$code" = 200
echo "framing headers: $(hdr content-security-policy | grep -o "frame-ancestors[^;]*" | tr '\n' '|') X-Frame-Options: '$(hdr x-frame-options)'"
check "web chat: only this host and $SITE may frame it (GATE_PARENT_ORIGIN empty: taken from GATE_LOGIN_URL)" \
  frames_ok "$(hdr content-security-policy)" "$(hdr x-frame-options)"
code=$(curl -s -o /dev/null -D "$HT/h" -w '%{http_code}' -b "$JAR" "$BASE/desktop/vnc.html")
check "/desktop/ is served (got $code)" test "$code" = 200
check "desktop page: only this host and $SITE may frame it" frames_ok "$(hdr content-security-policy)" "$(hdr x-frame-options)"
ws_code() { curl -s -o /dev/null -w '%{http_code}' -b "$JAR" --max-time 4 --http1.1 "$@" \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H 'Sec-WebSocket-Key: c21va2UtdGVzdC1rZXkxMg==' -H 'Sec-WebSocket-Protocol: binary' "$BASE/desktop/websockify"; }
ws=$(ws_code -H "Origin: $BASE")
check "desktop websocket from the bot's own origin upgrades (got $ws)" test "$ws" = 101
ws=$(ws_code -H "Origin: https://other.fugal.test:8443")
check "desktop websocket from a sibling host, with the cookie, is refused (got $ws)" test "$ws" = 403

step "real browser: the Hermes Webapp in a frame on the site's page, over HTTPS; stale cookies; /desktop/ (two model requests)"
UI_NET="${PROJECT}_loopnet"
docker rm -f "$EDGE" >/dev/null 2>&1
EDGE_CADDYFILE=$(cat scripts/sso-edge.Caddyfile) SSO_UPSTREAM="netns:$PORT" \
  docker run -d --name "$EDGE" --network "$UI_NET" --network-alias fugal.test --network-alias b-smoke.fugal.test \
  --network-alias other.fugal.test --network-alias evil.test --memory 128m --cap-drop ALL --security-opt no-new-privileges \
  --read-only --tmpfs /tmp -e XDG_DATA_HOME=/tmp/data -e XDG_CONFIG_HOME=/tmp/config -e EDGE_CADDYFILE -e SSO_UPSTREAM \
  --entrypoint /bin/sh "$PROXY_IMG" -c 'printf "%s\n" "$EDGE_CADDYFILE" > /tmp/Caddyfile && exec caddy run --config /tmp/Caddyfile --adapter caddyfile' >/dev/null
# UI_BUILD_NETWORK=host in a Cathedral room: only the host network reaches the internet there
# (the runner image downloads playwright-core while it builds).
docker build -q --network "${UI_BUILD_NETWORK:-default}" -t "$UI_IMG" --build-arg BOT_IMAGE="$BOT_IMG" scripts/ui-runner >/dev/null || bad "the browser runner image did not build (scripts/ui-runner)"
uiout=$(ACCESS_PASSWORD="$GATE_PW" GATE_BOT_ID="$BOT_ID" UI_BASE="http://netns:$PORT" UI_SSO=1 UI_SSO_SITE="$SITE" UI_SSO_BOT="$BOT_URL" \
  UI_SSO_SIBLING=https://other.fugal.test:8443 UI_SSO_STRANGER=https://evil.test:8443 \
  UI_MESSAGE="Hello! Please reply with one short sentence." UI_EXPECT="Hello from the scripted test model." \
  timeout 600 docker run --rm -i --network "$UI_NET" --memory 1g --cap-drop ALL --security-opt no-new-privileges \
  -e ACCESS_PASSWORD -e GATE_BOT_ID -e UI_BASE -e UI_SSO -e UI_SSO_SITE -e UI_SSO_BOT -e UI_SSO_SIBLING -e UI_SSO_STRANGER -e UI_MESSAGE -e UI_EXPECT \
  --entrypoint node "$UI_IMG" --input-type=module - < scripts/ui-check.mjs 2>&1)
pf "$uiout"
check "the browser checks ran to the end" bash -c '[[ "$0" == *"D18 desktop: "* && "$0" == *"GATE_LOGIN_URL"* ]]' "$uiout"
docker rm -f "$EDGE" >/dev/null 2>&1
check "after all those conversations the four starter files are exactly as seeded" test -n "$SEED_SUMS0" -a "$(seedfiles)" = "$SEED_SUMS0"
check "SOUL.md carries the bot's name and emoji (Hermes has no name setting; branding is config-only)" \
  bash -c '[[ "$0" == *"$1"* && "$0" == *"$2"* ]]' "$(bot_sh "cat $HH/SOUL.md")" "$NAME" "$EMOJI"

# ---- backups -------------------------------------------------------------------
step "hot backup of the running bot: docker compose exec -T bot /opt/fugal-bot/backup.sh hot < url"
MARK="hosted-marker-$RANDOM-$RANDOM-$RANDOM"
printf '%s\n' "$MARK" | dc exec -T bot sh -c 'cat > /home/node/workspace/hosted-marker.txt'
file1=$(dc exec -T bot cat /home/node/workspace/smoke-file.txt 2>&1)
# -e BACKUP_ALLOW_INSECURE_URL=1: the stand-in store is plain http on loopback.
out=$(printf '%s\n' "$STORE/hot.tar.age?X-Amz-Signature=$SIGNATURE" |
  dc exec -T -e BACKUP_ALLOW_INSECURE_URL=1 bot /opt/fugal-bot/backup.sh hot 2>"$HT/tmp/err"); rc=$?
echo "exit $rc, stdout: $out"
check "exit 0 and exactly one line of JSON on standard output, ok, kind hot" \
  bash -c '[ "$1" = 0 ] && [[ "$0" == "{\"ok\":true,\"kind\":\"hot\","* ]]' "$out" "$rc"
check "one line only" one_json_line "$out"
check "its sha256 and size are those of the object the store received ($(stat -c %s "$HT/store/hot.tar.age" 2>/dev/null) bytes)" \
  test -n "$(jget "$out" sha256)" -a "$(jget "$out" sha256)" = "$(sha256sum "$HT/store/hot.tar.age" 2>/dev/null | cut -d' ' -f1)" \
  -a "$(jget "$out" bytes)" = "$(stat -c %s "$HT/store/hot.tar.age" 2>/dev/null)"
check "neither output names the URL" bash -c '! grep -q -F -e "$1" "$0" && [[ "$2" != *"$1"* ]]' "$HT/tmp/err" "$SIGNATURE" "$out"
HOT_JSON=$out

step "cold backup through the compose service: docker compose run --rm -T backup < url"
out=$(printf '%s\n' "$STORE/refused.tar.age?X-Amz-Signature=$SIGNATURE" |
  dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 backup 2>"$HT/tmp/err"); rc=$?
echo "while the bot runs: exit $rc, stdout: $out"
check "refused while the bot runs: exit 1, {\"ok\":false,...}, nothing stored" \
  bash -c '[ "$1" = 1 ] && [[ "$0" == "{\"ok\":false,\"error\":"*"the bot is running"* ]] && [ ! -e "$2" ]' "$out" "$rc" "$HT/store/refused.tar.age"
dc stop bot 2>&1 | tail -1
out=$(printf '%s\n' "$STORE/cold.tar.age?X-Amz-Signature=$SIGNATURE" |
  dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 backup 2>"$HT/tmp/err"); rc=$?
echo "bot stopped: exit $rc, stdout: $out"
[ "$rc" = 0 ] || tail -5 "$HT/tmp/err"
check "exit 0 and exactly one line of JSON on standard output, ok, kind cold" \
  bash -c '[ "$1" = 0 ] && [[ "$0" == "{\"ok\":true,\"kind\":\"cold\","* ]]' "$out" "$rc"
check "one line only" one_json_line "$out"
check "its sha256 and size are those of the object the store received ($(stat -c %s "$HT/store/cold.tar.age" 2>/dev/null) bytes)" \
  test -n "$(jget "$out" sha256)" -a "$(jget "$out" sha256)" = "$(sha256sum "$HT/store/cold.tar.age" 2>/dev/null | cut -d' ' -f1)" \
  -a "$(jget "$out" bytes)" = "$(stat -c %s "$HT/store/cold.tar.age" 2>/dev/null)"
check "neither output names the URL" bash -c '! grep -q -F -e "$1" "$0" && [[ "$2" != *"$1"* ]]' "$HT/tmp/err" "$SIGNATURE" "$out"
COLD_JSON=$out
check "both objects are age files, and the marker cannot be found in them as stored" \
  bash -c '[ "$(head -c 21 "$0/hot.tar.age")" = "age-encryption.org/v1" ] && [ "$(head -c 21 "$0/cold.tar.age")" = "age-encryption.org/v1" ] && ! grep -a -q -F -- "$1" "$0/hot.tar.age" "$0/cold.tar.age"' "$HT/store" "$MARK"
check "the backup wrote nothing into the data directory (it is mounted read-only)" \
  test -z "$(in_home 'find /h -maxdepth 1 -name "fugal-bot-backup*"')"
left=$(docker ps -a -q --filter "label=com.docker.compose.project=$PROJECT" --filter "label=com.docker.compose.service=backup" | wc -l)
check "no backup container is left behind ($left)" test "$left" = 0

# ---- the room is gone, the data too --------------------------------------------
step "the stack removed and DATA_DIR deleted; restore through the compose service: docker compose run --rm -T restore < url"
dc down 2>&1 | tail -1
as_root 'rm -rf /t/data'
check "DATA_DIR is gone" test ! -e "$DATA"
dc up -d --no-build store 2>&1 | tail -1   # the stand-in storage (and the shared loopback)
wait_store
out=$(printf '%s\n' "$STORE/empty.tar.age?X-Amz-Signature=$SIGNATURE" |
  dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 backup 2>/dev/null); rc=$?
echo "a cold backup now: exit $rc, stdout: ${out:0:160}"
check "a backup of the missing data directory fails and stores nothing (never an empty backup)" \
  bash -c '[ "$1" != 0 ] && [[ "$0" != *"\"ok\":true"* ]] && [ ! -e "$2" ]' "$out" "$rc" "$HT/store/empty.tar.age"
out=$(printf '%s\n' "$STORE/hot.tar.age?X-Amz-Signature=$SIGNATURE" |
  dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 restore 2>"$HT/tmp/err"); rc=$?
echo "from the hot backup: exit $rc, stdout: $out"
[ "$rc" = 0 ] || tail -5 "$HT/tmp/err"
check "exit 0 and exactly one line of JSON on standard output, ok, kind hot" \
  bash -c '[ "$1" = 0 ] && [[ "$0" == "{\"ok\":true,\"kind\":\"hot\","* ]]' "$out" "$rc"
check "one line only" one_json_line "$out"
check "neither output names the URL" bash -c '! grep -q -F -e "$1" "$0" && [[ "$2" != *"$1"* ]]' "$HT/tmp/err" "$SIGNATURE" "$out"
check "the marker written before the hot backup is on disk again" test "$(in_home 'cat /h/workspace/hosted-marker.txt')" = "$MARK"
check "every restored file belongs to the bot's user" test -z "$(in_home 'find /h ! -user 1000 | head -3')"
out=$(printf '%s\n' "$STORE/cold.tar.age?X-Amz-Signature=$SIGNATURE" |
  dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 restore 2>/dev/null); rc=$?
check "a second restore into the now filled directory is refused: exit $rc, ${out:0:90}..." \
  bash -c '[ "$1" = 1 ] && [[ "$0" == "{\"ok\":false,\"error\":"*"not empty"* ]]' "$out" "$rc"
out=$(printf '%s\n' "$STORE/cold.tar.age?X-Amz-Signature=$SIGNATURE" |
  dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 restore --force /run/restore/identity.txt 2>"$HT/tmp/err"); rc=$?
echo "from the cold backup, --force: exit $rc, stdout: $out"
[ "$rc" = 0 ] || tail -5 "$HT/tmp/err"
check "restore --force from the cold backup: exit 0, ok, kind cold" \
  bash -c '[ "$1" = 0 ] && [[ "$0" == "{\"ok\":true,\"kind\":\"cold\","* ]]' "$out" "$rc"
RESTORE_JSON=$out
as_root 'rm -f /t/restore/identity.txt'
out=$(printf '%s\n' "$STORE/cold.tar.age" | dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 restore --force /run/restore/identity.txt 2>/dev/null); rc=$?
echo "with the identity file taken away again: exit $rc, stdout: ${out:0:160}"
check "without the identity file a restore fails, even with --force, and the data is untouched" \
  bash -c '[ "$1" != 0 ] && [[ "$0" != *"\"ok\":true"* ]] && [ "$2" = "$3" ]' "$out" "$rc" "$(in_home 'cat /h/workspace/hosted-marker.txt')" "$MARK"
as_root 'rm -rf /t/restore/identity.txt'   # some Compose versions leave an empty directory there

step "start again on the restored data"
wait_mem
dc up -d --no-build 2>&1 | tail -3
check "bot and proxy healthy" wait_healthy
START2=$HEALTHY_S
# D18 memory, where the cgroup cannot tell the peak (gVisor): sampled from here to the check.
mem_sample_start "$HT/tmp/mem-samples" mem_bot_id
rm -f "$JAR"
code=$(sso_post "$(token)")
check "a fresh token signs in (got $code)" test "$code" = 303
check "D18 backup: the marker written before the backup is back: $(dc exec -T bot cat /home/node/workspace/hosted-marker.txt 2>&1)" \
  test "$(dc exec -T bot cat /home/node/workspace/hosted-marker.txt 2>/dev/null)" = "$MARK"
file2=$(dc exec -T bot cat /home/node/workspace/smoke-file.txt 2>&1)
check "the file the agent's shell made is back: $file2" bash -c '[[ "$0" == *"created by the bot"* ]] && [ "$0" = "$1" ]' "$file1" "$file2"
seedlog2=$(seedlog); echo "entrypoint: $seedlog2"
check "no starter file was written again (the first conversation does not come back)" \
  bash -c '[ -n "$0" ] && [[ "$0" != *written* && "$0" != *updated* ]]' "$seedlog2"
check "and they are byte for byte what they were before the first conversation" test "$(seedfiles)" = "$SEED_SUMS0"
check "SOUL.md still has the name and emoji" bash -c '[[ "$0" == *"$1"* && "$0" == *"$2"* ]]' "$(bot_sh "cat $HH/SOUL.md")" "$NAME" "$EMOJI"
reply=$(chat hosted-memory "What was the code word I asked you to remember? Answer with just the code word.")
echo "reply: ${reply:0:200}"
check "D18 backup: the bot recalls the code word from before the backup (state.db came back)" bash -c '[[ "$0" == *OSPREY-77* ]]' "$reply"
u2=$(usage)
echo "model proxy counters after the restore: requests $(jget "$u2" total.requests) (they are not part of a backup and start again)"

# ---- the first conversation ----------------------------------------------------
# shellcheck source=scripts/first-conversation.sh
. "$REPO/scripts/first-conversation.sh"
jnum() { jget "$@"; }
FC_NAME=$NAME FC_EMOJI=$EMOJI FC_WALLET=$WALLET FC_TAOQ_MODE=$TAOQ_MODE first_conversation

# ---- the bot's container after the conversations ----------------------------------
# Memory (the cgroup's peak and OOM kills inside the container; where gVisor's
# cgroup v1 has neither, the use sampled since the restore with Docker's OOMKilled
# flag and restart count: scripts/mem-sample.sh), agent restarts (supervisord's
# program "hermes"), and errors in Hermes's own logs.
step "D18 memory: the bot's container after the conversations: memory, agent restarts, errors"
mem=$(dc exec -T bot python3 -I - < "$REPO/scripts/mem-check.py" 2>&1); mrc=$?
echo "    cgroup: $mem"
mem_sample_stop
memv=$(mem_verdict "$mem" "$mrc"); mrc=$?
hm_starts=$(dc logs bot 2>&1 | grep -a -c "spawned: 'hermes'")
dc logs bot 2>&1 | grep -a -E "exited: hermes|Killed|out of memory|MemoryError|Traceback|FATAL" | tail -12 | cut -c1-300 | sed 's/^/    /'
bot_sh "grep -a -h -i -E 'memoryerror|traceback|fatal' $HH/logs/*.log 2>/dev/null | tail -12 | cut -c1-300" 2>&1 | sed 's/^/    log: /'
check "D18 memory: no process killed for memory, the peak under the limit ($memv)" test "$mrc" = 0
check "D18 memory: the agent was started once in this container (no crash and restart: $hm_starts)" test "$hm_starts" = 1

# ---- a schedule asked for on Telegram ----------------------------------------------
# Telegram on, the way a controller sets it (a bot token and the owner's numeric
# Telegram user id in TELEGRAM_ALLOWED_USER_IDS, which the entrypoint exports as
# TELEGRAM_ALLOWED_USERS), with the Bot API of the "telegram" stub
# (scripts/telegram-stub.py) in place of api.telegram.org: the renderer maps the
# test-only TELEGRAM_API_ROOT to telegram.extra.base_url (Hermes
# adds the /bot path to a bare URL, H:plugins/platforms/telegram/telegram_network.py:621).
# The message goes the real way: the stub's getUpdates, Hermes's Telegram
# adapter, the agent, cronjob_manage, the reply by sendMessage.
step "Telegram: the allow-listed owner asks for a schedule (stand-in Bot API); another Telegram user is not let in"
TG_OWNER=424242; TG_OTHER=555001; TG=http://127.0.0.1:18998
sed -i -e "s/^TELEGRAM_BOT_TOKEN=.*/TELEGRAM_BOT_TOKEN=123456:hosted-test-not-a-real-token/" \
  -e "s/^TELEGRAM_ALLOWED_USER_IDS=.*/TELEGRAM_ALLOWED_USER_IDS=$TG_OWNER/" \
  -e "s|^HOSTED_TEST_TELEGRAM_API_ROOT=.*|HOSTED_TEST_TELEGRAM_API_ROOT=$TG|" "$APP/.env"
dc up -d --no-build bot 2>&1 | tail -1
check "bot and proxy healthy with Telegram on" wait_healthy
tgcfg=$(rendered '[(c.get("telegram") or {}).get("extra", {}).get("base_url")]')
tgusers=$(agent_env TELEGRAM_ALLOWED_USERS); tghome=$(agent_env TELEGRAM_HOME_CHANNEL)
check "Telegram: telegram.extra.base_url is the stand-in ($tgcfg), the agent's allowlist is exactly the owner ($tgusers)" \
  test "$tgcfg" = "[\"$TG\"]" -a "$tgusers" = "$TG_OWNER"
check "Telegram: the home channel, where reports go, is the owner's own chat ($tghome)" test "$tghome" = "$TG_OWNER"
tgleak=$(bot_sh "grep -l -F 'hosted-test-not-a-real-token' $HH/config.yaml $HH/.env $HH/auth.json 2>/dev/null" 2>&1)
check "Telegram: the bot token is written into no file of HERMES_HOME (config.yaml, .env, auth.json)${tgleak:+: $tgleak}" test -z "$tgleak"
tg() { dc exec -T bot curl -s -m 15 "$@"; }
calls=
for _ in $(seq 1 60); do calls=$(tg "$TG/test/calls"); [[ "$calls" == *getUpdates* ]] && break; sleep 2; done
check "the Telegram channel polls the stand-in Bot API ($calls)" bash -c '[[ "$0" == *getMe* && "$0" == *getUpdates* ]]' "$calls"
ASK_TG="Watch the SN70 champion for me"
asked() { brain_log | grep -a -c 'champion-watch step='; }   # the scripted model's turns on this request
a0=$(asked)
sid=$(tg -X POST --data-binary "$ASK_TG" "$TG/test/message?from=$TG_OTHER" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["update_id"])' 2>/dev/null)
# Measured only once the bot has fetched that update: its next getUpdates asks for
# an offset past it. Then a little time for anything it would do with it.
got=
for _ in $(seq 1 60); do
  off=$(tg "$TG/test/offset" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["offset"])' 2>/dev/null)
  [ -n "$sid" ] && [ "${off:-0}" -gt "$sid" ] && { got=1; break; }
  sleep 2
done
check "the stranger's message reached the bot (it polled past update ${sid:-?}: offset ${off:-?})" test "$got" = 1
sleep 20
a1=$(asked)
check "a Telegram user not on the allowlist reaches no model ($((a1 - a0)) model calls on the request) and makes no job" \
  bash -c '[ "$2" = 1 ] && [ "$0" = 0 ] && ! grep -q "\"name\":\"Champion watch\"" <<< "$1"' "$((a1 - a0))" "$(fc_job)" "$got"
other_sent=$(python3 -I -c 'import json,sys; print(sum(1 for m in json.loads(sys.argv[1] or "[]") if m.get("chat_id") == int(sys.argv[2])))' "$(tg "$TG/test/sent")" "$TG_OTHER" 2>/dev/null)
check "... and is sent nothing at all: no pairing code, no reply (${other_sent:-?} messages to that chat)" test "$got" = 1 -a "${other_sent:-1}" = 0
tg -X POST --data-binary "$ASK_TG" "$TG/test/message?from=$TG_OWNER" >/dev/null
sent=
for _ in $(seq 1 90); do
  sent=$(tg "$TG/test/sent")
  python3 -I -c 'import json,sys; sys.exit(0 if any(m.get("chat_id") == int(sys.argv[2]) and ("Scheduled" in (m.get("text") or "") or "SCRIPTED-BRAIN" in (m.get("text") or "")) for m in json.loads(sys.argv[1] or "[]")) else 1)' "$sent" "$TG_OWNER" 2>/dev/null && break
  sleep 2
done
tgreply=$(python3 -I -c 'import json,sys; t=[m.get("text") or "" for m in json.loads(sys.argv[1] or "[]") if m.get("chat_id") == int(sys.argv[2])]; print(t[-1] if t else "")' "$sent" "$TG_OWNER" 2>/dev/null)
echo "reply on Telegram: ${tgreply:0:300}"
cjob=$(fc_job | grep -a '"name":"Champion watch"' | head -1)
echo "the job: ${cjob:0:500}"
check "the owner's request on Telegram made the job with cronjob_manage: \"Champion watch\", cron 0 */6 * * *, no_agent, script champion-watch.sh running taoq-job uids 70 --watch --text, deliver telegram" \
  python3 -I -c '
import json, sys
j = json.loads(sys.argv[1]); s = j.get("schedule") or {}
ok = (j.get("enabled") is True and s.get("expr") == "0 */6 * * *" and j.get("no_agent") is True and j.get("script") == "champion-watch.sh"
      and j.get("deliver") == "telegram"
      and "taoq-job uids 70 --watch --text" in sys.argv[2])
sys.exit(0 if ok else 1)' "${cjob:-null}" "$(bot_sh "cat $HH/scripts/champion-watch.sh" 2>/dev/null)"
check "the reply went back to the owner on Telegram, and it is not a refusal" \
  bash -c '[[ "$0" == *"Scheduled: the SN70 champion watch"* && "$0" != *"BLOCKED"* && "$0" != *SCRIPTED-BRAIN* ]]' "$tgreply"
check "the owner's message reached the model: $(( $(asked) - a1 )) model call(s) on it (list, write, create, reply)" test "$(( $(asked) - a1 ))" -ge 1
uidsout=$(bot_sh 'cat > /tmp/taoq-uids.json.gz' < bot/tools/fixtures/finney-uids.json.gz; bot_sh 'TAOQ_FIXTURE=/tmp/taoq-uids.json.gz TAOQ_ENDPOINTS=ws://127.0.0.1:9 taoq uids 70 --text --no-save' 2>&1)
echo "$uidsout" | head -3 | cut -c1-200 | sed 's/^/    /'
check "taoq uids runs in the image (recorded read): the SN70 leader is named" bash -c '[[ "$0" == "SN70 Fugal"* && "$0" == *"Leader (most incentive"* ]]' "$uidsout"

# A report with Telegram on goes to the owner's Telegram chat as printed, with no model call
# (bot/report-delivery.py, AGENTS.md: deliver "telegram"). The owner asks for a run on Telegram:
# the asking turn takes 2 model calls (run, reply), the run itself none, and its first check
# ("Watching from now") arrives in the owner's chat from the gateway's scheduler.
[ "$TAOQ_MODE" = fixture ] && bot_sh 'cp /tmp/taoq-uids.json.gz /tmp/taoq-fixture.json.gz'
cjid=$(python3 -I -c 'import json,sys
try: print(json.loads(sys.argv[1])["id"])
except Exception: print("")' "${cjob:-null}")
owner_texts() { python3 -I -c 'import json,sys; print(json.dumps([m.get("text") or "" for m in json.loads(sys.argv[1] or "[]") if m.get("chat_id") == int(sys.argv[2])]))' "$(tg "$TG/test/sent")" "$TG_OWNER" 2>/dev/null; }
n_watch() { python3 -I -c 'import json,sys; print(sum("Watching from now" in t for t in json.loads(sys.argv[1] or "[]")))' "$(owner_texts)"; }
cronrun_calls() { brain_log | grep -a -c '\[brain\] cronrun -> '; }
c0=$(fc_calls); bc0=$(fc_botchat_calls); cr0=$(cronrun_calls); w0=$(n_watch); at0=$(fc_job_field "$cjid" 'j.get("last_run_at")')
tg -X POST --data-binary "Run the champion watch now: job $cjid" "$TG/test/message?from=$TG_OWNER" >/dev/null
fc_wait_run "$cjid" "$at0" || true
w1=$w0
for _ in $(seq 1 45); do w1=$(n_watch); [ "${w1:-0}" -gt "${w0:-0}" ] && break; sleep 2; done
sleep 5
echo "Champion watch run: last_status=$(fc_job_field "$cjid" 'j.get("last_status")') last_delivery_error=$(fc_job_field "$cjid" 'j.get("last_delivery_error")')"
python3 -I -c 'import json,sys; t=[x for x in json.loads(sys.argv[1] or "[]") if "Watching from now" in x]; print("delivered on Telegram:", (t[-1] if t else "")[:300].replace("\n", " | "))' "$(owner_texts)"
check "Telegram report delivery: the Champion watch's first check arrived in the owner's Telegram chat (messages with it: $w0 -> $w1)" \
  test "${w1:-0}" -gt "${w0:-0}"
# A "run now" asked on Telegram is dispatched in the background, and Hermes hands its completion
# back to that chat as one more turn (the cronrun kind); a scheduled run has no asking chat.
check "... with no model call for the report: $(( $(fc_calls) - c0 )) calls (the 2 of the asking turn), $(( $(fc_botchat_calls) - bc0 )) Bot Chat turns; the manual run's completion notice: $(( $(cronrun_calls) - cr0 )) turn(s)" \
  test "$(( $(fc_calls) - c0 ))" = 2 -a "$(( $(fc_botchat_calls) - bc0 ))" = 0 -a "$(( $(cronrun_calls) - cr0 ))" -le 1
echo "the model's view of the turns since the request:"; brain_log | grep -a -E '\[brain\] (kind=|last message:)' | tail -n 10 | cut -c1-220 | sed 's/^/    /'
check "... recorded as ok, delivered without an error" \
  bash -c '[ "$0" = ok ] && { [ "$1" = None ] || [ -z "$1" ]; }' "$(fc_job_field "$cjid" 'j.get("last_status")')" "$(fc_job_field "$cjid" 'j.get("last_delivery_error")')"


# ---- the upgrade from OpenClaw (D18 upgrade-from-openclaw) -----------------------
# The previous release runs in a room of its own: its compose files, its bot and
# proxy images, its scripted model (OpenClaw's tools). It has a first conversation
# and one schedule, the owner edits SOUL.md, and it takes a hot backup: format 1.
# Then the new bundle restores that object into an empty DATA_DIR (restore.sh only
# unpacks) and the new image migrates it at its first start (bot/migrate-openclaw.py).
step "D18 upgrade-from-openclaw: the previous release (OpenClaw) makes state, a format-1 hot backup, the new image restores and migrates it"
UP=$HT/upgrade; PREV_REF=${HOSTED_TEST_PREV_REF:-b53f6b6}; PREV_BUNDLE=${HOSTED_TEST_PREV_BUNDLE:-}
if [ -n "$PREV_BUNDLE" ] && [ -f "$PREV_BUNDLE/images.env" ]; then
  : "${BOT_IMAGE_PREV:=$(sed -n 's/^BOT_IMAGE=//p' "$PREV_BUNDLE/images.env")}"
  : "${PROXY_IMAGE_PREV:=$(sed -n 's/^PROXY_IMAGE=//p' "$PREV_BUNDLE/images.env")}"
fi
UPGRADE=run
if [ "${HOSTED_TEST_UPGRADE:-}" = skip ]; then
  UPGRADE=skip; echo "NOT RUN: the upgrade from OpenClaw (HOSTED_TEST_UPGRADE=skip). A release needs it."
elif [ -z "${BOT_IMAGE_PREV:-}" ] || [ -z "${PROXY_IMAGE_PREV:-}" ]; then
  UPGRADE=skip; bad "D18 upgrade-from-openclaw: NOT RUN: set BOT_IMAGE_PREV and PROXY_IMAGE_PREV (or HOSTED_TEST_PREV_BUNDLE) to the last OpenClaw release"
fi
if [ "$UPGRADE" = run ]; then
  dc down 2>&1 | tail -1    # the new stack's port is needed for the old one
  mkdir -p "$UP/app" "$UP/prev" "$UP/store" "$UP/restore"
  for f in compose.yaml compose.cathedral.yaml compose.hosted.yaml; do
    if [ -n "$PREV_BUNDLE" ]; then cp "$PREV_BUNDLE/$f" "$UP/app/$f"; else git -C "$REPO" show "$PREV_REF:$f" > "$UP/app/$f"; fi
  done
  git -C "$REPO" archive "$PREV_REF" scripts | tar -x -C "$UP/prev" || bad "cannot read scripts/ at $PREV_REF"
  # Its overlay's "netns" holder is the official Caddy image, which gVisor (a Cathedral room) cannot
  # unpack (file capability); it only sleeps, so the pinned Python image stands in.
  sed -i 's|image: caddy@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0|image: python@sha256:9ef1a599f863231c3d91e941389bfdc4a2d6070557243d54df1a4e57015b960e|' \
    "$UP/prev/scripts/hosted-test.compose.yaml"
  BRAIN_IMG_PREV="${BRAIN_IMG}-openclaw"
  docker build -q -t "$BRAIN_IMG_PREV" "$UP/prev/scripts/scripted-brain" >/dev/null || bad "the previous scripted model did not build"
  for img in "$BOT_IMAGE_PREV" "$PROXY_IMAGE_PREV"; do
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null || bad "cannot pull $img"
  done
  RECIPIENT2=$(docker run --rm --network none --user 0:0 --cap-drop ALL --cap-add DAC_OVERRIDE --cap-add CHOWN --cap-add FOWNER \
    -v "$UP/restore:/k" --entrypoint sh "$BOT_IMG" -c \
    'umask 077 && age-keygen -o /k/identity.txt 2>/dev/null && chown 1000:1000 /k/identity.txt && age-keygen -y /k/identity.txt')
  FIX="TAOQ_RECORD=/tmp/taoq-record.json TAOQ_FEED_FIXTURE=/tmp/taoq-feed.json TAOQ_FIXTURE=/tmp/taoq-fixture.json.gz TAOQ_ENDPOINTS=ws://127.0.0.1:9"
  sed -e "s|^COMPOSE_FILE=.*|COMPOSE_FILE=compose.yaml:compose.cathedral.yaml:compose.hosted.yaml:$UP/prev/scripts/smoke.compose.yaml:$UP/prev/scripts/hosted-test.compose.yaml|" \
    -e "s|^DATA_DIR=.*|DATA_DIR=$UP/data|" -e "s|^BOT_IMAGE=.*|BOT_IMAGE=$BOT_IMAGE_PREV|" -e "s|^PROXY_IMAGE=.*|PROXY_IMAGE=$PROXY_IMAGE_PREV|" \
    -e "s|^BRAIN_IMAGE=.*|BRAIN_IMAGE=$BRAIN_IMG_PREV|" -e "s|^BRAIN_TAOQ_ENV=.*|BRAIN_TAOQ_ENV=$FIX|" \
    -e "s|^BACKUP_AGE_RECIPIENT=.*|BACKUP_AGE_RECIPIENT=$RECIPIENT2|" -e "s|^RESTORE_IDENTITY_FILE=.*|RESTORE_IDENTITY_FILE=$UP/restore/identity.txt|" \
    -e "s|^HOSTED_TEST_STORE_SCRIPT=.*|HOSTED_TEST_STORE_SCRIPT=$UP/prev/scripts/object-store.py|" -e "s|^HOSTED_TEST_STORE_DIR=.*|HOSTED_TEST_STORE_DIR=$UP/store|" \
    -e "s|^HOSTED_TEST_TELEGRAM_SCRIPT=.*|HOSTED_TEST_TELEGRAM_SCRIPT=$UP/prev/scripts/telegram-stub.py|" \
    -e "s|^TELEGRAM_BOT_TOKEN=.*|TELEGRAM_BOT_TOKEN=|" -e "s|^TELEGRAM_ALLOWED_USER_IDS=.*|TELEGRAM_ALLOWED_USER_IDS=|" \
    -e "s|^HOSTED_TEST_TELEGRAM_API_ROOT=.*|HOSTED_TEST_TELEGRAM_API_ROOT=|" "$APP/.env" > "$UP/app/.env"
  chmod 600 "$UP/app/.env"
  wait_mem
  dcu up -d --no-build 2>&1 | tail -3
  check "the previous release (OpenClaw, $BOT_IMAGE_PREV) is healthy" wait_healthy dcu
  rm -f "$JAR"; code=$(sso_post "$(token)")
  check "signed in to the previous release (got $code)" test "$code" = 303
  # The previous release's chat API: OpenClaw's model name and the "user" field.
  chat_prev() { curl -s -b "$JAR" --max-time 600 "$BASE/v1/chat/completions" -H 'Content-Type: application/json' \
    -d "$(python3 -I -c 'import json,sys;print(json.dumps({"model":"openclaw/default","user":sys.argv[1],"messages":[{"role":"user","content":sys.argv[2]}]}))' "$1" "$2")" |
    python3 -I -c 'import json,sys
try: print(json.loads(sys.stdin.read())["choices"][0]["message"]["content"] or "")
except Exception: print("RAW")'; }
  dcu exec -T bot sh -c 'cat > /tmp/taoq-fixture.json.gz' < bot/tools/fixtures/finney.json.gz
  python3 -I -c 'import json,sys
print(json.dumps({"by_request": {"subnets": json.load(open(sys.argv[1])), "network": json.load(open(sys.argv[2]))}}))' \
    bot/tools/fixtures/feed-sn70.json bot/tools/fixtures/feed-network.json | dcu exec -T bot sh -c 'cat > /tmp/taoq-feed.json'
  for _ in $(seq 1 12); do r=$(chat_prev upgrade-memory "Please remember this code word for later: HERON-55. Reply with one short friendly sentence."); [[ "$r" == *HERON-55* ]] && break; sleep 5; done
  echo "previous release, code word: ${r:0:120}"
  r=$(chat_prev first-run "Hi"); echo "previous release, greeting: ${r:0:80}..."
  r=$(chat_prev first-run "Yes please, the daily briefing. My time zone is America/New_York.")
  echo "previous release, schedule: ${r:0:200}"
  check "the previous release made its schedule and notes (USER.md time zone, MEMORY.md the Daily briefing job)" \
    bash -c '[[ "$0" == *"Scheduled: this briefing"* ]] && grep -q "America/New_York" <<< "$1" && grep -q "Daily briefing" <<< "$2"' \
    "$r" "$(dcu exec -T bot cat /home/node/workspace/USER.md 2>&1)" "$(dcu exec -T bot cat /home/node/workspace/MEMORY.md 2>&1)"
  dcu exec -T bot sh -c 'printf "\nOwner note: likes haiku.\n" >> /home/node/workspace/SOUL.md'
  out=$(printf '%s\n' "$STORE/upgrade.tar.age?X-Amz-Signature=$SIGNATURE" |
    dcu exec -T -e BACKUP_ALLOW_INSECURE_URL=1 bot /opt/fugal-bot/backup.sh hot 2>/dev/null)
  echo "previous release, hot backup: $out"
  check "the previous release took a hot backup (OpenClaw, format 1)" bash -c '[[ "$0" == "{\"ok\":true,\"kind\":\"hot\","* ]]' "$out"
  dcu down -v 2>&1 | tail -1
  as_root 'rm -rf /t/upgrade/data'

  # The new bundle (this run's compose files and images) on an empty DATA_DIR.
  sed -i -e "s|^DATA_DIR=.*|DATA_DIR=$UP/data2|" -e "s|^HOSTED_TEST_STORE_DIR=.*|HOSTED_TEST_STORE_DIR=$UP/store|" \
    -e "s|^BACKUP_AGE_RECIPIENT=.*|BACKUP_AGE_RECIPIENT=$RECIPIENT2|" -e "s|^RESTORE_IDENTITY_FILE=.*|RESTORE_IDENTITY_FILE=$UP/restore/identity.txt|" \
    -e "s|^TELEGRAM_BOT_TOKEN=.*|TELEGRAM_BOT_TOKEN=|" -e "s|^TELEGRAM_ALLOWED_USER_IDS=.*|TELEGRAM_ALLOWED_USER_IDS=|" \
    -e "s|^HOSTED_TEST_TELEGRAM_API_ROOT=.*|HOSTED_TEST_TELEGRAM_API_ROOT=|" "$APP/.env"
  dc up -d --no-build store 2>&1 | tail -1
  wait_store
  out=$(printf '%s\n' "$STORE/upgrade.tar.age?X-Amz-Signature=$SIGNATURE" |
    dc run --rm -T -e BACKUP_ALLOW_INSECURE_URL=1 restore 2>"$HT/tmp/err"); rc=$?
  echo "restore of the format-1 backup with the new image: exit $rc, $out"
  [ "$rc" = 0 ] || tail -5 "$HT/tmp/err"
  check "D18 upgrade-from-openclaw: restore.sh accepts the format-1 backup (exit 0, ok, one line)" \
    bash -c '[ "$1" = 0 ] && [[ "$0" == "{\"ok\":true,"* ]] && [ "$(printf "%s\n" "$0" | wc -l)" = 1 ]' "$out" "$rc"
  dc up -d --no-build 2>&1 | tail -3
  check "D18 upgrade-from-openclaw: the new image starts healthy on the OpenClaw data (the migrator ran first)" wait_healthy
  START3=$HEALTHY_S
  dc logs bot 2>&1 | grep -a -i 'migrat' | tail -3 | cut -c1-300 | sed 's/^/    /'
  marker=$(bot_sh "cat $HH/.fugal-migrated-from-openclaw" 2>&1)
  echo "migration marker: ${marker:0:400}"
  check "D18 upgrade-from-openclaw: the migration marker is there and is JSON" \
    python3 -I -c 'import json,sys; sys.exit(0 if isinstance(json.loads(sys.argv[1]), dict) else 1)' "$marker"
  soul=$(bot_sh "cat $HH/SOUL.md" 2>&1)
  check "D18 upgrade-from-openclaw: identity: SOUL.md has the bot's name and the owner's edit" \
    bash -c '[[ "$0" == *"$1"* && "$0" == *"likes haiku"* ]]' "$soul" "$NAME"
  check "D18 upgrade-from-openclaw: memory: memories/USER.md has the time zone, memories/MEMORY.md the Daily briefing job" \
    bot_sh "grep -q 'America/New_York' $HH/memories/USER.md && grep -q 'Daily briefing' $HH/memories/MEMORY.md"
  mjob=$(hdb jobs | grep -a '"name":"Daily briefing"' | head -1)
  echo "migrated job: ${mjob:0:400}"
  mscript=$(python3 -I -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("script") or "")
except Exception: print("")' "$mjob")
  check "D18 upgrade-from-openclaw: the schedule: a Hermes job \"Daily briefing\", cron 0 8 * * *, no_agent, deliver bot-chat (no Telegram here), its script in \$HERMES_HOME/scripts calling taoq-job" \
    bash -c 'python3 -I -c "import json,sys; j=json.loads(sys.argv[1]); s=j.get(\"schedule\") or {}; sys.exit(0 if s.get(\"expr\")==\"0 8 * * *\" and j.get(\"no_agent\") is True and j.get(\"deliver\")==\"bot-chat\" else 1)" "$0" && [[ "$1" == *taoq-job* ]]' \
    "${mjob:-null}" "$(bot_sh "cat $HH/scripts/$mscript" 2>/dev/null)"
  chats=$(bot_sh 'grep -rl "HERON-55" /home/node/workspace/old-chats 2>/dev/null | head -1' 2>&1)
  # Old chats: exported (old-chats/ holds the old conversation and the marker counts the files),
  # or skipped (no old-chats/ and the marker's old_chats.skipped gives the reason). Nothing else passes.
  j2=$(python3 -I -c 'import json,sys
m = json.loads(sys.argv[1]).get("old_chats") if sys.argv[1].lstrip().startswith("{") else None
exported = bool(sys.argv[2]); dir_there = sys.argv[3] == "yes"
if exported and isinstance(m, dict) and isinstance(m.get("exported"), int) and m["exported"] >= 1: print("exported")
elif not exported and not dir_there and isinstance(m, dict) and isinstance(m.get("skipped"), str) and m["skipped"].strip(): print("skipped")
else: print("neither: " + json.dumps(m)[:200])' "$marker" "$chats" "$(bot_sh 'test -d /home/node/workspace/old-chats && echo yes || echo no')" 2>&1)
  check "D18 upgrade-from-openclaw: old chats exported or skipped: $j2" bash -c '[ "$0" = exported ] || [ "$0" = skipped ]' "$j2"
  check "D18 upgrade-from-openclaw: ~/.openclaw was moved aside to ~/.openclaw-archive-*" \
    bot_sh 'test ! -e /home/node/.openclaw && ls -d /home/node/.openclaw-archive-* >/dev/null 2>&1'
  check "D18 upgrade-from-openclaw: AGENTS.md is the Hermes one (names cronjob_manage)" bot_sh 'grep -q cronjob_manage /home/node/workspace/AGENTS.md'
  rm -f "$JAR"; sso_post "$(token)" >/dev/null
  reply=$(chat upgrade-after "Please remember this code word for later: KITE-9. Reply with one short friendly sentence.")
  check "D18 upgrade-from-openclaw: a chat round trip on the migrated bot" bash -c '[[ "$0" == *"code word KITE-9"* ]]' "$reply"
  before=$(bot_sh "sha256sum $HH/.fugal-migrated-from-openclaw $HH/SOUL.md $HH/memories/*.md" 2>&1; hdb jobs | python3 -I -c 'import json,sys; print(sorted(json.loads(l)["id"] for l in sys.stdin if l.strip()))')
  dc up -d --no-build --force-recreate bot 2>&1 | tail -1
  check "healthy after a second start on the migrated data" wait_healthy
  START4=$HEALTHY_S
  after=$(bot_sh "sha256sum $HH/.fugal-migrated-from-openclaw $HH/SOUL.md $HH/memories/*.md" 2>&1; hdb jobs | python3 -I -c 'import json,sys; print(sorted(json.loads(l)["id"] for l in sys.stdin if l.strip()))')
  check "D18 upgrade-from-openclaw: the second start migrates nothing again (marker, SOUL.md, memories and jobs unchanged)" \
    test -n "$before" -a "$before" = "$after"
fi

echo
echo "== numbers"
echo "start to healthy: ${START1}s (new data directory), ${START2}s (restored), ${START3:-?}s (upgraded from an OpenClaw backup: migration), ${START4:-?}s (the same data again)"
echo "hot backup:  $(jget "$HOT_JSON" bytes) bytes in $(jget "$HOT_JSON" seconds) s"
echo "cold backup: $(jget "$COLD_JSON" bytes) bytes in $(jget "$COLD_JSON" seconds) s"
echo "restore:     $(jget "$RESTORE_JSON" files) files in $(jget "$RESTORE_JSON" seconds) s"
echo "NOT RUN: the tunnel service (needs a real Cloudflare token); only its definition was checked."
echo; echo "== result: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
