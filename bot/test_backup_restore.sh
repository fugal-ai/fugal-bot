#!/bin/bash
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"   # bash arrays and [[ ]]: never sh
# Unit test for bot/backup.sh and bot/restore.sh, without Docker:
#   bash bot/test_backup_restore.sh
# Runs both scripts on a throwaway data directory (a fake Hermes home with
# SQLite databases, one of them being written while the hot backup runs),
# against scripts/object-store.py on loopback. Uses the real `age` when it is
# installed, else a stand-in that only frames the bytes (the smoke test in a
# container checks the real encryption). Needs bash, python3, curl, tar, gzip.
# Prints PASS/FAIL lines; exits 1 if any check failed.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
T=$(mktemp -d "${TMPDIR:-/tmp}/fugal-backup-test.XXXXXXXX")
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; [ -n "${KEEP_T:-}" ] || rm -rf "$T"; }
trap cleanup EXIT
FAILED=0; N=0; NF=0
pass() { N=$((N + 1)); echo "PASS  $*"; }
fail() { N=$((N + 1)); NF=$((NF + 1)); echo "FAIL  $*"; FAILED=1; }
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
ok_json() { [[ "$1" == '{"ok":true,'*'}' ]] && [ "$(printf '%s\n' "$1" | wc -l)" = 1 ]; }
free_port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
port_busy() { python3 -I -c 'import socket, sys; s = socket.socket(); sys.exit(0 if s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)' "$1"; }

# --- age, real or stand-in -----------------------------------------------------
mkdir -p "$T/bin"
if command -v age > /dev/null && command -v age-keygen > /dev/null; then
  age-keygen -o "$T/identity.txt" 2> /dev/null
  RECIPIENT=$(age-keygen -y "$T/identity.txt")
  age-keygen -o "$T/other-identity.txt" 2> /dev/null
  echo "      (real age)"
else
  RECIPIENT=age1$(printf 'q%.0s' $(seq 1 58))
  echo "$RECIPIENT" > "$T/identity.txt"
  echo "age1$(printf 'z%.0s' $(seq 1 58))" > "$T/other-identity.txt"
  cat > "$T/bin/age" <<'EOF'
#!/bin/sh
# TEST ONLY stand-in for age: frames the bytes, encrypts nothing. -d checks that
# the identity file names a recipient the object was made for.
mode=enc; out=; in=; id=; rec=
while [ $# -gt 0 ]; do
  case $1 in -d) mode=dec ;; -r) rec="$rec $2"; shift ;; -i) id=$2; shift ;; -o) out=$2; shift ;; *) in=$1 ;; esac
  shift
done
if [ "$mode" = enc ]; then
  { printf 'age-encryption.org/v1\n-> stand-in%s\n---\n' "$rec"; cat; } > "$out"
else
  head -2 "$in" | tail -1 | grep -q -F -- "$(cat "$id")" || { echo "no identity matched any of the recipients" >&2; exit 1; }
  tail -n +4 "$in" > "$out"
fi
EOF
  chmod +x "$T/bin/age"
  echo "      (stand-in age: real encryption is checked by scripts/smoke.sh)"
fi
export PATH="$T/bin:$PATH"
dec() { age -d -i "$T/identity.txt" -o "$2" "$1"; }

# --- object store ----------------------------------------------------------------
STORE_DIR=$T/store; mkdir -p "$STORE_DIR"
SP=$(free_port)
python3 -I "$REPO/scripts/object-store.py" 127.0.0.1 "$SP" "$STORE_DIR" & PIDS+=($!)
for _ in $(seq 1 50); do curl -q -s -o /dev/null "http://127.0.0.1:$SP/none" && break; sleep 0.1; done
STORE=http://127.0.0.1:$SP
export BACKUP_ALLOW_INSECURE_URL=1 BACKUP_AGE_RECIPIENT=$RECIPIENT BACKUP_TMPDIR=$T BACKUP_PYTHON=python3

