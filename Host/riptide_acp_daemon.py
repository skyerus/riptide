#!/usr/bin/env python3
"""Persistent warm-worker ACP daemon for low-latency Riptide SSH reconnects.

Keeps one pre-booted, gateway-connected ACP subprocess per configured profile
behind a mode-0600 Unix domain socket. Reconnecting clients attach in <1 ms
instead of cold-spawning Python/Hermes on every SSH connection, and clean
`_riptide/session/resume` requests whose checkpoint matches an unchanged live
session are served directly from memory.
"""

import argparse
import asyncio
from contextlib import suppress
import hashlib
import json
import os
from pathlib import Path
import signal
import socket
import sqlite3
import stat
import struct
import sys
import time


DEFAULT_SOCKET = Path("/run/riptide-acp/daemon.sock")
DEFAULT_AUTHORIZED_KEYS = Path("/root/.ssh/authorized_keys")
DEFAULT_WS_LISTEN_HOST = "127.0.0.1"
MAX_WS_CLIENTS = 64
MAX_FRAME = 2 * 1024 * 1024
MAX_MUX_FRAME = MAX_FRAME + 8192
RESUME_CACHE_TTL_SECONDS = 7200.0
MAX_CACHED_DELTA_LINES = 512
MAX_CACHED_DELTA_BYTES = 1024 * 1024
REPLENISH_DELAY_SECONDS = 3.0
UNPARKABLE_REPLENISH_DELAY_SECONDS = 0.25
REPLENISH_CONNECT_YIELD_MAX_SECONDS = 5.0
DRAIN_PARK_TIMEOUT_SECONDS = 15.0
IDLE_RECYCLE_SECONDS = 7200.0
REPLENISH_CONCURRENCY = 2
WS_PING_INTERVAL_SECONDS = 10
WS_PING_TIMEOUT_SECONDS = 5
PREWARM_INIT_TIMEOUT_SECONDS = 12.0
PREWARM_LIST_TIMEOUT_SECONDS = 6.0
PREWARM_RESUME_TIMEOUT_SECONDS = 25.0
PREWARM_RETRY_DELAY_SECONDS = 5.0
PREWARM_RETRY_DELAYS = (1.0, 3.0, 6.0, 10.0, 20.0, 30.0)
PREWARM_ACTIVE_TURN_POLL_SECONDS = 1.0
PREWARM_CLAIM_WAIT_SECONDS = 4.0
SWEEP_INTERVAL_SECONDS = 30.0
SUPERSEDE_WAIT_TIMEOUT_SECONDS = 0.5

_READ_ONLY_INFLIGHT_METHODS = frozenset({
    "initialize",
    "session/list",
    "_riptide/session/resume",
    "_riptide/session/recent",
    "_riptide/ping",
})


def _workspace_log_name(workspace):
    path = Path(workspace)
    name = path.name or str(workspace)
    if name == "workspace" and path.parent.name:
        return f"{path.parent.name}/{name}"
    return name


def _is_active_turn_stamp(stamp):
    return isinstance(stamp, tuple) and stamp[:1] == ("ACTIVE_TURN",)


def _log(_event, **fields):
    parts = [f"riptide-acp-daemon {_event}"]
    for key, value in fields.items():
        if value is not None:
            parts.append(f"{key}={value}")
    with suppress(OSError):
        sys.stderr.write(" ".join(parts) + "\n")
        sys.stderr.flush()

_PREWARM_CLIENT_CAPABILITIES = {
    "session": {"configOptions": {"boolean": {}}},
    "_meta": {
        "app.riptide.assistantProgress": True,
        "app.riptide.fastResume": True,
        "app.riptide.generatedImage": True,
    },
}

_MUTATING_SESSION_METHODS = frozenset({
    "session/prompt",
    "session/set_config_option",
    "session/set_mode",
    "session/cancel",
    "_riptide/session/steer",
})

_RESUME_METADATA_UPDATES = frozenset({
    "config_option_update",
    "usage_update",
    "available_commands_update",
    "current_mode_update",
    "session_info_update",
})

# Metadata updates that never alter transcript history and can refresh cached resume
# metadata in place instead of evicting the resume cache.
_NON_INVALIDATING_UPDATES = frozenset({
    "available_commands_update",
    "usage_update",
    "config_option_update",
    "current_mode_update",
})


def _is_non_invalidating_update(update):
    if not isinstance(update, dict):
        return False
    kind = update.get("sessionUpdate")
    if kind in _NON_INVALIDATING_UPDATES:
        return True
    if kind == "session_info_update":
        meta = update.get("_meta")
        if isinstance(meta, dict):
            if meta.get("app.riptide.turnWorking") is True:
                return False
            if meta.get("app.riptide.turnFailure"):
                return False
            comp = meta.get("app.riptide.contextCompaction")
            if isinstance(comp, dict) and comp.get("running") is True:
                return False
            return True
    return False


def _find_profile_db(workspace):
    ws = Path(workspace)
    for candidate in (ws / "state.db", ws.parent / "state.db"):
        try:
            db_info = candidate.stat()
            if stat.S_ISREG(db_info.st_mode):
                return candidate, db_info
        except OSError:
            continue
    return None, None


def _profile_db_stamp(workspace):
    """Fast (~20us) mtime/size stamp of a Hermes profile's state.db (+ WAL) if present."""
    db_path, db_info = _find_profile_db(workspace)
    if db_path is None or db_info is None:
        return None
    stamp = [db_info.st_mtime_ns, db_info.st_size]
    wal_path = Path(f"{db_path}-wal")
    try:
        wal_info = wal_path.stat()
        stamp.extend((wal_info.st_mtime_ns, wal_info.st_size))
    except OSError:
        stamp.extend((0, 0))
    return tuple(stamp)


def _session_db_stamp(workspace, session_id):
    """Per-session read-only SQLite stamp (~0.3ms) immune to gateway heartbeats and other chats."""
    if not isinstance(session_id, str) or not session_id:
        return None
    db_path, _ = _find_profile_db(workspace)
    if db_path is None:
        return None
    conn = None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.05)
        cur = conn.execute("SELECT * FROM sessions WHERE id = ?", (session_id,))
        row = cur.fetchone()
        if row is None:
            return None
        cols = {desc[0]: idx for idx, desc in enumerate(cur.description or ())}
        session_fields = tuple(
            row[cols[name]] if name in cols else None
            for name in (
                "message_count",
                "transcript_revision",
                "model",
                "model_config",
                "title",
                "ended_at",
                "last_activity_at",
                "session_key",
            )
        )
        session_key = row[cols["session_key"]] if "session_key" in cols else None
        msg_row = conn.execute(
            "SELECT COUNT(*), COALESCE(MAX(id), 0) FROM messages WHERE session_id = ?",
            (session_id,),
        ).fetchone()
        msg_stamp = tuple(msg_row) if msg_row is not None else (0, 0)
        # Never serve from cache if a live turn lease is active for this conversation.
        try:
            lease_ids = [session_id]
            if isinstance(session_key, str) and session_key and session_key != session_id:
                lease_ids.append(session_key)
            placeholders = ",".join("?" for _ in lease_ids)
            lease_row = conn.execute(
                f"SELECT COUNT(*) FROM session_turn_leases WHERE conversation_id IN ({placeholders}) AND expires_at > ?",
                (*lease_ids, time.time()),
            ).fetchone()
            if lease_row and lease_row[0] > 0:
                return ("ACTIVE_TURN", time.monotonic_ns())
        except sqlite3.OperationalError:
            pass
        return (session_fields, msg_stamp)
    except (sqlite3.Error, OSError):
        return None
    finally:
        if conn is not None:
            with suppress(Exception):
                conn.close()


def _has_active_turn_lease(workspace, session_id):
    """Fast (~0.3ms) check whether a Hermes conversation currently holds an active turn lease."""
    stamp = _session_db_stamp(workspace, session_id)
    return isinstance(stamp, tuple) and stamp[:1] == ("ACTIVE_TURN",)


def _is_cron_completion_note(role, display_kind, parsed_meta):
    """True when a Hermes state.db row is a persisted cron completion note (#143547 CRON-11)."""
    if role != "user" or display_kind != "internal_notification" or not isinstance(parsed_meta, dict):
        return False
    notes = parsed_meta.get("completion_note")
    if not isinstance(notes, list):
        return False
    for entry in notes:
        if isinstance(entry, str):
            try:
                parsed = json.loads(entry)
            except (ValueError, TypeError):
                continue
            if isinstance(parsed, list) and parsed and parsed[0] == "cron":
                return True
    return False


