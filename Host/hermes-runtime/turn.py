"""Project a complete Antigravity ACP turn into the current Hermes conversation."""

import atexit
from base64 import b64decode
from binascii import Error as Base64Error
from contextlib import contextmanager, suppress
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import tempfile
from threading import Event, Lock, Thread
import time
from types import SimpleNamespace

from .antigravity_generated_images import (
    GENERATED_IMAGE,
    IMAGE_NOTICE,
    collect_and_stage_turn_images,
    conversation_brain_dir,
    snapshot_brain_images,
)
from .antigravity_media_recovery import (
    conversation_db_path,
    ends_with_poisoned_media_error,
    ends_with_transient_not_found_error,
    is_pure_poisoned_media_reply,
    sanitize_conversation_db,
    strip_trailing_transient_not_found_error,
)
from .antigravity_session import (
    clear_binding, prior_turns_before_user, read_binding, resumable_conversation,
    turns_after_reply, turns_after_rows, write_binding,
)
from .antigravity_skills import (
    adapt_hermes_instructions_for_antigravity,
    sync_antigravity_skills,
)
from .card_markdown import normalize_card_fences, sanitize_prior_retry_text
from .owner import CURRENT, acp_argv
from .profile_mcp import close_signet_turn_context, hydrate_signet_turn_context, profile_signet_env
from .transport import ACPFailure, ACPProcess, TurnOutput


def _prompt_blocks(content):
    if isinstance(content, str):
        return [{"type": "text", "text": content}]
    blocks = []
    for part in content if isinstance(content, list) else []:
        if part.get("type") == "text":
            blocks.append({"type": "text", "text": part["text"]})
            continue
        if part.get("type") == "image_url":
            url = part.get("image_url", {}).get("url", "")
            header, sep, data = url.partition(",")
            if sep and header in {"data:image/png;base64", "data:image/jpeg;base64"} and len(data) <= 1400000:
                try:
                    b64decode(data, validate=True)
                except Base64Error:
                    pass
                else:
                    blocks.append({"type": "image", "mimeType": header[5:-7], "data": data})
                    continue
        raise ACPFailure("This attachment cannot be sent to Antigravity over ACP")
    if not blocks:
        raise ACPFailure("Antigravity did not receive a supported prompt")
    return blocks


def _approval_bypass_active():
    try:
        from tools.approval import is_approval_bypass_active
        return bool(is_approval_bypass_active())
    except Exception:
        return False


def _touch_activity(agent, description):
    touch = getattr(agent, "_touch_activity", None)
    if callable(touch):
        try:
            touch(description)
        except Exception:
            pass


def _approve(tool):
    from agent.redact import redact_approval_display
    from tools.approval import _gateway_notify_cb
    from tools.approval_context import get_current_session_key
    from tools.approval_gateway_wait import _await_gateway_decision

    session_key = get_current_session_key()
    notify = _gateway_notify_cb(session_key)
    if notify is None:
        return None
    title = redact_approval_display(str(tool.get("title") or "Antigravity tool"))
    operation = str(tool.get("toolCallId", ""))[:180]
    details = redact_approval_display(str(tool.get("rawInput") or ""))[:1600]
    data = {"command": title, "description": details or "Antigravity requests permission for this operation.",
            "pattern_key": "antigravity-acp:" + operation, "allow_permanent": False, "allow_session": False}
    decision = _await_gateway_decision(session_key, notify, data, identity=operation)
    return decision.get("choice") if decision.get("resolved") else None


def _context(agent, messages, *, profile_home=None, native_skills_registered=False):
    from agent.codex_runtime import _codex_developer_instructions
    from agent.codex_runtime_history_seed import render_history_seed
    instructions = adapt_hermes_instructions_for_antigravity(
        _codex_developer_instructions(agent),
        profile_home=Path(profile_home) if profile_home else None,
        native_skills_registered=native_skills_registered,
    )
    return "\n\n".join(part for part in (
        instructions,
        render_history_seed(messages),
    ) if part)


BROWSER_SERVER_NAME = "riptide_hermes_browser"
PAIRING_SERVER_NAME = "riptide_pairing"
BRIDGED_HANDOFF_SERVERS = (BROWSER_SERVER_NAME, PAIRING_SERVER_NAME)
PURCHASE_APPROVAL_PREFIX = "Approve purchase: "
PAIRING_CHOICE_PREFIX = "Pair Hermes profile: "
PAIRING_PROFILE_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
HANDOFF_SOCKET_ENV = "RIPTIDE_HANDOFF_SOCKET"
HANDOFF_TOKEN_ENV = "RIPTIDE_HANDOFF_TOKEN"


