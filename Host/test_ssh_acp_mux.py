import asyncio
import base64
import json
import os
from pathlib import Path
import shlex
import sys
import tempfile
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

import riptide_acp_daemon
import ssh_acp_mux


FAKE_AGENT = """
import json, os, sys
name = sys.argv[1]
for raw in sys.stdin:
    pkt = json.loads(raw)
    mid = pkt.get("id")
    method = pkt.get("method")
    if method == "initialize":
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": 1,
            "agentInfo": {"name": name, "pid": os.getpid()},
            "agentCapabilities": {"loadSession": True},
        }}), flush=True)
    elif method == "session/list":
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {
            "sessions": [{"sessionId": f"{name}-main", "cwd": os.getcwd(), "title": name}],
        }}), flush=True)
"""


def _make_keypair():
    priv = Ed25519PrivateKey.generate()
    pub = priv.public_key().public_bytes(Encoding.OpenSSH, PublicFormat.OpenSSH).decode("ascii")
    return priv, pub


def _sign(priv, challenge, ch, workspace):
    sig = priv.sign(ssh_acp_mux.mux_challenge_message(challenge, ch, workspace))
    return base64.b64encode(sig).decode("ascii")


class SSHACPMuxTests(unittest.IsolatedAsyncioTestCase):
    async def test_multiplexes_two_authorized_profiles_over_one_process_with_daemon(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws1 = root / "ws1"
            ws2 = root / "ws2"
            ws1.mkdir()
            ws2.mkdir()
            agent_script = root / "fake_agent.py"
            agent_script.write_text(FAKE_AGENT)

            priv1, pub1 = _make_keypair()
            priv2, pub2 = _make_keypair()
            priv_rogue, pub_rogue = _make_keypair()

            wrapper = Path(__file__).resolve().parent / "ssh_acp.py"
            cmd1 = [sys.executable, str(agent_script), "agent-one"]
            cmd2 = [sys.executable, str(agent_script), "agent-two"]

            sock_path = Path(tempfile.mkdtemp(prefix="rt-mux-d-", dir="/tmp")) / "d.sock"
            daemon = riptide_acp_daemon.ACPDaemon(
                sock_path,
                profiles=[(str(ws1), tuple(cmd1)), (str(ws2), tuple(cmd2))],
                enforce_allowlist=True,
                replenish_delay=0.05,
            )
            await daemon.start()
            try:
                def auth_line(ws, cmd, pub, comment):
                    full = [sys.executable, str(wrapper), "--workspace", str(ws),
                            "--daemon-socket", str(sock_path), "--", *cmd]
                    quoted = shlex.join(full).replace('"', r'\"')
                    return f'restrict,command="{quoted}" {pub} {comment}'

                auth_keys = root / "authorized_keys"
                auth_keys.write_text("\n".join([
                    auth_line(ws1, cmd1, pub1, "profile-1"),
                    auth_line(ws2, cmd2, pub2, "profile-2"),
                ]) + "\n")
                os.chmod(auth_keys, 0o600)

                proc = await asyncio.create_subprocess_exec(
                    sys.executable, str(wrapper),
                    "--workspace", str(ws1),
                    "--daemon-socket", str(sock_path),
                    "--authorized-keys", str(auth_keys),
                    "--", *cmd1,
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                    env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp-mux"},
                )
                try:
                    async def read_frame():
                        line = await asyncio.wait_for(proc.stdout.readline(), timeout=5.0)
                        if not line:
                            err = await asyncio.wait_for(proc.stderr.read(), timeout=2.0)
                            self.fail(f"EOF from mux; stderr={err!r}")
                        return json.loads(line)

                    async def write_frame(obj):
                        proc.stdin.write(json.dumps(obj, separators=(",", ":")).encode() + b"\n")
                        await proc.stdin.drain()

                    hello = await read_frame()
                    self.assertEqual(hello["mux"], "hello")
                    self.assertEqual(hello["version"], 1)
                    self.assertTrue(hello.get("pipelining"))
                    challenge = hello["challenge"]
                    self.assertEqual(len(challenge), 64)

                    # Host-level ping/pong works immediately
                    await write_frame({"mux": "ping", "id": "p1"})
                    pong = await read_frame()
                    self.assertEqual(pong, {"mux": "pong", "id": "p1"})

                    # Rogue key rejected
                    await write_frame({
                        "mux": "open", "ch": "rogue", "workspace": str(ws1),
                        "publicKey": pub_rogue, "signature": _sign(priv_rogue, challenge, "rogue", str(ws1)),
                    })
                    err1 = await read_frame()
                    self.assertEqual(err1["mux"], "error")
                    self.assertEqual(err1["ch"], "rogue")
                    self.assertEqual(err1["code"], "unauthorized")

                    # Cross-workspace key attempt rejected (key 1 cannot open ws2!)
                    await write_frame({
                        "mux": "open", "ch": "cross", "workspace": str(ws2),
                        "publicKey": pub1, "signature": _sign(priv1, challenge, "cross", str(ws2)),
                    })
                    err2 = await read_frame()
                    self.assertEqual(err2["mux"], "error")
                    self.assertEqual(err2["code"], "unauthorized")

                    # Invalid signature rejected
                    await write_frame({
                        "mux": "open", "ch": "badsig", "workspace": str(ws1),
                        "publicKey": pub1, "signature": _sign(priv2, challenge, "badsig", str(ws1)),
                    })
                    err3 = await read_frame()
                    self.assertEqual(err3["mux"], "error")
                    self.assertEqual(err3["code"], "unauthorized")

                    # Open BOTH authorized channels concurrently over the SAME single mux process
                    await write_frame({
                        "mux": "open", "ch": "c1", "workspace": str(ws1),
                        "publicKey": pub1, "signature": _sign(priv1, challenge, "c1", str(ws1)),
                    })
                    await write_frame({
                        "mux": "open", "ch": "c2", "workspace": str(ws2),
                        "publicKey": pub2, "signature": _sign(priv2, challenge, "c2", str(ws2)),
                    })
                    opened = {((await read_frame())["ch"]), ((await read_frame())["ch"])}
                    self.assertEqual(opened, {"c1", "c2"})

                    # Send initialize on both channels simultaneously
                    init_req = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                "params": {"protocolVersion": 1, "clientCapabilities": {}}}
                    await write_frame({"mux": "data", "ch": "c1", "msg": init_req})
                    await write_frame({"mux": "data", "ch": "c2", "msg": init_req})
                    replies = {}
                    for _ in range(2):
                        pkt = await read_frame()
                        self.assertEqual(pkt["mux"], "data")
                        replies[pkt["ch"]] = pkt["msg"]["result"]
                    self.assertEqual(replies["c1"]["agentInfo"]["name"], "agent-one")
                    self.assertEqual(replies["c2"]["agentInfo"]["name"], "agent-two")
                    # Verify ssh_acp capability decoration ran on both channels
                    self.assertEqual(replies["c1"]["agentCapabilities"]["_meta"]["riptide.app/attachments"], 1)
                    self.assertEqual(replies["c2"]["agentCapabilities"]["_meta"]["riptide.app/attachments"], 1)

                    # Close channel c1 without affecting c2
                    await write_frame({"mux": "close", "ch": "c1"})
                    closed = await read_frame()
                    self.assertEqual(closed, {"mux": "closed", "ch": "c1"})

                    await write_frame({
                        "mux": "data", "ch": "c2",
                        "msg": {"jsonrpc": "2.0", "id": 2, "method": "session/list", "params": {"cwd": str(ws2)}},
                    })
                    listed = await read_frame()
                    self.assertEqual(listed["ch"], "c2")
                    self.assertEqual(listed["msg"]["result"]["sessions"][0]["sessionId"], "agent-two-main")

                    # Pipelined open + data in the same burst (without waiting for `opened` first!)
                    await write_frame({
                        "mux": "open", "ch": "c3", "workspace": str(ws1),
                        "publicKey": pub1, "signature": _sign(priv1, challenge, "c3", str(ws1)),
                    })
                    await write_frame({"mux": "data", "ch": "c3", "msg": init_req})
                    got_opened = False
                    got_init = None
                    for _ in range(2):
                        frame = await read_frame()
                        if frame.get("mux") == "opened" and frame.get("ch") == "c3":
                            got_opened = True
                        elif frame.get("mux") == "data" and frame.get("ch") == "c3":
                            got_init = frame["msg"]["result"]
                    self.assertTrue(got_opened)
                    self.assertIsNotNone(got_init)
                    self.assertEqual(got_init["agentInfo"]["name"], "agent-one")
                finally:
                    proc.stdin.close()
                    await asyncio.wait_for(proc.wait(), timeout=5.0)
            finally:
                await daemon.stop()
                if sock_path.parent.exists():
                    for p in sock_path.parent.iterdir():
                        p.unlink(missing_ok=True)
                    sock_path.parent.rmdir()

    async def test_daemon_websocket_mux_end_to_end_and_auth_hardening(self):
        import socket as sock_mod
        import websockets
        from riptide_acp_daemon import ACPDaemon

        with sock_mod.socket(sock_mod.AF_INET, sock_mod.SOCK_STREAM) as probe:
            probe.bind(("127.0.0.1", 0))
            ws_port = probe.getsockname()[1]

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws1 = root / "ws1"
            ws1.mkdir()
            agent1 = root / "agent1.py"
            agent1.write_text(FAKE_AGENT)

            priv1, pub1 = _make_keypair()
            priv_bad, pub_bad = _make_keypair()
            host_dir = Path(__file__).resolve().parent
            ssh_acp_path = host_dir / "ssh_acp.py"
            cmd1 = [sys.executable, str(agent1), "ws-agent-one"]
            sock_path = Path(tempfile.mkdtemp(prefix="riptide-ws-mux-", dir="/tmp")) / "d.sock"
            full = [sys.executable, str(ssh_acp_path), "--workspace", str(ws1),
                    "--daemon-socket", str(sock_path), "--", *cmd1]
            quoted = shlex.join(full).replace('"', r'\"')
            auth_keys = root / "authorized_keys"
            auth_keys.write_text(f'restrict,command="{quoted}" {pub1} ws-profile-1\n', encoding="utf-8")
            os.chmod(auth_keys, 0o600)

            advertised = "wss://riptide.example.com/mux"
            daemon = ACPDaemon(
                sock_path,
                profiles=[(str(ws1), tuple(cmd1))],
                enforce_allowlist=True,
                replenish_delay=60.0,
                ws_listen_host="127.0.0.1",
                ws_listen_port=ws_port,
                ws_mux_url=advertised,
                authorized_keys_path=auth_keys,
            )
            await daemon.start()
            try:
                # 1. Wrong path is rejected immediately
                async with websockets.connect(f"ws://127.0.0.1:{ws_port}/wrong") as bad_ws:
                    with self.assertRaises(websockets.exceptions.ConnectionClosed) as ctx:
                        await asyncio.wait_for(bad_ws.recv(), timeout=2.0)
                    self.assertEqual(ctx.exception.code, 1008)

                # 2. Repeated invalid auth attempts abort the socket
                async with websockets.connect(f"ws://127.0.0.1:{ws_port}/mux") as unauth_ws:
                    hello = json.loads(await asyncio.wait_for(unauth_ws.recv(), timeout=2.0))
                    self.assertEqual(hello["mux"], "hello")
                    self.assertEqual(hello["wsMuxUrl"], advertised)
                    for idx in range(3):
                        bad_sig = _sign(priv_bad, hello["challenge"], f"bad{idx}", str(ws1))
                        await unauth_ws.send(json.dumps({
                            "mux": "open", "ch": f"bad{idx}", "workspace": str(ws1),
                            "publicKey": pub_bad, "signature": bad_sig,
                        }))
                        err = json.loads(await asyncio.wait_for(unauth_ws.recv(), timeout=2.0))
                        self.assertEqual(err["mux"], "error")
                    with self.assertRaises(websockets.exceptions.ConnectionClosed):
                        await asyncio.wait_for(unauth_ws.recv(), timeout=2.0)

                # 3. Valid Ed25519 open + pipelined initialize + ping/pong works end-to-end
                async with websockets.connect(f"ws://127.0.0.1:{ws_port}/mux") as ws:
                    hello = json.loads(await asyncio.wait_for(ws.recv(), timeout=2.0))
                    self.assertEqual(hello["mux"], "hello")
                    self.assertTrue(hello["pipelining"])
                    self.assertEqual(hello["wsMuxUrl"], advertised)
                    challenge = hello["challenge"]

                    await ws.send(json.dumps({
                        "mux": "open", "ch": "c1", "workspace": str(ws1),
                        "publicKey": pub1, "signature": _sign(priv1, challenge, "c1", str(ws1)),
                    }))
                    await ws.send(json.dumps({
                        "mux": "data", "ch": "c1",
                        "msg": {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                "params": {"protocolVersion": 1, "clientCapabilities": {}}},
                    }))

                    got_opened = False
                    got_init = None
                    for _ in range(2):
                        frame = json.loads(await asyncio.wait_for(ws.recv(), timeout=3.0))
                        if frame.get("mux") == "opened" and frame.get("ch") == "c1":
                            got_opened = True
                        elif frame.get("mux") == "data" and frame.get("ch") == "c1":
                            got_init = frame["msg"]["result"]
                    self.assertTrue(got_opened)
                    self.assertIsNotNone(got_init)
                    self.assertEqual(got_init["agentInfo"]["name"], "ws-agent-one")

                    await ws.send(json.dumps({"mux": "ping", "id": "p1"}))
                    pong = json.loads(await asyncio.wait_for(ws.recv(), timeout=2.0))
                    self.assertEqual(pong, {"mux": "pong", "id": "p1"})
            finally:
                await daemon.stop()
                if sock_path.parent.exists():
                    for p in sock_path.parent.iterdir():
                        p.unlink(missing_ok=True)
                    sock_path.parent.rmdir()

    def test_validate_ws_mux_url_and_caddy_block(self):
        import importlib.util
        import ssh_acp_mux

        self.assertEqual(
            ssh_acp_mux.validate_ws_mux_url("wss://riptide.sablehouse.studio/mux"),
            "wss://riptide.sablehouse.studio/mux",
        )
        self.assertIsNone(ssh_acp_mux.validate_ws_mux_url("ws://riptide.sablehouse.studio/mux"))
        self.assertIsNone(ssh_acp_mux.validate_ws_mux_url("https://riptide.sablehouse.studio/mux"))
        self.assertIsNone(ssh_acp_mux.validate_ws_mux_url("wss://user:pass@riptide.sablehouse.studio/mux"))

        deploy_path = Path(__file__).resolve().parent / "deploy" / "enable-acp-daemon.py"
        spec = importlib.util.spec_from_file_location("enable_acp_daemon", deploy_path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        block = mod.render_caddy_ws_block("riptide.sablehouse.studio", 8789)
        self.assertIn("riptide.sablehouse.studio {", block)
        self.assertIn("reverse_proxy 127.0.0.1:8789 {", block)
        self.assertIn("handle /mux {", block)
        self.assertIn("respond 404", block)

    async def test_mux_channels_bind_distinct_authenticated_senders_on_shared_workspace(self):
        echo_agent = """
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    method = req.get("method")
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
    else:
        result = {"method": method, "params": req.get("params")}
    print(json.dumps({"jsonrpc": "2.0", "id": req.get("id"), "result": result}), flush=True)
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            shared_ws = root / "sable-socials"
            shared_ws.mkdir()
            agent = root / "agent.py"
            agent.write_text(echo_agent, encoding="utf-8")

            skye_priv, skye_pub = _make_keypair()
            eric_priv, eric_pub = _make_keypair()
            wrapper = Path(__file__).resolve().parent / "ssh_acp.py"
            agent_cmd = [sys.executable, str(agent)]

            def key_line(pub, sender, label):
                full = [sys.executable, str(wrapper), "--workspace", str(shared_ws),
                        "--sender", sender, "--no-daemon", "--", *agent_cmd]
                quoted = shlex.join(full).replace('"', r'\"')
                return f'restrict,command="{quoted}" {pub} {label}\n'

            auth_keys = root / "authorized_keys"
            auth_keys.write_text(
                key_line(skye_pub, "Skye", "skye-device") + key_line(eric_pub, "Eric", "eric-device"),
                encoding="utf-8",
            )
            os.chmod(auth_keys, 0o600)

            proc = await asyncio.create_subprocess_exec(
                sys.executable, str(wrapper), "--workspace", str(shared_ws),
                "--no-daemon", "--authorized-keys", str(auth_keys), "--", *agent_cmd,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp-mux"},
            )

            async def read_frame():
                line = await asyncio.wait_for(proc.stdout.readline(), timeout=5.0)
                self.assertTrue(line, "Unexpected EOF from mux process")
                return json.loads(line)

            async def write_frame(obj):
                proc.stdin.write(json.dumps(obj, separators=(",", ":")).encode("utf-8") + b"\n")
                await proc.stdin.drain()

            try:
                hello = await read_frame()
                challenge = hello["challenge"]

                await write_frame({
                    "mux": "open", "ch": "skye", "workspace": str(shared_ws),
                    "publicKey": skye_pub, "signature": _sign(skye_priv, challenge, "skye", str(shared_ws)),
                })
                await write_frame({
                    "mux": "open", "ch": "eric", "workspace": str(shared_ws),
                    "publicKey": eric_pub, "signature": _sign(eric_priv, challenge, "eric", str(shared_ws)),
                })
                opened = {(await read_frame())["ch"], (await read_frame())["ch"]}
                self.assertEqual(opened, {"skye", "eric"})

                init_req = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                            "params": {"protocolVersion": 1, "clientCapabilities": {}}}
                await write_frame({"mux": "data", "ch": "skye", "msg": init_req})
                await write_frame({"mux": "data", "ch": "eric", "msg": init_req})
                inits = {}
                for _ in range(2):
                    pkt = await read_frame()
                    inits[pkt["ch"]] = pkt["msg"]["result"]
                self.assertEqual(inits["skye"]["agentCapabilities"]["_meta"]["riptide.app/sender"], "Skye")
                self.assertEqual(inits["eric"]["agentCapabilities"]["_meta"]["riptide.app/sender"], "Eric")

                await write_frame({
                    "mux": "data", "ch": "skye",
                    "msg": {"jsonrpc": "2.0", "id": 2, "method": "session/prompt",
                            "params": {"sessionId": "main", "prompt": [{"type": "text", "text": "Ready to post"}]}},
                })
                await write_frame({
                    "mux": "data", "ch": "eric",
                    "msg": {"jsonrpc": "2.0", "id": 2, "method": "session/prompt",
                            "params": {"sessionId": "main", "prompt": [{"type": "text", "text": "Looks good"}]}},
                })
                prompts = {}
                for _ in range(2):
                    pkt = await read_frame()
                    prompts[pkt["ch"]] = pkt["msg"]["result"]["params"]["prompt"][0]["text"]
                self.assertEqual(prompts["skye"], "[Riptide sender: Skye]\nReady to post")
                self.assertEqual(prompts["eric"], "[Riptide sender: Eric]\nLooks good")
            finally:
                proc.stdin.close()
                await asyncio.wait_for(proc.wait(), timeout=5.0)


if __name__ == "__main__":
    unittest.main()
