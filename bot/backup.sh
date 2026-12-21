#!/bin/bash
# One encrypted backup of the bot's data directory, sent to a presigned URL.
# Nothing here runs on a timer: whoever operates the bot starts it.
#
#   backup.sh hot    while the bot runs: every SQLite database under ~/.hermes
#                    (*.db: state.db, shared-state.db, response_store.db, ...)
#                    is copied with SQLite's online backup API (a consistent
#                    snapshot, not a copy of a file being written), plus a tar
#                    of the rest of the home directory around them.
#   backup.sh cold   with the bot stopped: a plain tar of the home directory.
#                    Refuses to run while the bot answers.
#
# stdin:  ONE line, a presigned HTTPS PUT URL. It is never printed, logged or
#         put on a command line (curl reads it from a private config file).
# env:    BACKUP_AGE_RECIPIENT   one or more age PUBLIC keys ("age1..."),
#                                separated by commas or spaces. The matching
#                                private key is never in this container.
#         BACKUP_DATA_DIR        what to back up (default: $HOME, /home/node)
#         BACKUP_TMPDIR          scratch space (default: $TMPDIR or /tmp): the
#                                database copies plus the compressed archive
#         BACKUP_UPLOAD_TIMEOUT  seconds allowed for the upload (default 900)
#         BACKUP_PYTHON          the Python with sqlite3 (default: Hermes's
#                                /opt/hermes/.venv/bin/python, else python3)
#         BACKUP_DB_SECONDS      time budget per database copy (default 120)
#         BACKUP_PLAN_SECONDS    hard limit for all database copies (default 1800)
# stdout: one line of JSON:
#         {"ok":true,"kind":"hot","format":2,"bytes":N,"sha256":"...","seconds":S,"agent":"hermes","version":"..."}
#         (bytes and sha256 describe the encrypted object that was uploaded),
#         or {"ok":false,"error":"..."} with a non-zero exit status and the
#         same message on stderr. The controller reads only the exit status
#         and the uploaded object.
#
# The object is a gzip-compressed tar encrypted with age. Inside, paths are
# relative to the home directory (./.hermes/..., ./workspace/...), plus one
# extra member, ./FUGAL-BOT-BACKUP.json:
#   {"format": 2, "kind": "hot"|"cold", "created": "...", "agent": "hermes", "hermes": "<version>"|null}
# restore.sh puts it back. Format 1 was the OpenClaw image's; restore.sh still
# takes it (the migrator converts it at the next start).
#
# Left out (the lists are below): inside ~/.hermes, what Hermes's own backup
# leaves out (H:hermes_cli/backup.py:85-160): throwaway browser profiles,
# backups/snapshots/checkpoints,
# downloaded runtimes (models, runtimes, node, installs, tools), dependency
# trees and build caches, credential caches, and cache/ except the media sent
# to or from the user and the citations ledger (images, audio, videos,
# documents, screenshots, citations, generated); plus logs/, pending/,
# telemetry/, lock files and this container's runtime state (gateway.pid,
# cron.pid, processes.json, gateway_state.json). The bot's own Chromium profile
# (~/.hermes/browser-profile, the user's logins) is kept as plain files minus
# Chromium's caches and lock files, as OpenClaw's backup kept its profile.
# Outside ~/.hermes: ~/.cache, ~/.npm,
# the VNC password, OpenClaw's caches, and an archived OpenClaw directory
# (~/.openclaw-archive-YYYYMMDD) once it is more than 30 days old.
# Never in a backup because they are not in the bot's home directory at all:
# the sign-in token (/run/hermes-auth), the model proxy's usage counters, the
# proxy's TLS state, TUNNEL_URL.txt, and every secret that lives only in the
# environment.
set -euo pipefail
umask 077

