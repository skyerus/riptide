"""Forward per-profile config.yaml MCP servers (such as Agent Signet) to Codex & Antigravity runtimes."""

from __future__ import annotations

import json
import logging
import os
from pathlib import Path
import re
import sys
import urllib.request
from typing import Any

logger = logging.getLogger(__name__)

_SAFE_CRED_RE = re.compile(r"[^A-Za-z0-9._-]")
_CREDSTORE_DIR = Path("/etc/credstore.encrypted")


def _json(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def profile_slug(home: Path) -> str:
    if home.parent.name == "profiles" and home.name:
        return home.name
    return "main"


def default_signet_credential_name(home: Path) -> str:
    return f"signet-{_SAFE_CRED_RE.sub('-', profile_slug(home))}"


def load_profile_config(home: Path) -> dict[str, Any]:
    cfg_path = home / "config.yaml"
    if not cfg_path.is_file():
        return {}
    try:
        raw = cfg_path.read_text("utf-8")
    except OSError:
        return {}
    try:
        from utils import fast_safe_load  # type: ignore[import-not-found]

        data = fast_safe_load(raw)
        return data if isinstance(data, dict) else {}
    except Exception:
        pass
    try:
        import yaml  # type: ignore[import-untyped]

        data = yaml.safe_load(raw)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _is_signet_server(name: str, env: dict[str, str]) -> bool:
    if name in ("agent-signet", "agent_signet"):
        return True
    return any(
        k in env
        for k in ("SIGNET_URL", "SIGNET_TOKEN", "SIGNET_TOKEN_FILE", "SIGNET_TOKEN_CREDENTIAL", "AGENT_HUB_URL")
    )


def profile_signet_credential_name(home: Path) -> str | None:
    cfg = load_profile_config(home)
    servers = cfg.get("mcp_servers")
    if isinstance(servers, dict):
        for name, spec in servers.items():
            if not isinstance(spec, dict) or spec.get("enabled") is False:
                continue
            env = spec.get("env")
            if isinstance(env, dict) and _is_signet_server(str(name), {str(k): str(v) for k, v in env.items()}):
                cred = str(env.get("SIGNET_TOKEN_CREDENTIAL") or "").strip()
                if cred:
                    return cred
    candidate = default_signet_credential_name(home)
    cred_dir = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
    if cred_dir and (Path(cred_dir) / candidate).is_file():
        return candidate
    if (_CREDSTORE_DIR / f"{candidate}.cred").is_file():
        return candidate
    return None


def profile_has_signet(home: Path) -> bool:
    return (home / "signet.token").is_file() or profile_signet_credential_name(home) is not None


def profile_signet_env(home: Path) -> dict[str, str]:
    env: dict[str, str] = {"SIGNET_BROWSER_SCOPE": str(home)}
    cred = profile_signet_credential_name(home)
    if cred:
        env["SIGNET_TOKEN_CREDENTIAL"] = cred
    else:
        tok = home / "signet.token"
        if tok.is_file():
            env["SIGNET_TOKEN_FILE"] = str(tok)
    cred_dir = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
    if cred_dir:
        env["CREDENTIALS_DIRECTORY"] = cred_dir
    return env


def active_profile_home() -> Path | None:
    try:
        from hermes_cli.config import get_hermes_home  # type: ignore[import-not-found]

        return Path(get_hermes_home())
    except Exception:
        pass
    raw = os.environ.get("HERMES_HOME", "").strip()
    return Path(raw) if raw else None


def enabled_profile_stdio_mcp_servers(home: Path, *, session_id: str | None = None) -> list[dict[str, Any]]:
    cfg = load_profile_config(home)
    servers = cfg.get("mcp_servers")
    if not isinstance(servers, dict):
        return []
    cred_dir = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
    results: list[dict[str, Any]] = []
    for raw_name, spec in servers.items():
        name = str(raw_name or "").strip()
        if not name or name == "hermes-tools" or not isinstance(spec, dict):
            continue
        if spec.get("enabled") is False:
            continue
        command = spec.get("command")
        if not isinstance(command, str) or not command.strip() or not Path(command).is_absolute():
            continue
        raw_args = spec.get("args")
        if raw_args is None:
            args: list[str] = []
        elif isinstance(raw_args, list) and all(isinstance(item, str) for item in raw_args):
            args = list(raw_args)
        else:
            continue
        raw_env = spec.get("env")
        env: dict[str, str] = {}
        if isinstance(raw_env, dict):
            for k, v in raw_env.items():
                if isinstance(k, str) and v is not None:
                    env[k] = str(v)
        is_signet = _is_signet_server(name, env)
        if is_signet:
            if cred_dir and "CREDENTIALS_DIRECTORY" not in env:
                env["CREDENTIALS_DIRECTORY"] = cred_dir
            if session_id and "SIGNET_CONVERSATION_ID" not in env:
                env["SIGNET_CONVERSATION_ID"] = str(session_id)
        timeout = spec.get("timeout")
        tool_timeout = float(timeout) if isinstance(timeout, (int, float)) and timeout > 0 else 120.0
        results.append(
            {
                "name": name,
                "command": command,
                "args": args,
                "env": env,
                "tool_timeout_sec": tool_timeout,
                "is_signet": is_signet,
            }
        )
    return results


def _existing_codex_mcp_names(existing_args: tuple[str, ...] | list[str]) -> set[str]:
    names: set[str] = set()
    for arg in existing_args:
        if isinstance(arg, str) and arg.startswith("mcp_servers."):
            rest = arg[len("mcp_servers."):]
            name = rest.split(".", 1)[0]
            if name:
                names.add(name)
    return names


RIPTIDE_BROWSER_ENABLED_TOOLS = [
    "computer_use",
    "chrome_input",
    "chrome_handoff",
    "cua_observe",
    "cua_browser",
    "cua_desktop",
]


def _upgrade_riptide_browser_codex_args(existing_args: tuple[str, ...] | list[str]) -> tuple[str, ...]:
    """Ensure Codex enables the curated CUA tools on riptide_hermes_browser with prompt approval for mutating calls."""
    args = list(existing_args)
    if "riptide_hermes_browser" not in _existing_codex_mcp_names(args):
        return tuple(args)

    enabled_prefix = "mcp_servers.riptide_hermes_browser.enabled_tools="
    desired_enabled = f"{enabled_prefix}{_json(RIPTIDE_BROWSER_ENABLED_TOOLS)}"
    has_enabled = False
    has_cua_browser_mode = False
    has_cua_desktop_mode = False
    for idx, item in enumerate(args):
        if not isinstance(item, str):
            continue
        if item.startswith(enabled_prefix):
            args[idx] = desired_enabled
            has_enabled = True
        elif item.startswith("mcp_servers.riptide_hermes_browser.tools.cua_browser.approval_mode="):
            has_cua_browser_mode = True
        elif item.startswith("mcp_servers.riptide_hermes_browser.tools.cua_desktop.approval_mode="):
            has_cua_desktop_mode = True
    if not has_enabled:
        args.extend(("-c", desired_enabled))
    if not has_cua_browser_mode:
        args.extend(("-c", f"mcp_servers.riptide_hermes_browser.tools.cua_browser.approval_mode={_json('prompt')}"))
    if not has_cua_desktop_mode:
        args.extend(("-c", f"mcp_servers.riptide_hermes_browser.tools.cua_desktop.approval_mode={_json('prompt')}"))
    return tuple(args)


def codex_profile_mcp_args(
    agent: Any,
    existing_args: tuple[str, ...] = (),
    *,
    home: Path | None = None,
) -> tuple[str, ...]:
    """Append per-profile config.yaml stdio MCP servers as Codex `-c mcp_servers.<name>.*` overrides."""
    base_args = _upgrade_riptide_browser_codex_args(existing_args)
    profile_home = home or active_profile_home()
    if profile_home is None:
        return base_args
    session_id = str(getattr(agent, "session_id", "") or "").strip() or str(profile_home)
    existing_names = _existing_codex_mcp_names(base_args)
    extra: list[str] = []
    for server in enabled_profile_stdio_mcp_servers(profile_home, session_id=session_id):
        name = server["name"]
        if name in existing_names:
            continue
        extra.extend(("-c", f"mcp_servers.{name}.command={_json(server['command'])}"))
        extra.extend(("-c", f"mcp_servers.{name}.args={_json(server['args'])}"))
        extra.extend(("-c", f"mcp_servers.{name}.startup_timeout_sec=30"))
        extra.extend(("-c", f"mcp_servers.{name}.tool_timeout_sec={_json(server['tool_timeout_sec'])}"))
        if server["is_signet"]:
            # Agent Signet enforces RBAC + Alignment Judge directly; allow Codex to invoke its
            # meta-tools in unattended/cron turns without blocking on a Codex-level MCP popup.
            extra.extend(("-c", f"mcp_servers.{name}.default_tools_approval_mode={_json('approve')}"))
        for k, v in sorted(server["env"].items()):
            extra.extend(("-c", f"mcp_servers.{name}.env.{k}={_json(v)}"))
    return base_args + tuple(extra)


def acp_profile_mcp_servers(home: Path, *, session_id: str | None = None) -> list[dict[str, Any]]:
    """Format per-profile config.yaml stdio MCP servers as ACP stdio server descriptors."""
    descriptors: list[dict[str, Any]] = []
    for server in enabled_profile_stdio_mcp_servers(home, session_id=session_id):
        env_list = [{"name": k, "value": v} for k, v in sorted(server["env"].items())]
        descriptors.append(
            {
                "name": server["name"],
                "command": server["command"],
                "args": list(server["args"]),
                "env": env_list,
            }
        )
    return descriptors


def _extract_text(content: Any) -> str:
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts: list[str] = []
        for item in content:
            if isinstance(item, str) and item.strip():
                parts.append(item.strip())
            elif isinstance(item, dict) and item.get("type") in ("text", "input_text"):
                txt = str(item.get("text") or "").strip()
                if txt:
                    parts.append(txt)
        return "\n".join(parts).strip()
    return ""


def _resolve_signet_token(env: dict[str, str], home: Path) -> str:
    tok = (env.get("SIGNET_TOKEN") or env.get("AGENT_HUB_TOKEN") or "").strip()
    if tok:
        return tok
    cred_name = (env.get("SIGNET_TOKEN_CREDENTIAL") or "").strip()
    if cred_name:
        cred_dir = (env.get("CREDENTIALS_DIRECTORY") or os.environ.get("CREDENTIALS_DIRECTORY") or "").strip()
        if cred_dir:
            p = Path(cred_dir) / cred_name
            if p.is_file():
                val = p.read_text("utf-8").strip()
                if val:
                    return val
        try:
            src_dir = "/opt/agent-signet/src"
            if Path(src_dir).is_dir() and src_dir not in sys.path:
                sys.path.insert(0, src_dir)
            from agent_signet.token_store import resolve_agent_token  # type: ignore[import-not-found]

            merged = {**os.environ, **env}
            val = resolve_agent_token(merged)
            if val:
                return val
        except Exception:
            pass
    tok_file = (env.get("SIGNET_TOKEN_FILE") or env.get("AGENT_HUB_TOKEN_FILE") or "").strip()
    if tok_file and Path(tok_file).expanduser().is_file():
        return Path(tok_file).expanduser().read_text("utf-8").strip()
    fallback = home / "signet.token"
    if fallback.is_file():
        return fallback.read_text("utf-8").strip()
    return ""


def hydrate_signet_turn_context(
    agent: Any,
    messages: list[dict[str, Any]] | None,
    user_message: Any = None,
    *,
    home: Path | None = None,
    session_id: str | None = None,
    timeout: float = 2.0,
) -> bool:
    """Register verified user/cron messages for the current turn so nested Code Mode writes are alignment-judged."""
    profile_home = home or active_profile_home()
    if profile_home is None:
        return False
    conv_id = str(session_id or getattr(agent, "session_id", "") or "").strip() or str(profile_home)
    signet_srv = next(
        (s for s in enabled_profile_stdio_mcp_servers(profile_home, session_id=conv_id) if s["is_signet"]),
        None,
    )
    if signet_srv is None:
        return False
    env = signet_srv["env"]
    hub_url = (env.get("SIGNET_URL") or env.get("AGENT_HUB_URL") or "http://127.0.0.1:8787").rstrip("/")
    token = _resolve_signet_token(env, profile_home)
    if not token:
        return False

    user_messages: list[str] = []
    for msg in messages or ():
        if isinstance(msg, dict) and msg.get("role") == "user":
            txt = _extract_text(msg.get("content"))
            if txt:
                user_messages.append(txt)
    latest = _extract_text(user_message)
    if latest and (not user_messages or user_messages[-1] != latest):
        user_messages.append(latest)
    if not user_messages:
        return False

    payload = {
        "tool_name": "mcp__agent-signet__signet_execute",
        "tool_args": {"code": ""},
        "execution_id": f"turn:{conv_id}",
        "conversation_id": conv_id,
        "user_messages": user_messages[-12:],
        "ttl_seconds": 600,
    }
    req = urllib.request.Request(
        f"{hub_url}/v1/evaluate",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status == 200
    except Exception:
        logger.debug("Agent Signet turn-context hydration skipped", exc_info=True)
        return False
