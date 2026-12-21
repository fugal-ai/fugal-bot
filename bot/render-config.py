"""Renders the bot's own Hermes config ($HERMES_HOME/config.yaml) from the environment at every start.

Runs as uid 1000 from entrypoint.sh on Hermes's Python (/opt/hermes/.venv/bin/python -I), which has
PyYAML. The existing file is read and deep-merged: the keys below are forced back to our values at
every start, everything else the owner changed survives. The locks that never depend on the room
(updates, installs, telemetry, sign-in methods, self-learning) are not here: they are in Hermes's
Managed Scope, /etc/hermes/config.yaml (managed-config.yaml in this directory), which Hermes lays
over this file and the agent cannot edit.

Secrets: none is ever written. The model key stays in the modelproxy service; this file only names
the variable that holds a placeholder (providers.bot.key_env). The Telegram token and the sign-in
token stay in the process environment and a read-only file. Before writing, the output is checked
for the value of every secret-looking variable in the environment and of the sign-in token file;
a match stops the start (exit 2) and nothing is written. Secret-looking fields an earlier hand edit
left in the file (api_key, password, token, ...) are removed, by name, with a log line.

The same start also refuses to go on (exit 2) if $HERMES_HOME/.env or auth.json holds a credential:
Hermes's own setup commands write keys there, and nothing in this bot may (SECURITY-NOTES.md).

Environment (as written by the controller or compose; see DESIGN.md section 4.6 for the full map):
  MODEL_BASE_URL, MODEL_NAME (required)  the model, reached through the model proxy
  MODEL_CONTEXT_WINDOW, MODEL_MAX_TOKENS, MODEL_REASONING, MODEL_SUPPORTS_TOOLS, MODEL_INPUT,
  MODEL_EXTRA_BODY
  WEBAPP_BIND, CONTROL_UI_ORIGIN, PROXY_IP  where the web chat listens and who may proxy it
  EXEC_MODE (full | ask | auto), TZ, ACTIVITY_RECAP, TOOLS_DENY
  TELEGRAM_BOT_TOKEN (presence only), TELEGRAM_API_ROOT (tests only)
Ignored on purpose (Hermes has no such setting, or does not need one): BACKGROUND_MODEL_USE,
UI_ACCENT_COLOR, MODEL_STREAM_USAGE, BOT_DISPLAY_NAME / BOT_EMOJI / OWNER_WALLET_SS58 (the seed
files carry those).
"""
from __future__ import annotations

import ipaddress
import json
import os
import re
import shutil
import sys
import time
from urllib.parse import urlsplit

import yaml

PROVIDER = "bot"
WEBAPP_PORT = 9120
DEFAULT_CONTEXT_WINDOW = 32768
DEFAULT_MAX_TOKENS = 4096
DEFAULT_ORIGIN = "https://bot.invalid"
CHROMIUM_PATH_FILE = "/etc/hermes/chromium-executable-path"
TOKEN_FILE = "/run/hermes-auth/hermes.token"
WORKSPACE = "/home/node/workspace"

# Toolsets taken out of every model request: they cannot work in this container, or cost model
# calls with no use here (about 8k prompt tokens a request). TOOLS_DENY adds to this list.
BASE_DISABLED_TOOLSETS = ["computer_use", "tts", "image_gen", "video_gen", "kanban", "connections"]
# Toolset names Hermes v1.0.4 knows (tools/toolsets.py TOOLSETS, without the hermes-* platform
# bundles). TOOLS_DENY entries outside this set are ignored with a log line (the old default list
# named OpenClaw tools). test_render_config.py compares it with the Hermes source.
KNOWN_TOOLSETS = frozenset({
    "bot_room", "browser", "catalog", "clarify", "code_execution", "coding", "computer_use",
    "connections", "context_engine", "cronjob", "debugging", "delegation", "desktop_ui", "discord",
    "discord_admin", "file", "image_gen", "kanban", "memory", "onboarding", "project", "safe",
    "search", "session_search", "skills", "terminal", "todo", "tts", "video", "video_gen", "vision",
    "web", "x_search",
})
# Leaf names that hold a credential when non-empty. Removed from the file wherever they appear.
SECRET_FIELDS = frozenset({
    "api_key", "apikey", "password", "secret", "token", "bot_token", "access_token",
    "refresh_token", "client_secret", "session_token",
})
SECRET_ENV_RE = re.compile(r"(KEY|TOKEN|SECRET|PASSWORD|PASSWD)", re.IGNORECASE)
_HOSTNAME_RE = re.compile(r"^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$")
_ORIGIN_RE = re.compile(r"^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$")
_API_ROOT_RE = re.compile(r"^http://127\.0\.0\.1:[0-9]{1,5}$")


