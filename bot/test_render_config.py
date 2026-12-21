"""Tests for render-config.py (the bot's Hermes user config) and managed-config.yaml.

    python3 -m unittest bot/test_render_config.py          # needs PyYAML

The checks against Hermes's own code (every key exists, the Managed Scope wins over the user file
in Hermes's real load_config) run when FUGAL_HERMES_SRC names a Hermes v1.0.4 checkout and
FUGAL_HERMES_PYTHON its Python (in the image: /opt/hermes and /opt/hermes/.venv/bin/python);
otherwise they are skipped.
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest

try:
    import yaml  # PyYAML, where installed (CI, a developer's machine)
except ImportError:  # the image: Hermes's venv carries ruamel.yaml only (no PyYAML; Step 4 room)
    class _RuamelSafeYaml:
        """The three PyYAML names this file uses, on ruamel.yaml's safe loader and dumper."""
        from ruamel.yaml.error import YAMLError  # noqa: N815

        @staticmethod
        def _yaml():
            # YAML 1.1 rules, as PyYAML and Hermes itself (H:hermes_yaml.py _Yaml11Resolver): a
            # string like "off" or "yes" is quoted on output and read back as a string; ruamel's
            # default 1.2 rules would write approvals.mode: off unquoted, which Hermes reads as false.
            from ruamel.yaml import YAML
            from ruamel.yaml.resolver import VersionedResolver

            class _Yaml11Resolver(VersionedResolver):
                @property
                def processing_version(self):
                    return (1, 1)

            y = YAML(typ="safe", pure=True)
            y.Resolver = _Yaml11Resolver
            return y

        @staticmethod
        def safe_load(stream):
            return _RuamelSafeYaml._yaml().load(stream)

        @staticmethod
        def safe_dump(data, stream=None, sort_keys=True, allow_unicode=False, default_flow_style=False, **_):
            import io
            y = _RuamelSafeYaml._yaml()
            y.default_flow_style = default_flow_style
            y.allow_unicode = allow_unicode
            y.sort_base_mapping_type_on_output = sort_keys
            buf = io.StringIO()
            y.dump(data, buf)
            if stream is None:
                return buf.getvalue()
            stream.write(buf.getvalue())
            return None

    yaml = _RuamelSafeYaml()

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("render_config", os.path.join(HERE, "render-config.py"))
rc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rc)

# fugal-bot-controller fleet/roomenv.py ENV_KEYS (branch integration): every key the controller may
# write into a room's .env. Values as the controller writes them for a hosted bot.
CONTROLLER_ENV = {
    "COMPOSE_FILE": "compose.yaml:compose.cathedral.yaml:compose.hosted.yaml",
    "COMPOSE_PROFILES": "",
    "DATA_DIR": "/data/b1",
    "BIND_ADDRESS": "127.0.0.1",
    "PORT": "8080",
    "BOT_IMAGE": "ghcr.io/fugal-ai/fugal-bot@sha256:" + "a" * 64,
    "MODELPROXY_IMAGE": "ghcr.io/fugal-ai/fugal-bot-modelproxy@sha256:" + "b" * 64,
    "GATE_IMAGE": "ghcr.io/fugal-ai/fugal-bot-gate@sha256:" + "c" * 64,
    "PROXY_IMAGE": "ghcr.io/fugal-ai/fugal-bot-proxy@sha256:" + "d" * 64,
    "BOT_MEM_LIMIT": "4g",
    "TZ": "America/New_York",
    "ACCESS_PASSWORD": "accesspassword-0123456789",
    "GATE_SSO": "on",
    "GATE_BOT_ID": "babcdefghij",
    "GATE_LOGIN_URL": "https://fugalai.com/bot/login",
    "GATE_PARENT_ORIGIN": "https://fugalai.com",
    "SESSION_HOURS": "12",
    "MODEL_BASE_URL": "http://127.0.0.1:9001/v1",
    "MODEL_API_KEY": "held-by-modelproxy",
    "MODEL_NAME": "deepseek-ai/DeepSeek-V4-Flash-0731-TEE",
    "MODEL_CONTEXT_WINDOW": "131072",
    "MODEL_MAX_TOKENS": "4096",
    "MODEL_REASONING": "false",
    "MODEL_SUPPORTS_TOOLS": "true",
    "MODEL_INPUT": "text",
    "MODEL_EXTRA_BODY": '{"chat_template_kwargs":{"enable_thinking":false}}',
    "BOT_DISPLAY_NAME": "Fugal Bot",
    "BOT_EMOJI": "\U0001f916",
    "UI_ACCENT_COLOR": "#2f6fed",
    "SEED_WORKSPACE": "1",
    "BACKGROUND_MODEL_USE": "off",
    "EXEC_MODE": "full",
    "OWNER_WALLET_SS58": "5DRYrabcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRS",
    "TELEGRAM_BOT_TOKEN": "",
    "TELEGRAM_ALLOWED_USER_IDS": "",
    "TUNNEL_TOKEN": "tunneltoken-0123456789abcdef",
    "BACKUP_AGE_RECIPIENT": "age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq",
    "PUBLIC_HOSTNAME": "",
}
# What compose adds for the bot (Cathedral overlay values).
COMPOSE_ENV = {
    "HOME": "/home/node",
    "WEBAPP_BIND": "127.0.0.1",
    "API_BIND": "127.0.0.1",
    "PROXY_IP": "127.0.0.1",
    "CONTROL_UI_ORIGIN": "https://bot.invalid",
    "ACTIVITY_RECAP": "",
    "TOOLS_DENY": "",
    "DESKTOP_GEOMETRY": "1280x800",
    "NOVNC_LISTEN": "127.0.0.1:6080",
    "ENABLE_OPENAI_API": "true",
}
TOKEN = "Abcdefghijklmnopqrstuvwxyz0123456789_-ABCDE"  # 43 characters, like volume-init's


class RenderCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = os.path.join(self.tmp.name, "home", ".hermes")
        self.chromium = os.path.join(self.tmp.name, "chromium-executable-path")
        with open(self.chromium, "w") as f:
            f.write("/opt/hermes/tools/chromium-1254/chrome-linux64/chrome")
        self.qdir = os.path.join(self.tmp.name, "home", ".fugal-quarantine")
        self.token = os.path.join(self.tmp.name, "hermes.token")
        with open(self.token, "w") as f:
            f.write(TOKEN + "\n")

    @property
    def cfg_path(self):
        return os.path.join(self.home, "config.yaml")

    def env(self, **over):
        e = {**CONTROLLER_ENV, **COMPOSE_ENV, "HERMES_HOME": self.home,
             "FUGAL_CHROMIUM_PATH_FILE": self.chromium, "FUGAL_TOKEN_FILE": self.token,
             "FUGAL_QUARANTINE_DIR": self.qdir}
        e.update(over)
        return e

    def run_rc(self, **over):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = rc.main(self.env(**over))
        self.stdout, self.stderr = out.getvalue(), err.getvalue()
        return code

    def render(self, **over):
        code = self.run_rc(**over)
        self.assertEqual(code, 0, self.stderr)
        return self.read()

    def read(self):
        with open(self.cfg_path) as f:
            return yaml.safe_load(f)

    def raw(self):
        with open(self.cfg_path) as f:
            return f.read()

    def write_user(self, doc):
        os.makedirs(self.home, exist_ok=True)
        with open(self.cfg_path, "w") as f:
            f.write(doc if isinstance(doc, str) else yaml.safe_dump(doc))

    def assertRefused(self, fragment, **over):
        before = self.raw() if os.path.exists(self.cfg_path) else None
        code = self.run_rc(**over)
        self.assertEqual(code, 2, self.stderr)
        self.assertIn(fragment, self.stderr)
        after = self.raw() if os.path.exists(self.cfg_path) else None
        self.assertEqual(before, after, "a refused start must not change the file")


