"""TEST ONLY: read Hermes's state inside the bot container, for scripts/smoke.sh,
scripts/hosted-test.sh and scripts/first-conversation.sh. Read-only.

Run in the bot container as the bot's user, the script on stdin:
  docker compose exec -T bot python3 - <command> [arg] < scripts/hermes-db.py

Commands:
  rows <text>    how many rows, in every SQLite database under $HERMES_HOME
                 (state.db, shared-state.db, response_store.db, ...), hold <text>
  texts <text>   every stored string that holds <text>, JSON-decoded however deep
                 it is stored, as one JSON array
  jobs           the cron jobs ($HERMES_HOME/cron/jobs.json, H:cron/jobs.py:2,99),
                 one JSON object per line
  skills         every SKILL.md under $HERMES_HOME/skills, one relative path per line
  botchat <text> how many user messages in the canonical "Bot Chat" (state.db sessions titled
                 exactly "Bot Chat", H:bots/roster_probe.py BOT_CHAT_TITLE) hold <text>: where
                 a report delivered with deliver "bot-chat" lands
                 (H:cron/scheduler_delivery.py _deliver_to_bot_chat)
"""

import json
import os
import sqlite3
import sys
from pathlib import Path

HOME = Path(os.environ.get("HERMES_HOME") or "/home/node/.hermes")


def databases():
    for p in sorted(HOME.rglob("*.db")):
        if "cache" in p.parts or "logs" in p.parts:
            continue
        yield p


def values():
    """Every non-null value of every row of every table, as text."""
    for db in databases():
        try:
            con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=10)
        except sqlite3.Error:
            continue
        try:
            tables = [r[0] for r in con.execute("select name from sqlite_master where type = 'table'")]
            for t in tables:
                try:
                    for row in con.execute(f'select * from "{t}"'):
                        yield [v.decode("utf-8", "replace") if isinstance(v, bytes) else str(v)
                               for v in row if v is not None]
                except sqlite3.Error:
                    continue
        finally:
            con.close()


def rows(want):
    print(sum(1 for row in values() if any(want in v for v in row)))


def texts(want):
    out = []

    def walk(v, depth):
        if depth > 6 or v is None:
            return
        if isinstance(v, str):
            if want not in v:
                return
            if v not in out:
                out.append(v)
            if v.lstrip()[:1] in ("[", "{", '"'):
                try:
                    walk(json.loads(v), depth + 1)
                except ValueError:
                    pass
        elif isinstance(v, list):
            for x in v:
                walk(x, depth + 1)
        elif isinstance(v, dict):
            for x in v.values():
                walk(x, depth + 1)

    for row in values():
        for v in row:
            walk(v, 0)
    print(json.dumps(out))


def jobs():
    try:
        data = json.loads((HOME / "cron" / "jobs.json").read_text(encoding="utf-8-sig"))
    except (OSError, ValueError):
        return
    items = data.get("jobs", data) if isinstance(data, dict) else data
    if isinstance(items, dict):
        items = [{**v, "id": v.get("id") or k} for k, v in items.items() if isinstance(v, dict)]
    for j in items or []:
        if isinstance(j, dict):
            print(json.dumps(j, separators=(",", ":")))


def skills():
    root = HOME / "skills"
    for p in sorted(root.rglob("SKILL.md")) if root.is_dir() else []:
        print(p.relative_to(root))


def botchat(want):
    n = 0
    db = HOME / "state.db"
    if not db.is_file():
        print(0)
        return
    try:
        con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=10)
        n = con.execute("SELECT COUNT(*) FROM messages m JOIN sessions s ON s.id = m.session_id "
                        "WHERE s.title = 'Bot Chat' AND m.role = 'user' AND instr(m.content, ?) > 0",
                        (want,)).fetchone()[0]
        con.close()
    except sqlite3.Error:
        pass
    print(n)


if __name__ == "__main__":
    cmd, arg = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else "")
    {"rows": lambda: rows(arg), "texts": lambda: texts(arg), "jobs": jobs, "skills": skills,
     "botchat": lambda: botchat(arg)}[cmd]()