if port_busy 8642 || port_busy 18789; then
  echo "SKIP  something on this machine listens on 127.0.0.1:8642 or :18789; the scripts would take it for a running bot"
  exit 0
fi

# --- a fake Hermes home ----------------------------------------------------------
D=$T/home
mkdir -p "$D"/.hermes/{memories,logs,cache/browser/chromium/x,cache/images,cache/documents,cache/model_catalog,plugin-data/p} \
  "$D"/.hermes/{bot-desktop/browser-profile/Default/Cache,browser-profiles/p1,backups,checkpoints/c,models,installs/x,telemetry/shared_metrics} \
  "$D"/workspace "$D"/.cache/pip "$D/.openclaw-archive-20200101/state" "$D/.openclaw-archive-$(date -u +%Y%m%d)/state"
echo "model: {provider: bot}" > "$D/.hermes/config.yaml"
CANARY="canary-$RANDOM-$RANDOM"
echo "$CANARY" > "$D/workspace/backup-canary.txt"
printf 'Time zone: UTC' > "$D/.hermes/memories/USER.md"
echo log > "$D/.hermes/logs/gateway.log"
echo lock > "$D/.hermes/gateway.lock"
echo tmp > "$D/.hermes/cache/browser/chromium/x/Cookies"
echo cache > "$D/.hermes/bot-desktop/browser-profile/Default/Cache/data_0"
echo jar > "$D/.hermes/bot-desktop/browser-profile/Default/Cookies"
echo png > "$D/.hermes/cache/images/photo.png"
echo pdf > "$D/.hermes/cache/documents/report.pdf"
echo catalog > "$D/.hermes/cache/model_catalog/models.json"
echo spill > "$D/.hermes/cache/tool-output.txt"
for f in gateway.pid cron.pid processes.json gateway_state.json; do echo 1 > "$D/.hermes/$f"; done
echo zip > "$D/.hermes/backups/old.zip"
echo c > "$D/.hermes/checkpoints/c/x"
echo w > "$D/.hermes/models/weights.bin"
echo i > "$D/.hermes/installs/x/y"
echo '{}' > "$D/.hermes/bws_cache.json"
echo pip > "$D/.cache/pip/x"
echo old > "$D/.openclaw-archive-20200101/state/x"
echo new > "$D/.openclaw-archive-$(date -u +%Y%m%d)/state/x"
echo "not a database" > "$D/.hermes/notes.db"
mkdir -p "$D/.fugal-quarantine" "$D/.hermes/webapp"
echo "TELEGRAM_BOT_TOKEN=quarantined-secret" > "$D/.fugal-quarantine/env-20261220T000000Z"
echo "hermes-own-browser-credential" > "$D/.hermes/webapp/session-token"
echo "GITHUB_TOKEN=written-by-the-webapp" > "$D/.hermes/.env"
echo '{}' > "$D/.hermes/webapp/prefs.json"
: > "$D/.hermes/empty.db"
python3 -I - "$D/.hermes" <<'PY'
import os, sqlite3, sys
h = sys.argv[1]
for rel in ("shared-state.db", "plugin-data/p/response_store.db", "cache/skipped.db", "projects.sqlite",
            "telemetry/shared_metrics/metrics.sqlite3", "browser-profiles/p1/Cookies.db"):
    c = sqlite3.connect(os.path.join(h, rel))
    c.execute("create table t (v text)"); c.execute("insert into t values ('row')"); c.commit(); c.close()
    os.chmod(os.path.join(h, rel), 0o600)
