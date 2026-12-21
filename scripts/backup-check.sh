#!/bin/bash
# TEST ONLY: the second half of the backup round trip in scripts/smoke.sh.
# Runs inside a throwaway container made from the bot image, as the bot's
# user, with an EMPTY volume at /home/node and no network but loopback. The
# smoke test hands it one directory (argument 1) holding:
#   hot.tar.age     the object backup.sh uploaded from the running bot
#   identity.txt    the age identity it was encrypted to (a throwaway test key)
#   canary.txt      the contents of ~/workspace/backup-canary.txt at backup time
#   object-store.py the throwaway PUT/GET server
# It checks that the object is unreadable without the identity, restores it,
# then takes a cold backup of the restored (stopped) data directory and
# restores that one over the top with --force.
# Every check is part of the release test "D18 backup" and is named so.
# Prints PASS/FAIL lines; exits 1 if any check failed.
set -u
IN=$1
cd "$IN" || exit 1
DATA=${HOME:-/home/node}
BIN=/opt/fugal-bot
export BACKUP_ALLOW_INSECURE_URL=1   # the store is plain http on loopback
STORE=http://127.0.0.1:18999
FAILED=0
pass() { echo "PASS  D18 backup: $*"; }
fail() { echo "FAIL  D18 backup: $*"; FAILED=1; }
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
ok_json() { [[ "$1" == '{"ok":true,'*'}' ]] && [ "$(printf '%s\n' "$1" | wc -l)" = 1 ]; }
# Files in the data directory, not counting the shell start-up files Docker
# copies from the image into a new named volume.
files() { find "$DATA" ! -type d ! -name .bashrc ! -name .profile ! -name .bash_logout | wc -l; }

mkdir store && cp hot.tar.age store/hot.tar.age
python3 -I object-store.py 127.0.0.1 18999 "$IN/store" &
SERVER=$!
trap 'kill "$SERVER" 2>/dev/null' EXIT
for _ in $(seq 1 50); do curl -q -s -o /dev/null "$STORE/none" && break; sleep 0.2; done
CANARY=$(cat canary.txt)

# --- the object cannot be read without the identity ---------------------------
check "the uploaded object is an age file, not a plain archive" \
  test "$(head -c 21 hot.tar.age)" = "age-encryption.org/v1"
check "a file written before the backup cannot be found in the object as stored" \
  bash -c '! grep -a -q -F -- "$0" hot.tar.age' "$CANARY"
age-keygen -o other-identity.txt 2>/dev/null
check "another age identity cannot decrypt it" \
  bash -c '! age -d -i other-identity.txt hot.tar.age >/dev/null 2>&1'
out=$(printf '%s\n' "$STORE/hot.tar.age" | "$BIN/restore.sh" other-identity.txt 2>/dev/null)
echo "      restore with the wrong identity -> ${out:0:160}"
check "restore.sh with the wrong identity fails and leaves the empty volume empty" \
  bash -c '[[ "$0" == *"\"ok\":false"*"decrypt"* ]] && [ "$1" = 0 ]' "$out" "$(files)"

# --- restore into the empty volume ---------------------------------------------
out=$(printf '%s\n' "$STORE/hot.tar.age?X-Amz-Signature=smoke-signature" | "$BIN/restore.sh" identity.txt 2>&1)
echo "      restore -> ${out:0:300}"
check "restore.sh into the empty volume: one line of JSON, ok" ok_json "$out"
check "restore.sh did not print the URL" bash -c '[[ "$0" != *smoke-signature* && "$0" != *127.0.0.1:18999* ]]' "$out"
check "the file written before the backup is back, unchanged ($(cat "$DATA/workspace/backup-canary.txt" 2>&1))" \
  test "$(cat "$DATA/workspace/backup-canary.txt" 2>/dev/null)" = "$CANARY"
check "Hermes's config and the workspace files are back" \
  test -s "$DATA/.hermes/config.yaml" -a -s "$DATA/workspace/AGENTS.md"
# Before anything opens them: no -wal or -shm next to a restored database.
check "no -wal or -shm file was carried over (each database was copied whole)" \
  test -z "$(find "$DATA/.hermes" -name '*.db-wal' -size +0 -o -name '*.db-shm' 2>/dev/null | head -1)"
