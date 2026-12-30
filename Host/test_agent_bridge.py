"""Tests for the two-way Riptide VPS <-> local T3 Code agent MCP bridge."""

from __future__ import annotations

import asyncio
from http.server import ThreadingHTTPServer
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request

HOST = Path(__file__).resolve().parent
sys.path.insert(0, str(HOST))

import mcp_http_bridge
import riptide_bridge_server
import t3_bridge_server


def _load_deploy_module(filename: str):
    path = HOST / "deploy" / filename
    spec = importlib.util.spec_from_file_location(filename.replace("-", "_").removesuffix(".py"), path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


FAKE_T3_SCRIPT = """#!/usr/bin/env python3
import json, sys

args = sys.argv[1:]
if args[:2] == ["thread", "list"]:
    proj = args[args.index("--project") + 1]
    print(json.dumps([
        {"threadId": "thr-1", "title": "Main", "status": "idle", "link": "https://app.t3.codes/threads/e/thr-1",
         "model": "gemini-4-neon", "providerInstanceId": "antigravity", "updatedAt": "2026-12-08T18:00:00Z", "settled": False,
         "echoProject": proj}
    ]))
elif args[:2] == ["thread", "show"]:
    tid = args[-1]
    print(json.dumps({"threadId": tid, "status": "completed", "messages": [{"role": "assistant", "text": "done"}]}))
elif args[:2] == ["thread", "start"]:
    prompt = sys.stdin.read()
    proj = args[-2]
    print(json.dumps({"threadId": "thr-new", "project": proj, "reply": f"started:{prompt}", "argv": args}))
elif args[:2] == ["thread", "send"]:
    prompt = sys.stdin.read()
    tid = args[-2]
    print(json.dumps({"threadId": tid, "reply": f"sent:{prompt}", "argv": args}))
else:
    print("unknown", file=sys.stderr)
    sys.exit(1)
"""


class T3BridgeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="riptide-t3-bridge-test-")
        self.root = Path(self.tmp.name)
        self.token = "a" * 64
        self.token_file = self.root / "t3.token"
        self.token_file.write_text(self.token + "\n", encoding="utf-8")
        os.chmod(self.token_file, 0o600)

        self.fake_t3 = self.root / "t3"
        self.fake_t3.write_text(FAKE_T3_SCRIPT, encoding="utf-8")
        os.chmod(self.fake_t3, 0o755)

        self.config_file = self.root / "t3-bridge.json"
        self.config_file.write_text(
            json.dumps({"projects": [{"id": "proj-1", "title": "riptide", "workspaceRoot": "/Users/test/web/riptide"}]}),
            encoding="utf-8",
        )

        service = t3_bridge_server.T3BridgeService(self.fake_t3, config_path=self.config_file)
        self.httpd = ThreadingHTTPServer(
            ("127.0.0.1", 0),
            t3_bridge_server.make_handler(service, self.token, peer_id="skye-laptop", peer_name="Skye's Laptop"),
        )
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2.0)
        self.tmp.cleanup()

    def test_health_and_auth_enforcement(self):
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/health", timeout=5) as resp:
            self.assertEqual(
                json.loads(resp.read()),
                {"ok": True, "service": "t3-bridge", "peerId": "skye-laptop", "peerName": "Skye's Laptop"},
            )

        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/rpc",
            data=b'{"method":"tools/list","params":{}}',
            method="POST",
            headers={"Content-Type": "application/json", "Authorization": "Bearer wrong"},
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            urllib.request.urlopen(req, timeout=5)
        self.assertEqual(ctx.exception.code, 401)

    def test_direct_rpc_t3_list_peers_returns_local_peer(self):
        client = mcp_http_bridge.HTTPBridgeClient(
            url=f"http://127.0.0.1:{self.port}/rpc",
            token_file=self.token_file,
        )
        listed = client.post_rpc("tools/list", {})
        names = [t["name"] for t in listed["tools"]]
        self.assertIn("t3_list_peers", names)

        reply = client.post_rpc("tools/call", {"name": "t3_list_peers", "arguments": {}})
        self.assertEqual(
            reply["result"],
            {
                "defaultPeer": "skye-laptop",
                "peers": [
                    {
                        "id": "skye-laptop",
                        "name": "Skye's Laptop",
                        "default": True,
                        "online": True,
                    }
                ],
            },
        )

    def test_stdio_proxy_end_to_end(self):
        client = mcp_http_bridge.HTTPBridgeClient(
            url=f"http://127.0.0.1:{self.port}/rpc",
            token_file=self.token_file,
        )
        frames = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "t3_list_projects", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
             "params": {"name": "t3_start_thread", "arguments": {"project": "riptide", "message": "hello\nworld"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call",
             "params": {"name": "t3_send_message", "arguments": {"thread_id": "thr-1", "message": "follow up"}}},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call",
             "params": {"name": "t3_read_thread", "arguments": {"thread_id": "thr-1", "messages": 5}}},
        ]
        reader = io.BytesIO(("".join(json.dumps(f) + "\n" for f in frames)).encode("utf-8"))
        writer = io.BytesIO()
        server = mcp_http_bridge.ProxyMCPServer("t3-local", client, mcp_http_bridge.T3_TOOLS, reader, writer)
        server.serve()

        responses = {r["id"]: r["result"] for r in (json.loads(line) for line in writer.getvalue().decode().splitlines())}
        self.assertEqual(responses[1]["serverInfo"]["name"], "t3-local")
        self.assertEqual(len(responses[2]["tools"]), len(mcp_http_bridge.T3_TOOLS))

        projects_reply = json.loads(responses[3]["content"][0]["text"])
        self.assertEqual(projects_reply["projects"][0]["title"], "riptide")

        start_reply = json.loads(responses[4]["content"][0]["text"])
        self.assertTrue(start_reply["ok"])
        self.assertEqual(start_reply["project"], "/Users/test/web/riptide")
        self.assertEqual(start_reply["result"]["reply"], "started:hello\nworld")

        send_reply = json.loads(responses[5]["content"][0]["text"])
        self.assertEqual(send_reply["result"]["reply"], "sent:follow up")

        read_reply = json.loads(responses[6]["content"][0]["text"])
        self.assertEqual(read_reply["thread"]["threadId"], "thr-1")

    def test_offline_fallback_manifest_and_error(self):
        client = mcp_http_bridge.HTTPBridgeClient(
            url="http://127.0.0.1:1/rpc",
            token_file=self.token_file,
            offline_hint="Laptop is asleep",
        )
        frames = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "t3_list_projects", "arguments": {}}},
        ]
        reader = io.BytesIO(("".join(json.dumps(f) + "\n" for f in frames)).encode("utf-8"))
        writer = io.BytesIO()
        server = mcp_http_bridge.ProxyMCPServer("t3-local", client, mcp_http_bridge.T3_TOOLS, reader, writer)
        server.serve()

        responses = {r["id"]: r["result"] for r in (json.loads(line) for line in writer.getvalue().decode().splitlines())}
        self.assertEqual(len(responses[1]["tools"]), len(mcp_http_bridge.T3_TOOLS))
        self.assertTrue(responses[2]["isError"])
        self.assertIn("Laptop is asleep", responses[2]["content"][0]["text"])

    def test_multi_peer_registry_routing_by_id_and_display_name(self):
        peers_file = self.root / "t3-peers.json"
        peers_file.write_text(json.dumps({
            "defaultPeer": "skye-laptop",
            "peers": {
                "skye-laptop": {
                    "name": "Skye's Laptop",
                    "url": f"http://127.0.0.1:{self.port}/rpc",
                    "tokenFile": str(self.token_file),
                },
                "eric-laptop": {
                    "name": "Eric's Laptop",
                    "url": "http://127.0.0.1:1/rpc",
                    "tokenFile": str(self.token_file),
                },
            },
        }), encoding="utf-8")

        registry = mcp_http_bridge.PeerRegistry(peers_file)
        frames = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "t3_list_peers", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
             "params": {"name": "t3_list_projects", "arguments": {"peer": "Skye's Laptop"}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
             "params": {"name": "t3_list_projects", "arguments": {"peer": "eric-laptop"}}},
        ]
        reader = io.BytesIO(("".join(json.dumps(f) + "\n" for f in frames)).encode("utf-8"))
        writer = io.BytesIO()
        server = mcp_http_bridge.ProxyMCPServer("t3-local", None, mcp_http_bridge.T3_TOOLS, reader, writer, peer_registry=registry)
        server.serve()

        responses = {r["id"]: r["result"] for r in (json.loads(line) for line in writer.getvalue().decode().splitlines())}
        peers_reply = json.loads(responses[1]["content"][0]["text"])
        by_id = {p["id"]: p for p in peers_reply["peers"]}
        self.assertTrue(by_id["skye-laptop"]["online"])
        self.assertEqual(by_id["skye-laptop"]["name"], "Skye's Laptop")
        self.assertFalse(by_id["eric-laptop"]["online"])

        skye_projects = json.loads(responses[2]["content"][0]["text"])
        self.assertEqual(skye_projects["peer"], {"id": "skye-laptop", "name": "Skye's Laptop"})
        self.assertEqual(skye_projects["projects"][0]["title"], "riptide")

        self.assertTrue(responses[3]["isError"])
        self.assertIn("Eric's Laptop (eric-laptop)", responses[3]["content"][0]["text"])

    def test_h2_005_allowlist_fail_closed_option_injection_blocked_and_base_dir_wired(self):
        # 1. Fail closed when --config allowlist is active: unlisted paths MUST be rejected
        service = t3_bridge_server.T3BridgeService(
            self.fake_t3,
            config_path=self.config_file,
            base_dir=self.root / ".t3-data",
        )
        for unlisted in ("/etc", "/Users/test/.ssh", "/Users/test/web/unlisted"):
            res = service.call_tool("t3_list_threads", {"project": unlisted})
            self.assertIn("error", res)
            self.assertIn("allowlist", res["error"].lower())
            start_res = service.call_tool("t3_start_thread", {"project": unlisted, "message": "hi"})
            self.assertIn("error", start_res)
            self.assertIn("allowlist", start_res["error"].lower())

        # 2. Leading '-' operands rejected across project, thread_id, and flags (blocks --base-dir=... injection)
        for bad_call in (
            ("t3_list_threads", {"project": "--base-dir=/tmp/evil"}),
            ("t3_read_thread", {"thread_id": "--base-dir=/tmp/evil"}),
            ("t3_send_message", {"thread_id": "-x", "message": "hi"}),
            ("t3_start_thread", {"project": "riptide", "message": "hi", "branch": "--exec=evil"}),
            ("t3_start_thread", {"project": "riptide", "message": "hi", "worktree": "-f"}),
            ("t3_start_thread", {"project": "riptide", "message": "hi", "title": "--flag"}),
            ("t3_start_thread", {"project": "riptide", "message": "hi", "provider": "-p", "model": "m"}),
        ):
            name, args = bad_call
            with self.subTest(name=name, args=args):
                res = service.call_tool(name, args)
                self.assertIn("error", res)

        # 3. Valid calls place --base-dir BEFORE '--' and positional operands AFTER '--'
        started = service.call_tool("t3_start_thread", {"project": "riptide", "message": "ok"})
        self.assertTrue(started["ok"], started)
        argv = started["result"]["argv"]
        self.assertIn("--", argv)
        sep = argv.index("--")
        self.assertIn("--base-dir", argv[:sep])
        self.assertEqual(argv[sep + 1:], ["/Users/test/web/riptide", "-"])

        sent = service.call_tool("t3_send_message", {"thread_id": "thr-1", "message": "next"})
        self.assertTrue(sent["ok"], sent)
        send_argv = sent["result"]["argv"]
        self.assertIn("--", send_argv)
        send_sep = send_argv.index("--")
        self.assertIn("--base-dir", send_argv[:send_sep])
        self.assertEqual(send_argv[send_sep + 1:], ["thr-1", "-"])

        # 4. install-mac-t3-bridge.py passes explicit --base-dir in LaunchAgent ProgramArguments
        mod = _load_deploy_module("install-mac-t3-bridge.py")
        plist = mod.build_launch_agent_plist(
            label="app.riptide.t3-bridge",
            python_bin=Path("/usr/bin/python3"),
            server_script=Path("/tmp/t3_bridge_server.py"),
            token_file=Path("/tmp/t3.token"),
            config_file=Path("/tmp/t3.json"),
            t3_bin=Path("/tmp/t3"),
            port=8791,
            log_dir=Path("/tmp/logs"),
            base_dir=Path("/Users/test/.t3"),
        )
        prog = plist["ProgramArguments"]
        self.assertIn("--base-dir", prog)
        self.assertEqual(prog[prog.index("--base-dir") + 1], "/Users/test/.t3")


class RiptideBridgeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="riptide-vps-bridge-test-")
        self.root = Path(self.tmp.name)
        self.sock_path = self.root / "daemon.sock"
        self.token = "b" * 64
        self.token_file = self.root / "riptide.token"
        self.token_file.write_text(self.token + "\n", encoding="utf-8")
        os.chmod(self.token_file, 0o600)

        self.daemon_cfg = self.root / "acp-daemon.json"
        self.daemon_cfg.write_text(json.dumps({
            "profiles": [
                {"workspace": "/root/.hermes", "command": ["/root/.local/bin/hermes-acp"]},
                {"workspace": "/root/.hermes/profiles/rack/workspace", "command": ["/root/.local/bin/hermes", "-p", "rack", "acp"]},
            ]
        }), encoding="utf-8")

        self.manifest = self.root / "manifest.json"
        self.manifest.write_text(json.dumps({
            "targets": {
                "rack": {"name": "RACK", "workspace": "/root/.hermes/profiles/rack/workspace", "mainSessionID": "sess-rack-main"},
            }
        }), encoding="utf-8")

        self._loop = asyncio.new_event_loop()
        self._ready = threading.Event()
        self._release_slow_turn = threading.Event()
        self._slow_turn_started = threading.Event()
        self._config_calls: list[tuple[str, str, str]] = []
        self._stop_event = None
        self._server_thread = threading.Thread(target=self._run_mock_daemon, daemon=True)
        self._server_thread.start()
        self._ready.wait(timeout=5)

        self.service = riptide_bridge_server.RiptideBridgeService(self.sock_path, self.daemon_cfg, self.manifest)
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), riptide_bridge_server.make_handler(self.service, self.token))
        self.port = self.httpd.server_address[1]
        self.http_thread = threading.Thread(target=self.httpd.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        self.http_thread.start()

    def tearDown(self):
        self._release_slow_turn.set()
        self.service.wait_background_turns(timeout=5.0)
        self.httpd.shutdown()
        self.httpd.server_close()
        self.http_thread.join(timeout=2.0)
        if self._stop_event is not None:
            self._loop.call_soon_threadsafe(self._stop_event.set)
        self._server_thread.join(timeout=5)
        self._loop.close()
        self.tmp.cleanup()

    def _run_mock_daemon(self):
        asyncio.set_event_loop(self._loop)

        async def handle_client(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
            state = {
                "runtime": "antigravity_acp",
                "antigravity_model": "gemini-4-neon",
                "antigravity_thought_level": "high",
                "codex_model": "openai-codex:gpt-6-luna",
                "reasoning_effort": "medium",
            }

            def current_config_options() -> list[dict]:
                opts = [
                    {
                        "id": "execution_runtime",
                        "name": "Execution runtime",
                        "category": "other",
                        "type": "select",
                        "currentValue": state["runtime"],
                        "options": [
                            {"value": "codex_app_server", "name": "Codex"},
                            {"value": "antigravity_acp", "name": "Google Antigravity"},
                        ],
                    }
                ]
                if state["runtime"] == "antigravity_acp":
                    opts.extend([
                        {
                            "id": "antigravity_model",
                            "name": "Model",
                            "category": "model",
                            "type": "select",
                            "currentValue": state["antigravity_model"],
                            "options": [
                                {"value": "gemini-4-neon", "name": "Gemini Neon"},
                                {"value": "gemini-4-carbon", "name": "Gemini Carbon"},
                                {"value": "claude-opus-5-5", "name": "Claude Opus 5.5"},
                            ],
                        },
                        {
                            "id": "antigravity_thought_level",
                            "name": "Thinking Level",
                            "category": "thought_level",
                            "type": "select",
                            "currentValue": state["antigravity_thought_level"],
                            "options": [
                                {"value": "low", "name": "Low"},
                                {"value": "medium", "name": "Medium"},
                                {"value": "high", "name": "High"},
                                {"value": "xhigh", "name": "Extra"},
                            ],
                        },
                    ])
                else:
                    opts.extend([
                        {
                            "id": "model",
                            "name": "Model",
                            "category": "model",
                            "type": "select",
                            "currentValue": state["codex_model"],
                            "options": [
                                {"value": "openai-codex:gpt-6.3-astra", "name": "ChatGPT or Codex Subscription · gpt-6.3-astra"},
                                {"value": "openai-codex:gpt-6-luna", "name": "ChatGPT or Codex Subscription · gpt-6-luna"},
                            ],
                        },
                        {
                            "id": "reasoning_effort",
                            "name": "Reasoning",
                            "category": "thought_level",
                            "type": "select",
                            "currentValue": state["reasoning_effort"],
                            "options": [
                                {"value": "low", "name": "Low"},
                                {"value": "medium", "name": "Medium"},
                                {"value": "high", "name": "High"},
                                {"value": "xhigh", "name": "Extra High"},
                            ],
                        },
                    ])
                return opts

            try:
                first = await reader.readline()
                header = json.loads(first.decode("utf-8"))
                assert header["operation"] == "attach"
                writer.write(b'{"ok":true,"warm":true}\n')
                await writer.drain()
                while line := await reader.readline():
                    req = json.loads(line.decode("utf-8"))
                    method = req.get("method")
                    rid = req.get("id")
                    params = req.get("params") or {}
                    if method == "initialize":
                        out = {"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1}}
                    elif method == "session/list":
                        out = {"jsonrpc": "2.0", "id": rid, "result": {
                            "sessions": [{"sessionId": "sess-rack-main", "title": "Main", "cwd": header["workspace"]}]
                        }}
                    elif method == "session/new":
                        out = {"jsonrpc": "2.0", "id": rid, "result": {
                            "sessionId": "sess-created-1",
                            "configOptions": current_config_options(),
                        }}
                    elif method == "session/load":
                        for role_evt, text in (("user_message_chunk", "hi"), ("agent_message_chunk", "hello back")):
                            notif = {"jsonrpc": "2.0", "method": "session/update", "params": {
                                "sessionId": params["sessionId"],
                                "update": {"sessionUpdate": role_evt, "content": {"type": "text", "text": text}},
                            }}
                            writer.write(json.dumps(notif).encode() + b"\n")
                        out = {"jsonrpc": "2.0", "id": rid, "result": {
                            "configOptions": current_config_options(),
                        }}
                    elif method == "session/set_config_option":
                        cid = params.get("configId")
                        val = params.get("value")
                        self._config_calls.append((params.get("sessionId"), cid, val))
                        if cid == "execution_runtime":
                            state["runtime"] = val
                        elif cid == "antigravity_model":
                            state["antigravity_model"] = val
                        elif cid == "antigravity_thought_level":
                            state["antigravity_thought_level"] = val
                        elif cid == "model":
                            state["codex_model"] = val
                        elif cid == "reasoning_effort":
                            state["reasoning_effort"] = val
                        out = {"jsonrpc": "2.0", "id": rid, "result": {
                            "configOptions": current_config_options(),
                        }}
                    elif method == "session/prompt":
                        prompt_text = params["prompt"][0]["text"]
                        if "slow-async" in prompt_text:
                            self._slow_turn_started.set()
                            await asyncio.to_thread(self._release_slow_turn.wait, 5.0)
                        if "ask-permission" in prompt_text:
                            perm = {"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission",
                                    "params": {"toolCall": {"title": "Dangerous write"}, "options": []}}
                            writer.write(json.dumps(perm).encode() + b"\n")
                            await writer.drain()
                            perm_reply = json.loads((await reader.readline()).decode("utf-8"))
                            assert perm_reply["result"]["outcome"]["outcome"] == "cancelled"
                        chunk = {"jsonrpc": "2.0", "method": "session/update", "params": {
                            "sessionId": params["sessionId"],
                            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"echo:{prompt_text}"}},
                        }}
                        writer.write(json.dumps(chunk).encode() + b"\n")
                        out = {"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}}
                    else:
                        out = {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown"}}
                    writer.write(json.dumps(out).encode() + b"\n")
                    await writer.drain()
            finally:
                writer.close()

        async def serve():
            self._stop_event = asyncio.Event()
            srv = await asyncio.start_unix_server(handle_client, path=str(self.sock_path))
            self._ready.set()
            async with srv:
                await self._stop_event.wait()

        self._loop.run_until_complete(serve())

    def test_riptide_tools_end_to_end(self):
        client = mcp_http_bridge.HTTPBridgeClient(
            url=f"http://127.0.0.1:{self.port}/rpc",
            token_file=self.token_file,
        )
        agents = client.post_rpc("tools/call", {"name": "riptide_list_agents", "arguments": {}})["result"]
        by_id = {a["profile"]: a for a in agents["agents"]}
        self.assertEqual(by_id["rack"]["name"], "RACK")
        self.assertEqual(by_id["rack"]["mainSessionId"], "sess-rack-main")

        sessions = client.post_rpc("tools/call", {"name": "riptide_list_sessions", "arguments": {"profile": "rack"}})["result"]
        self.assertEqual(sessions["sessions"][0]["sessionId"], "sess-rack-main")

        history = client.post_rpc("tools/call", {"name": "riptide_read_session", "arguments": {"profile": "rack"}})["result"]
        self.assertEqual(history["messages"], [{"role": "user", "text": "hi"}, {"role": "assistant", "text": "hello back"}])

        sent = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {"profile": "rack", "message": "ping from t3"},
        })["result"]
        self.assertEqual(sent["sessionId"], "sess-rack-main")
        self.assertEqual(sent["reply"], "echo:ping from t3")

        fresh = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {"profile": "rack", "message": "ask-permission now", "new_session": True},
        })["result"]
        self.assertEqual(fresh["sessionId"], "sess-created-1")
        self.assertEqual(len(fresh["declinedPermissionRequests"]), 1)
        self.assertEqual(fresh["declinedPermissionRequests"][0]["toolCall"]["title"], "Dangerous write")

    def test_riptide_send_message_async_wait_false_dispatch_and_read_progress(self):
        client = mcp_http_bridge.HTTPBridgeClient(
            url=f"http://127.0.0.1:{self.port}/rpc",
            token_file=self.token_file,
        )
        # Schema exposes wait boolean (default true) on riptide_send_message
        send_schema = next(t for t in mcp_http_bridge.RIPTIDE_TOOLS if t["name"] == "riptide_send_message")
        self.assertEqual(send_schema["inputSchema"]["properties"]["wait"]["type"], "boolean")
        self.assertIs(send_schema["inputSchema"]["properties"]["wait"]["default"], True)

        # Invalid wait type rejected cleanly
        bad_wait = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {"profile": "rack", "message": "hello", "wait": "no"},
        })["result"]
        self.assertIn("wait must be a boolean", bad_wait["error"])

        # Async dispatch returns immediately before slow turn completes
        ack = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {
                "profile": "rack",
                "message": "slow-async ask-permission task",
                "new_session": True,
                "wait": False,
                "timeout_seconds": 30,
            },
        })["result"]
        self.assertTrue(ack["ok"])
        self.assertTrue(ack["dispatched"])
        self.assertFalse(ack["waiting"])
        self.assertEqual(ack["profile"], "rack")
        self.assertEqual(ack["sessionId"], "sess-created-1")
        self.assertEqual(ack["timeoutSeconds"], 30)
        self.assertIn("riptide_read_session", ack["note"])

        # Background turn is running and visible in riptide_read_session
        self.assertTrue(self._slow_turn_started.wait(timeout=5.0))
        mid = client.post_rpc("tools/call", {
            "name": "riptide_read_session",
            "arguments": {"profile": "rack", "session_id": "sess-created-1"},
        })["result"]
        self.assertEqual(mid["backgroundTurn"]["status"], "running")

        # Release the turn -> background worker finishes, declines permission cleanly, and records final reply
        self._release_slow_turn.set()
        self.service.wait_background_turns(timeout=5.0)

        done = client.post_rpc("tools/call", {
            "name": "riptide_read_session",
            "arguments": {"profile": "rack", "session_id": "sess-created-1"},
        })["result"]
        self.assertEqual(done["backgroundTurn"]["status"], "completed")
        self.assertEqual(done["backgroundTurn"]["stopReason"], "end_turn")
        self.assertEqual(done["backgroundTurn"]["reply"], "echo:slow-async ask-permission task")
        self.assertEqual(len(done["backgroundTurn"]["declinedPermissionRequests"]), 1)

    def test_riptide_send_message_model_runtime_and_effort_overrides(self):
        client = mcp_http_bridge.HTTPBridgeClient(
            url=f"http://127.0.0.1:{self.port}/rpc",
            token_file=self.token_file,
        )
        send_schema = next(t for t in mcp_http_bridge.RIPTIDE_TOOLS if t["name"] == "riptide_send_message")
        for key in ("runtime", "model", "reasoning_effort"):
            self.assertEqual(send_schema["inputSchema"]["properties"][key]["type"], "string")

        # 1. Requesting gpt-6.3-astra from an Antigravity default auto-switches execution_runtime -> codex_app_server
        self._config_calls.clear()
        sent = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {
                "profile": "default",
                "message": "render scene",
                "new_session": True,
                "model": "gpt-6.3-astra",
                "reasoning_effort": "xhigh",
            },
        })["result"]
        self.assertEqual(sent["sessionId"], "sess-created-1")
        self.assertEqual(sent["appliedConfig"], {
            "runtime": "codex_app_server",
            "model": "openai-codex:gpt-6.3-astra",
            "reasoningEffort": "xhigh",
        })
        self.assertEqual(self._config_calls, [
            ("sess-created-1", "execution_runtime", "codex_app_server"),
            ("sess-created-1", "model", "openai-codex:gpt-6.3-astra"),
            ("sess-created-1", "reasoning_effort", "xhigh"),
        ])

        # 2. Async wait=False also applies model override before dispatching and reports appliedConfig
        self._config_calls.clear()
        ack = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {
                "profile": "default",
                "message": "async astra job",
                "new_session": True,
                "wait": False,
                "model": "gpt-6.3 astra",
                "reasoning_effort": "high",
            },
        })["result"]
        self.assertTrue(ack["ok"])
        self.assertEqual(ack["appliedConfig"], {
            "runtime": "codex_app_server",
            "model": "openai-codex:gpt-6.3-astra",
            "reasoningEffort": "high",
        })
        self.service.wait_background_turns(timeout=5.0)

        # 3. Explicit Antigravity override + display name alias
        self._config_calls.clear()
        antig = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {
                "profile": "default",
                "message": "use carbon",
                "new_session": True,
                "runtime": "antigravity",
                "model": "Gemini Carbon",
                "reasoning_effort": "extra",
            },
        })["result"]
        self.assertEqual(antig["appliedConfig"], {
            "runtime": "antigravity_acp",
            "model": "gemini-4-carbon",
            "reasoningEffort": "xhigh",
        })

        # 4. Unknown model restores original runtime and reports available choices
        self._config_calls.clear()
        bad = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {
                "profile": "default",
                "message": "nope",
                "new_session": True,
                "model": "nonexistent-model",
            },
        })["result"]
        self.assertIn("Unknown model 'nonexistent-model'", bad["error"])
        self.assertIn("gemini-4-neon", bad["error"])
        self.assertIn("openai-codex:gpt-6.3-astra", bad["error"])
        self.assertEqual(self._config_calls[-1], ("sess-created-1", "execution_runtime", "antigravity_acp"))

        # 5. Invalid types rejected cleanly
        bad_type = client.post_rpc("tools/call", {
            "name": "riptide_send_message",
            "arguments": {"profile": "default", "message": "hi", "model": 123},
        })["result"]
        self.assertIn("model must be a non-empty string", bad_type["error"])


