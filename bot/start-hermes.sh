#!/bin/sh
# Started by supervisord ([program:hermes]): wait for the bot's screen, then run Hermes's gateway
# (the web chat on :9120, the agent API on :8642, Telegram when a token is set, the scheduler).
# Only this process gets the sign-in token, the Telegram token and the Telegram allowlist.
# supervisord restarts it on its own (without entrypoint.sh), so everything that must hold at
# every gateway start is done here.
set -eu
i=0
while ! xdpyinfo -display :1 >/dev/null 2>&1; do
  i=$((i + 1)); [ "$i" -gt 60 ] && break; sleep 0.5
done

# Before every gateway start: move aside a ~/.hermes/.env (Hermes loads it over this process's
# environment) or an auth.json holding a credential, and force our config keys back.
/opt/hermes/.venv/bin/python -I /opt/fugal-bot/render-config.py

# The session's working directory: Hermes reads AGENTS.md from it.
cd "$HOME/workspace"

TOKEN_FILE=/run/hermes-auth/hermes.token
# The Webapp reads the token from the file itself (file: form, so the value is not in this
# process's environment); the agent API takes it only as a value (no file form in Hermes).
export HERMES_DASHBOARD_SESSION_TOKEN="file:$TOKEN_FILE"
API_SERVER_KEY=$(cat "$TOKEN_FILE")
export API_SERVER_KEY

# The agent API. Hermes switches it on whenever API_SERVER_KEY is set (API_SERVER_ENABLED is only
# documentation there), so it always runs: the health check and the backup's running check use it.
# With ENABLE_OPENAI_API=false it listens on the container's loopback only (and the proxy answers
# /v1/* with 404); healthcheck.sh follows the same rule.
api_host="${API_BIND:-127.0.0.1}"
[ "${ENABLE_OPENAI_API:-}" = "false" ] && api_host=127.0.0.1
case "$api_host" in
  0.0.0.0 | :: | "[::]" | "")
    echo "[fugal-bot] API_BIND must be one address (the container's own or 127.0.0.1), not '$api_host'" >&2
    exit 2 ;;
esac
export API_SERVER_ENABLED=true API_SERVER_HOST="$api_host" API_SERVER_PORT=8642

# Telegram: on when a token is set. Only the numeric user ids in TELEGRAM_ALLOWED_USER_IDS may
# talk to the bot; with none, nobody can. FUGAL_TELEGRAM_OWNER_IDS is what /etc/hermes/config.yaml
# (telegram.allow_from) and /etc/hermes/.env (TELEGRAM_ALLOWED_USERS) pin, so neither a config edit
# nor a ~/.hermes/.env line can widen it. Strangers get no answer and no pairing code.
ids=""
if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then
  for id in $(printf '%s' "${TELEGRAM_ALLOWED_USER_IDS:-}" | tr ',' ' '); do
    case "$id" in
      *[!0-9]* | 0*) echo "[fugal-bot] TELEGRAM_ALLOWED_USER_IDS: skipped an entry that is not a numeric user id" >&2 ;;
      *) ids="${ids:+$ids,}$id" ;;
    esac
  done
  [ -n "$ids" ] || echo "[fugal-bot] Telegram is on with no allowed user id: nobody can reach the bot there" >&2
else
  unset TELEGRAM_BOT_TOKEN TELEGRAM_API_ROOT 2>/dev/null || true
fi
export FUGAL_TELEGRAM_OWNER_IDS="$ids"
if [ -n "$ids" ]; then export TELEGRAM_ALLOWED_USERS="$ids"; else unset TELEGRAM_ALLOWED_USERS 2>/dev/null || true; fi
unset TELEGRAM_ALLOWED_USER_IDS 2>/dev/null || true

# Hermes's own binary, not the /opt/hermes/bin shim (that one only re-execs this as the image's
# "hermes" user when started as root).
exec /opt/hermes/.venv/bin/hermes gateway run
