"""Tests for report-delivery.py (where report and watch jobs deliver).

    python3 -m unittest bot/test_report_delivery.py

The first class runs the real script against a stand-in for Hermes's job store (FUGAL_HERMES_SRC
points at a tiny cron/jobs.py). The second runs it against Hermes's own job store and delivery code
when FUGAL_HERMES_SRC names a Hermes v1.0.4 checkout and FUGAL_HERMES_PYTHON its Python (in the
image: /opt/hermes and /opt/hermes/.venv/bin/python); otherwise it is skipped.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "report-delivery.py")
TASKS = "/opt/fugal-bot/bin/taoq-job"

FAKE_JOBS = textwrap.dedent('''
    """TEST ONLY stand-in for Hermes's cron.jobs: list_jobs / update_job on $HERMES_HOME/cron/jobs.json."""
    import json, os
    def _path():
        return os.path.join(os.environ["HERMES_HOME"], "cron", "jobs.json")
    def list_jobs(include_disabled=False):
        with open(_path()) as f:
            jobs = json.load(f)
        return jobs if include_disabled else [j for j in jobs if j.get("enabled", True)]
    def update_job(job_id, updates):
        jobs = list_jobs(include_disabled=True)
        for j in jobs:
            if j["id"] == job_id:
                if j.get("name") == "Refused":
                    raise ValueError("refused")
                j.update(updates)
        with open(_path(), "w") as f:
            json.dump(jobs, f)