PY
# state.db in WAL mode, held open by a writer that keeps rows only in the WAL
# (no checkpoint) for the whole hot backup.
python3 -I - "$D/.hermes/state.db" "$T/writer.ready" <<'PY' & PIDS+=($!)
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1])
c.execute("pragma journal_mode=wal"); c.execute("pragma wal_autocheckpoint=0")
c.execute("create table messages (id integer primary key, body text)")
c.executemany("insert into messages (body) values (?)", [(f"m{i}",) for i in range(500)])
c.commit()
open(sys.argv[2], "w").close()
time.sleep(60)
PY
WRITER=${PIDS[-1]}
for _ in $(seq 1 50); do [ -e "$T/writer.ready" ] && break; sleep 0.1; done
chmod 600 "$D/.hermes/state.db"
check "the fixture: state.db has a live WAL beside it" test -s "$D/.hermes/state.db-wal"

run_backup() { printf '%s\n' "$2" | BACKUP_DATA_DIR=$D bash "$HERE/backup.sh" "$1" 2> "$T/stderr"; }
run_restore() { local dir=$1; shift; printf '%s\n' "$1" | BACKUP_DATA_DIR=$dir bash "$HERE/restore.sh" "${@:2}" 2> "$T/stderr"; }
members() { dec "$1" "$T/m.tar.gz" && tar -tzf "$T/m.tar.gz"; }
lock_db() {   # lock_db <path> <ready file>: hold an exclusive lock on a database, as Chromium does
  python3 -I - "$1" "$2" <<'PY' & PIDS+=($!)
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("pragma locking_mode=exclusive"); c.execute("create table if not exists t (v)")
c.execute("begin exclusive"); c.execute("insert into t values (1)")
open(sys.argv[2], "w").close()
time.sleep(120)
PY
  LOCKER=${PIDS[-1]}
  for _ in $(seq 1 50); do [ -e "$2" ] && break; sleep 0.1; done
}

# The bot's Chromium profile (browser.user_data_dir): the user's logins. Its
# Cookies database is held exclusively locked, as a running Chromium does.
P=$D/.hermes/browser-profile
mkdir -p "$P/Default/Cache" "$P/Default/Code Cache/js" "$P/Default/Local Storage/leveldb"
python3 -I -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("create table logins (origin text)")
c.execute("insert into logins values (\"https://example.com\")"); c.commit()' "$P/Default/Login Data"
echo ldb > "$P/Default/Local Storage/leveldb/000003.log"
echo c > "$P/Default/Cache/data_0"; echo j > "$P/Default/Code Cache/js/x"
ln -s "host-123" "$P/SingletonLock"; echo s > "$P/SingletonCookie"; echo 9222 > "$P/DevToolsActivePort"
lock_db "$P/Default/Cookies" "$T/lock0"
PROFILE_LOCKER=$LOCKER

# --- hot backup ------------------------------------------------------------------
out=$(run_backup hot "$STORE/hot.tar.age?X-Amz-Signature=secret-signature")
echo "      hot -> ${out:0:200}"
check "hot backup: one line of JSON, ok" ok_json "$out"
check "hot backup: format 2, agent hermes" bash -c '[[ "$0" == *"\"kind\":\"hot\",\"format\":2,"* && "$0" == *"\"agent\":\"hermes\""* ]]' "$out"
check "hot backup: the URL is not printed" bash -c '[[ "$0" != *secret-signature* && "$1" != *secret-signature* ]]' "$out" "$(cat "$T/stderr")"
sum=$(sha256sum "$STORE_DIR/hot.tar.age" 2>/dev/null | cut -d' ' -f1)
check "hot backup: its sha256 and size are those of the stored object" \
  bash -c '[ -n "$1" ] && [[ "$0" == *"\"sha256\":\"$1\""* && "$0" == *"\"bytes\":$2,"* ]]' "$out" "$sum" "$(stat -c %s "$STORE_DIR/hot.tar.age" 2>/dev/null)"
