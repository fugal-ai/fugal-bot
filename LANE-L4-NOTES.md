# Lane L4 notes for the merge

**DELETE BEFORE PUBLISHING.** Merge-time notes only; `fugal-bot` is a public
repo and this file must not reach it.

What the tests (lane L4) expect from the other lanes' files, and what in
DESIGN.md looked wrong or unclear. Every item is checked by a named test in
`scripts/smoke.sh`, `scripts/hosted-test.sh` or `scripts/first-conversation.sh`.

## From L1 (image, renderer, Managed Scope, supervisor, healthcheck)

1. **Health and running checks must use the bind address.** DESIGN §3 and §4.1
   probe `127.0.0.1:8642` / `127.0.0.1:9120`, but `compose.yaml` binds both to
   `${FRONT_NET}.11` (§3, §5.3). There, loopback answers nothing. Use
   `${API_BIND:-127.0.0.1}` / `${WEBAPP_BIND:-127.0.0.1}` in `healthcheck.sh`,
   and the same in L3's running check in `backup.sh` / `restore.sh`. The smoke
   test probes `http://${API_BIND:-127.0.0.1}:8642/health`.
2. supervisord program name `hermes`; its log says `spawned: 'hermes'` (the
   restart count). The agent's command line contains `hermes gateway run`
   (`pgrep -f` reads its environment for `TELEGRAM_ALLOWED_USERS`).
3. `hermes --version` prints `1.0.4`; the agent runs as uid/gid 1000.
4. `/etc/hermes` root:root 0755, `/etc/hermes/config.yaml` root:root 0644.
   `/opt/fugal-bot/skills/**` root-owned, not writable by uid 1000.
5. The renderer keeps keys the owner set: the smoke test sets `updates.check:
   true` and `nous.guest: true` in `$HERMES_HOME/config.yaml` and expects
   `load_config()` to return `false` for both, before and after a restart.
   `/opt/hermes/.venv/bin/python` must import `yaml` and `hermes_cli.config`
   from `/opt/hermes`.
6. Rendered values checked (Cathedral overlay): `model.provider: bot`,
   `providers.bot.base_url: http://127.0.0.1:9001/v1`, `providers.bot.key_env:
   MODEL_API_KEY`, `webapp.host: 127.0.0.1`, `webapp.port: 9120`,
   `approvals.mode: off` and `approvals.cron_mode: approve` (EXEC_MODE=full),
   `terminal.cwd: /home/node/workspace`, no `telegram` key when Telegram is
   off, `telegram.extra.base_url` = TELEGRAM_API_ROOT when on.