def _read_recent_history_sqlite(workspace, session_id, cwd, *, limit=12):
    """Read the last `limit` live user/assistant messages directly from Hermes state.db (~0.7ms).

    Avoids blocking on `hermes-acp` / `hermes-gateway` (e.g. during a gateway restart or a
    multi-second `session.resume`), while enforcing strict workspace isolation. Returns `None`
    to fall back to the live ACP worker whenever the DB or session cannot be verified locally.
    """
    if not isinstance(session_id, str) or not session_id or not isinstance(cwd, str) or not cwd:
        return None
    ws_real = os.path.realpath(workspace)
    if cwd != workspace and os.path.realpath(cwd) != ws_real:
        return None
    db_path, _ = _find_profile_db(workspace)
    if db_path is None:
        return None
    conn = None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.05)
        sess_cols = {row[1] for row in conn.execute("PRAGMA table_info(sessions)").fetchall()}
        if "id" not in sess_cols or "cwd" not in sess_cols:
            return None
        sess_row = conn.execute("SELECT cwd FROM sessions WHERE id = ?", (session_id,)).fetchone()
        if sess_row is None:
            return None
        sess_cwd = sess_row[0]
        if not isinstance(sess_cwd, str) or (sess_cwd != workspace and os.path.realpath(sess_cwd) != ws_real):
            return None

        msg_cols = {row[1] for row in conn.execute("PRAGMA table_info(messages)").fetchall()}
        if not {"id", "session_id", "role", "content"} <= msg_cols:
            return None
        ts_expr = "timestamp" if "timestamp" in msg_cols else "NULL"
        dk_expr = "display_kind" if "display_kind" in msg_cols else "NULL"
        meta_expr = "display_metadata" if "display_metadata" in msg_cols else "NULL"
        filters = [
            "session_id = ?",
            "role IN ('user', 'assistant')",
            "content IS NOT NULL",
            "length(trim(content)) > 0",
        ]
        if "active" in msg_cols:
            filters.append("COALESCE(active, 1) = 1")
        if "compacted" in msg_cols:
            filters.append("COALESCE(compacted, 0) = 0")
        if "display_kind" in msg_cols:
            filters.append("(display_kind IS NULL OR (role = 'user' AND display_kind = 'internal_notification'))")

        rows = conn.execute(
            f"SELECT id, role, content, {ts_expr}, {dk_expr}, {meta_expr} "
            f"FROM messages WHERE {' AND '.join(filters)} "
            f"ORDER BY id DESC LIMIT ?",
            (session_id, limit * 2),
        ).fetchall()
        updates = []
        for row_id, role, content, ts, display_kind, raw_meta in rows:
            if not isinstance(content, str) or not content.strip():
                continue
            parsed_meta = None
            if isinstance(raw_meta, str) and raw_meta:
                with suppress(ValueError):
                    candidate = json.loads(raw_meta)
                    if isinstance(candidate, dict):
                        parsed_meta = candidate
            if isinstance(parsed_meta, dict) and parsed_meta.get("app.riptide.assistantProgress") is True:
                continue
            is_cron_note = _is_cron_completion_note(role, display_kind, parsed_meta)
            if display_kind is not None and not is_cron_note:
                continue
            kind = "agent_message_chunk" if (role == "assistant" or is_cron_note) else "user_message_chunk"
            update = {
                "sessionUpdate": kind,
                "messageId": str(row_id),
                "content": {"type": "text", "text": content[:8192]},
            }
            meta = {}
            if type(ts) in (int, float) and 0 <= ts < 253402300800:
                meta["app.riptide.messageTimestamp"] = ts
            if type(row_id) is int and row_id > 0:
                meta["app.riptide.messageRowId"] = row_id
            if meta:
                update["_meta"] = meta
            updates.append(update)
            if len(updates) >= limit:
                break
        if not updates:
            return None
        updates.reverse()
        return {"updates": updates}
    except (sqlite3.Error, OSError):
        return None
    finally:
        if conn is not None:
            with suppress(Exception):
                conn.close()


def _rpc_id(value):
    return isinstance(value, (str, int)) and not isinstance(value, bool)


def _canonical_hash(value):
    encoded = json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _init_cache_key(params):
    client_info = params.get("clientInfo") if isinstance(params, dict) else None
    client_name = client_info.get("name") if isinstance(client_info, dict) and isinstance(client_info.get("name"), str) else ""
    capabilities = params.get("clientCapabilities") if isinstance(params, dict) and isinstance(params.get("clientCapabilities"), dict) else {}
    return _canonical_hash({"clientName": client_name, "capabilities": capabilities})


def _peer_uid(writer):
    sock = writer.get_extra_info("socket")
    if sock is None or not hasattr(socket, "SO_PEERCRED"):
        return None
    try:
        creds = sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        _, uid, _ = struct.unpack("3i", creds)
        return uid
    except OSError:
        return None


def load_daemon_config(path):
    """Load allowlisted profiles, prewarm metadata, and optional loopback WSS mux settings."""
    info = path.stat()
    if info.st_uid != os.geteuid() or not stat.S_ISREG(info.st_mode) or info.st_mode & 0o022:
        raise ValueError("ACP daemon config must be a regular file owned by the service account (no group/other write).")
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict) or not isinstance(raw.get("profiles"), list):
        raise ValueError("ACP daemon config must contain a 'profiles' list.")
    profiles = []
    profile_meta = {}
    seen = set()
    for item in raw["profiles"]:
        if not isinstance(item, dict):
            raise ValueError("Each profile entry must be an object.")
        workspace = item.get("workspace")
        command = item.get("command")
        if (not isinstance(workspace, str) or not os.path.isabs(workspace)
                or not isinstance(command, list) or not command
                or not all(isinstance(arg, str) and arg for arg in command)
                or not os.path.isabs(command[0])):
            raise ValueError("Each profile must have an absolute workspace and absolute command.")
        key = (workspace, tuple(command))
        if key not in seen:
            seen.add(key)
            profiles.append(key)
            meta = {}
            if isinstance(item.get("prewarmMcpServers"), list):
                meta["mcp_servers"] = item["prewarmMcpServers"]
            primary_sid = item.get("primarySessionId") or item.get("mainSessionId")
            if isinstance(primary_sid, str) and primary_sid:
                meta["primary_session_id"] = primary_sid
            if isinstance(item.get("hermesTalkConfig"), str) and item["hermesTalkConfig"]:
                meta["talk_config"] = item["hermesTalkConfig"]
            if isinstance(item.get("hermesScreenHome"), str) and item["hermesScreenHome"]:
                meta["screen_home"] = item["hermesScreenHome"]
            if meta:
                profile_meta[key] = meta
    ws_settings = {}
    ws_port = raw.get("wsListenPort")
    if ws_port is not None:
        if type(ws_port) is not int or not (1024 <= ws_port <= 65535):
            raise ValueError("wsListenPort must be an integer between 1024 and 65535.")
        ws_host = raw.get("wsListenHost", DEFAULT_WS_LISTEN_HOST)
        if ws_host not in ("127.0.0.1", "::1"):
            raise ValueError("wsListenHost must be a loopback address (127.0.0.1 or ::1).")
        ws_settings["listen_host"] = ws_host
        ws_settings["listen_port"] = ws_port
        if isinstance(raw.get("wsMuxUrl"), str) and raw["wsMuxUrl"]:
            ws_settings["ws_mux_url"] = raw["wsMuxUrl"]
        auth_keys = raw.get("authorizedKeysPath")
        if isinstance(auth_keys, str) and os.path.isabs(auth_keys):
            ws_settings["authorized_keys_path"] = Path(auth_keys)
    return profiles, profile_meta, ws_settings


def load_config_details(path):
    """Load owner-controlled allowlisted `(workspace, command)` profiles and optional prewarm metadata."""
    profiles, profile_meta, _ = load_daemon_config(path)
    return profiles, profile_meta


def load_config(path):
    """Load owner-controlled allowlisted `(workspace, command)` profiles."""
    profiles, _ = load_config_details(path)
    return profiles


class _ResumeInFlight:
    """Tracks streamed history, metadata, and integrity state for one resume RPC."""

    __slots__ = (
        "session_id",
        "cwd",
        "mcp_hash",
        "saw_live_update",
        "meta_lines",
        "req_cp",
        "history_lines",
        "history_bytes",
        "history_overflow",
        "history_count",
        "ambiguous_history",
        "is_client_request",
    )

    def __init__(self, session_id, cwd, mcp_hash, req_cp, *, is_client_request, ambiguous_history=False):
        self.session_id = session_id
        self.cwd = cwd
        self.mcp_hash = mcp_hash
        self.saw_live_update = False
        self.meta_lines = []
        self.req_cp = req_cp
        self.history_lines = []
        self.history_bytes = 0
        self.history_overflow = ambiguous_history
        self.history_count = 0
        self.ambiguous_history = ambiguous_history
        self.is_client_request = is_client_request


