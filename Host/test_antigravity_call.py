import asyncio
import json
import math
import os
from pathlib import Path
import pwd
import socket
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from antigravity_call import ACCOUNT, AGENT, TOOL, TOOL_SERVER, CallMedia, GoogleCall, write_agent
from hermes_ssh_talk import TalkError


class GatewayFixture:
    def __init__(self):
        self.requests = []
        self.runtime = "antigravity_acp"
        self.completed = asyncio.Event()
        self.admitted = asyncio.Event()
        self.events = asyncio.Queue()

    async def rpc(self, method, **params):
        self.requests.append((method, params))
        if method == "config.get":
            return {"value": self.runtime, "options": {"antigravity_acp": "Google Antigravity"}}
        self.assert_target(params["session_id"])
        common = {"ref": {"session_id": "existing-hermes-chat"}, "admission_id": "saved-voice-admission"}
        if method == "prompt.submit":
            self.admitted.set()
            return common
        if method == "prompt.receipt":
            await self.completed.wait()
            return {**common, "status": "terminal", "result": {"final_response": "Hermes completed the check."}}
        raise AssertionError(f"Unexpected call {method}")

    @staticmethod
    def assert_target(session):
        if session != "existing-hermes-chat":
            raise AssertionError("The call left its bound chat")


class GoogleCallTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.call = GoogleCall(Path("/profile"), Path("/workspace"), None)
        self.client = self.call.client = GatewayFixture()
        self.call.target = "existing-hermes-chat"

    def test_empty_global_manifest_allows_calls_without_enabling_global_tools(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / ".gemini" / "config" / "mcp_config.json"
            config.parent.mkdir(parents=True)
            account = SimpleNamespace(pw_dir=temp, pw_uid=os.getuid())
            with patch("antigravity_call.available", return_value=True), patch("antigravity_call.pwd.getpwnam", return_value=account):
                for payload in (b"", b'{"mcpServers":{}}'):
                    with self.subTest(payload=payload):
                        config.write_bytes(payload)
                        self.call.subscription()
                for payload in (b" ", b'{"mcpServers":{"unrelated":{}}}'):
                    with self.subTest(payload=payload):
                        config.write_bytes(payload)
                        with self.assertRaisesRegex(TalkError, "disabled"):
                            self.call.subscription()

    async def test_uses_same_chat_and_leaves_permission_decisions_to_hermes(self):
        self.call.work = asyncio.create_task(self.call.submit("spoken-1", "Check the release."))
        self.call.drain = asyncio.create_task(self.call.drain_gateway())
        try:
            await asyncio.wait_for(self.client.admitted.wait(), 1)
            await self.client.events.put({"params": {"type": "approval.request", "session_id": self.call.target}})
            await asyncio.sleep(0)
            self.assertFalse(self.call.work.done())
            self.assertTrue(any(event.get("pending") for event in self.call.activity))
            self.client.completed.set()
            self.assertEqual(await asyncio.wait_for(self.call.work, 1), "Hermes completed the check.")
            submitted = next(params for method, params in self.client.requests if method == "prompt.submit")
            self.assertEqual(submitted["text"], "Check the release.")
            self.assertEqual(submitted["surface"], "voice-live")
            self.assertEqual([event["role"] for event in self.call.activity if event["type"] == "transcript"],
                             ["user", "assistant"])
            self.assertEqual({method for method, _ in self.client.requests}, {"config.get", "prompt.submit", "prompt.receipt"})
        finally:
            await self.call.close()

    async def test_switching_away_refuses_the_spoken_request(self):
        self.client.runtime = "codex_app_server"
        with self.assertRaisesRegex(TalkError, "wrongChat"):
            await self.call.submit("speech-2", "Use this workspace.")
        self.assertEqual([method for method, _ in self.client.requests], ["config.get"])

    async def test_only_the_bound_chat_is_exposed_to_the_google_voice_agent(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            write_agent(path, "/usr/bin/python3", "/riptide/antigravity_call.py", path / "chat.sock")
            definition = (path / ".agents" / "agents" / f"{AGENT}.md").read_text()
            self.assertIn('commandExecutionPolicy: "off"', definition)
            self.assertIn("tools: [send_message]", definition)
            servers = json.loads((path / ".agents" / "mcp_config.json").read_text())["mcpServers"]
            self.assertEqual(list(servers), [TOOL_SERVER])
            self.assertEqual(servers[TOOL_SERVER]["args"][-2:], ["mcp", str(path / "chat.sock")])
            self.assertEqual(servers[TOOL_SERVER]["enabledTools"], [TOOL])
            self.assertEqual(servers[TOOL_SERVER]["tools"], {TOOL: {"eager": True}})

    @unittest.skipUnless(hasattr(socket, "SO_PEERCRED"), "requires Linux Unix socket credentials")
    async def test_cli_mcp_request_cannot_select_a_different_chat(self):
        self.call.session = SimpleNamespace(connected=True)
        self.call.account = SimpleNamespace(pw_uid=os.getuid())
        self.client.completed.set()
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "relay.sock"
            async with await asyncio.start_unix_server(self.call.receive, path):
                script = Path(__file__).with_name("antigravity_call.py")
                child = await asyncio.create_subprocess_exec(sys.executable, "-IB", str(script), "mcp", str(path),
                                                             stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
                requests = (
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
                        "name": TOOL, "arguments": {"text": "Route to my chat.", "sessionId": "other"}}},
                    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
                        "name": TOOL, "arguments": {"text": "Use the open chat."}}},
                )
                data = "".join(json.dumps(item) + "\n" for item in requests).encode()
                result, _ = await asyncio.wait_for(child.communicate(data), 4)
                catalog, rejected, accepted = [json.loads(line)["result"] for line in result.splitlines()]
                self.assertEqual([tool["name"] for tool in catalog["tools"]], [TOOL])
                self.assertTrue(rejected["isError"])
                self.assertEqual(accepted["content"][0]["text"], "Hermes completed the check.")
                self.assertEqual([method for method, _ in self.client.requests].count("prompt.submit"), 1)


