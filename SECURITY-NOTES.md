# Security notes (stage 0)

Stage 0 is a test version that runs on an ordinary host. **Whoever controls
the host can read everything** described below. The sealed stage (a TDX or
SEV-SNP confidential VM) is meant to change that; this package is shaped for
it, but provides none of that protection yet.

The agent is Hermes Agent v1.0.4 (`UPSTREAM.md`). Earlier releases ran
OpenClaw; where this file describes a change from that, the earlier
behaviour is addressed in this release.

**Test status for this release:** the tests this file mentions ran in
Cathedral rooms on 2026-12-21 and passed (`docs/CATHEDRAL.md`). One check is
open: a message sent from the framed web chat after a reload with stale cookies
never reached the agent, in one of two hosted runs.

## 1. Two layers: what Hermes is told, and what holds if it misbehaves

- **Layer A: Hermes does nothing unasked.** No installs, no self-update, no
  calls home. Its only unprompted outbound traffic is the model endpoint
  (and Telegram when it is set). This is configuration. The test suite checks
  it with a capture of the bot's own sockets while it is idle
  (`scripts/idle-egress.py`; passed in a Cathedral room, with the browser
  closed and open). Before the capture the browser is put back on a blank
  page and the check waits for its connections to the site the test opened
  to close; only those exact sockets, if still open, are excused, and any new
  connection fails. The desktop browser
  (Chrome for Testing) gets a root-owned managed policy
  (`bot/chromium-policy.json`: DNS over HTTPS off, DuckDuckGo as default
  search) and `NetworkTimeServiceQuerying` among its disabled features: the
  final Cathedral run measured that the `DnsOverHttps` feature switch alone
  left DoH connections to Google and Cloudflare open, and that Google as
  default search kept www.google.com open even on a blank page.
- **Layer B: the container is the boundary.** The agent has a full shell and
  open internet for its browser, so it can always run programs of its own.
  Hermes settings and command deny rules are speed bumps against a model
  that misbehaves, not the boundary. What holds is the same as before: a
  root-owned install (`/opt/hermes`, `/etc/hermes`, `/opt/fugal-bot`), no
  Linux capabilities, no root, gVisor in rooms, and no secret worth stealing
  inside (the model key lives only in the model proxy, which also holds the
  allowance cap).

### What is locked, and how

The locks live in Hermes's **Managed Scope**, `/etc/hermes/config.yaml`,
owned by root with mode 0644 in the image. Hermes merges it over the user's
own config leaf by leaf, so a managed value always wins and the agent (uid
1000) cannot edit the file. Hermes enforces this only through file
permissions, and a process the agent starts itself could point Hermes at
another managed folder: that is why it counts as layer A, not B.
<!-- H:hermes_cli/managed_scope.py:1-7 (filesystem permissions only), :54-69 (HERMES_MANAGED_DIR), :183-200 (deep merge per leaf) -->

