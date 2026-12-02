"""Hermes gateway's session-scoped execution choice for explicitly enabled workspaces."""

import asyncio
import contextlib
import contextvars
import json
import os
from pathlib import Path
import stat

CONFIG_ID = "execution_runtime"
CODEX = "codex_app_server"
ACP = "antigravity_acp"
OPTIONS = {CODEX: "Codex", ACP: "Google Antigravity"}
CURRENT = contextvars.ContextVar("hermes_execution_runtime", default=None)
CONFIG = Path("/etc/riptide/hermes-execution-runtime.json")
OFFICIAL_ACP_COMMAND = (
    "/usr/bin/env", "AGY_CLI_DISABLE_AUTO_UPDATE=true",
    "/usr/local/libexec/riptide/antigravity/1.5.22/agy",
    "acp", "--sandbox", "--gemini-dir", ".riptide-antigravity",
)


def runtime_target(profile, workspace):
    """A single personal Antigravity instance, enabled only for its explicit profile and cwd."""
    try:
        info = CONFIG.stat()
        if info.st_uid != os.geteuid() or not stat.S_ISREG(info.st_mode) or info.st_mode & 0o022:
            return None
        config = json.loads(CONFIG.read_text())
        if config["profile"] != str(profile) or config["workspace"] != workspace:
            return None
        return {**config, "argv": OFFICIAL_ACP_COMMAND}
    except (FileNotFoundError, PermissionError, ValueError, KeyError, TypeError):
        return None


def _selected(store, session_id):
    return store.state_meta.get(f"riptide.execution_runtime.v1:{session_id}") or CODEX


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
    if write:
        value = params.get("value")
        if not isinstance(value, str) or value not in OPTIONS or (value == ACP and not target):
            raise AuthorityRefusal("invalid_params")
        if value != current:
            authority._require_admission_open()
            async with live.claim_gate, live.mutation_lock:
                rows = await asyncio.to_thread(authority._pending_rows, ref)
                if any(row.get("status") in {"queued", "started", "unknown"} for row in rows):
                    raise AuthorityRefusal("session_busy")
                current = _selected(store, ref.session_id)
                if value == current:
                    return {"key": CONFIG_ID, "value": value, "options": OPTIONS if target else {CODEX: OPTIONS[CODEX]}}
                store.state_meta.set(f"riptide.execution_runtime.v1:{ref.session_id}", value)
                live.event_stream.publish(ref.session_id, {CONFIG_ID: value}, event_type="session.info")
            current = value
    return {"key": CONFIG_ID, "value": current, "options": OPTIONS if target else {CODEX: OPTIONS[CODEX]}}


@contextlib.contextmanager
def execution_scope(approval_owner, workspace):
    selection = None
    if approval_owner is not None:
        from gateway.session_persistence import authority_persistence
        authority, session_id, _ = approval_owner
        current = _selected(authority_persistence(authority), session_id)
        if current == ACP:
            if workspace is None:
                from agent.runtime_cwd import resolve_agent_cwd
                workspace = str(resolve_agent_cwd())
            cwd = str(workspace)
            selection = (cwd, runtime_target(authority.profile_id, cwd))
    token = CURRENT.set(selection)
    try:
        yield
    finally:
        CURRENT.reset(token)
