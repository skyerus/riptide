#!/usr/bin/env python3
"""Loopback HTTP bridge exposing Riptide VPS Hermes agents via the warm ACP daemon.

Runs on the VPS (loopback only, e.g. 127.0.0.1:8792) and is reached from the
user's laptop through the unified SSH tunnel. Attaches directly to the running
`riptide-acp-daemon` Unix socket so tool calls share the same live Hermes
profiles and sessions visible in the Riptide iOS app.
"""

from __future__ import annotations

import argparse
import asyncio
from contextlib import suppress
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import stat
import sys
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mcp_http_bridge import RIPTIDE_TOOLS

MAX_BODY_BYTES = 512 * 1024
MAX_ACP_FRAME = 2 * 1024 * 1024
MAX_TEXT_CHARS = 120_000


def load_token(path: Path) -> str:
    info = path.stat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or (info.st_mode & 0o077):
        raise ValueError(f"Token file must be owned by current user with mode 0600: {path}")
    token = path.read_text(encoding="utf-8").strip()
    if len(token) < 24:
        raise ValueError(f"Token file is too short: {path}")
    return token


def profile_id_from_command(command: list[str], workspace: str) -> str:
    if "-p" in command:
        idx = command.index("-p")
        if idx + 1 < len(command) and command[idx + 1]:
            return command[idx + 1]
    if "--profile" in command:
        idx = command.index("--profile")
        if idx + 1 < len(command) and command[idx + 1]:
            return command[idx + 1]
    ws = Path(workspace)
    if ws.name == ".hermes":
        return "default"
    if ws.parent.name == "profiles":
        return ws.name
    if ws.name == "workspace" and ws.parent.parent.name == "profiles":
        return ws.parent.name
    return ws.name or "default"


def load_profiles(daemon_config: Path, pairing_manifest: Path | None = None) -> dict[str, dict]:
    raw = json.loads(daemon_config.read_text(encoding="utf-8"))
    entries = raw.get("profiles") if isinstance(raw, dict) else None
    if not isinstance(entries, list):
        raise ValueError("Invalid acp-daemon config: missing 'profiles' list.")

    manifest_targets = {}
    if pairing_manifest is not None and pairing_manifest.is_file():
        try:
            manifest = json.loads(pairing_manifest.read_text(encoding="utf-8"))
            if isinstance(manifest, dict) and isinstance(manifest.get("targets"), dict):
                manifest_targets = manifest["targets"]
        except (OSError, ValueError):
            manifest_targets = {}

    profiles: dict[str, dict] = {}
    for item in entries:
        if not isinstance(item, dict):
            continue
        workspace = item.get("workspace")
        command = item.get("command")
        if not isinstance(workspace, str) or not isinstance(command, list) or not command:
            continue
        pid = profile_id_from_command(command, workspace)
        meta = manifest_targets.get(pid) if isinstance(manifest_targets.get(pid), dict) else {}
        main_session_id = item.get("mainSessionId") or meta.get("mainSessionID") or meta.get("mainSessionId")
        display_name = meta.get("name") or ("Main Hermes" if pid == "default" else pid)
        profiles[pid] = {
            "profile": pid,
            "name": display_name,
            "workspace": workspace,
            "command": list(command),
            "mainSessionId": main_session_id if isinstance(main_session_id, str) and main_session_id else None,
        }
    return profiles


def _extract_update_text(update: dict) -> tuple[str | None, str]:
    kind = update.get("sessionUpdate")
    if kind not in ("agent_message_chunk", "user_message_chunk"):
        return None, ""
    role = "assistant" if kind == "agent_message_chunk" else "user"
    content = update.get("content")
    if isinstance(content, dict) and content.get("type") == "text":
        text = content.get("text")
        if isinstance(text, str):
            return role, text
    return None, ""


