# Lane L2 notes (proxy, volume-init, sign-in token, compose)

For the other lanes and the merge. Not a doc for the repo: delete at merge.

## What L2 changed

- `compose.yaml`: `volume-init` makes the token (below); `bot` gets `WEBAPP_BIND` / `API_BIND` =
  `${FRONT_NET}.11` and a read-only mount of `botdata` subpath `hermes-auth` at `/run/hermes-auth`;
  `proxy` gets `GATEWAY_UPSTREAM` = `${FRONT_NET}.11:9120`, new `API_UPSTREAM` = `${FRONT_NET}.11:8642`,
  `ENABLE_OPENAI_API`. No new `${VAR}`, no `.env` key.
- `compose.cathedral.yaml`: `WEBAPP_BIND` / `API_BIND` = `127.0.0.1`; `GATEWAY_BIND` and
  `PROXY_FROM_LOOPBACK` dropped; `${DATA_DIR}/hermes-auth:/run/hermes-auth:ro`; proxy upstreams
  `127.0.0.1:9120` / `127.0.0.1:8642`; port list and security note updated.
- `compose.hosted.yaml`: comments only (OpenClaw → Hermes; token not in backups).
- `proxy/entrypoint.sh`: token read and checked, Origin guard (403), Host, Bearer, cookie and header
  rules, `/v1/*` → api_server (404 when `ENABLE_OPENAI_API=false`), `/api/ws` token rewrite, OpenClaw
  avatar rule removed. Proxy Dockerfiles unchanged.

## The token (DESIGN §2, §5.2)

`volume-init`, every start, as root with CHOWN/DAC_OVERRIDE/FOWNER, idempotent:
- `<data>/hermes-auth/` 1000:1000 0700 (new), beside `home/`, `proxy/`, `modelproxy/` as before.
- `<data>/proxy/hermes.token`: kept if it holds exactly 43 URL-safe characters; else a new one
  (`head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n'`, checked, then `mv`). 1001:1001 0400.
- `<data>/hermes-auth/hermes.token`: copied from it every start (temp file + `mv`). 1000:1000 0400.
- Logs only "made a new sign-in token", never the value. Tested locally (outside Docker, `chown`
  stubbed): first run makes it, second keeps it, a malformed one is replaced, both copies equal.

## For L1 (image, entrypoint, renderer, healthcheck)

1. Env names: `WEBAPP_BIND`, `API_BIND` (as DESIGN §3). Token file in the bot:
   `/run/hermes-auth/hermes.token` (read-only, 0400, uid 1000, 43 chars, no newline).
   Hermes accepts `HERMES_DASHBOARD_SESSION_TOKEN=file:/run/hermes-auth/hermes.token`
   (`H:hermes_cli/web_server_session_token.py:16-38`), so that variable need not carry the value.
2. **Health/running checks:** the Webapp also binds `127.0.0.1:9120` when `webapp.host` is a specific
   address (`H:gateway/webapp_listener.py:231`, "loopback companion"), so `127.0.0.1:9120` answers in
   both layouts. **api_server does not** (`H:gateway/platforms/api_server.py:182`): use
   `${API_BIND:-127.0.0.1}:8642` (agrees with L4 item 1). The backup/restore one-shots only run in the
   hosted (Cathedral) layout, where it is 127.0.0.1.
3. Renderer: `webapp.public_url` = `CONTROL_UI_ORIGIN` (the proxy sends its host as `Host`),
   `dashboard.trusted_proxies` = `[PROXY_IP]`. The proxy strips `X-Forwarded-Prefix`.
4. Hermes keeps its **own** browser credential in `$HERMES_HOME/webapp/session-token` (0600; made on
   every Webapp mount, `H:gateway/run_api.py:91-96`, `H:gateway/webapp_listener.py:349-374`). It is not
   our token (ours is `provisioned_session_token`, `H:gateway/run_api.py:125-127`), and behind the gate
   it should open nothing, but it is a credential-shaped file in `/home/node`. **L3:** exclude
   `./.hermes/webapp/session-token` from backups (Hermes recreates it). **L4:** "token in no file under
   `DATA_DIR/home`" must grep for our value, not for any file named `session-token`.

## For L4 (tests)

All six L2 items in LANE-L4-NOTES.md are met as written. Extra behaviour to test:
- `Origin: https://evil.example` → 403 on every route behind the gate, `/desktop/` and `/v1/*` too
  (the guard sits after `forward_auth`, so with no gate cookie the gate answers first, as today).