KIND=${1:-}
DATA=${BACKUP_DATA_DIR:-${HOME:-/home/node}}
FORMAT=2
MANIFEST=FUGAL-BOT-BACKUP.json
# Database copies are staged under this name and renamed back to their own
# path inside the archive (tar --transform), so the live files can be left out
# by name and their consistent copies put in, in one pass.
STAGED=.fugal-backup-staged
T0=$(date +%s%N)
WORK=
PY=${BACKUP_PYTHON:-/opt/hermes/.venv/bin/python}
[ -x "$PY" ] || PY=$(command -v python3 2>/dev/null || true)

json_str() { "$PY" -I -c 'import json, sys; sys.stdout.write(json.dumps(sys.argv[1]))' "$1"; }
die() {
  echo "backup: $*" >&2
  printf '{"ok":false,"error":%s}\n' "$(json_str "$*")"
  exit 1
}
cleanup() { [ -n "$WORK" ] && rm -rf "$WORK"; return 0; }
trap cleanup EXIT

if [ -z "$PY" ]; then
  echo "backup: no Python in this image" >&2
  echo '{"ok":false,"error":"no Python in this image"}'
  exit 1
fi
case "$KIND" in hot|cold) ;; *) die "usage: backup.sh hot|cold  (with a presigned PUT URL on stdin)" ;; esac
[ -d "$DATA" ] || die "the data directory $DATA does not exist"
DATA=$(cd "$DATA" && pwd -P)
# "The directory exists" proves nothing: Docker creates a missing bind-mount
# source as an empty directory. An empty archive must never be reported as a
# backup, so the directory has to hold a bot's state: Hermes's config, or an
# OpenClaw data directory that was restored and not started (migrated) yet.
if [ ! -s "$DATA/.hermes/config.yaml" ] && [ ! -s "$DATA/.openclaw/openclaw.json" ]; then
  die "$DATA does not hold a bot's data (no .hermes/config.yaml): nothing to back up"
fi

RECIPIENTS=()
for r in $(printf '%s' "${BACKUP_AGE_RECIPIENT:-}" | tr ',' ' '); do
  [[ "$r" =~ ^age1[0-9a-z]{58}$ ]] || die "BACKUP_AGE_RECIPIENT must hold age public keys (age1...)"
  RECIPIENTS+=(-r "$r")
done
[ "${#RECIPIENTS[@]}" -gt 0 ] || die "BACKUP_AGE_RECIPIENT is not set (an age public key, age1...)"

IFS= read -r URL || true
URL=${URL%$'\r'}
# Plain http is for the smoke test's local server only.
if [ "${BACKUP_ALLOW_INSECURE_URL:-}" = "1" ]; then
  url_re='^https?://[^[:space:]"\\]+$'; PROTO='=https,http'
else
  url_re='^https://[^[:space:]"\\]+$'; PROTO='=https'
fi
[[ "$URL" =~ $url_re ]] && [ "${#URL}" -le 8192 ] || die "stdin must hold one presigned https:// PUT URL"

# Whether the bot is running. The agent API is probed where it is bound
# (healthcheck.sh's rule): API_BIND (the bot's own address in compose.yaml,
# 127.0.0.1 in the Cathedral layout), or 127.0.0.1 when ENABLE_OPENAI_API=false.
# 18789 is OpenClaw's gateway: a room halfway through the switch.
API_HOST="${API_BIND:-127.0.0.1}"
[ "${ENABLE_OPENAI_API:-}" = "false" ] && API_HOST=127.0.0.1
bot_answers() {
  if curl -q -s -o /dev/null --max-time 3 "http://$API_HOST:8642/health" 2>/dev/null; then
    echo "its agent API answers on $API_HOST:8642"; return 0
  fi
  if curl -q -s -o /dev/null --max-time 3 http://127.0.0.1:18789/healthz 2>/dev/null; then
    echo "an OpenClaw gateway answers on 127.0.0.1:18789"; return 0
  fi
  return 1
}

