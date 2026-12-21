#!/bin/sh
# Writes the Caddyfile for one of two modes, then runs Caddy (as non-root).
#   PUBLIC_HOSTNAME set   -> HTTPS with an automatic Let's Encrypt certificate
#                            (TLS-ALPN challenge on the one published port, 443).
#   PUBLIC_HOSTNAME empty -> plain HTTP (meant for 127.0.0.1 only).
# Addresses are overridable for the all-host-network layout (compose.cathedral.yaml).
set -eu
# Idle upstream connections to Hermes (uvicorn: 5 s keep-alive) are dropped by the proxy first, and
# a GET that meets a connection Hermes closed ("EOF") is tried again instead of answered 502
# (measured in a test room: 1-2 in 1,500 asset requests under an HTTP/2 burst; Caddy retries GETs only).
HERMES_TRANSPORT="transport http {
				keepalive 3s
			}
			lb_retries 2"
LISTEN_PORT="${PROXY_LISTEN_PORT:-8443}"
LISTEN_HOST="${PROXY_LISTEN_HOST:-}"
HEALTH_PORT="${PROXY_HEALTH_PORT:-8081}"
GATE="${GATE_UPSTREAM:-gate:9000}"
GATEWAY="${GATEWAY_UPSTREAM:-bot:9120}"     # Hermes Webapp (web chat)
API="${API_UPSTREAM:-bot:8642}"             # Hermes api_server (/v1/*)
DESKTOP="${DESKTOP_UPSTREAM:-bot:6080}"
# Verified same-origin browser Origins are rewritten to this value, and the
# agent's requests carry its host as Host: the bot sets webapp.public_url to it.
# Same variable and default on both sides.
UI_ORIGIN="${CONTROL_UI_ORIGIN:-https://bot.invalid}"
if ! printf '%s' "$UI_ORIGIN" | grep -Eqx 'https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?'; then
  echo "[proxy] CONTROL_UI_ORIGIN must be an origin like https://bot.invalid; refusing to start" >&2; exit 2
fi
UI_HOST="${UI_ORIGIN#*://}"
BIND="${BIND_ADDRESS:-127.0.0.1}"
case "$BIND" in 127.0.0.1|localhost|::1|"[::1]") LOOPBACK=1 ;; *) LOOPBACK=0 ;; esac
if [ -z "${ACCESS_PASSWORD:-}" ]; then
  echo "[proxy] ACCESS_PASSWORD is required; refusing to start" >&2; exit 2
fi
if [ "$LOOPBACK" = 0 ] && [ "${#ACCESS_PASSWORD}" -lt 12 ]; then
  echo "[proxy] BIND_ADDRESS=$BIND is not loopback: ACCESS_PASSWORD must be at least 12 characters" >&2; exit 2
fi
if [ "$LOOPBACK" = 0 ] && [ -z "${PUBLIC_HOSTNAME:-}" ] && [ "${ALLOW_PUBLIC_HTTP:-}" != "yes" ]; then
  echo "[proxy] refusing plain HTTP on a non-loopback address; set PUBLIC_HOSTNAME (or ALLOW_PUBLIC_HTTP=yes)" >&2; exit 2
fi

# ---- the agent's sign-in token ----------------------------------------------------
# One random value per data directory, made by the volume-init service (compose.yaml):
# <data>/proxy/hermes.token, owned by this user, mode 0400. The bot gets a copy of
# its own outside its home. The proxy adds it to every request it passes to the
# agent, after the gate has let the request through, so the owner signs in once
# (at the gate) and never sees Hermes's own sign-in page. The value is written
# only into the Caddyfile under /tmp (a tmpfs, this user only): never logged,
# never in the environment.
TOKEN_FILE="${HERMES_TOKEN_FILE:-/data/hermes.token}"
if [ ! -r "$TOKEN_FILE" ]; then
  echo "[proxy] the agent's sign-in token ($TOKEN_FILE) is missing or unreadable (volume-init makes it); refusing to start" >&2; exit 2
fi
TOKEN=$(cat "$TOKEN_FILE")
if [ "${#TOKEN}" -ne 43 ] || ! printf '%s' "$TOKEN" | grep -Eqx '[A-Za-z0-9_-]{43}'; then
  echo "[proxy] the agent's sign-in token ($TOKEN_FILE) is not 43 URL-safe characters; refusing to start" >&2; exit 2
