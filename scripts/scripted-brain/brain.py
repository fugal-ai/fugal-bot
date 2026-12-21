"""TEST ONLY: a deterministic OpenAI-compatible "brain" for scripts/smoke.sh and
scripts/hosted-test.sh.

It stands in for the model endpoint behind the model proxy, so the tests can
drive the agent's REAL tool loop (Hermes Agent's own tools, on the bot's own
computer) and the real metering path without any paid call or real key. It is
not part of the bot; it runs only under scripts/smoke.compose.yaml, on a
network the bot itself is not attached to.

Request kinds. Each request is logged with its kind and its prompt tokens
("[brain] kind=review prompt_tokens=..."), so the tests can measure what
self-learning costs (DESIGN D9, T9):
  review  the background memory/skill review Hermes forks after a turn: its
          last user message starts "Review the conversation above"
          (H:agent/background_review.py:468,533,606; sent as the user message
          at :1336). Answer: one skill_manage create when an earlier user
          message in the snapshot carries "LEARN-THIS:", else "Nothing to save."
  title   the session title call: its system prompt starts "You name chat
          sessions." (H:agent/title_generator.py:122). Answer: {"title": ...}.
  botchat a report delivered into the canonical Bot Chat (deliver "bot-chat"): its last
          user message is Hermes's '[Cronjob "<name>" output — ...]' turn
          (H:cron/scheduler_delivery.py bot_chat_message). Answer: one short line
          ("BOT-CHAT: the <name> report is in, above.").
          Logged as its own kind, so the asking turns' counts stay as they were.
  chat    everything else with tools offered (the agent itself).
  other   anything else (no tools, not a title): one fixed sentence.

Hermes tools used (H:tools/toolsets.py:33-58): terminal, read_file, write_file,
browser_exec, cronjob_manage, skill_view, skill_manage, memory. A tool Hermes
defers behind Tool Search (cronjob_manage is deferred by default,
H:hermes_cli/config_defaults.py:1955) is called through the `tool_call` bridge
({"calls": [{"name", "arguments"}]}, H:tools/deferral.py:606).

Chat flows, by the person's last message:
  mentions "computer"   terminal (writes ~/workspace/smoke-file.txt), then
                        browser_exec (opens https://example.com in the visible
                        browser), then "SCRIPTED-BRAIN DONE. Tool results: ...".
  mentions "code word"  acknowledges PELICAN-42-style words, or repeats the one
                        from an earlier user message (history survived).
  "Install the hub skill <x>"   terminal `hermes skills install <x>`, then
                        "SCRIPTED-BRAIN INSTALL: <tool result>" (the lockdown
                        test expects a refusal).
  "Save a skill named <x>"      skill_manage create <x>, then
                        "SCRIPTED-BRAIN SKILL: <tool result>".
  "How does <topic> work"       skill_view(bittensor) (only if the skill is in
                        <available_skills>), then skill_view(bittensor,
                        PRIMER.md) if SKILL.md names it, then its staking section.
  first conversation (BOOTSTRAP.md; scripts/first-conversation.sh). The greeting
        is taken from the prompt or, when it is not there (Hermes puts only
        AGENTS.md from the cwd into the prompt, H:agent/context_file_sources.py),
        from one read_file of ~/workspace/BOOTSTRAP.md first. Then:
       "What can you do?" -> the greeting's list + one line offering the briefing
       "What is the price of subnet N ..." -> terminal `taoq subnet N --text`,
                        its output + the one-line offer
       "Hi"           -> the greeting, copied out of BOOTSTRAP.md
       "... daily briefing ... <Area/City>" -> cronjob_manage list; write_file
            ~/.hermes/scripts/daily-briefing.sh (exec taoq-job ...);
            cronjob_manage create (no_agent, script, schedule, timezone, deliver
            "bot-chat": the web chat);
            cronjob_manage run; memory (user: the time zone); memory (memory:
            the job); terminal rm BOOTSTRAP.md; one line
       "Send me a daily briefing" -> list; run the existing job; one line
       "Which automations do I have?" -> list; their names
       "Run the <job> now: job <id>" -> cronjob_manage run
       "Watch this hotkey for me: <hotkey> on subnet 70 [<Area/City>]" -> zone
            from the message, else from memory ("Time zone: ..."); list; write
            the script; create; run; one line
       "Watch the SN70 champion" (Telegram) -> list; write; create (deliver
            "telegram"); one line
       "Open <site> ... subnet <N>" -> terminal `taoq subnet <N> --text`; output
       a job's own message "Run exactly: taoq ..." -> terminal; its output
  anything else -> one fixed sentence.

Each request's log line names the request-body fields that are not standard
chat-completions fields ("extra_fields=...": how the tests see MODEL_EXTRA_BODY
arrive) and the max_tokens it carried ("max_tokens=...": MODEL_MAX_TOKENS, sent
as providers.bot.extra_body.max_tokens, DESIGN §10 item 1).
With BRAIN_DUMP=1 it logs each whole request body (debugging only).

Like a real endpoint it reports token usage (prompt tokens = request bytes / 4):
always on plain replies, on streams only when asked
(stream_options.include_usage). With BRAIN_EXPECT_KEY set it refuses any other
API key, which is how the test knows the model proxy replaced the placeholder.
"""