class ACPDaemonSession:
    def __init__(self, socket_path: Path, profile: dict):
        self.socket_path = socket_path
        self.profile = profile
        self.reader: asyncio.StreamReader | None = None
        self.writer: asyncio.StreamWriter | None = None
        self._next_id = 1

    async def __aenter__(self) -> "ACPDaemonSession":
        self.reader, self.writer = await asyncio.wait_for(
            asyncio.open_unix_connection(str(self.socket_path), limit=MAX_ACP_FRAME),
            timeout=10.0,
        )
        header = {
            "operation": "attach",
            "workspace": self.profile["workspace"],
            "command": self.profile["command"],
        }
        self.writer.write(json.dumps(header, separators=(",", ":")).encode("utf-8") + b"\n")
        await self.writer.drain()
        line = await asyncio.wait_for(self.reader.readline(), timeout=15.0)
        if not line:
            raise RuntimeError("ACP daemon closed connection during attach.")
        handshake = json.loads(line.decode("utf-8"))
        if not isinstance(handshake, dict) or handshake.get("ok") is not True:
            raise RuntimeError(f"ACP daemon rejected attach: {handshake}")
        return self

    async def __aexit__(self, *_):
        if self.writer is not None:
            with suppress(Exception):
                self.writer.close()
                await self.writer.wait_closed()

    async def _send_json(self, frame: dict) -> None:
        assert self.writer is not None
        self.writer.write(json.dumps(frame, separators=(",", ":")).encode("utf-8") + b"\n")
        await self.writer.drain()

    async def send_rpc(self, method: str, params: dict) -> int:
        req_id = self._next_id
        self._next_id += 1
        await self._send_json({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        return req_id

    async def wait_rpc(self, req_id: int, method: str, *, timeout: float = 30.0,
                       on_notification=None, permission_log: list[dict] | None = None) -> dict:
        assert self.reader is not None
        async with asyncio.timeout(timeout):
            while True:
                line = await self.reader.readline()
                if not line:
                    raise RuntimeError(f"ACP worker closed during {method}.")
                packet = json.loads(line.decode("utf-8"))
                if not isinstance(packet, dict):
                    continue
                if "method" in packet and "id" in packet:
                    # Server-initiated JSON-RPC request (e.g., session/request_permission).
                    # Never auto-approve unattended remote bridge turns: decline cleanly and surface details.
                    srv_method = packet.get("method")
                    srv_params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                    if srv_method == "session/request_permission":
                        if permission_log is not None:
                            permission_log.append({
                                "toolCall": srv_params.get("toolCall"),
                                "options": srv_params.get("options"),
                            })
                        await self._send_json({
                            "jsonrpc": "2.0",
                            "id": packet["id"],
                            "result": {"outcome": {"outcome": "cancelled"}},
                        })
                    else:
                        await self._send_json({
                            "jsonrpc": "2.0",
                            "id": packet["id"],
                            "error": {"code": -32601, "message": "Unsupported client method"},
                        })
                    continue
                if "method" in packet and "id" not in packet:
                    if on_notification is not None:
                        on_notification(packet)
                    continue
                if packet.get("id") != req_id:
                    continue
                if isinstance(packet.get("error"), dict):
                    msg = packet["error"].get("message") or str(packet["error"])
                    raise RuntimeError(f"ACP {method} error: {msg}")
                result = packet.get("result")
                return result if isinstance(result, dict) else {"value": result}

    async def rpc(self, method: str, params: dict, *, timeout: float = 30.0,
                  on_notification=None, permission_log: list[dict] | None = None) -> dict:
        req_id = await self.send_rpc(method, params)
        return await self.wait_rpc(
            req_id,
            method,
            timeout=timeout,
            on_notification=on_notification,
            permission_log=permission_log,
        )

    async def initialize(self) -> dict:
        return await self.rpc(
            "initialize",
            {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "Riptide Agent Bridge", "version": "1.0.0"},
            },
            timeout=20.0,
        )


class RiptideBridgeService:
    _MAX_TRACKED_TURNS = 64

    def __init__(self, daemon_socket: Path, daemon_config: Path, pairing_manifest: Path | None = None):
        self.daemon_socket = daemon_socket
        self.daemon_config = daemon_config
        self.pairing_manifest = pairing_manifest
        self._bg_lock = threading.Lock()
        self._bg_turns: dict[tuple[str, str], dict] = {}
        self._bg_threads: set[threading.Thread] = set()

    def _record_bg_turn(self, profile_id: str, session_id: str, info: dict) -> None:
        key = (profile_id, session_id)
        with self._bg_lock:
            self._bg_turns[key] = dict(info)
            if len(self._bg_turns) > self._MAX_TRACKED_TURNS:
                oldest = min(
                    self._bg_turns.items(),
                    key=lambda kv: (kv[1].get("status") == "running", kv[1].get("updatedAt", 0.0)),
                )[0]
                self._bg_turns.pop(oldest, None)

    def _get_bg_turn(self, profile_id: str, session_id: str) -> dict | None:
        with self._bg_lock:
            entry = self._bg_turns.get((profile_id, session_id))
            return dict(entry) if entry is not None else None

    def wait_background_turns(self, timeout: float = 5.0) -> None:
        deadline = time.monotonic() + max(0.0, float(timeout))
        with self._bg_lock:
            threads = list(self._bg_threads)
        for thread in threads:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            thread.join(timeout=remaining)

    def _profiles(self) -> dict[str, dict]:
        return load_profiles(self.daemon_config, self.pairing_manifest)

    def _get_profile(self, name: str) -> dict:
        profiles = self._profiles()
        if name in profiles:
            return profiles[name]
        lower = name.strip().lower()
        for pid, info in profiles.items():
            if pid.lower() == lower or str(info.get("name", "")).lower() == lower:
                return info
        available = ", ".join(sorted(profiles))
        raise ValueError(f"Unknown Riptide profile '{name}'. Available: {available}")

    async def _list_sessions(self, profile: dict, limit: int) -> dict:
        async with ACPDaemonSession(self.daemon_socket, profile) as acp:
            await acp.initialize()
            result = await acp.rpc("session/list", {}, timeout=20.0)
        raw_sessions = result.get("sessions") if isinstance(result, dict) else []
        sessions = []
        if isinstance(raw_sessions, list):
            for item in raw_sessions[:limit]:
                if not isinstance(item, dict):
                    continue
                sessions.append({
                    "sessionId": item.get("sessionId"),
                    "title": item.get("title"),
                    "updatedAt": item.get("updatedAt"),
                    "cwd": item.get("cwd"),
                })
        return {
            "profile": profile["profile"],
            "name": profile["name"],
            "mainSessionId": profile["mainSessionId"],
            "sessions": sessions,
        }

    async def _resolve_session_id(self, acp: ACPDaemonSession, profile: dict, session_id: str | None) -> str:
        if isinstance(session_id, str) and session_id.strip():
            return session_id.strip()
        if profile.get("mainSessionId"):
            return profile["mainSessionId"]
        listed = await acp.rpc("session/list", {}, timeout=20.0)
        sessions = listed.get("sessions") if isinstance(listed, dict) else None
        if isinstance(sessions, list) and sessions and isinstance(sessions[0], dict):
            sid = sessions[0].get("sessionId")
            if isinstance(sid, str) and sid:
                return sid
        raise ValueError(
            f"Profile '{profile['profile']}' has no mainSessionId or existing sessions. Pass new_session=true or session_id."
        )

    async def _read_session(self, profile: dict, session_id: str | None, limit: int) -> dict:
        messages: list[dict] = []

        def collect(packet: dict) -> None:
            if packet.get("method") not in ("session/update", "_riptide/session/history"):
                return
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            update = params.get("update") if isinstance(params.get("update"), dict) else {}
            role, text = _extract_update_text(update)
            if role is None or not text:
                return
            if messages and messages[-1]["role"] == role:
                messages[-1]["text"] += text
            else:
                messages.append({"role": role, "text": text})

        async with ACPDaemonSession(self.daemon_socket, profile) as acp:
            await acp.initialize()
            resolved_id = await self._resolve_session_id(acp, profile, session_id)
            await acp.rpc(
                "session/load",
                {"sessionId": resolved_id, "cwd": profile["workspace"], "mcpServers": []},
                timeout=30.0,
                on_notification=collect,
            )

        trimmed = []
        total_chars = 0
        for msg in messages[-limit:]:
            text = msg["text"]
            remaining = MAX_TEXT_CHARS - total_chars
            if remaining <= 0:
                break
            if len(text) > remaining:
                text = text[:remaining] + "...[truncated]"
            total_chars += len(text)
            trimmed.append({"role": msg["role"], "text": text})

        response = {
            "profile": profile["profile"],
            "name": profile["name"],
            "sessionId": resolved_id,
            "totalMessages": len(messages),
            "messages": trimmed,
        }
        bg = self._get_bg_turn(profile["profile"], resolved_id)
        if bg is not None:
            response["backgroundTurn"] = bg
        return response

    async def _send_message(self, profile: dict, message: str, session_id: str | None,
                            new_session: bool, timeout_seconds: int) -> dict:
        chunks: list[str] = []
        permissions: list[dict] = []

        def collect_reply(packet: dict) -> None:
            if packet.get("method") != "session/update":
                return
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            update = params.get("update") if isinstance(params.get("update"), dict) else {}
            role, text = _extract_update_text(update)
            if role == "assistant" and text:
                chunks.append(text)

        async with ACPDaemonSession(self.daemon_socket, profile) as acp:
            await acp.initialize()
            if new_session:
                created = await acp.rpc(
                    "session/new",
                    {"cwd": profile["workspace"], "mcpServers": []},
                    timeout=30.0,
                )
                resolved_id = created.get("sessionId")
                if not isinstance(resolved_id, str) or not resolved_id:
                    raise RuntimeError("ACP session/new did not return a sessionId.")
            else:
                resolved_id = await self._resolve_session_id(acp, profile, session_id)
                await acp.rpc(
                    "session/load",
                    {"sessionId": resolved_id, "cwd": profile["workspace"], "mcpServers": []},
                    timeout=30.0,
                )

            prompt_result = await acp.rpc(
                "session/prompt",
                {
                    "sessionId": resolved_id,
                    "prompt": [{"type": "text", "text": message}],
                },
                timeout=float(timeout_seconds),
                on_notification=collect_reply,
                permission_log=permissions,
            )

        reply_text = "".join(chunks).strip()
        if len(reply_text) > MAX_TEXT_CHARS:
            reply_text = reply_text[:MAX_TEXT_CHARS] + "...[truncated]"
        response = {
            "profile": profile["profile"],
            "name": profile["name"],
            "sessionId": resolved_id,
            "stopReason": prompt_result.get("stopReason") if isinstance(prompt_result, dict) else None,
            "reply": reply_text,
        }
        if permissions:
            response["declinedPermissionRequests"] = permissions
        return response

    def _dispatch_message_async(self, profile: dict, message: str, session_id: str | None,
                                new_session: bool, timeout_seconds: int) -> dict:
        dispatched_event = threading.Event()
        dispatch_result: dict = {}

        async def _run_bg_turn() -> None:
            chunks: list[str] = []
            permissions: list[dict] = []
            resolved_id: str | None = None
            started_at = time.time()

            def collect_reply(packet: dict) -> None:
                if packet.get("method") != "session/update":
                    return
                params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
                update = params.get("update") if isinstance(params.get("update"), dict) else {}
                role, text = _extract_update_text(update)
                if role == "assistant" and text:
                    chunks.append(text)
                    if resolved_id is not None:
                        partial = "".join(chunks).strip()
                        if len(partial) > MAX_TEXT_CHARS:
                            partial = partial[:MAX_TEXT_CHARS] + "...[truncated]"
                        self._record_bg_turn(profile["profile"], resolved_id, {
                            "status": "running",
                            "startedAt": started_at,
                            "updatedAt": time.time(),
                            "reply": partial,
                        })

            try:
                async with ACPDaemonSession(self.daemon_socket, profile) as acp:
                    await acp.initialize()
                    if new_session:
                        created = await acp.rpc(
                            "session/new",
                            {"cwd": profile["workspace"], "mcpServers": []},
                            timeout=30.0,
                        )
                        resolved_id = created.get("sessionId")
                        if not isinstance(resolved_id, str) or not resolved_id:
                            raise RuntimeError("ACP session/new did not return a sessionId.")
                    else:
                        resolved_id = await self._resolve_session_id(acp, profile, session_id)
                        await acp.rpc(
                            "session/load",
                            {"sessionId": resolved_id, "cwd": profile["workspace"], "mcpServers": []},
                            timeout=30.0,
                        )

                    req_id = await acp.send_rpc(
                        "session/prompt",
                        {
                            "sessionId": resolved_id,
                            "prompt": [{"type": "text", "text": message}],
                        },
                    )
                    self._record_bg_turn(profile["profile"], resolved_id, {
                        "status": "running",
                        "startedAt": started_at,
                        "updatedAt": time.time(),
                    })
                    dispatch_result["ok"] = True
                    dispatch_result["sessionId"] = resolved_id
                    dispatched_event.set()

                    prompt_result = await acp.wait_rpc(
                        req_id,
                        "session/prompt",
                        timeout=float(timeout_seconds),
                        on_notification=collect_reply,
                        permission_log=permissions,
                    )
                    reply_text = "".join(chunks).strip()
                    if len(reply_text) > MAX_TEXT_CHARS:
                        reply_text = reply_text[:MAX_TEXT_CHARS] + "...[truncated]"
                    final_entry: dict = {
                        "status": "completed",
                        "stopReason": prompt_result.get("stopReason") if isinstance(prompt_result, dict) else None,
                        "reply": reply_text,
                        "startedAt": started_at,
                        "updatedAt": time.time(),
                        "finishedAt": time.time(),
                    }
                    if permissions:
                        final_entry["declinedPermissionRequests"] = permissions
                    self._record_bg_turn(profile["profile"], resolved_id, final_entry)
            except TimeoutError:
                if not dispatched_event.is_set():
                    dispatch_result["error"] = "Timed out while starting Riptide VPS agent session."
                    dispatched_event.set()
                elif resolved_id is not None:
                    reply_text = "".join(chunks).strip()
                    if len(reply_text) > MAX_TEXT_CHARS:
                        reply_text = reply_text[:MAX_TEXT_CHARS] + "...[truncated]"
                    entry: dict = {
                        "status": "timed_out",
                        "error": f"Background turn exceeded {timeout_seconds}s timeout.",
                        "reply": reply_text,
                        "startedAt": started_at,
                        "updatedAt": time.time(),
                        "finishedAt": time.time(),
                    }
                    if permissions:
                        entry["declinedPermissionRequests"] = permissions
                    self._record_bg_turn(profile["profile"], resolved_id, entry)
            except Exception as exc:
                if not dispatched_event.is_set():
                    dispatch_result["error"] = str(exc)
                    dispatched_event.set()
                elif resolved_id is not None:
                    reply_text = "".join(chunks).strip()
                    if len(reply_text) > MAX_TEXT_CHARS:
                        reply_text = reply_text[:MAX_TEXT_CHARS] + "...[truncated]"
                    entry = {
                        "status": "error",
                        "error": str(exc),
                        "reply": reply_text,
                        "startedAt": started_at,
                        "updatedAt": time.time(),
                        "finishedAt": time.time(),
                    }
                    if permissions:
                        entry["declinedPermissionRequests"] = permissions
                    self._record_bg_turn(profile["profile"], resolved_id, entry)

        def _thread_main() -> None:
            try:
                asyncio.run(_run_bg_turn())
            finally:
                with self._bg_lock:
                    self._bg_threads.discard(threading.current_thread())

        worker = threading.Thread(target=_thread_main, name=f"riptide-bg-{profile['profile']}", daemon=True)
        with self._bg_lock:
            self._bg_threads.add(worker)
        worker.start()

        if not dispatched_event.wait(timeout=75.0):
            return {"error": "Timed out waiting for Riptide VPS agent session dispatch."}
        if not dispatch_result.get("ok"):
            return {"error": str(dispatch_result.get("error") or "Failed to dispatch message.")}
        return {
            "ok": True,
            "dispatched": True,
            "waiting": False,
            "profile": profile["profile"],
            "name": profile["name"],
            "sessionId": dispatch_result["sessionId"],
            "timeoutSeconds": timeout_seconds,
            "note": (
                "Message dispatched asynchronously to the Riptide VPS agent. "
                "Poll riptide_read_session with this profile and session_id to read progress and the final reply."
            ),
        }

    def call_tool(self, name: str, arguments: dict) -> dict:
        try:
            if name == "riptide_list_agents":
                agents = [
                    {
                        "profile": info["profile"],
                        "name": info["name"],
                        "workspace": info["workspace"],
                        "mainSessionId": info["mainSessionId"],
                    }
                    for _, info in sorted(self._profiles().items())
                ]
                return {"agents": agents}

            if name == "riptide_list_sessions":
                profile_name = arguments.get("profile")
                if not isinstance(profile_name, str) or not profile_name.strip():
                    return {"error": "profile is required."}
                limit = arguments.get("limit", 20)
                if type(limit) is not int or not 1 <= limit <= 50:
                    return {"error": "limit must be an integer between 1 and 50."}
                profile = self._get_profile(profile_name)
                return asyncio.run(self._list_sessions(profile, limit))

            if name == "riptide_read_session":
                profile_name = arguments.get("profile")
                if not isinstance(profile_name, str) or not profile_name.strip():
                    return {"error": "profile is required."}
                limit = arguments.get("limit", 20)
                if type(limit) is not int or not 1 <= limit <= 50:
                    return {"error": "limit must be an integer between 1 and 50."}
                session_id = arguments.get("session_id")
                if session_id is not None and not isinstance(session_id, str):
                    return {"error": "session_id must be a string."}
                profile = self._get_profile(profile_name)
                return asyncio.run(self._read_session(profile, session_id, limit))

            if name == "riptide_send_message":
                profile_name = arguments.get("profile")
                message = arguments.get("message")
                if not isinstance(profile_name, str) or not profile_name.strip():
                    return {"error": "profile is required."}
                if not isinstance(message, str) or not message.strip():
                    return {"error": "message is required."}
                session_id = arguments.get("session_id")
                if session_id is not None and not isinstance(session_id, str):
                    return {"error": "session_id must be a string."}
                new_session = arguments.get("new_session", False)
                if not isinstance(new_session, bool):
                    return {"error": "new_session must be a boolean."}
                wait = arguments.get("wait", True)
                if not isinstance(wait, bool):
                    return {"error": "wait must be a boolean."}
                timeout_seconds = arguments.get("timeout_seconds", 180)
                if type(timeout_seconds) is not int or not 5 <= timeout_seconds <= 600:
                    return {"error": "timeout_seconds must be an integer between 5 and 600."}
                profile = self._get_profile(profile_name)
                if not wait:
                    return self._dispatch_message_async(profile, message, session_id, new_session, timeout_seconds)
                return asyncio.run(
                    self._send_message(profile, message, session_id, new_session, timeout_seconds)
                )

            return {"error": f"Unknown tool: {name}"}
        except (ValueError, TimeoutError, RuntimeError, OSError) as exc:
            return {"error": str(exc)}


def make_handler(service: RiptideBridgeService, token: str):
    expected = f"Bearer {token}".encode("utf-8")

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            return

        def _authorized(self) -> bool:
            auth = self.headers.get("Authorization", "").encode("utf-8")
            return hmac.compare_digest(auth, expected)

        def _send_json(self, status: int, payload: dict) -> None:
            raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            if self.path == "/health":
                self._send_json(200, {"ok": True, "service": "riptide-agent-bridge"})
                return
            self._send_json(404, {"error": "Not found."})

        def do_POST(self):
            if self.path != "/rpc":
                self._send_json(404, {"error": "Not found."})
                return
            if not self._authorized():
                self._send_json(401, {"error": "Unauthorized."})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self._send_json(400, {"error": "Invalid Content-Length."})
                return
            if length <= 0 or length > MAX_BODY_BYTES:
                self._send_json(413, {"error": "Request body size out of bounds."})
                return
            try:
                body = json.loads(self.rfile.read(length).decode("utf-8"))
            except (UnicodeDecodeError, ValueError):
                self._send_json(400, {"error": "Invalid JSON body."})
                return
            if not isinstance(body, dict):
                self._send_json(400, {"error": "JSON body must be an object."})
                return

            method = body.get("method")
            params = body.get("params") if isinstance(body.get("params"), dict) else {}
            if method == "tools/list":
                self._send_json(200, {"tools": RIPTIDE_TOOLS})
                return
            if method == "tools/call":
                name = params.get("name")
                arguments = params.get("arguments")
                if not isinstance(name, str) or not isinstance(arguments, dict):
                    self._send_json(400, {"error": "tools/call requires string name and object arguments."})
                    return
                result = service.call_tool(name, arguments)
                self._send_json(200, {"result": result})
                return
            self._send_json(400, {"error": f"Unsupported method: {method}"})

    return Handler


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8792)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--daemon-socket", type=Path, default=Path("/run/riptide-acp/daemon.sock"))
    parser.add_argument("--daemon-config", type=Path, default=Path("/etc/riptide/acp-daemon.json"))
    parser.add_argument("--pairing-manifest", type=Path, default=Path("/root/.hermes/riptide-pairing-manifest.json"))
    args = parser.parse_args(argv)

    if args.host not in ("127.0.0.1", "::1", "localhost"):
        parser.error("--host must be a loopback address.")

    token = load_token(args.token_file)
    service = RiptideBridgeService(
        daemon_socket=args.daemon_socket,
        daemon_config=args.daemon_config,
        pairing_manifest=args.pairing_manifest,
    )
    server = ThreadingHTTPServer((args.host, args.port), make_handler(service, token))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