| What | Setting | Why |
|---|---|---|
| First-open setup wizard, profile interview | `onboarding: {run: false, profile_build: "off"}` | The wizard asks for API keys and writes them to disk; the bot's model is set by us |
| Nous free-tier guest account | `nous: {guest: false, keepalive_interval_seconds: 0}` | No account is set up, no keepalive calls |
| Update checks, auto-update, pre-update snapshots | `updates: {check: false, pre_update_backup: "off"}` | The image is pinned; updates come as a new image |
| Plugin update checks and auto-apply | `plugins: {auto_update_check_hours: 0, auto_apply: false}` | No plugin code arrives after the build |
| Packages installed on first use | `security.allow_lazy_installs: false` | Hermes would otherwise install optional packages from PyPI when a feature first needs them |
| Secret redaction in output | `security.redact_secrets: true` | Keys that show up in tool output are masked |
| Language servers installed on demand | `lsp: {enabled: false, install_strategy: "off"}` | Would install npm, pip or Go packages on first code edit |
| Web search and page reading through third parties | `web: {search_backend: "ddgs", extract_backend: "native", keyless_fallback: false, keyless_rescue: false}` | Search goes to DuckDuckGo directly (one party, queries only); pages are fetched by the bot itself. No hosted scraping service sees the user's queries or URLs |
| Remote connectors | `tools.connectors.enabled: false` | Connector accounts go through Nous's tool gateway |
| Model catalogs fetched from the internet | `model_catalog.enabled: false`, `models_dev.url` pointed at an unreachable local address | The bot has one model, set by us |
| Shared metrics, health export | `telemetry.shared_metrics: {enabled: false, send: false}`, `monitoring.gateway_health_export.enabled: false`. Hermes's shared-metrics readers read the user file raw, past the Managed Scope, so the renderer writes the same values (with the offer settled) there at every start; the proxy refuses writes to the Webapp's consent route | No telemetry |
| Importing logins of other tools | `auth.adopt_external_logins: false` | No credentials from elsewhere on the machine |
| Password-manager logins | `vault: {onepassword: {enabled: false}, bitwarden: {enabled: false}}` | None are used |
| Hermes's own screen server | `bot_desktop.auto_start: false` | The bot already has its desktop (Xvfb + noVNC) |
| Webapp sign-in | `dashboard.session_token_auth.enabled: true`; OAuth and basic auth empty | Only the deployment token opens the Webapp; see "The sign-in token" |
| Self-learning (on; see below) | `skills`, `curator`, `memory`, `auxiliary.background_review` | First-party learning on, third-party skills off |
| Agents scheduling more agents from a schedule | `cron.allow_agent_scheduling: false` | Stops a scheduled run from creating more schedules unattended |
| Commands that would widen the agent's powers | `approvals.deny` globs: skill and plugin installs, `hermes update`, `hermes setup`, `hermes config set`, Managed Scope overrides, pip or uv into Hermes's environment, `hermes debug share` (uploads logs to Nous), `hermes mcp` | Blocked in every approval mode, also with approvals off; a speed bump (layer A) |
| The Webapp's install, update and setup buttons | The proxy answers 403 on the Webapp routes that install or update code (skill hub, plugin and connector catalogs, Hermes's updater, local model runtimes and downloads, tool and memory-provider installers) and on its messaging setup pages, which write credentials into `~/.hermes/.env`. Writes only (reading stays open): messaging platform saves and tests, the messaging relay, local models (sideload, model server, activate, eject, delete), the hidden Connections view (gateway connections, web access) | No setting of ours refuses all of them inside Hermes; the bot runs only the code in its image, and its credentials come from the controller (layer A) |
| The Webapp's settings that save keys | The proxy answers 403 on writes (PUT, POST, PATCH, DELETE) to the settings that save into `~/.hermes/.env` or `auth.json`: API keys, a tool set's keys, a memory provider's settings, custom model endpoints, provider sign-ins and sign-outs, the credential pool; also the model picker (`/api/model/set`: it saves keys and moves the provider off the controller's model) and the shared-metrics consent. Reading them stays open, so the pages render | Both files are moved aside at the next start (below), so a key saved there would vanish after a restart; the bot's keys come only from the controller (layer A) |
| No MCP servers | `mcp_servers: []` in the Managed Scope: the list replaces the user's map, so Hermes loads no server from any config file, and its own saves drop the key. The renderer also removes `mcp_servers` from the bot's config at every start. The proxy answers 403 on every write to the Webapp's MCP routes and its raw config editor | An MCP server's command can fetch and run outside code (`npx`, `uvx`). A reviewed list of connectors, added by config, is the planned replacement (`NEXT.md`) |
| Cloud machines, DM pairing, imports, gateway restarts, debug uploads | 403 for every method on the Webapp's Nous cloud routes, its DM pairing routes, its backup, transfer and profile imports, Hermes's own gateway restart, start, stop, drain and backend move, and its debug report upload | The bot uses no Nous cloud; DM pairing is off; an import would replace config, memory and keys outside the controller's restore; Hermes's own restart starts a gateway outside supervisord, without `start-hermes.sh`; the debug upload sends logs, chat content included, to Nous (layer A) |
| Two sidebar entries | One style rule built into the image hides "Hermes Market" and "Connections" in the Webapp's sidebar | Cosmetic: their actions are refused anyway, so the entries would only show errors. The 403s above are what enforce |
| Toolsets that cannot work here | `agent.disabled_toolsets: [computer_use, tts, image_gen, video_gen, kanban, connections]` | Fewer tools offered, fewer prompt tokens on every call |
<!-- H:approval/floors.py:1-8, :30-37 (deny globs run before mode off / yolo) -->
<!-- H:hermes_cli/config_defaults.py:1733 (allow_lazy_installs), :2353 (lsp install_strategy), :2629 (nous.guest), :2261 (profile_build), :1697 (adopt_external_logins), :2456 (bot_desktop.auto_start) -->

`hermes config set` is blocked because it writes secrets into
`~/.hermes/.env`. The renderer never writes a secret. Before every start of
the agent it moves `~/.hermes/.env` (or `.op.env`) with any setting in it,
and an `auth.json` holding a credential, to `~/.fugal-quarantine/` (mode
0700, outside anything Hermes reads), with a warning in the log; the bot
still starts. Hermes would otherwise load that file over the bot's own
environment. The quarantine folder is never backed up.

**Not removed:** nothing in `/opt/hermes` is deleted. The image still holds
Hermes's skill-hub and plugin commands, its bundled plugins, and the
developer tools upstream ships: Node and npm, git, gcc and the Docker client.
With a full shell and internet the agent could fetch such tools anyway
(layer B). No Docker socket is mounted, so the Docker client can reach
nothing.
<!-- H:Dockerfile:80-82 (gcc, git, docker-cli), :219-224 (node, npm) -->

### Self-learning (on)

Hermes improves itself from use: it keeps memory files
(`~/.hermes/memories/`) and can write skills, and after some turns it reviews
the conversation in the background to decide what to save. This is on.