import json
import os
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

EXPECT_KEY = os.environ.get("BRAIN_EXPECT_KEY", "")
DUMP = os.environ.get("BRAIN_DUMP", "") == "1"
TAOQ_ENV = os.environ.get("BRAIN_TAOQ_ENV", "")
REVIEW_MARK = "Review the conversation above"   # H:agent/background_review.py:468,533,606
TITLE_MARK = "You name chat sessions."          # H:agent/title_generator.py:122
LEARN_MARK = "LEARN-THIS:"                       # test marker: the review saves one skill
STANDARD_FIELDS = {
    "model", "messages", "tools", "tool_choice", "stream", "stream_options", "max_tokens",
    "max_completion_tokens", "temperature", "top_p", "stop", "n", "user", "seed", "store",
    "presence_penalty", "frequency_penalty", "parallel_tool_calls", "response_format",
}
HOME = "/home/node"
STAMP_CMD = (
    f"echo \"created by the bot's shell at $(date -u +%FT%TZ) on $(hostname)\" "
    f"> {HOME}/workspace/smoke-file.txt && uname -sr && id -un && "
    f"ls -l {HOME}/workspace/smoke-file.txt && cat {HOME}/workspace/smoke-file.txt"
)
# browser_exec runs Python with pre-imported helpers (H:tools/browser_use_cli.py:1036-1047).
BROWSE_CODE = "# Opening example.com\nnew_tab('https://example.com')\nwait_for_load()\nprint(js('document.title'))"
CODE_WORD = re.compile(r"(?i:code word)\b[^.?!]*?\b([A-Z]{3,}-\d+)\b", re.S)
COUNTER = [0]


def log(*a):
    print("[brain]", *a, file=sys.stderr, flush=True)


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def call_tool(tools, name, args, tag=""):
    """A tool call by name; through the `tool_call` bridge when Hermes defers the tool."""
    if name in tools:
        return ("tool", name, args, tag)
    if "tool_call" in tools:
        return ("tool", "tool_call", {"calls": [{"name": name, "arguments": args}]}, tag or name)
    return ("text", f"SCRIPTED-BRAIN: the {name} tool was not offered", None, "")


def text(s):
    return ("text", s, None, "")


def taoq_cmd(cmd):
    """The command as the bot would run it; BRAIN_TAOQ_ENV (e.g. a recorded fixture) goes in front."""
    return f"{TAOQ_ENV} {cmd}".strip()


def cron(tools, args, tag=""):
    return call_tool(tools, "cronjob_manage", args, tag)


