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


if __name__ == "__main__":
    unittest.main()
