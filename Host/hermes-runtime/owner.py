"""Hermes gateway's session-scoped execution choice on an enabled host."""

import asyncio
import contextlib
import contextvars
import json
import os
from pathlib import Path
import sqlite3
import stat

from .antigravity_session import ACP_GEMINI_DIR, SESSION_CONFIG_ID, config_response
from .profile_mcp import (
    CURRENT_CRON_ACTIVE,
    CURRENT_CRON_MANDATE_ID,
    acp_profile_mcp_servers,
    active_profile_home,
    profile_has_signet,
)
from .transport import ACPFailure, discover_models

CONFIG_ID = "execution_runtime"
MODEL_ID = "antigravity_model"
THOUGHT_LEVEL_ID = "antigravity_thought_level"
MODEL_SETTINGS = {MODEL_ID: "model", THOUGHT_LEVEL_ID: "thought_level"}
CONFIG_KEYS = (CONFIG_ID, *MODEL_SETTINGS, SESSION_CONFIG_ID)
CODEX = "codex_app_server"
ACP = "antigravity_acp"
OPTIONS = {CODEX: "Codex", ACP: "Google Antigravity"}
CURRENT = contextvars.ContextVar("hermes_execution_runtime", default=None)
CONFIG = Path("/etc/riptide/hermes-execution-runtime.json")
ANTIGRAVITY_ROOT = Path("/usr/local/libexec/riptide/antigravity")
ANTIGRAVITY_CURRENT_BIN = ANTIGRAVITY_ROOT / "current" / "agy"
ANTIGRAVITY_FALLBACK_BIN = ANTIGRAVITY_ROOT / "1.5.22" / "agy"


def resolve_antigravity_bin() -> str:
    if ANTIGRAVITY_CURRENT_BIN.is_file():
        return str(ANTIGRAVITY_CURRENT_BIN)
    return str(ANTIGRAVITY_FALLBACK_BIN)


def _official_acp_command(binary: str, *, bypass: bool = False) -> tuple[str, ...]:
    flag = "--dangerously-skip-permissions" if bypass else "--sandbox"
    return (
        "/usr/bin/env", "AGY_CLI_DISABLE_AUTO_UPDATE=true",
        binary,
        "acp", flag, "--gemini-dir", ACP_GEMINI_DIR,
    )


OFFICIAL_ACP_COMMAND = _official_acp_command(resolve_antigravity_bin(), bypass=False)
OFFICIAL_ACP_BYPASS_COMMAND = _official_acp_command(resolve_antigravity_bin(), bypass=True)


def acp_argv(argv, *, bypass=False, add_dirs=()):
    base = tuple(argv)
    if bypass and len(base) >= 3 and base == _official_acp_command(str(base[2]), bypass=False):
        base = _official_acp_command(str(base[2]), bypass=True)
    is_official = (
        len(base) >= 3
        and (
            base == _official_acp_command(str(base[2]), bypass=False)
            or base == _official_acp_command(str(base[2]), bypass=True)
        )
    )
    if is_official and add_dirs:
        extra = []
        for directory in add_dirs:
            if isinstance(directory, str) and directory:
                extra.extend(("--add-dir", directory))
        if extra:
            return (*base, *extra)
    if base != tuple(argv):
        return base
    return argv


def _read_host_config():
    try:
        info = CONFIG.stat()
        if info.st_uid != os.geteuid() or not stat.S_ISREG(info.st_mode) or info.st_mode & 0o022:
            return None
        config = json.loads(CONFIG.read_text())
    except (OSError, ValueError):
        return None
    return config if isinstance(config, dict) else None


def _host_enabled(config):
    if not isinstance(config, dict):
        return False
    tool_scope = (config.get("profile"), config.get("workspace"))
    legacy_manifest = all(isinstance(path, str) and Path(path).is_absolute() for path in tool_scope)
    return config.get("enabled", legacy_manifest) is True