class RenderError(Exception):
    """The start cannot go on. The message never contains a secret value."""


def log(msg: str) -> None:
    print(f"[fugal-bot] {msg}", file=sys.stderr, flush=True)


def is_obj(x) -> bool:
    return isinstance(x, dict)


def merge(base, over):
    """Deep merge: values in *over* win; dicts merge key by key; lists and scalars are replaced."""
    out = dict(base) if is_obj(base) else {}
    for k, v in over.items():
        out[k] = merge(out[k], v) if is_obj(v) and is_obj(out.get(k)) else v
    return out


def one_env(env, name: str) -> str:
    return (env.get(name) or "").strip()


def need(env, name: str) -> str:
    v = one_env(env, name)
    if not v:
        raise RenderError(f"{name} is required (set it in .env)")
    return v


def int_env(env, name: str, default: int) -> int:
    try:
        n = int(one_env(env, name))
    except ValueError:
        return default
    return n if n > 0 else default


def model_url(env) -> str:
    raw = need(env, "MODEL_BASE_URL").rstrip("/")
    parts = urlsplit(raw)
    if parts.scheme not in ("http", "https") or not parts.netloc:
        raise RenderError("MODEL_BASE_URL must be an http:// or https:// address")
    return raw


def model_inputs(env) -> list[str]:
    """Text always; "image" only for a model that takes image parts."""
    kinds = ["text"]
    for kind in re.split(r"[\s,]+", one_env(env, "MODEL_INPUT").lower()):
        if not kind or kind == "text":
            continue
        if kind != "image":
            raise RenderError(f'MODEL_INPUT: unknown value "{kind[:20]}" (use text or text,image)')
        if "image" not in kinds:
            kinds.append("image")
    return kinds


def extra_body(env, max_tokens: int) -> dict:
    """MODEL_EXTRA_BODY (a JSON object, e.g. the switch that turns a model's thinking off) plus the
    output cap. MODEL_MAX_TOKENS is the guard against runaway answers and wins over a max_tokens
    inside MODEL_EXTRA_BODY."""
    body: dict = {}
    text = one_env(env, "MODEL_EXTRA_BODY")
    if text:
        try:
            body = json.loads(text)
        except ValueError as e:
            raise RenderError(f"MODEL_EXTRA_BODY is not valid JSON ({e.msg})") from None
        if not is_obj(body):
            raise RenderError('MODEL_EXTRA_BODY must be a JSON object, e.g. '
                              '{"chat_template_kwargs":{"enable_thinking":false}}')
        for k in ("model", "messages", "tools", "stream"):
            if k in body:
                raise RenderError(f'MODEL_EXTRA_BODY must not set "{k}"')
    return {**body, "max_tokens": max_tokens}


def bind_address(env, name: str) -> str:
    """WEBAPP_BIND: one address. Never a wildcard: bound to 0.0.0.0 Hermes accepts every Host and
    Origin (hermes_cli/web_server_boundary.py)."""
    raw = one_env(env, name) or "127.0.0.1"
    try:
        ip = ipaddress.ip_address(raw)
    except ValueError:
        if not _HOSTNAME_RE.match(raw):
            raise RenderError(f"{name} must be one IP address or host name") from None
        return raw
    if ip.is_unspecified:
        raise RenderError(f"{name} must not be a wildcard address (0.0.0.0 or ::): bind the "
                          "container's own address or 127.0.0.1")
    return str(ip)


def proxy_ip(env) -> str:
    raw = need(env, "PROXY_IP")
    try:
        return str(ipaddress.ip_address(raw))
    except ValueError:
        raise RenderError("PROXY_IP must be an IP address") from None


def ui_origin(env) -> str:
    raw = one_env(env, "CONTROL_UI_ORIGIN") or DEFAULT_ORIGIN
    if not _ORIGIN_RE.match(raw):
        raise RenderError("CONTROL_UI_ORIGIN must be an origin like https://bot.invalid")
    return raw