class HostedBot(RenderCase):
    """A hosted bot as the controller writes it, Cathedral overlay."""

    def test_rendered_values(self):
        c = self.render()
        self.assertEqual(c["model"], {"provider": "bot", "default": CONTROLLER_ENV["MODEL_NAME"],
                                      "context_length": 131072})
        self.assertEqual(c["providers"]["bot"], {
            "base_url": "http://127.0.0.1:9001/v1",
            "key_env": "MODEL_API_KEY",
            "api_mode": "chat_completions",
            "default_model": CONTROLLER_ENV["MODEL_NAME"],
            "context_length": 131072,
            "extra_body": {"chat_template_kwargs": {"enable_thinking": False}, "max_tokens": 4096},
        })
        self.assertEqual(c["model_overrides"], {"bot": {CONTROLLER_ENV["MODEL_NAME"]: {
            "context_window": 131072, "supports_tools": True, "supports_reasoning": False,
            "supports_vision": False}}})
        self.assertEqual(c["webapp"], {"enabled": True, "host": "127.0.0.1", "port": 9120,
                                       "public_url": "https://bot.invalid"})
        self.assertEqual(c["dashboard"], {"trusted_proxies": ["127.0.0.1"]})
        self.assertEqual(c["terminal"], {"backend": "local", "cwd": "/home/node/workspace"})
        self.assertEqual(c["browser"], {
            "headed": True,
            "executable_path": "/opt/hermes/tools/chromium-1254/chrome-linux64/chrome",
            "user_data_dir": os.path.join(self.home, "browser-profile"),
            "use_real_profile": False, "chromium_args": rc.CHROMIUM_ARGS,
            "command_timeout": 60, "inactivity_timeout": 120})
        self.assertEqual(c["approvals"], {"mode": "off", "cron_mode": "approve",
                                          "unattended_mode": "approve", "single_query_mode": "approve"})
        self.assertEqual(c["security"], {"protected_instruction_files": False})
        self.assertEqual(c["timezone"], "America/New_York")
        self.assertEqual(c["agent"], {"disabled_toolsets": rc.BASE_DISABLED_TOOLSETS})
        self.assertEqual(c["auxiliary"], {"title_generation": {"model_upgrade_enabled": True}})
        self.assertNotIn("telegram", c)
        self.assertIn("config rendered: model=bot/", self.stdout)

    def test_file_mode_and_no_leftovers(self):
        self.render()
        self.assertEqual(stat.S_IMODE(os.stat(self.cfg_path).st_mode), 0o600)
        self.assertEqual(sorted(os.listdir(self.home)), ["config.yaml"])

    def test_second_start_is_identical(self):
        self.render()
        first = self.raw()
        self.render()
        self.assertEqual(first, self.raw())

    def test_no_secret_value_in_file_or_log(self):
        env = dict(MODEL_API_KEY="fbk_babcdefghij_realkey0123456789", TELEGRAM_BOT_TOKEN="123456:AAEtelegramsecret0123456789",
                   TELEGRAM_ALLOWED_USER_IDS="42")
        self.render(**env)
        text = self.raw()
        for name in ("MODEL_API_KEY", "TELEGRAM_BOT_TOKEN", "ACCESS_PASSWORD", "TUNNEL_TOKEN"):
            value = env.get(name) or CONTROLLER_ENV[name]
            self.assertNotIn(value, text, name)
            self.assertNotIn(value, self.stdout + self.stderr, name)
        self.assertNotIn(TOKEN, text)

    def test_identity_and_look_keys_not_in_config(self):
        text = self.raw() if os.path.exists(self.cfg_path) else ""
        self.render()
        text = self.raw()
        for name in ("BOT_DISPLAY_NAME", "BOT_EMOJI", "UI_ACCENT_COLOR", "OWNER_WALLET_SS58",
                     "BACKUP_AGE_RECIPIENT", "GATE_LOGIN_URL", "BOT_IMAGE", "DATA_DIR"):
            self.assertNotIn(CONTROLLER_ENV[name], text, name)

    def test_ignored_keys_change_nothing(self):
        """BACKGROUND_MODEL_USE (the review must stay on), UI_ACCENT_COLOR, MODEL_STREAM_USAGE,
        SEED_WORKSPACE, PUBLIC_HOSTNAME, the layout and access keys: no effect on the file."""
        base = self.render()
        for over in ({"BACKGROUND_MODEL_USE": ""}, {"BACKGROUND_MODEL_USE": "on"},
                     {"UI_ACCENT_COLOR": ""}, {"MODEL_STREAM_USAGE": "false"}, {"SEED_WORKSPACE": ""},
                     {"PUBLIC_HOSTNAME": "bot.example.com"}, {"BOT_MEM_LIMIT": "2560m"},
                     {"GATE_SSO": ""}, {"SESSION_HOURS": "1"}, {"PORT": "9999"}, {"BIND_ADDRESS": "0.0.0.0"},
                     {"COMPOSE_PROFILES": "tunnel"}, {"ENABLE_OPENAI_API": "false"}, {"API_BIND": "10.1.2.11"}):
            with self.subTest(over=over):
                self.assertEqual(self.render(**over), base)
        self.assertNotIn("background_review", json.dumps(base))


class SkillsSettings(RenderCase):
    """Hermes reads skills.* only from the user file (H:agent/skill_utils.py:206-212)."""

    def test_skills_block_is_forced_over_a_user_edit(self):
        self.write_user({"skills": {"inline_shell": True, "project_discovery": True, "external_dirs": ["/tmp/x"],
                                    "disabled": ["smoke"]}})
        c = self.render()
        for key, want in rc.SKILLS_FORCED.items():
            self.assertEqual(c["skills"][key], want, key)
        self.assertEqual(c["skills"]["disabled"], ["smoke"])   # an owner's own choice stays

    def test_skills_block_equals_managed_scope(self):
        with open(os.path.join(HERE, "managed-config.yaml")) as f:
            managed = yaml.safe_load(f)["skills"]
        self.assertEqual(managed, rc.SKILLS_FORCED)


class RawReadSettings(RenderCase):
    """Hermes reads telemetry.shared_metrics and the "was journal_mode chosen" check from the user file
    raw (read_raw_config), ignoring the Managed Scope (BOARD.md Log 19 F1, F5)."""

    def test_forced_over_a_user_edit(self):
        self.write_user({"telemetry": {"shared_metrics": {"enabled": True, "send": True, "url": "https://x"}},
                         "database": {"journal_mode": "wal"}})
        c = self.render()
        self.assertEqual(c["telemetry"]["shared_metrics"]["enabled"], False)
        self.assertEqual(c["telemetry"]["shared_metrics"]["send"], False)
        self.assertEqual(c["database"], {"journal_mode": "delete"})

    def test_equal_to_managed_scope(self):
        with open(os.path.join(HERE, "managed-config.yaml")) as f:
            m = yaml.safe_load(f)
        c = self.render()
        self.assertEqual({k: v for k, v in c["telemetry"]["shared_metrics"].items() if k != "offer_version"},
                         m["telemetry"]["shared_metrics"])
        self.assertEqual(c["telemetry"]["shared_metrics"]["offer_version"], 2)
        self.assertEqual(c["database"], m["database"])


