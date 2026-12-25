#!/usr/bin/env python3
"""Stdio MCP server that proxies tool calls to loopback HTTP agent bridge(s).

Speaks standard MCP JSON-RPC over stdio (compatible with T3 Code, Hermes, Codex
App Server, and Antigravity ACP) and forwards `tools/list` and `tools/call` to
authenticated loopback HTTP bridge endpoints (`POST /rpc`).

Supports two modes:
- Single-endpoint mode (`--url` + `--token-file` / `--token-env`), used by a
  workstation talking to the VPS Riptide bridge.
- Multi-peer registry mode (`--peers-file`), used by VPS Hermes agents talking
  to one or more named workstations (for example `skye-laptop` / "Skye's Laptop"
  or `eric-laptop` / "Eric's Laptop"). The registry file is re-read on every
  request so newly added laptops appear immediately with no restart.

When a remote bridge is temporarily unreachable (for example, when a laptop is
asleep or the SSH tunnel is reconnecting), `tools/list` still returns the
fallback tool manifest so MCP hosts do not fail startup, and `tools/call`
returns a structured offline error naming the peer.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
import urllib.error
import urllib.parse
import urllib.request

MAX_STDIN_BYTES = 2 * 1024 * 1024
MAX_HTTP_BYTES = 4 * 1024 * 1024

_PEER_PROP = {
    "type": "string",
    "description": "Target workstation peer ID or display name (e.g. 'skye-laptop' or \"Skye's Laptop\"). Omit to use the default peer.",
}

T3_TOOLS = [
    {
        "name": "t3_list_peers",
        "description": "List all configured T3 Code workstations (by ID and display name) and whether each is currently reachable.",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "t3_list_projects",
        "description": "List T3 Code projects configured on a connected workstation.",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "properties": {"peer": _PEER_PROP},
            "additionalProperties": False,
        },
    },
    {
        "name": "t3_list_threads",
        "description": "List recent T3 Code threads in a workstation project (newest first).",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["project"],
            "additionalProperties": False,
            "properties": {
                "peer": _PEER_PROP,
                "project": {"type": "string", "description": "Project title (e.g. 'riptide'), project ID, or absolute workspace path on the workstation."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 20},
            },
        },
    },
    {
        "name": "t3_read_thread",
        "description": "Read a workstation T3 Code thread's status and latest messages.",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["thread_id"],
            "additionalProperties": False,
            "properties": {
                "peer": _PEER_PROP,
                "thread_id": {"type": "string", "description": "T3 Code thread ID."},
                "messages": {"type": "integer", "minimum": 1, "maximum": 50, "default": 10},
            },
        },
    },
    {
        "name": "t3_start_thread",
        "description": "Start a new T3 Code thread on a connected workstation, optionally waiting for its reply.",
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["project", "message"],
            "additionalProperties": False,
            "properties": {
                "peer": _PEER_PROP,
                "project": {"type": "string", "description": "Project title (e.g. 'riptide'), project ID, or absolute workspace path on the workstation."},
                "message": {"type": "string", "description": "Prompt to send to the workstation's T3 Code agent."},
                "title": {"type": "string", "description": "Optional thread title."},
                "worktree": {"type": "string", "description": "Optional base branch/ref for a new git worktree."},
                "branch": {"type": "string", "description": "Optional branch name when creating a worktree."},
                "provider": {"type": "string", "description": "Optional T3 provider instance ID (requires model)."},
                "model": {"type": "string", "description": "Optional model slug (requires provider)."},
                "wait": {"type": "boolean", "default": True, "description": "Wait for the turn to complete and return the reply."},
                "timeout_seconds": {"type": "integer", "minimum": 5, "maximum": 600, "default": 180},
            },
        },
    },
    {
        "name": "t3_send_message",
        "description": "Send a follow-up message to an existing T3 Code thread on a connected workstation.",
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["thread_id", "message"],
            "additionalProperties": False,
            "properties": {
                "peer": _PEER_PROP,
                "thread_id": {"type": "string", "description": "Existing T3 Code thread ID."},
                "message": {"type": "string", "description": "Message to send to the thread."},
                "wait": {"type": "boolean", "default": True, "description": "Wait for the turn to complete and return the reply."},
                "timeout_seconds": {"type": "integer", "minimum": 5, "maximum": 600, "default": 180},
            },
        },
    },
]

RIPTIDE_TOOLS = [
    {
        "name": "riptide_list_agents",
        "description": "List the named Riptide VPS Hermes agent profiles available on the VPS.",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "riptide_list_sessions",
        "description": "List recent chat sessions for a Riptide VPS agent profile.",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["profile"],
            "additionalProperties": False,
            "properties": {
                "profile": {"type": "string", "description": "Riptide agent profile ID or name (e.g. 'default', 'rack', 'sable-house')."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 20},
            },
        },
    },
    {
        "name": "riptide_read_session",
        "description": "Read recent messages from a Riptide VPS agent session (defaults to the profile's main Riptide chat).",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["profile"],
            "additionalProperties": False,
            "properties": {
                "profile": {"type": "string", "description": "Riptide agent profile ID or name."},
                "session_id": {"type": "string", "description": "Session ID to read. Omit to read the profile's main Riptide chat."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 20},
            },
        },
    },
    {
        "name": "riptide_send_message",
        "description": (
            "Invoke a Riptide VPS agent profile in its main chat, a specific session, or a new session. "
            "Supports optional per-turn runtime/model/reasoning_effort overrides (auto-switching between "
            "Antigravity and Codex runtimes when needed). Waits for and returns the reply by default (wait=true); "
            "pass wait=false for long-running turns to dispatch asynchronously and poll progress/reply with riptide_read_session."
        ),
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["profile", "message"],
            "additionalProperties": False,
            "properties": {
                "profile": {"type": "string", "description": "Riptide agent profile ID or name (e.g. 'default', 'rack', 'sable-house')."},
                "message": {"type": "string", "description": "Message to send to the Riptide VPS agent."},
                "session_id": {"type": "string", "description": "Existing session ID. Omit to use the profile's main Riptide chat unless new_session is true."},
                "new_session": {"type": "boolean", "default": False, "description": "Create a fresh session instead of messaging an existing one."},
                "runtime": {"type": "string", "description": "Optional execution runtime override (e.g. 'antigravity_acp'/'antigravity' or 'codex_app_server'/'codex'). Auto-inferred from model when omitted."},
                "model": {"type": "string", "description": "Optional model override (e.g. 'gemini-4-neon', 'gpt-6.3-astra', 'claude-opus-5-5'). Leaves profile default (Gemini 4 Neon) unchanged when omitted."},
                "reasoning_effort": {"type": "string", "description": "Optional thinking/reasoning effort override (e.g. 'low', 'medium', 'high', 'xhigh')."},
                "wait": {"type": "boolean", "default": True, "description": "Wait for the turn to complete and return the reply. Pass false to dispatch asynchronously and poll riptide_read_session."},
                "timeout_seconds": {"type": "integer", "minimum": 5, "maximum": 600, "default": 180},
            },
        },
    },
]

FALLBACK_MANIFESTS = {
    "t3": T3_TOOLS,
    "riptide": RIPTIDE_TOOLS,
}


def read_token(token_file: Path | None, token_env: str | None) -> str:
    if token_file is not None:
        try:
            return token_file.read_text(encoding="utf-8").strip()
        except OSError:
            return ""
    if token_env:
        return os.environ.get(token_env, "").strip()
    return ""


def health_url_for(rpc_url: str) -> str:
    parts = urllib.parse.urlsplit(rpc_url)
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, "/health", "", ""))


class HTTPBridgeClient:
    def __init__(self, url: str, token_file: Path | None = None, token_env: str | None = None,
                 timeout: float = 240.0, offline_hint: str = "Remote agent bridge is unreachable."):
        self.url = url
        self.token_file = token_file
        self.token_env = token_env
        self.timeout = timeout
        self.offline_hint = offline_hint

    def check_health(self, timeout: float = 2.0) -> tuple[bool, dict | None]:
        try:
            with urllib.request.urlopen(health_url_for(self.url), timeout=timeout) as resp:
                data = json.loads(resp.read(4096).decode("utf-8"))
                return bool(isinstance(data, dict) and data.get("ok") is True), data if isinstance(data, dict) else None
        except Exception:
            return False, None

    def post_rpc(self, method: str, params: dict, timeout: float | None = None) -> dict:
        token = read_token(self.token_file, self.token_env)
        if not token:
            return {"error": "Bridge authentication token is missing or unreadable."}
        body = json.dumps({"method": method, "params": params}, separators=(",", ":")).encode("utf-8")
        request = urllib.request.Request(
            self.url,
            data=body,
            method="POST",
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {token}",
            },
        )
        effective_timeout = self.timeout if timeout is None else max(5.0, float(timeout))
        try:
            with urllib.request.urlopen(request, timeout=effective_timeout) as response:
                raw = response.read(MAX_HTTP_BYTES + 1)
                if len(raw) > MAX_HTTP_BYTES:
                    return {"error": "Bridge response exceeded size limit."}
                return json.loads(raw.decode("utf-8"))
        except urllib.error.HTTPError as exc:
            detail = ""
            try:
                raw = exc.read(8192).decode("utf-8", errors="replace").strip()
                parsed = json.loads(raw)
                if isinstance(parsed, dict) and isinstance(parsed.get("error"), str):
                    detail = parsed["error"]
            except Exception:
                detail = f"HTTP {exc.code}"
            return {"error": detail or f"Bridge returned HTTP {exc.code}."}
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            return {"error": f"{self.offline_hint} ({exc})"}
        except ValueError:
            return {"error": "Bridge returned invalid JSON."}


class PeerRegistry:
    """Loads named workstation peers from a JSON registry file on every request."""

    def __init__(self, peers_file: Path, timeout: float = 240.0):
        self.peers_file = peers_file
        self.timeout = timeout

    def load(self) -> tuple[str | None, dict[str, dict]]:
        if not self.peers_file.is_file():
            return None, {}
        raw = json.loads(self.peers_file.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return None, {}
        peers_raw = raw.get("peers")
        if not isinstance(peers_raw, dict):
            return None, {}
        peers: dict[str, dict] = {}
        for pid, entry in peers_raw.items():
            if not isinstance(pid, str) or not pid.strip() or not isinstance(entry, dict):
                continue
            url = entry.get("url")
            token_file = entry.get("tokenFile")
            if not isinstance(url, str) or not url or not isinstance(token_file, str) or not token_file:
                continue
            name = entry.get("name") if isinstance(entry.get("name"), str) and entry.get("name").strip() else pid
            peers[pid] = {
                "id": pid,
                "name": name.strip(),
                "url": url,
                "tokenFile": Path(token_file),
            }
        default_peer = raw.get("defaultPeer")
        if not isinstance(default_peer, str) or default_peer not in peers:
            default_peer = next(iter(peers), None)
        return default_peer, peers

    def resolve(self, requested: str | None) -> dict:
        default_peer, peers = self.load()
        if not peers:
            raise ValueError("No T3 Code workstation peers are configured.")
        if requested is None or not requested.strip():
            assert default_peer is not None
            return peers[default_peer]
        raw = requested.strip()
        if raw in peers:
            return peers[raw]
        lower = raw.lower()
        for info in peers.values():
            if info["id"].lower() == lower or info["name"].lower() == lower:
                return info
        available = ", ".join(f"{info['name']} ({info['id']})" for info in peers.values())
        raise ValueError(f"Unknown workstation peer '{requested}'. Available peers: {available}")

    def client_for(self, peer: dict) -> HTTPBridgeClient:
        hint = f"{peer['name']} ({peer['id']}) is currently offline (workstation may be asleep or SSH tunnel disconnected)."
        return HTTPBridgeClient(
            url=peer["url"],
            token_file=peer["tokenFile"],
            timeout=self.timeout,
            offline_hint=hint,
        )

    def list_peers_status(self) -> dict:
        default_peer, peers = self.load()
        rows = []
        for pid, info in sorted(peers.items()):
            client = self.client_for(info)
            online, health = client.check_health(timeout=2.0)
            row = {
                "id": pid,
                "name": info["name"],
                "default": pid == default_peer,
                "online": online,
            }
            if health and isinstance(health.get("peerName"), str) and health["peerName"]:
                row["reportedName"] = health["peerName"]
            rows.append(row)
        return {"defaultPeer": default_peer, "peers": rows}


class ProxyMCPServer:
    def __init__(self, name: str, client: HTTPBridgeClient | None, fallback_tools: list[dict],
                 reader, writer, *, peer_registry: PeerRegistry | None = None):
        self.name = name
        self.client = client
        self.peer_registry = peer_registry
        self.fallback_tools = fallback_tools
        self.reader = reader
        self.writer = writer

    def send(self, frame: dict) -> None:
        self.writer.write(json.dumps({"jsonrpc": "2.0", **frame}, separators=(",", ":")).encode("utf-8") + b"\n")
        self.writer.flush()

    def read(self) -> dict | None:
        line = self.reader.readline(MAX_STDIN_BYTES)
        if not line or not line.endswith(b"\n"):
            return None
        return json.loads(line.decode("utf-8"))

    def list_tools(self) -> list[dict]:
        if self.peer_registry is not None:
            return self.fallback_tools
        assert self.client is not None
        reply = self.client.post_rpc("tools/list", {}, timeout=5.0)
        tools = reply.get("tools") if isinstance(reply, dict) else None
        if isinstance(tools, list) and tools:
            return tools
        return self.fallback_tools

    def call_tool(self, name: str, arguments: dict) -> dict:
        if self.peer_registry is not None:
            if name == "t3_list_peers":
                return self.peer_registry.list_peers_status()
            req_args = dict(arguments)
            peer_arg = req_args.pop("peer", None)
            if peer_arg is not None and not isinstance(peer_arg, str):
                return {"error": "peer must be a string."}
            try:
                peer = self.peer_registry.resolve(peer_arg)
            except (ValueError, OSError) as exc:
                return {"error": str(exc)}
            client = self.peer_registry.client_for(peer)
            timeout = client.timeout
            if req_args.get("wait") is not False and isinstance(req_args.get("timeout_seconds"), (int, float)):
                timeout = max(timeout, float(req_args["timeout_seconds"]) + 15.0)
            reply = client.post_rpc("tools/call", {"name": name, "arguments": req_args}, timeout=timeout)
            result = self._unwrap(reply)
            if isinstance(result, dict):
                result = {"peer": {"id": peer["id"], "name": peer["name"]}, **result}
            return result

        assert self.client is not None
        if name == "t3_list_peers":
            online, health = self.client.check_health(timeout=2.0)
            return {
                "defaultPeer": (health or {}).get("peerId") or self.name,
                "peers": [{
                    "id": (health or {}).get("peerId") or self.name,
                    "name": (health or {}).get("peerName") or self.name,
                    "default": True,
                    "online": online,
                }],
            }
        req_args = dict(arguments)
        req_args.pop("peer", None)
        timeout = self.client.timeout
        if req_args.get("wait") is not False and isinstance(req_args.get("timeout_seconds"), (int, float)):
            timeout = max(timeout, float(req_args["timeout_seconds"]) + 15.0)
        reply = self.client.post_rpc("tools/call", {"name": name, "arguments": req_args}, timeout=timeout)
        return self._unwrap(reply)

    @staticmethod
    def _unwrap(reply: dict) -> dict:
        if isinstance(reply, dict) and "result" in reply and isinstance(reply["result"], dict):
            return reply["result"]
        if isinstance(reply, dict) and "error" in reply:
            return {"error": str(reply["error"])}
        return reply if isinstance(reply, dict) else {"error": "Unexpected bridge response."}

    def receive(self, request: dict) -> None:
        method = request.get("method")
        if method is None or "id" not in request:
            return
        request_id = request["id"]
        params = request.get("params") if isinstance(request.get("params"), dict) else {}
        if method == "initialize":
            version = params.get("protocolVersion")
            if version not in ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"):
                version = "2025-06-18"
            result = {
                "protocolVersion": version,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": self.name, "version": "1.0.0"},
            }
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": self.list_tools()}
        elif method == "tools/call":
            tool_name = params.get("name")
            arguments = params.get("arguments")
            if not isinstance(tool_name, str) or not tool_name:
                reply = {"error": "Tool name is required."}
            elif not isinstance(arguments, dict):
                reply = {"error": "Tool arguments must be an object."}
            else:
                reply = self.call_tool(tool_name, arguments)
            result = {
                "content": [{"type": "text", "text": json.dumps(reply, ensure_ascii=False)}],
                "isError": isinstance(reply, dict) and "error" in reply,
            }
        else:
            self.send({"id": request_id, "error": {"code": -32601, "message": "Method unavailable"}})
            return
        self.send({"id": request_id, "result": result})

    def serve(self) -> None:
        while True:
            request = self.read()
            if request is None:
                break
            self.receive(request)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--name", required=True, help="MCP server name")
    parser.add_argument("--url", help="Loopback HTTP RPC endpoint (single-target mode)")
    parser.add_argument("--token-file", type=Path, help="Absolute path to mode-0600 bearer token file")
    parser.add_argument("--token-env", help="Environment variable holding bearer token")
    parser.add_argument("--peers-file", type=Path, help="Absolute path to multi-peer JSON registry file")
    parser.add_argument("--fallback-manifest", choices=sorted(FALLBACK_MANIFESTS), required=True)
    parser.add_argument("--timeout", type=float, default=240.0, help="HTTP request timeout in seconds")
    parser.add_argument("--offline-hint", default="Remote agent bridge is currently offline.")
    args = parser.parse_args(argv)

    if args.peers_file is not None:
        if not args.peers_file.is_absolute():
            parser.error("--peers-file must be an absolute path.")
        server = ProxyMCPServer(
            name=args.name,
            client=None,
            peer_registry=PeerRegistry(args.peers_file, timeout=args.timeout),
            fallback_tools=FALLBACK_MANIFESTS[args.fallback_manifest],
            reader=sys.stdin.buffer,
            writer=sys.stdout.buffer,
        )
    else:
        if not args.url:
            parser.error("Provide --url or --peers-file.")
        if args.token_file is None and not args.token_env:
            parser.error("Provide --token-file or --token-env with --url.")
        if args.token_file is not None and not args.token_file.is_absolute():
            parser.error("--token-file must be an absolute path.")
        client = HTTPBridgeClient(
            url=args.url,
            token_file=args.token_file,
            token_env=args.token_env,
            timeout=args.timeout,
            offline_hint=args.offline_hint,
        )
        server = ProxyMCPServer(
            name=args.name,
            client=client,
            fallback_tools=FALLBACK_MANIFESTS[args.fallback_manifest],
            reader=sys.stdin.buffer,
            writer=sys.stdout.buffer,
        )
    server.serve()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
