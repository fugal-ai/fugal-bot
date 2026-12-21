"""Unit tests for bot/bin/taoq-job (stdlib only, no network):

    python3 -m unittest bot/test_taoq_job.py

Each case runs the real script with a stand-in taoq (TAOQ_BIN) that prints
what the case wants and records how it was called.
"""
import os
import stat
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
JOB = os.path.join(HERE, "bin", "taoq-job")


class TaoqJob(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.calls = os.path.join(self.dir, "calls")

    def tearDown(self):
        self.tmp.cleanup()

    def fake(self, body):
        """A stand-in taoq: logs its arguments, one call per line, then runs body."""
        path = os.path.join(self.dir, "taoq")
        with open(path, "w") as f:
            f.write("#!/bin/sh\n")
            f.write(f'printf "%s\\n" "$*" >> "{self.calls}"\n')
            f.write(body + "\n")
        os.chmod(path, stat.S_IRWXU)
        return path

    def run_job(self, *args, body="echo hi"):
        env = {"PATH": "/usr/bin:/bin", "TAOQ_BIN": self.fake(body)}
        return subprocess.run([JOB, *args], env=env, capture_output=True, text=True, timeout=30)

    def ncalls(self):
        try:
            with open(self.calls) as f:
                return len(f.read().splitlines())
        except FileNotFoundError:
            return 0

    def test_no_reply_prints_nothing(self):
        r = self.run_job("subnet", "70", "--watch", "--text", body="echo NO_REPLY")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")

    def test_no_reply_with_blank_lines_and_spaces_prints_nothing(self):
        r = self.run_job("uids", "70", "--watch", "--text", body="printf '\\n  NO_REPLY \\n\\n'")
        self.assertEqual(r.stdout, "")

    def test_a_report_is_printed_exactly(self):
        report = "Subnet 70 \u2014 price 0.0123 \u03c4\n  +12 % since the last check\nNO_REPLY is only a word here"
        r = self.run_job("subnet", "70", "--watch", "--text", body=f"cat <<'X'\n{report}\nX")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout, report + "\n")

    def test_arguments_pass_through_unchanged(self):
        self.run_job("hotkey", "5Gx y", "--netuid", "70", "--watch", "--text")
        with open(self.calls) as f:
            self.assertEqual(f.read(), "hotkey 5Gx y --netuid 70 --watch --text\n")

    def test_empty_output_prints_nothing(self):
        r = self.run_job("stake", "5G", "--text", body="true")
        self.assertEqual((r.returncode, r.stdout), (0, ""))

    def test_a_failure_is_tried_once_more_then_its_status_passed_on(self):
        r = self.run_job("stake", "5G", "--text", body="echo 'chain unreachable' >&2; exit 3")
        self.assertEqual(r.returncode, 3)
        self.assertEqual(self.ncalls(), 2)
        self.assertEqual(r.stdout, "")
        self.assertIn("chain unreachable", r.stderr)

    def test_a_failure_then_success_is_a_success(self):
        flag = os.path.join(self.dir, "once")
        body = f'if [ ! -e "{flag}" ]; then : > "{flag}"; exit 1; fi; echo report'
        r = self.run_job("briefing", "5G", "--text", body=body)
        self.assertEqual((r.returncode, r.stdout, self.ncalls()), (0, "report\n", 2))

    def test_a_success_runs_once(self):
        self.run_job("briefing", "5G", "--text")
        self.assertEqual(self.ncalls(), 1)

    def test_no_arguments_is_a_usage_error(self):
        r = subprocess.run([JOB], env={"PATH": "/usr/bin:/bin", "TAOQ_BIN": "/bin/false"},
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)
        self.assertIn("usage", r.stderr)

    def test_executable_and_posix_sh(self):
        self.assertTrue(os.stat(JOB).st_mode & stat.S_IXOTH)
        with open(JOB) as f:
            self.assertEqual(f.readline().strip(), "#!/bin/sh")
        if os.path.exists("/bin/dash"):
            r = subprocess.run(["/bin/dash", "-n", JOB], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