- Skills the agent writes go to `~/.hermes/skills/`. Our own Bittensor skill
  is in `/opt/fugal-bot/skills`, root-owned and read-only.
- Every skill the agent writes is security-scanned
  (`skills.guard_agent_created: true`) and recorded in a change ledger with
  before and after copies, capped at 5 MB, so a bad change can be rolled
  back (`skills.ledger: true`). Hermes itself says the scan mostly catches
  risky wording, because the agent could run the same code in its shell;
  it is a speed bump.
  <!-- H:hermes_cli/config_defaults.py:1411-1434 -->
- Skills are never loaded from a project folder or from the hub, and never
  run shell snippets embedded in their text (`project_discovery: false`,
  `inline_shell: false`).
- The curator only marks and archives unused agent-made skills; it makes no
  model call (`curator.consolidate: false`).
  <!-- H:hermes_cli/config_defaults.py:1441-1448 -->
- The background review spends the bot's own allowance. It runs only after
  the user's own turns, never for a schedule or a sub-agent, and each review
  is capped at 40,000 input tokens (`auxiliary.background_review.max_input_tokens`).
  <!-- H:agent/review_signals.py:42-50 (skipped for cron and delegated children), H:hermes_cli/config_defaults.py:781-786 -->
- What the agent saves is text a model wrote from a conversation. A page
  that tries to steer the agent could also try to get itself remembered.
  The owner can read and edit the memory files and skills.

### Schedules cost nothing unless they need the model

The bot's watches and daily reports run as Hermes **no-agent** jobs: a script
in `~/.hermes/scripts/` runs `taoq` on schedule. No model call makes the
report; empty output sends nothing and costs nothing. Where a report goes
(default, set at every gateway start by `bot/report-delivery.py`): with
Telegram connected, to the owner's own Telegram chat, as it is, with no model
call; without Telegram, into the web chat's "Bot Chat", where each report
becomes one short agent turn. Hermes's Inbox does not take script jobs. Only
the weekly research brief is a model job.
<!-- H:cron/scheduler.py _run_no_agent_job; H:cron/scheduler_delivery.py _deliver_to_bot_chat; H:cron/inbox.py script_job_error -->

### Telegram

- The token is read from the environment by Hermes and never written to a
  file by us.
- Only the numeric ids in `TELEGRAM_ALLOWED_USER_IDS` may talk to the bot.
  With an allowlist set, Hermes ignores everyone else and offers no pairing
  code.
  <!-- H:gateway/authz_mixin.py:967-1000: with an allowlist the default for unknown DMs is "ignore"; without one it is "pair" -->

## 2. What the agent can reach

The agent (`hermes gateway run`), its shell, its files and its browser all
run in one container, `bot`, as the unprivileged user `node` (uid 1000).

- **Files**: the container's file system, writable only where uid 1000 may
  write: its home `/home/node` (the persistent volume: workspace, Hermes's
  state in `~/.hermes`, the browser profile) and `/tmp`. Hermes's own file
  tools also refuse writes outside those two
  (`HERMES_WRITE_SAFE_ROOT=/home/node:/tmp`). Nothing from the host is
  mounted, except the sign-in token, read-only (see "The sign-in token").
  No Docker socket.
- **Secrets inside the container**: the Telegram token (if set) is in the
  agent's environment, and the sign-in token is readable by uid 1000. The
  agent's shell runs as the same user, so **a model that decides to (or is
  prompt-injected to) read them can**. Neither is written into the bot's
  home by us. The **model API key is not in this container**; see "The
  model key" below.
- **Processes and privileges**: all Linux capabilities dropped,
  `no-new-privileges`, no root, 1024 pids, a memory limit (`BOT_MEM_LIMIT`),
  2 CPUs. Chromium runs with `--no-sandbox` (Hermes adds it by itself inside
  a container; its own sandbox needs user namespaces we do not grant); the
  container is the boundary.
  <!-- H:browser/launcher.py:41, :171 -->
- **Network, outbound**: unrestricted. The browser and shell can reach the
  internet. They can also reach anything the host network can reach,
  including services on the host and the host's LAN. Hermes's page reader
  (`web_extract`) refuses private-network addresses
  (`security.allow_private_urls: false`); the local browser and the shell do
  not.
  <!-- H:hermes_cli/config_defaults.py:1707 ("not local/sidecar Chromium") -->
- **The screen (VNC)**: x11vnc listens on 127.0.0.1:5900 inside the bot
  container only and requires a VNC password (VncAuth), generated at first
  start into `~/.vnc/password.txt` (mode 600, on the volume, never logged).
  The `/desktop/` page receives it in the URL fragment, which browsers do
  not send to servers, so it does not appear in proxy logs. Anyone past the
  access password can view and control the screen, by design. VNC passwords
  are limited to 8 characters and VncAuth is weak; the real protection is
  that the port is loopback-only and the pages sit behind the access
  password.
