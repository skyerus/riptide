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
REPLENISH_DELAY_SECONDS = 2.0
UNPARKABLE_REPLENISH_DELAY_SECONDS = 0.5
IDLE_RECYCLE_SECONDS = 7200.0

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

# Purely informational updates (e.g. slash-command catalog or context-usage snapshots
# emitted asynchronously by Hermes's _after_attach hook right after session resume)
# that never alter transcript history or config state.
_NON_INVALIDATING_UPDATES = frozenset({
    "available_commands_update",
    "usage_update",
})


def _is_non_invalidating_update(update):
    if not isinstance(update, dict):
        return False
    kind = update.get("sessionUpdate")
    if kind in _NON_INVALIDATING_UPDATES:
        return True
    if kind == "session_info_update":
        meta = update.get("_meta")
        if isinstance(meta, dict) and meta and set(meta) <= {"app.riptide.usageLimits"}:
            return True
    return False


def _profile_db_stamp(workspace):
    """Fast (~20us) mtime/size stamp of a Hermes profile's state.db (+ WAL) if present."""
    ws = Path(workspace)
    candidates = (ws / "state.db", ws.parent / "state.db")
    db_path = None
    for candidate in candidates:
        try:
            db_info = candidate.stat()
            if stat.S_ISREG(db_info.st_mode):
                db_path = candidate
                break
        except OSError:
            continue
    if db_path is None:
        return None
    stamp = [db_info.st_mtime_ns, db_info.st_size]
    wal_path = Path(f"{db_path}-wal")
    try:
        wal_info = wal_path.stat()
        stamp.extend((wal_info.st_mtime_ns, wal_info.st_size))
    except OSError:
        stamp.extend((0, 0))
    return tuple(stamp)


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