check "the object is not a plain archive" test "$(head -c 21 "$STORE_DIR/hot.tar.age")" = "age-encryption.org/v1"
M=$(members "$STORE_DIR/hot.tar.age")
has() { grep -q -x -F -- "$1" <<< "$M"; }
hasnt() { ! grep -q -E -- "$1" <<< "$M"; }
check "the archive holds the manifest, the databases, the workspace" \
  bash -c 'for m in ./FUGAL-BOT-BACKUP.json ./.hermes/state.db ./.hermes/shared-state.db ./.hermes/plugin-data/p/response_store.db ./workspace/backup-canary.txt ./.hermes/config.yaml ./.hermes/notes.db ./.hermes/empty.db; do grep -q -x -F -- "$m" <<< "$0" || { echo "missing $m"; exit 1; }; done' "$M"
check "each copied database is in it once, with no -wal/-shm beside it, and no staging name" \
  bash -c '[ "$(grep -c -x -F ./.hermes/state.db <<< "$0")" = 1 ] && ! grep -v "/browser-profile/" <<< "$0" | grep -q -E -- "-(wal|shm|journal)$|fugal-backup-staged"' "$M"
# (A raw copy of Chromium's files keeps their -journal: SQLite needs it to recover such a copy.)
check "caches, logs, locks, runtime state and the VNC password are left out" \
  bash -c '! grep -q -E "^\./(\.cache|\.vnc|\.hermes/(cache/.|logs|telemetry|gateway\.lock|gateway\.pid|cron\.pid|processes\.json|gateway_state\.json|bws_cache\.json))" <<< "$1" ' _ "$(grep -v -E "^\./\.hermes/cache/(images|documents)(/|$)" <<< "$M")"
check "cache/ keeps the user's media (images, documents) and nothing else" \
  bash -c 'grep -q -x -F ./.hermes/cache/images/photo.png <<< "$0" && grep -q -x -F ./.hermes/cache/documents/report.pdf <<< "$0" && ! grep -q -E "cache/(browser|model_catalog|skipped\.db|tool-output)" <<< "$0"' "$M"
check "credentials are left out: the quarantine folder, ~/.hermes/.env, Hermes's own Webapp sign-in (other webapp/ files kept)" \
  bash -c '! grep -q -E "^\./(\.fugal-quarantine|\.hermes/\.env$|\.hermes/webapp/session-token)" <<< "$0" && grep -q -x -F ./.hermes/webapp/prefs.json <<< "$0"' "$M"
check "what Hermes's own backup leaves out is left out (throwaway browser profiles, backups, checkpoints, models, installs)" \
  bash -c '! grep -q -E "^\./\.hermes/(browser-profiles|backups|checkpoints|models|installs)/" <<< "$0"' "$M"
check "the bot's browser profile is in it as plain files: Cookies (locked while read), Login Data, Local Storage" \
  bash -c 'for m in Default/Cookies "Default/Login Data" "Default/Local Storage/leveldb/000003.log"; do grep -q -x -F -- "./.hermes/browser-profile/$m" <<< "$0" || { echo "missing $m"; exit 1; }; done' "$M"
check "...without Chromium's caches and lock files (Cache, Code Cache, Singleton*, DevToolsActivePort)" \
  bash -c '! grep -q -E "browser-profile/(Default/(Cache|Code Cache)/|Singleton|DevToolsActivePort)" <<< "$0"' "$M"
check "the Bot Desktop's default profile is kept the same way" \
  bash -c 'grep -q -x -F ./.hermes/bot-desktop/browser-profile/Default/Cookies <<< "$0" && ! grep -q "bot-desktop/browser-profile/Default/Cache/" <<< "$0"' "$M"
check "a SQLite file not named .db is copied consistently too (projects.sqlite)" \
  bash -c '[ "$(grep -c -x -F ./.hermes/projects.sqlite <<< "$0")" = 1 ]' "$M"
check "an OpenClaw archive older than 30 days is left out, a recent one kept" \
  bash -c '! grep -q "openclaw-archive-20200101" <<< "$0" && grep -q "openclaw-archive-$1/state/x" <<< "$0"' "$M" "$(date -u +%Y%m%d)"
