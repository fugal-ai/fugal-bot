# Fugal Bot

An AI agent with its own Linux computer, packaged as one Docker Compose app.
You chat with it in a web page (or Telegram); it works in its own shell, files
and Chromium browser, and you can watch and take over its desktop in a tab.
It uses any OpenAI-compatible model endpoint, and its memory survives restarts.

This is **stage 0, a test version**. It runs on an ordinary host, and whoever
controls that host can read everything in it. Read "What is private today"
below before you put anything sensitive in it.

The agent is [Hermes Agent](https://github.com/NousResearch/hermes-agent)
(MIT, Nous Research), pinned to release v1.0.4 by image digest, with its skill
hub, installs, update checks and telemetry switched off and its self-learning
on. Earlier releases ran OpenClaw; an existing bot moves over by itself at its
first start on this release (`docs/CATHEDRAL.md`, "Moving a bot from OpenClaw
to Hermes"). Details: `UPSTREAM.md`, `SECURITY-NOTES.md`.

## Quickstart

Needs Docker with the compose plugin, about 3 GB of free RAM, and an x86-64
machine (only amd64 is tested).

```bash
cp .env.example .env
# edit .env: ACCESS_PASSWORD, and MODEL_BASE_URL / MODEL_NAME / MODEL_API_KEY
docker compose up -d --build
```

The first build downloads the upstream image and Chromium (several minutes).
When `docker compose ps` shows the services healthy, open
**http://127.0.0.1:8080/** and enter the access password.

- `/` is the web chat: Hermes's Webapp, with your chats and Hermes's own
  pages for schedules, skills and settings. You sign in once, at the access
  password; the Webapp does not ask again (`SECURITY-NOTES.md`, "The sign-in
  token").
- `/desktop/` is the bot's screen: a terminal, and Chromium when the agent
  browses. Click and type to take over; you and the agent share it. (On
  fugalai.com the Bot page switches between the two with its own
  **Chat | Desktop** toggle.)
- `/v1/chat/completions` is the agent's OpenAI-compatible API, behind the
  same password (`ENABLE_OPENAI_API=false` switches it off).
- `/_gate/logout` logs out.

The agent can only use its computer with a model that supports tool calls.
Small local models often cannot (Ollama rejects tool requests for `gemma3:4b`
and `deepseek-r1:8b`); for those set `MODEL_SUPPORTS_TOOLS=false` and the bot
will only chat.

## Use a Bittensor inference endpoint (Chutes)

Chutes (Bittensor subnet 64) serves open models through an OpenAI-compatible
API. Create a key at https://chutes.ai/app/settings/api-keys, then in `.env`:

```
MODEL_BASE_URL=https://llm.chutes.ai/v1
MODEL_API_KEY=<your Chutes key>
MODEL_NAME=deepseek-ai/DeepSeek-V4-Flash-0731-TEE
MODEL_SUPPORTS_TOOLS=true
MODEL_INPUT=text
MODEL_CONTEXT_WINDOW=64000
MODEL_MAX_TOKENS=4096
```

and `docker compose up -d`. The current list, with prices and a
`confidential_compute` flag, is at `https://llm.chutes.ai/v1/models`; any
entry whose `supported_features` include `tools` should work. It is paid per
token, and every agent turn sends the whole conversation plus the agent's
system prompt, so a turn can cost tens of thousands of input tokens.

Three models were measured on 2026-11-22 with direct calls to Chutes (small
samples, one evening; not yet through the whole bot):

| Use | `MODEL_NAME` | Notes |
|---|---|---|
| Default | `deepseek-ai/DeepSeek-V4-Flash-0731-TEE` | Text only. By far the fastest (a tool call back in about 1.4 s); 21 of 22 tool calls right; does not think unless asked. |
| If the default fails | `zai-org/GLM-5.1-TEE` | Text only. No tool failure seen; about twice the price per turn. Nothing switches to it automatically: change `MODEL_NAME`. |
| When the bot must read images | `moonshotai/Kimi-K2.6-TEE` | `MODEL_INPUT=text,image`. Turn its thinking off with `MODEL_EXTRA_BODY={"chat_template_kwargs":{"enable_thinking":false}}`, or a tool call takes 5 to 40 s instead of about 2 s. |

The two text-only models answer HTTP 400 to a request with an image in it, so
keep `MODEL_INPUT=text` for them.

Any other OpenAI-compatible endpoint works the same way: change the `MODEL_*`
lines and restart. For example Engy (`https://api.engy.ai/v1`), gm
(`https://api.saygm.com/v1`), vLLM, LiteLLM, OpenRouter or a local Ollama.

## Model key, usage and budget

The agent never holds the model API key. `MODEL_BASE_URL` and `MODEL_API_KEY`
go only to a small separate service, `modelproxy`; the agent container is
configured with that service's internal address and a placeholder key. The
model proxy puts the real key on each request, passes the reply back as it
arrives (streaming and tool calls included), and forwards nothing but
inference calls (`/v1/chat/completions`, `/v1/completions`, `/v1/responses`,
`/v1/embeddings`, `/v1/models`). It has no published port and is not behind
the public proxy. What this does and does not protect: `SECURITY-NOTES.md`.

It also counts the prompt and completion tokens of every call, per UTC day
and in total, in `modelproxy/usage.json` in the data volume (it survives
restarts). To read the counters:

```bash
docker compose exec modelproxy python3 -I -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:9001/usage').read().decode())"
```

Optional hard caps in `.env`: `BUDGET_TOKENS_PER_DAY`, `BUDGET_TOKENS_TOTAL`,
`BUDGET_USD_PER_DAY` and `BUDGET_USD_TOTAL` (these two need `BUDGET_PRICES`,
a price table per model, optionally with a cached-input price as a third number), and `BUDGET_REQUESTS_PER_MINUTE`. Once a cap is
reached the model proxy refuses further model calls, and instead of an answer
the bot tells you why in the model proxy's words: "The free allowance for today
is used up and it comes back at midnight UTC To keep going now add your own
model key in Settings on the Fugal Bot page" (for a total cap: "The free
allowance for this bot is used up To keep going add your own model key in
Settings on the Fugal Bot page"; the texts carry no punctuation, which an
earlier web chat escaped). That lasts until the day ends (daily caps)
or you raise the cap and run `docker compose up -d`; the next message is then
answered at once. A cap is checked before each call, so the last call can
overshoot it by its own size. If an endpoint reports no token usage, the
model proxy counts a rough estimate and marks it (`estimated_requests`).

The refusal is an HTTP 400 on purpose: with the earlier agent the usual
`insufficient_quota` forms (429, 402) switched the model provider off for ten
minutes, also after the cap was raised. The smoke test checks that Hermes
answers the very next message once the cap is lifted (passed in a Cathedral room). The measurements, the other forms
(`MODELPROXY_EXHAUSTED_REPLY`) and the proxy's second role, a central gateway
for many bots with per-bot tokens and allowances, are in `docs/MODELPROXY.md`.

## Model settings: speed and cost

Set in `.env`, applied by the config renderer (`bot/render-config.py`) at
every start. The model is one named provider in Hermes's config, pointed at
the model proxy:

- `MODEL_NAME`, `MODEL_CONTEXT_WINDOW`: the model and its window.
- `MODEL_MAX_TOKENS`: the most tokens one answer may have. Hermes has no
  setting for it, so it is sent as a request field (`max_tokens`); it stops
  runaway answers.
- `MODEL_INPUT` (`text`, or `text,image`): what the model accepts. It is set
  explicitly, because Hermes's built-in catalog may call a text-only model
  image-capable.
- `MODEL_SUPPORTS_TOOLS`, `MODEL_REASONING`: what the model can do.
- `MODEL_EXTRA_BODY`: JSON fields added to every model request, for example
  the switch that turns a model's "thinking" off. Hermes sends them itself,
  so nothing else has to rewrite requests.
- `TOOLS_DENY`: extra Hermes toolsets to leave out (comma-separated). The
  toolsets that cannot work here (computer use, speech, image and video
  generation, kanban, connectors) are always off, which also keeps their
  descriptions out of every request.
- `ACTIVITY_RECAP=off`: chat titles are taken from your first message instead
  of one short model call per new chat.
- `TZ` (an IANA name; the controller passes the owner's browser zone) is
  also Hermes's time zone, so schedules read times in it.
- `BACKGROUND_MODEL_USE` and `UI_ACCENT_COLOR` are ignored since the switch
  to Hermes; its web chat has theme presets only. Hermes makes no model call
  on a timer of its own. It does make model calls that follow your turns: the
  background review (self-learning, about every 10 turns or tool steps,
  capped at 40,000 input tokens) and chat titles. Both spend the same
  allowance. Scheduled watches and briefings are scripts and make none.

Broken tool calls: now and then a streamed answer from a model turns into
garbage part way, and a tool call's arguments are then not valid JSON (seen
with DeepSeek-V4-Flash on Chutes, 2026-11-23). Both model proxies check every
answer to a request that offers tools and, if its tool call is broken, send
the same request again before anything reaches the agent (at most twice;
counted in `/usage` and `/admin/usage` as `malformed_*`, the thrown-away
attempts as `discarded_*`, never billed to the bot): see "Broken tool calls"
in docs/MODELPROXY.md. Short turns remain the other defence: AGENTS.md sends
chain questions to `taoq` (also when the user names a site such as
taostats.io, which shows automated browsers a bot check), and tells the agent
to stop after a few fruitless steps and say what went wrong.

## Self-learning

Hermes learns from use, and this is on. It keeps memory files
(`~/.hermes/memories/MEMORY.md` and `USER.md`) and can write its own skills
(`~/.hermes/skills/`) when a procedure worked. After some of your turns it
reviews the conversation in the background to decide what to save. That
review uses the same model and the same allowance as your chats, at most
40,000 input tokens per review, and never runs for a schedule. Skills it
writes are scanned and recorded in a change ledger, so a change can be rolled
back. Skills from Hermes's hub or from anywhere else cannot be installed. The
house rules tell it never to save secrets. Details: `SECURITY-NOTES.md`,
"Self-learning".

## Name, look and first conversation

Branding is by configuration only: the bot's name, emoji and tone are in its
starter files. Hermes's own web chat is not patched, except for one style rule
added at build time that hides two sidebar entries (`UPSTREAM.md`, "What we add").

All optional; leave them unset and the bot behaves as before.

- `BOT_DISPLAY_NAME`, `BOT_EMOJI`: the bot's name and emoji, written into its
  `SOUL.md`.
- `SEED_WORKSPACE=1`: at start, starter files are written where they are
  missing, and kept current: a file is replaced by a newer image's version
  only while its content is still exactly what an image wrote (the SHA-256
  recorded in `~/.hermes/fugal-seed.json` when it was written, or any earlier
  template in `bot/seed-history.json` rendered with this bot's name, emoji
  and address). A file the user or the agent changed in any way is never
  touched again. When a template changes, add the version being replaced to
  `bot/seed-history.json` (`node bot/test_seed.mjs` tests the rules).
  - `~/.hermes/SOUL.md`: the name and emoji, and two lines on tone.
  - `~/.hermes/memories/USER.md`: what is known about the user (the public
    address below). `MEMORY.md` next to it is created empty; Hermes owns it.
  - `~/workspace/AGENTS.md`: house rules. Ask before sending a message to
    anyone else, posting, buying, deleting or anything that cannot be undone;
    never ask for or store wallet secrets; spend few model calls (page text
    before screenshots, batch work, few tool calls per message, stop after a
    tool fails twice); say when the daily allowance is nearly used; for any
    Bittensor chain question run `taoq`, never install packages or write
    RPC code; save a skill when a procedure worked, never a secret.
  - `~/workspace/BOOTSTRAP.md`, in a brand-new data directory only: the first
    conversation. The bot says who it is, that it will never ask for a seed
    phrase or private key and only reads public chain data, and offers a
    daily briefing for the owner's wallet (stake, what changed on its subnets,
    the day's Bittensor news, from `taoq briefing`), then a subnet watch, a
    hotkey watch or research. For each job it runs `taoq` once and shows the
    result, sets the job up as a schedule (see "Schedules" below), writes what
    it learned to its memory and deletes `BOOTSTRAP.md`, which ends the first
    run: the file is not written again at later starts or after a restore.
- The Bittensor reference (in the image, `bot/skills/bittensor/`: a primer on
  how the network works, a glossary, a map of sources) is a read-only skill
  in `/opt/fugal-bot/skills`. Only its name and one-line description are in
  every request; the agent loads it (`skill_view`) when a question needs it.
  It changes with the image, not with the workspace.
- `taoq` (in the image, on `PATH`): read-only Bittensor reports for those
  jobs (stake, subnet, hotkey, the week, a subnet brief), JSON or `--text`.
  No wallet, no keys; public finney endpoints. Units, checks and the
  real-model test to run: `docs/TAOQ.md`.
- `OWNER_WALLET_SS58`: the owner's public Bittensor address, written into
  those files so the bot can report on it without asking. Public data.

The templates are in `bot/seed/`. They are short on purpose: `SOUL.md`,
`AGENTS.md` and the memory files go to the model with every request, so each
line costs input tokens for the life of the bot. These rules are
instructions to a model, not controls: Hermes enforces approval only for
shell commands (`EXEC_MODE=ask`), not for messages, posts or purchases made
in the browser.

## Run it on a rented machine

**With a public address and a DNS name** (any Linux server with Docker):

```
BIND_ADDRESS=0.0.0.0
PORT=443
PUBLIC_HOSTNAME=bot.example.com
ACCESS_PASSWORD=<at least 12 characters, long and random>
```

`docker compose up -d --build`. Caddy gets a Let's Encrypt certificate by
itself, using the TLS-ALPN challenge on port 443 only. The proxy refuses to
start on a non-loopback address without a password of 12 or more characters,
and refuses plain HTTP there unless `ALLOW_PUBLIC_HTTP=yes`.

**Without any inbound address** (a sandbox or a machine behind NAT): keep
`BIND_ADDRESS=127.0.0.1` and turn on the tunnel profile:

```bash
docker compose --profile tunnel up -d --build
docker compose logs tunnel-url        # prints https://<random>.trycloudflare.com
```

This starts a Cloudflare quick tunnel (no account needed) that dials out and
publishes the proxy at a random `trycloudflare.com` URL. The URL is also
written to `TUNNEL_URL.txt` in the data directory, and a new URL is issued
whenever the tunnel restarts. The tunnel will not start unless
`ACCESS_PASSWORD` has 12 or more characters. Cloudflare terminates TLS and can
see the traffic.

**Keep the data in a host directory** (for example a sandbox's persistent
disk) instead of a Docker volume:

```
DATA_DIR=/workspace/fugal-bot-data      # must exist: mkdir -p it first
COMPOSE_FILE=compose.yaml:compose.datadir.yaml
```

The stack runs under a plain `dockerd`, including Docker-in-Docker; it needs no
systemd and no privileged containers. It is limited to about 2.8 GB of RAM
(`BOT_MEM_LIMIT`, `BOT_CPUS`). The bot's container needs most of that when
its browser is busy: in a sandbox room it used 1.65 GB idle and peaked at
3.33 GB under a 4 GB limit, so give it 4 GB where you can.

**Hosts where containers get no NAT** (for example Cathedral confidential
sandboxes, where Docker runs with `--bridge=none --iptables=false`): add
`compose.cathedral.yaml`, which puts every service on the host network and
wires them over `127.0.0.1`. Step-by-step: `docs/CATHEDRAL.md`.

**Run for somebody else, inside a site's page** (hosted mode): a third file,
`compose.hosted.yaml`, gives the bot a fixed hostname through a Cloudflare
named tunnel and replaces the password by a one-time sign-in token that the
site posts into a frame (`GATE_SSO=on`). A bot you run for yourself does not
need it. `docs/CATHEDRAL.md`, "Hosted mode"; limits in `SECURITY-NOTES.md`.

**First start takes a while**: building the bot image downloads the Hermes
image (about 1.2 GB compressed) and the desktop packages, typically several
minutes on a fresh machine; later starts reuse the image. To skip building,
set `BOT_IMAGE`, `MODELPROXY_IMAGE`, `GATE_IMAGE` and `PROXY_IMAGE` to
published, digest-pinned images and run `docker compose pull` then
`docker compose up -d --no-build`. The `images` workflow publishes them to
`ghcr.io/fugal-ai` (`fugal-bot`, `fugal-bot-modelproxy`, `fugal-bot-gate`,
`fugal-bot-proxy`); the four lines with their digests are in the summary of
each workflow run and in `images.env` inside `fugal-bot-room-<version>.tgz`,
which is attached to each release and to each run.

## Login page

The login page shows the name, one sentence about the bot and the password
field. Three optional lines appear only when set in `.env`: `HOST_LABEL`
(where it runs), `MODEL_LABEL` (which model; nothing about the model is shown
otherwise) and `REPO_URL` (a link to the source). Values are HTML-escaped; the
page loads no external assets.

## Telegram

1. Create a bot with @BotFather and copy its token.
2. In `.env`: `TELEGRAM_BOT_TOKEN=<token>` and
   `TELEGRAM_ALLOWED_USER_IDS=<your numeric Telegram user id>`.
3. `docker compose up -d`.
4. Send the bot a direct message.

Only the numeric ids in `TELEGRAM_ALLOWED_USER_IDS` may talk to the bot;
everyone else gets no answer and no pairing code. Those users can also make
schedules from Telegram, as from the web chat. It uses long polling, so it
needs no webhook and no extra port. `scripts/hosted-test.sh` checks a
schedule asked for through a stand-in Bot API.

## Schedules and approvals (built into Hermes)

- **Schedules**: ask in chat ("every weekday at 8:00, summarise the front
  page of example.com for me") or use the schedules page. Results arrive in
  the chat or on Telegram. Needs a tool-capable model.
- **Watches cost no model call to make.** The bot's own watches and daily
  reports are Hermes "no-agent" jobs: a one-line script in `~/.hermes/scripts/`
  runs `taoq` on schedule; when nothing changed it prints nothing and nothing
  is sent. A report goes to the owner's Telegram chat as it is when Telegram is
  connected (no model call), else into the web chat's "Bot Chat" (one short
  turn per report). Only the weekly research brief runs the model.
- **Approvals**: `EXEC_MODE=ask` makes the agent ask before shell commands;
  you approve in the web chat. The default, `full`, runs commands without
  asking. Commands that would widen the agent's own powers (installing
  skills or plugins, updating Hermes, changing its config from the shell)
  are refused in every mode.

## What is private today

- **Not private from the host.** Conversations, memory, files, browser logins,
  the model key and the access password are all readable by whoever runs the
  machine (the model proxy keeps the key from the agent, not from the host).
  Disks are not encrypted by this package.
- **Not private from the model provider.** Every prompt, tool result and page
  the agent reads goes to `MODEL_BASE_URL`. Chutes' `-TEE` models are
  advertised as running in confidential VMs; this package does not verify that.
- **Not private from Telegram** (if enabled) or **Cloudflare** (if the tunnel
  is on).
- **Is** protected by one access password on every page, the desktop and the
  API, with rate-limited logins, a single published port, and containers
  without root or Linux capabilities. The agent cannot read the model API key
  (a separate container holds it), but it can read its Telegram token and
  reach the internet freely; see `SECURITY-NOTES.md`.

## Roadmap to sealed boxes

1. Run this same compose app inside an Intel TDX confidential VM (dstack), one VM per bot.
2. Encrypt the data disk with a key released only to the attested VM.
3. Terminate TLS inside the VM and let users check attestation evidence for it.
4. Enter secrets only into the attested VM. (The model key is already out of the agent's reach, in the model proxy; the Telegram token is not yet.)
5. Allow outbound traffic only to the model endpoint, the chat platform and what the user's tasks need.

## Stop, data, wipe

- Stop: `docker compose down` (data kept). Start: `docker compose up -d`.
- Data: one Docker volume, `fugal-bot_botdata` (`<BOT_NAME>_botdata`), or
  `DATA_DIR`. `home/` is the bot's home (`~/workspace`; `~/.hermes` holds
  Hermes's config, sessions, memory, skills and schedules; the browser
  profile is in the home too); `proxy/` holds the TLS certificate and the
  proxy's copy of the sign-in token; `hermes-auth/` the bot's copy;
  `modelproxy/` the token counters; `TUNNEL_URL.txt` the tunnel address.
- Wipe everything: `docker compose down -v` (named volume), or delete
  `DATA_DIR`'s contents.
- Back up: see the next section.

## Back up and restore

`bot/backup.sh` makes one archive of the bot's home directory, encrypts it
with [age](https://age-encryption.org) to the public key in
`BACKUP_AGE_RECIPIENT`, and uploads it with one HTTP PUT to a presigned URL
(S3, R2 or anything else that accepts one). Nothing runs on a timer: you, or
the service that operates the bot, start each backup. The bot only ever holds
the public key, so it can make backups and cannot read them.

```bash
age-keygen -o bot-backup.key          # keep this file somewhere else; it prints the public key
# .env: BACKUP_AGE_RECIPIENT=age1...   then: docker compose up -d

# while the bot runs ("hot"): the URL goes in on standard input
echo "$PRESIGNED_PUT_URL" | docker compose exec -T bot /opt/fugal-bot/backup.sh hot
# with the bot stopped ("cold")
docker compose stop bot
echo "$PRESIGNED_PUT_URL" | docker compose run --rm --no-deps -T --entrypoint /opt/fugal-bot/backup.sh bot cold
```

It prints one line of JSON, for example
`{"ok":true,"kind":"hot","format":2,"bytes":467817,"sha256":"64b7...","seconds":13.368,"agent":"hermes","version":"1.0.4"}`
(size and SHA-256 of the encrypted object), or `{"ok":false,"error":"..."}`
and a non-zero exit status. The URL is never printed or put on a command
line.

- **Hot** copies each of Hermes's SQLite databases with SQLite's own backup
  call (a consistent copy, not one taken mid-write) and the rest of the home
  directory as plain files.
- **Cold** is a plain tar of the home directory. It refuses to run while the
  agent answers.
- **In a backup**: conversations, memory, skills, schedules, the workspace,
  Hermes's config, and the browser profile with its cookies and logins.
- **Left out**: browser caches, `~/.cache`, `~/.npm`, Hermes's caches, logs
  and lock files, the VNC password (made again at start). Never in one,
  because they are outside the bot's home: the sign-in token (made again by
  `volume-init`), the model proxy's usage counters (`modelproxy/`; a restored
  bot counts from zero, which matters if you use `BUDGET_TOKENS_TOTAL` or
  `BUDGET_USD_TOTAL`), the proxy's TLS state, `TUNNEL_URL.txt`, and `.env`.