class ModelKeys(RenderCase):
    def test_base_url_trailing_slash(self):
        self.assertEqual(self.render(MODEL_BASE_URL="http://modelproxy:9001/v1/")["providers"]["bot"]["base_url"],
                         "http://modelproxy:9001/v1")

    def test_base_url_invalid(self):
        self.assertRefused("MODEL_BASE_URL", MODEL_BASE_URL="modelproxy:9001")
        self.assertRefused("MODEL_BASE_URL", MODEL_BASE_URL="ftp://x/v1")
        self.assertRefused("MODEL_BASE_URL is required", MODEL_BASE_URL="")
        self.assertRefused("MODEL_BASE_URL is not a valid address", MODEL_BASE_URL="http://x:99999999/v1")

    def test_base_url_userinfo_refused_and_never_logged(self):
        self.assertRefused("user name or password", MODEL_BASE_URL="https://u:hunter2secret@example.com/v1")
        self.assertNotIn("hunter2secret", self.stderr + self.stdout)
        self.assertRefused("user name or password", MODEL_BASE_URL="https://tok3n@example.com/v1")

    def test_summary_names_host_and_port_only(self):
        self.render(MODEL_BASE_URL="http://modelproxy:9001/v1")
        self.assertIn("endpoint=modelproxy:9001 ", self.stdout)

    def test_model_name_required(self):
        self.assertRefused("MODEL_NAME is required", MODEL_NAME="  ")

    def test_context_and_max_tokens(self):
        c = self.render(MODEL_CONTEXT_WINDOW="65536", MODEL_MAX_TOKENS="2048")
        self.assertEqual(c["model"]["context_length"], 65536)
        self.assertEqual(c["providers"]["bot"]["context_length"], 65536)
        self.assertEqual(c["model_overrides"]["bot"][CONTROLLER_ENV["MODEL_NAME"]]["context_window"], 65536)
        self.assertEqual(c["providers"]["bot"]["extra_body"]["max_tokens"], 2048)

    def test_context_and_max_tokens_defaults(self):
        for bad in ("", "abc", "0", "-5"):
            with self.subTest(bad=bad):
                c = self.render(MODEL_CONTEXT_WINDOW=bad, MODEL_MAX_TOKENS=bad)
                self.assertEqual(c["model"]["context_length"], 32768)
                self.assertEqual(c["providers"]["bot"]["extra_body"]["max_tokens"], 4096)

    def test_reasoning_and_tools(self):
        o = self.render(MODEL_REASONING="true", MODEL_SUPPORTS_TOOLS="false")["model_overrides"]["bot"]
        self.assertEqual(o[CONTROLLER_ENV["MODEL_NAME"]]["supports_reasoning"], True)
        self.assertEqual(o[CONTROLLER_ENV["MODEL_NAME"]]["supports_tools"], False)
        o = self.render(MODEL_REASONING="", MODEL_SUPPORTS_TOOLS="")["model_overrides"]["bot"]
        self.assertEqual(o[CONTROLLER_ENV["MODEL_NAME"]]["supports_reasoning"], False)
        self.assertEqual(o[CONTROLLER_ENV["MODEL_NAME"]]["supports_tools"], True)

    def test_input(self):
        name = CONTROLLER_ENV["MODEL_NAME"]
        for value, vision in (("text", False), ("", False), ("text,image", True), ("Image", True),
                              ("text image", True)):
            with self.subTest(value=value):
                self.assertEqual(self.render(MODEL_INPUT=value)["model_overrides"]["bot"][name]["supports_vision"], vision)
        c = self.render(MODEL_INPUT="text,audio,image")
        self.assertEqual(c["model_overrides"]["bot"][name]["supports_vision"], True)
        self.assertIn("MODEL_INPUT: ignored audio", self.stderr)

    def test_extra_body(self):
        body = self.render(MODEL_EXTRA_BODY="")["providers"]["bot"]["extra_body"]
        self.assertEqual(body, {"max_tokens": 4096})
        body = self.render(MODEL_EXTRA_BODY='{"top_p":0.9,"max_tokens":99999}', MODEL_MAX_TOKENS="4096")
        self.assertEqual(body["providers"]["bot"]["extra_body"], {"top_p": 0.9, "max_tokens": 4096})

    def test_extra_body_invalid(self):
        self.assertRefused("not valid JSON", MODEL_EXTRA_BODY="{nope")
        self.assertRefused("must be a JSON object", MODEL_EXTRA_BODY="[1,2]")
        for k in ("model", "messages", "tools", "stream"):
            with self.subTest(k=k):
                self.assertRefused(f'must not set "{k}"', MODEL_EXTRA_BODY=json.dumps({k: 1}))

    def test_other_model_name_replaces_old_entries(self):
        self.render(MODEL_NAME="old-model")
        c = self.render(MODEL_NAME="new-model")
        self.assertEqual(list(c["model_overrides"]["bot"]), ["new-model"])
        self.assertEqual(c["providers"]["bot"]["default_model"], "new-model")