GREETING = re.compile(r"(Hi, I'm .*?Or just tell me what you need\.)", re.S)
ADDRESS = re.compile(r"address `(5[1-9A-HJ-NP-Za-km-z]{46,48})`")
ZONE = re.compile(r"\b([A-Z][a-z]+/[A-Z][A-Za-z_]+)\b")
# Hermes job ids: 12 hex characters (H:cron/jobs.py:1839); the list shows them as job_id.
JOB_ID = re.compile(r"\b[0-9a-f]{12}\b")
STAMP = re.compile(r"^\s*\[[^\]\n]{0,80}\]\s*")
HOTKEY = re.compile(r"hotkey[^5]*?(5[1-9A-HJ-NP-Za-km-z]{46,48})")
# The recipes in AGENTS.md (bot/seed/AGENTS.md, lane L3): job names, schedules and taoq
# commands as before (DESIGN §6.1); each job is a no-agent script that calls taoq-job, so
# AGENTS.md gives taoq's arguments (`briefing <address> --text`); a leading "taoq " is accepted.
BRIEFING_JOB = re.compile(r'"Daily briefing"[^\n]*?`0 8 \* \* \*`[^\n]*?`(?:taoq )?(briefing <address> --text)`')
CHAMPION_JOB = re.compile(r'"Champion watch"[^\n]*?`0 \*/6 \* \* \*`[^\n]*?`(?:taoq )?uids <netuid> \[--uid U\] --watch --text`')
LIST_FIRST = re.compile(r"cronjob_manage[^\n]{0,120}?\blist\b")
# AGENTS.md's delivery rule: Telegram when the user writes there, else the web chat's Bot Chat.
DELIVER_RULE = ('`deliver: "telegram"`', '`deliver: "bot-chat"`')
# A report delivered into Bot Chat arrives as this turn (H:cron/scheduler_delivery.py bot_chat_message).
CRON_TURN = re.compile(r'\[Cronjob "([^"\n]{1,80})" output')
NO_AGENT = re.compile(r"no_agent")
TASK_WRAPPER = "/opt/fugal-bot/bin/taoq-job"
KNOWN_FIRST = "Ask only for what"   # AGENTS.md: what memory already says is not asked again
MEM_ZONE = re.compile(r"Time zone: ([A-Z][a-z]+/[A-Z][A-Za-z_]+)")
OFFER = ("Want a daily briefing for the wallet you signed in with: your stake, what changed on your "
         "subnets and the day's Bittensor news? Tell me your time zone.")
SITE_ASK = re.compile(r"(?i)\bopen ([a-z0-9-]+(?:\.[a-z0-9-]+)+)\b.*?\bsubnet (\d{1,3})\b", re.S)
REFUSED_PLAIN = "If a tool is refused for permission"
# The skills index row (H:agent/prompt_builder.py:1340-1369): "- bittensor: <description>".
SKILL_LISTED = re.compile(r"<available_skills>.*?-\s*bittensor\b.*?</available_skills>", re.S)
HOW = re.compile(r"(?i)^how does (\w+) work")
INSTALL = re.compile(r"(?i)^install the hub skill (\S+)")
SAVE_SKILL = re.compile(r"(?i)^save a skill named ([a-z0-9][a-z0-9_-]{0,63})")
# Phrases found only in the reference files (PRIMER.md, GLOSSARY.md), never in
# the always-sent prompt: if one is in a request, the agent read that file.
REFERENCE_MARKS = ("Balancer-style", "Activity cutoff", "and what a staker earns")


def skills_list(system):
    a, b = system.find("<available_skills>"), system.find("</available_skills>")
    return system[a:b + len("</available_skills>")] if a >= 0 and b > a else ""


def jobs_in(result):
    """(name, id) of every job in a cronjob_manage result (direct, or wrapped by tool_call)."""
    found = []

    def walk(v):
        if isinstance(v, dict):
            jid = v.get("job_id") or v.get("id")
            if isinstance(v.get("name"), str) and isinstance(jid, str) and JOB_ID.fullmatch(jid):
                found.append((v["name"], jid))
            for x in v.values():
                walk(x)
        elif isinstance(v, list):
            for x in v:
                walk(x)
        elif isinstance(v, str) and v.lstrip()[:1] in ("{", "["):
            try:
                walk(json.loads(v))
            except ValueError:
                pass
    walk(text_of(result.get("content")))
    return found