manifest=$(tar -xzf "$T/m.tar.gz" -O ./FUGAL-BOT-BACKUP.json)
check "the manifest: format 2, kind hot, agent hermes ($manifest)" python3 -I -c '
import json, sys; m = json.loads(sys.argv[1])
assert m["format"] == 2 and m["kind"] == "hot" and m["agent"] == "hermes" and "hermes" in m and m["created"].endswith("Z")' "$manifest"
kill "$WRITER" 2>/dev/null; wait "$WRITER" 2>/dev/null
kill "$PROFILE_LOCKER" 2>/dev/null; wait "$PROFILE_LOCKER" 2>/dev/null

# --- restore into an empty directory ---------------------------------------------
R=$T/restored; mkdir -p "$R"
out=$(run_restore "$R" "$STORE/hot.tar.age" "$T/other-identity.txt")
check "restore with the wrong identity fails and leaves the directory empty" \
  bash -c '[[ "$0" == *"\"ok\":false"*"decrypt"* ]] && [ -z "$(ls -A "$1")" ]' "$out" "$R"
out=$(run_restore "$R" "$STORE/hot.tar.age?X-Amz-Signature=secret-signature" "$T/identity.txt")
echo "      restore -> ${out:0:200}"
check "restore into the empty directory: one line of JSON, ok, format 2" \
  bash -c '[[ "$0" == "{\"ok\":true,\"kind\":\"hot\","*"\"format\":2}" ]] && [ "$(printf "%s\n" "$0" | wc -l)" = 1 ]' "$out"
check "restore did not print the URL" bash -c '[[ "$0" != *secret-signature* && "$1" != *secret-signature* ]]' "$out" "$(cat "$T/stderr")"
check "the workspace file is back, unchanged" test "$(cat "$R/workspace/backup-canary.txt" 2>/dev/null)" = "$CANARY"
db=$(python3 -I -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
print(c.execute("pragma integrity_check").fetchone()[0], c.execute("select count(*) from messages").fetchone()[0])' \
  "$R/.hermes/state.db" 2>&1)
check "state.db passes SQLite's integrity check and holds every row that was only in the WAL ($db)" test "$db" = "ok 500"
check "the other databases came back whole" python3 -I -c '
import sqlite3, sys
for p in sys.argv[1:]:
    c = sqlite3.connect(p); assert c.execute("pragma integrity_check").fetchone()[0] == "ok"
    assert c.execute("select v from t").fetchone()[0] == "row"' "$R/.hermes/shared-state.db" "$R/.hermes/plugin-data/p/response_store.db"
check "file modes are kept (state.db 0600)" test "$(stat -c %a "$R/.hermes/state.db")" = 600
check "the browser logins came back (Login Data identical, Cookies there)" \
  bash -c 'cmp -s "$0/Default/Login Data" "$1/.hermes/browser-profile/Default/Login Data" && [ -s "$1/.hermes/browser-profile/Default/Cookies" ]' "$P" "$R"
check "the manifest is not unpacked into the home directory" test ! -e "$R/FUGAL-BOT-BACKUP.json"

out=$(run_restore "$R" "$STORE/hot.tar.age" "$T/identity.txt")
check "a second restore into the filled directory is refused without --force" \
  bash -c '[[ "$0" == *"\"ok\":false"*"not empty"* ]]' "$out"
out=$(run_restore "$R" "$STORE/missing.tar.age" --force "$T/identity.txt")
check "a missing object fails cleanly, and --force has deleted nothing by then" \
  bash -c '[[ "$0" == *"\"ok\":false"*"HTTP 404"* ]] && [ "$(cat "$1/workspace/backup-canary.txt")" = "$2" ]' "$out" "$R" "$CANARY"

# --- cold backup -------------------------------------------------------------------
python3 -I -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 8642), H).serve_forever()' & FAKE=$!; PIDS+=($FAKE)
for _ in $(seq 1 50); do port_busy 8642 && break; sleep 0.1; done
out=$(run_backup cold "$STORE/cold.tar.age")
check "cold backup refuses while the agent API answers on :8642" \
  bash -c '[[ "$0" == *"\"ok\":false"*"8642"* ]] && [ ! -e "$1" ]' "$out" "$STORE_DIR/cold.tar.age"