def _browser_profile_from_servers(mcp_servers):
    for server in mcp_servers or ():
        if not isinstance(server, dict) or server.get("name") != BROWSER_SERVER_NAME:
            continue
        args = server.get("args")
        if isinstance(args, list):
            for idx in range(len(args) - 1):
                if args[idx] == "--profile" and isinstance(args[idx + 1], str) and Path(args[idx + 1]).is_absolute():
                    return args[idx + 1]
    return None


def _browser_signet_env(mcp_servers, profile_home=None):
    profile = _browser_profile_from_servers(mcp_servers) or profile_home
    if not profile:
        return {}
    return profile_signet_env(Path(profile))


class _PersistentBrowserHandoffBridge:
    """Long-lived Unix-socket bridge bound to a persistent ACPProcess across turns."""

    def __init__(self, mcp_servers):
        self._lock = Lock()
        self._clarify = None
        self._touch = lambda _desc: None
        self._tmpdir = None
        self._srv = None
        self._stop = Event()
        self._thread = None
        self.mcp_servers = list(mcp_servers or ())

        has_bridged = any(
            isinstance(s, dict) and s.get("name") in BRIDGED_HANDOFF_SERVERS
            for s in self.mcp_servers
        )
        if not has_bridged:
            return

        base_tmp = "/tmp" if Path("/tmp").is_dir() else None
        tmpdir = tempfile.mkdtemp(prefix="rt-ho-", dir=base_tmp)
        os.chmod(tmpdir, 0o700)
        sock_path = Path(tmpdir) / "s"
        token = secrets.token_hex(24)
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            srv.bind(str(sock_path))
            os.chmod(sock_path, 0o600)
            srv.listen(4)
            srv.settimeout(0.25)
        except OSError:
            srv.close()
            shutil.rmtree(tmpdir, ignore_errors=True)
            return

        self._tmpdir = tmpdir
        self._srv = srv
        self._token = token
        self._thread = Thread(target=self._serve, name="riptide-acp-browser-handoff", daemon=True)
        self._thread.start()

        enriched = []
        for server in self.mcp_servers:
            if isinstance(server, dict) and server.get("name") in BRIDGED_HANDOFF_SERVERS:
                env_list = [
                    item for item in (server.get("env") or [])
                    if not (isinstance(item, dict) and item.get("name") in {HANDOFF_SOCKET_ENV, HANDOFF_TOKEN_ENV})
                ]
                env_list.append({"name": HANDOFF_SOCKET_ENV, "value": str(sock_path)})
                env_list.append({"name": HANDOFF_TOKEN_ENV, "value": token})
                enriched.append({**server, "env": env_list})
            else:
                enriched.append(server)
        self.mcp_servers = enriched

    def bind_turn(self, clarify, touch):
        with self._lock:
            self._clarify = clarify if callable(clarify) else None
            self._touch = touch if callable(touch) else (lambda _desc: None)

    def unbind_turn(self):
        with self._lock:
            self._clarify = None
            self._touch = lambda _desc: None

    def _handle_conn(self, conn):
        accepted = False
        response_payload = None
        try:
            conn.settimeout(5.0)
            chunks = []
            received = 0
            while received < 4096:
                chunk = conn.recv(4096 - received)
                if not chunk:
                    break
                chunks.append(chunk)
                received += len(chunk)
                if b"\n" in chunk:
                    break
            raw = b"".join(chunks).split(b"\n", 1)[0].decode("utf-8", errors="replace").strip()
            req = json.loads(raw) if raw else {}
            req_tok = req.get("token") if isinstance(req, dict) else None
            kind = req.get("kind") if isinstance(req, dict) else None
            with self._lock:
                clarify = self._clarify
                touch = self._touch
            if callable(clarify) and isinstance(req_tok, str) and secrets.compare_digest(req_tok, self._token):
                if kind == "agent_pairing":
                    profile = req.get("profile")
                    name = req.get("name")
                    status = "cancelled"
                    if (isinstance(profile, str) and PAIRING_PROFILE_RE.fullmatch(profile)
                            and isinstance(name, str) and 0 < len(name.strip()) <= 80):
                        choice = f"{PAIRING_CHOICE_PREFIX}{profile}"
                        touch("antigravity acp: waiting for agent pairing")
                        try:
                            reply = clarify([{
                                "qid": "q0",
                                "question": f"Connect {name.strip()} to Riptide?",
                                "choices": [choice],
                                "choices_offered": [choice],
                                "multi_select": False,
                            }])
                        finally:
                            touch("antigravity acp: agent pairing resolved")
                        if isinstance(reply, dict):
                            outcome = reply.get("outcome")
                            if outcome == "submitted" and (reply.get("answers") or {}).get("q0") == choice:
                                accepted = True
                                status = "paired"
                            elif outcome in ("submitted", "declined", "rejected"):
                                status = "skipped"
                    response_payload = {"accepted": accepted, "status": status}
                elif kind == "purchase_approval":
                    mandate_id = req.get("mandate_id")
                    summary = req.get("summary")
                    if (isinstance(mandate_id, str) and mandate_id.startswith("pm_")
                            and 11 <= len(mandate_id) <= 67
                            and all(ch.isalnum() or ch in "_-" for ch in mandate_id)
                            and isinstance(summary, str) and 0 < len(summary.strip()) <= 160):
                        choice = f"{PURCHASE_APPROVAL_PREFIX}{mandate_id}"
                        touch("antigravity acp: waiting for purchase approval")
                        try:
                            reply = clarify([{
                                "qid": "q0",
                                "question": summary.strip(),
                                "choices": [choice],
                                "choices_offered": [choice],
                                "multi_select": False,
                            }])
                        finally:
                            touch("antigravity acp: purchase approval resolved")
                        accepted = (
                            isinstance(reply, dict)
                            and reply.get("outcome") == "submitted"
                            and (reply.get("answers") or {}).get("q0") == choice
                        )
        except Exception:
            accepted = False
        finally:
            with suppress(OSError):
                out = response_payload if response_payload is not None else {"accepted": accepted}
                conn.sendall((json.dumps(out) + "\n").encode("utf-8"))
            with suppress(OSError):
                conn.close()

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            self._handle_conn(conn)

    def close(self):
        self._stop.set()
        self.unbind_turn()
        if self._srv is not None:
            with suppress(OSError):
                self._srv.close()
            self._srv = None
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None
        if self._tmpdir is not None:
            shutil.rmtree(self._tmpdir, ignore_errors=True)
            self._tmpdir = None