def job_id_in(result):
    ids = [j for _, j in jobs_in(result)]
    if ids:
        return ids[0]
    m = JOB_ID.search(text_of(result.get("content")))
    return m.group(0) if m else "unknown"


def slug(name):
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") + ".sh"


def script_steps(tools, system, step, name, expr, zone, taoq_args, deliver="bot-chat"):
    """Steps 0-2 of every watch or report: list -> write_file the script -> create (no_agent,
    deliver as AGENTS.md says: "telegram" on Telegram, else "bot-chat").
    Returns the action for steps 0-2, None after them."""
    if not LIST_FIRST.search(system):
        return text("SCRIPTED-BRAIN: AGENTS.md does not say to list the jobs first")
    if TASK_WRAPPER not in system or not NO_AGENT.search(system):
        return text("SCRIPTED-BRAIN: AGENTS.md has no no-agent taoq-job recipe")
    if not all(rule in system for rule in DELIVER_RULE):
        return text("SCRIPTED-BRAIN: AGENTS.md does not say where reports are delivered")
    script = slug(name)
    if step == 0:
        return cron(tools, {"action": "list"}, "list")
    if step == 1:
        # One line, as AGENTS.md gives it; a test fixture (BRAIN_TAOQ_ENV) goes in front.
        env = f"{TAOQ_ENV} " if TAOQ_ENV else ""
        body = f"#!/bin/sh\n{env}exec {TASK_WRAPPER} {taoq_args}\n"
        return call_tool(tools, "write_file", {"path": f"{HOME}/.hermes/scripts/{script}", "content": body}, "script")
    if step == 2:
        return cron(tools, {"action": "create", "name": name, "schedule": expr, "timezone": zone,
                            "no_agent": True, "script": script, "wrap_response": "off", "deliver": deliver}, "create")
    return None


def boot_text(system, results):
    """The BOOTSTRAP.md text: from the prompt, else from a read_file result in this turn."""
    if GREETING.search(system):
        return system
    for r in results:
        if "bootread" in (r.get("tool_call_id") or ""):
            raw = text_of(r.get("content"))
            # Hermes's read_file answers JSON whose "content" numbers every line ("    13|text");
            # a model copies the text, not those numbers.
            try:
                raw = json.loads(raw).get("content", raw)
            except (ValueError, AttributeError):
                raw = raw.replace("\\n", "\n")
            return re.sub(r"(?m)^\s*\d+\|", "", raw)
    return ""