kill "$FAKE"; wait "$FAKE" 2>/dev/null
out=$(run_backup cold "$STORE/cold.tar.age")
echo "      cold -> ${out:0:200}"
check "cold backup of the stopped bot: ok, format 2" bash -c '[[ "$0" == "{\"ok\":true,\"kind\":\"cold\",\"format\":2,"* ]]' "$out"
CM=$(members "$STORE_DIR/cold.tar.age")
check "the cold archive holds the databases as they are (no staging), by the same rules" \
  bash -c 'grep -q -x -F ./.hermes/state.db <<< "$0" && ! grep -q fugal-backup-staged <<< "$0" && ! grep -q -E "^\./\.hermes/(cache/browser|logs/|gateway\.pid|browser-profiles/)" <<< "$0" && grep -q -x -F ./.hermes/cache/images/photo.png <<< "$0" && ! grep -q -E "^\./(\.fugal-quarantine|\.hermes/webapp/session-token)" <<< "$0"' "$CM"
echo stray > "$R/stray-file.txt"
out=$(run_restore "$R" "$STORE/cold.tar.age" --force "$T/identity.txt")
check "restore --force from the cold backup: ok, kind cold" bash -c '[[ "$0" == "{\"ok\":true,\"kind\":\"cold\","* ]]' "$out"
check "--force replaced what was there" \
  bash -c '[ ! -e "$0/stray-file.txt" ] && [ "$(cat "$0/workspace/backup-canary.txt")" = "$1" ]' "$R" "$CANARY"

# --- locked databases: a clean error, never a hang ----------------------------------
mkdir -p "$D/.hermes/bot-desktop/browser-profile/Default"
lock_db "$D/.hermes/bot-desktop/browser-profile/Default/heavy_ad_intervention_opt_out.db" "$T/lock1"
t0=$(date +%s)
out=$(BACKUP_DB_SECONDS=3 run_backup hot "$STORE/locked1.tar.age")
check "an exclusively locked database inside a browser profile is never touched: ok in $(( $(date +%s) - t0 )) s" \
  bash -c '[[ "$0" == "{\"ok\":true,"* ]] && [ "$1" -lt 20 ]' "$out" "$(( $(date +%s) - t0 ))"
kill "$LOCKER"; wait "$LOCKER" 2>/dev/null
lock_db "$D/.hermes/kanban.db" "$T/lock2"
t0=$(date +%s)
out=$(BACKUP_DB_SECONDS=2 run_backup hot "$STORE/locked2.tar.age")
el=$(( $(date +%s) - t0 ))
echo "      locked kanban.db -> ${out:0:200} (${el} s)"
check "a Hermes database that stays locked fails the backup cleanly within its budget (${el} s), nothing uploaded" \
  bash -c '[[ "$0" == *"\"ok\":false"*"kanban.db was not copied within 2 s"* ]] && [ "$1" -lt 20 ] && [ ! -e "$2" ]' "$out" "$el" "$STORE_DIR/locked2.tar.age"
t0=$(date +%s)
out=$(BACKUP_DB_SECONDS=600 BACKUP_PLAN_SECONDS=3 run_backup hot "$STORE/locked3.tar.age")
el=$(( $(date +%s) - t0 ))
check "the hard limit on the whole copy step holds too (${el} s)" \
  bash -c '[[ "$0" == *"\"ok\":false"*"took longer than 3 s"* ]] && [ "$1" -lt 20 ]' "$out" "$el"
kill "$LOCKER"; wait "$LOCKER" 2>/dev/null
rm -f "$D/.hermes/kanban.db"