- `/v1/*`: the browser's Origin (after the same-origin check) is removed, because api_server answers
  403 to any Origin not on its own CORS list (`H:gateway/platforms/api_server.py:614-626`).
- No `Set-Cookie` from Hermes reaches the browser on agent routes (`header_down -Set-Cookie`).
- `/api/ws`: the 101 names `hermes-gateway-v1` only when the browser offered it.

## Spike-dependent choices (DESIGN §9)

No spike result was on the board when this lane finished (last Log: 12). Read against the spike's
working proxy (`hermes-spike/spike/proxy/entrypoint.sh`, in progress) and the Hermes source:

1. **WebSocket sign-in: a `?token=` rewrite IS needed (DESIGN §5.4 / D5 say not).** Behind Hermes's
   sign-in gate (on here: `webapp.public_url` is not loopback, `H:hermes_cli/web_server.py:384-395`;
   in `compose.yaml` the bind is not loopback either) a socket ticket minted with the session token
   is refused (`H:hermes_cli/web_session_sockets.py:121-137`), and a refused ticket ends the upgrade
   before `?token=` is looked at (`H:hermes_cli/web_server_chat.py:300-302`), while `?token=` is
   verified like the bearer (`:317-346`). So for `/api/ws` the proxy drops the browser's
   `Sec-WebSocket-Protocol`, appends `&token=<token>`, and names `hermes-gateway-v1` in the 101 when
   the browser offered it (Hermes selects none on that path). Same as the spike's proxy. The token
   is in no log: Caddy logs the request as received; Hermes's listener runs uvicorn at `warning`
   (`H:hermes_cli/web_server_lifecycle.py:669`) and audits only the path. [spike: chat round trip]
2. Only `/api/ws` is rewritten. `/api/host-terminal` takes only its own ticket
   (`OWN_TICKET_SOCKETS`) and will not open behind the gate with any proxy trick; the Webapp's
   host-terminal panel is expected to fail (the desktop and the agent's `terminal` tool are
   unaffected). If the spike shows the Webapp needs `/api/events` or the audio sockets, add their
   paths to `@agentSocket`.
3. HTTP sign-in: `Authorization: Bearer` (default). Fallback ready: proxy env
   `HERMES_AUTH_STYLE=session-token` sends `X-Hermes-Session-Token` instead (Hermes reads it only with
   no cookie, `H:hermes_cli/dashboard_auth/middleware.py:356-363`; cookies are always stripped).
   Not an `.env` key: set it in the proxy's `environment:` only to test. The auth-plugin fallback is
   not prepared: it would need L1's plugin and would trust `X-Forwarded-User` from `PROXY_IP`, which
   on Cathedral is 127.0.0.1 (any local process): weaker than the token.
4. Caddy syntax not validated: no `caddy` binary here (none installed, none pulled). The new forms
   (`header Origin *`, `rewrite * {path}?{query}&token=…`, a response `header` before
   `request_header -Sec-WebSocket-Protocol`) are the spike proxy's. Rendered with a stub `caddy`
   and read by eye; `sh -n` clean; the four compose files parse (with `!override`/`!reset`).
5. If the Webapp builds absolute URLs from `webapp.public_url` (`https://bot.invalid`), the browser
   would call that name. Not seen in the source read; the spike's browser test settles it.

## Where L2 differs from DESIGN.md (for Gemini)

1. §5.4 / D5: the `/api/ws` `?token=` rewrite (item 1 above).
2. §5.4.5: `/v1/*` also drops `Origin` (api_server's own CORS check would 403 the browser).
3. §5.4.4: also `header_up -X-Forwarded-Prefix` (Hermes honours it, `H:hermes_cli/dashboard_auth/prefix.py:80`)
   and `header_down -Set-Cookie` on agent routes.
4. §5.4.3: the Origin guard also covers `/desktop/` (it sits before the desktop route). Stricter than
   today; noVNC in the bot's own page sends the bot's own origin.
5. §5.2: a malformed stored token is replaced, not only a missing/empty one (the proxy would refuse
   to start on it anyway). Both volume-init images are Alpine/busybox (§5.2 calls the Cathedral one
   Debian; it is `python:3.13-alpine`); the command uses only `head`, `base64`, `tr`, `grep`, `cp`, `mv`.
6. §5.1: `compose.datadir.yaml` needs no change (same layout under `DATA_DIR`).
