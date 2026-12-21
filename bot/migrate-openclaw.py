"""migrate-openclaw.py: move an OpenClaw bot's state into Hermes, once, offline.

entrypoint.sh runs it as the bot's user (uid 1000), before seed-workspace.mjs
and render-config.py, when ~/.openclaw/openclaw.json exists and the marker
$HERMES_HOME/.fugal-migrated-from-openclaw does not:

    /opt/hermes/.venv/bin/python -I /opt/fugal-bot/migrate-openclaw.py

Exit 0: migrated, or nothing to do. Non-zero: the bot must not start (the log
says why); the next start tries again from the start, so every step is safe to
repeat. It reads only the home directory, makes no network call and no model
call, writes no secret, and deletes nothing it cannot put back: ~/.openclaw is
moved aside to ~/.openclaw-archive-YYYYMMDD (backup.sh keeps it for 30 days),
workspace files that were edited are moved to ~/workspace/old-notes/, and only
files that are byte-for-byte a template we shipped are removed.

What moves where (DESIGN.md section 6.4):
  IDENTITY.md + SOUL.md (workspace)   -> $HERMES_HOME/SOUL.md, if either was
                                         edited; an unedited pair is left for
                                         seed-workspace.mjs to write anew
  USER.md, MEMORY.md (workspace)      -> Hermes's memory files
                                         ($HERMES_HOME/memories/USER.md and
                                         MEMORY.md), as entries within Hermes's
                                         size limits; what does not fit stays
                                         readable in ~/workspace/old-notes/
  memory/*.md, skills/ (workspace)    -> stay where they are; one memory entry
                                         each tells the agent where they are
  AGENTS.md                           -> unedited: removed (the seed writes the
                                         Hermes one); edited: kept as
                                         ~/workspace/AGENTS.openclaw.md, plus a
                                         memory entry pointing at it
  BOOTSTRAP.md                        -> unedited: left (the seed updates it);
                                         edited: moved to old-notes (its tool
                                         names no longer exist)
  scheduled jobs (our fixed names)    -> $HERMES_HOME/scripts/<job>.sh plus a
                                         Hermes job made through Hermes's own job
                                         store; other jobs are listed, not made
  old chats                           -> ~/workspace/old-chats/*.md if the
                                         session store has a shape we know, else
                                         skipped (said in the marker)

Environment: HOME, HERMES_HOME (default $HOME/.hermes), FUGAL_WORKSPACE
(default $HOME/workspace), SEED_HISTORY (default
/opt/fugal-bot/seed-history.json), BOT_DISPLAY_NAME, BOT_EMOJI,
OWNER_WALLET_SS58 (to recognise unedited templates), FUGAL_HERMES_SRC (Hermes's
source, default /opt/hermes), FUGAL_MIGRATE_DATE (YYYYMMDD; tests only).

Standard library only. Every reading of OpenClaw's own files is in a function
marked VERIFY-SPIKE: it was not checked against a real OpenClaw data
directory on the machine that wrote this, so each one skips with a log line
when the file or shape is not what it expects, and never fails the start.
"""

import datetime
import hashlib
import json
import os
import re
import shlex
import shutil
import sqlite3
import sys
import tempfile

ENV = os.environ
HOME = ENV.get("HOME") or "/home/node"
HERMES_HOME = ENV.get("HERMES_HOME") or os.path.join(HOME, ".hermes")
WORKSPACE = ENV.get("FUGAL_WORKSPACE") or os.path.join(HOME, "workspace")
HISTORY = ENV.get("SEED_HISTORY") or "/opt/fugal-bot/seed-history.json"
HERMES_SRC = ENV.get("FUGAL_HERMES_SRC") or "/opt/hermes"
OPENCLAW = os.path.join(HOME, ".openclaw")
MARKER = os.path.join(HERMES_HOME, ".fugal-migrated-from-openclaw")
OLD_NOTES = os.path.join(WORKSPACE, "old-notes")
TASKS = "/opt/fugal-bot/bin/taoq-job"

# Hermes's memory files: entries separated by this, at most this many characters
# in all (H:tools/memory_tool_store.py:25, H:hermes_cli/config_defaults.py:1262-1263).
ENTRY_DELIMITER = "\n\u00a7\n"
USER_LIMIT = 1375
MEMORY_LIMIT = 2200