- **Formats**: this release writes format 2. `restore.sh` also accepts
  format 1, a backup of an earlier OpenClaw release; that bot's memory,
  identity and schedules are moved to Hermes at its next start
  (`docs/CATHEDRAL.md`, "Moving a bot from OpenClaw to Hermes"). The earlier
  releases cannot read format 2.

Backup times for Hermes are measured in the room rehearsal; with the earlier
agent, new bots of about 14 MB took 6 to 13 s hot, 0.15 s cold and 0.2 to
0.4 s to restore.

To restore, start from an empty data directory (a new volume, or `--force` to
replace what is there), with the bot stopped:

```bash
docker compose up volume-init          # a new, empty volume
echo "$PRESIGNED_GET_URL" | docker compose run --rm --no-deps -T \
  -v "$PWD/bot-backup.key:/run/backup.key:ro" \
  --entrypoint /opt/fugal-bot/restore.sh bot /run/backup.key
docker compose up -d
```

The key file must be readable by uid 1000, the bot's user. `restore.sh`
downloads, decrypts and checks the archive before it touches the
data directory, then unpacks it and prints one line of JSON. At the next
start the bot has its conversations and files back, and the first-run script
does not run again. The key file is needed for that one command only.

A hosted bot (`compose.hosted.yaml`) has the same two scripts as one-shot
services, `docker compose run --rm -T backup` and `docker compose run --rm -T
restore`; `docs/CATHEDRAL.md`, "Controller contract", lists every command
with its input, output and exit status.