def approvals_for(mode: str) -> dict:
    if mode == "full":
        return {"mode": "off", "cron_mode": "approve", "unattended_mode": "approve",
                "single_query_mode": "approve"}
    # ask, and auto: no "smart" mode, which spends a model call on each command.
    return {"mode": "manual", "cron_mode": "deny", "unattended_mode": "deny",
            "single_query_mode": "deny"}


def timezone(env):
    tz = one_env(env, "TZ")
    if not tz:
        return None
    try:
        from zoneinfo import ZoneInfo
        ZoneInfo(tz)
    except Exception:
        log(f'TZ "{tz[:40]}" is not a known time zone; timezone left as it is')
        return None
    return tz


def chromium_path(path: str) -> str:
    try:
        with open(path, encoding="utf-8") as f:
            exe = f.read().strip()
    except OSError:
        exe = ""
    if not exe:
        raise RenderError(f"{path} is missing or empty: the image has no browser recorded")
    return exe


def tools_deny(env) -> tuple[list[str], list[str]]:
    """Hermes toolsets named in TOOLS_DENY (others are logged and skipped), and the list of
    unknown names for the log."""
    raw = one_env(env, "TOOLS_DENY")
    if not raw or raw.lower() == "none":
        return [], []
    wanted, unknown = [], []
    for name in re.split(r"[\s,]+", raw):
        if not name:
            continue
        if name in KNOWN_TOOLSETS:
            if name not in wanted:
                wanted.append(name)
        else:
            unknown.append(name[:40])
    return wanted, unknown


def disabled_toolsets(current: dict, applied: dict, extra: list[str]) -> list[str]:
    """Ours, plus TOOLS_DENY, plus whatever the owner added; names an earlier start added from
    TOOLS_DENY and no longer wanted are taken out again."""
    before = (current.get("agent") or {}).get("disabled_toolsets") if is_obj(current.get("agent")) else None
    before = [x for x in before if isinstance(x, str)] if isinstance(before, list) else []
    previously = applied.get("toolsDeny") if isinstance(applied.get("toolsDeny"), list) else []
    out: list[str] = []
    for name in [*BASE_DISABLED_TOOLSETS, *extra, *[x for x in before if x not in previously]]:
        if name not in out:
            out.append(name)
    return out


def strip_secret_fields(node, path=""):
    """Remove non-empty secret-looking leaves from *node* in place; returns the dotted paths."""
    removed = []
    if is_obj(node):
        for k in list(node):
            p = f"{path}.{k}" if path else str(k)
            v = node[k]
            if str(k).lower() in SECRET_FIELDS and isinstance(v, str) and v.strip():
                del node[k]
                removed.append(p)
            else:
                removed += strip_secret_fields(v, p)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            removed += strip_secret_fields(v, f"{path}[{i}]")
    return removed


def secret_values(env, token_file: str) -> dict[str, str]:
    """name -> value for every value that must never reach the file."""
    out = {}
    for k, v in env.items():
        v = (v or "").strip()
        # A path (VNC_PASSWORD_FILE, a file: reference) names where a secret is, not the secret.
        if SECRET_ENV_RE.search(k) and len(v) >= 8 and not v.startswith(("/", "file:")):
            out[k] = v
    try:
        with open(token_file, encoding="utf-8") as f:
            t = f.read().strip()
        if len(t) >= 8:
            out["the sign-in token"] = t
    except OSError:
        pass
    return out


