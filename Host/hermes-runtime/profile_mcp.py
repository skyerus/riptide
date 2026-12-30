"""Forward per-profile config.yaml MCP servers (such as Agent Signet) to Codex & Antigravity runtimes."""

from __future__ import annotations

import contextvars
import hashlib
import hmac
import json
import logging
import os
from pathlib import Path
import re
import secrets
import sys
import time
import urllib.request
from typing import Any

logger = logging.getLogger(__name__)

_SAFE_CRED_RE = re.compile(r"[^A-Za-z0-9._-]")
_CREDSTORE_DIR = Path("/etc/credstore.encrypted")
CURRENT_CRON_MANDATE_ID: contextvars.ContextVar[str | None] = contextvars.ContextVar(
    "riptide_signet_cron_mandate_id",
    default=None,
)
CURRENT_CRON_ACTIVE: contextvars.ContextVar[bool] = contextvars.ContextVar(
    "riptide_signet_cron_active",
    default=False,
)
_ACTIVE_HYDRATED_SIGNET_TURNS: contextvars.ContextVar[list[tuple[Path, str, str | None]] | None] = (
    contextvars.ContextVar("riptide_active_hydrated_signet_turns", default=None)
)

_NON_HUMAN_MESSAGE_ORIGINS = frozenset({
    "cron",
    "automation",
    "local_automation",
    "peer",
    "a2a",
    "agent",
    "hosted_room",
    "system",
    "internal",
    "internal_notification",
})


def _is_non_human_transcript_message(msg: dict[str, Any]) -> bool:
    """Return True for cron completion notes, summaries, archived rows, or non-human messages."""
    if msg.get("display_kind"):
        return True
    if msg.get("_compressed_summary") or msg.get("archived"):
        return True
    if msg.get("automation") is True or "local_automation_v1" in msg:
        return True
    for field in ("origin", "source", "role_origin"):
        raw = msg.get(field)
        if isinstance(raw, str) and raw.strip().lower() in _NON_HUMAN_MESSAGE_ORIGINS:
            return True
    meta = msg.get("display_metadata")
    if isinstance(meta, dict):
        if meta.get("completion_note") is not None or meta.get("automation") is True:
            return True
        if "local_automation_v1" in meta:
            return True
        meta_origin = meta.get("source") or meta.get("origin")
        if isinstance(meta_origin, str) and meta_origin.strip().lower() in _NON_HUMAN_MESSAGE_ORIGINS:
            return True
    return False