## Smoke test

**Status for the Hermes release:** both scripts ran in Cathedral rooms on
2026-12-21 (`docs/CATHEDRAL.md`). `smoke.sh` passed every check in its final run; `hosted-test.sh`
has one open failure (a message sent from the framed web chat after a reload
with stale cookies never reached the agent, in one of two runs). Check names
that start with `D18 <item>:` (and `D8` for the refused installs) belong to the
release tests, the checks that must pass before a release.

`scripts/smoke.sh [--fresh] [--keep]` builds and runs a separate copy (project
`fugal-bot-smoke`, port 18080, its own volume) and checks, through the proxy:
the login gate, the web UI, a model reply, a shell command, file and browser
page made by the agent, then drives the real web chat in headless Chromium
(no second sign-in, also with a stale Hermes cookie; no setup wizard; a
request from another origin refused; a message typed in the page and its
reply; the desktop page connecting), then restarts and checks that the file, the
conversation and the token counters are still there. In between it restarts
the gate and the proxy once in hosted mode (`GATE_SSO=on`, a throwaway
password) and repeats the chat and desktop checks the way a hosted bot is
used: signed in by a one-time token, in a frame on the page of another origin
of the same site, over HTTPS; it also checks who may frame the bot, what a
sibling host can do with the cookie, and sign-out (`SMOKE_SSO=0` skips this
part). It also checks the model
proxy: that its counters go up, that the model API key cannot be found in the
agent container (environment, `/proc`, files, data directory), that it is not
reachable from outside, and last that a very low budget makes it refuse, that
the user is told why, and that the next message is answered once the budget
is raised. With the scripted model it also gives the bot a name, an emoji
and the starter files, and checks them: the files as seeded and
untouched by the agent after conversations and a restart, the extra request
field on every model call, and the lockdown: a hub skill install refused,
the Bittensor skill readable but not writable, an agent-made skill saved
under `~/.hermes/skills/`, no key in `~/.hermes/.env`, and no outbound
traffic but the model while idle. Last before the budget check, it takes an
encrypted hot backup to a throwaway local object store, checks that the object cannot be read without
the key, restores it into an empty volume, and takes and restores a cold
backup there.