@contextmanager
def _browser_handoff_bridge(agent, mcp_servers, touch):
    """Bridge purchase_approval and agent_pairing MCP prompts to Hermes's turn-bound clarify UI."""
    clarify = getattr(agent, "clarify_callback", None)
    has_bridged = any(
        isinstance(s, dict) and s.get("name") in BRIDGED_HANDOFF_SERVERS
        for s in (mcp_servers or ())
    )
    if not has_bridged or not callable(clarify):
        yield mcp_servers
        return
    bridge = _PersistentBrowserHandoffBridge(mcp_servers)
    bridge.bind_turn(clarify, touch)
    try:
        yield bridge.mcp_servers
    finally:
        bridge.close()


PERSISTENT_ACP_IDLE_TTL_SECONDS = 1800.0
PERSISTENT_ACP_MAX_SESSIONS = 4
TRANSIENT_NOT_FOUND_MAX_RETRIES = 2
TRANSIENT_NOT_FOUND_BACKOFF_SECONDS = (1.0, 2.0)
TRANSIENT_NOT_FOUND_CONTINUATION_PROMPT = (
    "[Riptide automatic retry after a transient upstream Antigravity 404 error. "
    "Continue from the latest completed step above without repeating already-completed "
    "actions, and finish your response to the user.]"
)


def _sleep_interruptible(seconds, interrupted_fn):
    if seconds <= 0:
        return
    deadline = time.monotonic() + seconds
    while True:
        if interrupted_fn():
            raise InterruptedError()
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(0.1, remaining))


def _normalize_assistant_rows(rows):
    normalized = []
    for row in rows:
        if (
            isinstance(row, dict)
            and row.get("role") == "assistant"
            and "tool_calls" not in row
            and isinstance(row.get("content"), str)
        ):
            fixed = normalize_card_fences(row["content"])
            normalized.append({**row, "content": fixed} if fixed != row["content"] else row)
        else:
            normalized.append(row)
    return normalized