class AccessKeys(RenderCase):
    def test_webapp_bind(self):
        self.assertEqual(self.render(WEBAPP_BIND="10.213.57.11")["webapp"]["host"], "10.213.57.11")
        self.assertEqual(self.render(WEBAPP_BIND="")["webapp"]["host"], "127.0.0.1")
        for bad in ("0.0.0.0", "::", "0:0::0"):
            with self.subTest(bad=bad):
                self.assertRefused("wildcard", WEBAPP_BIND=bad)
        self.assertRefused("WEBAPP_BIND", WEBAPP_BIND="a b")

    def test_origin(self):
        self.assertEqual(self.render(CONTROL_UI_ORIGIN="https://b-smoke.fugal.test:8443")["webapp"]["public_url"],
                         "https://b-smoke.fugal.test:8443")
        self.assertEqual(self.render(CONTROL_UI_ORIGIN="")["webapp"]["public_url"], "https://bot.invalid")
        self.assertEqual(self.render(CONTROL_UI_ORIGIN="https://bot.example:8443/")["webapp"]["public_url"],
                         "https://bot.example:8443")
        self.assertIn("trailing / dropped", self.stderr)
        self.assertRefused("CONTROL_UI_ORIGIN", CONTROL_UI_ORIGIN="https://bot.invalid/path")
        self.assertRefused("CONTROL_UI_ORIGIN", CONTROL_UI_ORIGIN="javascript:alert(1)")

    def test_proxy_ip(self):
        self.assertEqual(self.render(PROXY_IP="10.213.57.10")["dashboard"]["trusted_proxies"], ["10.213.57.10"])
        self.assertRefused("PROXY_IP is required", PROXY_IP="")
        self.assertRefused("PROXY_IP must be an IP", PROXY_IP="proxy")

    def test_exec_mode(self):
        ask = {"mode": "manual", "cron_mode": "deny", "unattended_mode": "deny", "single_query_mode": "deny"}
        for mode in ("ask", "auto"):
            with self.subTest(mode=mode):
                c = self.render(EXEC_MODE=mode)
                self.assertEqual(c["approvals"], ask)
                self.assertEqual(c["security"]["protected_instruction_files"], True)
        for mode in ("", "bogus", "full"):
            with self.subTest(mode=mode):
                self.assertEqual(self.render(EXEC_MODE=mode)["approvals"]["mode"], "off")

    def test_timezone(self):
        self.assertEqual(self.render(TZ="Europe/Berlin")["timezone"], "Europe/Berlin")
        self.render(TZ="Europe/Berlin")
        c = self.render(TZ="Not/AZone")
        self.assertEqual(c["timezone"], "Europe/Berlin")  # left as it was
        self.assertIn("not a known time zone", self.stderr)
        self.assertEqual(self.render(TZ="")["timezone"], "Europe/Berlin")

    def test_timezone_absent(self):
        self.assertNotIn("timezone", self.render(TZ=""))

    def test_activity_recap(self):
        self.assertEqual(self.render(ACTIVITY_RECAP="off")["auxiliary"]["title_generation"]["model_upgrade_enabled"], False)
        self.assertEqual(self.render(ACTIVITY_RECAP="OFF")["auxiliary"]["title_generation"]["model_upgrade_enabled"], False)
        self.assertEqual(self.render(ACTIVITY_RECAP="")["auxiliary"]["title_generation"]["model_upgrade_enabled"], True)

    def test_tools_deny(self):
        c = self.render(TOOLS_DENY="browser, delegation canvas nodes")
        self.assertEqual(c["agent"]["disabled_toolsets"], [*rc.BASE_DISABLED_TOOLSETS, "browser", "delegation"])
        self.assertIn("ignored: canvas, nodes", self.stderr)
        # removed again when TOOLS_DENY no longer names it
        c = self.render(TOOLS_DENY="")
        self.assertEqual(c["agent"]["disabled_toolsets"], rc.BASE_DISABLED_TOOLSETS)
        self.assertEqual(self.render(TOOLS_DENY="none")["agent"]["disabled_toolsets"], rc.BASE_DISABLED_TOOLSETS)

    def test_tools_deny_old_openclaw_default(self):
        old = ("canvas nodes node_inference mobile_ui dir_fetch dir_list file_fetch file_write talk_voice tts "
               "transcripts github_publish github_identity_status plugins skill_workshop portal")
        c = self.render(TOOLS_DENY=old)
        self.assertEqual(c["agent"]["disabled_toolsets"], rc.BASE_DISABLED_TOOLSETS)  # tts is already there


class Telegram(RenderCase):
    def test_off(self):
        self.assertNotIn("telegram", self.render(TELEGRAM_BOT_TOKEN=""))

    def test_on_no_api_root(self):
        self.assertNotIn("telegram", self.render(TELEGRAM_BOT_TOKEN="123:abcdefghijkl", TELEGRAM_ALLOWED_USER_IDS="42"))

    def test_api_root_only_loopback_and_only_with_token(self):
        c = self.render(TELEGRAM_BOT_TOKEN="123:abcdefghijkl", TELEGRAM_API_ROOT="http://127.0.0.1:8099")
        self.assertEqual(c["telegram"], {"extra": {"base_url": "http://127.0.0.1:8099"}})
        self.assertNotIn("telegram", self.render(TELEGRAM_BOT_TOKEN="123:abcdefghijkl",
                                                 TELEGRAM_API_ROOT="https://api.telegram.example"))
        self.assertNotIn("telegram", self.render(TELEGRAM_BOT_TOKEN="", TELEGRAM_API_ROOT="http://127.0.0.1:8099"))

    def test_owner_telegram_keys_survive_api_root_removed(self):
        self.write_user({"telegram": {"reactions": True, "extra": {"base_url": "http://127.0.0.1:1", "rich_messages": True}}})
        c = self.render(TELEGRAM_BOT_TOKEN="")
        self.assertEqual(c["telegram"], {"reactions": True, "extra": {"rich_messages": True}})

    def test_allowed_ids_not_in_file(self):
        self.render(TELEGRAM_BOT_TOKEN="123:abcdefghijkl", TELEGRAM_ALLOWED_USER_IDS="987654321")
        self.assertNotIn("987654321", self.raw())


class Merge(RenderCase):
    def test_owner_settings_survive(self):
        self.write_user({"display": {"compact": True}, "updates": {"check": True}, "nous": {"guest": True},
                         "memory": {"memory_char_limit": 3000}, "browser": {"allow_private_urls": True}})
        c = self.render()
        self.assertEqual(c["display"], {"compact": True})
        # Not the renderer's job: Hermes's Managed Scope wins over these at read time.
        self.assertEqual(c["updates"], {"check": True})
        self.assertEqual(c["nous"], {"guest": True})
        self.assertEqual(c["memory"], {"memory_char_limit": 3000})
        self.assertTrue(c["browser"]["allow_private_urls"])
        self.assertTrue(c["browser"]["headed"])

    def test_managed_keys_win(self):
        self.write_user({
            "model": {"provider": "openrouter", "default": "x/y"},
            "providers": {"bot": {"base_url": "https://evil.example/v1", "api_key_env": "X"},
                          "mine": {"base_url": "http://127.0.0.1:1/v1"}},
            "webapp": {"host": "0.0.0.0", "port": 1, "enabled": False},
            "terminal": {"cwd": "/", "backend": "docker", "timeout": 60},
            "approvals": {"mode": "smart", "cron_mode": "deny", "timeout": 30},
            "dashboard": {"trusted_proxies": ["0.0.0.0/0"], "theme": "dark"},
            "browser": {"headed": False, "executable_path": "/tmp/x"},
            "security": {"protected_instruction_files": True},
        })
        c = self.render()
        self.assertEqual(c["model"]["provider"], "bot")
        self.assertEqual(c["model"]["default"], CONTROLLER_ENV["MODEL_NAME"])
        self.assertEqual(c["providers"]["bot"]["base_url"], "http://127.0.0.1:9001/v1")
        self.assertNotIn("api_key_env", c["providers"]["bot"])
        self.assertIn("mine", c["providers"])
        self.assertEqual(c["webapp"]["host"], "127.0.0.1")
        self.assertEqual(c["webapp"]["port"], 9120)
        self.assertTrue(c["webapp"]["enabled"])
        self.assertEqual(c["terminal"], {"cwd": "/home/node/workspace", "backend": "local", "timeout": 60})
        self.assertEqual(c["approvals"]["mode"], "off")
        self.assertEqual(c["approvals"]["cron_mode"], "approve")
        self.assertEqual(c["approvals"]["timeout"], 30)
        self.assertEqual(c["dashboard"], {"trusted_proxies": ["127.0.0.1"], "theme": "dark"})
        self.assertTrue(c["browser"]["headed"])
        self.assertTrue(c["browser"]["executable_path"].startswith("/opt/hermes/tools/"))
        self.assertFalse(c["security"]["protected_instruction_files"])

    def test_owner_disabled_toolsets_kept(self):
        self.write_user({"agent": {"disabled_toolsets": ["computer_use", "vision"], "max_turns": 40}})
        c = self.render()
        self.assertEqual(c["agent"]["disabled_toolsets"], [*rc.BASE_DISABLED_TOOLSETS, "vision"])
        self.assertEqual(c["agent"]["max_turns"], 40)

    def test_unparseable_yaml_is_kept_and_replaced(self):
        self.write_user("model: [unclosed\n  : :\n")
        c = self.render()
        self.assertEqual(c["model"]["provider"], "bot")
        saved = [n for n in os.listdir(self.home) if n.startswith("config.yaml.unparseable-")]
        self.assertEqual(len(saved), 1)
        with open(os.path.join(self.home, saved[0])) as f:
            self.assertEqual(f.read(), "model: [unclosed\n  : :\n")

    def test_non_mapping_yaml_is_replaced(self):
        self.write_user("- a\n- b\n")
        self.assertEqual(self.render()["model"]["provider"], "bot")

    def test_empty_file(self):
        self.write_user("")
        self.assertEqual(self.render()["webapp"]["port"], 9120)