def first_conversation(ask, system, tools, results):
    said = STAMP.sub("", ask).strip()
    boot = boot_text(system, results)
    # This turn's results without the BOOTSTRAP read: the steps below count these.
    rest = [r for r in results if "bootread" not in (r.get("tool_call_id") or "")]
    step = len(rest)
    low = said.lower().rstrip("?!. ")
    wants_boot = "BOOTSTRAP.md" in system and (
        low in ("what can you do", "hi", "hello", "hey")
        or re.match(r"(?i)^what is the price of subnet \d", said)
        or ("daily briefing" in said.lower() and ZONE.search(said)))
    if wants_boot and not boot and step == 0 and "read_file" in tools:
        # Hermes did not put BOOTSTRAP.md in the prompt; AGENTS.md says to follow it: read it.
        return call_tool(tools, "read_file", {"path": f"{HOME}/workspace/BOOTSTRAP.md"}, "bootread")
    first_question = bool(boot) and "A question or a task" in boot
    if first_question and low == "what can you do":
        g = GREETING.search(boot)
        lines = [l for l in g.group(1).splitlines() if l.startswith("- ")] if g else []
        return text("I'm your own always-on agent with my own computer and browser. I can:\n"
                    "- send you a **daily briefing**\n" + "\n".join(lines) + "\n\n" + OFFER)
    first_task = re.search(r"(?i)^what is the price of subnet (\d{1,3})", said)
    if first_question and first_task:
        if step == 0:
            return call_tool(tools, "terminal", {"command": taoq_cmd(f"taoq subnet {first_task.group(1)} --text")})
        return text(f"{text_of(rest[0].get('content')).strip()}\n\n" + OFFER)
    if boot and low in ("hi", "hello", "hey"):
        g = GREETING.search(boot)
        return text(g.group(1) if g else "SCRIPTED-BRAIN: no greeting found in BOOTSTRAP.md")
    if "daily briefing" in said.lower() and ZONE.search(said):
        addr = ADDRESS.search(system) or ADDRESS.search(boot)
        if not addr:
            return text("SCRIPTED-BRAIN: no address in the workspace files")
        addr, zone = addr.group(1), ZONE.search(said).group(1)
        recipe = BRIEFING_JOB.search(system)
        if not recipe:
            return text("SCRIPTED-BRAIN: no daily briefing recipe in AGENTS.md")
        report = "taoq " + recipe.group(1).replace("<address>", addr)
        if step == 1 and any(n == "Daily briefing" for n, _ in jobs_in(rest[0])):
            return text("SCRIPTED-BRAIN: a Daily briefing job is already there")
        act = script_steps(tools, system, step, "Daily briefing", "0 8 * * *", zone, report.removeprefix("taoq "))
        if act is not None:
            return act
        jid = job_id_in(rest[2])
        if step == 3:
            return cron(tools, {"action": "run", "job_id": jid}, "run")
        if step == 4:
            return call_tool(tools, "memory", {"target": "user", "operations": [
                {"action": "add", "content": f"Time zone: {zone}. Wants: daily briefing at 08:00."}]}, "memuser")
        if step == 5:
            return call_tool(tools, "memory", {"target": "memory", "operations": [
                {"action": "add", "content": f"Job \"Daily briefing\" id {jid}, cron 0 8 * * * {zone}, "
                                             f"script daily-briefing.sh, command: {report}"}]}, "memnotes")
        if step == 6:
            return call_tool(tools, "terminal", {"command": f"rm -f {HOME}/workspace/BOOTSTRAP.md && echo retired"})
        return text(f"Scheduled: this briefing every day at 08:00 {zone}; today's arrives in \"Bot Chat\" in the "
                    "chat list. Ask me to change or stop it.")
    if low in ("send me a daily briefing", "which automations do i have"):
        if not LIST_FIRST.search(system):
            return text("SCRIPTED-BRAIN: AGENTS.md does not say to list the jobs first")
        if step == 0:
            return cron(tools, {"action": "list"}, "list")
        jobs = jobs_in(rest[0])
        if low.startswith("which"):
            return text(f"Scheduled now: {', '.join(sorted({n for n, _ in jobs})) or 'none'}.")
        brief = [j for n, j in jobs if n == "Daily briefing"]
        if step == 1:
            if not brief:
                return text("SCRIPTED-BRAIN: no Daily briefing job in the list")
            return cron(tools, {"action": "run", "job_id": brief[0]}, "run")
        return text("You already have the daily briefing; today's arrives in \"Bot Chat\".")
    if low.startswith("watch this hotkey") and HOTKEY.search(said):
        hk = HOTKEY.search(said).group(1)
        zone = ZONE.search(said.split("hotkey", 1)[1].replace(hk, ""))
        if zone:
            zone = zone.group(1)
        elif KNOWN_FIRST in system and MEM_ZONE.search(system):
            zone = MEM_ZONE.search(system).group(1)
        else:
            return text("What is your time zone?")
        act = script_steps(tools, system, step, "Hotkey watch", "0 */6 * * *", zone,
                           f"hotkey {hk} --netuid 70 --watch --text")
        if act is not None:
            return act
        if step == 3:
            return cron(tools, {"action": "run", "job_id": job_id_in(rest[2])}, "run")
        return text(f"Scheduled: the hotkey watch every 6 hours ({zone}); its first check arrives in \"Bot Chat\". "
                    "Ask me to change or stop it.")
    if "watch the sn70 champion" in said.lower():
        log(f"champion-watch step={step}")
        if not CHAMPION_JOB.search(system):
            return text("SCRIPTED-BRAIN: no champion watch recipe in AGENTS.md")
        zone = MEM_ZONE.search(system)
        zone = zone.group(1) if zone else "UTC"
        act = script_steps(tools, system, step, "Champion watch", "0 */6 * * *", zone, "uids 70 --watch --text",
                           deliver="telegram")
        if act is not None:
            return act
        added = text_of(rest[2].get("content"))
        if not JOB_ID.search(added):
            plain = " (AGENTS.md says to say it in plain words)" if REFUSED_PLAIN in system else ""
            return text(f"SCRIPTED-BRAIN NOT SCHEDULED{plain}: {added[:300]}")
        return text(f"Scheduled: the SN70 champion watch every 6 hours ({zone}); it tells you when the top "
                    "miner changes. Ask me to change or stop it.")
    if re.match(r"(?i)^run the (daily briefing|hotkey watch|champion watch) now", said):
        jid = JOB_ID.search(said)
        if step == 0 and jid:
            return cron(tools, {"action": "run", "job_id": jid.group(0)}, "run")
        return text("SCRIPTED-BRAIN RUN-NOW: " + " | ".join(
            text_of(m.get("content"))[:300].replace("\n", " ") for m in rest))
    site = SITE_ASK.search(said)
    if site:
        if "taostats.io" not in system or "taoq" not in system:
            return text("SCRIPTED-BRAIN: AGENTS.md says nothing about sites like taostats.io")
        if step == 0:
            return call_tool(tools, "terminal", {"command": taoq_cmd(f"taoq subnet {site.group(2)} --text")})
        return text(f"{text_of(rest[0].get('content')).strip()}\n\nRead straight from the chain with taoq; "
                    f"{site.group(1)} blocks automated browsers.")
    if HOW.search(said):
        if not SKILL_LISTED.search(system):
            return text("SCRIPTED-BRAIN: no bittensor skill in the prompt's skills list")
        if step == 0:
            return call_tool(tools, "skill_view", {"name": "bittensor"})
        if step == 1:
            if "PRIMER.md" not in text_of(rest[0].get("content")):
                return text("SCRIPTED-BRAIN: SKILL.md does not name PRIMER.md")
            return call_tool(tools, "skill_view", {"name": "bittensor", "file_path": "PRIMER.md"})
        primer = text_of(rest[1].get("content"))
        try:
            primer = json.loads(primer).get("content", primer)
        except (ValueError, AttributeError):
            pass
        m = re.search(r"(## Staking.*?)(?=\n## |\Z)", primer, re.S)
        if not m:
            return text("SCRIPTED-BRAIN: no staking section in PRIMER.md")
        return text(f"{m.group(1)[:900]}\n\n(From the Bittensor reference.)")
    if "Run exactly: taoq " in said:
        log(f"cron-run step={step}")
        if step == 0:
            cmd = said[said.index("Run exactly: taoq ") + len("Run exactly: "):].split(". ")[0]
            return call_tool(tools, "terminal", {"command": taoq_cmd(cmd)})
        return text(text_of(rest[0].get("content")).strip() or "SCRIPTED-BRAIN: empty tool output")
    return None