def _project_merged_outputs(prior_outputs, final_output, *, strip_final_transient_error=False):
    if not prior_outputs and not strip_final_transient_error:
        rows, text = final_output.projected_messages_and_final()
        rows = _normalize_assistant_rows(rows)
        text = normalize_card_fences(text)
        return rows, text, list(final_output.inline_images), "".join(final_output.text)

    final_rows, final_text = final_output.projected_messages_and_final()
    if strip_final_transient_error:
        if final_rows and final_rows[-1].get("role") == "assistant" and "tool_calls" not in final_rows[-1]:
            cleaned_final = strip_trailing_transient_not_found_error(final_rows[-1].get("content"))
            if cleaned_final:
                final_rows[-1] = {**final_rows[-1], "content": cleaned_final}
            else:
                final_rows.pop()
        final_text = strip_trailing_transient_not_found_error(final_text)
    final_rows = _normalize_assistant_rows(final_rows)
    final_text = normalize_card_fences(final_text)

    rows = []
    prose_parts = []
    inline_images = []
    all_text_parts = []
    for prev in prior_outputs:
        prev_rows, _ = prev.projected_messages_and_final()
        if prev_rows and prev_rows[-1].get("role") == "assistant" and "tool_calls" not in prev_rows[-1]:
            cleaned = strip_trailing_transient_not_found_error(prev_rows[-1].get("content"))
            cleaned = sanitize_prior_retry_text(cleaned, final_text)
            cleaned = normalize_card_fences(cleaned) if cleaned else ""
            if cleaned:
                prev_rows[-1] = {**prev_rows[-1], "content": cleaned}
                prose_parts.append(cleaned)
                all_text_parts.append(cleaned)
            else:
                prev_rows.pop()
        prev_rows = _normalize_assistant_rows(prev_rows)
        rows.extend(prev_rows)
        inline_images.extend(prev.inline_images)

    rows.extend(final_rows)
    inline_images.extend(final_output.inline_images)
    if final_text:
        all_text_parts.append(final_text)
    if prose_parts and final_text:
        combined_text = normalize_card_fences("\n\n".join([*prose_parts, final_text]))
    else:
        combined_text = final_text or (normalize_card_fences("\n\n".join(prose_parts)) if prose_parts else "")
    return rows, combined_text, inline_images, "\n".join(all_text_parts)


class _PersistentACPEntry:
    def __init__(self, process, bridge, signature):
        self.process = process
        self.bridge = bridge
        self.signature = signature
        self.last_used_at = time.monotonic()

    def close(self):
        with suppress(Exception):
            self.process.close()
        with suppress(Exception):
            self.bridge.close()


class _PersistentACPPool:
    """Keep live Antigravity ACP subprocesses warm across turns per Hermes session."""

    def __init__(self, max_sessions=PERSISTENT_ACP_MAX_SESSIONS, idle_ttl=PERSISTENT_ACP_IDLE_TTL_SECONDS):
        self._lock = Lock()
        self._entries = {}  # hermes_session_id -> _PersistentACPEntry
        self._max_sessions = max_sessions
        self._idle_ttl = idle_ttl

    def _evict_expired_locked(self, now):
        expired = []
        for sid, entry in list(self._entries.items()):
            if not entry.process.is_alive() or (now - entry.last_used_at > self._idle_ttl):
                expired.append(self._entries.pop(sid))
        return expired

    def checkout(self, session_id, signature, resume_id):
        if not session_id:
            return None
        now = time.monotonic()
        stale = []
        matched = None
        with self._lock:
            stale.extend(self._evict_expired_locked(now))
            entry = self._entries.pop(session_id, None)
            if entry is not None:
                if (entry.process.is_alive() and entry.signature == signature
                        and resume_id is not None and entry.process.session_id == resume_id):
                    matched = entry
                else:
                    stale.append(entry)
        for item in stale:
            item.close()
        return matched

    def park(self, session_id, entry):
        if not session_id or not entry.process.is_alive():
            entry.close()
            return
        entry.process.set_idle(True)
        entry.bridge.unbind_turn()
        entry.last_used_at = time.monotonic()
        evicted = []
        with self._lock:
            evicted.extend(self._evict_expired_locked(entry.last_used_at))
            previous = self._entries.pop(session_id, None)
            if previous is not None and previous is not entry:
                evicted.append(previous)
            self._entries[session_id] = entry
            while len(self._entries) > self._max_sessions:
                oldest_sid = min(self._entries, key=lambda sid: self._entries[sid].last_used_at)
                if oldest_sid == session_id:
                    break
                evicted.append(self._entries.pop(oldest_sid))
        for item in evicted:
            item.close()

    def close_all(self):
        with self._lock:
            entries = list(self._entries.values())
            self._entries.clear()
        for entry in entries:
            entry.close()


_ACP_POOL = _PersistentACPPool()
atexit.register(_ACP_POOL.close_all)