By default the model is a test-only scripted one (`scripts/scripted-brain/`)
placed behind the model proxy like a real endpoint, so the run needs no paid
call, no real key and no local model. `SMOKE_BRAIN=configured` uses the model
from `.env` instead (a hosted model costs money; the computer-use checks are
skipped if that model cannot call tools). Secrets for a hosted model can be
supplied with `SMOKE_SECRETS_FILE=<env file>`. Unit tests (stdlib only):
`python3 -I modelproxy/test_modelproxy.py`, `python3 -I gate/test_gate.py`
and `python3 -I bot/tools/test_taoq.py`; `bot/tools/livecheck.py` checks
`taoq` against finney (network, `docs/TAOQ.md`). With the scripted model and
a new data directory both tests end with the first conversation
(`scripts/first-conversation.sh`): the greeting, a real `taoq` read in the
bot's shell (`SMOKE_TAOQ` / `HOSTED_TEST_TAOQ=fixture` for a recorded read
without network), the schedule in Hermes's job store and one forced run of
it, `BOOTSTRAP.md` deleted.
`scripts/gateway-chain-test.sh` runs the hosted arrangement the same way:
agent, the bot's model proxy, a second model proxy in gateway mode, the
scripted model (`docs/MODELPROXY.md`).

`scripts/hosted-test.sh` runs a hosted bot the way a site's controller does:
from a directory that holds only the three compose files of the room bundle
and a `.env`, with `GATE_SSO=on` and every service in one network namespace.
It signs in with a one-time token, chats through the bot's model proxy,
checks the web chat inside a frame on a stand-in for the site's page, the starter files, the desktop and who may frame the bot; then
it takes a hot backup, stops the bot, takes a cold backup through the
`backup` service, removes the stack and deletes the data directory, restores
through the `restore` service, starts again, and checks that a file and a
conversation from before the backup are back. It also tests the move from
OpenClaw: a bot started on the last OpenClaw image (`BOT_IMAGE_PREV`) has a
first conversation and a schedule, takes a backup, and is restored and
started on this release; its identity, memory and schedule must be there.
The named tunnel is not run
there (it needs a real Cloudflare token); its definition is checked with
`docker compose config`.