- **Network, inbound**: none to the bot directly. The Webapp (9120), the
  agent API (8642) and noVNC (6080) listen on one specific address: the
  bot's address on the internal `front` network, or `127.0.0.1` in the
  all-host-network layout. **Never on all interfaces**: bound to `0.0.0.0`,
  Hermes accepts every `Host` and `Origin` and its own origin check does
  nothing. The only published port is the proxy's.
  <!-- H:hermes_cli/web_server_boundary.py:169-172 -->
- **Other containers**: the gate has no network except to the proxy (internal
  network, no egress). The optional tunnel only talks to the proxy and
  Cloudflare. The model proxy talks to the bot (internal network) and to the
  model endpoint.

### The model key

`MODEL_BASE_URL` and `MODEL_API_KEY` are given only to the `modelproxy`
container (stdlib Python, uid 1002, read-only file system, no capabilities).
The bot container is configured with `http://modelproxy:9001/v1` and the
placeholder key `held-by-modelproxy`. The model proxy drops whatever
`Authorization` header it receives and adds the real one.

What this gives:

- The key is not in the agent container's environment, in any process there,
  in its config or its data directory, so the agent's shell cannot read it
  and a prompt injection cannot exfiltrate it. `scripts/smoke.sh` searches
  all of those for the key on every run.
- The model proxy does not hand the key out: it only connects to the one
  endpoint fixed at its start, follows no redirects, forwards only inference
  calls (`chat/completions`, `completions`, `responses`, `embeddings`,
  `models`; nothing like key or account management), and logs one line per
  request with the path, status, token counts and duration: never a body, a
  header or the key.
- Spending is bounded if you set a budget (`BUDGET_*`): the counters and the
  caps live in the model proxy and in `modelproxy/` on the volume, which is
  owned by its own user and not mounted into the agent container.

- With a budget, a call that arrives after a cap is reached is answered by
  the model proxy itself and tells the user why (`docs/MODELPROXY.md`).

What it does not give:

- The agent can still **use** the key through the model proxy: any process in
  the agent container can make inference calls with it, up to the budget.
  Without a budget, a hijacked agent can spend without limit.
- The agent can read the usage counters (`GET /usage`); they hold numbers
  only.
