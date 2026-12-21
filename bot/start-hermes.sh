#!/bin/sh
# Started by supervisord ([program:hermes]): wait for the bot's screen, then run Hermes's gateway
# (the web chat on :9120, the agent API on :8642, Telegram when a token is set, the scheduler).
# Only this process gets the sign-in token and the Telegram allowlist in its environment.
set -eu
i=0
while ! xdpyinfo -display :1 >/dev/null 2>&1; do
  i=$((i + 1)); [ "$i" -gt 60 ] && break; sleep 0.5
done
# The session's working directory: Hermes reads AGENTS.md from it.
cd "$HOME/workspace"

TOKEN_FILE=/run/hermes-auth/hermes.token
# The Webapp reads the token from the file itself (file: form, so the value is not in this
# process's environment); the agent API takes it only as a value.
export HERMES_DASHBOARD_SESSION_TOKEN="file:$TOKEN_FILE"
API_SERVER_KEY=$(cat "$TOKEN_FILE")
export API_SERVER_KEY

# The agent API. Hermes switches it on whenever API_SERVER_KEY is set (API_SERVER_ENABLED is only
# documentation there), so it always runs: the health check and the backup's running check use it.
# ENABLE_OPENAI_API=false closes it at the proxy (/v1/* answers 404), not here.
api_host="${API_BIND:-127.0.0.1}"
case "$api_host" in
  0.0.0.0 | :: | "[::]" | "")
    echo "[fugal-bot] API_BIND must be one address (the container's own or 127.0.0.1), not '$api_host'" >&2
    exit 2 ;;
esac
export API_SERVER_ENABLED=true API_SERVER_HOST="$api_host" API_SERVER_PORT=8642

# Telegram: on when a token is set. Only the numeric user ids in TELEGRAM_ALLOWED_USER_IDS may
# talk to the bot; with none, nobody can (Hermes answers no stranger and offers no pairing:
# telegram.unauthorized_dm_behavior in /etc/hermes/config.yaml).
if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then
  ids=""
  for id in $(printf '%s' "${TELEGRAM_ALLOWED_USER_IDS:-}" | tr ',' ' '); do
    case "$id" in
      *[!0-9]* | 0*) echo "[fugal-bot] TELEGRAM_ALLOWED_USER_IDS: skipped an entry that is not a numeric user id" >&2 ;;
      *) ids="${ids:+$ids,}$id" ;;
    esac
  done
  if [ -n "$ids" ]; then
    export TELEGRAM_ALLOWED_USERS="$ids"
  else
    unset TELEGRAM_ALLOWED_USERS
    echo "[fugal-bot] Telegram is on with no allowed user id: nobody can reach the bot there" >&2
  fi
else
  unset TELEGRAM_BOT_TOKEN TELEGRAM_ALLOWED_USERS TELEGRAM_API_ROOT 2>/dev/null || true
fi
unset TELEGRAM_ALLOWED_USER_IDS 2>/dev/null || true

# Hermes's own binary, not the /opt/hermes/bin shim (that one only re-execs this as the image's
# "hermes" user when started as root).
exec /opt/hermes/.venv/bin/hermes gateway run