def _json(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def profile_slug(home: Path) -> str:
    if home.parent.name == "profiles" and home.name:
        return home.name
    return "main"


def default_signet_credential_name(home: Path) -> str:
    return f"signet-{_SAFE_CRED_RE.sub('-', profile_slug(home))}"


def default_signet_host_key_credential_name(home: Path) -> str:
    return f"signet-host-key-{_SAFE_CRED_RE.sub('-', profile_slug(home))}"


def _credential_slug_variants(prefix: str, raw_slug: str) -> list[str]:
    clean = _SAFE_CRED_RE.sub("-", (raw_slug or "").strip())
    if not clean:
        return []
    candidates: list[str] = []

    def _add(name: str) -> None:
        if name and name not in candidates:
            candidates.append(name)

    _add(f"{prefix}{clean}")
    if not clean.startswith("vps-"):
        _add(f"{prefix}vps-{clean}")
    if not clean.startswith(("vps-hermes-", "hermes-")):
        _add(f"{prefix}vps-hermes-{clean}")
        _add(f"{prefix}hermes-{clean}")
    return candidates


def _is_safe_cred_name(name: str) -> bool:
    return bool(name) and "/" not in name and "\\" not in name and ".." not in name


def _single_mounted_credential(cred_dir: Path, *, prefix: str, exclude_prefix: str = "") -> str | None:
    try:
        mounted = sorted(
            p.name
            for p in cred_dir.iterdir()
            if p.name.startswith(prefix)
            and (not exclude_prefix or not p.name.startswith(exclude_prefix))
            and p.is_file()
        )
    except OSError:
        return None
    return mounted[0] if len(mounted) == 1 else None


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
    candidates = _credential_slug_variants("signet-", profile_slug(home))
    cred_dir_raw = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
    if cred_dir_raw:
        cred_dir = Path(cred_dir_raw)
        for candidate in candidates:
            try:
                if (cred_dir / candidate).is_file():
                    return candidate
            except OSError:
                continue
        single = _single_mounted_credential(cred_dir, prefix="signet-", exclude_prefix="signet-host-key-")
        if single:
            return single
    for candidate in candidates:
        try:
            if (_CREDSTORE_DIR / f"{candidate}.cred").is_file():
                return candidate
        except OSError:
            continue
    return None


def profile_signet_host_key_credential_name(home: Path, env: dict[str, str] | None = None) -> str | None:
    if isinstance(env, dict):
        explicit = str(env.get("SIGNET_HOST_KEY_CREDENTIAL") or "").strip()
        if explicit and _is_safe_cred_name(explicit):
            return explicit
    cfg = load_profile_config(home)
    servers = cfg.get("mcp_servers")
    token_cred = str(env.get("SIGNET_TOKEN_CREDENTIAL") or "").strip() if isinstance(env, dict) else ""
    if isinstance(servers, dict):
        for name, spec in servers.items():
            if not isinstance(spec, dict) or spec.get("enabled") is False:
                continue
            spec_env = spec.get("env")
            if isinstance(spec_env, dict) and _is_signet_server(
                str(name), {str(k): str(v) for k, v in spec_env.items()}
            ):
                cred = str(spec_env.get("SIGNET_HOST_KEY_CREDENTIAL") or "").strip()
                if cred and _is_safe_cred_name(cred):
                    return cred
                if not token_cred:
                    token_cred = str(spec_env.get("SIGNET_TOKEN_CREDENTIAL") or "").strip()
    if not token_cred:
        token_cred = str(os.environ.get("SIGNET_TOKEN_CREDENTIAL") or "").strip()
    candidates: list[str] = []

    def _extend(items: list[str]) -> None:
        for item in items:
            if item and item not in candidates:
                candidates.append(item)

    if token_cred and _is_safe_cred_name(token_cred):
        if token_cred.startswith("signet-host-key-"):
            _extend([token_cred])
        elif token_cred.startswith("signet-"):
            _extend(_credential_slug_variants("signet-host-key-", token_cred[len("signet-"):]))
        else:
            _extend(_credential_slug_variants("signet-host-key-", token_cred))
    _extend(_credential_slug_variants("signet-host-key-", profile_slug(home)))

    cred_dir_raw = (
        (env.get("CREDENTIALS_DIRECTORY") if isinstance(env, dict) else "")
        or os.environ.get("CREDENTIALS_DIRECTORY", "")
    ).strip()
    if cred_dir_raw:
        cred_dir = Path(cred_dir_raw)
        for candidate in candidates:
            try:
                if (cred_dir / candidate).is_file():
                    return candidate
            except OSError:
                continue
        single = _single_mounted_credential(cred_dir, prefix="signet-host-key-")
        if single:
            return single
    for candidate in candidates:
        try:
            if (_CREDSTORE_DIR / f"{candidate}.cred").is_file():
                return candidate
        except OSError:
            continue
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
    host_cred = profile_signet_host_key_credential_name(home)
    if host_cred:
        env["SIGNET_HOST_KEY_CREDENTIAL"] = host_cred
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


def _is_unverified_strict_acp_turn(effective_mandate_id: str) -> bool:
    if effective_mandate_id or CURRENT_CRON_ACTIVE.get():
        return False
    from .human_origin import CURRENT_ACP_STRICT_ORIGIN, CURRENT_TURN_ORIGIN

    if not CURRENT_ACP_STRICT_ORIGIN.get():
        return False
    turn_origin = CURRENT_TURN_ORIGIN.get()
    return (
        turn_origin is None
        or getattr(turn_origin, "tainted", False) is True
        or turn_origin.is_new_interactive_human is not True
    )


def enabled_profile_stdio_mcp_servers(
    home: Path,
    *,
    session_id: str | None = None,
    mandate_id: str | None = None,
    _allow_unverified_signet_context: bool = False,
) -> list[dict[str, Any]]:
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
            effective_mandate_id = (
                str(mandate_id).strip()
                if mandate_id is not None
                else (CURRENT_CRON_MANDATE_ID.get() or "").strip()
            )
            strip_unverified = (
                not _allow_unverified_signet_context
                and _is_unverified_strict_acp_turn(effective_mandate_id)
            )
            if cred_dir and "CREDENTIALS_DIRECTORY" not in env:
                env["CREDENTIALS_DIRECTORY"] = cred_dir
            if strip_unverified:
                # Fail closed for unverified/tainted ACP turns: omit host-key signing and
                # conversation binding so non-human turns cannot inherit a prior human's ledger.
                env.pop("SIGNET_HOST_KEY_CREDENTIAL", None)
                env.pop("SIGNET_HOST_KEY_FILE", None)
                env.pop("SIGNET_CONVERSATION_ID", None)
            else:
                if "SIGNET_HOST_KEY_FILE" not in env and "SIGNET_HOST_KEY_CREDENTIAL" not in env:
                    host_cred = profile_signet_host_key_credential_name(home, env)
                    if host_cred:
                        env["SIGNET_HOST_KEY_CREDENTIAL"] = host_cred
                if session_id and "SIGNET_CONVERSATION_ID" not in env:
                    env["SIGNET_CONVERSATION_ID"] = str(session_id)
            if effective_mandate_id and "SIGNET_MANDATE_ID" not in env:
                env["SIGNET_MANDATE_ID"] = effective_mandate_id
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


def acp_profile_mcp_servers(
    home: Path,
    *,
    session_id: str | None = None,
    mandate_id: str | None = None,
) -> list[dict[str, Any]]:
    """Format per-profile config.yaml stdio MCP servers as ACP stdio server descriptors."""
    descriptors: list[dict[str, Any]] = []
    for server in enabled_profile_stdio_mcp_servers(home, session_id=session_id, mandate_id=mandate_id):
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
    cred_name = (env.get("SIGNET_TOKEN_CREDENTIAL") or profile_signet_credential_name(home) or "").strip()
    if cred_name and _is_safe_cred_name(cred_name):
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


def _resolve_signet_host_key(env: dict[str, str], home: Path) -> bytes | None:
    key_file = (env.get("SIGNET_HOST_KEY_FILE") or os.environ.get("SIGNET_HOST_KEY_FILE") or "").strip()
    path: Path | None = None
    if key_file:
        candidate = Path(key_file).expanduser()
        if candidate.is_file():
            path = candidate
    if path is None:
        cred_name = (
            env.get("SIGNET_HOST_KEY_CREDENTIAL")
            or profile_signet_host_key_credential_name(home, env)
            or ""
        ).strip()
        cred_dir = (env.get("CREDENTIALS_DIRECTORY") or os.environ.get("CREDENTIALS_DIRECTORY") or "").strip()
        if cred_name and cred_dir and _is_safe_cred_name(cred_name):
            candidate = Path(cred_dir) / cred_name
            if candidate.is_file():
                path = candidate
    if path is None:
        try:
            src_dir = "/opt/agent-signet/src"
            if Path(src_dir).is_dir() and src_dir not in sys.path:
                sys.path.insert(0, src_dir)
            from agent_signet.host_auth import _resolve_host_key_path  # type: ignore[import-not-found]

            merged = {**os.environ, **env, "HERMES_HOME": str(home)}
            resolved = _resolve_host_key_path(merged)
            if resolved is not None and resolved.is_file():
                path = resolved
        except Exception:
            pass
    if path is None:
        return None
    try:
        raw = path.read_text("ascii").strip()
        key = bytes.fromhex(raw)
    except (OSError, ValueError):
        return None
    return key if len(key) == 32 else None


def _sign_host_request(key: bytes, path: str, body: bytes) -> dict[str, str]:
    """Compute X-Signet-Host HMAC proof matching agent_signet.host_auth.host_headers."""
    stamp = int(time.time())
    nonce = secrets.token_hex(16)
    prefix = f"signet-host-v1\nPOST\n{path}\n{stamp}\n{nonce}\n".encode("ascii")
    mac = hmac.new(key, prefix, hashlib.sha256)
    mac.update(body)
    return {"X-Signet-Host": f"v1:{stamp}:{nonce}:{mac.hexdigest()}"}


def _load_signet_trusted_rules() -> list[str]:
    try:
        src_dir = "/opt/agent-signet/src"
        if Path(src_dir).is_dir() and src_dir not in sys.path:
            sys.path.insert(0, src_dir)
        from agent_signet.trusted_rules import load_trusted_user_rules  # type: ignore[import-not-found]

        return list(load_trusted_user_rules(harness="hermes") or ())
    except Exception:
        return []


def _record_hydrated_signet_turn(home: Path, conv_id: str, turn_id: str | None) -> None:
    active = _ACTIVE_HYDRATED_SIGNET_TURNS.get()
    if active is None:
        return
    entry = (home, conv_id, turn_id or None)
    if entry not in active:
        active.append(entry)


def _clear_hydrated_signet_turn(home: Path, conv_id: str, turn_id: str | None = None) -> None:
    active = _ACTIVE_HYDRATED_SIGNET_TURNS.get()
    if active is None:
        return
    active[:] = [
        item
        for item in active
        if not (item[0] == home and item[1] == conv_id and (turn_id is None or item[2] == turn_id))
    ]


def close_signet_turn_context(
    agent: Any = None,
    *,
    home: Path | None = None,
    session_id: str | None = None,
    turn_id: str | None = None,
    mandate_id: str | None = None,
    timeout: float = 2.0,
) -> bool:
    """Close the active Signet ledger turn and clear turn:<session_id> context when a human turn ends."""
    effective_mandate_id = (
        str(mandate_id).strip()
        if mandate_id is not None
        else (CURRENT_CRON_MANDATE_ID.get() or "").strip()
    )
    if effective_mandate_id or CURRENT_CRON_ACTIVE.get():
        return False
    profile_home = home or active_profile_home()
    if profile_home is None:
        return False
    conv_id = str(session_id or getattr(agent, "session_id", "") or "").strip() or str(profile_home)
    clean_turn_id = str(turn_id or "").strip()
    _clear_hydrated_signet_turn(profile_home, conv_id, clean_turn_id or None)
    signet_srv = next(
        (
            s
            for s in enabled_profile_stdio_mcp_servers(
                profile_home,
                session_id=conv_id,
                _allow_unverified_signet_context=True,
            )
            if s["is_signet"]
        ),
        None,
    )
    if signet_srv is None:
        return False
    env = signet_srv["env"]
    hub_url = (env.get("SIGNET_URL") or env.get("AGENT_HUB_URL") or "http://127.0.0.1:8787").rstrip("/")
    token = _resolve_signet_token(env, profile_home)
    host_key = _resolve_signet_host_key(env, profile_home)
    if not token or host_key is None:
        return False

    close_path = "/v1/intent/close-turn"
    close_payload: dict[str, Any] = {"session_id": conv_id}
    if clean_turn_id:
        close_payload["turn_id"] = clean_turn_id
    body = json.dumps(close_payload).encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "Authorization": f"Bearer {token}",
        **_sign_host_request(host_key, close_path, body),
    }
    req = urllib.request.Request(
        f"{hub_url}{close_path}",
        data=body,
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            if resp.status != 200:
                return False
            data = json.loads(raw.decode("utf-8")) if raw else {}
            return not (isinstance(data, dict) and data.get("ok") is False)
    except Exception:
        logger.debug("Agent Signet /v1/intent/close-turn skipped", exc_info=True)
        return False


def hydrate_signet_turn_context(
    agent: Any,
    messages: list[dict[str, Any]] | None,
    user_message: Any = None,
    *,
    home: Path | None = None,
    session_id: str | None = None,
    mandate_id: str | None = None,
    verified_principal: str | None = None,
    turn_id: str | None = None,
    timeout: float = 2.0,
) -> bool:
    """Register host-signed human messages for interactive turns; cron runs authenticate via Owner-Sealed Mandates."""
    effective_mandate_id = (
        str(mandate_id).strip()
        if mandate_id is not None
        else (CURRENT_CRON_MANDATE_ID.get() or "").strip()
    )
    if effective_mandate_id or CURRENT_CRON_ACTIVE.get():
        # Unattended cron runs must never spoof interactive human prompts; Signet evaluates them
        # strictly against the Owner Passkey-sealed standing mandate identified by SIGNET_MANDATE_ID.
        return False
    from .human_origin import CURRENT_ACP_STRICT_ORIGIN, CURRENT_TURN_ORIGIN

    turn_origin = CURRENT_TURN_ORIGIN.get()
    if verified_principal is None:
        if CURRENT_ACP_STRICT_ORIGIN.get():
            if (
                turn_origin is None
                or getattr(turn_origin, "tainted", False) is True
                or turn_origin.is_new_interactive_human is not True
            ):
                # Fail closed for unverified or tainted ACP turns: never sign prior
                # non-human or tainted session history as "source": "user_explicit".
                return False
        elif turn_origin is not None and (
            getattr(turn_origin, "tainted", False) is True
            or turn_origin.is_new_interactive_human is not True
        ):
            return False
    profile_home = home or active_profile_home()
    if profile_home is None:
        return False
    conv_id = str(session_id or getattr(agent, "session_id", "") or "").strip() or str(profile_home)
    effective_turn_id = str(turn_id or "").strip()
    if not effective_turn_id and turn_origin is not None and turn_origin.session == conv_id:
        effective_turn_id = turn_origin.admission
    signet_srv = next(
        (
            s
            for s in enabled_profile_stdio_mcp_servers(
                profile_home,
                session_id=conv_id,
                _allow_unverified_signet_context=True,
            )
            if s["is_signet"]
        ),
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
    preceding_assistant_proposal = ""
    for msg in messages or ():
        if not isinstance(msg, dict):
            continue
        if _is_non_human_transcript_message(msg):
            continue
        role = msg.get("role")
        if role == "user":
            txt = _extract_text(msg.get("content"))
            if txt:
                user_messages.append(txt)
        elif role == "assistant":
            txt = _extract_text(msg.get("content"))
            if txt:
                preceding_assistant_proposal = txt[:1600]
    if isinstance(user_message, dict) and _is_non_human_transcript_message(user_message):
        latest = ""
    else:
        latest = _extract_text(user_message)
    if latest and (not user_messages or user_messages[-1] != latest):
        user_messages.append(latest)
    if not user_messages:
        return False

    recent_prompts = user_messages[-12:]
    host_key = _resolve_signet_host_key(env, profile_home)

    # 1. Append verified prompts to the Hub's append-only Conversation Ledger when a host key is present.
    if host_key is not None:
        intent_path = "/v1/intent/append"
        intent_payload: dict[str, Any] = {
            "session_id": conv_id,
            "prompts": recent_prompts,
            "source": "user_explicit",
            "harness": "riptide",
        }
        if effective_turn_id:
            intent_payload["turn_id"] = effective_turn_id
        intent_body = json.dumps(intent_payload).encode("utf-8")
        intent_headers = {
            "Content-Type": "application/json",
            "Authorization": f"Bearer {token}",
            **_sign_host_request(host_key, intent_path, intent_body),
        }
        try:
            intent_req = urllib.request.Request(
                f"{hub_url}{intent_path}",
                data=intent_body,
                headers=intent_headers,
                method="POST",
            )
            with urllib.request.urlopen(intent_req, timeout=timeout):
                _record_hydrated_signet_turn(profile_home, conv_id, effective_turn_id or None)
        except Exception:
            logger.debug("Agent Signet /v1/intent/append skipped", exc_info=True)

    # 2. Register host-signed Code Mode turn context so nested signet_execute writes resolve conversation_id.
    eval_path = "/v1/evaluate"
    payload: dict[str, Any] = {
        "tool_name": "mcp__agent-signet__signet_execute",
        "tool_args": {"code": ""},
        "execution_id": f"turn:{conv_id}",
        "conversation_id": conv_id,
        "user_messages": recent_prompts,
        "ttl_seconds": 600,
    }
    if preceding_assistant_proposal:
        payload["preceding_assistant_proposal"] = preceding_assistant_proposal
    if host_key is not None:
        trusted_rules = _load_signet_trusted_rules()
        if trusted_rules:
            payload["trusted_user_rules"] = trusted_rules

    body = json.dumps(payload).encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "Authorization": f"Bearer {token}",
    }
    if host_key is not None:
        headers.update(_sign_host_request(host_key, eval_path, body))

    req = urllib.request.Request(
        f"{hub_url}{eval_path}",
        data=body,
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            if resp.status != 200:
                return False
            data = json.loads(raw.decode("utf-8")) if raw else {}
            if isinstance(data, dict) and data.get("decision") == "deny":
                logger.warning("Agent Signet turn-context hydration denied: %s", data.get("reason"))
                return False
            _record_hydrated_signet_turn(profile_home, conv_id, effective_turn_id or None)
            return True
    except Exception:
        logger.warning("Agent Signet turn-context hydration failed", exc_info=True)
        return False