def check_no_credentials_on_disk(home: str) -> None:
    """D14: Hermes's own setup commands write keys to $HERMES_HOME/.env and auth.json. Nothing in
    this bot may; finding one stops the start, with the file and the variable named."""
    env_file = os.path.join(home, ".env")
    try:
        with open(env_file, encoding="utf-8-sig") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        lines = []
    except OSError as e:
        raise RenderError(f"{env_file} cannot be read ({e.strerror})") from None
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        name, _, value = line.partition("=")
        name = name.strip().removeprefix("export ").strip()
        value = value.strip().strip("'\"")
        if value and SECRET_ENV_RE.search(name):
            raise RenderError(f"{env_file} holds a credential ({name}); this bot keeps no key on "
                              "disk. Remove the line, then restart.")
    auth_file = os.path.join(home, "auth.json")
    try:
        with open(auth_file, encoding="utf-8-sig") as f:
            auth = json.load(f)
    except FileNotFoundError:
        return
    except (OSError, ValueError):
        raise RenderError(f"{auth_file} is unreadable; this bot keeps no credentials there. "
                          "Remove it, then restart.") from None

    def walk(node, path):
        if is_obj(node):
            for k, v in node.items():
                p = f"{path}.{k}" if path else str(k)
                if isinstance(v, str) and v.strip() and re.search(r"(token|key|secret|password)", str(k), re.I) \
                        and not str(k).lower().endswith(("_env", "_id", "_type")):
                    raise RenderError(f"{auth_file} holds a credential ({p}); this bot keeps no key on "
                                      "disk. Remove it, then restart.")
                walk(v, p)
        elif isinstance(node, list):
            for i, v in enumerate(node):
                walk(v, f"{path}[{i}]")

    walk(auth, "")


def build(env, current: dict, applied: dict, chromium_file: str):
    """Returns (config, next_applied, summary)."""
    base_url = model_url(env)
    name = need(env, "MODEL_NAME")
    ctx = int_env(env, "MODEL_CONTEXT_WINDOW", DEFAULT_CONTEXT_WINDOW)
    max_tokens = int_env(env, "MODEL_MAX_TOKENS", DEFAULT_MAX_TOKENS)
    inputs = model_inputs(env)
    body = extra_body(env, max_tokens)
    exec_mode = one_env(env, "EXEC_MODE")
    if exec_mode not in ("full", "ask", "auto"):
        exec_mode = "full"
    webapp_host = bind_address(env, "WEBAPP_BIND")
    origin = ui_origin(env)
    proxy = proxy_ip(env)
    exe = chromium_path(chromium_file)
    tz = timezone(env)
    deny, unknown = tools_deny(env)
    if unknown:
        log(f"TOOLS_DENY: not Hermes toolsets, ignored: {', '.join(unknown)}")
    telegram_on = bool(one_env(env, "TELEGRAM_BOT_TOKEN"))
    api_root = one_env(env, "TELEGRAM_API_ROOT")
    api_root = api_root if telegram_on and _API_ROOT_RE.match(api_root) else ""
    recap_off = one_env(env, "ACTIVITY_RECAP").lower() == "off"

    current = dict(current)
    removed = strip_secret_fields(current)
    for p in removed:
        log(f"removed a secret-looking field from the config file: {p}")

    forced = {
        "model": {"provider": PROVIDER, "default": name, "context_length": ctx},
        "providers": {PROVIDER: {
            "base_url": base_url,
            "key_env": "MODEL_API_KEY",
            "api_mode": "chat_completions",
            "default_model": name,
            "context_length": ctx,
            "extra_body": body,
        }},
        "model_overrides": {PROVIDER: {name: {
            "context_window": ctx,
            "supports_tools": one_env(env, "MODEL_SUPPORTS_TOOLS").lower() != "false",
            "supports_reasoning": one_env(env, "MODEL_REASONING").lower() == "true",
            # Explicit: Hermes's own catalog calls some text-only models image-capable.
            "supports_vision": "image" in inputs,
        }}},
        "webapp": {"enabled": True, "host": webapp_host, "port": WEBAPP_PORT, "public_url": origin},
        "dashboard": {"trusted_proxies": [proxy]},
        "terminal": {"backend": "local", "cwd": WORKSPACE},
        "browser": {
            "headed": True,
            "executable_path": exe,
            # One persistent profile on the desktop's screen (logins the owner makes there are the
            # agent's too). Hermes's backup rules and ours leave browser-profile out.
            "user_data_dir": os.path.join(env.get("HERMES_HOME") or "/home/node/.hermes", "browser-profile"),
            "use_real_profile": False,
            "command_timeout": 60,
            "inactivity_timeout": 120,
        },
        "approvals": approvals_for(exec_mode),
        "security": {"protected_instruction_files": exec_mode != "full"},
        "agent": {"disabled_toolsets": disabled_toolsets(current, applied, deny)},
        "auxiliary": {"title_generation": {"model_upgrade_enabled": not recap_off}},
    }
    if tz:
        forced["timezone"] = tz
    # A model entry an earlier start wrote for another model name is dropped (one model only).
    if is_obj(current.get("model_overrides")) and is_obj(current["model_overrides"].get(PROVIDER)):
        current["model_overrides"] = dict(current["model_overrides"])
        current["model_overrides"].pop(PROVIDER)
    if is_obj(current.get("providers")) and is_obj(current["providers"].get(PROVIDER)):
        current["providers"] = dict(current["providers"])
        current["providers"].pop(PROVIDER)

    out = merge(current, forced)

    # Telegram: Hermes reads the token from the environment (never this file). Only the test-only
    # stand-in Bot API address is ours to write; it goes when the environment no longer asks for it.
    tg = out.get("telegram")
    if is_obj(tg):
        tg = dict(tg)
        extra = dict(tg["extra"]) if is_obj(tg.get("extra")) else None
        if extra is not None:
            extra.pop("base_url", None)
            if extra:
                tg["extra"] = extra
            else:
                tg.pop("extra")
        if tg:
            out["telegram"] = tg
        else:
            out.pop("telegram")
    if api_root:
        out = merge(out, {"telegram": {"extra": {"base_url": api_root}}})

    next_applied = {"toolsDeny": deny} if deny else {}
    summary = (f"config rendered: model={PROVIDER}/{name} input={'+'.join(inputs)} "
               f"endpoint={urlsplit(base_url).netloc} max_tokens={max_tokens} "
               f"webapp={webapp_host}:{WEBAPP_PORT} exec={exec_mode} "
               f"telegram={'on' if telegram_on else 'off'}"
               f"{' extra-body-fields=' + ','.join(sorted(k for k in body if k != 'max_tokens')) if len(body) > 1 else ''}"
               f"{' recap=off' if recap_off else ''} toolsets-disabled={len(forced['agent']['disabled_toolsets'])}")
    return out, next_applied, summary


