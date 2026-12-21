# Upstream and third-party components

Fugal Bot is a thin packaging layer. It contains no upstream source code; it
pins upstream images by digest and adds configuration and small scripts.

## Hermes Agent (the agent)

| | |
|---|---|
| Project | Hermes Agent, https://github.com/NousResearch/hermes-agent |
| Licence | MIT, "Copyright (c) 2025 Nous Research" (full text: `upstream/HERMES-LICENSE`, copied unchanged from the release) |
| Release | `v1.0.4` (stable tag; the same commit also carries `rc.5-v1.0.4` and `canary.20261214T150348Z-v1.0.4`) |
| Release commit | `3158e0779add…` (`3158e0779a`) |
| Image | `nousresearch/hermes-agent@sha256:d4d5a7ccb8970eb225a094b96e310c3ab72f7ce271d79e9c54e91b5e7bf2bd7b` (tag `v1.0.4`) |
| Checked (2026-12-20) | the image's `/opt/hermes/install-stamp.json` names commit `3158e0779add…`, `dirty: false`, `source: ci`: the code we read is the code in the image |

### Why Hermes, and why this release

Hermes replaces OpenClaw as the agent inside the `bot` container. Everything
around it stays: the desktop (Xvfb, Openbox, noVNC), the password gate and
sign-in, the proxy, the model proxy, the one-volume layout and the backup
contract the controller uses. Hermes has the features the bot needs: a web
chat (the Webapp), an OpenAI-compatible API, any OpenAI-compatible model, a
local visible Chromium, a shell with approvals, schedules, a Telegram
allowlist, and its own memory and skills that it improves from use.

`v1.0.4` is a stable tag on the commit we read in full.
Code comments cite Hermes's source as `H:path:line`, at that commit
(github.com/NousResearch/hermes-agent at `3158e0779a`, or `/opt/hermes` in
the image).

**Security advisories, read on the build date.** Before a release image is
published, read the GitHub security advisories of `NousResearch/hermes-agent`
and the release notes since `v1.0.4`, and record the result here:

- Read on: 2026-12-21 (UTC). Result: none affecting v1.0.4 (commit
  `3158e0779a`). The repository lists 4 published advisories and the GitHub
  Advisory Database 13 for the `hermes-agent` package; every affected range
  ends at 1.0.0 or earlier. The two newest are fixed in releases before v1.0.4:
  GHSA-jhq9-2fj9-wjvq (affects up to 1.0.0, fixed in 1.0.1) and
  GHSA-rfch-f32v-386j (affects up to 0.23.3, fixed in 0.23.4); the fix
  commits of both are ancestors of `3158e0779a`. The release notes of v1.0.5
  to v1.0.8 name no security fix.

Hermes also carries its own catalog of supply-chain advisories for the
packages it installs, and warns at start if an affected package is present.
<!-- H:hermes_cli/security_advisories.py:1-5 -->

### The earlier agent: OpenClaw

