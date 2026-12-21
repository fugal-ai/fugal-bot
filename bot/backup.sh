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
# Left out, because they are caches or are made again at start (the list is
# below): ~/.cache, ~/.npm, Hermes's cache/ (its throwaway browser profiles
# live there), logs/, pending/ and lock files, the Bot Desktop browser's
# caches, the VNC password, and an archived OpenClaw directory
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

# Whether the bot is running. The ports are the same in every layout
# (loopback in the bot's container, or the one network namespace all services
# share). 18789 is OpenClaw's gateway: a room halfway through the switch.
bot_answers() {
  if curl -q -s -o /dev/null --max-time 3 http://127.0.0.1:8642/health 2>/dev/null; then
    echo "its agent API answers on 127.0.0.1:8642"; return 0
  fi
  if curl -q -s -o /dev/null --max-time 3 http://127.0.0.1:18789/healthz 2>/dev/null; then
    echo "an OpenClaw gateway answers on 127.0.0.1:18789"; return 0
  fi
  return 1
}

[ ! -e "$DATA/$STAGED" ] || die "$DATA holds $STAGED, a name this script needs for itself; move it away first"
WORK=$(mktemp -d "${BACKUP_TMPDIR:-${TMPDIR:-/tmp}}/fugal-bot-backup.XXXXXXXX") || die "cannot create a scratch directory"

# Caches and things that are made again at start. These are tar member names,
# matched from the start of the name; "*" also matches "/".
cat > "$WORK/excludes" <<'EOF'
./.cache
./.npm
./.vnc
./.hermes/cache
./.hermes/logs
./.hermes/pending
./.hermes/*.lock
./.openclaw/tmp
./.openclaw/logs
./.openclaw/plugin-skills
./.openclaw/*.tmp-*
EOF
# Chromium's caches inside a browser profile (user-data-dir). Hermes's
# throwaway profiles are under .hermes/cache (left out above).
# VERIFY-SPIKE: the Bot Desktop's persistent profile is
# $HERMES_HOME/bot-desktop/browser-profile (H:browser/desktop_profile.py:25-31,
# H:bots/desktop/runtime.py:76-77); confirm in a room which profile browser_exec
# actually keeps on disk. A wrong path here only makes the backup bigger.
for root in ./.hermes/bot-desktop/browser-profile './.openclaw/browser/*' './.openclaw-archive-*/browser/*'; do
  for c in Cache 'Code Cache' GPUCache GPUPersistentCache DawnWebGPUCache DawnGraphiteCache GrShaderCache \
      GraphiteDawnCache ShaderCache 'Service Worker/CacheStorage' 'Service Worker/ScriptCache' \
      component_crx_cache extensions_crx_cache OptimizationGuideModelsManifest optimization_guide_model_store \
      'Safe Browsing' Crashpad 'BrowserMetrics*' 'Singleton*'; do
    printf '%s/%s\n%s/*/%s\n' "$root" "$c" "$root" "$c" >> "$WORK/excludes"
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

# VERIFY-SPIKE: Hermes's image writes /etc/hermes/image-provenance.json with
# the pyproject version (H:Dockerfile:455-460); check it reads 1.0.4 in the
# pinned image (the source tree says 0.0.0 outside CI). Missing: null.
hermes_version() {
  "$PY" -I -c 'import json; print(json.load(open("/etc/hermes/image-provenance.json"))["version"])' 2>/dev/null || true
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
TAR_LIVE=()
TRANSFORM=()
if [ "$KIND" = cold ]; then
  # A copy of SQLite files that are being written is not a backup.
  if why=$(bot_answers); then
    die "the bot is running ($why): stop it first, or take a hot backup"
  fi
else
  mkdir -p "$WORK/stage/$STAGED"
  # One consistent copy per database, checked with SQLite's quick_check.
  # Writes the member names to stage and the live names to leave out
  # (the database and its -wal, -shm and -journal files).
  "$PY" -I - "$DATA" "$WORK/stage/$STAGED" "$WORK/staged" "$WORK/excludes-live" 2> "$WORK/db.err" <<'PY' \
    || die "could not copy the databases: $(tail -c 400 "$WORK/db.err" | tr '\n' ' ')"
import os, sqlite3, sys, urllib.parse
data, stage, staged_list, live_list = sys.argv[1:]
root = os.path.join(data, ".hermes")
SKIP_TOP = {"cache", "logs", "pending"}   # left out of the backup anyway
GLOB = str.maketrans({"[": "[[]", "*": "[*]", "?": "[?]"})
staged, live = [], []
for dirpath, dirnames, filenames in os.walk(root):
    if dirpath == root:
        dirnames[:] = [d for d in dirnames if d not in SKIP_TOP]
    dirnames.sort()
    for name in sorted(filenames):
        if not name.endswith(".db"):
            continue
        src = os.path.join(dirpath, name)
        rel = os.path.relpath(src, data)
        # A name tar's pattern or list syntax cannot carry is copied as a plain file.
        if any(c in rel for c in "\n\\") or os.path.islink(src) or not os.path.isfile(src):
            continue
        with open(src, "rb") as f:
            if f.read(16) != b"SQLite format 3\x00":
                continue   # empty or not SQLite: a plain file
        dst = os.path.join(stage, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        s = sqlite3.connect("file:" + urllib.parse.quote(src) + "?mode=ro", uri=True, timeout=60)
        try:
            d = sqlite3.connect(dst)
            try:
                s.backup(d)
                check = d.execute("PRAGMA quick_check").fetchone()[0]
            finally:
                d.close()
        finally:
            s.close()
        if check != "ok":
            sys.exit(f"{rel}: the copy failed SQLite's quick_check ({check})")
        os.chmod(dst, os.stat(src).st_mode & 0o777)
        staged.append(f"./{os.path.basename(stage)}/{rel}")
        pat = "./" + rel.translate(GLOB)
        live += [pat, pat + "-wal", pat + "-shm", pat + "-journal"]
with open(staged_list, "w") as f:
    f.writelines(m + "\n" for m in staged)
with open(live_list, "w") as f:
    f.writelines(p + "\n" for p in live)
PY
  if [ -s "$WORK/staged" ]; then
    MEMBERS+=(-C "$WORK/stage" --verbatim-files-from -T "$WORK/staged")
    TRANSFORM=(--transform "s,^\./$STAGED/,./,")
  fi
  # The rest belongs to a running bot: a file may change or vanish while it is
  # read. Not an error here; it is one for a stopped bot.
  TAR_LIVE=(--exclude-from="$WORK/excludes-live" --ignore-failed-read --warning=no-file-changed --warning=no-file-removed)
fi

set +e
# Exclusion matches the names as read, before --transform: the live databases
# are left out, their copies (under $STAGED) go in under the same names.
tar -cf - --anchored --wildcards --wildcards-match-slash --exclude-from="$WORK/excludes" \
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