class ACPWorker:
    """One persistent ACP stdio subprocess that can be attached, detached, and parked."""

    def __init__(self, workspace, command, on_exit=None, on_client_checkpoint=None):
        self.workspace = workspace
        self.command = tuple(command)
        self.key = (workspace, self.command)
        self._on_exit = on_exit
        self._on_client_checkpoint = on_client_checkpoint
        self.process = None
        self.reader_task = None
        self.attached_writer = None
        self.attached = False
        self.unparkable = False
        self.warm_gateway = False
        self.last_used_at = time.monotonic()
        self.in_flight = {}  # id -> (method, meta)
        self._req_events = {}  # id -> asyncio.Event signaled when req finishes
        self._idle_event = asyncio.Event()
        self._idle_event.set()
        self.active_prompts = set()
        self.pending_server_requests = set()
        self._last_init_caps_hash = None
        self._init_cache = {}  # caps_hash -> result_dict
        self._last_list_sessions = []
        # cwd -> (cached_at, db_stamp, result_dict)
        self._list_cache = {}
        # (session_id, cwd, mcp_hash, rows, digest) -> (cached_at, db_stamp, session_stamp, history_lines, meta_lines, result_dict)
        self.resume_cache = {}
        self._prewarm_checked = set()  # (session_id, known_cp) already prewarmed for current DB state
        self.last_client_session_id = None
        self.prewarm_exhausted = False
        self.prewarm_exhausted_db_stamp = None
        self._closed = False

    async def start(self):
        self.process = await asyncio.create_subprocess_exec(
            *self.command,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            cwd=self.workspace,
            limit=MAX_FRAME,
        )
        self.reader_task = asyncio.create_task(self._read_loop())

    def is_alive(self):
        return (not self._closed and self.process is not None
                and self.process.returncode is None
                and self.reader_task is not None and not self.reader_task.done())

    def can_park(self):
        return (self.is_alive() and not self.unparkable
                and not self.in_flight and not self.active_prompts
                and not self.pending_server_requests)

    def can_drain_and_park(self):
        return (
            self.is_alive()
            and not self.unparkable
            and not self.active_prompts
            and not self.pending_server_requests
            and bool(self.in_flight)
            and all(method in _READ_ONLY_INFLIGHT_METHODS for method, _ in self.in_flight.values())
        )

    def _set_in_flight(self, req_id, method, meta):
        self.in_flight[req_id] = (method, meta)
        self._req_events[req_id] = asyncio.Event()
        self._idle_event.clear()

    def _register_resume_in_flight(self, req_id, session_id, cwd, mcp_hash, req_cp, *, is_client_request):
        ambiguous = False
        for inflight_method, existing_meta in self.in_flight.values():
            if (inflight_method == "_riptide/session/resume"
                    and isinstance(existing_meta, _ResumeInFlight)
                    and existing_meta.session_id == session_id):
                existing_meta.ambiguous_history = True
                existing_meta.history_overflow = True
                existing_meta.history_lines.clear()
                ambiguous = True
        meta = _ResumeInFlight(
            session_id,
            cwd,
            mcp_hash,
            req_cp,
            is_client_request=is_client_request,
            ambiguous_history=ambiguous,
        )
        self._set_in_flight(req_id, "_riptide/session/resume", meta)
        return meta

    def _pop_in_flight(self, req_id):
        entry = self.in_flight.pop(req_id, None)
        ev = self._req_events.pop(req_id, None)
        if ev is not None:
            ev.set()
        if not self.in_flight:
            self._idle_event.set()
        return entry

    async def _wait_req(self, req_id, timeout):
        ev = self._req_events.get(req_id)
        if ev is None:
            return req_id not in self.in_flight
        try:
            await asyncio.wait_for(ev.wait(), timeout=timeout)
        except TimeoutError:
            return False
        return req_id not in self.in_flight

    def invalidate_session(self, session_id):
        if not session_id:
            return
        if self._prewarm_checked:
            self._prewarm_checked = {entry for entry in self._prewarm_checked if entry[0] != session_id}
        if not self.resume_cache:
            return
        stale = [key for key in self.resume_cache if key[0] == session_id]
        for key in stale:
            self.resume_cache.pop(key, None)

    def attach(self, writer):
        self.attached_writer = writer
        self.attached = True
        self.last_used_at = time.monotonic()

    def detach(self):
        self.attached_writer = None
        self.attached = False
        self.last_used_at = time.monotonic()

    def lookup_cached_resume(self, packet):
        """Return a cached `_riptide/session/resume` response line if the session is unchanged."""
        if not self.is_alive():
            return None
        ws_name = _workspace_log_name(self.workspace)
        if any(method == "initialize" for method, _ in self.in_flight.values()):
            _log("resume_cache", ws=ws_name, hit=0, reason="init_inflight")
            return None
        params = packet.get("params")
        if not isinstance(params, dict):
            return None
        session_id = params.get("sessionId")
        cwd = params.get("cwd")
        checkpoint = params.get("checkpoint")
        if (not isinstance(session_id, str) or not isinstance(cwd, str)
                or not isinstance(checkpoint, dict)):
            _log("resume_cache", ws=ws_name, hit=0, reason="no_checkpoint")
            return None
        rows = checkpoint.get("rows")
        digest = checkpoint.get("digest")
        if type(rows) is not int or not isinstance(digest, str):
            return None
        mcp_hash = _canonical_hash(params.get("mcpServers") or [])
        cache_key = (session_id, cwd, mcp_hash, rows, digest)
        entry = self.resume_cache.get(cache_key)
        if entry is None:
            if not self.resume_cache:
                reason = "empty"
            elif any(k[0] == session_id and k[1] == cwd and k[2] == mcp_hash for k in self.resume_cache):
                reason = "checkpoint_miss"
            elif any(k[0] == session_id and k[1] == cwd for k in self.resume_cache):
                reason = "mcp_miss"
            elif any(k[0] == session_id for k in self.resume_cache):
                reason = "cwd_miss"
            else:
                reason = "session_miss"
            _log("resume_cache", ws=ws_name, hit=0, reason=reason, cached=len(self.resume_cache))
            return None
        cached_at, db_stamp, session_stamp, history_lines, meta_lines, result = entry
        if _is_active_turn_stamp(session_stamp):
            self.invalidate_session(session_id)
            _log("resume_cache", ws=ws_name, hit=0, reason="active_turn")
            return None
        if not isinstance(result, dict):
            self.resume_cache.pop(cache_key, None)
            return None
        expected_count = result.get("historyUpdateCount")
        if expected_count is not None and (type(expected_count) is not int or expected_count != len(history_lines)):
            self.invalidate_session(session_id)
            _log("resume_cache", ws=ws_name, hit=0, reason="integrity_mismatch")
            return None
        now = time.monotonic()
        if db_stamp is None and now - cached_at > RESUME_CACHE_TTL_SECONDS:
            self.resume_cache.pop(cache_key, None)
            _log("resume_cache", ws=ws_name, hit=0, reason="ttl_expired")
            return None
        db_check = "stat"
        current_db_stamp = _profile_db_stamp(self.workspace)
        if db_stamp is not None:
            if current_db_stamp != db_stamp:
                if session_stamp is not None:
                    current_session_stamp = _session_db_stamp(self.workspace, session_id)
                    if (current_session_stamp is not None
                            and not _is_active_turn_stamp(current_session_stamp)
                            and current_session_stamp == session_stamp):
                        db_check = "sqlite"
                        self.resume_cache[cache_key] = (
                            now, current_db_stamp, session_stamp, history_lines, meta_lines, result
                        )
                    else:
                        self.invalidate_session(session_id)
                        reason = "active_turn" if _is_active_turn_stamp(current_session_stamp) else "session_changed"
                        _log("resume_cache", ws=ws_name, hit=0, reason=reason)
                        return None
                else:
                    self.invalidate_session(session_id)
                    _log("resume_cache", ws=ws_name, hit=0, reason="db_mtime_changed")
                    return None
            else:
                # DB stat confirmed unchanged: refresh cached_at so parked workers never falsely
                # expire on a 2h TTL while the underlying SQLite session is identical.
                self.resume_cache[cache_key] = (
                    now, db_stamp, session_stamp, history_lines, meta_lines, result
                )
        result_cp = result.get("checkpoint")
        if (self._on_client_checkpoint is not None
                and isinstance(result_cp, dict)
                and type(result_cp.get("rows")) is int
                and isinstance(result_cp.get("digest"), str)):
            self._on_client_checkpoint(self.key, session_id, (result_cp["rows"], result_cp["digest"]))
        _log("resume_cache", ws=ws_name, hit=1, db_check=db_check,
             delta=len(history_lines) if history_lines else None)
        response_result = result if expected_count is not None else {**result, "historyUpdateCount": len(history_lines)}
        response = {"jsonrpc": "2.0", "id": packet["id"], "result": response_result}
        return [*history_lines, *meta_lines, json.dumps(response, separators=(",", ":")).encode("utf-8") + b"\n"]

    def _record_cached_meta_update(self, session_id, update_kind, line):
        """Keep the latest non-invalidating metadata update in cached resume metadata."""
        replace_kinds = {"usage_update", "config_option_update", "current_mode_update", "available_commands_update"}
        for key, entry in list(self.resume_cache.items()):
            if key[0] != session_id:
                continue
            cached_at, db_stamp, session_stamp, history_lines, meta_lines, result = entry
            updated_lines = []
            replaced = False
            for existing in meta_lines:
                try:
                    existing_pkt = json.loads(existing)
                    existing_kind = existing_pkt.get("params", {}).get("update", {}).get("sessionUpdate")
                except ValueError:
                    existing_kind = None
                if update_kind in replace_kinds and existing_kind == update_kind:
                    if not replaced:
                        updated_lines.append(line)
                        replaced = True
                else:
                    updated_lines.append(existing)
            if not replaced and len(updated_lines) < 16:
                updated_lines.append(line)
            self.resume_cache[key] = (cached_at, db_stamp, session_stamp, history_lines, updated_lines, result)

    async def forward_from_client(self, line):
        """Forward one JSON-RPC line from the attached client to the worker subprocess."""
        if not self.is_alive() or self.process.stdin is None:
            raise ConnectionError("ACP worker is not running.")
        self.last_used_at = time.monotonic()
        try:
            packet = json.loads(line)
        except ValueError:
            packet = None

        if isinstance(packet, dict):
            method = packet.get("method")
            req_id = packet.get("id")
            if isinstance(method, str) and _rpc_id(req_id):
                params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                if method == "initialize":
                    init_key = _init_cache_key(params)
                    if (init_key == self._last_init_caps_hash
                            and init_key in self._init_cache
                            and not self.in_flight):
                        _log("init_cache", ws=_workspace_log_name(self.workspace), hit=1)
                        writer = self.attached_writer
                        if writer is not None and not writer.is_closing():
                            response = {"jsonrpc": "2.0", "id": req_id, "result": self._init_cache[init_key]}
                            writer.write(json.dumps(response, separators=(",", ":")).encode("utf-8") + b"\n")
                            await writer.drain()
                        return
                    _log("init_cache", ws=_workspace_log_name(self.workspace), hit=0, inflight=len(self.in_flight))
                elif method == "session/list":
                    cursor = params.get("cursor")
                    cwd = params.get("cwd") if isinstance(params.get("cwd"), str) else self.workspace
                    if cursor is None and not any(m == "initialize" for m, _ in self.in_flight.values()):
                        cached_list = self._list_cache.get(cwd)
                        if cached_list is not None:
                            cached_at, db_stamp, list_result = cached_list
                            if (db_stamp is not None
                                    and _profile_db_stamp(self.workspace) == db_stamp):
                                self._list_cache[cwd] = (time.monotonic(), db_stamp, list_result)
                                _log("list_cache", ws=_workspace_log_name(self.workspace), hit=1)
                                writer = self.attached_writer
                                if writer is not None and not writer.is_closing():
                                    response = {"jsonrpc": "2.0", "id": req_id, "result": list_result}
                                    writer.write(json.dumps(response, separators=(",", ":")).encode("utf-8") + b"\n")
                                    await writer.drain()
                                return
                            self._list_cache.pop(cwd, None)
                elif method == "_riptide/session/resume":
                    sid = params.get("sessionId")
                    if isinstance(sid, str) and sid:
                        self.last_client_session_id = sid
                    cached_lines = self.lookup_cached_resume(packet)
                    if cached_lines is not None:
                        writer = self.attached_writer
                        if writer is not None and not writer.is_closing():
                            for out_line in cached_lines:
                                writer.write(out_line)
                            await writer.drain()
                        return
                elif method == "_riptide/session/recent":
                    if not any(m == "initialize" for m, _ in self.in_flight.values()):
                        t0 = time.monotonic()
                        recent = await asyncio.to_thread(
                            _read_recent_history_sqlite,
                            self.workspace,
                            params.get("sessionId"),
                            params.get("cwd"),
                        )
                        if recent is not None:
                            _log("recent_fast", ws=_workspace_log_name(self.workspace), hit=1,
                                 ms=round((time.monotonic() - t0) * 1000, 1),
                                 updates=len(recent["updates"]))
                            writer = self.attached_writer
                            if writer is not None and not writer.is_closing():
                                response = {"jsonrpc": "2.0", "id": req_id, "result": recent}
                                writer.write(json.dumps(response, separators=(",", ":")).encode("utf-8") + b"\n")
                                await writer.drain()
                            return
                session_id = params.get("sessionId") if isinstance(params.get("sessionId"), str) else None
                if method in _MUTATING_SESSION_METHODS:
                    self.invalidate_session(session_id)
                if method == "session/prompt" and session_id:
                    self.active_prompts.add(session_id)
                if method == "_riptide/session/resume" and session_id and isinstance(params.get("cwd"), str):
                    req_cp = None
                    raw_cp = params.get("checkpoint")
                    if (isinstance(raw_cp, dict) and type(raw_cp.get("rows")) is int
                            and isinstance(raw_cp.get("digest"), str)):
                        req_cp = (raw_cp["rows"], raw_cp["digest"])
                        if self._on_client_checkpoint is not None:
                            self._on_client_checkpoint(self.key, session_id, req_cp)
                    self._register_resume_in_flight(
                        req_id,
                        session_id,
                        params["cwd"],
                        _canonical_hash(params.get("mcpServers") or []),
                        req_cp,
                        is_client_request=True,
                    )
                else:
                    meta = None
                    if method == "initialize":
                        meta = _init_cache_key(params)
                    elif method == "session/list":
                        if params.get("cursor") is None:
                            meta = params.get("cwd") if isinstance(params.get("cwd"), str) else self.workspace
                    elif method == "session/prompt" and session_id:
                        meta = session_id
                    self._set_in_flight(req_id, method, meta)
            elif "method" not in packet and _rpc_id(req_id):
                # Client replied to a server-initiated JSON-RPC request (e.g. permission prompt).
                self.pending_server_requests.discard(req_id)

        self.process.stdin.write(line)
        await self.process.stdin.drain()

    async def _read_loop(self):
        try:
            assert self.process is not None and self.process.stdout is not None
            while line := await self.process.stdout.readline():
                out_line = self._observe_upstream(line)
                writer = self.attached_writer
                if writer is not None and not writer.is_closing():
                    try:
                        writer.write(out_line)
                        await writer.drain()
                    except (BrokenPipeError, ConnectionResetError, OSError):
                        self.attached_writer = None
        except asyncio.CancelledError:
            raise
        except Exception:
            self.unparkable = True
        finally:
            writer = self.attached_writer
            if writer is not None and not writer.is_closing():
                with suppress(Exception):
                    writer.close()
            self.attached_writer = None
            for ev in list(self._req_events.values()):
                ev.set()
            self._req_events.clear()
            self._idle_event.set()
            if self._on_exit is not None:
                self._on_exit(self)

    def _observe_upstream(self, line):
        try:
            packet = json.loads(line)
        except ValueError:
            return line
        if not isinstance(packet, dict):
            return line
        method = packet.get("method")
        req_id = packet.get("id")

        if method == "_riptide/session/history":
            params = packet.get("params")
            if isinstance(params, dict):
                session_id = params.get("sessionId")
                if isinstance(session_id, str):
                    matches = [
                        meta for inflight_method, meta in self.in_flight.values()
                        if inflight_method == "_riptide/session/resume"
                        and isinstance(meta, _ResumeInFlight)
                        and meta.session_id == session_id
                    ]
                    if len(matches) > 1:
                        for meta in matches:
                            meta.ambiguous_history = True
                            meta.history_overflow = True
                            meta.history_lines.clear()
                    for meta in matches:
                        meta.history_count += 1
                        if meta.req_cp is None or meta.history_overflow or meta.ambiguous_history:
                            continue
                        if (len(meta.history_lines) < MAX_CACHED_DELTA_LINES
                                and meta.history_bytes + len(line) <= MAX_CACHED_DELTA_BYTES):
                            meta.history_lines.append(line)
                            meta.history_bytes += len(line)
                        else:
                            meta.history_overflow = True
                            meta.history_lines.clear()
            return line

        if method == "session/update":
            params = packet.get("params")
            if isinstance(params, dict):
                session_id = params.get("sessionId")
                update = params.get("update")
                update_kind = update.get("sessionUpdate") if isinstance(update, dict) else None
                if isinstance(session_id, str):
                    active_resumes = [
                        meta for inflight_method, meta in self.in_flight.values()
                        if inflight_method == "_riptide/session/resume"
                        and isinstance(meta, _ResumeInFlight)
                        and meta.session_id == session_id
                    ]
                    if active_resumes and update_kind in _RESUME_METADATA_UPDATES:
                        # Never cache a resume response when an active turn is in progress:
                        # reconnecting clients must hit Hermes live to receive fresh turn status,
                        # turnStartedAt, and in-flight assistant progress.
                        turn_working = (
                            update_kind == "session_info_update"
                            and isinstance(update.get("_meta"), dict)
                            and update["_meta"].get("app.riptide.turnWorking") is True
                        )
                        if turn_working:
                            self.invalidate_session(session_id)
                            for meta in active_resumes:
                                meta.saw_live_update = True
                        else:
                            for meta in active_resumes:
                                if len(meta.meta_lines) < 16:
                                    meta.meta_lines.append(line)
                    elif _is_non_invalidating_update(update):
                        if update_kind in {"usage_update", "config_option_update", "current_mode_update"}:
                            self._record_cached_meta_update(session_id, update_kind, line)
                    else:
                        self.invalidate_session(session_id)
                        for meta in active_resumes:
                            meta.saw_live_update = True
            return line

        if isinstance(method, str) and _rpc_id(req_id):
            # Server-initiated request (such as session/request_permission).
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            session_id = params.get("sessionId") if isinstance(params.get("sessionId"), str) else None
            self.invalidate_session(session_id)
            if self.attached:
                self.pending_server_requests.add(req_id)
            else:
                # No client can answer a permission request received while parked; retire worker.
                self.unparkable = True
                if self.process is not None and self.process.returncode is None:
                    with suppress(ProcessLookupError):
                        self.process.terminate()
            return line

        if "method" not in packet and _rpc_id(req_id) and req_id in self.in_flight:
            inflight_method, meta = self._pop_in_flight(req_id)
            if inflight_method == "initialize":
                result = packet.get("result")
                if isinstance(result, dict) and isinstance(meta, str):
                    self._last_init_caps_hash = meta
                    self._init_cache[meta] = result
            elif inflight_method == "session/prompt" and isinstance(meta, str):
                self.active_prompts.discard(meta)
            elif inflight_method == "_riptide/session/resume" and isinstance(meta, _ResumeInFlight):
                result = packet.get("result")
                out_line = line
                if isinstance(result, dict):
                    raw_upstream_count = result.get("historyUpdateCount")
                    if raw_upstream_count is not None:
                        if not meta.ambiguous_history and (
                            type(raw_upstream_count) is not int
                            or raw_upstream_count < 0
                            or raw_upstream_count != meta.history_count
                        ):
                            _log(
                                "resume_integrity_error",
                                ws=_workspace_log_name(self.workspace),
                                expected=raw_upstream_count,
                                observed=meta.history_count,
                            )
                            self.invalidate_session(meta.session_id)
                            self.unparkable = True
                            return json.dumps({
                                "jsonrpc": "2.0",
                                "id": req_id,
                                "error": {
                                    "code": -32000,
                                    "message": "History replay was incomplete; reconnect to reload.",
                                },
                            }, separators=(",", ":")).encode("utf-8") + b"\n"
                    elif not meta.ambiguous_history:
                        result = {**result, "historyUpdateCount": meta.history_count}
                        out_line = json.dumps({**packet, "result": result}, separators=(",", ":")).encode("utf-8") + b"\n"
                if (isinstance(result, dict)
                        and not meta.saw_live_update
                        and not meta.ambiguous_history
                        and not self.pending_server_requests):
                    self.warm_gateway = True
                    checkpoint = result.get("checkpoint")
                    if (isinstance(checkpoint, dict) and type(checkpoint.get("rows")) is int
                            and checkpoint["rows"] >= 0
                            and isinstance(checkpoint.get("digest"), str)):
                        new_cp = (checkpoint["rows"], checkpoint["digest"])
                        self.invalidate_session(meta.session_id)
                        now = time.monotonic()
                        db_stamp = _profile_db_stamp(self.workspace)
                        session_stamp = _session_db_stamp(self.workspace, meta.session_id)
                        if not _is_active_turn_stamp(session_stamp):
                            exact_result = {**result, "reuseHistory": True, "historyUpdateCount": 0}
                            exact_key = (meta.session_id, meta.cwd, meta.mcp_hash, new_cp[0], new_cp[1])
                            self.resume_cache[exact_key] = (
                                now, db_stamp, session_stamp, [], list(meta.meta_lines), exact_result
                            )
                            # Also cache the client's prior checkpoint -> new checkpoint delta so
                            # reconnecting after a background reply hits daemon memory in <1ms!
                            if (meta.req_cp is not None
                                    and meta.req_cp != new_cp
                                    and not meta.history_overflow
                                    and len(meta.history_lines) == meta.history_count):
                                delta_result = {**result, "historyUpdateCount": len(meta.history_lines)}
                                delta_key = (meta.session_id, meta.cwd, meta.mcp_hash, meta.req_cp[0], meta.req_cp[1])
                                self.resume_cache[delta_key] = (
                                    now, db_stamp, session_stamp, list(meta.history_lines), list(meta.meta_lines), delta_result
                                )
                            self._prewarm_checked.add((meta.session_id, meta.req_cp))
                            self._prewarm_checked.add((meta.session_id, new_cp))
                            self.prewarm_exhausted = False
                            self.prewarm_exhausted_db_stamp = None
                        if meta.is_client_request and self._on_client_checkpoint is not None:
                            self._on_client_checkpoint(self.key, meta.session_id, new_cp)
                else:
                    self.invalidate_session(meta.session_id)
                return out_line
            elif inflight_method == "session/list" and isinstance(packet.get("result"), dict):
                self.warm_gateway = True
                result = packet["result"]
                sessions = result.get("sessions")
                if isinstance(sessions, list):
                    self._last_list_sessions = sessions
                if isinstance(meta, str) and meta:
                    db_stamp = _profile_db_stamp(self.workspace)
                    if db_stamp is not None:
                        self._list_cache[meta] = (time.monotonic(), db_stamp, result)
        return line

    async def close(self):
        if self._closed:
            return
        self._closed = True
        self.attached_writer = None
        self.attached = False
        self._idle_event.set()
        if self.reader_task is not None:
            self.reader_task.cancel()
            with suppress(asyncio.CancelledError, Exception):
                await self.reader_task
            self.reader_task = None
        if self.process is not None:
            if self.process.stdin is not None:
                with suppress(Exception):
                    self.process.stdin.close()
            if self.process.returncode is None:
                with suppress(ProcessLookupError):
                    self.process.terminate()
                try:
                    await asyncio.wait_for(self.process.wait(), timeout=2.0)
                except TimeoutError:
                    with suppress(ProcessLookupError):
                        self.process.kill()
                    with suppress(Exception):
                        await self.process.wait()