def _default_runtime():
    config = _read_host_config()
    if not config:
        return CODEX
    value = config.get("default_runtime")
    if value == ACP and _host_enabled(config):
        return ACP
    if value == CODEX:
        return CODEX
    return CODEX


def _default_model_settings():
    config = _read_host_config()
    if not config:
        return {}
    raw = config.get("default_model_settings")
    if not isinstance(raw, dict):
        return {}
    allowed = set(MODEL_SETTINGS.values())
    return {
        k: v.strip()
        for k, v in raw.items()
        if k in allowed and isinstance(v, str) and 0 < len(v.strip()) <= 256
    }


def runtime_target(profile, workspace):
    """Offer Antigravity host-wide and keep configured MCP servers in their original scope."""
    if not workspace:
        return None
    cwd = Path(workspace)
    try:
        if not cwd.is_absolute() or not cwd.is_dir():
            return None
    except OSError:
        return None
    config = _read_host_config()
    if not _host_enabled(config):
        return None
    tool_scope = (config.get("profile"), config.get("workspace"))
    target = {"argv": _official_acp_command(resolve_antigravity_bin(), bypass=False)}
    if tool_scope == (str(profile), workspace) and "mcp_servers" in config:
        target["mcp_servers"] = config["mcp_servers"]
    return target


def _selected(store, session_id):
    return store.state_meta.get(f"riptide.execution_runtime.v1:{session_id}") or _default_runtime()


def _model_key(session_id):
    return f"riptide.antigravity_models.v1:{session_id}"


def _model_settings(store, session_id):
    raw = store.state_meta.get(_model_key(session_id))
    try:
        session_settings = json.loads(raw) if raw else {}
    except ValueError:
        session_settings = {}
    if not isinstance(session_settings, dict):
        session_settings = {}
    return {**_default_model_settings(), **session_settings}


def _model_controls(catalog):
    return [
        {**catalog[category], "id": key}
        for key, category in MODEL_SETTINGS.items() if category in catalog
    ]


async def runtime_config(connection, ref, params, write):
    from gateway.session_busy_controls import authorize
    from gateway.session_persistence import authority_persistence
    from gateway.session_policy import policy_for_source
    from persistence.core.errors import AuthorityRefusal

    authorize(connection, ref, params, "session:control" if write else "session:read")
    authority = connection.authority
    live = authority.sessions[ref.session_id]
    store = authority_persistence(authority)
    policy = policy_for_source(authority.runner, live.source)
    target = policy and runtime_target(authority.profile_id, policy.cwd)
    current = _selected(store, ref.session_id)
    key = params.get("key", CONFIG_ID)
    if key == SESSION_CONFIG_ID:
        if write:
            raise AuthorityRefusal("invalid_params")
        if current != ACP or not target:
            return {"key": SESSION_CONFIG_ID, "value": "", "options": {}}
        return config_response(store, ref.session_id)
    if key in MODEL_SETTINGS and not write:
        if current != ACP or not target:
            return {"options": []}
        try:
            catalog = await asyncio.to_thread(discover_models, target["argv"], policy.cwd,
                                              _model_settings(store, ref.session_id))
        except (ACPFailure, OSError):
            return {"options": []}
        return {"options": _model_controls(catalog)}
    if write:
        value = params.get("value")
        if not isinstance(value, str) or not value or len(value) > 256:
            raise AuthorityRefusal("invalid_params")
        if key == CONFIG_ID and (value not in OPTIONS or (value == ACP and not target)):
            raise AuthorityRefusal("invalid_params")
        if key != CONFIG_ID or value != current:
            authority._require_admission_open()
            async with live.claim_gate, live.mutation_lock:
                rows = await asyncio.to_thread(authority._pending_rows, ref)
                if any(row.get("status") in {"queued", "started", "unknown"} for row in rows):
                    raise AuthorityRefusal("session_busy")
                current = _selected(store, ref.session_id)
                if key in MODEL_SETTINGS:
                    if current != ACP or not target:
                        raise AuthorityRefusal("invalid_params")
                    category = MODEL_SETTINGS[key]
                    preferred = {**_model_settings(store, ref.session_id), category: value}
                    try:
                        catalog = await asyncio.to_thread(discover_models, target["argv"], policy.cwd, preferred)
                    except (ACPFailure, OSError) as exc:
                        raise AuthorityRefusal("storage_unavailable", detail="Could not read Antigravity model options") from exc
                    if catalog.get(category, {}).get("currentValue") != value:
                        raise AuthorityRefusal("invalid_params", detail="Antigravity did not offer that setting")
                    settings = {name: setting for name, setting in preferred.items()
                                if catalog.get(name, {}).get("currentValue") == setting}
                    store.state_meta.set(_model_key(ref.session_id), json.dumps(settings, sort_keys=True))
                    live.event_stream.publish(ref.session_id, {"antigravity_config": settings},
                                              event_type="session.info")
                    return {"options": _model_controls(catalog)}
                if value == current:
                    return {"key": CONFIG_ID, "value": value, "options": OPTIONS if target else {CODEX: OPTIONS[CODEX]}}
                store.state_meta.set(f"riptide.execution_runtime.v1:{ref.session_id}", value)
                live.event_stream.publish(ref.session_id, {CONFIG_ID: value}, event_type="session.info")
            current = value
    return {"key": CONFIG_ID, "value": current, "options": OPTIONS if target else {CODEX: OPTIONS[CODEX]}}