# Our fixed schedules (bot/seed/AGENTS.md): name -> (script file, taoq
# subcommand, default schedule). "Weekly brief" is an agent job (no script).
JOBS = {
    "daily briefing": ("Daily briefing", "daily-briefing.sh", "briefing", "0 8 * * *"),
    "daily stake report": ("Daily stake report", "daily-stake-report.sh", "stake", "0 8 * * *"),
    "subnet watch": ("Subnet watch", "subnet-watch.sh", "subnet", "0 */6 * * *"),
    "hotkey watch": ("Hotkey watch", "hotkey-watch.sh", "hotkey", "0 */6 * * *"),
    "champion watch": ("Champion watch", "champion-watch.sh", "uids", "0 */6 * * *"),
    "weekly brief": ("Weekly brief", None, None, "0 9 * * 1"),
}
WEEKLY_PROMPT = (
    "Run `taoq week --text` in terminal, read the GitHub links for the top three subjects, and write "
    "a short brief of the week on Bittensor. Quote taoq's names and figures exactly as printed.")
TAOQ_SUBCOMMANDS = {"briefing", "stake", "subnet", "hotkey", "uids", "week", "subnet-brief", "news"}
# One taoq argument: a flag, a number, a list of numbers or an SS58 address.
TAOQ_ARG = re.compile(r"^(--[a-z][a-z-]{0,30}|[A-Za-z0-9][A-Za-z0-9,._:-]{0,63})$")
# A five-field cron expression (names allowed for month and weekday only).
_N = r"(?:\*|\d{1,2}(?:-\d{1,2})?)(?:/\d{1,2})?"
_W = r"(?:\*|(?:\d{1,2}|[A-Za-z]{3})(?:-(?:\d{1,2}|[A-Za-z]{3}))?)(?:/\d{1,2})?"
_CRON = rf"{_N}(?:,{_N})*(?: {_N}(?:,{_N})*){{2}}(?: {_W}(?:,{_W})*){{2}}"
CRON_EXPR = re.compile(rf"^{_CRON}$")
CRON_IN_TEXT = re.compile(rf"(?<![\w*/,-]){_CRON}(?![\w*/,-])")
IANA = re.compile(r"^(UTC|[A-Za-z]+(/[A-Za-z0-9_+-]+){1,2})$")

LOG = []


def log(msg):
    LOG.append(msg)
    print(f"[fugal-bot] migrate: {msg}", file=sys.stderr)


# ---------------------------------------------------------------- small helpers

def read_text(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        return None
    except (OSError, UnicodeDecodeError) as e:
        log(f"cannot read {path} ({e.__class__.__name__}); left as it is")
        return None


def write_atomic(path, text, mode=0o600, keep_old=True):
    """Write text to path through a temporary file; an existing different file
    is kept beside it as <name>.before-migration (never lost), unless
    keep_old is False (our own marker)."""
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    old = read_text(path) if keep_old else None
    if old is not None and old != text:
        aside = unique(path + ".before-migration")
        os.replace(path, aside)
        log(f"{path} already existed; kept as {os.path.basename(aside)}")
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".migrate-")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def unique(path):
    if not os.path.lexists(path):
        return path
    n = 2
    while os.path.lexists(f"{path}-{n}"):
        n += 1
    return f"{path}-{n}"


# Changes to the OpenClaw files themselves are only planned while the Hermes
# files are written, and made after the marker: until then every source is
# where it was, so a run cut short before the marker is simply run again and
# writes the same files (nothing it wrote the first time is lost).
MOVES = []


def plan_remove(path):
    MOVES.append(("remove", path, None))


def plan_old_notes(path):
    MOVES.append(("old-notes", path, None))


def plan_rename(path, dest):
    MOVES.append(("rename", path, dest))


def apply_moves():
    for action, path, dest in MOVES:
        try:
            if action == "remove":
                os.remove(path)
            elif action == "rename":
                os.replace(path, unique(dest))
            else:
                os.makedirs(OLD_NOTES, mode=0o700, exist_ok=True)
                os.replace(path, unique(os.path.join(OLD_NOTES, os.path.basename(path))))
        except FileNotFoundError:
            pass
        except OSError as e:
            log(f"could not {action} {path} ({e}); left where it is")


def name_list(names, limit=250):
    """Job names for a memory entry: cleaned, and at most about `limit`
    characters (each memory entry counts against Hermes's 2200)."""
    out, used = [], 0
    for n in names:
        n = clean(n.replace("\u00a7", " "), 60) or "(no name)"
        if out and used + len(n) + 2 > limit:
            break
        out.append(n)
        used += len(n) + 2
    rest = len(names) - len(out)
    return ", ".join(out) + (f", and {rest} more (all listed in the migration record)" if rest else "")