class ACPDaemon:
    """Manages warm standby and parked ACP workers across all configured profiles."""

    def __init__(self, socket_path, profiles=None, *, enforce_allowlist=False,
                 replenish_delay=REPLENISH_DELAY_SECONDS, audio_probe_fn=None, profile_meta=None,
                 ws_listen_host=DEFAULT_WS_LISTEN_HOST, ws_listen_port=None,
                 ws_mux_url=None, authorized_keys_path=None):
        self.socket_path = Path(socket_path)
        self.profiles = list(profiles or [])
        self.profile_meta = dict(profile_meta or {})
        self.allowlist = set(self.profiles) if enforce_allowlist else None
        self.replenish_delay = replenish_delay
        self._audio_probe_fn = audio_probe_fn
        self._audio_caps_cache = {}  # (talk_config, screen_home, command) -> (dictation, call)
        self.ws_listen_host = ws_listen_host
        self.ws_listen_port = ws_listen_port
        self.ws_mux_url = ws_mux_url
        self.authorized_keys_path = Path(authorized_keys_path) if authorized_keys_path else DEFAULT_AUTHORIZED_KEYS
        self.pool = {}  # key -> ACPWorker (one warm/parked worker per profile)
        self._active = set()
        self._owners = {}  # (key, owner_key) -> (worker, writer, task, released_event)
        self._draining = {}  # key -> set[ACPWorker] finishing read-only RPCs before parking
        self._drain_tasks = set()
        self._replenish_tasks = {}
        self._prewarm_retry_tasks = {}
        self._prewarming = {}  # key -> (worker, done_event) currently checked out for prewarm_retry
        self._preferred_sessions = {}  # key -> last client-resumed session_id
        self._client_checkpoints = {}  # (key, session_id) -> (rows, digest) last known client checkpoint
        self._replenish_sem = asyncio.Semaphore(REPLENISH_CONCURRENCY)
        self._server = None
        self._ws_server = None
        self._ws_tasks = set()
        self._sweeper_task = None
        self._stopping = False

    def _allowed(self, key):
        workspace, command = key
        if (not isinstance(workspace, str) or not os.path.isabs(workspace)
                or not os.path.isdir(workspace)
                or not command or not all(isinstance(arg, str) and arg for arg in command)
                or not os.path.isabs(command[0])):
            return False
        if self.allowlist is not None:
            return key in self.allowlist
        return True

    def _on_worker_exit(self, worker):
        if self.pool.get(worker.key) is worker:
            self.pool.pop(worker.key, None)
            if not self._stopping and (self.allowlist is None or worker.key in self.allowlist):
                self._schedule_replenish(worker.key, delay=self.replenish_delay)

    def _schedule_replenish(self, key, delay=None):
        if self._stopping:
            return
        existing = self._replenish_tasks.get(key)
        if existing is not None and not existing.done():
            return
        wait = self.replenish_delay if delay is None else delay
        self._replenish_tasks[key] = asyncio.create_task(self._replenish(key, wait))

    def _record_client_checkpoint(self, key, session_id, checkpoint):
        if not isinstance(session_id, str) or not session_id:
            return
        if (isinstance(checkpoint, tuple) and len(checkpoint) == 2
                and type(checkpoint[0]) is int and isinstance(checkpoint[1], str)):
            self._client_checkpoints[(key, session_id)] = checkpoint

    def _has_active_connect_inflight(self):
        return any(
            method in ("initialize", "_riptide/session/resume", "session/list")
            for worker in self._active
            for method, _ in worker.in_flight.values()
        )

    def _target_prewarm_sids(self, worker):
        meta = self.profile_meta.get(worker.key) or {}
        ws_real = os.path.realpath(worker.workspace)
        first_listed_sid = None
        for sess in worker._last_list_sessions:
            if not isinstance(sess, dict) or not isinstance(sess.get("sessionId"), str):
                continue
            sess_cwd = sess.get("cwd")
            if sess_cwd is None or sess_cwd == worker.workspace or os.path.realpath(sess_cwd) == ws_real:
                first_listed_sid = sess["sessionId"]
                break

        target_sids = []
        for candidate in (
            self._preferred_sessions.get(worker.key),
            meta.get("primary_session_id"),
            first_listed_sid,
        ):
            if isinstance(candidate, str) and candidate and candidate not in target_sids:
                target_sids.append(candidate)
            if len(target_sids) >= 2:
                break
        return target_sids

    def _needs_prewarm(self, worker):
        meta = self.profile_meta.get(worker.key) or {}
        mcp_servers = meta.get("mcp_servers")
        if not isinstance(mcp_servers, list):
            return False
        if not worker.resume_cache:
            return True
        target_sids = self._target_prewarm_sids(worker)
        if not target_sids:
            return False
        mcp_hash = _canonical_hash(mcp_servers)
        primary_sid = target_sids[0]
        if not any(k[0] == primary_sid and k[1] == worker.workspace and k[2] == mcp_hash for k in worker.resume_cache):
            return True
        known_cp = self._client_checkpoints.get((worker.key, primary_sid))
        if (known_cp is not None
                and (primary_sid, known_cp) not in worker._prewarm_checked
                and (primary_sid, worker.workspace, mcp_hash, known_cp[0], known_cp[1]) not in worker.resume_cache):
            return True
        return False

    def _exhaustion_stamp(self, worker):
        target_sids = self._target_prewarm_sids(worker)
        if target_sids:
            sess_stamp = _session_db_stamp(worker.workspace, target_sids[0])
            if sess_stamp is not None:
                return ("session", target_sids[0], sess_stamp)
        return ("profile", _profile_db_stamp(worker.workspace))

    async def _prewarm_resume(self, worker):
        """Warm the primary (and most recent, if distinct) session resume cache on an initialized worker."""
        if not worker.is_alive() or worker.process.stdin is None or self._stopping:
            return
        meta = self.profile_meta.get(worker.key) or {}
        mcp_servers = meta.get("mcp_servers")
        init_result = worker._init_cache.get(worker._last_init_caps_hash) or {}
        fast_resume_ok = (
            init_result.get("agentCapabilities", {}).get("_meta", {}).get("app.riptide.fastResume") == 1
        )
        if not (isinstance(mcp_servers, list) and fast_resume_ok):
            return
        target_sids = self._target_prewarm_sids(worker)
        if not target_sids:
            return

        mcp_hash = _canonical_hash(mcp_servers)
        warmed_any = False
        for idx, sid in enumerate(target_sids):
            if not worker.is_alive() or worker.process.stdin is None or self._stopping:
                break
            known_cp = self._client_checkpoints.get((worker.key, sid))
            has_any = any(k[0] == sid and k[1] == worker.workspace and k[2] == mcp_hash for k in worker.resume_cache)
            needs_delta = (
                known_cp is not None
                and (sid, known_cp) not in worker._prewarm_checked
                and (sid, worker.workspace, mcp_hash, known_cp[0], known_cp[1]) not in worker.resume_cache
            )
            if has_any and not needs_delta:
                continue
            # Never waste a multi-second resume RPC while SQLite already reports an active turn lease.
            if await asyncio.to_thread(_has_active_turn_lease, worker.workspace, sid):
                if idx == 0:
                    break
                continue
            req_id = f"__daemon_prewarm_resume_{idx}__"
            params = {
                "sessionId": sid,
                "cwd": worker.workspace,
                "mcpServers": mcp_servers,
            }
            if known_cp is not None:
                params["checkpoint"] = {"rows": known_cp[0], "digest": known_cp[1]}
            resume_req = json.dumps({
                "jsonrpc": "2.0", "id": req_id, "method": "_riptide/session/resume",
                "params": params,
            }, separators=(",", ":")).encode("utf-8") + b"\n"
            worker._register_resume_in_flight(
                req_id,
                sid,
                worker.workspace,
                mcp_hash,
                known_cp,
                is_client_request=False,
            )
            worker.process.stdin.write(resume_req)
            await worker.process.stdin.drain()
            completed = await worker._wait_req(req_id, PREWARM_RESUME_TIMEOUT_SECONDS)
            if not completed:
                # Timed-out resume RPC may still be streaming `_riptide/session/history` lines
                # upstream; retire the worker instead of parking it where stray frames could
                # interleave with a future client's resume.
                worker.unparkable = True
                worker._pop_in_flight(req_id)
                break
            worker._pop_in_flight(req_id)
            if any(k[0] == sid and k[1] == worker.workspace and k[2] == mcp_hash for k in worker.resume_cache):
                warmed_any = True
            else:
                # Stop warming additional sessions on this worker if the first one failed or timed out.
                break
        # Let trailing _after_attach metadata (e.g. usage_update) settle into cache.
        if warmed_any and worker.is_alive() and not worker.unparkable and not self._stopping:
            await asyncio.sleep(0.1)

    async def _prewarm_gateway(self, worker):
        """Warm initialize, session/list, and (when configured) the main session resume cache."""
        if not worker.is_alive() or worker.process.stdin is None:
            return
        try:
            init_params = {
                "protocolVersion": 1,
                "clientCapabilities": _PREWARM_CLIENT_CAPABILITIES,
                # Match Riptide's ACP clientInfo.name so Hermes enables Riptide session
                # notifications (turnWorking, turnStartedAt, steerAdmissionId, compaction)
                # even when a reconnecting client hits the daemon's initialize cache.
                "clientInfo": {"name": "riptide", "version": "1"},
            }
            init_caps_hash = _init_cache_key(init_params)
            init_req = json.dumps({
                "jsonrpc": "2.0", "id": "__daemon_prewarm_init__", "method": "initialize",
                "params": init_params,
            }, separators=(",", ":")).encode("utf-8") + b"\n"
            worker._set_in_flight("__daemon_prewarm_init__", "initialize", init_caps_hash)
            worker.process.stdin.write(init_req)
            await worker.process.stdin.drain()
            if not await worker._wait_req("__daemon_prewarm_init__", PREWARM_INIT_TIMEOUT_SECONDS):
                worker.unparkable = True
                worker._pop_in_flight("__daemon_prewarm_init__")
                return
            worker._pop_in_flight("__daemon_prewarm_init__")
            if not worker.is_alive() or worker.unparkable or self._stopping:
                return
            list_req = json.dumps({
                "jsonrpc": "2.0", "id": "__daemon_prewarm_list__", "method": "session/list",
                "params": {"cwd": worker.workspace},
            }, separators=(",", ":")).encode("utf-8") + b"\n"
            worker._set_in_flight("__daemon_prewarm_list__", "session/list", worker.workspace)
            worker.process.stdin.write(list_req)
            await worker.process.stdin.drain()
            if not await worker._wait_req("__daemon_prewarm_list__", PREWARM_LIST_TIMEOUT_SECONDS):
                worker.unparkable = True
                worker._pop_in_flight("__daemon_prewarm_list__")
                return
            worker._pop_in_flight("__daemon_prewarm_list__")
            if not worker.is_alive() or worker.unparkable or self._stopping:
                return
            await self._prewarm_resume(worker)
        except Exception:
            worker.unparkable = True
            for req_id in list(worker.in_flight):
                if isinstance(req_id, str) and req_id.startswith("__daemon_prewarm_"):
                    worker._pop_in_flight(req_id)

    def _schedule_prewarm_retry(self, key, worker):
        if self._stopping or not isinstance((self.profile_meta.get(key) or {}).get("mcp_servers"), list):
            return
        if worker.prewarm_exhausted:
            current_stamp = self._exhaustion_stamp(worker)
            if current_stamp == worker.prewarm_exhausted_db_stamp:
                return
            worker.prewarm_exhausted = False
            worker.prewarm_exhausted_db_stamp = None
        existing = self._prewarm_retry_tasks.get(key)
        if existing is not None and not existing.done():
            return
        self._prewarm_retry_tasks[key] = asyncio.create_task(self._retry_prewarm_resume(key, worker))

    async def _retry_prewarm_resume(self, key, worker):
        try:
            attempt = 0
            waited_for_active_turn = False
            while attempt < len(PREWARM_RETRY_DELAYS):
                if (self._stopping or self.pool.get(key) is not worker
                        or worker.attached or not worker.can_park() or not self._needs_prewarm(worker)):
                    return
                target_sids = self._target_prewarm_sids(worker)
                primary_sid = target_sids[0] if target_sids else None
                # While a live turn lease is active in SQLite, keep the warm worker in `self.pool`
                # and poll SQLite cheaply (~0.3ms) instead of popping the worker or burning 3s RPCs.
                if primary_sid and await asyncio.to_thread(_has_active_turn_lease, worker.workspace, primary_sid):
                    waited_for_active_turn = True
                    await asyncio.sleep(PREWARM_ACTIVE_TURN_POLL_SECONDS)
                    continue
                if waited_for_active_turn:
                    waited_for_active_turn = False
                    # Turn just completed — prewarm immediately so tapping the push notification hits cache!
                    delay = 0.0
                else:
                    delay = PREWARM_RETRY_DELAYS[attempt]
                attempt += 1
                if delay > 0:
                    await asyncio.sleep(delay)
                async with self._replenish_sem:
                    if (self._stopping or self.pool.get(key) is not worker
                            or worker.attached or not worker.can_park() or not self._needs_prewarm(worker)):
                        return
                    target_sids = self._target_prewarm_sids(worker)
                    primary_sid = target_sids[0] if target_sids else None
                    if primary_sid and await asyncio.to_thread(_has_active_turn_lease, worker.workspace, primary_sid):
                        attempt -= 1
                        waited_for_active_turn = True
                        continue
                    # Temporarily pop from pool while warming, but expose via `_prewarming` so
                    # an arriving client waits briefly instead of spawning a 15s cold boot.
                    self.pool.pop(key, None)
                    done_event = asyncio.Event()
                    self._prewarming[key] = (worker, done_event)
                    t0 = time.monotonic()
                    try:
                        if not worker._init_cache:
                            await self._prewarm_gateway(worker)
                        else:
                            if not worker._last_list_sessions:
                                list_req = json.dumps({
                                    "jsonrpc": "2.0", "id": "__daemon_prewarm_list__", "method": "session/list",
                                    "params": {"cwd": worker.workspace},
                                }, separators=(",", ":")).encode("utf-8") + b"\n"
                                worker._set_in_flight("__daemon_prewarm_list__", "session/list", worker.workspace)
                                worker.process.stdin.write(list_req)
                                await worker.process.stdin.drain()
                                if not await worker._wait_req("__daemon_prewarm_list__", PREWARM_LIST_TIMEOUT_SECONDS):
                                    worker.unparkable = True
                                worker._pop_in_flight("__daemon_prewarm_list__")
                            if not worker.unparkable:
                                await self._prewarm_resume(worker)
                        elapsed_ms = int((time.monotonic() - t0) * 1000)
                        if not self._stopping and worker.can_park():
                            await self._park_worker(worker)
                            ready = not self._needs_prewarm(worker)
                            _log("prewarm_retry", ws=_workspace_log_name(worker.workspace), attempt=attempt,
                                 status="ready" if ready else "incomplete",
                                 ms=elapsed_ms, cached_resumes=len(worker.resume_cache))
                            if ready:
                                return
                        else:
                            await worker.close()
                            if not self._stopping and key not in self.pool and (self.allowlist is None or key in self.allowlist):
                                self._schedule_replenish(key, delay=min(self.replenish_delay, UNPARKABLE_REPLENISH_DELAY_SECONDS))
                            return
                    except BaseException:
                        await worker.close()
                        raise
                    finally:
                        if self._prewarming.get(key) == (worker, done_event):
                            self._prewarming.pop(key, None)
                        done_event.set()
            if not self._stopping and self._needs_prewarm(worker):
                worker.prewarm_exhausted = True
                worker.prewarm_exhausted_db_stamp = self._exhaustion_stamp(worker)
                _log("prewarm_exhausted", ws=_workspace_log_name(worker.workspace))
        except asyncio.CancelledError:
            raise
        except Exception:
            pass
        finally:
            self._prewarm_retry_tasks.pop(key, None)

    async def _replenish(self, key, delay):
        try:
            if delay > 0:
                await asyncio.sleep(delay)
            # When using normal post-attach replenish delays, yield briefly if any live client
            # is still mid-handshake so spawning Python/Hermes standbys never starves reconnect CPU.
            if delay >= 1.0:
                yield_deadline = time.monotonic() + REPLENISH_CONNECT_YIELD_MAX_SECONDS
                while (not self._stopping and key not in self.pool
                       and self._has_active_connect_inflight()
                       and time.monotonic() < yield_deadline):
                    await asyncio.sleep(0.2)
            # Limit concurrent standby spawns so replenishing never saturates VPS CPU.
            async with self._replenish_sem:
                if self._stopping or key in self.pool:
                    return
                workspace, command = key
                if not os.path.isdir(workspace):
                    return
                t0 = time.monotonic()
                worker = ACPWorker(
                    workspace,
                    command,
                    on_exit=self._on_worker_exit,
                    on_client_checkpoint=self._record_client_checkpoint,
                )
                try:
                    await worker.start()
                    await self._prewarm_gateway(worker)
                except BaseException:
                    await worker.close()
                    raise
                elapsed_ms = int((time.monotonic() - t0) * 1000)
                if self._stopping or key in self.pool or not worker.can_park():
                    reason = (
                        "stopping" if self._stopping
                        else "pool_filled" if key in self.pool
                        else "dead" if not worker.is_alive()
                        else "unparkable"
                    )
                    _log("replenish", ws=_workspace_log_name(workspace), status="discarded", reason=reason, ms=elapsed_ms)
                    await worker.close()
                    return
                self.pool[key] = worker
                _log("replenish", ws=_workspace_log_name(workspace), status="ready", ms=elapsed_ms,
                     warm_gw=int(worker.warm_gateway), cached_resumes=len(worker.resume_cache))
                if self._needs_prewarm(worker):
                    self._schedule_prewarm_retry(key, worker)
        except asyncio.CancelledError:
            raise
        except Exception:
            pass
        finally:
            self._replenish_tasks.pop(key, None)

    def _claim_draining_worker(self, key):
        candidates = self._draining.get(key)
        if not candidates:
            return None
        for worker in list(candidates):
            if worker.can_park():
                candidates.discard(worker)
                if not candidates:
                    self._draining.pop(key, None)
                return worker
        return None

    async def acquire(self, key, *, owner_key=None):
        worker = self.pool.pop(key, None)
        if worker is not None and worker.is_alive():
            self._active.add(worker)
            # Replenish a fresh warm standby after a short grace period so we don't compete
            # with the active connection's immediate initialize/resume burst.
            self._schedule_replenish(key, delay=self.replenish_delay)
            _log("attach", ws=_workspace_log_name(key[0]), warm=1, warm_gw=int(worker.warm_gateway),
                 cached_resumes=len(worker.resume_cache), pool=len(self.pool), active=len(self._active))
            return worker, True
        if worker is not None:
            asyncio.create_task(worker.close())

        # If this exact same device key still holds an idle/draining channel for this profile
        # (e.g., an open-before-close race on the same mux or a half-open cellular/Wi-Fi socket
        # waiting for its ping timeout), supersede it cleanly so we reuse its warm, cached worker
        # in <2ms instead of paying a 5-10s cold boot.
        if isinstance(owner_key, str) and owner_key:
            owner_entry = self._owners.get((key, owner_key))
            if owner_entry is not None:
                old_worker, old_writer, old_task, released_event = owner_entry
                if old_worker.can_park() or old_worker.can_drain_and_park():
                    with suppress(Exception):
                        old_writer.close()
                    if old_task is not None and not old_task.done() and old_task is not asyncio.current_task():
                        old_task.cancel()
                    with suppress(TimeoutError):
                        await asyncio.wait_for(released_event.wait(), timeout=SUPERSEDE_WAIT_TIMEOUT_SECONDS)
                    reclaimed = self.pool.pop(key, None)
                    if reclaimed is not None and reclaimed.is_alive():
                        self._active.add(reclaimed)
                        self._schedule_replenish(key, delay=self.replenish_delay)
                        _log("attach", ws=_workspace_log_name(key[0]), warm=1, source="superseded",
                             warm_gw=int(reclaimed.warm_gateway), cached_resumes=len(reclaimed.resume_cache),
                             pool=len(self.pool), active=len(self._active))
                        return reclaimed, True
                    if reclaimed is not None:
                        asyncio.create_task(reclaimed.close())

        # If a worker for this profile is draining a short read-only RPC (e.g. a cancelled
        # reconnect race or fast app switch), wait briefly (~400ms) rather than paying a
        # ~4.8s cold boot.
        draining = self._draining.get(key)
        if draining:
            candidate = self._claim_draining_worker(key)
            if candidate is None:
                waiters = [w for w in list(draining) if w.is_alive()]
                if waiters:
                    wait_tasks = [asyncio.create_task(w._idle_event.wait()) for w in waiters]
                    try:
                        await asyncio.wait(wait_tasks, timeout=0.4, return_when=asyncio.FIRST_COMPLETED)
                    finally:
                        for t in wait_tasks:
                            t.cancel()
                        await asyncio.gather(*wait_tasks, return_exceptions=True)
                    candidate = self._claim_draining_worker(key)
            if candidate is None:
                pooled = self.pool.pop(key, None)
                if pooled is not None and pooled.is_alive():
                    candidate = pooled
                elif pooled is not None:
                    asyncio.create_task(pooled.close())
            if candidate is not None:
                self._active.add(candidate)
                self._schedule_replenish(key, delay=self.replenish_delay)
                _log("attach", ws=_workspace_log_name(key[0]), warm=1, source="drained",
                     warm_gw=int(candidate.warm_gateway), cached_resumes=len(candidate.resume_cache),
                     pool=len(self.pool), active=len(self._active))
                return candidate, True

        # If `prewarm_retry` temporarily checked out this profile's warm worker, wait briefly
        # for it to finish and re-park instead of spawning a 12-20s cold Python process!
        prewarm_entry = self._prewarming.get(key)
        if prewarm_entry is not None:
            _, done_event = prewarm_entry
            with suppress(TimeoutError):
                await asyncio.wait_for(done_event.wait(), timeout=PREWARM_CLAIM_WAIT_SECONDS)
            reclaimed = self.pool.pop(key, None)
            if reclaimed is not None and reclaimed.is_alive():
                self._active.add(reclaimed)
                self._schedule_replenish(key, delay=self.replenish_delay)
                _log("attach", ws=_workspace_log_name(key[0]), warm=1, source="prewarmed",
                     warm_gw=int(reclaimed.warm_gateway), cached_resumes=len(reclaimed.resume_cache),
                     pool=len(self.pool), active=len(self._active))
                return reclaimed, True
            if reclaimed is not None:
                asyncio.create_task(reclaimed.close())

        workspace, command = key
        fresh = ACPWorker(
            workspace,
            command,
            on_exit=self._on_worker_exit,
            on_client_checkpoint=self._record_client_checkpoint,
        )
        await fresh.start()
        self._active.add(fresh)
        self._schedule_replenish(key, delay=self.replenish_delay)
        _log("attach", ws=_workspace_log_name(workspace), warm=0, pool=len(self.pool), active=len(self._active))
        return fresh, False

    async def _park_worker(self, worker):
        existing = self.pool.get(worker.key)
        if existing is not None and existing is not worker:
            # Prefer keeping the worker with a warm resume cache (then warm gateway) so an
            # uncached active worker never evicts an already-cached standby worker.
            worker_rank = (bool(worker.resume_cache), worker.warm_gateway)
            existing_rank = (bool(existing.resume_cache), existing.warm_gateway)
            if worker_rank >= existing_rank:
                self.pool[worker.key] = worker
                await existing.close()
            else:
                await worker.close()
        else:
            self.pool[worker.key] = worker

    async def _drain_and_park(self, worker):
        t0 = time.monotonic()
        key = worker.key
        ws_name = _workspace_log_name(worker.workspace)
        try:
            try:
                await asyncio.wait_for(worker._idle_event.wait(), timeout=DRAIN_PARK_TIMEOUT_SECONDS)
            except TimeoutError:
                pass
            # If acquire() already claimed this worker, do nothing.
            draining = self._draining.get(key)
            if draining is None or worker not in draining:
                return
            draining.discard(worker)
            if not draining:
                self._draining.pop(key, None)
            elapsed_ms = int((time.monotonic() - t0) * 1000)
            if not self._stopping and worker.can_park():
                await self._park_worker(worker)
                _log("drain_done", ws=ws_name, action="park", ms=elapsed_ms,
                     cached_resumes=len(worker.resume_cache))
            else:
                _log("drain_done", ws=ws_name, action="close", ms=elapsed_ms,
                     inflight=len(worker.in_flight))
                await worker.close()
                if not self._stopping and key not in self.pool and (self.allowlist is None or key in self.allowlist):
                    self._schedule_replenish(key, delay=min(self.replenish_delay, UNPARKABLE_REPLENISH_DELAY_SECONDS))
        except asyncio.CancelledError:
            draining = self._draining.get(key)
            if draining is not None:
                draining.discard(worker)
                if not draining:
                    self._draining.pop(key, None)
            raise

    async def release(self, worker):
        self._active.discard(worker)
        worker.detach()
        if worker.last_client_session_id:
            self._preferred_sessions[worker.key] = worker.last_client_session_id
        ws_name = _workspace_log_name(worker.workspace)
        if self._stopping:
            await worker.close()
            return
        if worker.can_park():
            await self._park_worker(worker)
            parked = self.pool.get(worker.key)
            _log("release", ws=ws_name, action="park", cached_resumes=len(parked.resume_cache) if parked else 0,
                 pool=len(self.pool))
            if parked is not None and self._needs_prewarm(parked):
                self._schedule_prewarm_retry(worker.key, parked)
            return
        if worker.can_drain_and_park():
            methods = ",".join(sorted({m for m, _ in worker.in_flight.values()}))
            self._draining.setdefault(worker.key, set()).add(worker)
            task = asyncio.create_task(self._drain_and_park(worker))
            self._drain_tasks.add(task)
            task.add_done_callback(self._drain_tasks.discard)
            _log("release", ws=ws_name, action="drain", inflight=methods, pool=len(self.pool))
            if worker.key not in self.pool and (self.allowlist is None or worker.key in self.allowlist):
                self._schedule_replenish(worker.key, delay=min(self.replenish_delay, UNPARKABLE_REPLENISH_DELAY_SECONDS))
            return
        reason = (
            "dead" if not worker.is_alive()
            else "unparkable" if worker.unparkable
            else "active_prompt" if worker.active_prompts
            else "pending_server_req" if worker.pending_server_requests
            else "mutating_inflight"
        )
        _log("release", ws=ws_name, action="close", reason=reason, inflight=len(worker.in_flight))
        await worker.close()
        if not self._stopping and (self.allowlist is None or worker.key in self.allowlist):
            self._schedule_replenish(worker.key, delay=min(self.replenish_delay, UNPARKABLE_REPLENISH_DELAY_SECONDS))

    async def _resolve_audio_capabilities(self, talk_config, screen_home, command):
        if not talk_config:
            return None
        cache_key = (talk_config, screen_home, tuple(command))
        if cache_key in self._audio_caps_cache:
            return self._audio_caps_cache[cache_key]
        try:
            if self._audio_probe_fn is not None:
                result = await asyncio.to_thread(self._audio_probe_fn, talk_config, screen_home, list(command))
            else:
                from ssh_acp import antigravity_audio_capabilities, antigravity_gateway
                def _probe():
                    route = antigravity_gateway(
                        Path(talk_config),
                        Path(screen_home) if screen_home else None,
                        list(command),
                    )
                    return antigravity_audio_capabilities(route)
                result = await asyncio.to_thread(_probe)
        except Exception:
            return None
        self._audio_caps_cache[cache_key] = result
        return result

    async def _handle_client(self, reader, writer):
        worker = None
        owner_slot = None
        owner_entry = None
        released_event = asyncio.Event()
        try:
            uid = _peer_uid(writer)
            if uid is not None and uid != os.geteuid():
                return
            header_line = await asyncio.wait_for(reader.readline(), timeout=5.0)
            if not header_line:
                return
            header = json.loads(header_line)
            if not isinstance(header, dict):
                return
            op = header.get("operation", "attach")
            if op == "health":
                reply = {
                    "ok": True,
                    "warmProfiles": len(self.pool),
                    "activeClients": len(self._active),
                }
                if self._ws_server is not None:
                    reply["wsMux"] = {
                        "listening": True,
                        "url": self.ws_mux_url,
                        "port": self.ws_listen_port,
                        "clients": len(self._ws_tasks),
                    }
                writer.write(json.dumps(reply, separators=(",", ":")).encode("utf-8") + b"\n")
                await writer.drain()
                return
            if op != "attach":
                writer.write(json.dumps({"ok": False, "error": "unsupported_operation"}).encode("utf-8") + b"\n")
                await writer.drain()
                return
            workspace = header.get("workspace")
            command = header.get("command")
            owner_key = header.get("ownerKey")
            if not isinstance(owner_key, str) or not owner_key or len(owner_key) > 128:
                owner_key = None
            if not isinstance(workspace, str) or not isinstance(command, list):
                writer.write(json.dumps({"ok": False, "error": "invalid_request"}).encode("utf-8") + b"\n")
                await writer.drain()
                return
            key = (workspace, tuple(command))
            if not self._allowed(key):
                writer.write(json.dumps({"ok": False, "error": "unauthorized_profile"}).encode("utf-8") + b"\n")
                await writer.drain()
                return
            worker, was_warm = await self.acquire(key, owner_key=owner_key)
            worker.attach(writer)
            if owner_key is not None:
                owner_slot = (key, owner_key)
                owner_entry = (worker, writer, asyncio.current_task(), released_event)
                self._owners[owner_slot] = owner_entry
            handshake = {"ok": True, "warm": was_warm, "warmGateway": worker.warm_gateway}
            talk_config = header.get("hermesTalkConfig")
            screen_home = header.get("hermesScreenHome")
            if isinstance(talk_config, str) and talk_config:
                cache_key = (talk_config, screen_home if isinstance(screen_home, str) else None, tuple(command))
                if cache_key in self._audio_caps_cache:
                    dictation, call = self._audio_caps_cache[cache_key]
                    handshake["audioCapabilities"] = [bool(dictation), bool(call)]
                else:
                    # Populate in background so this attach stays <1ms; ssh_acp handles its own async probe.
                    asyncio.create_task(self._resolve_audio_capabilities(
                        talk_config, screen_home if isinstance(screen_home, str) else None, command
                    ))
            writer.write(json.dumps(handshake, separators=(",", ":")).encode("utf-8") + b"\n")
            await writer.drain()

            while line := await reader.readline():
                await worker.forward_from_client(line)
        except (asyncio.CancelledError, BrokenPipeError, ConnectionResetError, ConnectionError, TimeoutError, ValueError, OSError):
            pass
        finally:
            if owner_slot is not None and self._owners.get(owner_slot) is owner_entry:
                self._owners.pop(owner_slot, None)
            if worker is not None:
                await self.release(worker)
            released_event.set()
            with suppress(Exception):
                writer.close()
                await writer.wait_closed()

    async def _sweep_idle_workers(self):
        try:
            while not self._stopping:
                await asyncio.sleep(SWEEP_INTERVAL_SECONDS)
                now = time.monotonic()
                for key, worker in list(self.pool.items()):
                    if not worker.is_alive() or (now - worker.last_used_at > IDLE_RECYCLE_SECONDS):
                        if self.pool.get(key) is worker:
                            self.pool.pop(key, None)
                            await worker.close()
                            if not self._stopping and (self.allowlist is None or key in self.allowlist):
                                self._schedule_replenish(key, delay=0.2)
                        continue
                    # Keep parked standby workers fresh when gateway restarted or a background/cron
                    # turn updated SQLite while nobody was connected, so cold open stays a cache hit.
                    if not isinstance((self.profile_meta.get(key) or {}).get("mcp_servers"), list):
                        continue
                    current_db_stamp = _profile_db_stamp(worker.workspace)
                    if worker.resume_cache and current_db_stamp is not None:
                        changed = False
                        for cache_key, entry in list(worker.resume_cache.items()):
                            sid = cache_key[0]
                            cached_at, db_stamp, session_stamp, history_lines, meta_lines, result = entry
                            if db_stamp is None:
                                continue
                            if db_stamp == current_db_stamp:
                                # Refresh cached_at while DB is verified unchanged.
                                worker.resume_cache[cache_key] = (
                                    now, db_stamp, session_stamp, history_lines, meta_lines, result
                                )
                                continue
                            current_sess_stamp = _session_db_stamp(worker.workspace, sid) if session_stamp is not None else None
                            if (current_sess_stamp is not None
                                    and not _is_active_turn_stamp(current_sess_stamp)
                                    and current_sess_stamp == session_stamp):
                                worker.resume_cache[cache_key] = (
                                    now, current_db_stamp, session_stamp, history_lines, meta_lines, result
                                )
                            else:
                                worker.invalidate_session(sid)
                                changed = True
                        if changed and self._needs_prewarm(worker):
                            self._schedule_prewarm_retry(key, worker)
                    if self._needs_prewarm(worker):
                        self._schedule_prewarm_retry(key, worker)
        except asyncio.CancelledError:
            pass

    async def _handle_ws_client(self, websocket):
        raw_path = getattr(getattr(websocket, "request", None), "path", None)
        if raw_path is None:
            raw_path = getattr(websocket, "path", "")
        path = raw_path.split("?", 1)[0]
        if path != "/mux":
            with suppress(Exception):
                await websocket.close(code=1008, reason="not_found")
            return
        if self._stopping or len(self._ws_tasks) >= MAX_WS_CLIENTS:
            with suppress(Exception):
                await websocket.close(code=1013, reason="busy")
            return
        task = asyncio.current_task()
        if task is not None:
            self._ws_tasks.add(task)
        t0 = time.monotonic()
        _log("ws_mux", action="open", clients=len(self._ws_tasks))
        try:
            import ssh_acp_mux
            await ssh_acp_mux.serve_mux_websocket(
                websocket,
                self.authorized_keys_path,
                daemon_socket=self.socket_path,
                profile_meta=self.profile_meta,
                ws_mux_url=self.ws_mux_url,
            )
        except asyncio.CancelledError:
            raise
        except Exception:
            with suppress(Exception):
                await websocket.close(code=1011)
        finally:
            if task is not None:
                self._ws_tasks.discard(task)
            _log("ws_mux", action="close", clients=len(self._ws_tasks),
                 ms=int((time.monotonic() - t0) * 1000))

    async def start(self):
        self.socket_path.parent.mkdir(parents=True, exist_ok=True)
        with suppress(FileNotFoundError):
            self.socket_path.unlink()
        old_umask = os.umask(0o077)
        try:
            self._server = await asyncio.start_unix_server(
                self._handle_client,
                path=str(self.socket_path),
                limit=MAX_FRAME,
            )
            os.chmod(self.socket_path, 0o600)
        finally:
            os.umask(old_umask)
        if self.ws_listen_port is not None:
            import websockets
            import ssh_acp_mux
            # Pre-warm Ed25519 verification imports once so WSS mux opens complete in <1 ms.
            await asyncio.to_thread(ssh_acp_mux._load_crypto)
            self._ws_server = await websockets.serve(
                self._handle_ws_client,
                self.ws_listen_host,
                self.ws_listen_port,
                max_size=MAX_MUX_FRAME,
                compression=None,
                ping_interval=WS_PING_INTERVAL_SECONDS,
                ping_timeout=WS_PING_TIMEOUT_SECONDS,
            )
        self._sweeper_task = asyncio.create_task(self._sweep_idle_workers())
        # Pre-warm configured profiles one at a time via _replenish_sem so startup stays smooth.
        for index, key in enumerate(self.profiles):
            self._schedule_replenish(key, delay=0.1 * index)
            meta = self.profile_meta.get(key) or {}
            talk_config = meta.get("talk_config")
            if isinstance(talk_config, str) and talk_config:
                asyncio.create_task(self._resolve_audio_capabilities(
                    talk_config, meta.get("screen_home"), list(key[1]),
                ))

    async def serve_forever(self):
        await self.start()
        assert self._server is not None
        async with self._server:
            await self._server.serve_forever()

    async def stop(self):
        self._stopping = True
        if self._ws_server is not None:
            self._ws_server.close()
            with suppress(Exception):
                await self._ws_server.wait_closed()
            self._ws_server = None
        if self._ws_tasks:
            for task in list(self._ws_tasks):
                task.cancel()
            await asyncio.gather(*list(self._ws_tasks), return_exceptions=True)
            self._ws_tasks.clear()
        if self._sweeper_task is not None:
            self._sweeper_task.cancel()
            with suppress(asyncio.CancelledError):
                await self._sweeper_task
        for task in list(self._drain_tasks):
            task.cancel()
        if self._drain_tasks:
            await asyncio.gather(*list(self._drain_tasks), return_exceptions=True)
        self._drain_tasks.clear()
        for task in list(self._prewarm_retry_tasks.values()):
            task.cancel()
        if self._prewarm_retry_tasks:
            await asyncio.gather(*self._prewarm_retry_tasks.values(), return_exceptions=True)
        self._prewarm_retry_tasks.clear()
        for task in list(self._replenish_tasks.values()):
            task.cancel()
        if self._replenish_tasks:
            await asyncio.gather(*self._replenish_tasks.values(), return_exceptions=True)
        self._replenish_tasks.clear()
        if self._server is not None:
            self._server.close()
            await self._server.wait_closed()
        draining_workers = [w for group in self._draining.values() for w in group]
        workers = list(self.pool.values()) + list(self._active) + draining_workers
        self.pool.clear()
        self._active.clear()
        self._draining.clear()
        if workers:
            await asyncio.gather(*(w.close() for w in workers), return_exceptions=True)
        with suppress(FileNotFoundError):
            self.socket_path.unlink()