fi
# How the token reaches the Webapp. "bearer" (default): Authorization: Bearer.
# "session-token": the X-Hermes-Session-Token header (Hermes reads it only on a
# request with no Hermes cookie, which is why every Cookie header is removed below).
# Only for a test of the fallback; not an .env setting.
case "${HERMES_AUTH_STYLE:-bearer}" in
  bearer) WEBAPP_AUTH="header_up Authorization \"Bearer ${TOKEN}\"
			header_up -X-Hermes-Session-Token" ;;
  session-token) WEBAPP_AUTH="header_up -Authorization
			header_up X-Hermes-Session-Token \"${TOKEN}\"" ;;
  *) echo "[proxy] HERMES_AUTH_STYLE must be 'bearer' or 'session-token'; refusing to start" >&2; exit 2 ;;
esac
# Header rules for every request passed to the agent (Webapp and api_server): the
# client's own credentials and cookies never reach it (the gate's cookie has done
# its job by then), nor do Hermes's cookies reach the browser, and identity and
# path-prefix headers come only from here.
AGENT_HEADERS="header_up -Cookie
			header_up -X-Forwarded-User
			header_up -X-Forwarded-Prefix
			header_down -Set-Cookie"

# ---- the agent API (/v1/*) ---------------------------------------------------------
# ENABLE_OPENAI_API (as in the bot: anything but "false" is on): the
# OpenAI-compatible API of Hermes's api_server, behind the gate like everything
# else, with the same token as its API key. api_server refuses any browser Origin
# not on its own list, so the Origin (already checked below) is removed.
if [ "${ENABLE_OPENAI_API:-true}" = "false" ]; then
  V1_ROUTE="handle /v1/* {
			respond 404
		}"
else
  V1_ROUTE="handle /v1/* {
			reverse_proxy ${API} {
				header_up Authorization \"Bearer ${TOKEN}\"
				header_up -X-Hermes-Session-Token
				header_up -Origin
				${AGENT_HEADERS}
				${HERMES_TRANSPORT}
			}
		}"
fi

if [ -n "${PUBLIC_HOSTNAME:-}" ]; then
  SITE="https://${PUBLIC_HOSTNAME}"
  TLS="tls ${ACME_EMAIL:-} {
		issuer acme {
			disable_http_challenge
		}
	}"
  HSTS='Strict-Transport-Security "max-age=31536000"'
  HTTPS_PORT="$LISTEN_PORT"
  HTTP_PORT=8448                     # unused (no port-80 challenge, no redirects)
else
  SITE="http://:${LISTEN_PORT}"
  TLS=""
  HSTS=""
  HTTP_PORT="$LISTEN_PORT"
  HTTPS_PORT=8449                    # unused; Caddy refuses http:// on its https_port
fi
DEFAULT_BIND=""
[ -n "$LISTEN_HOST" ] && DEFAULT_BIND="default_bind ${LISTEN_HOST}"

# ---- framing -------------------------------------------------------------------
# GATE_SSO=on: the bot is shown in a frame on the page that signs the user in
# (GATE_PARENT_ORIGIN; by default the origin of GATE_LOGIN_URL). Every reply
# then says "only this host and that one origin may frame me": the agent's own
# pages forbid all framing (X-Frame-Options: DENY and frame-ancestors 'none'),
# so that header is removed and that directive rewritten, and a policy of our
# own is added for replies that carry none (the desktop pages).
# GATE_SSO off: nothing is added or changed here.
FRAMING=""
case "$(printf '%s' "${GATE_SSO:-}" | tr 'A-Z' 'a-z')" in
  on)
    PARENT="${GATE_PARENT_ORIGIN:-}"
    [ -n "$PARENT" ] || PARENT=$(printf '%s' "${GATE_LOGIN_URL:-}" | sed -n -E 's|^([Hh][Tt][Tt][Pp][Ss]://[^/?#]+).*$|\1|p')
    PARENT=$(printf '%s' "$PARENT" | tr 'A-Z' 'a-z' | sed -E 's|:443$||')
    # Exactly one https origin: it is written into the Caddyfile below.
    if ! printf '%s' "$PARENT" | grep -Eqx 'https://[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?'; then
      echo "[proxy] GATE_SSO=on: GATE_PARENT_ORIGIN (or GATE_LOGIN_URL) must give an origin like https://example.com" >&2; exit 2
    fi
    FRAMING="-X-Frame-Options
		+Content-Security-Policy \"frame-ancestors 'self' ${PARENT}\"
		Content-Security-Policy \"frame-ancestors[^;]*\" \"frame-ancestors 'self' ${PARENT}\""
    ;;
  ""|off) ;;
  *) echo "[proxy] GATE_SSO must be 'on' or 'off'; refusing to start" >&2; exit 2 ;;
esac