def sha(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def clean(s, n):
    """seed-workspace.mjs's clean(): one line, no Markdown-structural
    characters, at most n characters."""
    s = re.sub(r"[\x00-\x1f\x7f`<>{}\\]+", " ", s or "")
    return re.sub(r"\s+", " ", s).strip()[:n].strip()


def seed_vars():
    wallet = (ENV.get("OWNER_WALLET_SS58") or "").strip()
    if wallet and not re.fullmatch(r"[1-9A-HJ-NP-Za-km-z]{46,49}", wallet):
        wallet = ""
    return {"NAME": clean(ENV.get("BOT_DISPLAY_NAME"), 64) or "Fugal Bot",
            "EMOJI": clean(ENV.get("BOT_EMOJI"), 16), "OWNER_WALLET": wallet}


def render(text, v):
    """seed-workspace.mjs's render() (keep the two in step)."""
    text = re.sub(r"\{\{([#^])([A-Z_]+)\}\}([\s\S]*?)\{\{/\2\}\}",
                  lambda m: m.group(3) if (m.group(1) == "#") == bool(v.get(m.group(2))) else "", text)
    return re.sub(r"\{\{([A-Z_]+)\}\}", lambda m: v[m.group(1)] if m.group(1) in v else m.group(0), text)


class Shipped:
    """Tells a workspace file we shipped (unedited) from one the user or the
    agent changed: its hash is one recorded by seed-workspace.mjs when it wrote
    the file (~/.openclaw/fugal-seed.json), or a shipped template rendered with
    this bot's values (seed-history.json)."""

    def __init__(self):
        try:
            with open(HISTORY, encoding="utf-8") as f:
                self.history = json.load(f).get("templates", {})
        except (OSError, ValueError) as e:
            log(f"seed history unreadable ({e.__class__.__name__}); every file counts as edited")
            self.history = {}
        self.recorded = self.old_seed_state().get("files", {})
        self.vars = seed_vars()

    @staticmethod
    def old_seed_state():
        # Our own file (bot/seed-workspace.mjs of the OpenClaw image wrote it
        # next to openclaw.json), not OpenClaw's.
        try:
            with open(os.path.join(OPENCLAW, "fugal-seed.json"), encoding="utf-8") as f:
                v = json.load(f)
            return v if isinstance(v, dict) else {}
        except (OSError, ValueError):
            return {}

    def unedited(self, name, text):
        if text is None:
            return False
        h = sha(text)
        rec = self.recorded.get(name)
        if isinstance(rec, dict) and rec.get("sha256") == h:
            return True
        return any(sha(render(t, self.vars)) == h for t in self.history.get(name, []))


# ------------------------------------------------------------- memory entries

def entries_from_markdown(text, drop=()):
    """A workspace notes file as Hermes memory entries: one per bullet, one per
    other paragraph; headings and our template's boilerplate lines dropped."""
    out, para = [], []

    def flush():
        if para:
            out.append(" ".join(para).strip())
            para.clear()
    for raw in (text or "").splitlines():
        line = raw.strip()
        if not line or line == "\u00a7":
            flush()
        elif line.startswith("#") or any(line.startswith(d) for d in drop):
            flush()
        elif re.match(r"^([-*+]|\d+[.)])\s+", line):
            flush()
            para.append(re.sub(r"^([-*+]|\d+[.)])\s+", "", line))
        else:
            para.append(line)
    flush()
    return [e for e in out if e]


def fit(entries, limit, first=()):
    """`first` (always kept, in order) then, in order, each of `entries` that
    still fits in `limit` characters joined. Returns (kept, left_out). An entry
    longer than the limit never fits (Hermes refuses to rewrite a file holding
    one); left-out entries stay readable in old-notes."""
    kept, left = list(first), []
    room = lambda extra: len(ENTRY_DELIMITER.join(kept + [extra]))
    for e in entries:
        if e in kept:
            continue
        if room(e) <= limit:
            kept.append(e)
            continue
        left.append(e)
    return kept, left


# -------------------------------------------------------- OpenClaw's own files

def sqlite_copy(path):
    """Open a private copy of an SQLite file (and its -wal), so the original is
    never written, locked or checkpointed. None if it cannot be read."""
    if not os.path.isfile(path):
        return None, None
    tmp = tempfile.mkdtemp(prefix="migrate-db-")
    try:
        dst = os.path.join(tmp, "db")
        shutil.copy2(path, dst)
        for suffix in ("-wal", "-shm"):
            if os.path.isfile(path + suffix):
                shutil.copy2(path + suffix, dst + suffix)
        con = sqlite3.connect(dst)
        con.execute("select count(*) from sqlite_master").fetchone()
        return con, tmp
    except (OSError, sqlite3.Error) as e:
        log(f"cannot open {path} ({e.__class__.__name__}: {e})")
        shutil.rmtree(tmp, ignore_errors=True)
        return None, None


def read_openclaw_jobs():
    """OpenClaw's scheduled jobs: [{"name", "enabled", "job": job_json}] or None.

    # Verified in the Step 4 room on a real format-1 backup of OpenClaw 2026.11.7 (hosted-test
    # upgrade: "source": "OpenClaw's cron store"). Table cron_jobs (job_id, name, enabled, payload_kind,
    # job_json, state_json) in ~/.openclaw/state/openclaw.sqlite, job_json
    # holding {schedule: {kind: "cron", expr, tz}, payload: {kind: "script",
    # script} | {kind: "agentTurn", message}}. Read this way by our own
    # container tests against OpenClaw 2026.11.6 (scripts/first-conversation.sh
    # fc_job, docs/TAOQ.md "Schedules"), not checked on a real format-1 backup.
    """
    path = os.path.join(OPENCLAW, "state", "openclaw.sqlite")
    con, tmp = sqlite_copy(path)
    if con is None:
        log("no readable OpenClaw cron store; jobs come from MEMORY.md")
        return None
    try:
        rows = con.execute("select name, enabled, job_json from cron_jobs").fetchall()
    except sqlite3.Error as e:
        log(f"OpenClaw cron store has another shape ({e}); jobs come from MEMORY.md")
        return None
    finally:
        con.close()
        shutil.rmtree(tmp, ignore_errors=True)
    jobs = []
    for name, enabled, job_json in rows:
        try:
            job = json.loads(job_json or "{}")
        except (TypeError, ValueError):
            job = {}
        if not isinstance(job, dict):
            job = {}
        jobs.append({"name": str(name or job.get("name") or ""), "enabled": enabled not in (0, "0", False),
                     "job": job})
    return jobs


def openclaw_session_messages():
    """Old chats: {session: [(role, text), ...]} or None with the reason.

    # Verified in the Step 4 room (real OpenClaw 2026.11.7 data: both chats exported). The agent's sessions are in
    # ~/.openclaw/agents/main/agent/openclaw-agent.sqlite (scripts/
    # first-conversation.sh reads it), but its tables are not known here. This
    # looks for one table with a role, a text and a session column; anything
    # else is skipped (J2: chats may start fresh).
    """
    path = os.path.join(OPENCLAW, "agents", "main", "agent", "openclaw-agent.sqlite")
    con, tmp = sqlite_copy(path)
    if con is None:
        return None, "no readable session store"
    try:
        for (table,) in con.execute("select name from sqlite_master where type = 'table'").fetchall():
            cols = [r[1] for r in con.execute(f'pragma table_info("{table}")')]
            pick = lambda names: next((c for c in names if c in cols), None)
            role, text = pick(("role",)), pick(("content", "text", "body"))
            sess = pick(("session_id", "session_key", "sessionKey", "conversation_id"))
            if not (role and text and sess):
                continue
            order = pick(("created_at", "ts", "timestamp", "seq", "id")) or "rowid"
            out = {}
            for s, r, t in con.execute(f'select "{sess}", "{role}", "{text}" from "{table}" order by "{order}"'):
                if r in ("user", "assistant") and (t := message_text(t)):
                    out.setdefault(str(s), []).append((r, t))
            return out, None
        return None, "session store has no table of a shape this version knows"
    except sqlite3.Error as e:
        return None, f"session store unreadable ({e})"
    finally:
        con.close()
        shutil.rmtree(tmp, ignore_errors=True)


def message_text(v):
    """Plain text of a stored message: a string, or JSON content parts."""
    if isinstance(v, bytes):
        v = v.decode("utf-8", "replace")
    if not isinstance(v, str):
        return ""
    s = v.strip()
    if s[:1] in "[{":
        try:
            parts = json.loads(s)
            parts = parts if isinstance(parts, list) else [parts]
            return "\n".join(p.get("text", "") for p in parts if isinstance(p, dict) and p.get("type", "text") == "text").strip()
        except ValueError:
            pass
    return s


# ----------------------------------------------------------------- the steps

def migrate_identity(shipped, report):
    ident_p, soul_p = os.path.join(WORKSPACE, "IDENTITY.md"), os.path.join(WORKSPACE, "SOUL.md")
    ident, soul = read_text(ident_p), read_text(soul_p)
    if ident is None and soul is None:
        report["soul"] = "none (seeded)"
        return
    edited = [n for n, t in (("IDENTITY.md", ident), ("SOUL.md", soul))
              if t is not None and not shipped.unedited(n, t)]
    if edited:
        body = [re.sub(r"\A#[^\n]*\n+", "", t.strip() + "\n").strip() for t in (ident, soul) if t]
        write_atomic(os.path.join(HERMES_HOME, "SOUL.md"), "# SOUL.md - Who you are\n\n" + "\n\n".join(body) + "\n")
        report["soul"] = "migrated (" + ", ".join(edited) + " edited)"
    else:
        report["soul"] = "unedited (seeded)"
    for p, t, name in ((ident_p, ident, "IDENTITY.md"), (soul_p, soul, "SOUL.md")):
        if t is None:
            continue
        if shipped.unedited(name, t):
            plan_remove(p)
        else:
            plan_old_notes(p)


def migrate_agents_and_bootstrap(shipped, report, pointers):
    p = os.path.join(WORKSPACE, "AGENTS.md")
    t = read_text(p)
    if t is None:
        report["agents"] = "none"
    elif shipped.unedited("AGENTS.md", t):
        plan_remove(p)
        report["agents"] = "unedited (replaced by the seed)"
    else:
        dest = unique(os.path.join(WORKSPACE, "AGENTS.openclaw.md"))
        plan_rename(p, dest)
        report["agents"] = f"edited (kept as {os.path.basename(dest)})"
        pointers.append(f"Your own house notes from before the upgrade are in ~/workspace/{os.path.basename(dest)}; "
                        "the tool names in it no longer exist, AGENTS.md has the current ones.")
    p = os.path.join(WORKSPACE, "BOOTSTRAP.md")
    t = read_text(p)
    if t is None:
        report["bootstrap"] = "retired"
    elif shipped.unedited("BOOTSTRAP.md", t):
        report["bootstrap"] = "unedited (updated by the seed)"
    else:
        plan_old_notes(p)
        report["bootstrap"] = "edited (moved to old-notes)"


def migrate_memory(shipped, report, pointers, jobs_note):
    user_p, mem_p = os.path.join(WORKSPACE, "USER.md"), os.path.join(WORKSPACE, "MEMORY.md")
    user, mem = read_text(user_p), read_text(mem_p)
    moved = False
    user_entries = []
    if user is not None and not shipped.unedited("USER.md", user):
        user_entries = entries_from_markdown(user, drop=("Stable facts and preferences",))
    if user_entries:
        kept, left = fit(user_entries, USER_LIMIT)
        write_atomic(os.path.join(HERMES_HOME, "memories", "USER.md"), ENTRY_DELIMITER.join(kept))
        report["user"] = f"{len(kept)} entries" + (f", {len(left)} left out (old-notes)" if left else "")
        moved |= bool(left)
    else:
        report["user"] = "unedited or empty (seeded)"
    if user is not None:
        if shipped.unedited("USER.md", user):
            plan_remove(user_p)
        else:
            plan_old_notes(user_p)
            moved = True
    mem_entries = entries_from_markdown(mem) if mem is not None else []
    if mem is not None:
        plan_old_notes(mem_p)
        moved = True
    daily = sorted(f for f in os.listdir(os.path.join(WORKSPACE, "memory"))
                   if f.endswith(".md")) if os.path.isdir(os.path.join(WORKSPACE, "memory")) else []
    if daily:
        pointers.append(f"Daily notes from before the upgrade: ~/workspace/memory/ ({daily[0][:-3]} to {daily[-1][:-3]}).")
    skills = os.path.join(WORKSPACE, "skills")
    if os.path.isdir(skills) and any(os.path.isfile(os.path.join(skills, d, "SKILL.md")) for d in os.listdir(skills)):
        pointers.append("Skills you wrote before the upgrade are in ~/workspace/skills/; save again with skill_manage "
                        "any you still use (their tool names may be old).")
    if moved:
        pointers.insert(0, "Notes from before the upgrade (USER.md, MEMORY.md as they were) are in "
                           "~/workspace/old-notes/: read them when a question may need them.")
    first, _ = fit(pointers + jobs_note, MEMORY_LIMIT)   # short by construction; never over the limit
    kept, left = fit(mem_entries, MEMORY_LIMIT, first=first)
    write_atomic(os.path.join(HERMES_HOME, "memories", "MEMORY.md"), ENTRY_DELIMITER.join(kept))
    report["memory"] = f"{len(kept)} entries" + (f", {len(left)} left out (old-notes)" if left else "")


def job_command(job):
    """taoq's arguments from an OpenClaw job (script or agentTurn payload, or a
    MEMORY.md line), or None. Only an allow-listed subcommand and plain
    arguments pass: the result goes into a shell script."""
    payload = job.get("payload") if isinstance(job.get("payload"), dict) else {}
    hay = "\n".join(str(v or "") for v in (payload.get("script"), payload.get("message"), job.get("command")))
    m = re.search(r"\btaoq\s+([^\"`\n]*?--text(?:\s+--[a-z-]+(?:\s+\d+(?:\.\d+)?)?)*)(?![\w-])", hay)
    if not m:
        return None
    args = m.group(1).split()
    if not args or args[0] not in TAOQ_SUBCOMMANDS or not all(TAOQ_ARG.match(a) for a in args):
        return None
    return args


def job_schedule(job, default):
    s = job.get("schedule") if isinstance(job.get("schedule"), dict) else {}
    kind = s.get("kind", "cron")
    if kind != "cron":
        return None, None, f"schedule kind {kind!r}"
    expr = str(s.get("expr") or default).strip()
    tz = str(s.get("tz") or "").strip() or None
    if not CRON_EXPR.match(expr):
        return None, None, f"schedule {expr!r}"
    if tz and not IANA.match(tz):
        tz = None
    return expr, tz, None


def jobs_from_memory(text, tz_hint):
    """The fallback: BOOTSTRAP.md had the bot write each job into MEMORY.md
    (name, id, schedule, exact command). One job per line that names one of
    ours and holds a taoq command."""
    found = {}
    for line in (text or "").splitlines():
        low = line.lower()
        key = next((k for k in JOBS if k in low), None)
        if not key or key in found:
            continue
        expr = CRON_IN_TEXT.search(line)
        tz = re.search(r"\b(UTC|[A-Z][A-Za-z]+/[A-Za-z_]+(?:/[A-Za-z_]+)?)\b", line)
        found[key] = {"name": JOBS[key][0], "enabled": True, "job": {
            "command": line,
            "payload": {"message": line if key == "weekly brief" else ""},
            "schedule": {"kind": "cron", "expr": expr.group(0) if expr else JOBS[key][3],
                         "tz": tz.group(1) if tz else tz_hint}}}
    return list(found.values())


def hermes_job_store():
    """Hermes's own job store: (create_job, list_jobs), or None.

    # Verified in the Step 4 room (the migrated "Daily briefing" job was made and listed).
    # cron.jobs.create_job / list_jobs from Hermes's source
    # tree (H:cron/jobs.py:1781-1960), importable on the Hermes venv with
    # /opt/hermes on sys.path (the image installs with --no-install-project,
    # H:Dockerfile:307-309) and croniter present. Check in a room that a job
    # made here shows in `cronjob_manage list` and fires.
    """
    if HERMES_SRC not in sys.path:
        sys.path.insert(0, HERMES_SRC)
    try:
        from cron import jobs
        return jobs.create_job, jobs.list_jobs
    except Exception as e:  # any import failure: jobs are listed for the agent instead
        log(f"Hermes's job store cannot be loaded ({e.__class__.__name__}: {e}); jobs listed, not made")
        return None


def migrated_job_deliver(script):
    """Where a migrated job reports.

    A report or watch (a no-agent script job): "bot-chat", the web chat's canonical Bot Chat. At
    every gateway start report-delivery.py moves these jobs to "telegram" (the owner's own chat)
    while Telegram is connected, and back when it is not (DESIGN default, flagged for Jack, BOARD.md).
    The Inbox refuses no-agent jobs (H:cron/inbox.py script_job_error). A quiet tick sends nothing
    (empty stdout: H:cron/scheduler.py _run_no_agent_job).
    The weekly brief (an agent job): "origin". With no origin, Hermes sends it to a home channel,
    Telegram's when connected (H:cron/scheduler_delivery.py _resolve_single_delivery_target), and
    otherwise only keeps the output.
    """
    return "bot-chat" if script else "origin"


def migrate_jobs(report, tz_hint):
    """Returns the memory entries about jobs."""
    source = "OpenClaw's cron store"
    jobs = read_openclaw_jobs()
    if jobs is None:
        source = "MEMORY.md"
        jobs = jobs_from_memory(read_text(os.path.join(WORKSPACE, "MEMORY.md")), tz_hint)
    plan, unknown = [], []
    for j in jobs:
        key = j["name"].strip().lower()
        if key not in JOBS:
            unknown.append(f"{j['name'] or '(no name)'}")
            continue
        name, script, sub, default = JOBS[key]
        expr, tz, why = job_schedule(j["job"], default)
        args = job_command(j["job"]) if script else None
        if why or (script and (not args or args[0] != sub)):
            unknown.append(f"{name} ({why or 'command not recognised'})")
            continue
        plan.append((name, script, args, expr, tz, j["enabled"]))
    store = hermes_job_store() if plan else None
    existing = set()
    if store:
        try:
            existing = {str(x.get("name", "")).lower() for x in store[1](include_disabled=True)}
        except Exception as e:
            log(f"cannot list Hermes's jobs ({e}); making them anyway")
    made, pending = [], []
    for name, script, args, expr, tz, enabled in plan:
        if script:
            write_atomic(os.path.join(HERMES_HOME, "scripts", script),
                         f"#!/bin/sh\nexec {TASKS} {' '.join(shlex.quote(a) for a in args)}\n", mode=0o700)
        if not store:
            pending.append(name)
            continue
        if name.lower() in existing:
            made.append(name)
            continue
        try:
            store[0](prompt="" if script else WEEKLY_PROMPT, schedule=expr, name=name,
                     deliver=migrated_job_deliver(script), script=script, no_agent=bool(script), timezone=tz,
                     wrap_response=False if script else None,
                     **({} if enabled else {"paused": True, "paused_reason": "Paused before the upgrade."}))
            made.append(name)
        except Exception as e:
            log(f"Hermes refused job {name!r} ({e.__class__.__name__}: {e})")
            pending.append(name)
    report["jobs"] = {"source": source, "made": made, "pending": pending, "not_converted": unknown,
                      "deliver": migrated_job_deliver(True)}
    notes = []
    if made:
        notes.append("Jobs moved from before the upgrade: " + name_list(made) + ". Reports go to Telegram when it "
                     "is connected, else to Bot Chat in the web chat; tell the user so in one line the next time "
                     "they write.")
    if pending:
        notes.append("Jobs from before the upgrade still to be made again (as AGENTS.md says): " + name_list(pending) + ".")
    if unknown:
        notes.append("Jobs from before the upgrade that were not carried over (ask the user whether to make them "
                     "again): " + name_list(unknown) + ".")
    return notes


def export_old_chats(report):
    sessions, why = openclaw_session_messages()
    if sessions is None:
        report["old_chats"] = {"skipped": why}
        return
    out = os.path.join(WORKSPACE, "old-chats")
    total, written = 0, 0
    for i, (sid, msgs) in enumerate(sorted(sessions.items()), 1):
        text = "".join(f"**{r}:** {t}\n\n" for r, t in msgs)
        total += len(text)
        if written >= 500 or total > 5_000_000:
            report["old_chats"] = {"exported": written, "dir": "~/workspace/old-chats", "stopped": "too large"}
            return
        safe = re.sub(r"[^A-Za-z0-9._-]+", "-", sid)[:60].strip("-.") or "session"
        write_atomic(os.path.join(out, f"{i:03d}-{safe}.md"), f"# Chat from before the upgrade ({sid})\n\n" + text)
        written += 1
    report["old_chats"] = {"exported": written, "dir": "~/workspace/old-chats"}


def carry_seed_state():
    """Hand seed-workspace.mjs the hashes it recorded for the workspace files
    that stay where they were (AGENTS.md, BOOTSTRAP.md)."""
    new = os.path.join(HERMES_HOME, "fugal-seed.json")
    files = Shipped.old_seed_state().get("files", {})
    keep = {k: v for k, v in files.items() if k in ("AGENTS.md", "BOOTSTRAP.md") and isinstance(v, dict)}
    if keep and not os.path.exists(new):
        write_atomic(new, json.dumps({"version": 1, "files": keep}) + "\n")


# The desktop browser's logins: OpenClaw kept one Chromium profile at
# ~/.openclaw/browser/<name>/user-data (default name "openclaw", read from the 2026.11.6 release
# image in the Step 4 room); Hermes's is the fixed browser.user_data_dir ~/.hermes/browser-profile
# (render-config.py). Copied without caches and runtime lock files; the source is never touched
# (it goes to the archive with the rest of ~/.openclaw). Hermes's Chromium (158) is newer than
# OpenClaw's (156): Chromium upgrades an older profile in place. On Linux without a keyring both
# encrypt cookies with the same built-in key, so the logins stay readable.
BROWSER_PROFILE = os.path.join(HERMES_HOME, "browser-profile")
BROWSER_SKIP_NAMES = {"Cache", "Code Cache", "GPUCache", "GPUPersistentCache", "DawnWebGPUCache", "DawnGraphiteCache",
                      "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "component_crx_cache",
                      "extensions_crx_cache", "OptimizationGuideModelsManifest", "optimization_guide_model_store",
                      "Safe Browsing", "Crashpad", "CacheStorage", "ScriptCache", "DevToolsActivePort", "lockfile"}
BROWSER_SKIP_PREFIXES = ("Singleton", "BrowserMetrics", ".org.chromium.")


def openclaw_browser_profile():
    """OpenClaw's profile directory, or None: the default one, else the most recently used."""
    root = os.path.join(OPENCLAW, "browser")
    default = os.path.join(root, "openclaw", "user-data")
    if os.path.isdir(default) and not os.path.islink(default):
        return default
    found = []
    try:
        for name in os.listdir(root):
            d = os.path.join(root, name, "user-data")
            if os.path.isdir(d) and not os.path.islink(d):
                found.append((os.path.getmtime(d), d))
    except OSError:
        return None
    return max(found)[1] if found else None


def migrate_browser_profile(report):
    """Copy OpenClaw's Chromium profile (logins, cookies, settings) to Hermes's. Never fatal."""
    src = openclaw_browser_profile()
    if src is None:
        report["browser_profile"] = "none"
        return
    if os.path.isdir(BROWSER_PROFILE) and os.listdir(BROWSER_PROFILE):
        report["browser_profile"] = "kept the existing Hermes profile"
        log("browser profile: Hermes already has one; OpenClaw's stays in the archive")
        return

    def skip(_dir, names):
        return [n for n in names if n in BROWSER_SKIP_NAMES or n.startswith(BROWSER_SKIP_PREFIXES)]

    tmp = BROWSER_PROFILE + ".migrating"
    shutil.rmtree(tmp, ignore_errors=True)
    try:
        # symlinks=True: a link is copied as a link, never followed out of the profile.
        shutil.copytree(src, tmp, symlinks=True, ignore=skip)
        os.chmod(tmp, 0o700)
        if os.path.isdir(BROWSER_PROFILE):
            os.rmdir(BROWSER_PROFILE)   # empty (checked above)
        os.replace(tmp, BROWSER_PROFILE)
    except (OSError, shutil.Error) as e:
        shutil.rmtree(tmp, ignore_errors=True)
        log(f"browser profile not carried over ({e.__class__.__name__}); the browser starts with a fresh one")
        report["browser_profile"] = f"skipped: {e.__class__.__name__}"
        return
    rel = os.path.relpath(src, HOME)
    report["browser_profile"] = f"copied from ~/{rel}"
    log(f"browser profile: copied from ~/{rel} (logins and cookies; caches left out)")


def tz_from_user(text):
    m = re.search(r"Time zone:\s*`?([A-Za-z_]+/[A-Za-z0-9_+/-]+|UTC)`?", text or "")
    return m.group(1) if m else None


def main():
    if os.path.exists(MARKER):
        print("[fugal-bot] migrate: already done (marker present); nothing to do")
        return 0
    if not os.path.isfile(os.path.join(OPENCLAW, "openclaw.json")):
        print("[fugal-bot] migrate: no OpenClaw data; nothing to do")
        return 0
    os.environ["HERMES_HOME"] = HERMES_HOME
    for d in (HERMES_HOME, os.path.join(HERMES_HOME, "memories"), os.path.join(HERMES_HOME, "scripts")):
        os.makedirs(d, mode=0o700, exist_ok=True)
    os.makedirs(WORKSPACE, mode=0o700, exist_ok=True)
    today = ENV.get("FUGAL_MIGRATE_DATE") or datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d")
    report = {"from": "openclaw", "when": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")}
    shipped = Shipped()
    pointers = []

    tz_hint = tz_from_user(read_text(os.path.join(WORKSPACE, "USER.md")))
    try:   # jobs first: the MEMORY.md fallback reads the file before it moves
        jobs_note = migrate_jobs(report, tz_hint)
    except Exception as e:   # never block the start on schedules
        log(f"schedules not migrated ({e.__class__.__name__}: {e})")
        report["jobs"] = {"error": str(e)}
        jobs_note = ["Jobs from before the upgrade could not be carried over; ask the user which to make again."]
    migrate_identity(shipped, report)
    migrate_agents_and_bootstrap(shipped, report, pointers)
    migrate_memory(shipped, report, pointers, jobs_note)
    try:
        export_old_chats(report)
    except Exception as e:
        report["old_chats"] = {"skipped": f"{e.__class__.__name__}: {e}"}
    carry_seed_state()
    try:
        migrate_browser_profile(report)
    except Exception as e:   # never block the start on the browser
        log(f"browser profile not carried over ({e.__class__.__name__}: {e})")
        report["browser_profile"] = f"skipped: {e.__class__.__name__}"

    archive = unique(os.path.join(HOME, f".openclaw-archive-{today}"))
    report["archive"] = "~/" + os.path.basename(archive)
    report["log"] = LOG
    if ENV.get("FUGAL_MIGRATE_TEST_CRASH") == "before-marker":   # tests only
        raise RuntimeError("test crash before the marker")
    # The marker first, then the moves: a crash in between leaves OpenClaw files
    # in place (harmless) rather than moved files and no marker (a "new" bot,
    # or a second run that no longer finds what the first one migrated).
    write_atomic(MARKER, json.dumps(report, indent=1) + "\n")
    logged = len(LOG)
    apply_moves()
    try:
        os.rename(OPENCLAW, archive)
    except OSError as e:
        log(f"could not move ~/.openclaw aside ({e}); it stays where it is")
        report["archive"] = f"failed: {e}"
    if len(LOG) != logged:
        report["log"] = LOG
        write_atomic(MARKER, json.dumps(report, indent=1) + "\n", keep_old=False)
    jobs = report.get("jobs", {})
    print("[fugal-bot] migrated from OpenClaw: " + ", ".join([
        f"soul={report.get('soul')}", f"user={report.get('user')}", f"memory={report.get('memory')}",
        f"agents={report.get('agents')}", f"jobs made={len(jobs.get('made', []))} pending={len(jobs.get('pending', []))}"
        f" not converted={len(jobs.get('not_converted', []))}", f"old chats={report.get('old_chats')}",
        f"archive={report['archive']}"]))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:
        print(f"[fugal-bot] migrate: FAILED ({e.__class__.__name__}: {e}); the bot does not start until this is fixed",
              file=sys.stderr)
        sys.exit(1)
