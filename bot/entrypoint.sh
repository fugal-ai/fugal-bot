#!/bin/sh
# Bot container entrypoint (runs as uid 1000 "node"; never root). PID 1 is tini.
# Lays out the volume, checks the sign-in token, migrates an OpenClaw data directory once, seeds the
# workspace, renders the Hermes config, then hands over to supervisord (desktop + Hermes).
# Any failure stops the start here: the container exits, restarts, and the log says why.
set -eu
umask 077

: "${HERMES_HOME:=$HOME/.hermes}"
export HERMES_HOME

# The persistent volume is mounted at /home/node. First start: lay it out.
mkdir -p "$HERMES_HOME/memories" "$HERMES_HOME/skills" "$HERMES_HOME/scripts" "$HERMES_HOME/cron" \
  "$HOME/workspace" "$HOME/Desktop" "$HOME/.config"
[ -e "$HOME/Desktop/workspace" ] || ln -s "$HOME/workspace" "$HOME/Desktop/workspace"
# Hermes's runtime directory (XDG_RUNTIME_DIR): container-scoped, never on the volume.
mkdir -p /tmp/hermes-runtime && chmod 700 /tmp/hermes-runtime

# OpenAI-compatible clients want some key. This container only ever gets a
# placeholder: the real key stays in the modelproxy service, which replaces
# the Authorization header of every model request.
: "${MODEL_API_KEY:=held-by-modelproxy}"
export MODEL_API_KEY
: "${NOVNC_LISTEN:=0.0.0.0:6080}"
export NOVNC_LISTEN
: "${DESKTOP_GEOMETRY:=1280x800}"
export DESKTOP_GEOMETRY

# The sign-in token (one per data directory, made by volume-init outside the bot's home, mounted
# read-only). The proxy presents it to Hermes's Webapp and agent API; start-hermes.sh reads it.
# Never printed.
TOKEN_FILE=/run/hermes-auth/hermes.token
if [ ! -s "$TOKEN_FILE" ]; then
  echo "[fugal-bot] $TOKEN_FILE is missing or empty: run 'docker compose up volume-init' (it makes the sign-in token); not starting" >&2
  exit 1
fi
if ! LC_ALL=C grep -qxE '[A-Za-z0-9_-]{43}' "$TOKEN_FILE" || [ "$(wc -l < "$TOKEN_FILE")" -gt 1 ]; then
  echo "[fugal-bot] $TOKEN_FILE is not one 43-character token; not starting" >&2
  exit 1
fi

# VNC password (VncAuth): generated once, kept on the volume (mode 600), never
# logged. x11vnc requires it. The noVNC landing page at /desktop/ (baked into the
# image, only reachable past the password gate) reads it through a link in its
# root-owned web root and hands it to noVNC in the URL fragment, which browsers
# never send to the server. VNC passwords are at most 8 characters.
mkdir -p "$HOME/.vnc"
VNC_PASSWORD_FILE="$HOME/.vnc/password.txt"
if [ ! -s "$VNC_PASSWORD_FILE" ]; then
  head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 8 > "$VNC_PASSWORD_FILE"
fi
chmod 600 "$VNC_PASSWORD_FILE"
export VNC_PASSWORD_FILE

# Hermes's runtime state names processes of the container that wrote it (after a restart, a
# restore or a recreate it is another container's). Hermes clears these only in its own s6 boot
# (hermes_cli/container_boot.py), which this image does not use. One bot = one container = one
# gateway on this volume, and supervisord starts it only after this script, so this is safe.
rm -f "$HERMES_HOME/gateway.pid" "$HERMES_HOME/cron.pid" "$HERMES_HOME/processes.json" \
  "$HERMES_HOME/gateway_state.json"

# An OpenClaw data directory (a restored format-1 backup, or a room switched in place): move the
# owner's identity, notes and schedules into Hermes, once (migrate-openclaw.py; it writes a marker
# and archives ~/.openclaw). A failure stops the start.
if [ -e "$HOME/.openclaw/openclaw.json" ] && [ ! -e "$HERMES_HOME/.fugal-migrated-from-openclaw" ]; then
  echo "[fugal-bot] OpenClaw data found: migrating it to Hermes (once)"
  if ! /opt/hermes/.venv/bin/python -I /opt/fugal-bot/migrate-openclaw.py; then
    echo "[fugal-bot] the OpenClaw migration failed (see above); not starting" >&2
    exit 1
  fi
fi

# Starter files for the agent (identity, house rules, the first-conversation script). A file is
# only ever replaced while it is still exactly what an image wrote; edited files are kept (see
# seed-workspace.mjs). Before the renderer: no config file yet is how a new data directory is told.
if [ "${SEED_WORKSPACE:-}" = "1" ]; then
  node /opt/fugal-bot/seed-workspace.mjs
fi

# Also run by start-hermes.sh before every gateway start; here so that a bad setting stops the
# container at once, with the reason in its log.
/opt/hermes/.venv/bin/python -I /opt/fugal-bot/render-config.py

# The Webapp's "Hermes got a new look" splash (for people who used Hermes before its redesign) and
# its first-time splash cover the chat until dismissed; every browser asks the server for this
# ledger (a shared UI preference in $HERMES_HOME/ui-preferences.json,
# H:apps/desktop/src/lib/ui-preferences/keys.ts). Mark both "not applicable" once, only when the
# bot has no ledger yet, so a later dismissal or choice of the owner is never overwritten.
( cd /opt/hermes && /opt/hermes/.venv/bin/python -I -c '
import json, sys
sys.path.insert(0, "/opt/hermes")
from hermes_cli.ui_preferences import read_preferences, write_preferences
key = "hermes.desktop.guidance.v1"
if key not in (read_preferences().get("values") or {}):
    write_preferences({key: json.dumps({"renameSplash": "not_applicable", "firstTimeSplash": "not_applicable"})})
' ) || echo "[fugal-bot] could not pre-set the Webapp splash ledger (the splash will show once)" >&2

exec /usr/bin/supervisord -c /etc/fugal-bot/supervisord.conf