[ ! -e "$DATA/$STAGED" ] || die "$DATA holds $STAGED, a name this script needs for itself; move it away first"
WORK=$(mktemp -d "${BACKUP_TMPDIR:-${TMPDIR:-/tmp}}/fugal-bot-backup.XXXXXXXX") || die "cannot create a scratch directory"

# Caches and things that are made again at start, outside ~/.hermes (the plan
# step below lists what to leave out inside it). These are tar member names,
# matched from the start of the name; "*" also matches "/".
# .fugal-quarantine holds files the bot moved aside because they held a
# credential (render-config.py); ~/.hermes/.env and .op.env are such files
# not yet moved (the next start moves them); webapp/session-token is Hermes's
# own browser sign-in, made again at every start.
cat > "$WORK/excludes" <<'EOF'
./.fugal-quarantine
./.hermes/.env
./.hermes/.op.env
./.hermes/webapp/session-token
./.cache
./.npm
./.vnc
./.openclaw/tmp
./.openclaw/logs
./.openclaw/plugin-skills
./.openclaw/*.tmp-*
EOF
# Chromium's caches in an OpenClaw browser profile (a restored, not yet
# migrated directory, or the archive the migrator set aside).
for root in './.openclaw/browser/*' './.openclaw-archive-*/browser/*'; do
  for c in Cache 'Code Cache' GPUCache GPUPersistentCache DawnWebGPUCache DawnGraphiteCache GrShaderCache \
      GraphiteDawnCache ShaderCache 'Service Worker/CacheStorage' 'Service Worker/ScriptCache' \
      component_crx_cache extensions_crx_cache OptimizationGuideModelsManifest optimization_guide_model_store \
      'Safe Browsing' Crashpad 'BrowserMetrics*' 'Singleton*'; do
    printf '%s/%s\n' "$root" "$c" >> "$WORK/excludes"
  done
done
# The OpenClaw directory the migrator set aside: kept in backups for 30 days
# (a way back that does not need the R2 object), then left out.
CUTOFF=$(date -u -d '30 days ago' +%Y%m%d)
for d in "$DATA"/.openclaw-archive-*; do
  [ -d "$d" ] || continue
  name=${d##*/}
  day=${name#.openclaw-archive-}; day=${day:0:8}
  if [[ "$day" =~ ^[0-9]{8}$ ]] && [ "$day" -lt "$CUTOFF" ]; then
    printf './%s\n' "$name" >> "$WORK/excludes"
  fi
done

# The Hermes release: install-stamp.json's baseVersion ("1.0.4" in the pinned
# image; its /etc/hermes/image-provenance.json says "0.0.0", checked in a
# test room). Missing: null.
hermes_version() {
  "$PY" -I -c 'import json; print(json.load(open("/opt/hermes/install-stamp.json"))["baseVersion"])' 2>/dev/null || true
}
HERMES_VERSION=$(hermes_version)
"$PY" -I -c '
import datetime, json, sys
file, kind, fmt, version = sys.argv[1:]
created = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
with open(file, "w") as f:
    f.write(json.dumps({"format": int(fmt), "kind": kind, "created": created,
                        "agent": "hermes", "hermes": version or None}) + "\n")' \
  "$WORK/$MANIFEST" "$KIND" "$FORMAT" "$HERMES_VERSION"

MEMBERS=(-C "$WORK" "./$MANIFEST" -C "$DATA" .)
TRANSFORM=()
if [ "$KIND" = cold ]; then
  # A copy of SQLite files that are being written is not a backup.
  if why=$(bot_answers); then
    die "the bot is running ($why): stop it first, or take a hot backup"
  fi
fi
mkdir -p "$WORK/stage/$STAGED"
# The plan for ~/.hermes, by the rules of Hermes's own backup
# (H:hermes_cli/backup.py:85-160): what to leave out ($WORK/excludes-hermes)
# and, for a hot backup, one consistent copy of each SQLite database (*.db,
# *.sqlite, *.sqlite3) by SQLite's online backup API, checked with quick_check
# ($WORK/staged; the live file and its -wal/-shm/-journal are left out). It
# never enters a directory it leaves out: Chromium keeps its profile databases
# exclusively locked, and a copy of a locked database waits for ever. Each
# database also has a time budget (BACKUP_DB_SECONDS, default 120) and the
# whole step a hard limit (BACKUP_PLAN_SECONDS, default 1800): past either the
# backup fails with an error, it does not hang.
set +e
timeout -k 5 "${BACKUP_PLAN_SECONDS:-1800}" "$PY" -I - "$KIND" "$DATA" "$WORK/stage/$STAGED" "$WORK/staged" \
    "$WORK/excludes-hermes" > /dev/null 2> "$WORK/plan.err" <<'PY'
import os, sqlite3, sys, time, urllib.parse
kind, data, stage, staged_list, excl_list = sys.argv[1:]
budget = float(os.environ.get("BACKUP_DB_SECONDS") or 120)
root = os.path.join(data, ".hermes")
# Left out at any depth, at the root of ~/.hermes only, and inside cache/.
ANY_DEPTH = {"__pycache__", ".git", "node_modules", "backups", "state-snapshots", "checkpoints",
             "browser-profiles", "browser-profile", ".venv", "venv", "site-packages",
             ".cache", ".tox", ".nox", ".pytest_cache", ".mypy_cache", ".ruff_cache"}
ROOT_DIRS = {"hermes-agent", "models", "runtimes", "node", ".disk_reserve", "installs", "tools",
             "browser_profiles", "portal-recovery", "lost+found", "logs", "pending", "telemetry"}
ROOT_FILES = {"bws_cache.json", "bws_cache.enc.json", "op_cache.json", "photon-sidecar.json", ".disk_reserve"}
# cache/ keeps only media sent to or from the user and the citations ledger.
KEPT_CACHE = {"images", "audio", "videos", "documents", "screenshots", "citations", "generated"}
# The bot's own Chromium profile: the user's logins (Cookies, Login Data) must
# survive a backup and a room recreate, as they did on OpenClaw. browser-profile
# is what render-config.py sets as browser.user_data_dir (every browser_exec session and the
# Bot Desktop share it, H:browser/session_cloud.py:108-119); bot-desktop/...
# is the desktop's default when that is unset (H:browser/desktop_profile.py:25-31).
# Copied as plain files, never through SQLite's backup API: Chromium keeps its
# databases exclusively locked, which is what made that hang. A cold backup
# (browser stopped) is consistent; a hot one copies Chromium's files as they
# are, as OpenClaw's backup did, and a file that cannot be read is skipped with
# a warning. Only Chromium's caches and its runtime lock files are left out.
KEPT_PROFILES = {"browser-profile", os.path.join("bot-desktop", "browser-profile")}
CHROMIUM_CACHES = ["Cache", "Code Cache", "GPUCache", "GPUPersistentCache", "DawnWebGPUCache", "DawnGraphiteCache",
                   "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "Service Worker/CacheStorage",
                   "Service Worker/ScriptCache", "component_crx_cache", "extensions_crx_cache",
                   "OptimizationGuideModelsManifest", "optimization_guide_model_store", "Safe Browsing", "Crashpad",
                   "BrowserMetrics*", "Singleton*", "DevToolsActivePort", "lockfile"]
# Runtime state of this container only (Hermes clears it in its own s6 boot,
# which we do not use: H:hermes_cli/container_boot.py:44,352).
NAMES = {".backup.lock", "gateway.pid", "cron.pid", "processes.json", "gateway_state.json", "gateway.lock"}
PREFIXES = ("state.db.pre-update-emergency-", "state.db.replaced-")
SQLITE = (".db", ".sqlite", ".sqlite3")
GLOB = str.maketrans({"[": "[[]", "*": "[*]", "?": "[?]"})
excl, staged = [], []


def pattern(rel):
    return None if any(c in rel for c in "\n\\") else "./" + rel.translate(GLOB)


def leave_out(rel):
    p = pattern(rel)
    if p:
        excl.append(p)


def snapshot(src, rel):
    dst = os.path.join(stage, rel)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    deadline = time.monotonic() + budget

    def progress(status, remaining, total):
        if time.monotonic() > deadline:
            raise TimeoutError(f"{rel} was not copied within {budget:g} s (it stays locked or busy)")
    s = sqlite3.connect("file:" + urllib.parse.quote(src) + "?mode=ro", uri=True, timeout=min(5.0, budget))
    try:
        d = sqlite3.connect(dst)
        try:
            s.backup(d, pages=1024, progress=progress, sleep=0.1)
            check = d.execute("PRAGMA quick_check").fetchone()[0]
        finally:
            d.close()
    finally:
        s.close()
    if check != "ok":
        sys.exit(f"{rel}: the copy failed SQLite's quick_check ({check})")
    os.chmod(dst, os.stat(src).st_mode & 0o777)
    staged.append(f"./{os.path.basename(stage)}/{rel}")
    for suffix in ("", "-wal", "-shm", "-journal"):
        leave_out(rel + suffix)


try:
    for dirpath, dirnames, filenames in os.walk(root):
        sub = os.path.relpath(dirpath, root)
        top, in_cache = sub == ".", sub == "cache"
        keep = []
        for d in sorted(dirnames):
            rel = os.path.normpath(os.path.join(sub, d))
            if rel in KEPT_PROFILES:
                base = pattern(os.path.join(".hermes", rel))
                if base:   # plain files: not walked, so no database in it is opened
                    for c in CHROMIUM_CACHES:
                        excl.extend([f"{base}/{c}", f"{base}/*/{c}"])
                continue
            if (d in ANY_DEPTH or (top and d in ROOT_DIRS) or rel == os.path.join("runtime", "provider-plugins")
                    or (in_cache and d not in KEPT_CACHE) or ".retired-wal-" in d or d.startswith(PREFIXES)):
                leave_out(os.path.join(".hermes", rel))
            else:
                keep.append(d)
        dirnames[:] = keep
        for n in sorted(filenames):
            rel = os.path.join(".hermes", os.path.normpath(os.path.join(sub, n)))
            if (n in NAMES or n.endswith((".pyc", ".pyo")) or n.startswith(PREFIXES) or in_cache
                    or (top and (n in ROOT_FILES or n.endswith(".lock")))):
                leave_out(rel)
                continue
            src = os.path.join(dirpath, n)
            if kind != "hot" or not n.endswith(SQLITE) or pattern(rel) is None:
                continue
            if os.path.islink(src) or not os.path.isfile(src):
                continue
            with open(src, "rb") as f:
                if f.read(16) != b"SQLite format 3\x00":
                    continue   # empty or not SQLite: a plain file
            snapshot(src, rel)
except (TimeoutError, sqlite3.Error, OSError) as e:
    sys.exit(f"{e.__class__.__name__}: {e}")
with open(staged_list, "w") as f:
    f.writelines(m + "\n" for m in staged)
with open(excl_list, "w") as f:
    f.writelines(p + "\n" for p in excl)
PY
RC=$?
set -e
case "$RC" in
  0) ;;
  124|137) die "copying the databases took longer than ${BACKUP_PLAN_SECONDS:-1800} s; nothing was uploaded" ;;
  *) die "could not copy the databases: $(tail -c 400 "$WORK/plan.err" | tr '\n' ' ')" ;;