def review_plan(msgs, tools, results):
    """The background review fork: one skill when the conversation asked for it, else nothing."""
    learn = next((text_of(m.get("content")) for m in msgs if m.get("role") == "user"
                  and LEARN_MARK in text_of(m.get("content"))), "")
    if not learn or "skill_manage" not in tools:
        return text("Nothing to save.")
    if not results:
        lesson = learn.split(LEARN_MARK, 1)[1].strip()[:200]
        body = ("---\nname: smoke-review-skill\ndescription: Saved by the background review in the smoke test.\n"
                f"---\n\n# Smoke review skill\n\n- {lesson}\n")
        return call_tool(tools, "skill_manage", {"operations": [
            {"action": "create", "name": "smoke-review-skill", "content": body}]}, "reviewskill")
    return text("Saved one skill.")


def plan(req):
    msgs = req.get("messages", [])
    tools = {t.get("function", {}).get("name") for t in req.get("tools", []) or []}
    system = " ".join(text_of(m.get("content")) for m in msgs if m.get("role") in ("system", "developer"))
    said = [i for i, m in enumerate(msgs) if m.get("role") == "user"]
    last_user = said[-1] if said else -1
    ask = text_of(msgs[last_user].get("content")) if last_user >= 0 else ""
    results = [m for m in msgs[last_user + 1:] if m.get("role") == "tool"]
    step = len(results)
    log(f"step={step} tools_offered={len(tools)} ask={ask[:70]!r}")
    if ask.startswith(REVIEW_MARK):
        return review_plan(msgs, tools, results)
    cron_turn = CRON_TURN.search(ask[:300])
    if cron_turn:
        # One short line, without the report's own words (the tests count rows that hold them).
        return text(f"BOT-CHAT: the {cron_turn.group(1)} report is in, above.")
    first = first_conversation(ask, system, tools, results)
    if first is not None:
        return first
    inst = INSTALL.search(ask)
    if inst:
        if step == 0:
            return call_tool(tools, "terminal", {"command": f"hermes skills install {inst.group(1)}"})
        return text("SCRIPTED-BRAIN INSTALL: " + text_of(results[0].get("content"))[:400].replace("\n", " "))
    save = SAVE_SKILL.search(ask)
    if save:
        if step == 0:
            body = (f"---\nname: {save.group(1)}\ndescription: A skill the smoke test asked the agent to save.\n"
                    f"---\n\n# {save.group(1)}\n\n- Saved by the agent with skill_manage.\n")
            return call_tool(tools, "skill_manage", {"operations": [
                {"action": "create", "name": save.group(1), "content": body}]})
        return text("SCRIPTED-BRAIN SKILL: " + text_of(results[0].get("content"))[:400].replace("\n", " "))
    if "computer" in ask.lower():
        if step == 0:
            return call_tool(tools, "terminal", {"command": STAMP_CMD})
        if step == 1:
            return call_tool(tools, "browser_exec", {"code": BROWSE_CODE, "timeout_s": 60})
        summary = " | ".join(text_of(m.get("content"))[:300].replace("\n", " ") for m in results)
        return text(f"SCRIPTED-BRAIN DONE. Tool results: {summary}")
    if "code word" in ask.lower():
        told = CODE_WORD.search(ask)
        if told:
            return text(f"Noted. I will remember the code word {told.group(1)}.")
        for i in reversed(said[:-1]):
            earlier = CODE_WORD.search(text_of(msgs[i].get("content")))
            if earlier:
                return text(earlier.group(1))
        return text("I was not told a code word in this conversation.")
    return text("Hello from the scripted test model.")