async def _run_daemon(socket_path, config_path):
    if config_path is not None:
        profiles, profile_meta, ws_settings = load_daemon_config(config_path)
    else:
        profiles, profile_meta, ws_settings = [], {}, {}
    daemon = ACPDaemon(
        socket_path,
        profiles=profiles,
        enforce_allowlist=config_path is not None,
        profile_meta=profile_meta,
        ws_listen_host=ws_settings.get("listen_host", DEFAULT_WS_LISTEN_HOST),
        ws_listen_port=ws_settings.get("listen_port"),
        ws_mux_url=ws_settings.get("ws_mux_url"),
        authorized_keys_path=ws_settings.get("authorized_keys_path"),
    )
    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        with suppress(NotImplementedError):
            loop.add_signal_handler(sig, stop_event.set)
    await daemon.start()
    try:
        await stop_event.wait()
    finally:
        await daemon.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--socket", type=Path, default=DEFAULT_SOCKET)
    parser.add_argument("--config", type=Path, default=None)
    args = parser.parse_args()
    if not args.socket.is_absolute():
        parser.error("--socket must be an absolute path.")
    if args.config is not None and not args.config.is_absolute():
        parser.error("--config must be an absolute path.")
    asyncio.run(_run_daemon(args.socket, args.config))


if __name__ == "__main__":
    main()