- The host still sees the key (`.env`, the model proxy's environment).
- A key that was used with an earlier version of this package was in the
  agent's environment then. Treat it as exposed and replace it.
- Token counts come from the endpoint's own `usage` field. If an endpoint
  sends none, the model proxy counts a rough estimate (and marks it), so a
  cap in tokens or dollars is then approximate. A cap is checked before a
  call, so the last call overshoots it by its own size.

Who can reach the model proxy, by layout:

- **Default layout**: only the bot. The two share an internal Docker network
  (`modelnet`) that nothing else is attached to; the model proxy publishes no
  port; the public proxy, the gate and the tunnel have no route to it.
- **All-host-network layout (`compose.cathedral.yaml`)**: the model proxy
  listens on `127.0.0.1:9001` in the one shared network namespace, so **every
  process on that host can call it**, not only the agent: the other services,
  and anything else running there. It still is not routed by the public
  proxy, so it is not reachable from the internet. What still separates the
  agent from the key in this layout is the container boundary alone, without
  any network separation: the key is in the environment of a process in
  another container (separate mount and process namespaces, a different user
  id, no capabilities on either side, no Docker socket), and the model
  proxy's protocol has no call that returns it. The agent cannot capture
  traffic either (no `CAP_NET_RAW`), and the key leaves the model proxy only
  inside TLS to the endpoint (with a plain `http://` endpoint it would cross
  the loopback interface unencrypted; the model proxy logs a note at start).
  A kernel or sandbox escape from the agent container would defeat this, as
  it would defeat the default layout.

With a central gateway (the same program with `MODELPROXY_MODE=gateway`, run
by whoever hosts many bots; `docs/MODELPROXY.md`), the bot's model proxy is
given the gateway's address and a per-bot token instead of a provider key:

- Nothing in the bot's compose application is then worth more than that one
  bot: the token can spend that bot's daily allowance on the models on its
  list and nothing else, and the gateway can switch it off or replace it
  without touching the bot. The provider key exists only in the gateway.
- The gateway stores the SHA-256 of each token, not the token. Its admin API
  (the tenant table, the usage report) is on a second listener that must not
  be published; the main listener answers `/admin/*` with 404. Anyone who can
  reach the admin listener can replace the tenant table, so keep it on a
  private network, and set `MODELPROXY_ADMIN_TOKEN` if other containers share
  that network.
- Whoever runs the gateway can read every request and reply that passes
  through it (it ends the bots' TLS and opens its own to the provider), and
  sees which bot sent what and when. The program logs and stores only the
  bot id, path, status, token counts and duration per request.
- A bot's allowance is checked before a call and the cost is known after it:
  a bot can overshoot by the cost of the calls it has in progress (at most
  `MODELPROXY_TENANT_CONCURRENCY`, default 4).


**All-host-network layout (`compose.cathedral.yaml`)**: on hosts without
container NAT, every service shares the host's network namespace and listens
on `127.0.0.1` only, the Webapp and the agent API included. Any process in
that namespace, the agent's own shell included, can then call them; the
agent could already do so with its own token (see below), so this widens
access only if anything else runs on that host. The rate limiter also
trusts the `Cf-Connecting-Ip` header from loopback (the tunnel), so a local
process could spread its attempts over fake addresses; the global limit
still applies.

Access control: every request through the proxy needs a valid session cookie
from the password gate, including the desktop and its WebSocket, and the
OpenAI-compatible API. Failed logins: 5 per client address per 15 minutes, 50
in total per 15 minutes. The proxy refuses (403) any request whose `Origin`
is set and is not the address the browser is talking to, and Hermes checks
`Host` and `Origin` again against the one public origin it is given
(`CONTROL_UI_ORIGIN`).

### The sign-in token

The owner signs in once, at our gate. Hermes's Webapp has its own sign-in,
which must not ask a second time. So the proxy proves the request to Hermes
with a deployment token:

- `volume-init` makes one random token per data directory (32 bytes,
  URL-safe base64, 43 characters). It is written outside the bot's home:
  one copy for the proxy (owned by the proxy's user, mode 0400) and one for
  the bot, mounted read-only into the bot container. It is never in `.env`,
  never in the bot's home, never in a backup. A restored or new data
  directory gets a new token.
- The bot's entrypoint hands it to Hermes as its Webapp session token and
  its API key, in the process environment only. It is never printed.
- The proxy reads it into its own config in memory-backed `/tmp`, never
  logs it, and adds it to every request it forwards to the Webapp and the
  agent API. It first removes any credentials the browser sent for Hermes
  (authorization headers and cookies), so the browser can neither replace
  the token nor needs to know it. Hermes's Webapp then opens with no second
  sign-in.
- The Webapp's chat socket: behind Hermes's sign-in, a socket ticket the
  page asks for does not open the socket, so the proxy adds the token to the
  socket's address on its way to Hermes (after removing any credential the
  browser put there). The browser never sees it, and neither log records it:
  Caddy logs the request as the browser sent it, and Hermes's listener logs
  only warnings. The Webapp's host-terminal panel does not open behind this
  sign-in; the desktop and the agent's own shell are unaffected.
  <!-- H:hermes_cli/web_session_sockets.py:121-137, H:hermes_cli/web_server_chat.py:300-346, H:hermes_cli/web_server_lifecycle.py:669 -->
- The agent API (`/v1/*`) is routed only when `ENABLE_OPENAI_API` is not
  `false`; otherwise the proxy answers 404. Its `/health` answers without
  the token, so the health check needs no secret.
  <!-- H:gateway/platforms/api_server.py:2211-2213 -->

**The agent can sign in to itself.** The agent (uid 1000) can read the
bot's copy of the token (`/run/hermes-auth/hermes.token`; Hermes's process
environment holds it too, and runs as the same user), and it can reach its
own Webapp and agent API: the Webapp also listens on `127.0.0.1:9120` in
both layouts, and the agent API listens on the bot's own address. So the
agent, or a model that is prompt-injected, can call its own web chat and
API, with every power the owner has there, without the gate. This is
accepted: it is the owner's own agent, and it gains nothing it could not
already do with its shell. The boundary is the container (layer B), not
the token. **So the proxy's refusals (section 1) shape the owner's web UI;
they do not hold against the agent**, which can call the same Webapp routes
directly with its token. The token opens only this bot, and from outside only through
the gate. Hermes also keeps its own browser credential in
`~/.hermes/webapp/session-token` (made again at every start); it is not our
token, the proxy never sends it, and backups leave it out.

### Hosted mode: sign-in by one-time token (`GATE_SSO=on`)

For a bot that a site runs for its owner and shows in a frame on its own page
(`compose.hosted.yaml`). The self-hosted bot does not use it, and with
`GATE_SSO` off the gate and the proxy behave as described above.

**What changes**

- There is no password login. `POST /_gate/login` answers 403 and the form is
  not served. `ACCESS_PASSWORD` (the gate demands 32 or more characters) is
  never typed: it is the secret from which the token key is derived, and the
  site's controller holds a copy.
- The site mints a token `v1.<bot_id>.<exp>.<jti>.<mac>` (HMAC-SHA256 under
  SHA-256 of `fugal-bot-gate-sso-v1\0` + `ACCESS_PASSWORD`) and the site's
  page posts it as a form into the frame, to `POST /_gate/sso`. The gate
  checks the format, the mac (constant time), that the id is `GATE_BOT_ID`,
  that it expires within the next 120 seconds (the minting side uses 60), and
  that it was not used before. A token is good for this one bot only.
- The post is accepted only when its `Origin` header is `GATE_PARENT_ORIGIN`,
  or absent. Browsers always name the origin of a cross-origin form post, so
  a request without the header comes from a program, not from a browser
  somebody is being tricked in; such a client needs a valid token like anyone
  else. `Origin: null` is refused, because any site can produce it. This
  check is not what protects the bot (the token is): it stops another site
  from signing a visitor's browser in to a bot that is not theirs.
- The session cookie is `__Host-pb_session`: `Secure`, `HttpOnly`, `Path=/`,
  no `Domain`, `SameSite=Strict`, lifetime `SESSION_HOURS`.
- A browser without a session is not redirected. It gets a small page
  (status 401, no inline script, policy `default-src 'none'; script-src
  'self'`): inside a frame it sends `{type: "fugal-bot:auth-required"}` to
  the page around it, addressed to `GATE_PARENT_ORIGIN` only, and that page
  posts a new token; opened directly it goes to `GATE_LOGIN_URL`. Requests
  that are not page loads, and websockets, get a plain 401.
- `POST /_gate/logout` clears the cookie (from the site's page when the user
  signs out there). It removes the cookie from that browser; it does not
  cancel the session: a copy of the cookie stays valid until it expires or
  `ACCESS_PASSWORD` changes. Open websockets stay open until the frame is
  closed.
- The proxy sends `Content-Security-Policy: frame-ancestors 'self'
  <GATE_PARENT_ORIGIN>` on every reply, rewrites the agent's own
  `frame-ancestors 'none'` to the same, and removes any `X-Frame-Options`
  header. So that one origin may frame the bot and no other can.

**Replay and gate restarts.** The list of used tokens is in the gate's
memory. A restart of the gate forgets it, so a token that was used just
before the restart could be used a second time during the rest of its 60
seconds. To close most of that, the gate refuses every token that expires
less than 60 seconds after its own start, which is every token made before
it started, as long as the two clocks agree. With a clock difference of `d`
seconds, a token made in the last `d` seconds before the restart can still
be replayed. Whoever replays one needs to have seen it: it travels in the
body of an HTTPS request (never in an address), through Cloudflare and the
room's loopback interface.

**Failed attempts** are counted like failed logins (5 per address and 50 in
total per 15 minutes; beyond that the answer is 429). Unlike the password
form, a valid token is still accepted while the limit is reached. The mac is
256 bits, so more attempts do not help a guesser, and this way nobody can
lock the owner out by sending junk.

**Why `__Host-`, and the same-site caveat.** Hosted bots live under the
site's own domain (`b-<random>.<site domain>`). To a browser, the site, your
bot and every other owner's bot are then the *same site*, although they are
different origins. Consequences, and what is done about each:

- *Cookies can be planted across sibling hosts.* Any host under the domain
  may set a cookie with `Domain=<site domain>`, which the browser then sends
  to every other host under it. A cookie whose name starts with `__Host-` is
  only accepted when it was set by the exact host, over HTTPS, with `Path=/`
  and without `Domain`. So another bot (or anything else under the domain)
  cannot give your browser a session cookie for your bot, and yours is never
  sent to them. In hosted mode the gate looks at `__Host-pb_session` and at
  no other name.
- *`SameSite` does not separate the bots.* `SameSite=Strict` keeps the cookie
  off requests started by other sites, and it still works inside the frame
  because the framing page is same-site (this is why `None` is not needed,
  and it would be worse: sent from everywhere, and dropped by browsers that
  block third-party cookies). But a page on another bot's host, or on the
  site itself, is same-site, so the browser attaches your cookie to requests
  that page makes to your bot. The gate therefore refuses, in hosted mode,
  every request that carries the cookie but was started by another origin,
  unless it is a plain page load (which is how the frame is opened): no API
  call, no form post, no websocket. It decides by `Sec-Fetch-Site`, which
  the browser sets and a page cannot forge, and by `Origin` for browsers
  that do not send it. Framing by a sibling is stopped separately, by
  `frame-ancestors`.
- *What remains.* A page under the domain can still send a browser to your
  bot (a page load, with your session). Scripts on your bot's own
  origin, which the agent controls (it can publish pages there), run with
  your session on that bot: that was always so. Such a script can also send
  same-site requests to the site and to other bots with whatever cookies the
  browser holds for them, so the site's own API must check `Origin` on
  everything that changes state and use `__Host-` cookies too, and it must
  check the origin and source of every message its page receives from the
  frame. The token key is per bot, so nothing in one room opens another bot.

**What a shell inside the bot can and cannot do to the gate (all-host-network
layout).** There the gate listens on `127.0.0.1:9000` in the network
namespace the agent shares.

- It cannot read `ACCESS_PASSWORD` or the keys derived from it: they are in
  the environment of the gate's and the proxy's containers (other mount and
  process namespaces, other user ids, no capabilities, no Docker socket). So
  it cannot mint tokens or session cookies, for this bot or any other.
- It cannot see tokens or cookies in transit: it has no `CAP_NET_RAW`, and
  the gate logs neither (not even the query string).
- It can call the gate directly, with any `X-Gate-Client-IP` it likes. That
  lets it use up the failed-attempt limit for any address. In hosted mode
  this locks nobody out (see above); with the password gate it can.
- It can ask the gate whether a cookie is valid, which gains it nothing: it
  already reaches its own web chat and API on loopback, with the owner's
  rights (it can read the sign-in token; see "The sign-in token").
- If the gate's process is ever down, the agent can bind `127.0.0.1:9000`
  itself and answer the proxy in the gate's place. It would then receive the
  tokens and cookies that browsers send, and could let anyone in. That gives
  an attacker who already controls the agent nothing it did not have (the
  bot's data and the agent's rights), and nothing outside this bot. The same
  holds for the other loopback ports.
- The tunnel's token is in the tunnel container's environment only, never on
  a command line. cloudflared's metrics port is open to every local process,
  the agent's shell included. It serves counters, readiness, the tunnel's
  hostname, id and ingress rule, and Go profiling pages. In a real room the
  token and its secret part were searched for in what 15 of those pages
  return (metrics, config, the `/diag/` pages, variables, goroutine and heap
  dumps): not found. That was one cloudflared version (2026.11.1), not an
  audit of every page.
- `compose.hosted.yaml` binds that port to loopback (`--metrics
  127.0.0.1:2000`). This is needed: without the flag, cloudflared in a
  container listens on **all** interfaces (`[::]:20241`), which on the host
  network means every address the room has.

## 3. What is NOT protected yet

- **The host sees everything**: the volume (conversations, memory, files,
  browser cookies and logins), the environment (model key, Telegram token,
  access password), the sign-in token, process memory, the screen. Disks are
  not encrypted by us.
- **The model endpoint sees every prompt**: the whole conversation, tool
  results, and page contents the agent reads go to `MODEL_BASE_URL`. Chutes'
  `-TEE` models run in TDX with confidential GPUs, but this package does not
  verify their attestation, so that is the provider's claim, not a check we
  make.
- **DuckDuckGo sees the agent's search queries** (not the pages it reads,
  which the bot fetches itself). The search library is unofficial and can
  stop working or be rate-limited; the agent then uses its browser.