esac
if [ -s "$WORK/staged" ]; then
  MEMBERS+=(-C "$WORK/stage" --verbatim-files-from -T "$WORK/staged")
  TRANSFORM=(--transform "s,^\./$STAGED/,./,")
fi
TAR_LIVE=(--exclude-from="$WORK/excludes-hermes")
if [ "$KIND" = hot ]; then
  # The rest belongs to a running bot: a file may change or vanish while it is
  # read. Not an error here; it is one for a stopped bot.
  TAR_LIVE+=(--ignore-failed-read --warning=no-file-changed --warning=no-file-removed)
fi

set +e
# Exclusion matches the names as read, before --transform: the live databases
# are left out, their copies (under $STAGED) go in under the same names.
# Sockets (Hermes's gateway.sock and loop-tick sockets) are runtime-only: tar skips them anyway,
# and with no-file-ignored it does so without a warning on every hot backup (seen in a test room).
tar -cf - --anchored --wildcards --wildcards-match-slash --warning=no-file-ignored --exclude-from="$WORK/excludes" \
    "${TAR_LIVE[@]}" "${TRANSFORM[@]}" "${MEMBERS[@]}" 2> "$WORK/tar.err" \
  | gzip -6 \
  | age "${RECIPIENTS[@]}" -o "$WORK/backup.tar.age" 2> "$WORK/age.err"