class DeployHelpersTests(unittest.TestCase):
    def test_patch_tunnel_script_is_idempotent(self):
        mod = _load_deploy_module("install-mac-t3-bridge.py")
        original = (
            "#!/bin/sh\n"
            "exec /usr/bin/ssh -N -F /dev/null \\\n"
            "  -L 127.0.0.1:8787:127.0.0.1:8787 \\\n"
            "  root@169.58.118.175\n"
        )
        patched = mod.patch_tunnel_script(original, 8791, 8792)
        self.assertIn("-L 127.0.0.1:8787:127.0.0.1:8787", patched)
        self.assertIn("-R 127.0.0.1:8791:127.0.0.1:8791", patched)
        self.assertIn("-L 127.0.0.1:8792:127.0.0.1:8792", patched)
        self.assertIn("-o ExitOnForwardFailure=yes", patched)
        self.assertIn("-o ServerAliveInterval=15", patched)
        self.assertIn("-o ServerAliveCountMax=3", patched)
        self.assertTrue(patched.strip().endswith("root@169.58.118.175"))
        self.assertEqual(mod.patch_tunnel_script(patched, 8791, 8792), patched)

        custom = (
            "#!/bin/sh\n"
            "exec /usr/bin/ssh -N -F /dev/null \\\n"
            "  -o ServerAliveInterval=30 \\\n"
            "  -o ServerAliveCountMax=2 \\\n"
            "  -L 127.0.0.1:8787:127.0.0.1:8787 \\\n"
            "  ops@169.58.118.175\n"
        )
        patched_custom = mod.patch_tunnel_script(custom, 8791, 8792)
        self.assertEqual(patched_custom.count("ServerAliveInterval"), 1)
        self.assertEqual(patched_custom.count("ServerAliveCountMax"), 1)
        self.assertIn("-o ExitOnForwardFailure=yes", patched_custom)

    def test_configure_sshd_keepalive_is_idempotent(self):
        try:
            import yaml  # noqa: F401
        except ImportError:
            self.skipTest("PyYAML not installed in local test interpreter")
        mod = _load_deploy_module("enable-agent-bridge.py")
        with tempfile.TemporaryDirectory(prefix="riptide-sshd-test-") as tmp:
            dropin = Path(tmp) / "70-riptide-agent-bridge.conf"
            self.assertTrue(mod.configure_sshd_keepalive(dropin, reload=False))
            text = dropin.read_text(encoding="utf-8")
            self.assertIn("ClientAliveInterval 15\n", text)
            self.assertIn("ClientAliveCountMax 3\n", text)
            self.assertFalse(mod.configure_sshd_keepalive(dropin, reload=False))

    def test_enable_agent_bridge_yaml_preserves_existing_mcp_servers(self):
        try:
            import yaml  # noqa: F401
        except ImportError:
            self.skipTest("PyYAML not installed in local test interpreter")
        mod = _load_deploy_module("enable-agent-bridge.py")
        with tempfile.TemporaryDirectory(prefix="riptide-deploy-test-") as tmp:
            root = Path(tmp)
            hermes = root / ".hermes"
            (hermes / "profiles" / "rack").mkdir(parents=True)
            (hermes / "profiles" / ".deleted").mkdir(parents=True)
            (hermes / "profiles" / "riptide-browser").mkdir(parents=True)

            sample = "mcp_servers:\n  agent-signet:\n    command: /usr/bin/python3\n    args:\n    - /opt/agent-signet/adapters/codemode_bridge.py\n"
            for p in (
                hermes / "config.yaml",
                hermes / "profiles" / "rack" / "config.yaml",
                hermes / "profiles" / ".deleted" / "config.yaml",
                hermes / "profiles" / "riptide-browser" / "config.yaml",
            ):
                p.write_text(sample, encoding="utf-8")

            configs = mod.discover_hermes_configs(hermes)
            self.assertEqual(configs, [hermes / "config.yaml", hermes / "profiles" / "rack" / "config.yaml"])

            peers_file = root / "t3-peers.json"
            mod.upsert_peer_registry(
                peers_file, peer_id="skye-laptop", peer_name="Skye's Laptop",
                peer_port=8791, token_file=root / "skye.token", set_default=True,
            )
            reg = mod.upsert_peer_registry(
                peers_file, peer_id="eric-laptop", peer_name="Eric's Laptop",
                peer_port=8793, token_file=root / "eric.token", set_default=False,
            )
            self.assertEqual(reg["defaultPeer"], "skye-laptop")
            self.assertEqual(sorted(reg["peers"]), ["eric-laptop", "skye-laptop"])

            entry = mod.t3_local_mcp_entry(HOST.parent, peers_file)
            self.assertTrue(mod.upsert_t3_local_mcp(configs[0], entry))
            self.assertFalse(mod.upsert_t3_local_mcp(configs[0], entry))

            import yaml
            loaded = yaml.safe_load(configs[0].read_text(encoding="utf-8"))
            self.assertIn("agent-signet", loaded["mcp_servers"])
            self.assertIn("t3-local", loaded["mcp_servers"])


if __name__ == "__main__":
    unittest.main()