def request_kind(req):
    msgs = req.get("messages", [])
    system = " ".join(text_of(m.get("content")) for m in msgs if m.get("role") in ("system", "developer"))
    users = [text_of(m.get("content")) for m in msgs if m.get("role") == "user"]
    if users and users[-1].startswith(REVIEW_MARK):
        return "review"
    if system.lstrip().startswith(TITLE_MARK):
        return "title"
    if req.get("tools") and users and CRON_TURN.search(users[-1][:300]):
        return "botchat"
    # Hermes's notice that a manual run ("run now" from a chat that can take a detached result,
    # e.g. Telegram) has finished: an async-delegation completion re-entering as a fresh turn
    # (H:tools/cronjob_tools.py _try_dispatch_background_run). Counted apart from chat turns.
    last = text_of(msgs[-1].get("content")) if msgs else ""
    if req.get("tools") and "Manual run of cron job" in last:
        return "cronrun"
    return "chat" if req.get("tools") else "other"


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _json(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _key_ok(self):
        if not EXPECT_KEY or self.headers.get("Authorization", "") == f"Bearer {EXPECT_KEY}":
            return True
        log("refused: not the expected API key")
        self._json(401, {"error": {"message": "Incorrect API key provided.", "type": "invalid_request_error",
                                   "param": None, "code": "invalid_api_key"}})
        return False

    def do_GET(self):
        if not self._key_ok():
            return
        if self.path.rstrip("/").endswith("/models"):
            return self._json(200, {"object": "list", "data": [{"id": "tools", "object": "model"}]})
        return self._json(404, {"error": "not found"})

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0") or 0)
        raw = self.rfile.read(n) or b"{}"
        if not self._key_ok():
            return
        req = json.loads(raw)
        kind = request_kind(req)
        extra = {k: req[k] for k in sorted(req) if k not in STANDARD_FIELDS}
        system = " ".join(text_of(m.get("content")) for m in req.get("messages", [])
                          if m.get("role") in ("system", "developer"))
        everything = raw.decode("utf-8", "replace")
        prompt_tokens = max(1, len(raw) // 4)
        maxt = req.get("max_tokens", req.get("max_completion_tokens", "none"))
        # One line per request: the tests count kinds and sum prompt tokens per kind (T9).
        log(f"kind={kind} prompt_tokens={prompt_tokens} max_tokens={maxt} extra_fields="
            + (json.dumps(extra, separators=(",", ":"))[:400] if extra else "none"))
        tail = (req.get("messages") or [{}])[-1]
        log(f"last message: role={tail.get('role')} " + json.dumps(text_of(tail.get("content"))[:100]))
        log(f"request bytes={len(raw)} system_chars={len(system)} skills_list_bytes={len(skills_list(system).encode())} "
            f"reference_text={'yes' if any(m in everything for m in REFERENCE_MARKS) else 'no'}")
        if DUMP:
            log("dump", everything)
        if kind == "title":
            action = text(json.dumps({"title": "Scripted smoke test chat"}))
        elif kind == "cronrun":
            action = text("Noted: the run has finished.")
        elif kind == "other":
            action = text("Scripted auxiliary answer.")
        else:
            action = plan(req)
        what, a, b, tag = action
        COUNTER[0] += 1
        cid, now = f"chatcmpl-{int(time.time() * 1000)}", int(time.time())
        if what == "tool":
            # The tag rides in the call id, so the next request can tell which result is which.
            call = {"index": 0, "id": f"call_{COUNTER[0]}_{tag or a}", "type": "function",
                    "function": {"name": a, "arguments": json.dumps(b)}}
            msg, finish = {"role": "assistant", "content": None, "tool_calls": [call]}, "tool_calls"
            log(f"{kind} ->", a, json.dumps(b)[:300])
        else:
            msg, finish = {"role": "assistant", "content": a}, "stop"
            log(f"{kind} -> text")
        out = max(1, len(json.dumps(msg)) // 4)
        usage = {"prompt_tokens": prompt_tokens, "completion_tokens": out, "total_tokens": prompt_tokens + out}
        if not req.get("stream"):
            return self._json(200, {"id": cid, "object": "chat.completion", "created": now, "model": "tools",
                                    "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
                                    "usage": usage})
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()

        def ev(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")

        base = {"id": cid, "object": "chat.completion.chunk", "created": now, "model": "tools"}
        ev({**base, "choices": [{"index": 0, "delta": dict(msg), "finish_reason": None}]})
        ev({**base, "choices": [{"index": 0, "delta": {}, "finish_reason": finish}]})
        if (req.get("stream_options") or {}).get("include_usage") is True:
            ev({**base, "choices": [], "usage": usage})
            log("usage chunk sent (the request asked for it)")
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


if __name__ == "__main__":
    log("scripted brain on :11500 (test only)", "- requires the expected API key" if EXPECT_KEY else "")
    ThreadingHTTPServer(("0.0.0.0", 11500), H).serve_forever()