STATUS=("${PIPESTATUS[@]}")
set -e
# tar exits 1 for "a file changed as it was read".
if [ "${STATUS[0]}" -gt 1 ] || { [ "${STATUS[0]}" = 1 ] && [ "$KIND" = cold ]; }; then
  die "tar failed: $(tail -c 300 "$WORK/tar.err" | tr '\n' ' ')"
fi
[ "${STATUS[1]}" = 0 ] || die "compressing the archive failed"
[ "${STATUS[2]}" = 0 ] || die "age failed: $(tail -c 300 "$WORK/age.err" | tr '\n' ' ')"
if [ "$KIND" = hot ] && [ -s "$WORK/tar.err" ]; then
  # Files skipped or changed while read (a running browser's, say): logged, not fatal.
  sed 's/^/backup: warning: /' "$WORK/tar.err" | tail -n 20 >&2 || true
fi
rm -rf "$WORK/stage"

BYTES=$(stat -c %s "$WORK/backup.tar.age")
SHA=$(sha256sum "$WORK/backup.tar.age" | cut -d' ' -f1)

# The URL reaches curl in a config file (mode 600, deleted with the scratch
# directory), never as an argument. A regular file as the body gives the
# Content-Length a presigned PUT needs. curl's own messages are not passed on
# (they can quote the URL): only the HTTP status and curl's exit code are.
printf 'url = "%s"\n' "$URL" > "$WORK/curl.cfg"
set +e
HTTP=$(curl -q -K "$WORK/curl.cfg" -X PUT -T "$WORK/backup.tar.age" -H 'Content-Type: application/octet-stream' \
  -sS -o /dev/null -w '%{http_code}' --connect-timeout 20 --max-time "${BACKUP_UPLOAD_TIMEOUT:-900}" \
  --retry 2 --retry-delay 3 --proto "$PROTO" 2> /dev/null)
RC=$?
set -e
URL=; rm -f "$WORK/curl.cfg"
[ "$RC" = 0 ] || die "upload failed (curl exit $RC, HTTP ${HTTP:-000}): the storage could not be reached, or the transfer timed out"
case "$HTTP" in 2??) ;; *) die "upload refused: HTTP $HTTP (an expired or mismatched presigned URL answers 403)" ;; esac

MS=$(( ($(date +%s%N) - T0) / 1000000 ))
printf '{"ok":true,"kind":"%s","format":%s,"bytes":%s,"sha256":"%s","seconds":%s.%03d,"agent":"hermes","version":%s}\n' \
  "$KIND" "$FORMAT" "$BYTES" "$SHA" "$((MS / 1000))" "$((MS % 1000))" \
  "$(if [ -n "$HERMES_VERSION" ]; then json_str "$HERMES_VERSION"; else echo null; fi)"