## Layout

```
compose.yaml           the bot: bot, modelproxy, gate, proxy, volume-init (+ tunnel profile)
compose.datadir.yaml   optional: data in a host directory (DATA_DIR)
compose.cathedral.yaml optional: every service on the host network (hosts without container NAT)
compose.hosted.yaml    optional, on top of the above: named tunnel (profile "hosted"),
                       backup and restore one-shots
bot/                   Hermes image + desktop, config renderer, Managed Scope
                       locks, starter files (seed/), backup.sh and restore.sh,
                       the OpenClaw migrator, the chain tool (tools/taoq.py)
modelproxy/            holds the model key, meters tokens, enforces the budget; also the
                       central gateway for many bots (one program, Python stdlib)
gate/                  password login with rate limiting, or sign-in by one-time token
                       from a site's page (Python stdlib)
proxy/                 Caddy: the one port, TLS, routes to chat and desktop
scripts/               smoke test, gateway chain test, hosted test and their test-only
                       scripted model
docs/                  CATHEDRAL.md (sandbox rooms), MODELPROXY.md (the model proxy's two roles),
                       TAOQ.md (the chain tool and the first conversation)
.github/workflows/     images.yml: CI publishes the four images to ghcr.io and packs the
                       room bundle (tags v*, manual)
UPSTREAM.md            pinned upstream, licences, what was changed
SECURITY-NOTES.md      what is disabled, what the agent can reach, gaps
NEXT.md                what is still missing; open questions
```

## Licence

MIT, see `LICENSE`. Hermes Agent (`upstream/HERMES-LICENSE`) and the other
components keep their own licences; see `UPSTREAM.md`.
