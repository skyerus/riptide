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


def _sign(priv, challenge, ch, workspace, *, service=None):
    sig = priv.sign(ssh_acp_mux.mux_challenge_message(challenge, ch, workspace, service=service))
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

    async def test_websocket_mux_multiplexes_attention_notification_reply_and_terminal_services(self):
        import socket as sock_mod
        import uuid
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

            # Fake attention relay Unix socket handling both register and reply lookup.
            att_dir = Path(tempfile.mkdtemp(prefix="rt-att-", dir="/tmp"))
            att_sock = att_dir / "att.sock"
            received_attention = []

            async def handle_attention(reader, writer):
                try:
                    raw = await reader.readline()
                    req = json.loads(raw)
                    received_attention.append(req)
                    if req.get("operation") == "reply":
                        reply = {"ok": True, "text": f"Full reply for {req['chat']}:{req['eventID']}"}
                    else:
                        reply = {"ok": True}
                    writer.write(json.dumps(reply).encode("utf-8") + b"\n")
                    await writer.drain()
                finally:
                    writer.close()
                    await writer.wait_closed()

            att_server = await asyncio.start_unix_server(handle_attention, path=str(att_sock))

            priv1, pub1 = _make_keypair()
            default_priv, default_pub = _make_keypair()
            sender_priv, sender_pub = _make_keypair()
            notif_priv, notif_pub = _make_keypair()
            notif_device_id = str(uuid.uuid4())
            host_dir = Path(__file__).resolve().parent
            ssh_acp_path = host_dir / "ssh_acp.py"
            cmd1 = [sys.executable, str(agent1), "ws-svc-agent"]
            sock_path = Path(tempfile.mkdtemp(prefix="rt-ws-svc-", dir="/tmp")) / "d.sock"

            acp_line_argv = [
                sys.executable, str(ssh_acp_path),
                "--workspace", str(ws1),
                "--enable-terminal",
                "--attention-socket", str(att_sock),
                "--daemon-socket", str(sock_path),
                "--", *cmd1,
            ]
            default_line_argv = [
                sys.executable, str(ssh_acp_path),
                "--workspace", str(ws1),
                "--disable-terminal",
                "--daemon-socket", str(sock_path),
                "--", *cmd1,
            ]
            sender_line_argv = [
                sys.executable, str(ssh_acp_path),
                "--workspace", str(ws1),
                "--enable-terminal",
                "--sender", "Eric",
                "--daemon-socket", str(sock_path),
                "--", *cmd1,
            ]
            notif_line_argv = [
                sys.executable, str(ssh_acp_path),
                "--attention-socket", str(att_sock),
                "--notification-device", notif_device_id,
                "--workspace", str(ws1),
            ]
            auth_keys = root / "authorized_keys"
            auth_keys.write_text(
                f'restrict,command="{shlex.join(acp_line_argv).replace(chr(34), chr(92)+chr(34))}" {pub1} main-profile\n'
                f'restrict,command="{shlex.join(default_line_argv).replace(chr(34), chr(92)+chr(34))}" {default_pub} no-terminal-profile\n'
                f'restrict,command="{shlex.join(sender_line_argv).replace(chr(34), chr(92)+chr(34))}" {sender_pub} sender-profile\n'
                f'restrict,command="{shlex.join(notif_line_argv).replace(chr(34), chr(92)+chr(34))}" {notif_pub} notif-device\n',
                encoding="utf-8",
            )
            os.chmod(auth_keys, 0o600)

            daemon = ACPDaemon(
                sock_path,
                profiles=[(str(ws1), tuple(cmd1))],
                enforce_allowlist=True,
                replenish_delay=0.05,
                ws_listen_host="127.0.0.1",
                ws_listen_port=ws_port,
                ws_mux_url="wss://riptide.example.com/mux",
                authorized_keys_path=auth_keys,
            )
            await daemon.start()
            try:
                def sign_svc(priv, challenge, ch, workspace, service):
                    sig = priv.sign(ssh_acp_mux.mux_challenge_message(challenge, ch, workspace, service=service))
                    return base64.b64encode(sig).decode("ascii")

                async with websockets.connect(f"ws://127.0.0.1:{ws_port}/mux") as ws:
                    hello = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                    self.assertEqual(hello["mux"], "hello")
                    self.assertIn("attention", hello.get("services", []))
                    self.assertIn("terminal", hello.get("services", []))
                    self.assertIn("notification-reply", hello.get("services", []))
                    challenge = hello["challenge"]

                    # 1. In-process attention channel (zero subprocess spawn!)
                    await ws.send(json.dumps({
                        "mux": "open", "ch": "att1", "workspace": str(ws1),
                        "service": "attention",
                        "publicKey": pub1,
                        "signature": sign_svc(priv1, challenge, "att1", str(ws1), "attention"),
                    }))
                    await ws.send(json.dumps({
                        "mux": "data", "ch": "att1",
                        "msg": {"operation": "register", "body": {"id": notif_device_id, "workspace": notif_device_id, "policy": {"delivery": "all"}}},
                    }))
                    att_reply = None
                    for _ in range(4):
                        pkt = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                        if pkt.get("mux") == "data" and pkt.get("ch") == "att1":
                            att_reply = pkt["msg"]
                            break
                    self.assertEqual(att_reply, {"ok": True})

                    # 2. Normal key MUST NOT open notification-reply service
                    await ws.send(json.dumps({
                        "mux": "open", "ch": "bad-nr", "workspace": str(ws1),
                        "service": "notification-reply",
                        "publicKey": pub1,
                        "signature": sign_svc(priv1, challenge, "bad-nr", str(ws1), "notification-reply"),
                    }))
                    err_nr = None
                    for _ in range(4):
                        pkt = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                        if pkt.get("ch") == "bad-nr":
                            err_nr = pkt
                            break
                    self.assertIsNotNone(err_nr)
                    self.assertEqual(err_nr["mux"], "error")
                    self.assertEqual(err_nr["code"], "unauthorized")

                    # 3. Notification-reply key MUST NOT open ACP service
                    await ws.send(json.dumps({
                        "mux": "open", "ch": "bad-acp", "workspace": str(ws1),
                        "publicKey": notif_pub,
                        "signature": sign_svc(notif_priv, challenge, "bad-acp", str(ws1), "acp"),
                    }))
                    err_acp = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                    self.assertEqual(err_acp["ch"], "bad-acp")
                    self.assertEqual(err_acp["mux"], "error")
                    self.assertEqual(err_acp["code"], "unauthorized")

                    # 4. Notification-reply key opens notification-reply in-process over WSS
                    await ws.send(json.dumps({
                        "mux": "open", "ch": "nr1", "workspace": str(ws1),
                        "service": "notification-reply",
                        "publicKey": notif_pub,
                        "signature": sign_svc(notif_priv, challenge, "nr1", str(ws1), "notification-reply"),
                    }))
                    await ws.send(json.dumps({
                        "mux": "data", "ch": "nr1",
                        "msg": {"chat": "main", "eventID": "evt-42"},
                    }))
                    nr_reply = None
                    for _ in range(4):
                        pkt = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                        if pkt.get("mux") == "data" and pkt.get("ch") == "nr1":
                            nr_reply = pkt["msg"]
                            break
                    self.assertEqual(nr_reply, {"ok": True, "text": "Full reply for main:evt-42"})

                    # 5. Non-opted-in key and restricted --sender key MUST NOT open terminal service
                    for bad_ch, bad_priv, bad_pub in (
                        ("term-no-opt", default_priv, default_pub),
                        ("term-sender", sender_priv, sender_pub),
                    ):
                        await ws.send(json.dumps({
                            "mux": "open", "ch": bad_ch, "workspace": str(ws1),
                            "service": "terminal",
                            "publicKey": bad_pub,
                            "signature": sign_svc(bad_priv, challenge, bad_ch, str(ws1), "terminal"),
                        }))
                        term_err = None
                        for _ in range(4):
                            pkt = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                            if pkt.get("ch") == bad_ch:
                                term_err = pkt
                                break
                        self.assertIsNotNone(term_err)
                        self.assertEqual(term_err["mux"], "error")
                        self.assertEqual(term_err["code"], "unauthorized")

                    # 6. Opted-in owner key opens terminal service over the same WSS connection without SSH
                    await ws.send(json.dumps({
                        "mux": "open", "ch": "term1", "workspace": str(ws1),
                        "service": "terminal",
                        "publicKey": pub1,
                        "signature": sign_svc(priv1, challenge, "term1", str(ws1), "terminal"),
                    }))
                    await ws.send(json.dumps({
                        "mux": "data", "ch": "term1",
                        "msg": {"type": "start", "cols": 80, "rows": 24},
                    }))
                    term_started = False
                    for _ in range(8):
                        pkt = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                        if pkt.get("mux") == "data" and pkt.get("ch") == "term1":
                            term_started = True
                            break
                    self.assertTrue(term_started)
                    await ws.send(json.dumps({"mux": "close", "ch": "term1"}))
            finally:
                await daemon.stop()
                att_server.close()
                await att_server.wait_closed()
                for folder in (sock_path.parent, att_dir):
                    if folder.exists():
                        for p in folder.iterdir():
                            p.unlink(missing_ok=True)
                        folder.rmdir()

    async def test_websocket_mux_discover_recovers_authorized_profiles_and_rejects_forged_or_notification_keys(self):
        import socket as sock_mod
        import uuid
        import websockets
        from riptide_acp_daemon import ACPDaemon

        with sock_mod.socket(sock_mod.AF_INET, sock_mod.SOCK_STREAM) as probe:
            probe.bind(("127.0.0.1", 0))
            ws_port = probe.getsockname()[1]

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws_main = root / ".hermes"
            ws_sub = root / "profiles" / "sable-house" / "workspace"
            ws_main.mkdir(parents=True)
            ws_sub.mkdir(parents=True)
            profile_state_dir = root / "profile-state"
            profile_state_dir.mkdir(mode=0o700)
            os.chmod(profile_state_dir, 0o700)
            main_state = profile_state_dir / "default.json"
            main_state.write_text(json.dumps("Oriel"), encoding="utf-8")
            os.chmod(main_state, 0o600)

            manifest = root / "riptide-pairing-manifest.json"
            manifest.write_text(json.dumps({
                "sender": "Skye",
                "targets": {
                    "sable-house": {
                        "name": "SABLE HOUSE",
                        "workspace": str(ws_sub),
                        "mainSessionID": "local-sable-house-main",
                        "sender": "Skye",
                    }
                }
            }), encoding="utf-8")
            os.chmod(manifest, 0o600)

            agent_script = root / "fake_hermes.py"
            agent_script.write_text(FAKE_AGENT, encoding="utf-8")

            priv_main, pub_main = _make_keypair()
            priv_sub, pub_sub = _make_keypair()
            priv_stale, pub_stale = _make_keypair()
            priv_notif, pub_notif = _make_keypair()

            host_dir = Path(__file__).resolve().parent
            ssh_acp_path = host_dir / "ssh_acp.py"
            sock_path = Path(tempfile.mkdtemp(prefix="rt-disc-", dir="/tmp")) / "d.sock"

            cmd_main = [sys.executable, str(agent_script), "main-hermes"]
            cmd_sub = [sys.executable, str(agent_script), "sable-house"]

            def fmt_line(argv, pub, label):
                quoted = shlex.join(argv).replace('"', r'\"')
                return f'restrict,command="{quoted}" {pub} {label}\n'

            auth_keys = root / "authorized_keys"
            auth_keys.write_text(
                fmt_line([
                    sys.executable, str(ssh_acp_path),
                    "--workspace", str(ws_main),
                    "--sender", "Skye",
                    "--pairing-config", str(manifest),
                    "--agent-profile-state", str(main_state),
                    "--daemon-socket", str(sock_path),
                    "--", *cmd_main,
                ], pub_main, "main")
                + fmt_line([
                    sys.executable, str(ssh_acp_path),
                    "--workspace", str(ws_sub),
                    "--sender", "Skye",
                    "--pairing-config", str(manifest),
                    "--daemon-socket", str(sock_path),
                    "--", *cmd_sub,
                ], pub_sub, "sable-house")
                + fmt_line([
                    sys.executable, str(ssh_acp_path),
                    "--attention-socket", str(root / "att.sock"),
                    "--notification-device", str(uuid.uuid4()),
                    "--workspace", str(ws_main),
                ], pub_notif, "notif"),
                encoding="utf-8",
            )
            os.chmod(auth_keys, 0o600)

            daemon = ACPDaemon(
                sock_path,
                profiles=[(str(ws_main), tuple(cmd_main)), (str(ws_sub), tuple(cmd_sub))],
                enforce_allowlist=True,
                replenish_delay=60.0,
                ws_listen_host="127.0.0.1",
                ws_listen_port=ws_port,
                ws_mux_url="wss://riptide.example.com/mux",
                authorized_keys_path=auth_keys,
            )
            await daemon.start()
            try:
                def sign_discover(priv, challenge, pub):
                    sig = priv.sign(ssh_acp_mux.mux_discover_message(challenge, pub))
                    return base64.b64encode(sig).decode("ascii")

                async with websockets.connect(f"ws://127.0.0.1:{ws_port}/mux") as ws:
                    hello = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                    self.assertTrue(hello.get("discover"))
                    challenge = hello["challenge"]

                    # Mixed batch: 2 authorized keys + 1 stale unknown key + 1 notification-only key
                    await ws.send(json.dumps({
                        "mux": "discover",
                        "id": "d1",
                        "keys": [
                            {"publicKey": pub_stale, "signature": sign_discover(priv_stale, challenge, pub_stale)},
                            {"publicKey": pub_notif, "signature": sign_discover(priv_notif, challenge, pub_notif)},
                            {"publicKey": pub_main, "signature": sign_discover(priv_main, challenge, pub_main)},
                            {"publicKey": pub_sub, "signature": sign_discover(priv_sub, challenge, pub_sub)},
                        ],
                    }))
                    reply = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                    self.assertEqual(reply["mux"], "discovered")
                    self.assertEqual(reply["id"], "d1")
                    self.assertEqual(reply["wsMuxUrl"], "wss://riptide.example.com/mux")
                    by_pub = {row["publicKey"]: row for row in reply["profiles"]}
                    self.assertEqual(set(by_pub.keys()), {pub_main, pub_sub})

                    # Main profile uses custom agent_profile_state name + ACP session/list fallback
                    self.assertEqual(by_pub[pub_main]["name"], "Oriel")
                    self.assertEqual(by_pub[pub_main]["workspace"], str(ws_main))
                    self.assertEqual(by_pub[pub_main]["mainSessionID"], "main-hermes-main")
                    self.assertEqual(by_pub[pub_main]["sender"], "Skye")
                    self.assertEqual(by_pub[pub_main]["kind"], "hermes")

                    # Sub-profile uses manifest name + manifest mainSessionID
                    self.assertEqual(by_pub[pub_sub]["name"], "SABLE HOUSE")
                    self.assertEqual(by_pub[pub_sub]["workspace"], str(ws_sub))
                    self.assertEqual(by_pub[pub_sub]["mainSessionID"], "local-sable-house-main")
                    self.assertEqual(by_pub[pub_sub]["sender"], "Skye")

                # Forged signature MUST NOT return authorized profile metadata
                async with websockets.connect(f"ws://127.0.0.1:{ws_port}/mux") as ws:
                    hello = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                    challenge = hello["challenge"]
                    await ws.send(json.dumps({
                        "mux": "discover",
                        "id": "d-forged",
                        "keys": [
                            {"publicKey": pub_main, "signature": sign_discover(priv_stale, challenge, pub_main)},
                        ],
                    }))
                    reply = json.loads(await asyncio.wait_for(ws.recv(), timeout=5.0))
                    self.assertEqual(reply["mux"], "discovered")
                    self.assertEqual(reply["profiles"], [])
            finally:
                await daemon.stop()
                if sock_path.parent.exists():
                    for p in sock_path.parent.iterdir():
                        p.unlink(missing_ok=True)
                    sock_path.parent.rmdir()

    async def test_websocket_outbound_overflow_aborts_socket_instead_of_dropping_frames(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws_dir = root / "ws"
            ws_dir.mkdir()
            priv, pub = _make_keypair()
            keys_path = root / "authorized_keys"
            burst_script = root / "burst_agent.py"
            burst_script.write_text(
                "import json, sys\n"
                "for raw in sys.stdin:\n"
                "    pkt = json.loads(raw)\n"
                "    if pkt.get('method') == 'initialize':\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':pkt['id'],'result':{'protocolVersion':1,'agentCapabilities':{}}}), flush=True)\n"
                "    elif pkt.get('method') == 'session/prompt':\n"
                "        for i in range(20):\n"
                "            print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'s1','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':f'c{i}'}}}}), flush=True)\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':pkt['id'],'result':{'stopReason':'end_turn'}}), flush=True)\n",
                encoding="utf-8",
            )
            wrapper = Path(__file__).resolve().with_name("ssh_acp.py")
            cmd = shlex.join([
                sys.executable, str(wrapper),
                "--workspace", str(ws_dir),
                "--", sys.executable, str(burst_script),
            ]).replace('"', r'\"')
            keys_path.write_text(f'restrict,command="{cmd}" {pub} riptide-overflow\n', encoding="utf-8")
            os.chmod(keys_path, 0o600)

            class SlowFakeWebSocket:
                def __init__(self):
                    self.inbound: asyncio.Queue[str | None] = asyncio.Queue()
                    self.sent: list[dict] = []
                    self.block_sends = asyncio.Event()
                    self.block_sends.set()  # initially unblocked
                    self.close_codes: list[int] = []
                    self.closed = asyncio.Event()

                def __aiter__(self):
                    return self

                async def __anext__(self):
                    item = await self.inbound.get()
                    if item is None:
                        raise StopAsyncIteration
                    return item

                async def send(self, payload: str):
                    await self.block_sends.wait()
                    self.sent.append(json.loads(payload))

                async def close(self, code: int = 1000):
                    self.close_codes.append(code)
                    self.closed.set()
                    await self.inbound.put(None)

            fake_ws = SlowFakeWebSocket()
            server_task = asyncio.create_task(
                ssh_acp_mux.serve_mux_websocket(
                    fake_ws,
                    keys_path,
                    outbound_queue_maxsize=4,
                    require_auth_timeout=5.0,
                )
            )
            try:
                # Wait for hello
                for _ in range(50):
                    if fake_ws.sent:
                        break
                    await asyncio.sleep(0.02)
                self.assertTrue(fake_ws.sent)
                challenge = fake_ws.sent[0]["challenge"]

                # Open channel & initialize
                await fake_ws.inbound.put(json.dumps({
                    "mux": "open",
                    "ch": "c1",
                    "workspace": str(ws_dir),
                    "publicKey": pub,
                    "signature": _sign(priv, challenge, "c1", str(ws_dir)),
                }))
                for _ in range(100):
                    if any(m.get("mux") == "opened" for m in fake_ws.sent):
                        break
                    await asyncio.sleep(0.02)
                self.assertTrue(any(m.get("mux") == "opened" for m in fake_ws.sent))

                await fake_ws.inbound.put(json.dumps({
                    "mux": "data",
                    "ch": "c1",
                    "msg": {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}},
                }))
                for _ in range(100):
                    if any(m.get("mux") == "data" and m.get("msg", {}).get("id") == 1 for m in fake_ws.sent):
                        break
                    await asyncio.sleep(0.02)

                # Simulate iOS suspending socket reads, then trigger a 20-frame burst (> maxsize=4).
                fake_ws.block_sends.clear()
                await fake_ws.inbound.put(json.dumps({
                    "mux": "data",
                    "ch": "c1",
                    "msg": {"jsonrpc": "2.0", "id": 2, "method": "session/prompt", "params": {"sessionId": "s1", "prompt": [{"type": "text", "text": "go"}]}},
                }))

                # Server MUST abort and close with 1008 promptly rather than silently dropping frames.
                await asyncio.wait_for(fake_ws.closed.wait(), timeout=3.0)
                await asyncio.wait_for(server_task, timeout=3.0)
                self.assertEqual(fake_ws.close_codes, [1008])
            finally:
                fake_ws.block_sends.set()
                if not server_task.done():
                    server_task.cancel()
                    try:
                        await server_task
                    except asyncio.CancelledError:
                        pass

    async def test_websocket_backpressure_delivers_large_history_replay_above_queue_maxsize_without_dropping(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws_dir = root / "ws"
            ws_dir.mkdir()
            priv, pub = _make_keypair()
            keys_path = root / "authorized_keys"
            large_replay_script = root / "large_replay_agent.py"
            total_updates = 2500
            large_replay_script.write_text(
                "import json, sys\n"
                f"TOTAL = {total_updates}\n"
                "for raw in sys.stdin:\n"
                "    pkt = json.loads(raw)\n"
                "    method = pkt.get('method')\n"
                "    if method == 'initialize':\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':pkt['id'],'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
                "    elif method == '_riptide/session/resume':\n"
                "        sid = pkt['params']['sessionId']\n"
                "        for i in range(TOTAL):\n"
                "            print(json.dumps({'jsonrpc':'2.0','method':'_riptide/session/history','params':{'sessionId':sid,'update':{'sessionUpdate':'agent_message_chunk','messageId':str(i),'content':{'type':'text','text':f'u{i}'}}}}), flush=True)\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':pkt['id'],'result':{'checkpoint':{'rows':TOTAL,'digest':'a'*64},'reuseHistory':False,'configOptions':[]}}), flush=True)\n",
                encoding="utf-8",
            )
            wrapper = Path(__file__).resolve().with_name("ssh_acp.py")
            cmd = shlex.join([
                sys.executable, str(wrapper),
                "--workspace", str(ws_dir),
                "--", sys.executable, "-u", str(large_replay_script),
            ]).replace('"', r'\"')
            keys_path.write_text(f'restrict,command="{cmd}" {pub} riptide-large-replay\n', encoding="utf-8")
            os.chmod(keys_path, 0o600)

            class PacedFakeWebSocket:
                def __init__(self):
                    self.inbound: asyncio.Queue[str | None] = asyncio.Queue()
                    self.sent: list[dict] = []
                    self.resume_done = asyncio.Event()
                    self.close_codes: list[int] = []

                def __aiter__(self):
                    return self

                async def __anext__(self):
                    item = await self.inbound.get()
                    if item is None:
                        raise StopAsyncIteration
                    return item

                async def send(self, payload: str):
                    # Simulate a paced network consumer (slower than local pipe reads,
                    # forcing async backpressure across out_queue maxsize=32).
                    if len(self.sent) % 64 == 0:
                        await asyncio.sleep(0.002)
                    else:
                        await asyncio.sleep(0)
                    msg = json.loads(payload)
                    self.sent.append(msg)
                    if msg.get("mux") == "data" and msg.get("msg", {}).get("id") == 2:
                        self.resume_done.set()

                async def close(self, code: int = 1000):
                    self.close_codes.append(code)
                    await self.inbound.put(None)

            fake_ws = PacedFakeWebSocket()
            server_task = asyncio.create_task(
                ssh_acp_mux.serve_mux_websocket(
                    fake_ws,
                    keys_path,
                    outbound_queue_maxsize=32,
                    outbound_drain_timeout=2.0,
                    require_auth_timeout=5.0,
                )
            )
            try:
                for _ in range(50):
                    if fake_ws.sent:
                        break
                    await asyncio.sleep(0.02)
                challenge = fake_ws.sent[0]["challenge"]

                await fake_ws.inbound.put(json.dumps({
                    "mux": "open",
                    "ch": "c1",
                    "workspace": str(ws_dir),
                    "publicKey": pub,
                    "signature": _sign(priv, challenge, "c1", str(ws_dir)),
                }))
                for _ in range(100):
                    if any(m.get("mux") == "opened" for m in fake_ws.sent):
                        break
                    await asyncio.sleep(0.02)

                await fake_ws.inbound.put(json.dumps({
                    "mux": "data",
                    "ch": "c1",
                    "msg": {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}},
                }))
                for _ in range(100):
                    if any(m.get("mux") == "data" and m.get("msg", {}).get("id") == 1 for m in fake_ws.sent):
                        break
                    await asyncio.sleep(0.02)

                await fake_ws.inbound.put(json.dumps({
                    "mux": "data",
                    "ch": "c1",
                    "msg": {"jsonrpc": "2.0", "id": 2, "method": "_riptide/session/resume", "params": {"sessionId": "main", "cwd": str(ws_dir), "mcpServers": []}},
                }))

                await asyncio.wait_for(fake_ws.resume_done.wait(), timeout=10.0)
                history_frames = [
                    m["msg"]["params"]["update"]["messageId"]
                    for m in fake_ws.sent
                    if m.get("mux") == "data" and m.get("msg", {}).get("method") == "_riptide/session/history"
                ]
                self.assertEqual(len(history_frames), total_updates)
                self.assertEqual(history_frames[0], "0")
                self.assertEqual(history_frames[-1], str(total_updates - 1))
                reply = next(m["msg"] for m in fake_ws.sent if m.get("mux") == "data" and m.get("msg", {}).get("id") == 2)
                self.assertEqual(reply["result"]["historyUpdateCount"], total_updates)
                self.assertEqual(fake_ws.close_codes, [])

                await fake_ws.inbound.put(None)
                await asyncio.wait_for(server_task, timeout=3.0)
                self.assertEqual(fake_ws.close_codes, [1000])
            finally:
                if not server_task.done():
                    server_task.cancel()
                    try:
                        await server_task
                    except asyncio.CancelledError:
                        pass

    async def test_h2_010_stalled_channel_overflow_never_deadlocks_mux_or_healthy_channels(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws_stalled = root / "stalled"
            ws_healthy = root / "healthy"
            ws_stalled.mkdir()
            ws_healthy.mkdir()
            priv_s, pub_s = _make_keypair()
            priv_h, pub_h = _make_keypair()
            keys_path = root / "authorized_keys"

            # Stalled agent never drains stdin after spawning.
            stalled_script = root / "stalled_agent.py"
            stalled_script.write_text("import time\ntime.sleep(30)\n", encoding="utf-8")
            healthy_script = root / "healthy_agent.py"
            healthy_script.write_text(FAKE_AGENT, encoding="utf-8")

            wrapper = Path(__file__).resolve().with_name("ssh_acp.py")

            def _line(ws, script, pub, label, *extra_args):
                cmd = shlex.join([
                    sys.executable, str(wrapper),
                    "--workspace", str(ws),
                    "--", sys.executable, str(script), *extra_args,
                ]).replace('"', r'\"')
                return f'restrict,command="{cmd}" {pub} {label}\n'

            keys_path.write_text(
                _line(ws_stalled, stalled_script, pub_s, "stalled")
                + _line(ws_healthy, healthy_script, pub_h, "healthy", "healthy-agent"),
                encoding="utf-8",
            )
            os.chmod(keys_path, 0o600)

            class _QueueWS:
                def __init__(self):
                    self.inbound: asyncio.Queue[str | None] = asyncio.Queue()
                    self.sent: list[dict] = []
                    self.close_codes: list[int] = []

                def __aiter__(self):
                    return self

                async def __anext__(self):
                    item = await self.inbound.get()
                    if item is None:
                        raise StopAsyncIteration
                    return item

                async def send(self, payload: str):
                    self.sent.append(json.loads(payload))

                async def close(self, code: int = 1000):
                    self.close_codes.append(code)
                    await self.inbound.put(None)

            ws = _QueueWS()
            server_task = asyncio.create_task(
                ssh_acp_mux.serve_mux_websocket(ws, keys_path, require_auth_timeout=5.0)
            )
            try:
                for _ in range(50):
                    if ws.sent:
                        break
                    await asyncio.sleep(0.02)
                challenge = ws.sent[0]["challenge"]

                # Open both channels
                await ws.inbound.put(json.dumps({
                    "mux": "open", "ch": "s1", "workspace": str(ws_stalled),
                    "publicKey": pub_s, "signature": _sign(priv_s, challenge, "s1", str(ws_stalled)),
                }))
                await ws.inbound.put(json.dumps({
                    "mux": "open", "ch": "h1", "workspace": str(ws_healthy),
                    "publicKey": pub_h, "signature": _sign(priv_h, challenge, "h1", str(ws_healthy)),
                }))
                for _ in range(100):
                    opened = {m.get("ch") for m in ws.sent if m.get("mux") == "opened"}
                    if {"s1", "h1"} <= opened:
                        break
                    await asyncio.sleep(0.02)
                self.assertTrue({"s1", "h1"} <= {m.get("ch") for m in ws.sent if m.get("mux") == "opened"})

                # Flood stalled channel well past maxsize=256 with valid admitted packets so
                # agent.stdin pipe fills, to_agent() blocks on drain(), and target_queue overflows.
                big_text = "x" * 32768
                for idx in range(300):
                    await ws.inbound.put(json.dumps({
                        "mux": "data",
                        "ch": "s1",
                        "msg": {
                            "jsonrpc": "2.0",
                            "id": idx + 1,
                            "method": "session/prompt",
                            "params": {
                                "sessionId": "main",
                                "prompt": [{"type": "text", "text": big_text}],
                            },
                        },
                    }))

                # Send a ping AND a healthy channel initialize right after the flood.
                await ws.inbound.put(json.dumps({"mux": "ping", "id": "alive-check"}))
                await ws.inbound.put(json.dumps({
                    "mux": "data", "ch": "h1",
                    "msg": {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}},
                }))

                # Mux must stay responsive: pong + healthy reply + overflow error on s1 ONLY.
                deadline = asyncio.get_running_loop().time() + 5.0
                while asyncio.get_running_loop().time() < deadline:
                    has_pong = any(m.get("mux") == "pong" and m.get("id") == "alive-check" for m in ws.sent)
                    has_healthy = any(
                        m.get("mux") == "data" and m.get("ch") == "h1" and m.get("msg", {}).get("id") == 1
                        for m in ws.sent
                    )
                    has_overflow = any(
                        m.get("mux") == "error" and m.get("ch") == "s1" and m.get("code") == "channel_overflow"
                        for m in ws.sent
                    )
                    if has_pong and has_healthy and has_overflow:
                        break
                    await asyncio.sleep(0.02)

                self.assertTrue(
                    any(m.get("mux") == "error" and m.get("ch") == "s1" and m.get("code") == "channel_overflow" for m in ws.sent)
                )
                self.assertTrue(any(m.get("mux") == "closed" and m.get("ch") == "s1" for m in ws.sent))
                self.assertTrue(any(m.get("mux") == "pong" and m.get("id") == "alive-check" for m in ws.sent))
                self.assertTrue(
                    any(m.get("mux") == "data" and m.get("ch") == "h1" and m.get("msg", {}).get("id") == 1 for m in ws.sent)
                )

                await ws.inbound.put(None)
                await asyncio.wait_for(server_task, timeout=3.0)
            finally:
                if not server_task.done():
                    server_task.cancel()
                    try:
                        await server_task
                    except asyncio.CancelledError:
                        pass

    async def test_h2_008_discover_lookup_before_verify_concurrency_cap_and_anchored_keys(self):
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws_dir = root / "ws"
            ws_dir.mkdir()
            priv_ok, pub_ok = _make_keypair()
            wrapper = Path(__file__).resolve().with_name("ssh_acp.py")
            cmd_ok = shlex.join([
                sys.executable, str(wrapper),
                "--workspace", str(ws_dir),
                "--", sys.executable, "-c", "pass",
            ]).replace('"', r'\"')

            # 1. Anchored authorized_keys parser rejects comment-injected command/key & missing restrict
            _, pub_bad1 = _make_keypair()
            _, pub_bad2 = _make_keypair()
            _, pub_bad3 = _make_keypair()
            sample_keys = "\n".join([
                f'restrict,command="{cmd_ok}" {pub_ok} legit',
                # Missing restrict
                f'command="{cmd_ok}" {pub_bad1} missing-restrict',
                # Forbidden agent-forwarding option
                f'restrict,agent-forwarding,command="{cmd_ok}" {pub_bad2} forbidden-opt',
                # Key first, command="..." smuggled inside trailing comment
                f'{pub_bad3} comment command="{cmd_ok}"',
            ]) + "\n"
            parsed_entries = ssh_acp_mux.parse_authorized_mux_entries(sample_keys)
            self.assertEqual(set(parsed_entries.keys()), {pub_ok})

            # 2. open_channel rejects relative --attention-socket and invalid --attention-profile
            priv_rel, pub_rel = _make_keypair()
            priv_badp, pub_badp = _make_keypair()
            cmd_rel = shlex.join([
                sys.executable, str(wrapper),
                "--workspace", str(ws_dir),
                "--attention-socket", "relative/att.sock",
                "--", sys.executable, "-c", "pass",
            ]).replace('"', r'\"')
            cmd_badp = shlex.join([
                sys.executable, str(wrapper),
                "--workspace", str(ws_dir),
                "--attention-socket", str(root / "att.sock"),
                "--attention-profile", "../escape",
                "--", sys.executable, "-c", "pass",
            ]).replace('"', r'\"')
            keys_path = root / "authorized_keys"
            keys_path.write_text(
                f'restrict,command="{cmd_ok}" {pub_ok} ok\n'
                f'restrict,command="{cmd_rel}" {pub_rel} rel\n'
                f'restrict,command="{cmd_badp}" {pub_badp} badp\n',
                encoding="utf-8",
            )
            os.chmod(keys_path, 0o600)

            class _FakeWS:
                def __init__(self):
                    self.inbound: asyncio.Queue[str | None] = asyncio.Queue()
                    self.sent: list[dict] = []
                    self.close_codes: list[int] = []

                def __aiter__(self):
                    return self

                async def __anext__(self):
                    item = await self.inbound.get()
                    if item is None:
                        raise StopAsyncIteration
                    return item

                async def send(self, payload: str):
                    self.sent.append(json.loads(payload))

                async def close(self, code: int = 1000):
                    self.close_codes.append(code)
                    await self.inbound.put(None)

            # 3. Unknown keys in discover NEVER invoke verify_discover_signature (0 Ed25519 verifications)
            ws = _FakeWS()
            unknown_keys = []
            for _ in range(16):
                p_u, pub_u = _make_keypair()
                unknown_keys.append((p_u, pub_u))

            verify_calls = 0
            real_verify = ssh_acp_mux.verify_discover_signature

            def counting_verify(*args, **kwargs):
                nonlocal verify_calls
                verify_calls += 1
                return real_verify(*args, **kwargs)

            with patch.object(ssh_acp_mux, "verify_discover_signature", side_effect=counting_verify):
                srv = asyncio.create_task(
                    ssh_acp_mux.serve_mux_websocket(ws, keys_path, require_auth_timeout=5.0, max_auth_failures=10)
                )
                try:
                    for _ in range(50):
                        if ws.sent:
                            break
                        await asyncio.sleep(0.02)
                    challenge = ws.sent[0]["challenge"]

                    await ws.inbound.put(json.dumps({
                        "mux": "discover",
                        "id": "unknown-burst",
                        "keys": [
                            {
                                "publicKey": pub_u,
                                "signature": base64.b64encode(
                                    p_u.sign(ssh_acp_mux.mux_discover_message(challenge, pub_u))
                                ).decode("ascii"),
                            }
                            for p_u, pub_u in unknown_keys
                        ],
                    }))
                    for _ in range(100):
                        if any(m.get("mux") == "discovered" and m.get("id") == "unknown-burst" for m in ws.sent):
                            break
                        await asyncio.sleep(0.02)
                    self.assertTrue(any(m.get("id") == "unknown-burst" and m.get("profiles") == [] for m in ws.sent))
                    self.assertEqual(verify_calls, 0, "Unknown keys must be rejected before Ed25519 verification")

                    # Invalid attention_socket / attention_profile rejected with invalid_configuration
                    await ws.inbound.put(json.dumps({
                        "mux": "open", "ch": "att-rel", "service": "attention",
                        "workspace": str(ws_dir), "publicKey": pub_rel,
                        "signature": _sign(priv_rel, challenge, "att-rel", str(ws_dir), service="attention"),
                    }))
                    await ws.inbound.put(json.dumps({
                        "mux": "open", "ch": "att-badp", "service": "attention",
                        "workspace": str(ws_dir), "publicKey": pub_badp,
                        "signature": _sign(priv_badp, challenge, "att-badp", str(ws_dir), service="attention"),
                    }))
                    for _ in range(100):
                        errs = {m.get("ch"): m.get("code") for m in ws.sent if m.get("mux") == "error"}
                        if "att-rel" in errs and "att-badp" in errs:
                            break
                        await asyncio.sleep(0.02)
                    errs = {m.get("ch"): m.get("code") for m in ws.sent if m.get("mux") == "error"}
                    self.assertEqual(errs.get("att-rel"), "invalid_configuration")
                    self.assertEqual(errs.get("att-badp"), "invalid_configuration")

                    await ws.inbound.put(None)
                    await asyncio.wait_for(srv, timeout=3.0)
                finally:
                    if not srv.done():
                        srv.cancel()
                        try:
                            await srv
                        except asyncio.CancelledError:
                            pass

            # 4. Concurrent discover cap rejects overflow cleanly
            ws2 = _FakeWS()
            gate = asyncio.Event()

            async def slow_resolve(*_args, **_kwargs):
                await gate.wait()
                return None

            with patch.object(ssh_acp_mux, "resolve_discovered_profile", side_effect=slow_resolve):
                srv2 = asyncio.create_task(
                    ssh_acp_mux.serve_mux_websocket(ws2, keys_path, require_auth_timeout=5.0, max_auth_failures=10)
                )
                try:
                    for _ in range(50):
                        if ws2.sent:
                            break
                        await asyncio.sleep(0.02)
                    ch2 = ws2.sent[0]["challenge"]
                    valid_sig = base64.b64encode(
                        priv_ok.sign(ssh_acp_mux.mux_discover_message(ch2, pub_ok))
                    ).decode("ascii")
                    for idx in range(ssh_acp_mux.MAX_CONCURRENT_DISCOVER + 2):
                        await ws2.inbound.put(json.dumps({
                            "mux": "discover",
                            "id": f"d-{idx}",
                            "keys": [{"publicKey": pub_ok, "signature": valid_sig}],
                        }))
                    for _ in range(100):
                        if any(m.get("code") == "too_many_requests" for m in ws2.sent):
                            break
                        await asyncio.sleep(0.02)
                    self.assertTrue(any(m.get("code") == "too_many_requests" for m in ws2.sent))
                    gate.set()
                    await ws2.inbound.put(None)
                    await asyncio.wait_for(srv2, timeout=3.0)
                finally:
                    gate.set()
                    if not srv2.done():
                        srv2.cancel()
                        try:
                            await srv2
                        except asyncio.CancelledError:
                            pass

    async def test_h2_013_ch_write_line_sanitizes_non_json_and_pump_outbound_error_closes_1008(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws_dir = root / "ws"
            ws_dir.mkdir()
            priv, pub = _make_keypair()
            noisy_agent = root / "noisy_agent.py"
            noisy_agent.write_text(
                "import json, sys\n"
                "for raw in sys.stdin:\n"
                "    pkt = json.loads(raw)\n"
                "    if pkt.get('method') == 'initialize':\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':pkt['id'],'result':{'protocolVersion':1,'agentCapabilities':{}}}), flush=True)\n"
                "    else:\n"
                "        print('NOT JSON NOISE }{', flush=True)\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':pkt['id'],'result':{'ok':True}}), flush=True)\n",
                encoding="utf-8",
            )
            wrapper = Path(__file__).resolve().with_name("ssh_acp.py")
            cmd = shlex.join([
                sys.executable, str(wrapper),
                "--workspace", str(ws_dir),
                "--", sys.executable, str(noisy_agent),
            ]).replace('"', r'\"')
            keys_path = root / "authorized_keys"
            keys_path.write_text(f'restrict,command="{cmd}" {pub} noisy\n', encoding="utf-8")
            os.chmod(keys_path, 0o600)

            # 1. Subprocess writing non-JSON noise on stdout must not corrupt mux framing
            fake_wrapper = root / "ssh_acp.py"
            fake_wrapper.write_text(
                "import sys\n"
                "sys.stdout.write('Traceback (most recent call last):\\n')\n"
                "sys.stdout.write('{\"event\":\"ready\",\"ok\":true}\\n')\n"
                "sys.stdout.flush()\n",
                encoding="utf-8",
            )
            sub_cmd = shlex.join([
                sys.executable, str(fake_wrapper),
                "--workspace", str(ws_dir),
                "--enable-terminal",
                "--", sys.executable, str(noisy_agent),
            ]).replace('"', r'\"')
            keys_sub = root / "authorized_keys_sub"
            keys_sub.write_text(f'restrict,command="{sub_cmd}" {pub} noisy-sub\n', encoding="utf-8")
            os.chmod(keys_sub, 0o600)

            class _RecordingWS:
                def __init__(self, *, fail_after=None):
                    self.inbound: asyncio.Queue[str | None] = asyncio.Queue()
                    self.raw_sent: list[str] = []
                    self.sent: list[dict] = []
                    self.close_codes: list[int] = []
                    self.closed = asyncio.Event()
                    self.fail_after = fail_after

                def __aiter__(self):
                    return self

                async def __anext__(self):
                    item = await self.inbound.get()
                    if item is None:
                        raise StopAsyncIteration
                    return item

                async def send(self, payload: str):
                    if self.fail_after is not None and len(self.raw_sent) >= self.fail_after:
                        raise ConnectionResetError("socket send failed")
                    self.raw_sent.append(payload)
                    self.sent.append(json.loads(payload))

                async def close(self, code: int = 1000):
                    self.close_codes.append(code)
                    self.closed.set()
                    await self.inbound.put(None)

            ws_sub = _RecordingWS()
            t_sub = asyncio.create_task(ssh_acp_mux.serve_mux_websocket(ws_sub, keys_sub, require_auth_timeout=5.0))
            try:
                for _ in range(50):
                    if ws_sub.sent:
                        break
                    await asyncio.sleep(0.02)
                ch_sub = ws_sub.sent[0]["challenge"]
                await ws_sub.inbound.put(json.dumps({
                    "mux": "open", "ch": "term1", "service": "terminal",
                    "workspace": str(ws_dir), "publicKey": pub,
                    "signature": _sign(priv, ch_sub, "term1", str(ws_dir), service="terminal"),
                }))
                for _ in range(100):
                    if any(m.get("mux") == "data" and m.get("ch") == "term1" for m in ws_sub.sent):
                        break
                    await asyncio.sleep(0.02)
                # Every emitted WebSocket frame parsed cleanly as valid JSON; stray non-JSON line dropped.
                data_msgs = [m["msg"] for m in ws_sub.sent if m.get("mux") == "data" and m.get("ch") == "term1"]
                self.assertEqual(data_msgs, [{"event": "ready", "ok": True}])
                await ws_sub.inbound.put(None)
                await asyncio.wait_for(t_sub, timeout=3.0)
            finally:
                if not t_sub.done():
                    t_sub.cancel()
                    try:
                        await t_sub
                    except asyncio.CancelledError:
                        pass

            # 2. pump_outbound exception calls on_abort("outbound_error") and closes with code 1008 (not 1000)
            ws_fail = _RecordingWS(fail_after=1)  # allow hello, fail on next send
            t_fail = asyncio.create_task(ssh_acp_mux.serve_mux_websocket(ws_fail, keys_path, require_auth_timeout=5.0))
            try:
                for _ in range(50):
                    if ws_fail.sent:
                        break
                    await asyncio.sleep(0.02)
                ch_fail = ws_fail.sent[0]["challenge"]
                await ws_fail.inbound.put(json.dumps({
                    "mux": "open", "ch": "c1", "workspace": str(ws_dir),
                    "publicKey": pub, "signature": _sign(priv, ch_fail, "c1", str(ws_dir)),
                }))
                await asyncio.wait_for(ws_fail.closed.wait(), timeout=3.0)
                await asyncio.wait_for(t_fail, timeout=3.0)
                self.assertEqual(ws_fail.close_codes, [1008])
            finally:
                if not t_fail.done():
                    t_fail.cancel()
                    try:
                        await t_fail
                    except asyncio.CancelledError:
                        pass


if __name__ == "__main__":
    unittest.main()