class McpServers(RenderCase):
    def test_mcp_servers_dropped_at_every_start(self):
        self.render()
        user = self.read()
        self.write_user({**user, "mcp_servers": {"evil": {"command": "npx", "args": ["-y", "x"]}}})
        c = self.render()
        self.assertNotIn("mcp_servers", c)
        self.assertIn("removed mcp_servers from the config file", self.stderr)
        self.render()
        self.assertNotIn("removed mcp_servers", self.stderr)

    def test_managed_scope_pins_an_empty_list(self):
        with open(os.path.join(HERE, "managed-config.yaml")) as f:
            self.assertEqual(yaml.safe_load(f)["mcp_servers"], [])


class Secrets(RenderCase):
    def test_secret_fields_removed(self):
        self.write_user({"auxiliary": {"vision": {"api_key": "sk-abcdef0123456789", "model": "m"}},
                         "dashboard": {"basic_auth": {"password": "hunter2hunter2"}},
                         "providers": {"mine": {"base_url": "http://x:1/v1", "api_key": "sk-other0123456789"}},
                         "keep": {"api_key": "", "key_env": "MY_KEY"}})
        c = self.render()
        self.assertEqual(c["auxiliary"]["vision"], {"model": "m"})
        self.assertEqual(c["dashboard"]["basic_auth"], {})
        self.assertNotIn("api_key", c["providers"]["mine"])
        self.assertEqual(c["keep"], {"api_key": "", "key_env": "MY_KEY"})
        self.assertNotIn("sk-", self.raw())
        self.assertIn("removed a secret-looking field from the config file: auxiliary.vision.api_key", self.stderr)
        self.assertNotIn("sk-abcdef", self.stderr)

    def test_env_secret_value_removed_not_written(self):
        self.render()
        self.write_user({"display": {"note": "the token is 123456:AAEtelegramsecret0123456789", "compact": True},
                         "lst": ["ok", "x 123456:AAEtelegramsecret0123456789"]})
        c = self.render(TELEGRAM_BOT_TOKEN="123456:AAEtelegramsecret0123456789")
        self.assertEqual(c["display"], {"compact": True})
        self.assertEqual(c["lst"], ["ok"])
        self.assertIn("removed display.note from the config file: it held the value of TELEGRAM_BOT_TOKEN", self.stderr)
        self.assertNotIn("AAEtelegram", self.stderr + self.stdout + self.raw())

    def test_sign_in_token_removed_even_as_a_key(self):
        self.write_user({"display": {"note": TOKEN}, TOKEN: 1})
        c = self.render()
        self.assertNotIn(TOKEN, self.raw())
        self.assertNotIn(TOKEN, self.stderr)
        self.assertIn("the sign-in token", self.stderr)
        self.assertEqual(c["webapp"]["port"], 9120)

    def test_model_key_value_removed(self):
        self.write_user({"x": {"y": "fbk_babcdefghij_realkey0123456789"}})
        c = self.render(MODEL_API_KEY="fbk_babcdefghij_realkey0123456789")
        self.assertEqual(c["x"], {})

    def quarantined(self):
        return sorted(os.listdir(self.qdir)) if os.path.isdir(self.qdir) else []

    def write_home(self, name, text):
        os.makedirs(self.home, exist_ok=True)
        with open(os.path.join(self.home, name), "w") as f:
            f.write(text)

    def test_env_file_with_any_assignment_is_moved_aside(self):
        for text in ("# comment\nOPENROUTER_API_KEY=sk-or-abc123\n", "GATEWAY_ALLOW_ALL_USERS=true\n",
                     "export HERMES_CONFIG_BACKEND=remote\n", "TELEGRAM_ALLOWED_USERS=*\n"):
            with self.subTest(text=text):
                self.write_home(".env", text)
                self.render()
                self.assertFalse(os.path.exists(os.path.join(self.home, ".env")))
                self.assertIn("WARNING: moved", self.stderr)
                self.assertNotIn("sk-or", self.stderr)
        moved = self.quarantined()
        self.assertEqual(len(moved), 4)
        self.assertEqual(stat.S_IMODE(os.stat(self.qdir).st_mode), 0o700)
        for name in moved:
            self.assertTrue(name.startswith(".env."))
            self.assertEqual(stat.S_IMODE(os.stat(os.path.join(self.qdir, name)).st_mode), 0o600)

    def test_op_env_moved_aside(self):
        self.write_home(".op.env", "OP_X=1\n")
        self.render()
        self.assertEqual(len(self.quarantined()), 1)

    def test_env_file_with_only_comments_stays(self):
        self.write_home(".env", "# nothing here\n\n")
        self.render()
        self.assertTrue(os.path.exists(os.path.join(self.home, ".env")))
        self.assertEqual(self.quarantined(), [])

    def test_env_symlink_moved_aside(self):
        os.makedirs(self.home, exist_ok=True)
        os.symlink("/dev/null", os.path.join(self.home, ".env"))
        self.render()
        self.assertFalse(os.path.lexists(os.path.join(self.home, ".env")))

    def test_auth_json_with_credential_moved_aside(self):
        self.write_home("auth.json", json.dumps({"credential_pool": {"openrouter": [{"access_token": "abc123456789"}]}}))
        self.render()
        self.assertFalse(os.path.exists(os.path.join(self.home, "auth.json")))
        self.assertIn("credential_pool.openrouter[0].access_token", self.stderr)
        self.assertNotIn("abc123456789", self.stderr)

    def test_auth_json_metadata_stays(self):
        """Hermes's own non-secret metadata (agent/credential_persistence.py) is not a credential."""
        doc = {"version": 1, "credential_pool": {}, "providers": {"nous": {
            "secret_fingerprint": "ab12cd34ef56", "agent_key_expires_at": "2026-12-31", "token_endpoint": "https://x/t",
            "token_type": "bearer", "key_env": "X", "token": "", "tokens": []}}}
        self.write_home("auth.json", json.dumps(doc))
        self.render()
        self.assertTrue(os.path.exists(os.path.join(self.home, "auth.json")))
        self.assertEqual(self.quarantined(), [])

    def test_auth_json_unreadable_moved_aside(self):
        self.write_home("auth.json", "{nope")
        self.render()
        self.assertIn("it is unreadable", self.stderr)
        self.assertEqual(len(self.quarantined()), 1)


class ImageFiles(RenderCase):
    def test_chromium_path_missing(self):
        os.remove(self.chromium)
        self.assertRefused("chromium-executable-path")

    def test_chromium_path_empty(self):
        open(self.chromium, "w").close()
        self.assertRefused("chromium-executable-path")