''')


class WithStandIn(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.hh = os.path.join(self.tmp.name, "hh")
        self.src = os.path.join(self.tmp.name, "src")
        os.makedirs(os.path.join(self.src, "cron"))
        open(os.path.join(self.src, "cron", "__init__.py"), "w").close()
        with open(os.path.join(self.src, "cron", "jobs.py"), "w") as f:
            f.write(FAKE_JOBS)
        os.makedirs(os.path.join(self.hh, "scripts"))
        os.makedirs(os.path.join(self.hh, "cron"))

    def tearDown(self):
        self.tmp.cleanup()

    def script(self, name, body):
        with open(os.path.join(self.hh, "scripts", name), "w") as f:
            f.write(body)

    def jobs(self, jobs):
        with open(os.path.join(self.hh, "cron", "jobs.json"), "w") as f:
            json.dump(jobs, f)

    def run_it(self, **env):
        e = {"PATH": os.environ.get("PATH", ""), "HOME": self.tmp.name, "HERMES_HOME": self.hh,
             "FUGAL_HERMES_SRC": self.src, "PYTHONDONTWRITEBYTECODE": "1", **env}
        r = subprocess.run([sys.executable, "-I", SCRIPT], env=e, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(self.hh, "cron", "jobs.json")) as f:
            return {j["name"]: j.get("deliver") for j in json.load(f)}, r.stderr

    def standard(self):
        self.script("subnet-watch.sh", f"#!/bin/sh\nexec {TASKS} subnet 70 --watch --text\n")
        self.script("daily-briefing.sh", f"#!/bin/sh\nexec {TASKS} briefing 5Abc --text\n")
        self.script("own.sh", "#!/bin/sh\necho hello\n")
        self.jobs([
            {"id": "1", "name": "Subnet watch", "no_agent": True, "script": "subnet-watch.sh", "deliver": "bot-chat"},
            {"id": "2", "name": "Daily briefing", "no_agent": True, "script": "daily-briefing.sh", "deliver": "origin",
             "enabled": False},
            {"id": "3", "name": "Named chat", "no_agent": True, "script": "subnet-watch.sh", "deliver": "telegram:-100123"},
            {"id": "4", "name": "Own script", "no_agent": True, "script": "own.sh", "deliver": "local"},
            {"id": "5", "name": "Agent job", "no_agent": False, "script": None, "deliver": "origin"},
            {"id": "6", "name": "Old local", "no_agent": True, "script": "daily-briefing.sh", "deliver": "local"},
            {"id": "7", "name": "Escape", "no_agent": True, "script": "../x.sh", "deliver": "local"},
        ])

    def test_telegram_on(self):
        self.standard()
        got, err = self.run_it(FUGAL_REPORT_DELIVER="telegram")
        self.assertEqual(got, {"Subnet watch": "telegram", "Daily briefing": "telegram", "Named chat": "telegram:-100123",
                               "Own script": "local", "Agent job": "origin", "Old local": "telegram", "Escape": "local"})
        self.assertIn("3 job(s) now deliver to telegram", err)

    def test_telegram_off_moves_them_back(self):
        self.standard()
        self.run_it(FUGAL_REPORT_DELIVER="telegram")
        got, err = self.run_it(FUGAL_REPORT_DELIVER="bot-chat")
        self.assertEqual(got["Subnet watch"], "bot-chat")
        self.assertEqual(got["Daily briefing"], "bot-chat")
        self.assertEqual(got["Named chat"], "telegram:-100123")
        got, err = self.run_it(FUGAL_REPORT_DELIVER="bot-chat")
        self.assertIn("reports deliver to bot-chat", err)

    def test_decided_from_the_telegram_settings_without_the_flag(self):
        self.standard()
        got, _ = self.run_it(TELEGRAM_BOT_TOKEN="1:x", FUGAL_TELEGRAM_OWNER_IDS="424242")
        self.assertEqual(got["Subnet watch"], "telegram")
        got, _ = self.run_it(TELEGRAM_BOT_TOKEN="1:x", FUGAL_TELEGRAM_OWNER_IDS="")
        self.assertEqual(got["Subnet watch"], "bot-chat")
        got, _ = self.run_it(FUGAL_TELEGRAM_OWNER_IDS="424242")
        self.assertEqual(got["Subnet watch"], "bot-chat")

    def test_never_stops_a_start(self):
        self.standard()
        with open(os.path.join(self.src, "cron", "jobs.py"), "w") as f:
            f.write("raise ImportError('no croniter')\n")
        _, err = self.run_it(FUGAL_REPORT_DELIVER="telegram")
        self.assertIn("cannot be read", err)

    def test_a_refused_update_is_logged_and_the_rest_go_on(self):
        self.script("w.sh", f"exec {TASKS} subnet 1 --watch --text\n")
        self.jobs([{"id": "1", "name": "Refused", "no_agent": True, "script": "w.sh", "deliver": "bot-chat"},
                   {"id": "2", "name": "Fine", "no_agent": True, "script": "w.sh", "deliver": "bot-chat"}])
        got, err = self.run_it(FUGAL_REPORT_DELIVER="telegram")
        self.assertEqual(got, {"Refused": "bot-chat", "Fine": "telegram"})
        self.assertIn("refused to update job 'Refused'", err)


HERMES_SRC = os.environ.get("FUGAL_HERMES_SRC", "")
HERMES_PY = os.environ.get("FUGAL_HERMES_PYTHON", "")


@unittest.skipUnless(HERMES_SRC and HERMES_PY and os.path.isdir(HERMES_SRC),
                     "FUGAL_HERMES_SRC / FUGAL_HERMES_PYTHON not set")
class AgainstHermes(unittest.TestCase):
    """Hermes's own job store and delivery code: the values we write mean what we say."""

    def test_jobs_move_and_resolve_and_quiet_ticks_send_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            hh = os.path.join(tmp, "hh")
            env = {"PATH": os.environ.get("PATH", ""), "HOME": tmp, "HERMES_HOME": hh, "PYTHONDONTWRITEBYTECODE": "1",
                   "TELEGRAM_BOT_TOKEN": "123456:AAAbbbcccdddeeefff", "TELEGRAM_HOME_CHANNEL": "424242"}
            make = textwrap.dedent(f"""
                import json, os
                home = os.environ["HERMES_HOME"]
                os.makedirs(os.path.join(home, "scripts"), exist_ok=True)
                for name, body in (("subnet-watch.sh", "exec {TASKS} subnet 70 --watch --text\\n"),
                                   ("quiet.sh", "exit 0\\n")):
                    p = os.path.join(home, "scripts", name)
                    open(p, "w").write("#!/bin/sh\\n" + body)
                    os.chmod(p, 0o700)
                from cron import jobs
                jobs.create_job(prompt="", schedule="0 */6 * * *", name="Subnet watch", deliver="bot-chat",
                                script="subnet-watch.sh", no_agent=True, wrap_response=False)
                jobs.create_job(prompt="", schedule="0 */6 * * *", name="Quiet", deliver="bot-chat",
                                script="quiet.sh", no_agent=True)
                print(json.dumps("ok"))
            """)
            check = textwrap.dedent("""
                import json
                from cron import jobs, scheduler
                from cron.scheduler_delivery import _resolve_single_delivery_target
                from cron.inbox import script_job_error
                by = {j["name"]: j for j in jobs.list_jobs(include_disabled=True)}
                w, q = by["Subnet watch"], by["Quiet"]
                ok, _doc, out, _err = scheduler._run_no_agent_job(q, q["id"], "Quiet", None)
                print(json.dumps({
                    "watch": w["deliver"], "quiet": q["deliver"],
                    "telegram": _resolve_single_delivery_target(w, "telegram"),
                    "bot_chat": _resolve_single_delivery_target(w, "bot-chat"),
                    "inbox_refused": bool(script_job_error(True, "inbox")),
                    "quiet_ok": ok, "quiet_silent": scheduler._is_cron_silence_response(out),
                }, default=str))
            """)

            def py(code, **extra):
                r = subprocess.run([HERMES_PY, "-c", code], cwd=HERMES_SRC, env={**env, **extra},
                                   capture_output=True, text=True, timeout=120)
                self.assertEqual(r.returncode, 0, r.stderr[-3000:])
                return json.loads(r.stdout.strip().splitlines()[-1])

            py(make)
            r = subprocess.run([HERMES_PY, "-I", SCRIPT], env={**env, "FUGAL_HERMES_SRC": HERMES_SRC,
                                                               "FUGAL_REPORT_DELIVER": "telegram"},
                               capture_output=True, text=True, timeout=120)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("1 job(s) now deliver to telegram: Subnet watch", r.stderr)
            got = py(check)
            self.assertEqual(got["watch"], "telegram")
            self.assertEqual(got["quiet"], "bot-chat")   # not one of ours: its script does not run taoq-job
            self.assertEqual(got["telegram"], {"platform": "telegram", "chat_id": "424242", "thread_id": None,
                                               "_resolved_from": "home"})
            self.assertEqual(got["bot_chat"], {"platform": "bot-chat", "chat_id": "", "thread_id": None})
            self.assertTrue(got["inbox_refused"])
            self.assertTrue(got["quiet_ok"])
            self.assertTrue(got["quiet_silent"], "empty stdout must deliver nothing")
            r = subprocess.run([HERMES_PY, "-I", SCRIPT], env={**env, "FUGAL_HERMES_SRC": HERMES_SRC,
                                                               "FUGAL_REPORT_DELIVER": "bot-chat"},
                               capture_output=True, text=True, timeout=120)
            self.assertIn("1 job(s) now deliver to bot-chat", r.stderr)


if __name__ == "__main__":
    unittest.main()
