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
# logged. x11vnc requires it; our noVNC page at /desktop/ (only reachable past
# the password gate) gets it in the URL fragment, which browsers never send to
# the server, so it is not in any log. VNC passwords are at most 8 characters.
mkdir -p "$HOME/.vnc"
VNC_PASSWORD_FILE="$HOME/.vnc/password.txt"
if [ ! -s "$VNC_PASSWORD_FILE" ]; then
  head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 8 > "$VNC_PASSWORD_FILE"
fi
chmod 600 "$VNC_PASSWORD_FILE"
export VNC_PASSWORD_FILE
# noVNC web root with a landing page that carries the password in the fragment.
rm -rf /tmp/novnc-web && cp -r /usr/share/novnc /tmp/novnc-web
vncpw=$(cat "$VNC_PASSWORD_FILE")
target="vnc.html?autoconnect=1&amp;resize=scale&amp;reconnect=1&amp;path=desktop/websockify#password=${vncpw}"
cat > /tmp/novnc-web/index.html <<HTML
<!doctype html><meta charset="utf-8"><title>Bot desktop</title>
<meta name="referrer" content="no-referrer">
<meta http-equiv="refresh" content="0; url=${target}">
<a href="${target}">Open the bot's desktop</a>
HTML
unset vncpw target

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

/opt/hermes/.venv/bin/python -I /opt/fugal-bot/render-config.py

exec /usr/bin/supervisord -c /etc/fugal-bot/supervisord.conf
