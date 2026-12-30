#!/usr/bin/env python3
"""Loopback HTTP bridge exposing the local T3 Code CLI to remote Riptide agents.

Runs on the user's workstation (loopback only, e.g. 127.0.0.1:8791) and is
reached by Riptide VPS agents through the unified SSH tunnel. Every RPC call
must present a valid Bearer token matching a mode-0600 local token file.
"""

from __future__ import annotations

import argparse
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mcp_http_bridge import T3_TOOLS

MAX_BODY_BYTES = 512 * 1024
MAX_OUTPUT_CHARS = 120_000


def load_token(path: Path) -> str:
    info = path.stat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or (info.st_mode & 0o077):
        raise ValueError(f"Token file must be owned by current user with mode 0600: {path}")
    token = path.read_text(encoding="utf-8").strip()
    if len(token) < 24:
        raise ValueError(f"Token file is too short: {path}")
    return token


def load_projects_config(path: Path | None) -> list[dict]:
    if path is None or not path.is_file():
        return []
    raw = json.loads(path.read_text(encoding="utf-8"))
    projects = raw.get("projects") if isinstance(raw, dict) else raw
    if not isinstance(projects, list):
        return []
    cleaned = []
    for item in projects:
        if not isinstance(item, dict):
            continue
        workspace = item.get("workspaceRoot") or item.get("path")
        title = item.get("title") or (Path(workspace).name if isinstance(workspace, str) and workspace else None)
        project_id = item.get("id")
        if isinstance(workspace, str) and workspace:
            cleaned.append({
                "id": project_id if isinstance(project_id, str) else None,
                "title": title if isinstance(title, str) else Path(workspace).name,
                "workspaceRoot": workspace,
            })
    return cleaned