# --- format 1 (the OpenClaw image's backups) and others ------------------------------
mkbackup() {   # mkbackup <name> <manifest json>: a backup object with an OpenClaw home in it
  local s=$T/src-$1; mkdir -p "$s/.openclaw/state" "$s/workspace"
  echo '{"agents":{}}' > "$s/.openclaw/openclaw.json"; echo "old notes" > "$s/workspace/MEMORY.md"
  printf '%s\n' "$2" > "$s/FUGAL-BOT-BACKUP.json"
  tar -czf - -C "$s" . | age -r "$RECIPIENT" -o "$STORE_DIR/$1.tar.age"
}
mkbackup f1 '{"format":1,"kind":"cold","created":"2026-12-01T00:00:00.000Z","openclaw":"2026.11.6"}'
mkbackup f3 '{"format":3,"kind":"cold","created":"2026-12-01T00:00:00.000Z"}'
F=$T/from-openclaw; mkdir -p "$F"
out=$(run_restore "$F" "$STORE/f3.tar.age" "$T/identity.txt")
check "a format 3 backup is refused and nothing is unpacked" \
  bash -c '[[ "$0" == *"\"ok\":false"*"format"* ]] && [ -z "$(ls -A "$1")" ]' "$out" "$F"
out=$(run_restore "$F" "$STORE/f1.tar.age" "$T/identity.txt")
check "a format 1 (OpenClaw) backup is restored as it is: ok, format 1" \
  bash -c '[[ "$0" == "{\"ok\":true,\"kind\":\"cold\",\"created\":\"2026-12-01T00:00:00.000Z\","*"\"format\":1}" ]] && [ -s "$1/.openclaw/openclaw.json" ] && [ ! -e "$1/.hermes" ]' "$out" "$F"
out=$(printf '%s\n' "$STORE/f1-cold.tar.age" | BACKUP_DATA_DIR=$F bash "$HERE/backup.sh" cold 2>/dev/null)
check "a restored, not yet migrated OpenClaw directory can still be backed up (cold)" ok_json "$out"

E=$T/empty; mkdir -p "$E"
out=$(printf '%s\n' "$STORE/e.tar.age" | BACKUP_DATA_DIR=$E bash "$HERE/backup.sh" cold 2>/dev/null)
check "an empty directory is never reported as a backup" \
  bash -c '[[ "$0" == *"\"ok\":false"*"does not hold a bot"* ]] && [ ! -e "$1" ]' "$out" "$STORE_DIR/e.tar.age"
out=$(printf '%s\n' "$STORE/x.tar.age" | BACKUP_DATA_DIR=$D BACKUP_AGE_RECIPIENT= bash "$HERE/backup.sh" hot 2>/dev/null)
check "no recipient: refused" bash -c '[[ "$0" == *"\"ok\":false"*"BACKUP_AGE_RECIPIENT"* ]]' "$out"
out=$(printf 'ftp://x\n' | BACKUP_DATA_DIR=$D bash "$HERE/backup.sh" hot 2>/dev/null)
check "a URL that is not http(s): refused" bash -c '[[ "$0" == *"\"ok\":false"*"presigned"* ]]' "$out"
out=$(printf '%s\n' "$STORE/x.tar.age" | BACKUP_DATA_DIR=$D bash "$HERE/backup.sh" warm 2>/dev/null)
check "an unknown kind: usage" bash -c '[[ "$0" == *"\"ok\":false"*"usage"* ]]' "$out"
out=$(printf '%s\n' "$STORE/denied.tar.age" | BACKUP_DATA_DIR=$D bash "$HERE/backup.sh" cold 2>/dev/null)
check "an upload the store refuses (403): not ok" bash -c '[[ "$0" == *"\"ok\":false"*"HTTP 403"* ]]' "$out"

echo "$((N - NF)) of $N checks passed"
exit "$FAILED"