# Hermes's SQLite databases (state.db, shared-state.db, response_store.db, ...):
# the hot backup copies them with sqlite3's backup API (DESIGN §6.3).
integrity=$(python3 -I - "$DATA/.hermes" <<'PY' 2>/dev/null
import pathlib, sqlite3, sys
found = [p for p in pathlib.Path(sys.argv[1]).rglob("*.db") if "cache" not in p.parts]
bad = 0
for p in found:
    try:
        con = sqlite3.connect(f"file:{p}?mode=ro&immutable=1", uri=True)   # immutable: writes no -shm
        bad += con.execute("PRAGMA integrity_check").fetchone()[0] != "ok"
        con.close()
    except sqlite3.Error:
        bad += 1
print(f"{len(found)} databases, {bad} damaged")
PY
)
check "the restored Hermes databases pass SQLite's integrity check ($integrity)" \
  bash -c '[[ "$0" =~ ^[1-9][0-9]*\ databases,\ 0\ damaged$ ]]' "$integrity"
# ~/.hermes/cache/ keeps only the media sent to or from the user and the citations ledger
# (bot/backup.sh KEPT_CACHE); anything else under it is a cache that must not come back.
stray_cache=$(find "$DATA/.hermes/cache" -mindepth 1 -maxdepth 1 2>/dev/null |
  grep -v -E '/(images|audio|videos|documents|screenshots|citations|generated)$' | sed "s|^$DATA/||" | head -5 | tr '\n' ' ')
check "caches, logs and the VNC password were not carried over (other cache entries: ${stray_cache:-none})" \
  bash -c '[ ! -e "$0/.cache" ] && [ ! -e "$0/.vnc" ] && [ ! -e "$0/.hermes/logs" ] && [ -z "$1" ] && [ ! -e "$0/FUGAL-BOT-BACKUP.json" ]' "$DATA" "$stray_cache"
check "every restored file belongs to the bot's user" \
  test -z "$(find "$DATA" ! -uid "$(id -u)" -print -quit)"

out=$(printf '%s\n' "$STORE/hot.tar.age" | "$BIN/restore.sh" identity.txt 2>/dev/null)
check "a second restore into the now filled directory is refused without --force" \
  bash -c '[[ "$0" == *"\"ok\":false"*"not empty"* ]]' "$out"
out=$(printf '%s\n' "$STORE/missing.tar.age" | "$BIN/restore.sh" --force identity.txt 2>/dev/null)
check "a missing object fails cleanly, and --force has deleted nothing by then" \
  bash -c '[[ "$0" == *"\"ok\":false"*"HTTP 404"* ]] && [ "$(cat "$1/workspace/backup-canary.txt" 2>/dev/null)" = "$2" ]' "$out" "$DATA" "$CANARY"

# --- cold backup of the restored, stopped data directory, and back again -------
out=$(printf '%s\n' "$STORE/cold.tar.age?X-Amz-Signature=smoke-signature" | "$BIN/backup.sh" cold 2>&1)
echo "      cold backup -> ${out:0:300}"
check "backup.sh cold on the stopped data directory: one line of JSON, ok" ok_json "$out"
sum=$(sha256sum store/cold.tar.age 2>/dev/null | cut -d' ' -f1)
check "its sha256 and size are those of the stored object" \
  bash -c '[ -n "$1" ] && [[ "$0" == *"\"sha256\":\"$1\""*  && "$0" == *"\"bytes\":$2,"* ]]' "$out" "$sum" "$(stat -c %s store/cold.tar.age 2>/dev/null)"
echo "stray" > "$DATA/stray-file.txt"
out=$(printf '%s\n' "$STORE/cold.tar.age" | "$BIN/restore.sh" --force identity.txt 2>&1)
echo "      restore --force from the cold backup -> ${out:0:300}"
check "restore.sh --force from the cold backup: ok, kind cold" bash -c '[[ "$0" == "{\"ok\":true,\"kind\":\"cold\","* ]]' "$out"
check "--force replaced what was there (a stray file is gone, the earlier file is back)" \
  bash -c '[ ! -e "$0/stray-file.txt" ] && [ "$(cat "$0/workspace/backup-canary.txt" 2>/dev/null)" = "$1" ]' "$DATA" "$CANARY"

exit "$FAILED"