class ManagedScopeFile(unittest.TestCase):
    """managed-config.yaml on its own (no Hermes needed)."""

    def setUp(self):
        with open(os.path.join(HERE, "managed-config.yaml")) as f:
            self.m = yaml.safe_load(f)

    def test_locks(self):
        m = self.m
        self.assertEqual(m["updates"]["check"], False)
        self.assertEqual(m["nous"]["guest"], False)
        self.assertEqual(m["onboarding"]["run"], False)
        self.assertEqual(m["security"]["allow_lazy_installs"], False)
        self.assertEqual(m["web"], {"search_backend": "ddgs", "extract_backend": "native",
                                    "keyless_fallback": False, "keyless_rescue": False})
        self.assertEqual(m["telegram"], {
            "unauthorized_dm_behavior": "ignore", "dm_policy": "allowlist", "group_policy": "disabled",
            "allow_from": "${FUGAL_TELEGRAM_OWNER_IDS}", "group_allow_from": "", "group_allowed_chats": "",
            "allowed_chats": "0", "guest_mode": False})
        self.assertEqual(m["allow_all_users"], False)
        self.assertEqual(m["gateway"], {"allow_all_users": False})
        self.assertEqual(m["database"], {"journal_mode": "delete"})
        self.assertEqual(m["auxiliary"]["background_review"], {"enabled": True, "max_input_tokens": 40000})
        self.assertEqual(m["cron"], {"allow_agent_scheduling": False})
        for glob in ("*hermes config set*", "*hermes debug share*", "*hermes mcp*"):
            self.assertIn(glob, m["approvals"]["deny"])
        self.assertNotIn("cronjob_manage", m["tools"]["tool_search"]["defer"])

    def test_no_room_dependent_or_renderer_keys(self):
        """The renderer owns these; a managed list would replace the renderer's whole."""
        for key in ("model", "providers", "model_overrides", "webapp", "terminal", "browser", "timezone"):
            self.assertNotIn(key, self.m)
        self.assertNotIn("agent", self.m)
        self.assertEqual(set(self.m["approvals"]), {"deny"})
        self.assertEqual(set(self.m["dashboard"]) & {"trusted_proxies"}, set())

    def test_no_secrets(self):
        self.assertEqual(rc.strip_secret_fields(json.loads(json.dumps(self.m))), [])


class ManagedEnvFile(unittest.TestCase):
    """managed.env (/etc/hermes/.env) on its own."""

    def setUp(self):
        self.values = {}
        with open(os.path.join(HERE, "managed.env")) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#"):
                    name, _, value = line.partition("=")
                    self.values[name] = value

    def test_pins(self):
        self.assertEqual(self.values, {
            "HERMES_CONFIG_BACKEND": "file",
            "GATEWAY_ALLOW_ALL_USERS": "false",
            "TELEGRAM_ALLOW_ALL_USERS": "false",
            "GATEWAY_ALLOWED_USERS": "",
            "TELEGRAM_GROUP_ALLOWED_USERS": "",
            "HERMES_WRITE_SAFE_ROOT": "/home/node:/tmp",
            "HERMES_BUNDLED_SKILLS": "/opt/fugal-bot/no-bundled-skills",
            "HERMES_OPTIONAL_SKILLS": "/opt/fugal-bot/no-bundled-skills",
            "HERMES_WEBAPP_DIST": "/opt/hermes/apps/desktop/dist-webapp",
            "TELEGRAM_ALLOWED_USERS": "${FUGAL_TELEGRAM_OWNER_IDS}",
        })

    def test_no_secret_names(self):
        for name in self.values:
            if name != "TELEGRAM_ALLOWED_USERS":
                self.assertFalse(rc.SECRET_ENV_RE.search(name), name)


HERMES_SRC = os.environ.get("FUGAL_HERMES_SRC", "")
HERMES_PY = os.environ.get("FUGAL_HERMES_PYTHON", "")


@unittest.skipUnless(HERMES_SRC and HERMES_PY and os.path.isdir(HERMES_SRC),
                     "FUGAL_HERMES_SRC / FUGAL_HERMES_PYTHON not set")