class ACPWorker:
    """One persistent ACP stdio subprocess that can be attached, detached, and parked."""

    def __init__(self, workspace, command, on_exit=None):
        self.workspace = workspace
        self.command = tuple(command)
        self.key = (workspace, self.command)
        self._on_exit = on_exit
        self.process = None
        self.reader_task = None
        self.attached_writer = None
        self.attached = False
        self.unparkable = False
        self.warm_gateway = False
        self.last_used_at = time.monotonic()
        self.in_flight = {}  # id -> (method, meta)
        self.active_prompts = set()
        self.pending_server_requests = set()
        self._last_init_caps_hash = None
        self._init_cache = {}  # caps_hash -> result_dict
        self._last_list_sessions = []
        # (session_id, cwd, mcp_hash, rows, digest) -> (cached_at, db_stamp, meta_lines, result_dict)
        self.resume_cache = {}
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

    def invalidate_session(self, session_id):
        if not session_id:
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
        if any(method == "initialize" for method, _ in self.in_flight.values()):
            return None
        params = packet.get("params")
        if not isinstance(params, dict):
            return None
        session_id = params.get("sessionId")
        cwd = params.get("cwd")
        checkpoint = params.get("checkpoint")
        if (not isinstance(session_id, str) or not isinstance(cwd, str)
                or not isinstance(checkpoint, dict)):
            return None
        rows = checkpoint.get("rows")
        digest = checkpoint.get("digest")
        if type(rows) is not int or not isinstance(digest, str):
            return None
        mcp_hash = _canonical_hash(params.get("mcpServers") or [])
        cache_key = (session_id, cwd, mcp_hash, rows, digest)
        entry = self.resume_cache.get(cache_key)
        if entry is None:
            return None
        cached_at, db_stamp, meta_lines, result = entry
        if time.monotonic() - cached_at > RESUME_CACHE_TTL_SECONDS:
            self.resume_cache.pop(cache_key, None)
            return None
        if db_stamp is not None and _profile_db_stamp(self.workspace) != db_stamp:
            self.invalidate_session(session_id)
            return None
        response = {"jsonrpc": "2.0", "id": packet["id"], "result": result}
        return [*meta_lines, json.dumps(response, separators=(",", ":")).encode("utf-8") + b"\n"]

    def _record_cached_usage_update(self, session_id, line):
        """Keep the latest usage_update in cached resume metadata without invalidating history."""
        for key, entry in list(self.resume_cache.items()):
            if key[0] != session_id:
                continue
            cached_at, db_stamp, meta_lines, result = entry
            updated_lines = []
            replaced = False
            for existing in meta_lines:
                try:
                    existing_pkt = json.loads(existing)
                    existing_kind = existing_pkt.get("params", {}).get("update", {}).get("sessionUpdate")
                except ValueError:
                    existing_kind = None
                if existing_kind == "usage_update":
                    if not replaced:
                        updated_lines.append(line)
                        replaced = True
                else:
                    updated_lines.append(existing)
            if not replaced and len(updated_lines) < 16:
                updated_lines.append(line)
            self.resume_cache[key] = (cached_at, db_stamp, updated_lines, result)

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
                        writer = self.attached_writer
                        if writer is not None and not writer.is_closing():
                            response = {"jsonrpc": "2.0", "id": req_id, "result": self._init_cache[init_key]}
                            writer.write(json.dumps(response, separators=(",", ":")).encode("utf-8") + b"\n")
                            await writer.drain()
                        return
                elif method == "_riptide/session/resume":
                    cached_lines = self.lookup_cached_resume(packet)
                    if cached_lines is not None:
                        writer = self.attached_writer
                        if writer is not None and not writer.is_closing():
                            for out_line in cached_lines:
                                writer.write(out_line)
                            await writer.drain()
                        return
                session_id = params.get("sessionId") if isinstance(params.get("sessionId"), str) else None
                if method in _MUTATING_SESSION_METHODS:
                    self.invalidate_session(session_id)
                if method == "session/prompt" and session_id:
                    self.active_prompts.add(session_id)
                meta = None
                if method == "initialize":
                    meta = _init_cache_key(params)
                elif method == "_riptide/session/resume" and session_id and isinstance(params.get("cwd"), str):
                    meta = [session_id, params["cwd"], _canonical_hash(params.get("mcpServers") or []), False, []]
                elif method == "session/prompt" and session_id:
                    meta = session_id
                self.in_flight[req_id] = (method, meta)
            elif "method" not in packet and _rpc_id(req_id):
                # Client replied to a server-initiated JSON-RPC request (e.g. permission prompt).
                self.pending_server_requests.discard(req_id)

        self.process.stdin.write(line)
        await self.process.stdin.drain()

    async def _read_loop(self):
        try:
            assert self.process is not None and self.process.stdout is not None
            while line := await self.process.stdout.readline():
                self._observe_upstream(line)
                writer = self.attached_writer
                if writer is not None and not writer.is_closing():
                    try:
                        writer.write(line)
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
            if self._on_exit is not None:
                self._on_exit(self)

    def _observe_upstream(self, line):
        try:
            packet = json.loads(line)
        except ValueError:
            return
        if not isinstance(packet, dict):
            return
        method = packet.get("method")
        req_id = packet.get("id")

        if method == "session/update":
            params = packet.get("params")
            if isinstance(params, dict):
                session_id = params.get("sessionId")
                update = params.get("update")
                update_kind = update.get("sessionUpdate") if isinstance(update, dict) else None
                if isinstance(session_id, str):
                    active_resumes = [
                        meta for inflight_method, meta in self.in_flight.values()
                        if inflight_method == "_riptide/session/resume" and meta and meta[0] == session_id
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
                                meta[3] = True
                        else:
                            for meta in active_resumes:
                                if len(meta[4]) < 16:
                                    meta[4].append(line)
                    elif _is_non_invalidating_update(update):
                        if update_kind == "usage_update":
                            self._record_cached_usage_update(session_id, line)
                    else:
                        self.invalidate_session(session_id)
                        for meta in active_resumes:
                            meta[3] = True
            return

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
            return

        if "method" not in packet and _rpc_id(req_id) and req_id in self.in_flight:
            inflight_method, meta = self.in_flight.pop(req_id)
            if inflight_method == "initialize":
                result = packet.get("result")
                if isinstance(result, dict) and isinstance(meta, str):
                    self._last_init_caps_hash = meta
                    self._init_cache[meta] = result
            elif inflight_method == "session/prompt" and isinstance(meta, str):
                self.active_prompts.discard(meta)
            elif inflight_method == "_riptide/session/resume" and meta is not None:
                session_id, cwd, mcp_hash, saw_live_update, meta_lines = meta
                result = packet.get("result")
                if isinstance(result, dict) and not saw_live_update and not self.pending_server_requests:
                    self.warm_gateway = True
                    checkpoint = result.get("checkpoint")
                    if (isinstance(checkpoint, dict) and type(checkpoint.get("rows")) is int
                            and isinstance(checkpoint.get("digest"), str)):
                        self.invalidate_session(session_id)
                        cached_result = {**result, "reuseHistory": True}
                        cache_key = (session_id, cwd, mcp_hash, checkpoint["rows"], checkpoint["digest"])
                        db_stamp = _profile_db_stamp(self.workspace)
                        self.resume_cache[cache_key] = (time.monotonic(), db_stamp, list(meta_lines), cached_result)
                else:
                    self.invalidate_session(session_id)
            elif inflight_method == "session/list" and isinstance(packet.get("result"), dict):
                self.warm_gateway = True
                sessions = packet["result"].get("sessions")
                if isinstance(sessions, list):
                    self._last_list_sessions = sessions

    async def close(self):
        if self._closed:
            return
        self._closed = True
        self.attached_writer = None
        self.attached = False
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
        self._replenish_tasks = {}
        self._replenish_sem = asyncio.Semaphore(1)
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
            worker.in_flight["__daemon_prewarm_init__"] = ("initialize", init_caps_hash)
            worker.process.stdin.write(init_req)
            await worker.process.stdin.drain()
            # Give the subprocess a brief moment to boot and answer initialize before listing.
            for _ in range(160):
                if not worker.is_alive() or self._stopping or "__daemon_prewarm_init__" not in worker.in_flight:
                    break
                await asyncio.sleep(0.05)
            worker.in_flight.pop("__daemon_prewarm_init__", None)
            if not worker.is_alive() or self._stopping:
                return
            list_req = json.dumps({
                "jsonrpc": "2.0", "id": "__daemon_prewarm_list__", "method": "session/list",
                "params": {"cwd": worker.workspace},
            }, separators=(",", ":")).encode("utf-8") + b"\n"
            worker.in_flight["__daemon_prewarm_list__"] = ("session/list", None)
            worker.process.stdin.write(list_req)
            await worker.process.stdin.drain()
            for _ in range(60):
                if not worker.is_alive() or self._stopping or "__daemon_prewarm_list__" not in worker.in_flight:
                    break
                await asyncio.sleep(0.05)
            worker.in_flight.pop("__daemon_prewarm_list__", None)
            if not worker.is_alive() or self._stopping:
                return

            meta = self.profile_meta.get(worker.key) or {}
            mcp_servers = meta.get("mcp_servers")
            init_result = worker._init_cache.get(init_caps_hash) or {}
            fast_resume_ok = (
                init_result.get("agentCapabilities", {}).get("_meta", {}).get("app.riptide.fastResume") == 1
            )
            if isinstance(mcp_servers, list) and fast_resume_ok and worker._last_list_sessions:
                primary_sid = None
                ws_real = os.path.realpath(worker.workspace)
                for sess in worker._last_list_sessions:
                    if not isinstance(sess, dict) or not isinstance(sess.get("sessionId"), str):
                        continue
                    sess_cwd = sess.get("cwd")
                    if sess_cwd is None or sess_cwd == worker.workspace or os.path.realpath(sess_cwd) == ws_real:
                        primary_sid = sess["sessionId"]
                        break
                if primary_sid:
                    mcp_hash = _canonical_hash(mcp_servers)
                    resume_req = json.dumps({
                        "jsonrpc": "2.0", "id": "__daemon_prewarm_resume__", "method": "_riptide/session/resume",
                        "params": {
                            "sessionId": primary_sid,
                            "cwd": worker.workspace,
                            "mcpServers": mcp_servers,
                        },
                    }, separators=(",", ":")).encode("utf-8") + b"\n"
                    worker.in_flight["__daemon_prewarm_resume__"] = (
                        "_riptide/session/resume",
                        [primary_sid, worker.workspace, mcp_hash, False, []],
                    )
                    worker.process.stdin.write(resume_req)
                    await worker.process.stdin.drain()
                    for _ in range(160):
                        if not worker.is_alive() or self._stopping or "__daemon_prewarm_resume__" not in worker.in_flight:
                            break
                        await asyncio.sleep(0.05)
                    worker.in_flight.pop("__daemon_prewarm_resume__", None)
                    # Let trailing _after_attach metadata (e.g. usage_update) settle into cache.
                    if worker.is_alive() and not self._stopping:
                        await asyncio.sleep(0.15)
        except Exception:
            worker.in_flight.pop("__daemon_prewarm_init__", None)
            worker.in_flight.pop("__daemon_prewarm_list__", None)
            worker.in_flight.pop("__daemon_prewarm_resume__", None)

    async def _replenish(self, key, delay):
        try:
            if delay > 0:
                await asyncio.sleep(delay)
            # Serialize standby worker spawns so multiple profiles never saturate VPS CPU at once.
            async with self._replenish_sem:
                if self._stopping or key in self.pool:
                    return
                workspace, command = key
                if not os.path.isdir(workspace):
                    return
                worker = ACPWorker(workspace, command, on_exit=self._on_worker_exit)
                try:
                    await worker.start()
                    await self._prewarm_gateway(worker)
                except BaseException:
                    await worker.close()
                    raise
                if self._stopping or key in self.pool or not worker.is_alive():
                    await worker.close()
                    return
                self.pool[key] = worker
        except asyncio.CancelledError:
            raise
        except Exception:
            pass
        finally:
            self._replenish_tasks.pop(key, None)

    async def acquire(self, key):
        worker = self.pool.pop(key, None)
        if worker is not None and worker.is_alive():
            self._active.add(worker)
            # Replenish a fresh warm standby after a short grace period so we don't compete
            # with the active connection's immediate initialize/resume burst.
            self._schedule_replenish(key, delay=self.replenish_delay)
            return worker, True
        if worker is not None:
            asyncio.create_task(worker.close())
        workspace, command = key
        fresh = ACPWorker(workspace, command, on_exit=self._on_worker_exit)
        await fresh.start()
        self._active.add(fresh)
        self._schedule_replenish(key, delay=self.replenish_delay)
        return fresh, False

    async def release(self, worker):
        self._active.discard(worker)
        worker.detach()
        if self._stopping or not worker.can_park():
            await worker.close()
            if not self._stopping and (self.allowlist is None or worker.key in self.allowlist):
                self._schedule_replenish(worker.key, delay=min(self.replenish_delay, UNPARKABLE_REPLENISH_DELAY_SECONDS))
            return
        existing = self.pool.get(worker.key)
        if existing is not None and existing is not worker:
            # Prefer keeping the worker that already opened a gateway WebSocket & resume cache.
            if worker.warm_gateway or not existing.warm_gateway:
                self.pool[worker.key] = worker
                await existing.close()
            else:
                await worker.close()
        else:
            self.pool[worker.key] = worker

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
            if not isinstance(workspace, str) or not isinstance(command, list):
                writer.write(json.dumps({"ok": False, "error": "invalid_request"}).encode("utf-8") + b"\n")
                await writer.drain()
                return
            key = (workspace, tuple(command))
            if not self._allowed(key):
                writer.write(json.dumps({"ok": False, "error": "unauthorized_profile"}).encode("utf-8") + b"\n")
                await writer.drain()
                return
            worker, was_warm = await self.acquire(key)
            worker.attach(writer)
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
            if worker is not None:
                await self.release(worker)
            with suppress(Exception):
                writer.close()
                await writer.wait_closed()

    async def _sweep_idle_workers(self):
        try:
            while not self._stopping:
                await asyncio.sleep(300)
                now = time.monotonic()
                for key, worker in list(self.pool.items()):
                    if not worker.is_alive() or (now - worker.last_used_at > IDLE_RECYCLE_SECONDS):
                        if self.pool.get(key) is worker:
                            self.pool.pop(key, None)
                            await worker.close()
                            if not self._stopping and (self.allowlist is None or key in self.allowlist):
                                self._schedule_replenish(key, delay=0.2)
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
        try:
            import ssh_acp_mux
            await ssh_acp_mux.serve_mux_websocket(
                websocket,
                self.authorized_keys_path,
                daemon_socket=self.socket_path,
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
                ping_interval=20,
                ping_timeout=20,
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
        for task in list(self._replenish_tasks.values()):
            task.cancel()
        if self._replenish_tasks:
            await asyncio.gather(*self._replenish_tasks.values(), return_exceptions=True)
        self._replenish_tasks.clear()
        if self._server is not None:
            self._server.close()
            await self._server.wait_closed()
        workers = list(self.pool.values()) + list(self._active)
        self.pool.clear()
        self._active.clear()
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