class T3BridgeService:
    def __init__(
        self,
        t3_bin: Path,
        config_path: Path | None = None,
        base_dir: Path | None = None,
        *,
        peer_id: str = "local-workstation",
        peer_name: str = "Local Workstation",
    ):
        self.t3_bin = t3_bin
        self.config_path = config_path
        self.base_dir = base_dir
        self.peer_id = peer_id
        self.peer_name = peer_name

    def _projects(self) -> list[dict]:
        return load_projects_config(self.config_path)

    @staticmethod
    def _validate_operand(label: str, value: object, *, allow_leading_dash: bool = False) -> str:
        if not isinstance(value, str):
            raise ValueError(f"{label} must be a string.")
        cleaned = value.strip()
        if not cleaned:
            raise ValueError(f"{label} must be non-empty.")
        if "\x00" in cleaned or "\r" in cleaned or "\n" in cleaned:
            raise ValueError(f"{label} contains unsupported control characters.")
        if not allow_leading_dash and cleaned.startswith("-"):
            raise ValueError(f"{label} must not start with '-'.")
        return cleaned

    def _resolve_project(self, value: str) -> str:
        raw = self._validate_operand("project", value)
        projects = self._projects()
        lower = raw.lower()
        raw_real = os.path.realpath(raw) if os.path.isabs(raw) else None
        for item in projects:
            workspace_root = str(item.get("workspaceRoot") or "").strip()
            if not workspace_root or workspace_root.startswith("-"):
                continue
            if item.get("id") == raw or str(item.get("title", "")).lower() == lower:
                return workspace_root
            if workspace_root == raw:
                return workspace_root
            if raw_real is not None and os.path.isabs(workspace_root) and os.path.realpath(workspace_root) == raw_real:
                return workspace_root
        if self.config_path is not None:
            raise ValueError(f"Project {raw!r} is not in the configured allowlist.")
        return raw

    def _run_t3(self, args: list[str], *, stdin_text: str | None = None, timeout: float = 180.0) -> tuple[int, str, str]:
        run_args = list(args)
        if self.base_dir is not None:
            base_flags = ["--base-dir", str(self.base_dir)]
            if "--" in run_args:
                sep = run_args.index("--")
                run_args = run_args[:sep] + base_flags + run_args[sep:]
            else:
                run_args.extend(base_flags)
        cmd = [str(self.t3_bin), *run_args]
        try:
            proc = subprocess.run(
                cmd,
                input=stdin_text,
                text=True,
                capture_output=True,
                timeout=timeout,
            )
            return proc.returncode, proc.stdout, proc.stderr
        except subprocess.TimeoutExpired:
            raise TimeoutError(f"T3 Code CLI timed out after {int(timeout)}s.")

    @staticmethod
    def _parse_json_output(stdout: str, stderr: str, returncode: int) -> dict | list:
        text = stdout.strip()
        if text:
            try:
                parsed = json.loads(text)
                if isinstance(parsed, (dict, list)):
                    return parsed
            except ValueError:
                pass
        if returncode != 0:
            detail = stderr.strip() or text or f"t3 exited with status {returncode}"
            raise RuntimeError(detail[:4000])
        return {"text": text[:MAX_OUTPUT_CHARS]}

    def call_tool(self, name: str, arguments: dict) -> dict:
        try:
            if name == "t3_list_peers":
                return {
                    "defaultPeer": self.peer_id,
                    "peers": [
                        {
                            "id": self.peer_id,
                            "name": self.peer_name,
                            "default": True,
                            "online": True,
                        }
                    ],
                }

            if name == "t3_list_projects":
                return {"projects": self._projects()}

            if name == "t3_list_threads":
                project = arguments.get("project")
                if not isinstance(project, str) or not project.strip():
                    return {"error": "project is required."}
                limit = arguments.get("limit", 20)
                if type(limit) is not int or not 1 <= limit <= 50:
                    return {"error": "limit must be an integer between 1 and 50."}
                resolved = self._resolve_project(project)
                rc, out, err = self._run_t3(["thread", "list", "--project", resolved, "--json"], timeout=30.0)
                parsed = self._parse_json_output(out, err, rc)
                if isinstance(parsed, list):
                    trimmed = [
                        {
                            "threadId": item.get("threadId"),
                            "title": item.get("title"),
                            "status": item.get("status"),
                            "link": item.get("link"),
                            "model": item.get("model"),
                            "providerInstanceId": item.get("providerInstanceId"),
                            "updatedAt": item.get("updatedAt"),
                            "settled": item.get("settled"),
                        }
                        for item in parsed[:limit]
                        if isinstance(item, dict)
                    ]
                    return {"project": resolved, "threads": trimmed}
                return {"project": resolved, "result": parsed}

            if name == "t3_read_thread":
                thread_id = arguments.get("thread_id")
                if not isinstance(thread_id, str) or not thread_id.strip():
                    return {"error": "thread_id is required."}
                clean_tid = self._validate_operand("thread_id", thread_id)
                messages = arguments.get("messages", 10)
                if type(messages) is not int or not 1 <= messages <= 50:
                    return {"error": "messages must be an integer between 1 and 50."}
                rc, out, err = self._run_t3(
                    ["thread", "show", "--messages", str(messages), "--json", "--", clean_tid],
                    timeout=30.0,
                )
                parsed = self._parse_json_output(out, err, rc)
                return {"thread": parsed}

            if name == "t3_start_thread":
                project = arguments.get("project")
                message = arguments.get("message")
                if not isinstance(project, str) or not project.strip():
                    return {"error": "project is required."}
                if not isinstance(message, str) or not message.strip():
                    return {"error": "message is required."}
                wait = arguments.get("wait", True)
                if not isinstance(wait, bool):
                    return {"error": "wait must be a boolean."}
                timeout_seconds = arguments.get("timeout_seconds", 180)
                if type(timeout_seconds) is not int or not 5 <= timeout_seconds <= 600:
                    return {"error": "timeout_seconds must be an integer between 5 and 600."}

                resolved = self._resolve_project(project)
                cmd = ["thread", "start", "--json"]
                title = arguments.get("title")
                if isinstance(title, str) and title.strip():
                    cmd.extend(["--title", self._validate_operand("title", title)])
                worktree = arguments.get("worktree")
                if isinstance(worktree, str) and worktree.strip():
                    cmd.extend(["--worktree", self._validate_operand("worktree", worktree)])
                branch = arguments.get("branch")
                if isinstance(branch, str) and branch.strip():
                    cmd.extend(["--branch", self._validate_operand("branch", branch)])
                provider = arguments.get("provider")
                model = arguments.get("model")
                if provider or model:
                    if not (isinstance(provider, str) and provider.strip() and isinstance(model, str) and model.strip()):
                        return {"error": "provider and model must be specified together."}
                    cmd.extend([
                        "--provider", self._validate_operand("provider", provider),
                        "--model", self._validate_operand("model", model),
                    ])
                if wait:
                    cmd.append("--wait")
                cmd.extend(["--", resolved, "-"])

                rc, out, err = self._run_t3(cmd, stdin_text=message, timeout=float(timeout_seconds))
                parsed = self._parse_json_output(out, err, rc)
                return {
                    "ok": rc in (0, 2),
                    "waitingForUser": rc == 2,
                    "project": resolved,
                    "result": parsed,
                }

            if name == "t3_send_message":
                thread_id = arguments.get("thread_id")
                message = arguments.get("message")
                if not isinstance(thread_id, str) or not thread_id.strip():
                    return {"error": "thread_id is required."}
                clean_tid = self._validate_operand("thread_id", thread_id)
                if not isinstance(message, str) or not message.strip():
                    return {"error": "message is required."}
                wait = arguments.get("wait", True)
                if not isinstance(wait, bool):
                    return {"error": "wait must be a boolean."}
                timeout_seconds = arguments.get("timeout_seconds", 180)
                if type(timeout_seconds) is not int or not 5 <= timeout_seconds <= 600:
                    return {"error": "timeout_seconds must be an integer between 5 and 600."}

                cmd = ["thread", "send", "--json"]
                if wait:
                    cmd.append("--wait")
                cmd.extend(["--", clean_tid, "-"])

                rc, out, err = self._run_t3(cmd, stdin_text=message, timeout=float(timeout_seconds))
                parsed = self._parse_json_output(out, err, rc)
                return {
                    "ok": rc in (0, 2),
                    "waitingForUser": rc == 2,
                    "threadId": clean_tid,
                    "result": parsed,
                }

            return {"error": f"Unknown tool: {name}"}
        except (ValueError, TimeoutError, RuntimeError, OSError) as exc:
            return {"error": str(exc)}