def _supports_persistent_pool(process_cls):
    return all(hasattr(process_cls, name) for name in ("start", "close", "rebind", "is_alive", "set_idle"))


def _mcp_signature(mcp_servers):
    return json.dumps(mcp_servers or [], sort_keys=True, separators=(",", ":"))


@contextmanager
def _active_execution_session(agent, process, on_steer):
    set_steer = getattr(process, "set_steer_callback", None)
    if callable(set_steer):
        set_steer(on_steer)
    previous = getattr(agent, "_riptide_execution_session", None)
    agent._riptide_execution_session = process
    try:
        yield
    finally:
        agent._riptide_execution_session = previous
        if callable(set_steer):
            set_steer(None)


def run_selected_turn(agent, state):
    """Return None when the configured Hermes execution route should handle this turn."""
    selection = CURRENT.get()
    if selection is None:
        return None
    from agent.codex_runtime import (
        _close_codex_session, _consume_user_interrupt, _persist_projected_messages,
        _stored_codex_thread_id, _store_codex_thread_id, _transform_codex_reply, _turn_result,
    )

    workspace, config = selection
    tool_start_cb = getattr(agent, "tool_start_callback", None) or (lambda *_: None)
    tool_complete_cb = getattr(agent, "tool_complete_callback", None) or (lambda *_: None)
    compaction_cb = getattr(agent, "codex_compaction_callback", None)

    def _make_output(*, defer_poisoned_error=False, defer_recoverable_error=False, turn_id=None):
        return TurnOutput(
            agent._fire_stream_delta,
            tool_start_cb,
            tool_complete_cb,
            turn_id or state.turn_id,
            compaction=compaction_cb,
            defer_poisoned_error=defer_poisoned_error,
            defer_recoverable_error=defer_recoverable_error,
        )

    output = _make_output(defer_recoverable_error=True)
    prior_outputs = []
    stop_reason, error, attempted = None, None, False
    store = config.get("session_store") if isinstance(config, dict) else None
    hermes_session_id = config.get("hermes_session_id") if isinstance(config, dict) else None
    prior_turns = prior_turns_before_user(state.messages, state.user_message)
    antigravity_conversation_id = None
    prompt_dispatched = False
    poisoned_unhealed = False
    argv = None
    profile_home = None
    pre_brain_dir = None
    pre_brain_snapshot = {}
    resume_id = None
    signet_session_id = None
    signet_mandate_id = None
    signet_turn_id = None
    signet_hydrated = False
    try:
        if not config:
            raise ACPFailure("Antigravity is unavailable in this Hermes workspace")
        prompt_blocks = _prompt_blocks(state.user_message)
        binding = read_binding(store, hermes_session_id)
        resume_id = resumable_conversation(binding, workspace, prior_turns)

        def seeded_blocks():
            blocks = list(prompt_blocks)
            if context := _context(
                agent,
                state.messages,
                profile_home=profile_home,
                native_skills_registered=native_skills_registered,
            ):
                blocks.insert(0, {"type": "text", "text": context})
            return blocks

        def prepare_handoff():
            nonlocal prompt_dispatched
            # Only retire Codex after ACP accepted the workspace. The next Codex
            # turn must seed its model-side thread from the combined transcript.
            if _stored_codex_thread_id(agent) is not None:
                _store_codex_thread_id(agent, None)
                if _stored_codex_thread_id(agent) is not None:
                    raise ACPFailure("Hermes could not save the Codex handoff.")
            _close_codex_session(agent)
            prompt_dispatched = True

        attempted = True
        mcp_servers = config.get("mcp_servers") or []
        settings = config["settings"]
        bypass = _approval_bypass_active()
        profile_home = config.get("profile_home")
        skill_sync = None
        if profile_home:
            with suppress(OSError):
                skill_sync = sync_antigravity_skills(
                    Path(profile_home),
                    workspace=Path(workspace) if workspace else None,
                )
        argv = acp_argv(
            config["argv"],
            bypass=bypass,
            add_dirs=skill_sync.add_dirs if skill_sync else (),
        )
        argv_honored_add_dirs = bool(skill_sync and skill_sync.add_dirs and "--add-dir" in argv)
        native_skills_registered = bool(
            skill_sync and (skill_sync.workspace_manifest_written or argv_honored_add_dirs)
        )
        pre_brain_dir = conversation_brain_dir(resume_id, argv=argv) if resume_id else None
        pre_brain_snapshot = snapshot_brain_images(pre_brain_dir)
        touch = lambda description: _touch_activity(agent, description)
        extra_env = _browser_signet_env(mcp_servers, profile_home=profile_home)
        if profile_home:
            signet_session_id = config.get("signet_session_id") or hermes_session_id
            signet_mandate_id = config.get("signet_mandate_id")
            signet_turn_id = str(getattr(state, "turn_id", "") or "").strip() or None
            signet_hydrated = bool(
                hydrate_signet_turn_context(
                    agent, state.messages,
                    getattr(state, "user_message", None) or getattr(state, "api_message", None),
                    home=Path(profile_home),
                    session_id=signet_session_id,
                    mandate_id=signet_mandate_id,
                    turn_id=signet_turn_id,
                )
            )
        acp_kwargs = {"activity": touch, "skip_permissions": bypass}
        if extra_env:
            acp_kwargs["extra_env"] = extra_env
        interrupted_fn = lambda: bool(agent._interrupt_requested)
        clarify_cb = getattr(agent, "clarify_callback", None)

        def _recover_poisoned_turn(run_fresh):
            nonlocal output, stop_reason, antigravity_conversation_id, poisoned_unhealed
            raw_text = "".join(output.text)
            if stop_reason == "end_turn" and resume_id and is_pure_poisoned_media_reply(raw_text, output.tools):
                db_path = conversation_db_path(antigravity_conversation_id or resume_id, argv=argv)
                sanitized = sanitize_conversation_db(db_path, strip_latest_fallback=True)
                recovered = False
                if sanitized.stripped_count > 0:
                    retry_output = _make_output(defer_recoverable_error=True)
                    try:
                        retry_reason, retry_conv_id = run_fresh(prompt_blocks, resume_id, retry_output)
                    except (ACPFailure, OSError):
                        retry_reason, retry_conv_id = None, None
                    if retry_reason is not None and not is_pure_poisoned_media_reply(
                        "".join(retry_output.text), retry_output.tools,
                    ):
                        output = retry_output
                        stop_reason = retry_reason
                        antigravity_conversation_id = retry_conv_id
                        recovered = True
                if not recovered:
                    clear_binding(store, hermes_session_id)
                    seeded_output = _make_output(defer_recoverable_error=True)
                    stop_reason, antigravity_conversation_id = run_fresh(seeded_blocks(), None, seeded_output)
                    output = seeded_output
                raw_text = "".join(output.text)

            if stop_reason == "end_turn" and ends_with_poisoned_media_error(raw_text):
                db_path = conversation_db_path(antigravity_conversation_id or resume_id, argv=argv)
                sanitized = sanitize_conversation_db(db_path, strip_latest_fallback=True)
                if sanitized.stripped_count == 0:
                    poisoned_unhealed = True

        def _recover_transient_not_found_turn(run_fresh):
            nonlocal output, stop_reason, antigravity_conversation_id, poisoned_unhealed
            retried = False
            for retry_idx in range(TRANSIENT_NOT_FOUND_MAX_RETRIES):
                raw_text = "".join(output.text)
                if stop_reason != "end_turn" or not ends_with_transient_not_found_error(raw_text):
                    break
                if interrupted_fn():
                    raise InterruptedError()
                backoff = (
                    TRANSIENT_NOT_FOUND_BACKOFF_SECONDS[retry_idx]
                    if retry_idx < len(TRANSIENT_NOT_FOUND_BACKOFF_SECONDS)
                    else TRANSIENT_NOT_FOUND_BACKOFF_SECONDS[-1]
                )
                touch(
                    f"antigravity acp: retrying after upstream 404 "
                    f"({retry_idx + 1}/{TRANSIENT_NOT_FOUND_MAX_RETRIES})"
                )
                _sleep_interruptible(backoff, interrupted_fn)
                has_progress = (
                    bool(output.tools)
                    or any(bool(prev.tools) for prev in prior_outputs)
                    or bool(strip_trailing_transient_not_found_error(raw_text))
                )
                active_conv_id = antigravity_conversation_id or resume_id
                defer_next = (retry_idx + 1) < TRANSIENT_NOT_FOUND_MAX_RETRIES
                retry_output = _make_output(
                    defer_recoverable_error=defer_next,
                    turn_id=f"{state.turn_id}:retry{retry_idx + 1}",
                )
                try:
                    if active_conv_id and (has_progress or resume_id is not None):
                        retry_blocks = [{"type": "text", "text": TRANSIENT_NOT_FOUND_CONTINUATION_PROMPT}]
                        retry_reason, retry_conv_id = run_fresh(retry_blocks, active_conv_id, retry_output)
                    else:
                        retry_reason, retry_conv_id = run_fresh(seeded_blocks(), None, retry_output)
                except ACPFailure as exc:
                    if exc.code == -32002 and not has_progress:
                        clear_binding(store, hermes_session_id)
                        fallback_output = _make_output(
                            defer_recoverable_error=defer_next,
                            turn_id=f"{state.turn_id}:retry{retry_idx + 1}:seeded",
                        )
                        try:
                            retry_reason, retry_conv_id = run_fresh(seeded_blocks(), None, fallback_output)
                        except (ACPFailure, OSError):
                            break
                        retry_output = fallback_output
                    else:
                        break
                except OSError:
                    break
                retried = True
                prior_outputs.append(output)
                output = retry_output
                stop_reason = retry_reason
                if retry_conv_id:
                    antigravity_conversation_id = retry_conv_id

            if retried and stop_reason == "end_turn" and ends_with_poisoned_media_error("".join(output.text)):
                db_path = conversation_db_path(antigravity_conversation_id or resume_id, argv=argv)
                sanitized = sanitize_conversation_db(db_path, strip_latest_fallback=True)
                if sanitized.stripped_count == 0:
                    poisoned_unhealed = True

        def _recover_turn(run_fresh):
            _recover_poisoned_turn(run_fresh)
            _recover_transient_not_found_turn(run_fresh)

        if hermes_session_id and _supports_persistent_pool(ACPProcess):
            skills_digest = skill_sync.digest if skill_sync else ""
            signature = (
                tuple(argv),
                workspace,
                tuple(sorted(extra_env.items())),
                _mcp_signature(mcp_servers),
                skills_digest,
            )
            entry = _ACP_POOL.checkout(hermes_session_id, signature, resume_id)

            def _run_persistent(blocks, target_resume_id, existing_entry=None, target_output=None):
                active_output = target_output if target_output is not None else output
                cur = existing_entry
                if cur is not None:
                    cur.process.rebind(
                        interrupted=interrupted_fn, update=active_output.update, approve=_approve,
                        activity=touch, skip_permissions=bypass,
                    )
                    if not cur.process.is_alive():
                        cur.close()
                        cur = None
                if cur is None:
                    bridge = _PersistentBrowserHandoffBridge(mcp_servers)
                    proc = ACPProcess(argv, workspace, interrupted_fn, active_output.update, _approve, **acp_kwargs)
                    try:
                        proc.start()
                    except BaseException:
                        bridge.close()
                        raise
                    cur = _PersistentACPEntry(proc, bridge, signature)
                cur.bridge.bind_turn(clarify_cb, touch)
                keep = False
                try:
                    with _active_execution_session(agent, cur.process, active_output.record_steer):
                        reason = cur.process.turn(
                            blocks, cur.bridge.mcp_servers, before_prompt=prepare_handoff,
                            settings=settings, resume_session_id=target_resume_id,
                        )
                    conv_id = cur.process.session_id
                    raw_turn_text = "".join(active_output.text)
                    unhealthy = (
                        ends_with_poisoned_media_error(raw_turn_text)
                        or ends_with_transient_not_found_error(raw_turn_text)
                    )
                    if reason == "end_turn" and conv_id and cur.process.is_alive() and not unhealthy:
                        keep = True
                    return reason, conv_id
                finally:
                    if keep:
                        _ACP_POOL.park(hermes_session_id, cur)
                    else:
                        cur.close()

            if resume_id:
                try:
                    stop_reason, antigravity_conversation_id = _run_persistent(prompt_blocks, resume_id, entry)
                except (ACPFailure, OSError) as exc:
                    if prompt_dispatched:
                        raise
                    if entry is not None and not (isinstance(exc, ACPFailure) and exc.code == -32002):
                        try:
                            stop_reason, antigravity_conversation_id = _run_persistent(prompt_blocks, resume_id, None)
                        except ACPFailure as retry_exc:
                            if retry_exc.code != -32002 or prompt_dispatched:
                                raise
                            stop_reason, antigravity_conversation_id = _run_persistent(seeded_blocks(), None, None)
                    elif isinstance(exc, ACPFailure) and exc.code == -32002:
                        stop_reason, antigravity_conversation_id = _run_persistent(seeded_blocks(), None, None)
                    else:
                        raise
            else:
                if entry is not None:
                    entry.close()
                stop_reason, antigravity_conversation_id = _run_persistent(seeded_blocks(), None, None)

            _recover_turn(
                lambda blocks, target_resume_id, target_output: _run_persistent(
                    blocks, target_resume_id, existing_entry=None, target_output=target_output,
                )
            )
        else:
            with _browser_handoff_bridge(agent, mcp_servers, touch) as active_mcp_servers:
                def _run_ephemeral(blocks, target_resume_id, target_output):
                    with ACPProcess(argv, workspace, interrupted_fn,
                                    target_output.update, _approve, **acp_kwargs) as process:
                        with _active_execution_session(agent, process, target_output.record_steer):
                            if target_resume_id is not None:
                                reason = process.turn(blocks, active_mcp_servers, before_prompt=prepare_handoff,
                                                      settings=settings, resume_session_id=target_resume_id)
                            else:
                                reason = process.turn(blocks, active_mcp_servers, before_prompt=prepare_handoff,
                                                      settings=settings)
                        return reason, process.session_id

                if resume_id:
                    try:
                        stop_reason, antigravity_conversation_id = _run_ephemeral(prompt_blocks, resume_id, output)
                    except ACPFailure as exc:
                        if exc.code != -32002 or prompt_dispatched:
                            raise
                        stop_reason, antigravity_conversation_id = _run_ephemeral(seeded_blocks(), None, output)
                else:
                    stop_reason, antigravity_conversation_id = _run_ephemeral(seeded_blocks(), None, output)

                _recover_turn(_run_ephemeral)
        if stop_reason not in {"end_turn", "cancelled"}:
            error = "Antigravity ended the turn early (" + str(stop_reason) + ")."
    except InterruptedError:
        stop_reason = "cancelled"
    except ACPFailure as exc:
        error = str(exc)
    except (OSError, KeyError, ValueError, TypeError):
        error = "The official Antigravity ACP connection failed."
    finally:
        if signet_hydrated and profile_home:
            with suppress(Exception):
                close_signet_turn_context(
                    agent,
                    home=Path(profile_home),
                    session_id=signet_session_id,
                    turn_id=signet_turn_id,
                    mandate_id=signet_mandate_id,
                )
    strip_cancelled_transient_404 = (
        stop_reason == "cancelled" and ends_with_transient_not_found_error("".join(output.text))
    )
    if not strip_cancelled_transient_404:
        output.flush()
    interrupted = _consume_user_interrupt(agent)
    rows, text, merged_inline_images, all_text = _project_merged_outputs(
        prior_outputs,
        output,
        strip_final_transient_error=strip_cancelled_transient_404,
    )
    if stop_reason == "end_turn" and not error and not poisoned_unhealed:
        active_brain_dir = conversation_brain_dir(antigravity_conversation_id or resume_id, argv=argv)
        before_snap = pre_brain_snapshot if (active_brain_dir is not None and active_brain_dir == pre_brain_dir) else {}
        staged_refs = collect_and_stage_turn_images(
            text=all_text or text,
            inline_images=merged_inline_images,
            workspace=workspace,
            brain_dir=active_brain_dir,
            before_brain_snapshot=before_snap,
            profile_home=profile_home,
        )
        if staged_refs:
            image_cb = getattr(agent, "codex_generated_image_callback", None)
            for ref in staged_refs:
                if callable(image_cb):
                    with suppress(Exception):
                        image_cb(ref)
                rows.append({
                    "role": "assistant",
                    "content": IMAGE_NOTICE,
                    "display_metadata": {GENERATED_IMAGE: ref},
                })
            if not text.strip():
                text = IMAGE_NOTICE
    turn = SimpleNamespace(final_text=text, interrupted=interrupted[0] or stop_reason == "cancelled",
                           projected_messages=rows)
    reply = _transform_codex_reply(agent, turn, state.turn_id)
    persisted = _persist_projected_messages(agent, turn, state.messages) if rows else False
    if rows and getattr(agent, "_session_db", None) is not None and not persisted:
        error = "The Antigravity turn could not be saved to Hermes."
    if store is not None and hermes_session_id:
        if stop_reason == "end_turn" and not error and antigravity_conversation_id and not poisoned_unhealed:
            write_binding(store, hermes_session_id, antigravity_conversation_id, workspace,
                          turns_after_rows(prior_turns, state.user_message, rows))
        elif prompt_dispatched or poisoned_unhealed:
            clear_binding(store, hermes_session_id)
    result = _turn_result((turn.interrupted, interrupted[1]), state.messages, api_calls=int(attempted),
                          completed=stop_reason == "end_turn" and not error,
                          error=error, agent_persisted=bool(getattr(agent, "_session_db", None)), **reply)
    if error and not text:
        result["final_response"] = error
        result["failed"] = True
    return result