7. **Telegram pairing:** Hermes offers pairing to unknown DMs by default
   (`H:gateway/authz_mixin.py:967-1000`). The hosted test fails if anything at
   all is sent to a stranger. Force `unauthorized_dm_behavior: ignore` (or the
   key's real name) in the renderer.
8. Every agent request must carry `max_tokens=4096` (MODEL_MAX_TOKENS through
   `providers.bot.extra_body`) and MODEL_EXTRA_BODY. The scripted model logs
   both; the tests fail if any chat or review request lacks them.
9. Kept in the final image for the tests: `node`, `python3` (stdlib `sqlite3`),
   `curl`, `xdotool`, `age-keygen`, `pgrep`, and
   `/etc/hermes/chromium-executable-path` (the test-only
   `scripts/ui-runner/Dockerfile` builds on the bot image and uses it).
10. `BACKGROUND_MODEL_USE=off` must not switch off the background review: the
    smoke test sends 12 turns in one session and expects a `kind=review`
    request and a skill under `$HERMES_HOME/skills`.
11. The D18 memory check reads cgroup v2, or v1 as in Cathedral rooms
    (`scripts/mem-check.py`), and fails if neither is readable.

## From L2 (proxy, volume-init, compose)

1. The Origin rule covers `/api/*`: `GET /api/auth/me` with the gate cookie is
   200 with no Origin or a same-origin one, 403 with `Origin:
   https://evil.example`.
2. With the gate cookie plus a client `Authorization`, `X-Hermes-Session-Token`
   and stale `hermes_session_*` cookies, `/api/auth/me` is still 200 (all
   three replaced or stripped).
3. In hosted mode the browser's origin is the bot's public one
   (`https://b-smoke.fugal.test:8443` behind the test edge), not
   `CONTROL_UI_ORIGIN`. "Same-origin" must mean the request's own origin, as
   today's rule does.
4. `DATA_DIR` layout after volume-init: `hermes-auth 1000:1000 700`, `home
   1000:1000 700`, `proxy 1001:1001 700`, `modelproxy 1002:1002 700`; the two
   token files 0400 with those owners, the same 43-character value.
5. `/run/hermes-auth/hermes.token` mounted in the bot in both layouts.
6. Unchanged and still checked: `UI_ACCENT_COLOR`, `BACKGROUND_MODEL_USE`,
   `MODEL_EXTRA_BODY`, `SEED_WORKSPACE`, `BOT_DISPLAY_NAME`, `BOT_EMOJI` reach
   the bot's environment from `.env`; every `${VAR}` in the three compose files
   is described in `.env.example`.

## From L3 (seed, taoq-job, backup/restore, migrator)

The scripted model follows AGENTS.md and BOOTSTRAP.md only where they say so.
It looks for these exact strings (`scripts/scripted-brain/brain.py`):

1. `cronjob_manage` and the word `list` on one line, at most 120 characters
   apart (e.g. "`cronjob_manage` action `list` before `create`").
2. `/opt/fugal-bot/bin/taoq-job` and `no_agent`.
3. One line per recipe: `"Daily briefing"` … `` `0 8 * * *` `` …
   `` `taoq briefing <address> --text` ``; `"Champion watch"` …
   `` `0 */6 * * *` `` … `` `taoq uids <netuid> [--uid U] --watch --text` ``.
   The Hotkey watch name and schedule are as today.
4. "Ask only for what" (memory first); "If a tool is refused for permission";
   `taostats.io` and `taoq`; the owner's address as "address `5…`".
5. Script files: the job name in lowercase with hyphens + `.sh`
   (`daily-briefing.sh`, `hotkey-watch.sh`, `champion-watch.sh`), one line:
   `exec /opt/fugal-bot/bin/taoq-job <taoq arguments>`. The job:
   `cronjob_manage create` with `name`, `schedule` (cron), `timezone`,
   `no_agent: true`, `script`, `wrap_response: "off"`, no `deliver` (origin).
6. Notes with the `memory` tool: target `user` gets "Time zone: <IANA>";
   target `memory` gets the job line with its id. The seeded `USER.md` must
   not already hold a "Time zone: Area/City" value.
7. **BOOTSTRAP.md is not put in the prompt by Hermes** (only AGENTS.md from
   the cwd and SOUL.md from HERMES_HOME, `H:agent/context_file_sources.py`).
   AGENTS.md must tell the agent to read `~/workspace/BOOTSTRAP.md` when it
   exists; the scripted model then reads it with one `read_file` and the call
   counts allow for it. The greeting text and "A question or a task" are
   unchanged (checked word for word).
8. The entrypoint log line `workspace seed: SOUL.md=written, USER.md=written,
   AGENTS.md=written, BOOTSTRAP.md=written` (any order; `current` / `updated`
   on later starts). SOUL.md holds BOT_DISPLAY_NAME and BOT_EMOJI;
   `memories/USER.md` holds OWNER_WALLET_SS58.
9. `skills/bittensor/SKILL.md` names `PRIMER.md`; PRIMER.md has `## Staking`.
10. `backup.sh` JSON includes `"agent":"hermes"`; restored data has no
    `.hermes/logs`, `.hermes/cache`, `*.db-shm` or non-empty `*.db-wal`.
11. Migrator: marker `$HERMES_HOME/.fugal-migrated-from-openclaw` is a JSON
    object with `old_chats`: `{"exported": <files, >= 1>}` when old chats went
    to `~/workspace/old-chats/`, or `{"skipped": "<reason>"}` (and no
    `old-chats/` directory) when they did not (J2; the test accepts exactly
    these two); old chats go to
    `~/workspace/old-chats/` as text; `~/.openclaw` becomes
    `~/.openclaw-archive-*`; the owner's edit to the old `SOUL.md` reaches
    `$HERMES_HOME/SOUL.md`; the old Daily briefing becomes a Hermes job of that
    name, cron `0 8 * * *`, `no_agent`, its script calling `taoq-job`; a second
    start changes none of these.
12. `bot/test_seed.mjs` (run by `images.yml`) is not updated here: its paths and
    hashes come from L3's new seeds.

## DESIGN.md: wrong or unclear

1. §3/§4.1/§6.3: the loopback health and running checks do not fit
   `compose.yaml`'s bind address (L1 item 1).
2. §6.1: BOOTSTRAP.md is not loaded by Hermes (L3 item 7).
3. `cronjob_manage` is deferred behind Tool Search by default
   (`H:hermes_cli/config_defaults.py:1955`): a model must use `tool_search` /
   `tool_describe` / `tool_call` to reach it. Consider a Managed Scope
   `tools.tool_search.defer` list without `cronjob_manage` (fewer calls per
   schedule). The scripted model handles both.
4. §4.6 "DM pairing never offered" is not true by default (L1 item 7).
5. `/api/status` is public, as §2 says (`H:hermes_cli/dashboard_auth/public_paths.py:15`;
   an earlier note here said otherwise and was wrong). The tests require 200.
   The docs lane's report repeated the wrong claim; ignore it.
6. §7.2 keeps `upstream/OPENCLAW-LICENSE` until rollback is retired; this lane
   was asked to replace it. Old releases ship their own copy, so rollback is
   unaffected.
7. §7.1 `ui-check.mjs`: the bot image has no Node browser driver. A test-only
   `scripts/ui-runner/Dockerfile` adds playwright-core 1.65.0 (sha512 from
   Hermes's own lockfile) at build time: one npm download in the Step 4 room.
   "Other origin refused" is tested with Node `fetch` (a browser cannot set
   Origin). `ui-identity-check.mjs` is gone: the Webapp shows no bot name or
   accent colour (J4).
8. D18 says `restore.sh` migrates format 1; §10 item 3 moves the migrator to
   the first start. The upgrade test follows §10 (restore, then start).