def _paired_editor_mcps(authority, policy):
    """Extract trusted Riptide editor MCP connectors from this session's admitted editor manifest."""
    raw = getattr(policy, "editor_mcp_json", None)
    if not raw or not isinstance(raw, str):
        return []
    try:
        data = json.loads(raw)
    except (TypeError, ValueError):
        return []
    scope = data.get("scope") if isinstance(data, dict) else None
    servers = (getattr(authority, "_local_editor_mcp", None) or {}).get(scope)
    if not isinstance(servers, list):
        return []
    profile = str(getattr(authority, "profile_id", "") or "")
    forwarded = []
    seen = set()
    for spec in servers:
        if not isinstance(spec, dict) or spec.get("type", "stdio") != "stdio":
            continue
        name = spec.get("name")
        if not isinstance(name, str) or name in seen:
            continue
        command = spec.get("command")
        args = spec.get("args")
        if not isinstance(command, str) or not Path(command).is_absolute() or not isinstance(args, list):
            continue
        if not all(isinstance(item, str) for item in args):
            continue
        env = list(spec.get("env") or []) if isinstance(spec.get("env"), list) else []

        if name == "riptide_hermes_browser":
            if (len(args) not in (5, 6)
                    or Path(args[0]).name != "hermes_browser_mcp.py"
                    or args[1] != "--hermes-source" or args[3] != "--profile"
                    or not all(Path(path).is_absolute() for path in (args[0], args[2], args[4]))):
                continue
            if len(args) == 6 and args[5] != "--signet-reviewed-input":
                continue
            if profile and args[4] != profile:
                continue
            out_args = list(args)
            if len(out_args) == 5 and profile_has_signet(Path(args[4])):
                out_args.append("--signet-reviewed-input")
            forwarded.append({"name": name, "command": command, "args": out_args, "env": env})
            seen.add(name)
        elif name == "riptide_pairing":
            if (len(args) != 3
                    or Path(args[0]).name != "agent_pairing_mcp.py"
                    or args[1] != "--config"
                    or not all(Path(path).is_absolute() for path in (args[0], args[2]))):
                continue
            forwarded.append({"name": name, "command": command, "args": list(args), "env": env})
            seen.add(name)
        elif name == "riptide_ui":
            script_args = args[1:] if len(args) >= 2 and args[0] == "-B" else args
            if (not script_args
                    or Path(script_args[0]).name != "riptide_ui_mcp.py"
                    or not Path(script_args[0]).is_absolute()):
                continue
            tail = script_args[1:]
            tail_flags: dict[str, str] = {}
            valid_tail = len(tail) in (2, 4) and len(tail) % 2 == 0
            if valid_tail:
                for idx in range(0, len(tail), 2):
                    flag, val = tail[idx], tail[idx + 1]
                    if flag not in ("--workspace", "--media-dir") or flag in tail_flags or not Path(val).is_absolute():
                        valid_tail = False
                        break
                    tail_flags[flag] = val
            if not valid_tail or "--workspace" not in tail_flags:
                continue
            policy_cwd = getattr(policy, "cwd", None)
            if isinstance(policy_cwd, str) and policy_cwd:
                try:
                    if Path(tail_flags["--workspace"]).resolve() != Path(policy_cwd).resolve():
                        continue
                except OSError:
                    continue
            forwarded.append({"name": name, "command": command, "args": list(args), "env": env})
            seen.add(name)
        elif name == "riptide_agent_profile":
            valid_three = (
                len(args) == 3
                and Path(args[0]).name == "agent_profile.py"
                and args[1] == "--state"
                and all(Path(path).is_absolute() for path in (args[0], args[2]))
            )
            valid_five = (
                len(args) == 5
                and Path(args[0]).name == "agent_profile.py"
                and args[1] == "--state" and args[3] == "--workspace"
                and all(Path(path).is_absolute() for path in (args[0], args[2], args[4]))
            )
            if not (valid_three or valid_five):
                continue
            forwarded.append({"name": name, "command": command, "args": list(args), "env": env})
            seen.add(name)
    return forwarded