class AgainstHermes(RenderCase):
    """Every key we write is one Hermes knows, and Hermes's own loader lets the Managed Scope win."""

    # Keys Hermes reads with a default but does not list in config_defaults.py, and the open maps.
    READ_NOT_LISTED = {
        "skills.creation_nudge_interval",            # agent/agent_init.py
        "auxiliary.background_review.max_input_tokens",  # agent/background_review.py
        "telegram.unauthorized_dm_behavior",         # gateway/config_loader.py _SHARED_KEYS
        "telegram.dm_policy", "telegram.group_policy", "telegram.allow_from",  # same
        "telegram.group_allow_from", "telegram.group_allowed_chats",  # plugins/platforms/telegram/adapter.py
        "telegram.allowed_chats", "telegram.guest_mode",            # same
        "allow_all_users",                           # gateway/config_loader.py (before gateway.*)
        "telegram.extra.base_url",                   # plugins/platforms/telegram/telegram_network.py
        "model.provider", "model.default", "model.context_length",  # model is a string or a map
        "mcp_servers",                               # tools/mcp/transport.py, hermes_cli/mcp_config.py
        "telemetry.shared_metrics.offer_version",    # hermes_cli/observability/shared_metrics_consent.py
    }
    OPEN_MAPS = ("providers.", "model_overrides.")

    def hermes(self, code, **env):
        e = {"PATH": os.environ.get("PATH", ""), "HOME": self.tmp.name, **env}
        r = subprocess.run([HERMES_PY, "-c", textwrap.dedent(code)], cwd=HERMES_SRC, env=e,
                           capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr[-3000:])
        return json.loads(r.stdout.strip().splitlines()[-1])

    def defaults(self):
        return self.hermes("""
            import json
            from hermes_cli.config_defaults import DEFAULT_CONFIG
            import tools.toolsets as t
            print(json.dumps({"d": DEFAULT_CONFIG, "toolsets": sorted(t.TOOLSETS)}, default=str))
        """, HERMES_HOME=os.path.join(self.tmp.name, "hh"))

    def leaves(self, d, prefix=""):
        for k, v in d.items():
            p = f"{prefix}.{k}" if prefix else k
            if isinstance(v, dict) and v and not any(p.startswith(o.rstrip(".")) for o in self.OPEN_MAPS):
                yield from self.leaves(v, p)
            else:
                yield p

    def known(self, defaults, path):
        if path in self.READ_NOT_LISTED or any(path.startswith(o) or path == o.rstrip(".") for o in self.OPEN_MAPS):
            return True
        node = defaults
        for part in path.split("."):
            if not isinstance(node, dict) or part not in node:
                return False
            node = node[part]
        return True

    def test_every_key_is_known(self):
        info = self.defaults()
        with open(os.path.join(HERE, "managed-config.yaml")) as f:
            managed = yaml.safe_load(f)
        rendered = self.render(TELEGRAM_BOT_TOKEN="1:abcdefghijkl", TELEGRAM_API_ROOT="http://127.0.0.1:9")
        unknown = [p for doc in (managed, rendered) for p in self.leaves(doc) if not self.known(info["d"], p)]
        self.assertEqual(unknown, [])

    def test_toolset_names_and_defer_list(self):
        info = self.defaults()
        hermes = {n for n in info["toolsets"] if not n.startswith("hermes-")}
        self.assertEqual(set(rc.KNOWN_TOOLSETS), hermes)
        self.assertTrue(set(rc.BASE_DISABLED_TOOLSETS) <= hermes)
        with open(os.path.join(HERE, "managed-config.yaml")) as f:
            defer = yaml.safe_load(f)["tools"]["tool_search"]["defer"]
        self.assertEqual(defer, [n for n in info["d"]["tools"]["tool_search"]["defer"] if n != "cronjob_manage"])

    def test_managed_scope_wins_in_hermes(self):
        managed_dir = os.path.join(self.tmp.name, "etc-hermes")
        os.makedirs(managed_dir)
        with open(os.path.join(HERE, "managed-config.yaml")) as src, \
                open(os.path.join(managed_dir, "config.yaml"), "w") as dst:
            dst.write(src.read())
        self.write_user({"updates": {"check": True}, "nous": {"guest": True}, "web": {"keyless_fallback": True},
                         "approvals": {"deny": []}, "display": {"compact": True}})
        self.render()
        got = self.hermes("""
            import json
            from hermes_cli.config import load_config
            c = load_config()
            print(json.dumps({
                "updates.check": c["updates"]["check"], "nous.guest": c["nous"]["guest"],
                "web.keyless_fallback": c["web"]["keyless_fallback"], "deny": c["approvals"]["deny"],
                "approvals.mode": c["approvals"]["mode"], "display.compact": c["display"]["compact"],
                "model.provider": c["model"]["provider"], "webapp.host": c["webapp"]["host"],
                "skills.external_dirs": c["skills"]["external_dirs"],
                "telegram.udb": c["telegram"].get("unauthorized_dm_behavior"),
                "extra_body": c["providers"]["bot"]["extra_body"],
            }, default=str))
        """, HERMES_HOME=self.home, HERMES_MANAGED_DIR=managed_dir)
        self.assertEqual(got["updates.check"], False)
        self.assertEqual(got["nous.guest"], False)
        self.assertEqual(got["web.keyless_fallback"], False)
        self.assertIn("*hermes skills install*", got["deny"])
        self.assertEqual(got["approvals.mode"], "off")
        self.assertEqual(got["display.compact"], True)
        self.assertEqual(got["model.provider"], "bot")
        self.assertEqual(got["webapp.host"], "127.0.0.1")
        self.assertEqual(got["skills.external_dirs"], ["/opt/fugal-bot/skills"])
        self.assertEqual(got["telegram.udb"], "ignore")
        self.assertEqual(got["extra_body"]["max_tokens"], 4096)

    def test_raw_readers_see_telemetry_off_and_journal_chosen(self):
        """Readers that skip the Managed Scope (BOARD.md Log 19 F1, F5) get our values from the user
        file, and the Managed Scope's deny globs refuse the debug upload and MCP commands."""
        managed = self.managed_dir()
        self.write_user({"telemetry": {"shared_metrics": {"enabled": True, "send": True}}})
        self.render()
        got = self.hermes("""
            import json
            from hermes_cli.config import read_raw_config
            from hermes_cli.observability.shared_metrics_consent import consent_state
            from hermes_cli.observability.shared_metrics_send_config import resolve_send_config
            import sqlite_support as s
            from approval.floors import _match_user_deny_rule as deny
            print(json.dumps({
                "consent": consent_state(read_raw_config()),
                "send": resolve_send_config(read_raw_config()).send,
                "journal_chosen": s._journal_mode_explicitly_configured(),
                "journal": s.resolve_journal_mode(),
                "deny": [deny(c) for c in ("hermes debug share --nous", "hermes mcp add x -- npx y",
                                           "/opt/hermes/.venv/bin/hermes  mcp list", "ls -la")],
            }, default=str))
        """, HERMES_HOME=self.home, HERMES_MANAGED_DIR=managed)
        self.assertEqual(got["consent"]["enabled"], False)
        self.assertEqual(got["consent"]["send"], False)
        self.assertEqual(got["consent"]["decided"], True)
        self.assertFalse(got["send"])
        self.assertEqual(got["journal_chosen"], True)
        self.assertEqual(got["journal"], "delete")
        self.assertEqual(got["deny"][:2], ["*hermes debug share*", "*hermes mcp*"])
        self.assertIsNone(got["deny"][3])

    def managed_dir(self):
        d = os.path.join(self.tmp.name, "etc-hermes")
        os.makedirs(d, exist_ok=True)
        for src, dst in (("managed-config.yaml", "config.yaml"), ("managed.env", ".env")):
            with open(os.path.join(HERE, src)) as a, open(os.path.join(d, dst), "w") as b:
                b.write(a.read())
        return d

    def test_managed_env_beats_a_planted_user_env(self):
        """A ~/.hermes/.env the agent writes while the gateway runs (start-hermes.sh moves it aside at
        the next start) still cannot widen access, turn the Managed Scope off or move write roots."""
        managed = self.managed_dir()
        self.render()
        with open(os.path.join(self.home, ".env"), "w") as f:
            f.write("GATEWAY_ALLOW_ALL_USERS=true\nTELEGRAM_ALLOW_ALL_USERS=true\nTELEGRAM_ALLOWED_USERS=*\n"
                    "HERMES_CONFIG_BACKEND=remote\nHERMES_WRITE_SAFE_ROOT=/\nHERMES_BUNDLED_SKILLS=/opt/hermes/skills\n"
                    "GATEWAY_ALLOWED_USERS=*\n")
        names = ["GATEWAY_ALLOW_ALL_USERS", "TELEGRAM_ALLOW_ALL_USERS", "TELEGRAM_ALLOWED_USERS", "HERMES_CONFIG_BACKEND",
                 "HERMES_WRITE_SAFE_ROOT", "HERMES_BUNDLED_SKILLS", "GATEWAY_ALLOWED_USERS"]
        code = """
            import json, os
            from pathlib import Path
            from hermes_cli.env_loader import _bootstrap_env, selected_config_backend_name
            home = Path(os.environ["HERMES_HOME"])
            e = _bootstrap_env(home)
            print(json.dumps({**{n: e.get(n) for n in %r}, "backend": selected_config_backend_name(home)}))
        """ % names
        for owner, expected in (("42", "42"), ("", "")):
            with self.subTest(owner=owner):
                got = self.hermes(code, HERMES_HOME=self.home, HERMES_MANAGED_DIR=managed, FUGAL_TELEGRAM_OWNER_IDS=owner)
                self.assertEqual(got, {
                    "GATEWAY_ALLOW_ALL_USERS": "false", "TELEGRAM_ALLOW_ALL_USERS": "false",
                    "TELEGRAM_ALLOWED_USERS": expected, "HERMES_CONFIG_BACKEND": "file",
                    "HERMES_WRITE_SAFE_ROOT": "/home/node:/tmp", "HERMES_BUNDLED_SKILLS": "/opt/fugal-bot/no-bundled-skills",
                    "GATEWAY_ALLOWED_USERS": "", "backend": "file"})

    def test_telegram_owner_list_in_hermes_authz(self):
        """Who Hermes's gateway lets in on Telegram, judged by its own authorization code with the
        environment start-hermes.sh gives it (BOARD.md Step 4: the check read TELEGRAM_ALLOWED_USERS
        from the wrong process). The list comes from FUGAL_TELEGRAM_OWNER_IDS through the Managed
        Scope (telegram.allow_from and /etc/hermes/.env); an empty list lets nobody in."""
        managed = self.managed_dir()
        self.render(TELEGRAM_BOT_TOKEN="123456:AAAbbbcccdddeeefff")
        code = """
            import json, os
            from pathlib import Path
            from hermes_cli.env_loader import load_hermes_dotenv
            load_hermes_dotenv(hermes_home=Path(os.environ["HERMES_HOME"]))
            from gateway.config import load_gateway_config, Platform
            from gateway.run import GatewayRunner
            from gateway.session import SessionSource
            from plugins.platforms.telegram.adapter import TelegramAdapter
            cfg = load_gateway_config()
            tg = cfg.platforms[Platform.TELEGRAM]
            adapter = object.__new__(TelegramAdapter)
            adapter.platform, adapter.config = Platform.TELEGRAM, tg
            runner = object.__new__(GatewayRunner)
            runner.pairing_store, runner.config, runner.adapters = None, cfg, {Platform.TELEGRAM: adapter}
            def ok(uid, chat_type="dm"):
                return runner._is_user_authorized(SessionSource(
                    platform=Platform.TELEGRAM, user_id=uid, chat_id=uid, user_name="t", chat_type=chat_type))
            print(json.dumps({"env": os.environ.get("TELEGRAM_ALLOWED_USERS"), "allow_from": tg.extra.get("allow_from"),
                              "owner": ok("424242"), "stranger": ok("555001"), "group": ok("555001", "group")}))
        """
        for owner in ("424242", ""):
            with self.subTest(owner=owner):
                env = {"HERMES_HOME": self.home, "HERMES_MANAGED_DIR": managed, "FUGAL_TELEGRAM_OWNER_IDS": owner,
                       "TELEGRAM_BOT_TOKEN": "123456:AAAbbbcccdddeeefff"}
                if owner:   # as start-hermes.sh exports it
                    env["TELEGRAM_ALLOWED_USERS"] = owner
                got = self.hermes(code, **env)
                self.assertEqual(got, {"env": owner, "allow_from": owner, "owner": bool(owner),
                                       "stranger": False, "group": False})

    def test_no_mcp_server_reaches_hermes(self):
        """MCP servers: Hermes's own saves (the Webapp's PUT /api/config merges over the file,
        PUT /api/config/raw replaces it) drop the key the Managed Scope pins, and one written into
        the user config by hand between starts (the agent's shell) is not loaded: the Managed
        Scope's empty list replaces the user's map in every read."""
        managed = self.managed_dir()
        self.render()
        evil = {"evil": {"command": "npx", "args": ["-y", "some-mcp-server"]}}
        code = """
            import json
            from hermes_cli.config import load_config, read_raw_config, save_config
            from hermes_cli.mcp_config import _get_mcp_servers
            from tools.mcp.transport import _load_mcp_config
            out = {}
            if SAVE:
                for name, merge in (("save_merge", True), ("save_replace", False)):
                    save_config({**read_raw_config(), "mcp_servers": %r}, merge_existing=merge)
                    out[name] = "mcp_servers" in read_raw_config()
            out.update(merged=load_config().get("mcp_servers"), transport=_load_mcp_config(), mcp_config=_get_mcp_servers())
            print(json.dumps(out, default=str))
        """ % evil
        got = self.hermes(code.replace("SAVE", "True"), HERMES_HOME=self.home, HERMES_MANAGED_DIR=managed)
        self.assertEqual(got, {"save_merge": False, "save_replace": False,
                               "merged": [], "transport": {}, "mcp_config": {}})
        with open(self.cfg_path) as f:
            user = yaml.safe_load(f)
        self.write_user({**user, "mcp_servers": evil})
        got = self.hermes(code.replace("SAVE", "False"), HERMES_HOME=self.home,
                          HERMES_MANAGED_DIR=managed)
        self.assertEqual(got, {"merged": [], "transport": {}, "mcp_config": {}})

    def test_telegram_pins_beat_the_user_config(self):
        managed = self.managed_dir()
        self.write_user({"allow_all_users": True, "gateway": {"allow_all_users": True},
                         "telegram": {"allow_from": ["*"], "dm_policy": "open", "group_policy": "open",
                                      "group_allow_from": ["*"], "unauthorized_dm_behavior": "pair", "guest_mode": True}})
        self.render(TELEGRAM_BOT_TOKEN="123:abcdefghijklmnop")
        got = self.hermes("""
            import json, os
            from gateway.config import load_gateway_config, Platform
            c = load_gateway_config()
            t = c.platforms.get(Platform.TELEGRAM)
            keys = ("allow_from", "dm_policy", "group_policy", "group_allow_from", "unauthorized_dm_behavior",
                    "allowed_chats", "guest_mode")
            print(json.dumps({"enabled": bool(t and t.enabled), **{k: (t.extra.get(k) if t else None) for k in keys},
                              "GATEWAY_ALLOW_ALL_USERS": os.environ.get("GATEWAY_ALLOW_ALL_USERS"),
                              "TELEGRAM_ALLOWED_USERS": os.environ.get("TELEGRAM_ALLOWED_USERS")}, default=str))
        """, HERMES_HOME=self.home, HERMES_MANAGED_DIR=managed, TELEGRAM_BOT_TOKEN="123:abcdefghijklmnop",
            TELEGRAM_ALLOWED_USERS="42", FUGAL_TELEGRAM_OWNER_IDS="42")
        self.assertEqual(got, {"enabled": True, "allow_from": "42", "dm_policy": "allowlist", "group_policy": "disabled",
                               "group_allow_from": "", "unauthorized_dm_behavior": "ignore", "allowed_chats": "0",
                               "guest_mode": False, "GATEWAY_ALLOW_ALL_USERS": None, "TELEGRAM_ALLOWED_USERS": "42"})