umask 077   # the Caddyfile holds the token
cat > /tmp/Caddyfile <<CADDY
{
	admin off
	persist_config off
	http_port ${HTTP_PORT}
	https_port ${HTTPS_PORT}
	${DEFAULT_BIND}
	auto_https disable_redirects
	servers {
		# The optional tunnel (compose profile "tunnel") is the only proxy in
		# front of us; client IP comes from Cloudflare's header via it.
		trusted_proxies static ${TUNNEL_IP:-10.213.58.10}/32
		client_ip_headers Cf-Connecting-Ip X-Forwarded-For
	}
}

# Local-only health endpoint for the container healthcheck (both modes).
http://127.0.0.1:${HEALTH_PORT} {
	bind 127.0.0.1
	respond /_proxy/health "ok" 200
}

${SITE} {
	${TLS}
	header {
		-Server
		X-Content-Type-Options nosniff
		Referrer-Policy no-referrer
		${HSTS}
		${FRAMING}
	}
	log {
		output stdout
		format console
	}

	handle /_proxy/health {
		respond "ok" 200
	}
	handle /_gate/* {
		reverse_proxy ${GATE} {
			header_up X-Gate-Client-IP {client_ip}
		}
	}

	route {
		# Identity comes only from the gate, never from the client.
		request_header -X-Forwarded-User
		request_header -X-Gate-User
		forward_auth ${GATE} {
			uri /_gate/check
			header_up X-Gate-Client-IP {client_ip}
			copy_headers X-Gate-User>X-Forwarded-User
		}
		# Origin guard, done HERE: a browser's Origin must equal the address it is
		# talking to (local, PUBLIC_HOSTNAME, a tunnel's name, or the hosted
		# bot's public name), else 403. A same-origin Origin is then normalised
		# to CONTROL_UI_ORIGIN, which the agent accepts whatever public name we
		# are reached by. Requests without an Origin (non-browser clients, plain
		# page loads) pass.
		@crossOrigin {
			header Origin *
			not expression \`{http.request.header.Origin} == "https://" + {http.request.hostport} || {http.request.header.Origin} == "http://" + {http.request.hostport}\`
		}
		respond @crossOrigin "cross-origin request refused" 403
		# The agent's API paths answer only the bot's own pages (or a typed
		# address). The gate already refuses another site's non-navigation
		# requests, but lets its pages NAVIGATE here (that is how the frame is
		# opened), and a navigation carries no Origin. The token added below
		# would then act for the owner, so a navigation from another site,
		# same-site ones included (other bots share the domain), to /api or
		# /v1 is refused. The site's own navigations go to /_gate/sso, then
		# to / or /desktop/, never here.
		@foreignApi {
			path /api /api/* /v1 /v1/*
			header_regexp Sec-Fetch-Site "^(cross-site|same-site)\$"
		}
		respond @foreignApi "cross-site request refused" 403
		# The Webapp's buttons that install, update or fetch outside code (skill
		# hub, plugin and connector catalogs, Hermes's own updater, local model
		# runtimes and downloads, tool and memory-provider installers), and its
		# messaging setup pages, which write credentials into ~/.hermes/.env (moved
		# aside at the next start anyway). Refused for every method: the bot runs
		# only the code in its image. Paths as in Hermes v1.0.4
		# (hermes_cli/web_routers/); check them again on every Hermes bump.
		@agentInstall path_regexp ^/api/(skills/hub/(install|uninstall|update|updates|search|preview|scan)|dashboard/agent-plugins/(install|update-all|activate|.+/update)|dashboard/plugins/auto-update|desktop-plugins/(adopt|reconcile)|mcp/catalog/install|messaging/catalog/[^/]+/install|messaging/(telegram|whatsapp)/onboarding(/.*)?|local-models/(runtime/install|download|download/.*|download-browsed|quickstart)|hermes/update(/.*)?|memory/providers/[^/]+/setup|tools/toolsets/[^/]+/post-setup)/?\$
		respond @agentInstall "not available in Fugal Bot" 403
		# Saving or testing a messaging platform's settings writes its credentials
		# into ~/.hermes/.env, and the messaging relay links accounts through Nous
		# (Telegram comes from the controller); switching a tool set on starts its
		# installer if one is missing; local models (sideloading multi-GB files,
		# starting a model server) have no place in a no-GPU room; the
		# Connections view (other gateways, remote access) is hidden and its
		# writes reach outside the room. Reading them stays open.
		@agentSetupWrite {
			method PUT POST PATCH DELETE
			path_regexp ^/api/(messaging/(platforms|relay)(/.*)?|tools/toolsets/[^/]+|local-models(/.*)?|gateway-connections(/.*)?|webapp-access(/.*)?)/?\$
		}
		respond @agentSetupWrite "not available in Fugal Bot" 403
		# Settings that save into ~/.hermes/.env or auth.json: API keys, a tool
		# set's keys, a memory provider's keys, custom model endpoints (their key
		# goes to .env), provider sign-ins, the credential pool. The bot's keys
		# come only from the controller, and the next start moves both files
		# aside, so a key saved here would vanish after a restart. Also MCP
		# servers (adding, editing, testing, signing in, removing): an MCP
		# server's command can fetch and run outside code; a reviewed list comes
		# later, by config. And the raw config editor (it can write anything,
		# MCP servers included; the Managed Scope drops those on save anyway).
		# Also the model picker (it saves keys to .env and switches the provider
		# away from the controller's model; the model is chosen on the site) and
		# the shared-metrics consent (it would turn on uploads to Nous).
		# Reading stays open: the pages render.
		@agentSettingsWrite {
			method PUT POST PATCH DELETE
			path_regexp ^/api/(env|config/raw|tools/toolsets/[^/]+/env|memory/providers/[^/]+/config|providers/custom-endpoints(/[^/]+)?|providers/oauth(/.*)?|credentials/pool(/.*)?|mcp(/.*)?|model/set|shared-metrics/consent)/?\$
		}
		respond @agentSettingsWrite "not available in Fugal Bot" 403
		# Every method: Nous cloud machines and agents; messaging DM pairing (off
		# by the Managed Scope anyway); importing a backup, a transfer archive or
		# a profile (they would replace the bot's config, memory and keys outside
		# the controller's restore); Hermes's own gateway restart, start, stop,
		# drain and backend move (they start a detached gateway outside
		# supervisord, without start-hermes.sh); and the
		# debug report upload, which sends logs (chat content included) to Nous.
		# The Webapp reads pairing silently, calls none of the others on its own.
		@agentElsewhere path_regexp ^/api/((cloud|pairing|gateway/migrate)(/.*)?|(ops/import|ops/import-upload|ops/transfer/chunk|ops/transfer/restore|ops/debug-share|profiles/import|gateway/(restart|start|stop|drain))/?)\$
		respond @agentElsewhere "not available in Fugal Bot" 403
		@sameOrigin expression \`{http.request.header.Origin} == "https://" + {http.request.hostport} || {http.request.header.Origin} == "http://" + {http.request.hostport}\`
		request_header @sameOrigin Origin "${UI_ORIGIN}"
		# The bot's desktop (noVNC + websocket), watch and take over.
		redir /desktop /desktop/ 308
		handle_path /desktop/* {
			reverse_proxy ${DESKTOP}
		}
		# The agent API (api_server), or 404 when it is switched off.
		${V1_ROUTE}
		# The Webapp's chat socket. Behind Hermes's sign-in gate (on, because
		# webapp.public_url is not a loopback address) a socket ticket minted
		# with the session token opens nothing (H:hermes_cli/web_session_sockets.py,
		# ticket_refusal), but ?token= is verified like the bearer. So the
		# browser's ticket subprotocol is dropped, the token is added to the
		# query, and the subprotocol the browser asked for is named in the 101
		# answer (Hermes names none on that path, and a browser that offered one
		# refuses an answer without it). Neither log shows the token: Caddy logs
		# the request as the client sent it, and Hermes's listener logs at
		# warning level.
		# Only real upgrades; the client's own credentials in the query are
		# removed first (a refused ticket would end the upgrade before the
		# token is read).
		@agentSocket {
			path /api/ws
			header_regexp Upgrade "(?i)^websocket\$"
		}
		route @agentSocket {
			@offersGatewayProtocol header Sec-WebSocket-Protocol *hermes-gateway-v1*
			header @offersGatewayProtocol Sec-WebSocket-Protocol "hermes-gateway-v1"
			request_header -Sec-WebSocket-Protocol
			uri query {
				-ticket
				-internal
				-token
			}
			rewrite * {path}?{query}&token=${TOKEN}
			reverse_proxy ${GATEWAY} {
				header_up Host "${UI_HOST}"
				header_up -Authorization
				header_up -X-Hermes-Session-Token
				${AGENT_HEADERS}
				${HERMES_TRANSPORT}
			}
		}
		# Everything else: the agent's Webapp (web chat), websockets included.
		reverse_proxy ${GATEWAY} {
			header_up Host "${UI_HOST}"
			${WEBAPP_AUTH}
			${AGENT_HEADERS}
			${HERMES_TRANSPORT}
		}
	}
}
CADDY
caddy fmt --overwrite /tmp/Caddyfile >/dev/null 2>&1 || true
exec caddy run --config /tmp/Caddyfile --adapter caddyfile