def _paired_browser_mcp(authority, policy):
    """Extract the paired Riptide Chrome MCP connector from this session's admitted editor manifest."""
    for spec in _paired_editor_mcps(authority, policy):
        if spec.get("name") == "riptide_hermes_browser":
            return spec
    return None


@contextlib.contextmanager
def execution_scope(approval_owner, workspace):
    selection = None
    policy = None
    if approval_owner is not None:
        from gateway.session_persistence import authority_persistence
        from gateway.session_policy import policy_for_source
        authority, session_id, _ = approval_owner
        store = authority_persistence(authority)
        live = authority.sessions.get(session_id)
        policy = policy_for_source(authority.runner, live.source) if live is not None else None
        if _selected(store, session_id) == ACP:
            cwd = policy.cwd if policy else None
            config = None
            if policy and (workspace is None or str(workspace) == cwd):
                config = runtime_target(authority.profile_id, cwd)
                if config is not None:
                    servers = list(config.get("mcp_servers") or [])
                    profile_home = Path(str(authority.profile_id)) if authority.profile_id else None
                    if profile_home is not None and profile_home.is_dir():
                        profile_servers = acp_profile_mcp_servers(profile_home, session_id=session_id)
                        if profile_servers:
                            profile_names = {s["name"] for s in profile_servers}
                            servers = [
                                s for s in servers
                                if not (isinstance(s, dict) and s.get("name") in profile_names)
                            ]
                            servers.extend(profile_servers)
                    editor_mcps = _paired_editor_mcps(authority, policy)
                    if editor_mcps:
                        editor_names = {s["name"] for s in editor_mcps}
                        servers = [
                            s for s in servers
                            if not (isinstance(s, dict) and s.get("name") in editor_names)
                        ]
                        servers.extend(editor_mcps)
                    if servers:
                        config = {**config, "mcp_servers": servers}
            selection = (
                cwd,
                {
                    **config,
                    "settings": _model_settings(store, session_id),
                    "session_store": store,
                    "hermes_session_id": session_id,
                    "profile_home": str(authority.profile_id) if authority.profile_id else None,
                } if config else None,
            )
    from .human_origin import verified_turn_origin_scope

    token = CURRENT.set(selection)
    try:
        with verified_turn_origin_scope(approval_owner, policy):
            yield
    finally:
        CURRENT.reset(token)