@unittest.skipUnless(os.environ.get("RIPTIDE_TEST_GOOGLE_MEDIA") == "1", "runs in the isolated Linux audio fixture")
class GoogleCallMediaTests(unittest.IsolatedAsyncioTestCase):
    async def test_webrtc_audio_reaches_the_cli_devices_in_both_directions(self):
        from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription

        class PhoneMicrophone(AudioStreamTrack):
            async def recv(self):
                frame = await super().recv()
                frame.planes[0].update(b"".join(struct.pack("<h", round(5000 * math.sin(index * 0.17)))
                                                for index in range(frame.samples)))
                return frame

        def volume(data):
            return max((abs(item[0]) for item in struct.iter_unpack("<h", data)), default=0)

        account = pwd.getpwnam(ACCOUNT)
        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        received = asyncio.Queue()
        peer.on("track", received.put_nowait)
        peer.addTrack(PhoneMicrophone())
        await peer.setLocalDescription(await peer.createOffer())
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            os.chown(path, -1, account.pw_gid)
            path.chmod(0o750)
            media = CallMedia(path, account.pw_uid, account.pw_gid)
            try:
                answer = await media.start(peer.localDescription.sdp)
                await peer.setRemoteDescription(RTCSessionDescription(type="answer", sdp=answer))
                async with asyncio.timeout(7):
                    while peer.connectionState != "connected" or not media.connected:
                        await asyncio.sleep(0.05)
                recorder = await media.process("/usr/bin/arecord", "-q", "-t", "raw", "-f", "S16_LE", "-r", "16000", "-c", "1",
                                               "--period-time=20000", "--buffer-time=100000", stdout=asyncio.subprocess.PIPE,
                                               stderr=asyncio.subprocess.PIPE)
                try:
                    await media.wait_for_voice_input(recorder)
                except OSError as error:
                    if recorder.returncode is not None:
                        self.fail((await recorder.stderr.read()).decode("utf-8", "replace"))
                    raise error
                for _ in range(40):
                    if volume(await asyncio.wait_for(recorder.stdout.readexactly(1600), 2)) > 500:
                        break
                else:
                    self.fail("The virtual CLI microphone received only silence")
                playback = await media.process("/usr/bin/aplay", "-q", "-t", "raw", "-f", "S16_LE", "-r", "24000", "-c", "1",
                                               stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL)
                playback.stdin.write(b"".join(struct.pack("<h", round(5500 * math.sin(index * 0.23)))
                                               for index in range(24000)))
                await playback.stdin.drain()
                playback.stdin.close()
                speaker = await asyncio.wait_for(received.get(), 3)
                for _ in range(150):
                    frame = await asyncio.wait_for(speaker.recv(), 2)
                    if volume(bytes(frame.planes[0])) > 500:
                        break
                else:
                    self.fail("The phone received only silence from the virtual CLI speaker")
            finally:
                await peer.close()
                await media.close()
