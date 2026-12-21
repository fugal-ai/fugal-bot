# Lane L1 notes for the merge (image, renderer, Managed Scope, supervisor, health check)

**DELETE BEFORE PUBLISHING.** Merge-time notes only; `fugal-bot` is public.

Branch `lane/L1` from `feat/hosted` b53f6b6. Not built or run (no Docker in this lane); the
merged tree is built once in the Step 4 room. `bot/Dockerfile` COPYs L3's files
(`bin/`, `migrate-openclaw.py`, the new `seed/`), so this lane alone does not build.

## What L1 provides (interfaces)

| Thing | Exact form |
|---|---|
| Ports | Webapp `WEBAPP_BIND:9120`, agent API `API_BIND:8642` (both default `127.0.0.1`; a wildcard is refused at start), noVNC `NOVNC_LISTEN` |
| Health | `bot/healthcheck.sh`: `http://$API_BIND:8642/health` 200, `http://$WEBAPP_BIND:9120/api/status` 200 **or 401** (gated), `http://<NOVNC_LISTEN host, 0.0.0.0→127.0.0.1>:6080/vnc.html` 200 |
| Running check for L3/L4 | `curl http://${API_BIND:-127.0.0.1}:8642/health`. The agent API is **always on**: Hermes enables it whenever `API_SERVER_KEY` is set and never reads `API_SERVER_ENABLED`. `ENABLE_OPENAI_API=false` is enforced only by the proxy's `/v1/*` 404 (L2) |
| Tokens | `entrypoint.sh` refuses to start unless `/run/hermes-auth/hermes.token` is one 43-char token. `start-hermes.sh` (the gateway's own process, not supervisord's environment) exports `HERMES_DASHBOARD_SESSION_TOKEN=file:/run/hermes-auth/hermes.token` and `API_SERVER_KEY=<value>`. Neither is ever written to `config.yaml` or `~/.hermes/.env`; the renderer refuses to write a file containing the token or any secret env value, and a credential in `~/.hermes/.env` / `auth.json` stops the start |
| Program | supervisord `[program:hermes]`, `directory=/home/node/workspace`; command line ends in `/opt/hermes/.venv/bin/hermes gateway run` (`pgrep -f 'hermes gateway run'` matches) |
| Telegram env | `TELEGRAM_ALLOWED_USERS` = numeric ids from `TELEGRAM_ALLOWED_USER_IDS` (others skipped with a log line); none = nobody. `TELEGRAM_*` unset when there is no token |
| Browser profile | `browser.user_data_dir: /home/node/.hermes/browser-profile` (as settled in LANE-L3-NOTES.md); every `browser_exec` session and the desktop share it |
| Stale runtime state | `entrypoint.sh` removes `$HERMES_HOME/{gateway.pid,cron.pid,processes.json,gateway_state.json}` before supervisord |
| Start order | dirs → token check → VNC → stale files → migrator (if `~/.openclaw/openclaw.json` and no marker; non-zero = no start) → `SEED_WORKSPACE=1` seed → `render-config.py` → supervisord |
| Image facts | `/etc/hermes` and its files root-owned, `config.yaml` 0644; `/etc/fugal-bot/image-id` (hermes version + revision, base digest, our revision, files hash); upstream's `/etc/hermes/image-provenance.json` and `chromium-executable-path` untouched; `node`, `curl`, `age`, `xdotool`, `procps`, Debian `python3` (3.13) and Hermes's Python (3.14, on PATH as `python3`) present |

## Requests to other lanes

