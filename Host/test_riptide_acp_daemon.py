import asyncio
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import time
import unittest

HOST = Path(__file__).resolve().parent
if str(HOST) not in sys.path:
    sys.path.insert(0, str(HOST))

from riptide_acp_daemon import ACPDaemon, load_config
import ssh_acp

ENABLE_DAEMON_SPEC = importlib.util.spec_from_file_location(
    "enable_acp_daemon", HOST / "deploy" / "enable-acp-daemon.py"
)
enable_acp_daemon = importlib.util.module_from_spec(ENABLE_DAEMON_SPEC)
ENABLE_DAEMON_SPEC.loader.exec_module(enable_acp_daemon)


FAKE_AGENT = """
import json, os, sys

init_calls = 0
last_client_name = None
resume_calls = 0
pid = os.getpid()

for raw in sys.stdin:
    pkt = json.loads(raw)
    req_id = pkt.get("id")
    method = pkt.get("method")
    params = pkt.get("params") or {}
    if method == "initialize":
        init_calls += 1
        ci = params.get("clientInfo") or {}
        last_client_name = ci.get("name")
        print(json.dumps({
            "jsonrpc": "2.0", "id": req_id,
            "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "fake-acp", "version": str(pid)},
                "agentCapabilities": {
                    "loadSession": True,
                    "_meta": {"app.riptide.fastResume": 1},
                },
                "initCalls": init_calls,
                "clientName": last_client_name,
            },
        }), flush=True)
    elif method == "_riptide/session/resume":
        delay = float(params.get("_testDelay", 0.0) or 0.0)
        if delay > 0:
            import time
            time.sleep(delay)
        resume_calls += 1
        sid = params["sessionId"]
        cp = params.get("checkpoint") or {}
        expected = {"rows": 2, "digest": "a" * 64}
        reuse = cp == expected
        if not reuse:
            print(json.dumps({
                "jsonrpc": "2.0",
                "method": "_riptide/session/history",
                "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "hello"}}},
            }), flush=True)
        if sid == "working":
            print(json.dumps({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {"sessionId": sid, "update": {
                    "sessionUpdate": "session_info_update",
                    "_meta": {"app.riptide.turnWorking": True, "app.riptide.turnStartedAt": 1700000000.0},
                }},
            }), flush=True)
        print(json.dumps({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": sid, "update": {"sessionUpdate": "config_option_update", "configOptions": []}},
        }), flush=True)
        print(json.dumps({
            "jsonrpc": "2.0", "id": req_id,
            "result": {
                "checkpoint": expected,
                "reuseHistory": reuse,
                "configOptions": [],
                "resumeCalls": resume_calls,
                "pid": pid,
            },
        }), flush=True)
        # Emit asynchronous trailing available_commands_update and usage_update just like Hermes GatewayACPAgent.
        print(json.dumps({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": sid, "update": {"sessionUpdate": "available_commands_update", "availableCommands": []}},
        }), flush=True)
        print(json.dumps({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 4200, "size": 200000}},
        }), flush=True)
    elif method == "session/list":
        delay = float(params.get("_testDelay", 0.0) or 0.0)
        if delay > 0:
            import time
            time.sleep(delay)
        print(json.dumps({
            "jsonrpc": "2.0", "id": req_id,
            "result": {"sessions": [{"sessionId": "main", "cwd": os.getcwd(), "title": "Main Chat"}]},
        }), flush=True)
    elif method == "session/prompt":
        sid = params["sessionId"]
        print(json.dumps({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "reply"}}},
        }), flush=True)
        print(json.dumps({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}}), flush=True)
    elif method == "test/emit_async_update":
        sid = params["sessionId"]
        print(json.dumps({"jsonrpc": "2.0", "id": req_id, "result": {"ok": True}}), flush=True)
        print(json.dumps({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "away"}}},
        }), flush=True)
    else:
        print(json.dumps({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": "not found"}}), flush=True)
"""


class ACPDaemonTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmpdir = tempfile.TemporaryDirectory(prefix="riptide-daemon-test-")
        self.root = Path(self.tmpdir.name)
        self.script = self.root / "fake_agent.py"
        self.script.write_text(FAKE_AGENT, encoding="utf-8")
        self.sock = self.root / "daemon.sock"
        self.command = [sys.executable, "-u", str(self.script)]

    async def asyncTearDown(self):
        self.tmpdir.cleanup()

    async def _attach(self, *, command=None, workspace=None, talk_config=None):
        reader, writer = await asyncio.open_unix_connection(str(self.sock))
        payload = {
            "operation": "attach",
            "workspace": str(workspace or self.root),
            "command": list(command or self.command),
        }
        if talk_config:
            payload["hermesTalkConfig"] = talk_config
        writer.write(json.dumps(payload).encode() + b"\n")
        await writer.drain()
        handshake = json.loads(await reader.readline())
        return reader, writer, handshake

    async def _rpc(self, reader, writer, req_id, method, params):
        writer.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}).encode() + b"\n")
        await writer.drain()
        notifications = []
        while True:
            msg = json.loads(await reader.readline())
            if "id" in msg and msg["id"] == req_id and "method" not in msg:
                return msg, notifications
            notifications.append(msg)

    async def test_prewarms_parks_reuses_worker_and_caches_clean_resume(self):
        daemon = ACPDaemon(
            self.sock,
            profiles=[(str(self.root), tuple(self.command))],
            enforce_allowlist=True,
            replenish_delay=0.05,
            audio_probe_fn=lambda *_: (True, False),
        )
        await daemon.start()
        try:
            # Wait for startup pre-warm
            for _ in range(50):
                if (str(self.root), tuple(self.command)) in daemon.pool:
                    break
                await asyncio.sleep(0.02)
            self.assertIn((str(self.root), tuple(self.command)), daemon.pool)

            # 1st client attaches to pre-warmed worker
            r1, w1, hs1 = await self._attach(talk_config="/tmp/talk.json")
            self.assertTrue(hs1["ok"])
            self.assertTrue(hs1["warm"])
            init1, _ = await self._rpc(r1, w1, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            pid1 = init1["result"]["agentInfo"]["version"]

            # Cold checkpoint resume goes upstream and populates daemon resume cache
            res1, notifs1 = await self._rpc(r1, w1, 2, "_riptide/session/resume", {
                "sessionId": "main", "cwd": str(self.root), "mcpServers": [],
            })
            self.assertEqual(res1["result"]["resumeCalls"], 1)
            self.assertFalse(res1["result"]["reuseHistory"])
            self.assertEqual(len(notifs1), 2)
            cp = res1["result"]["checkpoint"]

            # Disconnect cleanly -> worker is parked (keeping same PID + gateway + resume cache!)
            w1.close()
            await w1.wait_closed()
            await asyncio.sleep(0.05)

            # 2nd client reconnects -> gets SAME parked PID, cached audio caps, and <1ms cached resume!
            r2, w2, hs2 = await self._attach(talk_config="/tmp/talk.json")
            self.assertTrue(hs2["ok"])
            self.assertTrue(hs2["warm"])
            self.assertTrue(hs2["warmGateway"])
            self.assertEqual(hs2.get("audioCapabilities"), [True, False])

            init2, _ = await self._rpc(r2, w2, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            self.assertEqual(init2["result"]["agentInfo"]["version"], pid1)

            res2, notifs2 = await self._rpc(r2, w2, 2, "_riptide/session/resume", {
                "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
            })
            # Served straight from daemon memory: resumeCalls is STILL 1, reuseHistory=True,
            # and both resume metadata (config_option_update) and trailing usage_update were replayed!
            self.assertEqual(res2["result"]["resumeCalls"], 1)
            self.assertTrue(res2["result"]["reuseHistory"])
            kinds = [n["params"]["update"]["sessionUpdate"] for n in notifs2]
            self.assertEqual(kinds, ["config_option_update", "usage_update"])

            # Mutating session via prompt invalidates cached resume
            prompt_res, _ = await self._rpc(r2, w2, 3, "session/prompt", {
                "sessionId": "main", "prompt": [{"type": "text", "text": "hi"}],
            })
            self.assertEqual(prompt_res["result"]["stopReason"], "end_turn")

            res3, _ = await self._rpc(r2, w2, 4, "_riptide/session/resume", {
                "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
            })
            # Cache was invalidated by prompt, so this went upstream -> resumeCalls == 2!
            self.assertEqual(res3["result"]["resumeCalls"], 2)

            w2.close()
            await w2.wait_closed()
        finally:
            await daemon.stop()

    async def test_allowlist_rejects_unauthorized_commands_and_ssh_acp_helper_connects(self):
        cfg = self.root / "acp-daemon.json"
        cfg.write_text(json.dumps({
            "profiles": [{"workspace": str(self.root), "command": self.command}],
        }), encoding="utf-8")
        os.chmod(cfg, 0o600)
        profiles = load_config(cfg)
        daemon = ACPDaemon(self.sock, profiles=profiles, enforce_allowlist=True, replenish_delay=0.05)
        await daemon.start()
        try:
            # Unauthorized command is rejected
            r_bad, w_bad, hs_bad = await self._attach(command=["/bin/echo", "nope"])
            self.assertFalse(hs_bad["ok"])
            self.assertEqual(hs_bad["error"], "unauthorized_profile")
            w_bad.close()
            await w_bad.wait_closed()

            # ssh_acp._connect_daemon connects cleanly to allowlisted profile
            agent, _ = await ssh_acp._connect_daemon(self.sock, str(self.root), self.command)
            self.assertIsNotNone(agent)
            self.assertTrue(agent.is_daemon)
            await agent.close()

            # Missing socket cleanly returns (None, None) for fallback
            missing, _ = await ssh_acp._connect_daemon(self.root / "missing.sock", str(self.root), self.command)
            self.assertIsNone(missing)
        finally:
            await daemon.stop()

    def test_extract_profiles_from_authorized_keys(self):
        sample = '\n'.join([
            'restrict,command="/usr/bin/python3 /opt/Host/ssh_acp.py --workspace /root/.hermes -- /root/.local/bin/hermes-acp" ssh-ed25519 AAAA iphone',
            'restrict,command="/usr/bin/python3 /opt/Host/ssh_acp.py --workspace /root/.hermes -- /root/.local/bin/hermes-acp" ssh-ed25519 BBBB sim',
            'restrict,command="/usr/bin/python3 /opt/Host/ssh_acp.py --workspace /root/.hermes/profiles/rack/workspace -- /root/.local/bin/hermes -p rack acp" ssh-ed25519 CCCC rack',
            'restrict,command="/usr/bin/python3 /opt/Host/ssh_acp.py --attention-socket /run/att.sock --notification-device 1234 --workspace /root/.hermes" ssh-ed25519 DDDD notif',
        ])
        profiles = enable_acp_daemon.extract_profiles_from_authorized_keys(sample)
        self.assertEqual(profiles, [
            {"workspace": "/root/.hermes", "command": ["/root/.local/bin/hermes-acp"]},
            {"workspace": "/root/.hermes/profiles/rack/workspace", "command": ["/root/.local/bin/hermes", "-p", "rack", "acp"]},
        ])

    def test_extract_profile_configs_prefers_richest_key_for_duplicate_profile(self):
        manifest = self.root / "pairing.json"
        manifest.write_text("{}", encoding="utf-8")
        profile_state = self.root / "profile.json"
        profile_state.write_text("{}", encoding="utf-8")
        sample = "\n".join([
            f'restrict,command="{sys.executable} /opt/Host/ssh_acp.py --workspace {self.root} -- /root/.local/bin/hermes-acp" ssh-ed25519 AAAA old-key',
            f'restrict,command="{sys.executable} /opt/Host/ssh_acp.py --workspace {self.root} --pairing-config {manifest} --agent-profile-state {profile_state} -- /root/.local/bin/hermes-acp" ssh-ed25519 BBBB active-iphone',
        ])
        configs = enable_acp_daemon.extract_profile_configs_from_authorized_keys(sample)
        self.assertEqual(len(configs), 1)
        names = [c["name"] for c in configs[0]["prewarmMcpServers"]]
        self.assertIn("riptide_pairing", names)
        self.assertIn("riptide_agent_profile", names)

    async def test_prewarm_resume_and_sqlite_mtime_invalidation(self):
        db_file = self.root / "state.db"
        db_file.write_bytes(b"v1")
        key = (str(self.root), tuple(self.command))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.05,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                if key in daemon.pool:
                    break
                await asyncio.sleep(0.02)
            self.assertIn(key, daemon.pool)

            # Even the VERY FIRST client attach hits the prewarmed resume cache!
            r1, w1, hs1 = await self._attach()
            try:
                self.assertTrue(hs1["ok"])
                self.assertTrue(hs1["warm"])
                self.assertTrue(hs1["warmGateway"])
                init_caps = {
                    "session": {"configOptions": {"boolean": {}}},
                    "_meta": {
                        "app.riptide.assistantProgress": True,
                        "app.riptide.fastResume": True,
                        "app.riptide.generatedImage": True,
                    },
                }
                init1, _ = await self._rpc(r1, w1, 1, "initialize", {
                    "protocolVersion": 1,
                    "clientCapabilities": init_caps,
                    "clientInfo": {"name": "riptide", "version": "0.1.0"},
                })
                self.assertEqual(init1["result"]["protocolVersion"], 1)
                self.assertEqual(init1["result"]["initCalls"], 1)
                self.assertEqual(init1["result"]["clientName"], "riptide")
                cp = {"rows": 2, "digest": "a" * 64}
                res1, notifs1 = await self._rpc(r1, w1, 2, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                # resumeCalls == 1 (from prewarm only — 0 upstream calls for client 1!)
                self.assertEqual(res1["result"]["resumeCalls"], 1)
                self.assertTrue(res1["result"]["reuseHistory"])
                self.assertIn("usage_update", [n["params"]["update"]["sessionUpdate"] for n in notifs1])

                # External write to state.db invalidates the cache immediately on next lookup
                db_file.write_bytes(b"v2-modified-externally")
                res2, _ = await self._rpc(r1, w1, 3, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res2["result"]["resumeCalls"], 2)

                # Active turns (turnWorking=True) must never be served from resume_cache
                res_w1, notifs_w1 = await self._rpc(r1, w1, 4, "_riptide/session/resume", {
                    "sessionId": "working", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res_w1["result"]["resumeCalls"], 3)
                self.assertTrue(any(
                    n["params"]["update"].get("_meta", {}).get("app.riptide.turnWorking") is True
                    for n in notifs_w1 if n.get("method") == "session/update"
                ))
                res_w2, _ = await self._rpc(r1, w1, 5, "_riptide/session/resume", {
                    "sessionId": "working", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res_w2["result"]["resumeCalls"], 4)
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            await daemon.stop()

    async def test_sqlite_heartbeat_does_not_invalidate_resume_cache_but_session_write_and_lease_do(self):
        db_file = self.root / "state.db"
        conn = sqlite3.connect(str(db_file))
        try:
            conn.executescript("""
                CREATE TABLE sessions (
                    id TEXT PRIMARY KEY,
                    message_count INTEGER,
                    transcript_revision INTEGER,
                    model TEXT,
                    model_config TEXT,
                    title TEXT,
                    ended_at REAL,
                    last_activity_at REAL,
                    session_key TEXT
                );
                CREATE TABLE messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    role TEXT,
                    content TEXT
                );
                CREATE TABLE gateway_heartbeats (
                    id TEXT PRIMARY KEY,
                    ts REAL
                );
                CREATE TABLE session_turn_leases (
                    conversation_id TEXT PRIMARY KEY,
                    holder TEXT,
                    acquired_at REAL,
                    expires_at REAL
                );
                INSERT INTO sessions VALUES ('main', 2, 1, 'gpt', '{}', 'Main Chat', NULL, 100.0, 'key:main');
                INSERT INTO messages (session_id, role, content) VALUES ('main', 'user', 'hi'), ('main', 'assistant', 'hello');
            """)
            conn.commit()
        finally:
            conn.close()

        key = (str(self.root), tuple(self.command))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.05,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                if key in daemon.pool:
                    break
                await asyncio.sleep(0.02)
            self.assertIn(key, daemon.pool)

            r1, w1, _ = await self._attach()
            try:
                cp = {"rows": 2, "digest": "a" * 64}
                # Unrelated heartbeat write modifies state.db mtime/size, NOT the 'main' session.
                conn = sqlite3.connect(str(db_file))
                conn.execute("INSERT INTO gateway_heartbeats VALUES ('hb1', ?)", (time.time(),))
                conn.commit()
                conn.close()

                res1, _ = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                # Still served from prewarm cache (resumeCalls == 1)!
                self.assertEqual(res1["result"]["resumeCalls"], 1)
                self.assertTrue(res1["result"]["reuseHistory"])

                # Active turn lease MUST invalidate cache and hit Hermes live.
                conn = sqlite3.connect(str(db_file))
                conn.execute(
                    "INSERT INTO session_turn_leases VALUES ('key:main', 'worker', ?, ?)",
                    (time.time(), time.time() + 60.0),
                )
                conn.commit()
                conn.close()

                res2, _ = await self._rpc(r1, w1, 2, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res2["result"]["resumeCalls"], 2)

                # Clear lease and re-populate cache cleanly.
                conn = sqlite3.connect(str(db_file))
                conn.execute("DELETE FROM session_turn_leases")
                conn.commit()
                conn.close()
                res3, _ = await self._rpc(r1, w1, 3, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res3["result"]["resumeCalls"], 3)

                # New message inserted into 'main' MUST invalidate cache.
                conn = sqlite3.connect(str(db_file))
                conn.execute("INSERT INTO messages (session_id, role, content) VALUES ('main', 'user', 'new')")
                conn.execute("UPDATE sessions SET message_count = 3 WHERE id = 'main'")
                conn.commit()
                conn.close()

                res4, _ = await self._rpc(r1, w1, 4, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res4["result"]["resumeCalls"], 4)
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            await daemon.stop()

    async def test_disconnect_during_readonly_rpc_drains_and_parks_for_immediate_reuse(self):
        key = (str(self.root), tuple(self.command))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=5.0,  # Long delay so only the drained worker can satisfy client 2!
        )
        await daemon.start()
        try:
            for _ in range(100):
                if key in daemon.pool:
                    break
                await asyncio.sleep(0.02)
            self.assertIn(key, daemon.pool)

            # Client 1 attaches, checks PID, starts a read-only session/list that takes 120ms,
            # then disconnects immediately while it is still in flight.
            r1, w1, hs1 = await self._attach()
            self.assertTrue(hs1["warm"])
            init1, _ = await self._rpc(r1, w1, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            pid1 = init1["result"]["agentInfo"]["version"]

            w1.write(json.dumps({
                "jsonrpc": "2.0", "id": 2, "method": "session/list",
                "params": {"cwd": str(self.root), "_testDelay": 0.12},
            }).encode() + b"\n")
            await w1.drain()
            await asyncio.sleep(0.02)
            w1.close()
            await w1.wait_closed()
            await asyncio.sleep(0.01)

            # Client 2 attaches immediately while the worker is still draining.
            # Daemon waits briefly (~100ms) for the read-only drain instead of cold-booting!
            r2, w2, hs2 = await self._attach()
            try:
                self.assertTrue(hs2["ok"])
                self.assertTrue(hs2["warm"])
                init2, _ = await self._rpc(r2, w2, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                self.assertEqual(init2["result"]["agentInfo"]["version"], pid1)
            finally:
                w2.close()
                await w2.wait_closed()
        finally:
            await daemon.stop()

    async def test_recent_history_served_from_sqlite_even_while_resume_is_blocked(self):
        db_file = self.root / "state.db"
        conn = sqlite3.connect(str(db_file))
        try:
            conn.executescript(f"""
                CREATE TABLE sessions (
                    id TEXT PRIMARY KEY,
                    cwd TEXT,
                    message_count INTEGER,
                    transcript_revision INTEGER,
                    model TEXT,
                    model_config TEXT,
                    title TEXT,
                    ended_at REAL,
                    last_activity_at REAL,
                    session_key TEXT
                );
                CREATE TABLE messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    role TEXT,
                    content TEXT,
                    timestamp REAL,
                    display_kind TEXT,
                    display_metadata TEXT,
                    active INTEGER DEFAULT 1,
                    compacted INTEGER DEFAULT 0
                );
                INSERT INTO sessions VALUES ('main', '{self.root}', 4, 1, 'gpt', '{{}}', 'Main Chat', NULL, 100.0, 'key:main');
                INSERT INTO sessions VALUES ('other', '/tmp/other-workspace', 1, 1, 'gpt', '{{}}', 'Other', NULL, 100.0, 'key:other');
                INSERT INTO messages (session_id, role, content, timestamp, display_kind, display_metadata, active, compacted) VALUES
                    ('main', 'user', 'First prompt', 1700000001.0, NULL, NULL, 1, 0),
                    ('main', 'assistant', 'Working...', 1700000002.0, NULL, '{{"app.riptide.assistantProgress": true}}', 1, 0),
                    ('main', 'tool', '{{"status":"ok"}}', 1700000003.0, NULL, NULL, 1, 0),
                    ('main', 'assistant', 'Failed marker', 1700000004.0, 'failed_turn', NULL, 1, 0),
                    ('main', 'user', 'Hidden background notice', 1700000004.2, 'internal_notification', '{{"completion_note": ["[\\"async_delegation\\",\\"sess\\",\\"1\\"]"]}}', 1, 0),
                    ('main', 'user', 'Daily cron digest ready', 1700000004.5, 'internal_notification', '{{"completion_note": ["[\\"cron\\",\\"agent:sable-socials:local:dm:main\\",\\"abc\\"]"], "completion_admission": "adm-cron-1"}}', 1, 0),
                    ('main', 'assistant', 'Full reply ready right after notification!', 1700000005.0, NULL, NULL, 1, 0),
                    ('other', 'assistant', 'Secret from other workspace', 1700000006.0, NULL, NULL, 1, 0);
            """)
            conn.commit()
        finally:
            conn.close()

        key = (str(self.root), tuple(self.command))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.05,
        )
        await daemon.start()
        try:
            for _ in range(100):
                if key in daemon.pool:
                    break
                await asyncio.sleep(0.02)

            r1, w1, _ = await self._attach()
            try:
                # Start a slow `_riptide/session/resume` that blocks the ACP subprocess for 2.0s
                # (simulating a Hermes gateway restart or heavy session reload).
                w1.write(json.dumps({
                    "jsonrpc": "2.0", "id": 10, "method": "_riptide/session/resume",
                    "params": {"sessionId": "main", "cwd": str(self.root), "mcpServers": [], "_testDelay": 2.0},
                }).encode() + b"\n")
                await w1.drain()
                await asyncio.sleep(0.02)

                # Send `_riptide/session/recent` while resume is blocked: daemon must answer
                # directly from SQLite in <200ms without waiting for the 2.0s resume!
                t0 = time.monotonic()
                w1.write(json.dumps({
                    "jsonrpc": "2.0", "id": 11, "method": "_riptide/session/recent",
                    "params": {"sessionId": "main", "cwd": str(self.root)},
                }).encode() + b"\n")
                await w1.drain()
                reply = json.loads(await asyncio.wait_for(r1.readline(), timeout=0.5))
                elapsed = time.monotonic() - t0
                self.assertEqual(reply["id"], 11)
                self.assertLess(elapsed, 0.3)
                updates = reply["result"]["updates"]
                # Only real user + assistant messages plus cron completion notes (replayed as assistant);
                # no tool rows, no assistantProgress, no failed_turn, no non-cron internal_notification
                self.assertEqual(
                    [(u["sessionUpdate"], u["content"]["text"]) for u in updates],
                    [
                        ("user_message_chunk", "First prompt"),
                        ("agent_message_chunk", "Daily cron digest ready"),
                        ("agent_message_chunk", "Full reply ready right after notification!"),
                    ],
                )
                self.assertEqual(updates[-1]["_meta"]["app.riptide.messageTimestamp"], 1700000005.0)
                self.assertEqual(updates[-1]["messageId"], str(updates[-1]["_meta"]["app.riptide.messageRowId"]))

                # Session belonging to another workspace MUST NOT be served from SQLite!
                from riptide_acp_daemon import _read_recent_history_sqlite
                self.assertIsNone(_read_recent_history_sqlite(str(self.root), "other", str(self.root)))
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            await daemon.stop()

    async def test_audio_capabilities_string_paths_do_not_crash_and_cache(self):
        key = (str(self.root), tuple(self.command))
        missing_cfg = str(self.root / "missing-gateway.json")
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.05,
            profile_meta={key: {"talk_config": missing_cfg, "screen_home": str(self.root)}},
        )
        await daemon.start()
        try:
            # Should cleanly convert string paths to Path and return (False, False) without AttributeError
            result = await daemon._resolve_audio_capabilities(missing_cfg, str(self.root), self.command)
            self.assertEqual(result, (False, False))
            self.assertEqual(daemon._audio_caps_cache[(missing_cfg, str(self.root), tuple(self.command))], (False, False))
        finally:
            await daemon.stop()

    async def test_same_owner_key_supersedes_stale_connection_and_reuses_warm_worker(self):
        db_file = self.root / "state.db"
        db_file.write_bytes(b"v1")
        key = (str(self.root), tuple(self.command))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=10.0,  # Keep standby pool empty while client 1 is attached
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                if key in daemon.pool:
                    break
                await asyncio.sleep(0.02)
            self.assertIn(key, daemon.pool)

            async def attach_with_owner(owner):
                r, w = await asyncio.open_unix_connection(str(self.sock))
                w.write(json.dumps({
                    "operation": "attach",
                    "workspace": str(self.root),
                    "command": self.command,
                    "ownerKey": owner,
                }).encode() + b"\n")
                await w.drain()
                hs = json.loads(await r.readline())
                return r, w, hs

            r1, w1, hs1 = await attach_with_owner("device-key-A")
            self.assertTrue(hs1["warm"])
            # First client caches resume + list; keep w1 open to simulate a half-open socket or open-before-close race!
            cp = {"rows": 2, "digest": "a" * 64}
            res1, _ = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
            })
            self.assertEqual(res1["result"]["resumeCalls"], 1)

            # Same device reconnects before w1 closes: daemon supersedes w1 and hands over the exact warm worker!
            r2, w2, hs2 = await attach_with_owner("device-key-A")
            try:
                self.assertTrue(hs2["warm"])
                self.assertTrue(hs2["warmGateway"])
                res2, _ = await self._rpc(r2, w2, 2, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                # Still 1 upstream resume call — served straight from the superseded warm worker's cache!
                self.assertEqual(res2["result"]["resumeCalls"], 1)
                self.assertTrue(res2["result"]["reuseHistory"])

                # session/list on unchanged state.db is served from memory cache as well
                list_res, _ = await self._rpc(r2, w2, 3, "session/list", {"cwd": str(self.root)})
                self.assertEqual(list_res["result"]["sessions"][0]["sessionId"], "main")
            finally:
                w2.close()
                await w2.wait_closed()
                w1.close()
                try:
                    await w1.wait_closed()
                except Exception:
                    pass
        finally:
            await daemon.stop()

    def test_non_invalidating_updates_preserve_cache_while_turn_working_invalidates(self):
        from riptide_acp_daemon import _is_non_invalidating_update
        self.assertTrue(_is_non_invalidating_update({"sessionUpdate": "config_option_update"}))
        self.assertTrue(_is_non_invalidating_update({"sessionUpdate": "current_mode_update"}))
        self.assertTrue(_is_non_invalidating_update({"sessionUpdate": "usage_update"}))
        self.assertTrue(_is_non_invalidating_update({
            "sessionUpdate": "session_info_update",
            "_meta": {"app.riptide.turnWorking": False},
        }))
        self.assertFalse(_is_non_invalidating_update({
            "sessionUpdate": "session_info_update",
            "_meta": {"app.riptide.turnWorking": True},
        }))
        self.assertFalse(_is_non_invalidating_update({
            "sessionUpdate": "session_info_update",
            "_meta": {"app.riptide.contextCompaction": {"running": True}},
        }))
        self.assertFalse(_is_non_invalidating_update({"sessionUpdate": "agent_message_chunk"}))

    async def test_prewarm_retry_recovers_across_multiple_attempts_after_gateway_startup(self):
        import riptide_acp_daemon
        flaky_agent = self.root / "flaky_gateway_agent.py"
        marker = self.root / "gateway_ready_count.txt"
        flaky_agent.write_text(
            "import json, os, sys\n"
            f"marker = {str(marker)!r}\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == 'session/list':\n"
            "        count = int(open(marker).read()) + 1 if os.path.exists(marker) else 1\n"
            "        open(marker, 'w').write(str(count))\n"
            "        # First two calls simulate gateway restarting (no sessions yet); third succeeds.\n"
            "        sessions = [] if count < 3 else [{'sessionId':'main','cwd':os.getcwd()}]\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessions':sessions}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'checkpoint':{'rows':2,'digest':'b'*64},'reuseHistory':False,'configOptions':[]}}), flush=True)\n"
        )
        cmd = [sys.executable, str(flaky_agent)]
        key = (str(self.root), tuple(cmd))
        orig_delays = riptide_acp_daemon.PREWARM_RETRY_DELAYS
        riptide_acp_daemon.PREWARM_RETRY_DELAYS = (0.04, 0.04, 0.04)
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.01,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                worker = daemon.pool.get(key)
                if worker is not None and worker.resume_cache:
                    break
                await asyncio.sleep(0.03)
            worker = daemon.pool.get(key)
            self.assertIsNotNone(worker)
            self.assertTrue(worker.resume_cache, "Daemon should retry prewarm until gateway is ready")
        finally:
            riptide_acp_daemon.PREWARM_RETRY_DELAYS = orig_delays
            await daemon.stop()

    async def test_prewarms_primary_session_id_even_when_side_chat_is_newer(self):
        multi_agent = self.root / "multi_session_agent.py"
        multi_agent.write_text(
            "import json, os, sys\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == 'session/list':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessions':[\n"
            "            {'sessionId':'cron-latest','cwd':os.getcwd()},\n"
            "            {'sessionId':'main-pinned','cwd':os.getcwd()},\n"
            "        ]}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        sid = pkt['params']['sessionId']\n"
            "        digest = ('a' if sid == 'main-pinned' else 'c') * 64\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'checkpoint':{'rows':3,'digest':digest},'reuseHistory':False,'configOptions':[]}}), flush=True)\n"
        )
        cmd = [sys.executable, str(multi_agent)]
        key = (str(self.root), tuple(cmd))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.01,
            profile_meta={key: {"mcp_servers": [], "primary_session_id": "main-pinned"}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                worker = daemon.pool.get(key)
                if worker is not None and len(worker.resume_cache) >= 2:
                    break
                await asyncio.sleep(0.02)
            worker = daemon.pool.get(key)
            self.assertIsNotNone(worker)
            cached_sids = {k[0] for k in worker.resume_cache}
            self.assertIn("main-pinned", cached_sids)
            self.assertIn("cron-latest", cached_sids)

            # Client resuming the pinned main session hits the prewarmed cache immediately.
            hit = worker.lookup_cached_resume({
                "id": 42,
                "method": "_riptide/session/resume",
                "params": {
                    "sessionId": "main-pinned",
                    "cwd": str(self.root),
                    "mcpServers": [],
                    "checkpoint": {"rows": 3, "digest": "a" * 64},
                },
            })
            self.assertIsNotNone(hit)
        finally:
            await daemon.stop()

    async def test_prewarm_exhausted_stops_infinite_retry_spin_loop(self):
        import riptide_acp_daemon
        broken_agent = self.root / "broken_resume_agent.py"
        counter = self.root / "resume_attempts.txt"
        broken_agent.write_text(
            "import json, os, sys\n"
            f"counter = {str(counter)!r}\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == 'session/list':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessions':[{'sessionId':'broken','cwd':os.getcwd()}]}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        n = int(open(counter).read()) + 1 if os.path.exists(counter) else 1\n"
            "        open(counter, 'w').write(str(n))\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'error':{'code':-32603,'message':'Internal error'}}), flush=True)\n"
        )
        cmd = [sys.executable, str(broken_agent)]
        key = (str(self.root), tuple(cmd))
        orig_delays = riptide_acp_daemon.PREWARM_RETRY_DELAYS
        riptide_acp_daemon.PREWARM_RETRY_DELAYS = (0.02, 0.02)
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.01,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                worker = daemon.pool.get(key)
                if worker is not None and worker.prewarm_exhausted:
                    break
                await asyncio.sleep(0.02)
            worker = daemon.pool.get(key)
            self.assertIsNotNone(worker)
            self.assertTrue(worker.prewarm_exhausted)
            attempts_at_exhaustion = int(counter.read_text(encoding="utf-8"))
            # Re-scheduling on the same unchanged worker must be a no-op.
            daemon._schedule_prewarm_retry(key, worker)
            await asyncio.sleep(0.08)
            self.assertEqual(int(counter.read_text(encoding="utf-8")), attempts_at_exhaustion)
        finally:
            riptide_acp_daemon.PREWARM_RETRY_DELAYS = orig_delays
            await daemon.stop()

    def test_extract_profile_configs_populates_primary_session_from_manifest(self):
        import importlib.util
        deploy_path = Path(__file__).resolve().parent / "deploy" / "enable-acp-daemon.py"
        spec = importlib.util.spec_from_file_location("enable_acp_daemon_mod", deploy_path)
        mod = importlib.util.module_from_spec(spec)
        assert spec.loader is not None
        spec.loader.exec_module(mod)

        ws = self.root / "ws-accountant"
        ws.mkdir()
        manifest = self.root / "manifest.json"
        manifest.write_text(
            json.dumps({"targets": {"accountant": {"name": "Accountant", "workspace": str(ws), "mainSessionID": "sess-main-1"}}}),
            encoding="utf-8",
        )
        auth_text = (
            f'restrict,command="/usr/bin/python3 -B /opt/Host/ssh_acp.py --workspace {ws} '
            f'--pairing-config {manifest} -- /usr/bin/hermes -p accountant acp" ssh-ed25519 AAAAtest\n'
        )
        profiles = mod.extract_profile_configs_from_authorized_keys(auth_text, host_dir=Path(__file__).resolve().parent)
        self.assertEqual(len(profiles), 1)
        self.assertEqual(profiles[0].get("primarySessionId"), "sess-main-1")

    def test_build_connectors_matches_between_prewarm_and_live_without_pillow(self):
        import agent_profile
        import ssh_acp
        from unittest import mock

        ws = str(self.root / "ws")
        state = self.root / "profile.json"
        with mock.patch.object(agent_profile, "photo_supported", return_value=False):
            live = ssh_acp.build_connectors(profile_state=state, workspace=ws)
            prewarm = ssh_acp.build_connectors(
                profile_state=state,
                workspace=ws,
                python_executable=sys.executable,
                host_dir=Path(ssh_acp.__file__).resolve().parent,
            )
        self.assertEqual(live, prewarm)
        self.assertNotIn("--workspace", prewarm[0]["args"])

    async def test_db_backed_resume_and_list_cache_never_expire_on_ttl_while_unchanged(self):
        import riptide_acp_daemon
        db_file = self.root / "state.db"
        db_file.write_bytes(b"unchanged-v1")
        key = (str(self.root), tuple(self.command))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.05,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                worker = daemon.pool.get(key)
                if worker is not None and worker.resume_cache:
                    break
                await asyncio.sleep(0.02)
            worker = daemon.pool.get(key)
            self.assertIsNotNone(worker)
            # Simulate >2 hours passing while SQLite stays completely unchanged.
            expired_at = time.monotonic() - (riptide_acp_daemon.RESUME_CACHE_TTL_SECONDS + 3600.0)
            for ck, entry in list(worker.resume_cache.items()):
                worker.resume_cache[ck] = (expired_at, *entry[1:])
            for cwd_k, entry in list(worker._list_cache.items()):
                worker._list_cache[cwd_k] = (expired_at, *entry[1:])

            r1, w1, _ = await self._attach()
            try:
                cp = {"rows": 2, "digest": "a" * 64}
                res, _ = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                # Must serve from daemon memory (resumeCalls still 1 from startup prewarm) and refresh cached_at!
                self.assertEqual(res["result"]["resumeCalls"], 1)
                self.assertTrue(res["result"]["reuseHistory"])
                refreshed_at = next(iter(worker.resume_cache.values()))[0]
                self.assertGreater(refreshed_at, expired_at + 100.0)

                list_res, _ = await self._rpc(r1, w1, 2, "session/list", {"cwd": str(self.root)})
                self.assertEqual(list_res["result"]["sessions"][0]["sessionId"], "main")
                self.assertGreater(worker._list_cache[str(self.root)][0], expired_at + 100.0)
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            await daemon.stop()

    async def test_delta_resume_cache_serves_background_reply_without_checkpoint_miss(self):
        state_file = self.root / "turn_state.json"
        state_file.write_text(json.dumps({
            "rows": 2,
            "digest": "a" * 64,
            "delta": [],
        }), encoding="utf-8")
        delta_agent = self.root / "delta_agent.py"
        delta_agent.write_text(
            "import json, os, sys\n"
            f"state_file = {str(state_file)!r}\n"
            "resume_calls = 0\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    params = pkt.get('params') or {}\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == 'session/list':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessions':[{'sessionId':'main','cwd':os.getcwd()}]}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        resume_calls += 1\n"
            "        st = json.loads(open(state_file).read())\n"
            "        sid = params['sessionId']\n"
            "        req_cp = params.get('checkpoint') or {}\n"
            "        cur_cp = {'rows': st['rows'], 'digest': st['digest']}\n"
            "        if req_cp == cur_cp:\n"
            "            reuse = True\n"
            "        elif req_cp == {'rows': 2, 'digest': 'a' * 64} and st['rows'] > 2:\n"
            "            reuse = True\n"
            "            for item in st['delta']:\n"
            "                print(json.dumps({'jsonrpc':'2.0','method':'_riptide/session/history','params':{'sessionId':sid,'update':item}}), flush=True)\n"
            "        else:\n"
            "            reuse = False\n"
            "        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':sid,'update':{'sessionUpdate':'usage_update','used':5000,'size':200000}}}), flush=True)\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'checkpoint':cur_cp,'reuseHistory':reuse,'configOptions':[],'resumeCalls':resume_calls}}), flush=True)\n"
        )
        cmd = [sys.executable, "-u", str(delta_agent)]
        key = (str(self.root), tuple(cmd))
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.03,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                if key in daemon.pool and daemon.pool[key].resume_cache:
                    break
                await asyncio.sleep(0.02)

            # Client 1 connects at checkpoint cp1 -> daemon learns client's checkpoint cp1!
            cp1 = {"rows": 2, "digest": "a" * 64}
            r1, w1, _ = await self._attach(command=cmd)
            res1, _ = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp1,
            })
            self.assertEqual(res1["result"]["checkpoint"], cp1)
            self.assertEqual(daemon._client_checkpoints[(key, "main")], (2, "a" * 64))

            # Background turn completes while client is disconnected (and worker is replaced).
            cp2 = {"rows": 4, "digest": "b" * 64}
            state_file.write_text(json.dumps({
                "rows": 4,
                "digest": "b" * 64,
                "delta": [
                    {"sessionUpdate": "user_message_chunk", "messageId": "10", "content": {"type": "text", "text": "ping"}},
                    {"sessionUpdate": "agent_message_chunk", "messageId": "11", "content": {"type": "text", "text": "pong while away"}},
                ],
            }), encoding="utf-8")
            # Close client 1 while worker is marked unparkable (simulating active_prompt disconnect).
            active_w = next(iter(daemon._active))
            active_w.unparkable = True
            w1.close()
            await w1.wait_closed()

            # Wait for fresh standby worker to replenish and prewarm BOTH cp1->cp2 delta AND cp2 exact!
            for _ in range(150):
                pooled = daemon.pool.get(key)
                if pooled is not None and len(pooled.resume_cache) >= 2:
                    break
                await asyncio.sleep(0.02)
            pooled = daemon.pool.get(key)
            self.assertIsNotNone(pooled)
            self.assertGreaterEqual(len(pooled.resume_cache), 2)

            # Client 2 reconnects with OLD checkpoint cp1 -> <1ms delta cache hit (resumeCalls == 1 from prewarm)!
            r2, w2, _ = await self._attach(command=cmd)
            try:
                res2, notifs2 = await self._rpc(r2, w2, 1, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp1,
                })
                self.assertEqual(res2["result"]["resumeCalls"], 1)
                self.assertEqual(res2["result"]["checkpoint"], cp2)
                self.assertTrue(res2["result"]["reuseHistory"])
                history_texts = [
                    n["params"]["update"]["content"]["text"]
                    for n in notifs2 if n.get("method") == "_riptide/session/history"
                ]
                self.assertEqual(history_texts, ["ping", "pong while away"])
                self.assertTrue(any(
                    n.get("method") == "session/update"
                    and n["params"]["update"].get("sessionUpdate") == "usage_update"
                    for n in notifs2
                ))

                # Reconnecting with NEW checkpoint cp2 also hits daemon memory with 0 history delta!
                res3, notifs3 = await self._rpc(r2, w2, 2, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp2,
                })
                self.assertEqual(res3["result"]["resumeCalls"], 1)
                self.assertEqual(res3["result"]["checkpoint"], cp2)
                self.assertTrue(res3["result"]["reuseHistory"])
                self.assertEqual([n for n in notifs3 if n.get("method") == "_riptide/session/history"], [])
            finally:
                w2.close()
                await w2.wait_closed()
        finally:
            await daemon.stop()

    async def test_prewarm_retry_waits_on_active_turn_lease_and_warms_immediately_when_cleared(self):
        import riptide_acp_daemon
        db_file = self.root / "state.db"
        conn = sqlite3.connect(str(db_file))
        try:
            conn.executescript("""
                CREATE TABLE sessions (
                    id TEXT PRIMARY KEY, message_count INTEGER, transcript_revision INTEGER,
                    model TEXT, model_config TEXT, title TEXT, ended_at REAL, last_activity_at REAL, session_key TEXT
                );
                CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT, content TEXT);
                CREATE TABLE session_turn_leases (conversation_id TEXT PRIMARY KEY, holder TEXT, acquired_at REAL, expires_at REAL);
                INSERT INTO sessions VALUES ('main', 2, 1, 'gpt', '{}', 'Main Chat', NULL, 100.0, 'key:main');
                INSERT INTO messages (session_id, role, content) VALUES ('main', 'user', 'hi'), ('main', 'assistant', 'hello');
                INSERT INTO session_turn_leases VALUES ('key:main', 'worker', 100.0, 9999999999.0);
            """)
            conn.commit()
        finally:
            conn.close()

        key = (str(self.root), tuple(self.command))
        orig_poll = riptide_acp_daemon.PREWARM_ACTIVE_TURN_POLL_SECONDS
        orig_delays = riptide_acp_daemon.PREWARM_RETRY_DELAYS
        riptide_acp_daemon.PREWARM_ACTIVE_TURN_POLL_SECONDS = 0.03
        riptide_acp_daemon.PREWARM_RETRY_DELAYS = (0.5, 1.0)
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.01,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            for _ in range(100):
                if key in daemon.pool:
                    break
                await asyncio.sleep(0.02)
            # While the turn lease is active, the warm worker MUST stay in `daemon.pool` (never popped!)
            # and resume_cache stays empty without burning retry attempts.
            await asyncio.sleep(0.12)
            worker = daemon.pool.get(key)
            self.assertIsNotNone(worker)
            self.assertFalse(worker.resume_cache)
            self.assertFalse(worker.prewarm_exhausted)

            # Clear the active turn lease -> prewarm_retry must warm immediately without waiting 0.5s!
            t0 = time.monotonic()
            conn = sqlite3.connect(str(db_file))
            conn.execute("DELETE FROM session_turn_leases")
            conn.commit()
            conn.close()

            for _ in range(100):
                pooled = daemon.pool.get(key)
                if pooled is not None and pooled.resume_cache:
                    break
                await asyncio.sleep(0.01)
            elapsed = time.monotonic() - t0
            self.assertTrue(daemon.pool[key].resume_cache)
            self.assertLess(elapsed, 0.4)
        finally:
            riptide_acp_daemon.PREWARM_ACTIVE_TURN_POLL_SECONDS = orig_poll
            riptide_acp_daemon.PREWARM_RETRY_DELAYS = orig_delays
            await daemon.stop()

    async def test_acquire_waits_for_in_flight_prewarm_retry_instead_of_cold_booting(self):
        import riptide_acp_daemon
        slow_prewarm_agent = self.root / "slow_prewarm_agent.py"
        marker = self.root / "list_count.txt"
        slow_prewarm_agent.write_text(
            "import json, os, sys, time\n"
            f"marker = {str(marker)!r}\n"
            "pid = os.getpid()\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentInfo':{'name':'slow','version':str(pid)},'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == 'session/list':\n"
            "        c = int(open(marker).read()) + 1 if os.path.exists(marker) else 1\n"
            "        open(marker, 'w').write(str(c))\n"
            "        sessions = [] if c == 1 else [{'sessionId':'main','cwd':os.getcwd()}]\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessions':sessions}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        time.sleep(0.18)\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'checkpoint':{'rows':2,'digest':'d'*64},'reuseHistory':False,'configOptions':[],'pid':pid}}), flush=True)\n"
        )
        cmd = [sys.executable, "-u", str(slow_prewarm_agent)]
        key = (str(self.root), tuple(cmd))
        orig_delays = riptide_acp_daemon.PREWARM_RETRY_DELAYS
        riptide_acp_daemon.PREWARM_RETRY_DELAYS = (0.04, 0.2)
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=0.01,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            # Wait until prewarm_retry has checked out the worker into `_prewarming`.
            for _ in range(150):
                if key in daemon._prewarming:
                    break
                await asyncio.sleep(0.01)
            self.assertIn(key, daemon._prewarming)
            prewarming_worker = daemon._prewarming[key][0]
            expected_pid = str(prewarming_worker.process.pid)

            # Client attaches WHILE prewarm_retry is holding the worker -> must reuse warm worker, NOT cold boot!
            r1, w1, hs1 = await self._attach(command=cmd)
            try:
                self.assertTrue(hs1["ok"])
                self.assertTrue(hs1["warm"])
                self.assertTrue(hs1["warmGateway"])
                res1, _ = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [],
                    "checkpoint": {"rows": 2, "digest": "d" * 64},
                })
                self.assertEqual(str(res1["result"]["pid"]), expected_pid)
                self.assertTrue(res1["result"]["reuseHistory"])
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            riptide_acp_daemon.PREWARM_RETRY_DELAYS = orig_delays
            await daemon.stop()

    def test_workspace_log_name_disambiguates_profile_workspace_dirs(self):
        from riptide_acp_daemon import _workspace_log_name
        self.assertEqual(_workspace_log_name("/root/.hermes/profiles/rack/workspace"), "rack/workspace")
        self.assertEqual(_workspace_log_name("/root/.hermes"), ".hermes")
        self.assertEqual(_workspace_log_name("/tmp/custom-ws"), "custom-ws")

    async def test_resume_stamps_history_update_count_on_live_cached_and_overflow_replays(self):
        state_file = self.root / "overflow_state.json"
        state_file.write_text(json.dumps({"count": 600, "rows": 600, "digest": "a" * 64}), encoding="utf-8")
        overflow_agent = self.root / "overflow_agent.py"
        overflow_agent.write_text(
            "import json, os, sys\n"
            f"state_file = {str(state_file)!r}\n"
            "resume_calls = 0\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    params = pkt.get('params') or {}\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        resume_calls += 1\n"
            "        st = json.loads(open(state_file).read())\n"
            "        sid = params['sessionId']\n"
            "        cur_cp = {'rows': st['rows'], 'digest': st['digest']}\n"
            "        req_cp = params.get('checkpoint')\n"
            "        reuse = req_cp == cur_cp\n"
            "        if not reuse:\n"
            "            for i in range(st['count']):\n"
            "                print(json.dumps({'jsonrpc':'2.0','method':'_riptide/session/history','params':{'sessionId':sid,'update':{'sessionUpdate':'agent_message_chunk','messageId':str(i),'content':{'type':'text','text':f'm{i}'}}}}), flush=True)\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'checkpoint':cur_cp,'reuseHistory':reuse,'configOptions':[],'resumeCalls':resume_calls}}), flush=True)\n",
            encoding="utf-8",
        )
        cmd = [sys.executable, "-u", str(overflow_agent)]
        key = (str(self.root), tuple(cmd))
        daemon = ACPDaemon(self.sock, profiles=[key], enforce_allowlist=True, replenish_delay=60.0)
        await daemon.start()
        try:
            r1, w1, _ = await self._attach(command=cmd)
            try:
                # 1. Cold full resume with 600 updates (> MAX_CACHED_DELTA_LINES=512):
                #    daemon must stamp exact historyUpdateCount == 600.
                res1, notifs1 = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [],
                })
                hist1 = [n for n in notifs1 if n.get("method") == "_riptide/session/history"]
                self.assertEqual(len(hist1), 600)
                self.assertEqual(res1["result"]["historyUpdateCount"], 600)
                self.assertFalse(res1["result"]["reuseHistory"])

                # 2. Exact checkpoint hit from daemon memory must stamp historyUpdateCount == 0.
                cp1 = res1["result"]["checkpoint"]
                res2, notifs2 = await self._rpc(r1, w1, 2, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp1,
                })
                self.assertEqual(res2["result"]["resumeCalls"], 1)
                self.assertTrue(res2["result"]["reuseHistory"])
                self.assertEqual(res2["result"]["historyUpdateCount"], 0)
                self.assertEqual([n for n in notifs2 if n.get("method") == "_riptide/session/history"], [])

                # 3. Overflowing checkpoint_miss (>512 updates) stamps 600 on live response and
                #    MUST NOT cache a truncated delta_key in resume_cache.
                stale_cp = {"rows": 10, "digest": "0" * 64}
                res3, notifs3 = await self._rpc(r1, w1, 3, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": stale_cp,
                })
                self.assertEqual(res3["result"]["resumeCalls"], 2)
                self.assertEqual(res3["result"]["historyUpdateCount"], 600)
                self.assertEqual(len([n for n in notifs3 if n.get("method") == "_riptide/session/history"]), 600)
                active_worker = next(iter(daemon._active))
                stale_cache_keys = [k for k in active_worker.resume_cache if k[3] == 10]
                self.assertEqual(stale_cache_keys, [])
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            await daemon.stop()

    async def test_resume_integrity_mismatch_fails_closed_and_is_not_cached(self):
        corrupt_agent = self.root / "corrupt_count_agent.py"
        corrupt_agent.write_text(
            "import json, sys\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    params = pkt.get('params') or {}\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        sid = params['sessionId']\n"
            "        for i in range(5):\n"
            "            print(json.dumps({'jsonrpc':'2.0','method':'_riptide/session/history','params':{'sessionId':sid,'update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':f'c{i}'}}}}), flush=True)\n"
            "        # Claim 20 updates were sent when only 5 arrived.\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'checkpoint':{'rows':20,'digest':'e'*64},'reuseHistory':False,'historyUpdateCount':20,'configOptions':[]}}), flush=True)\n",
            encoding="utf-8",
        )
        cmd = [sys.executable, "-u", str(corrupt_agent)]
        key = (str(self.root), tuple(cmd))
        daemon = ACPDaemon(self.sock, profiles=[key], enforce_allowlist=True, replenish_delay=60.0)
        await daemon.start()
        try:
            r1, w1, _ = await self._attach(command=cmd)
            try:
                res, _ = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [],
                })
                self.assertIn("error", res)
                self.assertNotIn("result", res)
                active_worker = next(iter(daemon._active))
                self.assertTrue(active_worker.unparkable)
                self.assertEqual(active_worker.resume_cache, {})
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            await daemon.stop()

    async def test_active_turn_lease_is_never_cached_in_resume_cache(self):
        db_file = self.root / "state.db"
        conn = sqlite3.connect(str(db_file))
        try:
            conn.executescript("""
                CREATE TABLE sessions (
                    id TEXT PRIMARY KEY, message_count INTEGER, transcript_revision INTEGER,
                    model TEXT, model_config TEXT, title TEXT, ended_at REAL, last_activity_at REAL, session_key TEXT
                );
                CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT, content TEXT);
                CREATE TABLE session_turn_leases (conversation_id TEXT PRIMARY KEY, holder TEXT, acquired_at REAL, expires_at REAL);
                INSERT INTO sessions VALUES ('main', 2, 1, 'gpt', '{}', 'Main Chat', NULL, 100.0, 'key:main');
                INSERT INTO messages (session_id, role, content) VALUES ('main', 'user', 'hi'), ('main', 'assistant', 'hello');
                INSERT INTO session_turn_leases VALUES ('key:main', 'worker', 100.0, 9999999999.0);
            """)
            conn.commit()
        finally:
            conn.close()

        key = (str(self.root), tuple(self.command))
        daemon = ACPDaemon(self.sock, profiles=[key], enforce_allowlist=True, replenish_delay=60.0)
        await daemon.start()
        try:
            r1, w1, _ = await self._attach()
            try:
                cp = {"rows": 2, "digest": "a" * 64}
                res1, _ = await self._rpc(r1, w1, 1, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res1["result"]["resumeCalls"], 1)
                active_worker = next(iter(daemon._active))
                self.assertEqual(active_worker.resume_cache, {})

                # Even with unchanged DB stat, the second resume must go live while the lease is active!
                res2, _ = await self._rpc(r1, w1, 2, "_riptide/session/resume", {
                    "sessionId": "main", "cwd": str(self.root), "mcpServers": [], "checkpoint": cp,
                })
                self.assertEqual(res2["result"]["resumeCalls"], 2)
            finally:
                w1.close()
                await w1.wait_closed()
        finally:
            await daemon.stop()

    async def test_timed_out_prewarm_marks_worker_unparkable_and_does_not_park(self):
        import riptide_acp_daemon
        stalling_agent = self.root / "stalling_prewarm_agent.py"
        stalling_agent.write_text(
            "import json, os, sys, time\n"
            "for raw in sys.stdin:\n"
            "    pkt = json.loads(raw)\n"
            "    mid = pkt.get('id')\n"
            "    method = pkt.get('method')\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == 'session/list':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessions':[{'sessionId':'main','cwd':os.getcwd()}]}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        time.sleep(0.5)\n"
            "        print(json.dumps({'jsonrpc':'2.0','method':'_riptide/session/history','params':{'sessionId':'main','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'stray'}}}}), flush=True)\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'checkpoint':{'rows':1,'digest':'f'*64},'reuseHistory':False,'configOptions':[]}}), flush=True)\n",
            encoding="utf-8",
        )
        cmd = [sys.executable, "-u", str(stalling_agent)]
        key = (str(self.root), tuple(cmd))
        orig_timeout = riptide_acp_daemon.PREWARM_RESUME_TIMEOUT_SECONDS
        riptide_acp_daemon.PREWARM_RESUME_TIMEOUT_SECONDS = 0.12
        daemon = ACPDaemon(
            self.sock,
            profiles=[key],
            enforce_allowlist=True,
            replenish_delay=60.0,
            profile_meta={key: {"mcp_servers": []}},
        )
        await daemon.start()
        try:
            # Wait for the initial replenish task to finish (timeout ~0.12s).
            for _ in range(80):
                if key not in daemon._replenish_tasks:
                    break
                await asyncio.sleep(0.02)
            # Timed-out prewarm worker MUST be discarded instead of parked in pool.
            self.assertNotIn(key, daemon.pool)
        finally:
            riptide_acp_daemon.PREWARM_RESUME_TIMEOUT_SECONDS = orig_timeout
            await daemon.stop()


if __name__ == "__main__":
    unittest.main()