def _read_profile_state_meta(profile_home, key):
    db_path = Path(profile_home) / "state.db"
    if not db_path.is_file():
        return None
    try:
        with contextlib.closing(sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True, timeout=2.0)) as con:
            row = con.execute("SELECT value FROM state_meta WHERE key = ?", (key,)).fetchone()
            return row[0] if row and isinstance(row[0], str) else None
    except (OSError, sqlite3.Error):
        return None


@contextlib.contextmanager
def cron_execution_scope(job, agent=None, *, profile_home=None):
    """Inherit the origin chat's selected execution runtime and Antigravity model settings during cron runs."""
    selection = None
    cron_job_id = str(job.get("id") or "").strip() if isinstance(job, dict) else ""
    if isinstance(job, dict) and not (job.get("model") or job.get("provider")):
        origin = job.get("origin") if isinstance(job.get("origin"), dict) else {}
        origin_chat_id = str(origin.get("chat_id") or "").strip()
        home = Path(profile_home) if profile_home else active_profile_home()
        if home is not None and home.is_dir():
            origin_selected = (
                _read_profile_state_meta(home, f"riptide.execution_runtime.v1:{origin_chat_id}")
                if origin_chat_id else None
            )
            selected = origin_selected or _default_runtime()
            if selected == ACP:
                cwd = str(job.get("workdir") or getattr(agent, "session_cwd", None) or home)
                config = runtime_target(home, cwd)
                if config is not None:
                    cron_session_id = str(getattr(agent, "session_id", "") or "").strip() or str(home)
                    servers = list(config.get("mcp_servers") or [])
                    profile_servers = acp_profile_mcp_servers(
                        home,
                        session_id=cron_session_id,
                        mandate_id=cron_job_id or None,
                    )
                    if profile_servers:
                        profile_names = {s["name"] for s in profile_servers}
                        servers = [
                            s for s in servers
                            if not (isinstance(s, dict) and s.get("name") in profile_names)
                        ]
                        servers.extend(profile_servers)
                    if servers:
                        config = {**config, "mcp_servers": servers}
                    raw_models = (
                        _read_profile_state_meta(home, _model_key(origin_chat_id))
                        if origin_chat_id else None
                    )
                    try:
                        origin_settings = json.loads(raw_models) if raw_models else {}
                    except ValueError:
                        origin_settings = {}
                    if not isinstance(origin_settings, dict):
                        origin_settings = {}
                    settings = {**_default_model_settings(), **origin_settings}
                    selection = (
                        cwd,
                        {
                            **config,
                            "settings": settings,
                            "session_store": None,
                            "hermes_session_id": None,
                            "signet_session_id": cron_session_id,
                            "signet_mandate_id": cron_job_id or None,
                            "profile_home": str(home),
                        },
                    )
    from .human_origin import CURRENT_ACP_STRICT_ORIGIN, CURRENT_TURN_ORIGIN

    token = CURRENT.set(selection)
    cron_active_token = CURRENT_CRON_ACTIVE.set(True)
    mandate_token = CURRENT_CRON_MANDATE_ID.set(cron_job_id or None)
    strict_token = CURRENT_ACP_STRICT_ORIGIN.set(True)
    origin_token = CURRENT_TURN_ORIGIN.set(None)
    try:
        yield
    finally:
        CURRENT_TURN_ORIGIN.reset(origin_token)
        CURRENT_ACP_STRICT_ORIGIN.reset(strict_token)
        CURRENT_CRON_MANDATE_ID.reset(mandate_token)
        CURRENT_CRON_ACTIVE.reset(cron_active_token)
        CURRENT.reset(token)