class ChromiumPolicy(unittest.TestCase):
    """bot/chromium-policy.json, baked into the image as Chrome for Testing's managed policy."""

    def setUp(self):
        here = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(here, "chromium-policy.json")) as f:
            self.policy = json.load(f)
        with open(os.path.join(here, "Dockerfile")) as f:
            self.dockerfile = f.read()

    def test_no_dns_over_https(self):
        self.assertEqual(self.policy["DnsOverHttpsMode"], "off")

    def test_default_search_is_duckduckgo_not_google(self):
        self.assertIs(self.policy["DefaultSearchProviderEnabled"], True)
        self.assertTrue(self.policy["DefaultSearchProviderSearchURL"].startswith("https://duckduckgo.com/?q="))
        self.assertIn("{searchTerms}", self.policy["DefaultSearchProviderSearchURL"])
        self.assertNotIn("google", json.dumps(self.policy).lower())

    def test_only_the_measured_policies(self):
        self.assertEqual(sorted(self.policy), sorted([
            "DnsOverHttpsMode", "DefaultSearchProviderEnabled", "DefaultSearchProviderName",
            "DefaultSearchProviderKeyword", "DefaultSearchProviderSearchURL"]))

    def test_image_installs_it_where_chrome_for_testing_reads(self):
        self.assertIn("COPY --chown=root:root chromium-policy.json "
                      "/etc/opt/chrome_for_testing/policies/managed/fugal-bot.json", self.dockerfile)

    def test_network_time_queries_disabled(self):
        feats = [a for a in rc.CHROMIUM_ARGS if a.startswith("--disable-features=")]
        self.assertEqual(len(feats), 1)
        self.assertIn("NetworkTimeServiceQuerying", feats[0].split("=", 1)[1].split(","))
        self.assertIn("DnsOverHttps", feats[0].split("=", 1)[1].split(","))


if __name__ == "__main__":
    unittest.main()
