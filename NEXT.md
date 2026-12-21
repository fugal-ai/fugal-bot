# What a functional competitor still needs after stage 0

## Next for the switch to Hermes

The agent is now Hermes Agent v1.0.4 (`UPSTREAM.md`). What is left before and
after the switch reaches users:

1. **Room rehearsal.** Run the whole test suite (`scripts/smoke.sh`,
   `scripts/hosted-test.sh`, including the move from OpenClaw) in one
   Cathedral test room, then a short run with the real model. Record the
   numbers in `docs/CATHEDRAL.md` ("Measured in rooms"): image size, pull and
   start times, memory against `BOT_MEM_LIMIT`, backup and migration times,
   and the tokens one self-learning review sends.
2. **Things only that run can show:** the Webapp opens with no second
   sign-in behind the proxy; Hermes runs as uid 1000 without its s6 init
   under gVisor; its bundled Chromium starts on the bot's screen; `ddgs`
   search works from a room; the Managed Scope locks win over the user
   config; idle outbound traffic is the model only; `max_tokens` reaches the
   model; a no-agent job's output reaches the web chat; the migrator on a
   real format-1 backup.
3. **Release and rollout.** Signed images from the `images` workflow, then
   one internal bot, then beta bots one at a time through the controller's
   normal recreate, each with its pre-switch OpenClaw backup kept
   (`docs/CATHEDRAL.md`, "Moving a bot from OpenClaw to Hermes"). Tell beta
   users first that anything done on Hermes is lost if their bot is rolled
   back.
4. **Site copy.** A separate pull request in `fugal-web`: the Bot docs page
   and the Privacy, Terms and FAQ bot sections say which agent runs and what
   changed. It waits for the owner's yes on the legal text.
5. **Retire the rollback shelf.** Once the switch is called done, remove the
   last OpenClaw bundle and image from the controller's shelf.
6. **Next upgrade: one-click connectors from a reviewed list.** At launch the
   bot runs no MCP server: `/etc/hermes/config.yaml` pins `mcp_servers` to an
   empty list (Hermes then loads none from any config file and drops the key
   from its own saves), the renderer removes `mcp_servers` from the bot's
   config at every start, and the proxy refuses the Webapp's MCP and raw
   config writes (`SECURITY-NOTES.md`). The upgrade is a short, reviewed list,
   starting with GitHub, Notion and Google: each entry a pinned server or a
   remote endpoint with its OAuth scopes written down, put into that Managed
   Scope list per bot by config (the controller), never fetched from a
   marketplace.

## Must-haves

Must-have list (from the product brief) against what this package does today.
Sizes: S = under a day, M = a few days, L = a week or more.

| Must-have | Stage 0 status | Plan | Size |
|---|---|---|---|
| Named persistent bots with memory | One bot per compose app. Hermes keeps memory files and sessions across restarts and learns skills from use (self-learning on). The name and emoji come from `.env` into the starter files; with `SEED_WORKSPACE=1` a new bot starts with house rules and a first-conversation script (`bot/seed/`) | Run one compose app (one sealed VM) per bot; a front door maps users to bots. Run the first conversation with a real model on Hermes and tune the script | M |
| Persistent Linux computer, viewable and takeable | Done for one bot: shell, files, Chromium on a desktop, noVNC behind the password | Clipboard and file upload/download in the desktop page; resize; audio not needed | S |
| Web chat + a phone channel | Web chat is Hermes's Webapp behind our gate, one sign-in. Telegram for allowlisted users only; the stand-in Bot API test is written, result pending Step 4 | Test with a real token; add a short "connect Telegram" page | S |
| Routines: schedules and event triggers | Hermes schedules. The bot's watches and daily reports are no-agent jobs (no model call); other schedules need a tool-capable model | Surface run results in the chat; test with the hosted model | S |
| Tool access: MCP and API connectors | Hermes supports MCP servers by config; none configured; the Webapp's MCP pages, installs and remote connectors are blocked at the proxy | Curated, reviewed one-click list (GitHub, Notion, Google first) added by config, not marketplace; see "Next" item 6 | M |
| Approvals for consequential actions | Hermes has shell approvals (`EXEC_MODE=ask`); off by default here. The seeded house rules tell the agent to ask before messages to others, posts, purchases and deletions: an instruction to the model, not an enforced gate | Default to `ask` for public demos; enforced approvals for outbound messages and purchases | M |
| Secrets path the model never sees | Done for the model key only: it lives in the `modelproxy` service, which adds it to each request; the agent has a placeholder (checked by the smoke test). Not done: the Telegram token is still in the agent container's environment; per-site logins | Give the Telegram token the same treatment; per-site logins via a vault and a "secure form" that fills the browser without the model seeing values | L |
| Model endpoint setting + usage metering | Endpoint setting done (`MODEL_*`). The model proxy counts tokens per UTC day and in total and enforces hard caps in tokens or dollars (`BUDGET_*`); when a cap is reached the user is told why and the next message works as soon as it is raised (`docs/MODELPROXY.md`). For many bots on one upstream account the same program runs as a central gateway. No usage page yet | A usage page behind the password gate; billing | S |

