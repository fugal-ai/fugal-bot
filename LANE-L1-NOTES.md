# Lane L1 notes for the merge (image, renderer, Managed Scope, supervisor, health check)

**DELETE BEFORE PUBLISHING.** Merge-time notes only; `fugal-bot` is public.

Branch `lane/L1` from `feat/hosted` b53f6b6. Not built or run (no Docker in this lane); the
merged tree is built once in the Step 4 room. `bot/Dockerfile` COPYs L3's files
(`bin/`, `migrate-openclaw.py`, the new `seed/`), so this lane alone does not build.

**Image size and build time (spike, BOARD.md Log 14):** about 3.6 GB; a cold build in a Cathedral
room took ~25 min (gVisor makes dpkg and layer export slow). Release images are built by CI
(`.github/workflows/images.yml`) and pulled into rooms; a room build is for testing only.

## What L1 provides (interfaces)

| Thing | Exact form |
|---|---|
| Ports | Webapp `WEBAPP_BIND:9120`, agent API `API_BIND:8642` (`127.0.0.1` when `ENABLE_OPENAI_API=false`), both default `127.0.0.1`, a wildcard is refused; noVNC `NOVNC_LISTEN` |
| Health | `bot/healthcheck.sh`: `http://<api host>:8642/health` body `{"status":"ok"}`; `http://$WEBAPP_BIND:9120/api/status` **200** (public in Hermes, `H:hermes_cli/dashboard_auth/public_paths.py:15`); `http://<NOVNC_LISTEN host, 0.0.0.0→127.0.0.1>:6080/vnc.html` 200 |
| Running check for L3/L4 | `curl http://<api host>:8642/health`, api host = `${API_BIND:-127.0.0.1}`, or `127.0.0.1` when `ENABLE_OPENAI_API=false`. The agent API is **always on**: Hermes enables it whenever `API_SERVER_KEY` is set and never reads `API_SERVER_ENABLED` |
| Tokens | `entrypoint.sh` refuses to start unless `/run/hermes-auth/hermes.token` is one 43-char token. `start-hermes.sh` (the gateway's own process only) exports `HERMES_DASHBOARD_SESSION_TOKEN=file:/run/hermes-auth/hermes.token` and `API_SERVER_KEY=<value>` (no file form, `H:gateway/platforms/api_server.py:1027`). Neither is ever written to `config.yaml` or `~/.hermes/.env` |
| Files Hermes loads that the bot never writes | `render-config.py`, run by the entrypoint **and before every gateway start** (start-hermes.sh), moves aside `~/.hermes/.env` / `.op.env` with any assignment and `auth.json` holding a credential value (Hermes's `_SECRET_VALUE_KEYS`) to **`/home/node/.fugal-quarantine/`** (0700, files 0600), with a plain warning; never stops the start. A secret env value or the sign-in token found in `config.yaml` is removed, by path |
| Managed Scope | `/etc/hermes/config.yaml` (locks) and **`/etc/hermes/.env`** (applied last over the process env and `~/.hermes/.env`): `HERMES_CONFIG_BACKEND=file`, no allow-all grants, empty global allowlists, `HERMES_WRITE_SAFE_ROOT=/home/node:/tmp`, empty skill bundles, `TELEGRAM_ALLOWED_USERS=${FUGAL_TELEGRAM_OWNER_IDS}` |
| Program | supervisord `[program:hermes]`, `directory=/home/node/workspace`; command line ends in `/opt/hermes/.venv/bin/hermes gateway run` (`pgrep -f 'hermes gateway run'` matches). The other programs start through `env -u TELEGRAM_BOT_TOKEN ...` |
| Telegram | numeric ids from `TELEGRAM_ALLOWED_USER_IDS` → `FUGAL_TELEGRAM_OWNER_IDS` and `TELEGRAM_ALLOWED_USERS`; pinned in Managed Scope (`telegram.allow_from`, `dm_policy: allowlist`, `group_policy: disabled`, `unauthorized_dm_behavior: ignore`, `allowed_chats: "0"`, `guest_mode: false`, top-level and `gateway.allow_all_users: false`); none = nobody |
| Browser | `browser.user_data_dir: /home/node/.hermes/browser-profile` (as settled in LANE-L3-NOTES.md); `browser.chromium_args` adds `--test-type` and switches off DNS over HTTPS and other Google calls (to verify by the Step 4 egress capture); `fonts-noto-cjk` installed |
| Skills | only `/opt/fugal-bot/skills` via `skills.external_dirs` (read-only, root-owned); `HERMES_BUNDLED_SKILLS` / `HERMES_OPTIONAL_SKILLS` = an empty root-owned directory, so no writable copy of any skill lands in `~/.hermes/skills` |
| SQLite | `database.journal_mode: delete` (Managed Scope): no `-wal` files |
| noVNC | root-owned web root `/opt/fugal-bot/novnc-web` (Debian noVNC + `bot/novnc-index.html` + link `vnc-password` → `/home/node/.vnc/password.txt`); nothing built in `/tmp` any more |
| Stale runtime state | `entrypoint.sh` removes `$HERMES_HOME/{gateway.pid,cron.pid,processes.json,gateway_state.json}` before supervisord |
| Start order | dirs → token check → VNC password → stale files → migrator (if `~/.openclaw/openclaw.json` and no marker; non-zero = no start) → `SEED_WORKSPACE=1` seed → `render-config.py` → supervisord → (start-hermes.sh) `render-config.py` again → gateway |
| Image facts | `/etc/hermes` and its files root-owned, 0644; `/etc/fugal-bot/image-id`; base digest written out (no `HERMES_IMAGE` argument); `node`, `curl`, `age`, `xdotool`, `procps`, Debian `python3` (3.13, `/usr/bin/python3`) and Hermes's Python (3.14, on PATH as `python3`) present |

## Requests to other lanes

- **L3:** leave out of backups: `~/.fugal-quarantine/` (may hold a key the agent or the Webapp
  wrote) and `~/.hermes/webapp/session-token` (Hermes's own Webapp credential). Running check: the
  api-host rule above. `python3` on PATH is Hermes's 3.14; Debian's is `/usr/bin/python3`.
- **L2 (block at the proxy):** Webapp routes that install, update or fetch code and that no config
  key of ours provably refuses (none of their handlers checks `security.allow_lazy_installs`; not
  verified deeper here). Answer 403 for all methods on:
  `/api/skills/hub/install`, `/api/skills/hub/uninstall`, `/api/skills/hub/update`,
  `/api/messaging/catalog/*/install`, `/api/mcp/catalog/install`,
  `/api/dashboard/agent-plugins/install`, `/api/dashboard/agent-plugins/update-all`,
  `/api/dashboard/agent-plugins/*/update`, `/api/dashboard/agent-plugins/activate`,
  `/api/dashboard/plugins/auto-update`, `/api/desktop-plugins/adopt`,
  `/api/desktop-plugins/reconcile`, `/api/local-models/runtime/install`, `/api/hermes/update`,
  `/api/hermes/update/channel`, `/api/hermes/update/cancel`
  (sources: `H:hermes_cli/web_routers/{skills,messaging,mcp,dashboard_ui,local_models,actions}.py`).
  The Webapp's Telegram setup (`/api/messaging/...`, writes `~/.hermes/.env`) is undone at the next
  gateway start; blocking `/api/messaging/*/setup`-style writes at the proxy avoids the confusion.
- **L4:** add `python3 -m unittest bot/test_render_config.py` to `images.yml` (needs PyYAML on the
  runner). In the Step 4 room also run it inside the image with
  `FUGAL_HERMES_SRC=/opt/hermes FUGAL_HERMES_PYTHON=/opt/hermes/.venv/bin/python` (5 checks against
  Hermes's own code; they pass here against the v1.0.4 checkout). `hermes --version` does a
  synchronous update check (`H:hermes_cli/_startup_fast.py:264-271`): keep it out of the
  idle-egress window. `/api/status` is 200. `skill_view(bittensor)` reads
  `/opt/fugal-bot/skills/bittensor` (no copy under `$HERMES_HOME/skills`). Re-run the idle egress
  capture with Chromium open (the new `chromium_args` are unverified) and with a <1 s poll.
- **Docs (L4):** references to deleted `start-gateway.sh`, `render-config.mjs`, `owner-name.mjs`,
  `patch-openclaw.mjs` remain on `feat/hosted` in README, UPSTREAM, SECURITY-NOTES, CATHEDRAL,
  `proxy/entrypoint.sh` and `seed-workspace.mjs` comments, `scripts/ui-check.mjs`; check after merge.

## Spike results applied (BOARD.md Log 14)

| Spike result | L1 change |
|---|---|
| uid 1000 under gVisor, no s6: PASS | unchanged |
| Bundled Chromium headed on :1: PASS; it calls Google (DoH 8.8.8.8, others); banners; CJK boxes | `browser.chromium_args` (`--test-type`, `--disable-features=DnsOverHttps,...`, `--no-pings`, ...), `fonts-noto-cjk` |
| Managed Scope wins: PASS | plus `/etc/hermes/.env` and the Telegram pins |
| skill_manage → `$HERMES_HOME/skills`, bittensor read-only: PASS | bundles emptied so no writable bittensor copy shadows the read-only one (`H:agent/skill_utils.py:363`) |
| SQLite falls back from WAL on the bind mount | `database.journal_mode: delete` |
| ddgs works from a room: PASS | unchanged |
| Review ~4.4k tokens; one title call per session | unchanged (`ACTIVITY_RECAP=off` stops the title call) |
| RAM 1.47 GiB with Chromium | unchanged |
| Image 3.6 GB, 25 min room build | note above |
| Still for Step 4: `extra_body.max_tokens` on the wire | scripted brain checks (L4) |

## Where L1 differs from DESIGN.md (for Gemini)

1. **`agent.disabled_toolsets` moved from Managed Scope to the renderer.** Managed lists replace the
   user's list whole (`H:hermes_cli/config.py:1304-1319`), so §4.6's "TOOLS_DENY appended" could
   never work there. Renderer: base six + TOOLS_DENY (Hermes toolset names only) + owner additions.
2. **Managed Scope additions:** the Telegram pins and `allow_all_users` (Hermes pairs strangers by
   default, `H:gateway/authz_mixin.py:967-1000`; a config `telegram.allow_from` beats the process
   env, `H:gateway/platforms/_shared.py:374-399`), `tools.tool_search.defer` minus
   `cronjob_manage` (L4 request), `database.journal_mode`, and `/etc/hermes/.env` (DESIGN §4.2 step
   6 said "No /etc/hermes/.env"; `~/.hermes/.env` is loaded over the process env,
   `H:hermes_cli/env_loader.py:727-763`, and could switch `HERMES_CONFIG_BACKEND=remote`).
3. **`API_SERVER_ENABLED` is not read by Hermes** (`H:gateway/config_env.py:121-129`: a usable
   `API_SERVER_KEY` enables it). The API always runs; on `127.0.0.1` when `ENABLE_OPENAI_API=false`
   (D6), and the proxy closes `/v1/*`.
4. **Token export in `start-hermes.sh`**, not the entrypoint/supervisord environment (only the
   gateway gets it); dashboard token in its `file:` form (D5), `API_SERVER_KEY` as a value.
5. **`/api/status` is public** in Hermes v1.0.4 (`H:hermes_cli/dashboard_auth/public_paths.py:15`;
   L4 note 5 was wrong): health requires 200.
6. **`providers.bot.api_mode`** instead of `transport` (both accepted, `api_mode` canonical:
   `H:hermes_cli/config_providers.py:123,248`).
7. **`browser.user_data_dir`** and **`browser.chromium_args`** added to the forced set.
8. **D14 changed from "fail" to "move aside":** a credential in `~/.hermes/.env` or `auth.json`
   never stops the bot (the Webapp's own Telegram setup writes `.env`,
   `H:hermes_cli/web_routers/messaging.py:940-971`); the file goes to `~/.fugal-quarantine/`.
9. **`MODEL_MAX_TOKENS` wins** over a `max_tokens` inside `MODEL_EXTRA_BODY`; an unknown
   `MODEL_INPUT` word is ignored with a warning; `MODEL_BASE_URL` with `user:pass@` is refused.
10. **No `HERMES_BUNDLED_SKILLS=/opt/fugal-bot/skills`** (D8): it made a writable copy that wins
    over the read-only one. Both bundle variables point at an empty directory.
11. **noVNC web root in the image**, not in `/tmp` (the agent may write `/tmp`).
12. **`hermes --version` calls home** for an update check; the Dockerfile runs it once at build
    time, never at run time.