def make_handler(service: T3BridgeService, token: str, *, peer_id: str | None = None,
                 peer_name: str | None = None):
    resolved_peer_id = peer_id if peer_id is not None else service.peer_id
    resolved_peer_name = peer_name if peer_name is not None else service.peer_name
    service.peer_id = resolved_peer_id
    service.peer_name = resolved_peer_name
    expected = f"Bearer {token}".encode("utf-8")

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            # Keep logs quiet and never print auth headers or prompt bodies.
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
                self._send_json(200, {
                    "ok": True,
                    "service": "t3-bridge",
                    "peerId": resolved_peer_id,
                    "peerName": resolved_peer_name,
                })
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
                self._send_json(200, {"tools": T3_TOOLS})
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
    parser.add_argument("--port", type=int, default=8791)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--t3-bin", type=Path, default=Path.home() / ".t3" / "bin" / "t3")
    parser.add_argument("--config", type=Path, help="Optional JSON file with known T3 projects")
    parser.add_argument("--base-dir", type=Path, help="Optional T3CODE_HOME override")
    parser.add_argument("--peer-id", default="local-workstation", help="Stable identifier for this workstation peer")
    parser.add_argument("--peer-name", default="Local Workstation", help="Human-readable name for this workstation peer")
    args = parser.parse_args(argv)

    if args.host not in ("127.0.0.1", "::1", "localhost"):
        parser.error("--host must be a loopback address.")

    token = load_token(args.token_file)
    service = T3BridgeService(
        args.t3_bin,
        config_path=args.config,
        base_dir=args.base_dir,
        peer_id=args.peer_id,
        peer_name=args.peer_name,
    )
    server = ThreadingHTTPServer(
        (args.host, args.port),
        make_handler(service, token, peer_id=args.peer_id, peer_name=args.peer_name),
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