Also missing for a hosted product: accounts and a front door (many bots, one
login), abuse handling, and terms. Backups have their two halves in the bot
(`bot/backup.sh`, `bot/restore.sh`: encrypted to a per-bot public key,
uploaded to a presigned URL); the part that decides when, creates the URLs,
holds the private keys and prunes old objects belongs to whoever operates the
bots and is not in this repository.

## Known limits

- **The first conversation on Hermes** has run only with the scripted test
  model. A real model has not run the rewritten `AGENTS.md` and
  `BOOTSTRAP.md` yet: the conversation to try and what success looks like
  are in `docs/TAOQ.md`.
- **Self-learning cost.** Each background review replays the conversation on
  the main model, up to 40,000 input tokens, and spends the bot's daily
  allowance. How often it fires on real use, and whether cached input is
  billed lower on our model path, is not measured yet.
- **Branding is configuration only.** The bot's name and tone are in its
  starter files; Hermes's own web chat keeps its own wording and look. A
  rebranded web chat would need patching Hermes's built files, which we
  chose not to do.
- **Old chats.** Moving a bot from OpenClaw carries memory, identity, files
  and schedules. Old chats are exported as files where that is simple;
  otherwise they start fresh.
- **Search.** `web_search` uses an unofficial DuckDuckGo library. It can
  break or be rate-limited when rooms share an outbound address; the agent
  then uses its browser.
- The model values in `.env.example` come from direct calls to Chutes, and
  `MODEL_INPUT=text,image` has not been tried with a real image model.
- Backups were measured on small new bots with the earlier agent. Time and
  scratch space for a bot with months of history and a large browser profile
  are unknown; a hot backup needs about twice the data's size in
  `BACKUP_TMPDIR`.
- A hot backup copies the browser's own databases while the browser may be
  writing them. Cookies restored from a hot backup can therefore be stale or,
  rarely, unreadable; a cold backup is the clean one.
- Nothing rotates or deletes old backups here, and nothing checks a backup by
  restoring it on a schedule.
- The hosted set of files' named tunnel service has never been started from
  `compose.hosted.yaml`: it needs a real Cloudflare token.
- Start time and image size in a room are measured in the rehearsal
  (`docs/CATHEDRAL.md`). The Hermes image is about 1.2 GB compressed before
  our desktop layer.
- If the allowance warning in the house rules is to work with a central
  gateway, the bot needs a way to read its remaining allowance: the in-room
  model proxy's `/usage` shows a limit only when the cap is set locally.

Model proxy, known limits (details in `docs/MODELPROXY.md` and
`SECURITY-NOTES.md`):

- The exhausted-allowance reply (HTTP 400) was chosen by measurement against
  the earlier agent. The last step of `scripts/smoke.sh` checks that Hermes
  answers the next message after the cap is lifted. What Telegram shows for a
  refused message has not been looked at.
- In the all-host-network layout every local process can call the model
  proxy on `127.0.0.1:9001`.
- The gateway role has unit tests and a Docker chain test with the scripted
  model. It has not run behind a public reverse proxy or under load.

## Open questions for the sealed stage

1. Disk key and migration: dstack's local key provider cannot move a disk to
   another host; KMS mode ties release to the compose hash and host device.
   Who runs the KMS for independent hosts, and is "restore from an encrypted
   app-level backup" the migration story?
2. Does a desktop + Chromium + Hermes fit a 2 vCPU / 4 GB TD comfortably?
   Needs measuring under load inside a TD.
3. How does a user verify the bot they talk to is the sealed one (attested
   TLS evidence in the browser, a verifier page)?
4. How do the model key and per-site logins enter the box so the host cannot
   read them, and the agent cannot either? (The agent half is solved for the
   model key by the model proxy; with a central gateway the box holds only a
   per-bot token, which the host can still read.)
5. Egress policy: who decides the allowlist for "what the user's tasks need",
   and how is it changed without the host seeing the traffic?
6. Private inference: Chutes' TEE models publish attestation evidence but no
   finished client verifier; do we verify per request ourselves?
7. The quick tunnel ends TLS at Cloudflare; for hosts without an inbound
   address (e.g. sandbox rooms), what replaces it inside the seal?