- **Telegram sees every Telegram message** (bot chats are not end-to-end
  encrypted). Telegram's bot developer terms also apply.
- **Cloudflare sees all traffic** when the optional quick tunnel is on (TLS
  ends at Cloudflare).
- **Plain HTTP** on 127.0.0.1 in local mode; on a public address use
  `PUBLIC_HOSTNAME` (automatic HTTPS) or the tunnel.
- **No approvals by default** (`EXEC_MODE=full`): the agent runs shell
  commands without asking, and may edit its own instruction files (`AGENTS.md`,
  `SOUL.md`), which the first conversation needs. `EXEC_MODE=ask` turns on
  Hermes's approval flow (manual approval; schedules and API calls that would
  need an approval are refused). The deny rules of section 1 hold in every
  mode.
- **Prompt injection**: any web page or message the agent reads can try to
  steer it. With full shell access and unrestricted egress, a successful
  injection can exfiltrate whatever the bot can read (see section 2): the
  conversations, files, memory, browser logins and the Telegram token, but
  not the model key. It can also spend the inference allowance, up to the
  budget, and it can try to get itself saved into memory or a skill.
- **One shared password**, no accounts, no 2FA; the session cookie lasts 7
  days (`SESSION_HOURS`).
- **Hosted mode trusts the site completely.** Whoever holds the bot's
  `ACCESS_PASSWORD` (the site's controller) can mint a sign-in for it at any
  time, and whoever controls the page at `GATE_PARENT_ORIGIN` can frame the
  bot and act in it as the signed-in owner. The user's protection is the
  site's own sign-in, not anything in this package.
- **Supply chain**: images are pinned by digest, but the Debian packages added
  in `bot/Dockerfile` come from the live Debian mirror at build time (not
  pinned to a snapshot), and we use upstream's release image rather than our
  own source build (see `UPSTREAM.md`).
- **Background model use**: the self-learning review (section 1) spends the
  bot's allowance after the user's own turns, up to 40,000 input tokens per
  review. Hermes schedules no model job of its own. Schedules the user or
  the agent creates as model jobs still run and still spend; the bot's
  watches and daily reports do not (no-agent jobs).
- **The house rules are instructions, not controls.** With `SEED_WORKSPACE=1`
  the agent's `AGENTS.md` tells it to ask before sending messages to others,
  posting, buying or deleting, and never to handle wallet secrets. A model
  can ignore or be talked out of instructions. Hermes enforces approval for
  shell commands (`EXEC_MODE=ask`); it has no approval gate for what the
  agent does in its browser.
- **The Telegram token is still in the agent container** (its environment),
  readable by the agent. Only the model key has been moved out.

## 4. Backups: what one contains, who holds the key

`bot/backup.sh` (started by the operator; nothing in the bot starts it) makes
one archive of the bot's home directory, encrypts it with age to the public
key in `BACKUP_AGE_RECIPIENT`, and uploads it to a presigned URL.

What a backup contains:

- everything that makes the bot this bot: conversations, memory files, the
  workspace, schedules, agent-made skills, Hermes's config and session
  databases;
- the browser profile: **cookies and saved logins of every site the bot is
  signed in to**, history, site storage;
- anything the agent or the user saved in the home directory, which can
  include secrets someone pasted into a chat or a file.

What it does not contain: the model API key or the per-bot gateway token
(they are in the model proxy's environment), the access password, the
Telegram token, the tunnel token (all environment only), the model proxy's
usage counters, the proxy's TLS state, the sign-in token (kept outside the
bot's home, `volume-init` makes it again), Hermes's own Webapp credential
(`~/.hermes/webapp/session-token`, made again at start), `~/.hermes/.env` and
`.op.env` (moved aside at the next start) and the files already moved to
`~/.fugal-quarantine/`, browser and package caches, logs, and the VNC
password.

Who can read one:

- Only the holder of the age **private** key. The bot is given the public key
  and nothing else, so neither the agent nor anyone who takes over the
  container can decrypt a backup, old or new, and the storage provider sees
  ciphertext and sizes only.
- In a hosted setup the operator's controller creates one key pair per bot
  and keeps the private key in its own key store, never in the room. That
  protects backups from the storage provider and from the room's host; it
  does not protect them from the operator, who holds the key. A self-hoster
  holds their own key (`age-keygen`); losing it loses the backups.
- For a restore the private key has to be in the room for one command
  (`restore.sh <identity file>`). It is read by age only, never copied into
  the data directory, and should sit somewhere that is wiped with the room.
  While it is there, the room's host can read it, and with it every backup
  of that bot. A restore on a host you do not trust exposes the history.
- The two one-shot services of the hosted overlay (`compose.hosted.yaml`)
  keep that shape. `backup` gets the home directory read-only and, of all
  the settings, only the public key. `restore` gets the identity as a
  read-only file for that one run, and no other secret. Both run as the
  bot's unprivileged user without any capability, on the host network (the
  only one with a way out in a room).

What encryption to a public key does not give:

- **No proof of origin.** Anyone who knows the public key can produce a file
  that decrypts. A backup is the agent's own data directory, so it was
  already whatever the agent made of it; `restore.sh` unpacks it inside the
  data directory only, as the bot's unprivileged user, refuses member names
  that leave it, and executes nothing from it. The SHA-256 that `backup.sh`
  prints lets the operator check that the object in storage is the one that
  was uploaded.
- **The presigned URL is a secret for its lifetime.** It arrives on standard
  input and is passed to curl in a private file, never on a command line and
  never in output or error messages. During a hot backup the agent runs as
  the same user in the same container, so a hijacked agent could in
  principle read that file while the upload runs. The URL lets its holder
  write one object (that bot's backup), nothing else; keep its lifetime
  short. A cold backup has no agent running.
- **A hot backup is not one instant.** Each of Hermes's SQLite databases is
  copied consistently (SQLite's own backup call), but the databases and the
  plain files
  are captured one after another, and the browser's own databases are copied
  as they are while the browser may be writing. A cold backup, taken with
  the bot stopped, has neither limit.

## 5. What the sealed stage (TDX VM with dstack) needs from this package

The package already is one compose app, one data directory, one published
port, secrets only from the environment, digest-pinned images. Still needed:

1. **Volume encryption**: the data volume (or `DATA_DIR`) on an encrypted disk
   whose key is released only to the attested VM (dstack KMS or the local key
   provider), plus an app-level encrypted backup, because a dstack disk cannot
   yet be moved to another host.
2. **Secrets entered inside the box**: the model key, Telegram token and access
   password must arrive encrypted to the attested VM (dstack's encrypted
   environment, or a first-run page served over attested TLS), never via a
   host-readable `.env`. The model key is already outside the agent's
   container (the model proxy adds it to requests); the Telegram token needs
   the same treatment.
3. **TLS terminating inside the box**: Caddy (already in the package) with a
   certificate whose key never leaves the VM, plus attestation evidence that
   binds the certificate to the measured compose (dstack-ingress style), so a
   user can check they are talking to the sealed bot. Not the quick tunnel,
   which ends TLS at Cloudflare.
4. **Egress allowlist**: no outbound calls except the model endpoint, the chat
   platform (api.telegram.org), Let's Encrypt, and what the user's tasks need;
   enforced by a network policy or an egress proxy, not by the agent.
5. **Reproducible images**: rebuild Hermes from its pinned commit, pin Debian
   packages to a snapshot date, publish the image digests, so the measured
   compose hash means something to a third party.
6. **Remove dev conveniences**: drop `host.docker.internal` (now only on the
   model proxy), keep `ENABLE_OPENAI_API` off unless needed, and make the
   agent's config read-only to the agent (separate users for Hermes and the
   shell).