def write_atomic(path: str, text: str) -> None:
    tmp = f"{path}.tmp-{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def main(env=None) -> int:
    env = dict(os.environ if env is None else env)
    home = env.get("HERMES_HOME") or os.path.join(env.get("HOME") or "/home/node", ".hermes")
    env["HERMES_HOME"] = home
    cfg_path = os.path.join(home, "config.yaml")
    applied_path = os.path.join(home, "fugal-bot-applied.json")
    chromium_file = env.get("FUGAL_CHROMIUM_PATH_FILE") or CHROMIUM_PATH_FILE
    token_file = env.get("FUGAL_TOKEN_FILE") or TOKEN_FILE
    try:
        os.makedirs(home, mode=0o700, exist_ok=True)
        check_no_credentials_on_disk(home)

        current: dict = {}
        if os.path.exists(cfg_path):
            try:
                with open(cfg_path, encoding="utf-8-sig") as f:
                    loaded = yaml.safe_load(f)
                if loaded is None:
                    loaded = {}
                if not is_obj(loaded):
                    raise ValueError("top level is not a mapping")
                current = loaded
            except (ValueError, yaml.YAMLError, UnicodeDecodeError):
                bak = f"{cfg_path}.unparseable-{int(time.time() * 1000)}"
                shutil.copyfile(cfg_path, bak)
                os.chmod(bak, 0o600)
                log(f"existing config was not a YAML mapping; saved a copy to {bak} and starting fresh")
                current = {}
        applied: dict = {}
        try:
            with open(applied_path, encoding="utf-8") as f:
                a = json.load(f)
            if is_obj(a):
                applied = a
        except (OSError, ValueError):
            pass

        config, next_applied, summary = build(env, current, applied, chromium_file)
        text = yaml.safe_dump(config, sort_keys=False, allow_unicode=True, default_flow_style=False)
        for name, value in secret_values(env, token_file).items():
            if value in text:
                raise RenderError(f"refusing to write the config: it would contain the value of "
                                  f"{name}. Nothing was written.")
        write_atomic(cfg_path, text)
        try:
            if next_applied:
                write_atomic(applied_path, json.dumps(next_applied) + "\n")
            elif os.path.exists(applied_path):
                os.remove(applied_path)
        except OSError as e:
            log(f"could not record applied settings ({e.strerror}); continuing")
    except RenderError as e:
        log(str(e))
        return 2
    print(f"[fugal-bot] {summary}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