- **L3:** `~/.hermes/webapp/session-token` (Hermes's own Webapp credential, per the L2 review) must
  stay out of backups. Your running check should probe `${API_BIND:-127.0.0.1}:8642` (L4 item 1);
  in a backup one-shot without the bot's env, `127.0.0.1` only works in the Cathedral layout.
  `python3` on PATH in the image is Hermes's 3.14 (pm-managed), not Debian's; Debian's is
  `/usr/bin/python3`.
- **L4:** add `python3 -m unittest bot/test_render_config.py` to `images.yml` (needs PyYAML on the
  runner). In the Step 4 room also run it inside the image with
  `FUGAL_HERMES_SRC=/opt/hermes FUGAL_HERMES_PYTHON=/opt/hermes/.venv/bin/python` (3 extra checks
  against Hermes's own code; they passed here against the v1.0.4 checkout). `hermes --version`
  does a synchronous update check (`H:hermes_cli/_startup_fast.py:264-271`): keep it out of the
  idle-egress window. `/api/status` is gated: 200 or 401, as your tests already accept.
- **L2:** nothing new. `PROXY_IP` stays required by the renderer (as before); `API_BIND` must be set
  in `compose.yaml` (yours is).
- **Docs (L4):** references to deleted `start-gateway.sh`, `render-config.mjs`, `owner-name.mjs`,
  `patch-openclaw.mjs` remain on `feat/hosted` in README, UPSTREAM, SECURITY-NOTES, CATHEDRAL,
  `proxy/entrypoint.sh` and `seed-workspace.mjs` comments, `scripts/ui-check.mjs`; check after merge.

## Spike-dependent choices (spike results were not on BOARD.md when this lane finished)

| Choice made (DESIGN primary path) | DESIGN §9 row | If the spike says otherwise |
|---|---|---|
| uid 1000, real Debian tini → supervisord, no s6 | uid 1000 without s6 | §4.2 only: s6 + `HERMES_UID` |
| Webapp token by `file:` form, Bearer from the proxy | Webapp with injected Bearer | L2's header; plugin fallback is image-side (L1) |
| Hermes's bundled Chromium via `/etc/hermes/chromium-executable-path`, headed on `:1` | Bundled Chromium | apt `chromium`, `executable_path: /usr/bin/chromium` in the renderer |
| Managed Scope at `/etc/hermes/config.yaml` | Managed Scope wins | **Proven offline:** Hermes's own `load_config` with this file as `HERMES_MANAGED_DIR` returns `updates.check: false`, `nous.guest: false` over a user file saying true (test `AgainstHermes`) |
| `skills.create_dir: ""` | skill_manage writes | `create_dir: /home/node/.hermes/skills` |
| `providers.bot.extra_body.max_tokens` | extra_body reaches the request | **Partly proven offline:** Hermes's `resolve_runtime_provider()` on the rendered config returns `request_overrides.extra_body` with `max_tokens: 4096` and `enable_thinking: false`; on-the-wire is the spike's |
| ddgs + primp pip-installed into the sealed venv by hash | ddgs works | if Hermes's PM treats the venv as drifted, switch to `web.search_backend` off |
| gateway cwd `~/workspace` + `terminal.cwd` | AGENTS.md from cwd | already both |
| background review capped at 40k input tokens | review tokens | lower `max_input_tokens` |

## Where L1 differs from DESIGN.md (for Gemini)

1. **`agent.disabled_toolsets` moved from Managed Scope to the renderer.** Managed lists replace the
   user's list whole (`H:hermes_cli/config.py:1304-1319`), so §4.6's "TOOLS_DENY appended" could
   never work there. Renderer: base six + TOOLS_DENY (Hermes toolset names only) + owner additions.
2. **Managed Scope additions:** `telegram.unauthorized_dm_behavior: ignore` (Hermes pairs strangers
   by default when no allowlist: `H:gateway/authz_mixin.py:967-1000`; per-platform key wins,
   `H:gateway/config_loader.py:219-251`), `gateway.allow_all_users: false`, and
   `tools.tool_search.defer` = Hermes's default list minus `cronjob_manage` (L4 request).
3. **`API_SERVER_ENABLED` is not read by Hermes** (`H:gateway/config_env.py:121-129`: a usable
   `API_SERVER_KEY` enables it). D6's "127.0.0.1 when ENABLE_OPENAI_API=false" dropped: the API
   stays on `API_BIND` (health and running checks need it); the proxy closes `/v1/*`.
4. **Token export in `start-hermes.sh`, not the entrypoint/supervisord environment** (only the
   gateway gets it); dashboard token in its `file:` form (D5), `API_SERVER_KEY` as a value (no
   file form). §4.3/§4.5 said the entrypoint exports both.
5. **`/api/status` is not public** (L4 note 5): health accepts 200 or 401.
6. **`providers.bot.api_mode`** instead of `transport` (both accepted, `api_mode` canonical:
   `H:hermes_cli/config_providers.py:123,248`).
7. **`browser.user_data_dir`** added to the forced set (L3 interface).
8. **Renderer start-time credential check** (D14) is in `render-config.py`; secret-looking fields
   in an old user file are removed with a log line naming the field.
9. **`MODEL_MAX_TOKENS` wins** over a `max_tokens` inside `MODEL_EXTRA_BODY`.
10. **`hermes --version` calls home** for an update check (above); the Dockerfile runs it once at
    build time (network is there anyway), never at run time.
11. Not done here: the image-side fallback auth plugin (only if the spike needs it).