Releases before the switch to Hermes were built on OpenClaw (MIT, "Copyright
(c) 2026 OpenClaw Foundation", `ghcr.io/openclaw/openclaw` v2026.11.7). Those
releases carry OpenClaw's licence text in their own `upstream/` folder and
image. They are also the rollback path: a bot moved to Hermes can go back by
running the last OpenClaw release with the backup taken before its switch
(`docs/CATHEDRAL.md`, "Moving a bot from OpenClaw to Hermes"). This release
contains no OpenClaw code.

### What we add (all outside upstream's code)

Nothing in `/opt/hermes` is patched or deleted, with one exception: the
Webapp's `apps/desktop/dist-webapp/index.html` gets one `<style>` block that
hides the sidebar entries "Hermes Market" and "Connections"
(`bot/webapp-hide-entries.py`; the build stops if the sidebar markup it
relies on has changed, so check it on every Hermes bump).
`HERMES_WEBAPP_DIST` names that bundle, so Hermes serves it as it is.

Image layers (`bot/Dockerfile`):
- Debian packages for the bot's desktop: Xvfb, Openbox, xterm, x11vnc,
  noVNC + websockify, fonts, supervisor, xdotool, `age` (backups) and `tini`;
- `ddgs==9.16.0`, installed by hash into Hermes's own environment
  (`/opt/hermes/.venv`). It is the library behind Hermes's own DuckDuckGo
  search plugin; the release image leaves that optional extra out;
  <!-- H:plugins/web/ddgs/, H:pyproject.toml:252 -->
- our scripts and files in `/opt/fugal-bot/`: entrypoint, start script,
  config renderer, starter files (`seed/`), backup and restore, the one-time
  OpenClaw migrator, the chain tool `taoq` and its job wrapper, our read-only
  Bittensor skill, supervisord's config, the Openbox autostart, the noVNC
  landing page;
- a root-owned Managed Scope file, `/etc/hermes/config.yaml`, with the locks
  listed in `SECURITY-NOTES.md`;
- the user `node` (uid 1000, home `/home/node`), so the data volume, the
  backup one-shots and the controller's ownership rules stay as they were.
  Hermes's own `hermes` user (uid 10000) is unused;
- the image is one layer of files: a last build stage copies the prepared
  file system into an empty image (`FROM scratch`), sets again every
  variable the upstream image set, and stops the build if upstream's
  environment differs from the copy in `bot/Dockerfile`.

Two upstream defaults are changed by environment, not by code:
- `HERMES_HOME=/home/node/.hermes` (upstream: `/opt/data`), so all agent state
  is on the volume;
- `HERMES_WRITE_SAFE_ROOT=/home/node:/tmp` (upstream: `/opt/data`). Hermes
  refuses file writes outside this root, so upstream's value would block
  every write in the bot's home.
  <!-- H:Dockerfile:507-508, H:agent/file_safety.py:385-486 -->

Process layout: `tini` → our entrypoint → supervisord (non-root), which runs
the desktop and `hermes gateway run`. Upstream's s6 init is not used: its boot
hook refuses to run as any user but its own.
<!-- H:docker/stage2-hook.sh; H:Dockerfile:176 copies an s6 shim over /usr/bin/tini, removed before Debian's tini is installed -->

Configuration written at every start (the renderer; reasons in
`SECURITY-NOTES.md`): the model endpoint (a named provider pointing at the
model proxy, with a placeholder key), the model's limits and abilities, the
Webapp's address and public origin, the trusted proxy, the browser (headed,
on the bot's screen), approvals from `EXEC_MODE`, the time zone and Telegram.
All of these are keys Hermes documents in `hermes_cli/config_defaults.py` or
reads with a default.

### Why the release image instead of a source build

Upstream's Dockerfile builds the web front ends with pnpm and fetches pinned
tools (uv, Chromium, Node and npm, ffmpeg, ripgrep) through its own package
manager. The release image is built by upstream's CI from the commit above,
and its install stamp says so. Before a sealed release we should rebuild from
source at that commit, or verify upstream's build provenance, so that the
image is reproducible by us, not only pinned.
<!-- H:Dockerfile:219-229 (pm ensure uv, chromium, npm, ffmpeg, ripgrep), :324-355 (pnpm frontend build) -->

### Updating

Hermes moves fast (its config schema and web UI change between releases), so
read before every bump:

1. Read the release notes and the security advisories since `v1.0.4`.
2. Check every key in `bot/managed-config.yaml` and the renderer against the
   new `hermes_cli/config_defaults.py`; a renamed key is silently ignored.
3. Put the new digest in `bot/Dockerfile` and the commit in this file; bring
   the copied environment in the last build stage up to date (the build stops
   and shows the difference if it does not match).
4. Run `scripts/smoke.sh` and `scripts/hosted-test.sh`.

## Other images and packages

| Component | Used for | Pinned as | Licence |
|---|---|---|---|
| Caddy 2.11.9 (`caddy:2.11.9-alpine`) | reverse proxy, TLS | `caddy@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0` | Apache-2.0 |
| Caddy 2.11.9 release archive (only for `compose.cathedral.yaml`, `proxy/Dockerfile.nocap`) | same proxy, on hosts that cannot store file capabilities | SHA-512 of `caddy_2.11.9_linux_{amd64,arm64}.tar.gz` checked in the Dockerfile | Apache-2.0 |
| Python 3.13 (`python:3.13-alpine`) | password gate and model proxy (both stdlib only), test brain | `python@sha256:9ef1a599f863231c3d91e941389bfdc4a2d6070557243d54df1a4e57015b960e` | PSF-2.0 |
| cloudflared 2026.11.1 (optional `tunnel` profile) | outbound tunnel | `cloudflare/cloudflared@sha256:e613aadbc2d9511785d2e67a86b0c8ac18dd63a3f9af0d06faf04cbfdcb35f2d` | Apache-2.0 |
| Python, Node.js, git, gcc, docker-cli and other Debian packages (inside the Hermes image) | Hermes's runtime and tools | via the Hermes digest | their own licences |
| Chromium (Hermes's pinned build under `/opt/hermes/tools/`) | the bot's browser | via the Hermes digest | BSD-3-Clause and others |
| ddgs 9.16.0 | web search (DuckDuckGo) for Hermes's `web_search` | pinned by sha256 in `bot/Dockerfile` | MIT |
| noVNC | desktop in the browser | Debian trixie package | MPL-2.0 |
| websockify | WebSocket bridge for noVNC | Debian trixie package | LGPL-3.0 |
| x11vnc | VNC server | Debian trixie package | GPL-2.0 |
| Xvfb (X.Org server) | virtual screen | Debian trixie package | MIT/X11 |
| Openbox | window manager | Debian trixie package | GPL-2.0 |
| xterm | terminal | Debian trixie package | MIT/X11 |
| supervisor | process manager | Debian trixie package | BSD-style (Repoze) |
| tini | PID 1 | Debian trixie package | MIT |
| age 1.2.1 | encrypting backups to a public key | Debian trixie package | BSD-3-Clause |
| curl | uploading and downloading backups | in the Hermes image (Debian package) | curl licence (MIT-style) |
| async-substrate-interface 2.2.1, cyscale 0.8.0, websockets 17.4, xxhash 4.1.0, aiosqlite 0.22.1 | the chain tool `taoq` (its own virtual environment) | wheels pinned by sha256 in `bot/tools/requirements.txt`; pip runs from its wheel (sha256 in `bot/Dockerfile`) and is not kept | MIT, Apache-2.0, BSD-3-Clause, BSD-2-Clause, MIT |

The Debian packages are installed with `apt-get` during the build and are not
yet pinned to a snapshot date (see `SECURITY-NOTES.md`, gaps). Their licence
texts are inside the built image under `/usr/share/doc/<package>/copyright`.
The Cloudflare quick tunnel is a Cloudflare service with its own terms; it is
off by default.

Hermes's licence file also holds a notice that forks must not reuse Nous
Research's Google Cloud OAuth client. This package uses no Google sign-in:
connectors and the Webapp's OAuth sign-in are switched off
(`SECURITY-NOTES.md`).
