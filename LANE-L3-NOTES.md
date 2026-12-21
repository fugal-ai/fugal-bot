# Lane L3 notes (seed, scheduled jobs, backup/restore, migrator)

For the other lanes and the merge. Not a doc for the repo: delete at merge.

## What L3 relies on from L1 (image, entrypoint)

**Start order** (DESIGN §4.3), as uid 1000:

1. If `~/.openclaw/openclaw.json` exists and `$HERMES_HOME/.fugal-migrated-from-openclaw` does not:
   `/opt/hermes/.venv/bin/python -I /opt/fugal-bot/migrate-openclaw.py`. Non-zero exit: do not start.
2. `SEED_WORKSPACE=1`: `node /opt/fugal-bot/seed-workspace.mjs`.
3. The renderer.

**Environment both scripts read** (all already in the bot's environment): `HOME`, `HERMES_HOME`
(default `$HOME/.hermes`), `BOT_DISPLAY_NAME`, `BOT_EMOJI`, `OWNER_WALLET_SS58`. The migrator needs
the three seed values to tell an unedited OpenClaw workspace file from an edited one, so it must run
with the same values the seed uses. Optional: `FUGAL_WORKSPACE` (default `$HOME/workspace`),
`SEED_HISTORY` (default `/opt/fugal-bot/seed-history.json`), `FUGAL_HERMES_SRC` (default
`/opt/hermes`). `seed-workspace.mjs` no longer reads `OPENCLAW_WORKSPACE_DIR` / `OPENCLAW_CONFIG_PATH`.

**`new_data` in the entrypoint**: compute it before the migrator runs (as §4.3 says). The seed itself
treats a data directory as new only when none of `$HERMES_HOME/config.yaml`, the migration marker
and `~/.openclaw/openclaw.json` exists, so a migrated bot never gets `BOOTSTRAP.md` back.

**Dockerfile COPY lines L1 must have:**

```dockerfile
COPY --chown=root:root bin/taoq-job /opt/fugal-bot/bin/taoq-job          # mode 0755
COPY --chown=root:root migrate-openclaw.py /opt/fugal-bot/migrate-openclaw.py   # 0644
COPY --chown=root:root seed/ /opt/fugal-bot/seed/                         # IDENTITY.md is gone
COPY --chown=root:root seed-workspace.mjs seed-history.json backup.sh restore.sh /opt/fugal-bot/
```

(`backup.sh`, `restore.sh`, `bin/taoq-job` executable; the `.py` and `.mjs` are run by an
interpreter.) Do not COPY the `test_*` files.

**Programs the scripts need in the image:** Hermes's venv Python with `sqlite3` (backup, restore,
migrator; falls back to Debian's `python3`), `age`, `curl`, GNU `tar` >= 1.29
(`--verbatim-files-from`, `--transform`), `gzip`, `sha256sum`, GNU `date -d`, `bash` (Hermes runs
`.sh` cron scripts with bash, `H:cron/scheduler_script.py:428-437`), `sh`, `sed`, `grep`. `taoq` on
`PATH` or at `/usr/local/bin/taoq` (for `taoq-job`), coreutils `timeout` (backup.sh's hard limit).
backup.sh and restore.sh no longer use `node`. Optional env, defaults are fine and no `.env` key is
needed: `BACKUP_DB_SECONDS` (120, per database copy), `BACKUP_PLAN_SECONDS` (1800, all copies).

**Browser profile (interface L1 → L3):** the renderer must set
`browser.user_data_dir: "/home/node/.hermes/browser-profile"` (one persistent profile that every
`browser_exec` session and the Bot Desktop share, `H:browser/session_cloud.py:108-119`). Without it
each session gets a throwaway profile under `.hermes/cache` and the user's logins never persist.
backup.sh keeps that directory (and `.hermes/bot-desktop/browser-profile`, the desktop's default) as
plain files minus Chromium's caches and lock files, like OpenClaw's backup did.

**Stale runtime files at start (L1 entrypoint):** remove `$HERMES_HOME/gateway.pid`, `cron.pid`,
`processes.json` and `gateway_state.json` before supervisord starts Hermes. Hermes clears them only
in its own s6 boot (`H:hermes_cli/container_boot.py:44,352-355`), which we bypass; after a restore
or a restart they name processes of another container. backup.sh leaves them out of backups.

**Directories:** `$HERMES_HOME/scripts` must be writable by uid 1000 (the agent writes job scripts
there; the migrator creates it 0700 if missing).

**Bundled skill (L1, D8):** `bot/skills/bittensor/SKILL.md` still says `{baseDir}`; Hermes needs
`${HERMES_SKILL_DIR}` (`H:agent/skill_preprocessing.py:17`). The new AGENTS.md tells the agent to read
it with `skill_view`.

## What L4 must change because of L3

- `scripts/backup-check.sh` still checks OpenClaw: `.openclaw/openclaw.json`, `*.sqlite` integrity
  via `node:sqlite`, `.openclaw/logs`. Now: `.hermes/config.yaml`, every `*.db` under `.hermes` with
  `PRAGMA integrity_check` (Python), `.hermes/logs` and `.hermes/cache` absent. Its JSON prefix checks
  still hold (restore output only gained a trailing `"format":N`).
- `scripts/smoke.sh:319-320`, `scripts/first-conversation.sh` (`fc_job`, `fc_rows`, `fc_texts`,
  `fc_setup_done`) read OpenClaw's databases. Jobs are now in Hermes's store
  (`$HERMES_HOME/cron/jobs.json`, or `cronjob_manage list`); a migrated job's script is in
  `$HERMES_HOME/scripts/<job>.sh`.
- CI (`images.yml`): run `node bot/test_seed.mjs`,
  `python3 -m unittest bot/test_taoq_job.py bot/test_migrate_openclaw.py` and
  `bash bot/test_backup_restore.sh` (needs `python3`, `curl`, GNU `tar`; uses a stand-in `age` if the
  runner has none).
- Docs: backup format 2 (manifest `{format: 2, kind, created, agent: "hermes", hermes: <version>}`,
  output `"agent":"hermes","version":...` in place of `"openclaw"`), restore takes formats 1 and 2 and
  adds `"format"` to its line; the migration marker and what moves where (top of
  `bot/migrate-openclaw.py`).

## VERIFY-SPIKE points (could not be checked here: no OpenClaw image, no Hermes venv)

1. `migrate-openclaw.py: read_openclaw_jobs()`: table `cron_jobs(name, enabled, job_json)` in
   `~/.openclaw/state/openclaw.sqlite` (our own tests read it so; not seen in a real format-1 backup).
   Fallback: the job lines in `MEMORY.md`.
2. `openclaw_session_messages()`: the table layout of
   `~/.openclaw/agents/main/agent/openclaw-agent.sqlite` is unknown. It looks for one table with role,
   text and session columns; else old chats are skipped (J2).
3. `hermes_job_store()`: `cron.jobs.create_job` / `list_jobs` importable from `/opt/hermes` on the
   Hermes venv (croniter present). Fallback: scripts written, jobs listed for the agent to make.
4. `migrated_job_deliver()`: a job made outside a chat has no origin; `deliver: origin` then goes to
   a home channel (Telegram's) or nowhere. The memory entry asks the agent to make each job again from
   the user's chat (a few model calls, once). If the spike finds a way to address the Webapp chat, put
   it here and drop that entry.
5. `backup.sh`: `/etc/hermes/image-provenance.json` `version` reading `1.0.4`. (Browser profiles
   are now left out whole, as Hermes's own backup does, so their path no longer matters.)
6. That a `write_file` into `~/.hermes/scripts/` is allowed (AGENTS.md step 1); else the agent can use
   `terminal`. That a no-agent job made from the Webapp delivers into that chat (§9 table).

## Where L3 differs from DESIGN.md (for Gemini)

1. **§6.4 step 3: daily notes are not appended into `MEMORY.md`.** Hermes's memory files are lists of
   entries with hard size limits (MEMORY 2200, USER 1375 characters,
   `H:hermes_cli/config_defaults.py:1262-1263`; an entry larger than the limit makes the memory tool
   refuse to rewrite the file, `H:tools/memory_tool_store.py:722-731`). The migrator turns the old
   `USER.md`/`MEMORY.md` into entries that fit, keeps the full old files in `~/workspace/old-notes/`,
   leaves `memory/*.md` where they are, and adds short entries saying where everything is.
2. **Seeded `USER.md` is in Hermes's entry format** (entries separated by a line holding only `§`),
   not "same text": a Markdown heading would become one memory entry in every prompt.
3. **BOOTSTRAP "Finish" writes through the `memory` tool** (targets `user` / `memory`), not by editing
   files, because Hermes owns those files.
4. **§6.4 step 4 "one line telling the agent the old notes are there"** is a memory entry, not a line
   in the new `AGENTS.md` (keeps the seed template fixed, so its hash logic stays simple).
5. **Agent-made OpenClaw skills (`~/workspace/skills/`)**: §6.4 lists them as input but says nothing
   about them. They stay where they are; a memory entry asks the agent to re-save any it still uses
   with `skill_manage` (so they go through Hermes's guard and ledger, not around it).
6. **An edited `BOOTSTRAP.md` is moved to old-notes** (its tool names no longer exist); an unedited
   one stays and the seed updates it.
7. **Migrated jobs' delivery** (VERIFY-SPIKE 4 above) and the one-time "make them again from the chat"
   entry: not in the design.
8. **restore.sh output gained `"format":N`** at the end (the controller does not parse it).
10. **§6.3 backup excludes were wrong in two ways** (found in review): `./.hermes/cache` holds user
   media (`cache/{images,audio,videos,documents,screenshots,citations,generated}`,
   `H:hermes_cli/backup.py:118-121`), now kept; and walking every `*.db` entered browser profiles,
   whose Chromium databases are exclusively locked, so the hot copy could hang. backup.sh now follows
   Hermes's own backup rules inside `~/.hermes` (browser profiles, backups, checkpoints, models,
   runtimes, installs, tools, telemetry, credential caches and runtime pid/state files left out),
   copies every SQLite file it keeps with a per-database time budget and a hard limit, and fails with
   a JSON error rather than hang. The bot's own browser profile (`.hermes/browser-profile`, see the
   interface above) is still backed up, as plain files and never through SQLite's API, so logins
   survive a recreate (T6). Hot backups copy Chromium's files as they are, like OpenClaw's did.
11. **Migrator crash safety:** changes to OpenClaw's files (moves, removals, the archive) happen only
   after the marker; a run cut short before it is re-run and writes the same Hermes files. A crash
   after the marker can leave some OpenClaw workspace files unmoved (harmless).
9. AGENTS.md drops "which reads text and images" about the default model: `MODEL_INPUT` defaults to
   `text` (`C:fleet/config.py:38`) and §10 item 2 sets `supports_vision` from it.
