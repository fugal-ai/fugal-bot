"""Points the bot's report and watch jobs at the owner's chat, before every gateway start.

Run by start-hermes.sh as uid 1000 on Hermes's Python (-I), after render-config.py and after the
Telegram settings are worked out, while the gateway is not running. Never stops a start: anything
that goes wrong is one log line and exit 0.

Where a report goes (DESIGN default, flagged for Jack in BOARD.md):
  - Telegram connected (a bot token and at least one owner id): "telegram", the home channel,
    which start-hermes.sh sets to the owner's own chat (TELEGRAM_HOME_CHANNEL). The report arrives
    verbatim, with no model call.
  - otherwise: "bot-chat", the canonical "Bot Chat" in the web chat (Hermes makes it at the first
    delivery). Each report becomes one agent turn there (H:cron/scheduler_delivery.py
    bot_chat_message, _deliver_to_bot_chat). A quiet tick costs nothing: a no-agent job whose
    script prints nothing is a silent run and delivers nothing (H:cron/scheduler.py
    _run_no_agent_job, SILENT_MARKER; _save_compose_deliver).
The Inbox is not possible: it refuses no-agent jobs (H:cron/inbox.py script_job_error).

Telegram is connected or not for the whole life of a gateway process (the token comes from the
controller's environment), so setting the jobs here, at every start, follows it: a job made in the
web chat while Telegram is on, and every job when Telegram is added or removed, is pointed at the
right place at the next start.

Only our jobs are touched: no-agent jobs whose script runs /opt/fugal-bot/bin/taoq-job (as
AGENTS.md and migrate-openclaw.py make them), and only when their delivery is one of ours or
Hermes's defaults ("telegram", "bot-chat", "origin", "local", none). A delivery the owner chose
(a named chat, "all", a room) is left alone. Changed through Hermes's own job store
(H:cron/jobs.py list_jobs, update_job).
"""
from __future__ import annotations

import os
import re
import sys

ENV = os.environ
HERMES_SRC = ENV.get("FUGAL_HERMES_SRC") or "/opt/hermes"
HERMES_HOME = ENV.get("HERMES_HOME") or os.path.join(ENV.get("HOME") or "/home/node", ".hermes")
TASKS = "/opt/fugal-bot/bin/taoq-job"
OURS = frozenset({"telegram", "bot-chat", "origin", "local", ""})
_ID = re.compile(r"^[1-9][0-9]*$")


def log(msg: str) -> None:
    print(f"[fugal-bot] report delivery: {msg}", file=sys.stderr, flush=True)


def owner_ids(env) -> list[str]:
    return [i for i in (env.get("FUGAL_TELEGRAM_OWNER_IDS") or "").split(",") if _ID.match(i.strip())]


def default_deliver(env) -> str:
    """start-hermes.sh says which (FUGAL_REPORT_DELIVER); else from the Telegram settings themselves."""
    said = (env.get("FUGAL_REPORT_DELIVER") or "").strip()
    if said in ("telegram", "bot-chat"):
        return said
    return "telegram" if (env.get("TELEGRAM_BOT_TOKEN") or "").strip() and owner_ids(env) else "bot-chat"


def runs_taoq_job(script) -> bool:
    if not isinstance(script, str) or not script.strip() or "/" in script or script.startswith("."):
        return False
    try:
        with open(os.path.join(HERMES_HOME, "scripts", script), encoding="utf-8", errors="replace") as f:
            return TASKS in f.read(4096)
    except OSError:
        return False


def deliver_value(job) -> str:
    d = job.get("deliver")
    if isinstance(d, (list, tuple)):
        d = ",".join(str(p).strip() for p in d if str(p).strip())
    return str(d or "").strip().lower()


def main() -> int:
    want = default_deliver(ENV)
    if HERMES_SRC not in sys.path:
        sys.path.insert(0, HERMES_SRC)
    try:
        from cron import jobs as store
        found = store.list_jobs(include_disabled=True)
    except Exception as e:  # never a reason to stop the start
        log(f"Hermes's job store cannot be read ({e.__class__.__name__}: {e}); jobs left as they are")
        return 0
    moved = []
    for job in found:
        if not job.get("no_agent") or not runs_taoq_job(job.get("script")):
            continue
        have = deliver_value(job)
        if have == want or have not in OURS:
            continue
        try:
            store.update_job(str(job.get("id")), {"deliver": want})
            moved.append(str(job.get("name") or job.get("id")))
        except Exception as e:
            log(f"Hermes refused to update job {job.get('name')!r} ({e.__class__.__name__}: {e})")
    if moved:
        log(f"{len(moved)} job(s) now deliver to {want}: {', '.join(moved)}")
    else:
        log(f"reports deliver to {want}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
