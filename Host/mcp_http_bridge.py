#!/usr/bin/env python3
"""Stdio MCP server that proxies tool calls to a loopback HTTP agent bridge.

Speaks standard MCP JSON-RPC over stdio (compatible with T3 Code, Hermes, Codex
App Server, and Antigravity ACP) and forwards `tools/list` and `tools/call` to
an authenticated loopback HTTP bridge (`POST /rpc`).

When the remote bridge is temporarily unreachable (for example, when the user's
laptop is asleep or the SSH tunnel is reconnecting), `tools/list` still returns
a fallback tool manifest so MCP hosts do not fail startup or enter backoff, and
`tools/call` returns a structured offline error.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
import urllib.error
import urllib.request

MAX_STDIN_BYTES = 2 * 1024 * 1024
MAX_HTTP_BYTES = 4 * 1024 * 1024

T3_TOOLS = [
    {
        "name": "t3_list_projects",
        "description": "List T3 Code projects configured on the user's local laptop.",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "t3_list_threads",
        "description": "List recent T3 Code threads in a local laptop project (newest first).",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["project"],
            "additionalProperties": False,
            "properties": {
                "project": {"type": "string", "description": "Project title (e.g. 'riptide'), project ID, or absolute workspace path on the laptop."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 20},
            },
        },
    },
    {
        "name": "t3_read_thread",
        "description": "Read a local laptop T3 Code thread's status and latest messages.",
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["thread_id"],
            "additionalProperties": False,
            "properties": {
                "thread_id": {"type": "string", "description": "T3 Code thread ID."},
                "messages": {"type": "integer", "minimum": 1, "maximum": 50, "default": 10},
            },
        },
    },
    {
        "name": "t3_start_thread",
        "description": "Start a new T3 Code thread on the user's local laptop, optionally waiting for its reply.",
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["project", "message"],
            "additionalProperties": False,
            "properties": {
                "project": {"type": "string", "description": "Project title (e.g. 'riptide'), project ID, or absolute workspace path on the laptop."},
                "message": {"type": "string", "description": "Prompt to send to the local T3 Code agent."},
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
        "description": "Send a follow-up message to an existing T3 Code thread on the user's local laptop.",
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["thread_id", "message"],
            "additionalProperties": False,
            "properties": {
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
        "description": "List the Riptide VPS Hermes agent profiles available on the VPS.",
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
                "profile": {"type": "string", "description": "Riptide agent profile ID (e.g. 'default', 'rack', 'sable-house')."},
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
                "profile": {"type": "string", "description": "Riptide agent profile ID."},
                "session_id": {"type": "string", "description": "Session ID to read. Omit to read the profile's main Riptide chat."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 20},
            },
        },
    },
    {
        "name": "riptide_send_message",
        "description": "Invoke a Riptide VPS agent profile in its main chat, a specific session, or a new session, and return its reply.",
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False, "openWorldHint": False},
        "inputSchema": {
            "type": "object",
            "required": ["profile", "message"],
            "additionalProperties": False,
            "properties": {
                "profile": {"type": "string", "description": "Riptide agent profile ID (e.g. 'default', 'rack', 'sable-house')."},
                "message": {"type": "string", "description": "Message to send to the Riptide VPS agent."},
                "session_id": {"type": "string", "description": "Existing session ID. Omit to use the profile's main Riptide chat unless new_session is true."},
                "new_session": {"type": "boolean", "default": False, "description": "Create a fresh session instead of messaging an existing one."},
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
        return token_file.read_text(encoding="utf-8").strip()
    if token_env:
        return os.environ.get(token_env, "").strip()
    return ""


class HTTPBridgeClient:
    def __init__(self, url: str, token_file: Path | None = None, token_env: str | None = None,
                 timeout: float = 240.0, offline_hint: str = "Remote agent bridge is unreachable."):
        self.url = url
        self.token_file = token_file
        self.token_env = token_env
        self.timeout = timeout
        self.offline_hint = offline_hint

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


class ProxyMCPServer:
    def __init__(self, name: str, client: HTTPBridgeClient, fallback_tools: list[dict],
                 reader, writer):
        self.name = name
        self.client = client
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
        reply = self.client.post_rpc("tools/list", {}, timeout=5.0)
        tools = reply.get("tools") if isinstance(reply, dict) else None
        if isinstance(tools, list) and tools:
            return tools
        return self.fallback_tools

    def call_tool(self, name: str, arguments: dict) -> dict:
        timeout = self.client.timeout
        if isinstance(arguments, dict) and isinstance(arguments.get("timeout_seconds"), (int, float)):
            timeout = max(timeout, float(arguments["timeout_seconds"]) + 15.0)
        reply = self.client.post_rpc("tools/call", {"name": name, "arguments": arguments}, timeout=timeout)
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
    parser.add_argument("--url", required=True, help="Loopback HTTP RPC endpoint (e.g. http://127.0.0.1:8791/rpc)")
    parser.add_argument("--token-file", type=Path, help="Absolute path to mode-0600 bearer token file")
    parser.add_argument("--token-env", help="Environment variable holding bearer token")
    parser.add_argument("--fallback-manifest", choices=sorted(FALLBACK_MANIFESTS), required=True)
    parser.add_argument("--timeout", type=float, default=240.0, help="HTTP request timeout in seconds")
    parser.add_argument("--offline-hint", default="Remote agent bridge is currently offline.")
    args = parser.parse_args(argv)

    if args.token_file is None and not args.token_env:
        parser.error("Provide --token-file or --token-env.")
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
