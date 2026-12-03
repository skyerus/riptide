import asyncio
from collections import deque
import importlib.util
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


class Refusal(Exception):
    pass


class CodexError(Exception):
    pass


class CodexTransportError(CodexError):
    pass


def load_gateway_module():
    path = Path(__file__).parent / "hermes-runtime" / "codex_call.py"
    spec = importlib.util.spec_from_file_location("riptide_owned_call_fixture", path)
    module = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {
        "agent.transports.codex_app_server": SimpleNamespace(CodexAppServerError=CodexError,
                                                            CodexAppServerTransportError=CodexTransportError),
        "gateway.session_busy_controls": SimpleNamespace(authorize=lambda *_: None),
        "persistence.core.errors": SimpleNamespace(AuthorityRefusal=Refusal),
    }):
        spec.loader.exec_module(module)
    return module


owner = load_gateway_module()


class NativeClient:
    def __init__(self):
        self.notifications = deque()
        self.requests = []
        self.session_id = None
        self.account_type = "chatgpt"

    def notify(self, method, **params):
        self.notifications.append({"method": method, "params": {"threadId": "existing-thread", **params}})

    def request(self, method, params, timeout):
        self.requests.append((method, params))
        if method == "account/read":
            return {"account": {"type": self.account_type}}
        if method == "thread/read":
            return {"thread": {"id": "existing-thread", "turns": [{"items": [
                {"type": "userMessage", "content": [{"type": "text", "text": "Pick a purple zebra."}]},
                {"type": "agentMessage", "phase": "commentary", "text": "Working…"},
                {"type": "agentMessage", "phase": "finalAnswer", "text": "Purple zebra it is."},
            ]}]}}
        if method == "thread/realtime/start":
            self.session_id = params["realtimeSessionId"]
            self.notify("thread/realtime/sdp", sdp="v=0 answer")
            self.notify("thread/realtime/started", realtimeSessionId=self.session_id)
        if method == "thread/realtime/stop":
            self.notify("thread/realtime/closed")
        return {}

    def has_server_requests(self):
        return False

    def take_server_request(self):
        return None

    def take_notification(self, timeout=0):
        return self.notifications.popleft() if self.notifications else None

    def is_alive(self):
        return True


class OwnedCodexCallTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.native = NativeClient()
        self.connection = SimpleNamespace()
        self.gate = asyncio.Lock()
        await self.gate.acquire()
        self.retired = []
        self.call = owner.OwnedCall("hermes-chat", SimpleNamespace(claim_gate=self.gate), self.native,
                                   "existing-thread", lambda: self.retired.append(True))
        self.connection._riptide_owned_call = self.call
        self.addAsyncCleanup(owner.close, self.connection)

    async def test_native_start_uses_the_owned_thread_with_bounded_role_preserving_history(self):
        self.assertEqual(await self.call.start("v=0 offer", "juniper"), "v=0 answer")
        self.assertTrue(self.gate.locked())
        self.assertEqual([name for name, _ in self.native.requests], ["account/read", "thread/read", "thread/realtime/start"])
        params = self.native.requests[-1][1]
        self.assertEqual(params["threadId"], "existing-thread")
        self.assertEqual(params["transport"], {"type": "webrtc", "sdp": "v=0 offer"})
        self.assertFalse(params["includeStartupContext"])
        self.assertEqual(params["initialItems"][1:-1], [
            {"role": "user", "text": "Pick a purple zebra."},
            {"role": "assistant", "text": "Purple zebra it is."},
        ])
        self.call.accept({"method": "thread/realtime/transcript/done", "params": {
            "threadId": "different-thread", "role": "assistant", "text": "Foreign transcript",
        }})
        self.assertFalse(self.call.events)
        self.call.accept({"method": "thread/realtime/transcript/done", "params": {
            "threadId": "existing-thread", "role": "assistant", "text": "A purple zebra.",
        }})
        self.assertEqual([item["text"] for item in self.call.events], ["A purple zebra."])
        await owner.close(self.connection, "unrelated-chat")
        self.assertTrue(self.gate.locked())
        await owner.close(self.connection)
        self.assertEqual(self.native.requests[-1], ("thread/realtime/stop", {"threadId": "existing-thread"}))
        self.assertFalse(self.gate.locked())
        self.assertFalse(self.retired)
        self.assertEqual([item["type"] for item in self.call.events], ["transcript"])

    async def test_sign_in_failure_never_starts_a_call(self):
        self.native.account_type = "apiKey"
        with self.assertRaisesRegex(Refusal, "voice_subscription_required"):
            await self.call.start("v=0 offer", None)
        await owner.close(self.connection)
        self.assertEqual(self.native.requests, [("account/read", {})])
        self.assertFalse(self.gate.locked())

    async def test_cold_chat_uses_the_resumed_thread_and_closes_its_connection(self):
        live = SimpleNamespace(claim_gate=self.gate)
        ref = SimpleNamespace(session_id="hermes-chat")
        authority = SimpleNamespace(agent=lambda _: None)
        session = SimpleNamespace(_client=self.native, close=Mock())
        with patch.object(owner, "resume_codex", return_value=(session, "existing-thread", None)) as resume:
            call = await owner.open_codex(authority, ref, live)
        resume.assert_called_once_with(authority, ref)
        self.connection._riptide_owned_call = call
        self.assertEqual(await call.start("v=0 offer", None), "v=0 answer")
        self.assertEqual(self.native.requests[1], ("thread/read", {"threadId": "existing-thread", "includeTurns": True}))
        await owner.close(self.connection)
        session.close.assert_called_once_with()
        self.assertFalse(self.gate.locked())

    async def test_unbound_chat_starts_native_voice_with_its_saved_text(self):
        history = owner.bounded_items([("user", "A saved message.")])
        self.call.startup_items = history
        self.assertEqual(await self.call.start("v=0 offer", None), "v=0 answer")
        self.assertEqual([name for name, _ in self.native.requests], ["account/read", "thread/realtime/start"])
        self.assertEqual(self.native.requests[-1][1]["initialItems"][1:-1],
                         [{"role": "user", "text": "A saved message."}])

    async def test_status_advertises_voices_and_preview_support(self):
        connection = SimpleNamespace(actor=SimpleNamespace(capabilities={"session:submit"}))
        ref = SimpleNamespace(session_id=None)
        reply = await owner.handle(connection, ref, {"operation": "status"})
        self.assertEqual(reply["voices"], list(owner.VOICES))
        self.assertTrue(reply["preview"])

    async def test_preview_uses_ephemeral_thread_speaks_sample_and_cleans_up(self):
        loop = asyncio.get_running_loop()
        spoken = asyncio.Event()
        original_request = self.native.request

        def preview_request(method, params, timeout):
            result = original_request(method, params, timeout)
            if method == "thread/realtime/appendSpeech":
                self.native.notify("thread/realtime/transcript/done", role="assistant", text=params["text"])
                loop.call_soon_threadsafe(spoken.set)
            return result

        self.native.request = preview_request
        self.native.close = Mock()
        connection = SimpleNamespace(actor=SimpleNamespace(capabilities={"session:submit"}), authority=SimpleNamespace())
        ref = SimpleNamespace(session_id=None)
        with patch.object(owner, "open_preview_codex", return_value=(self.native, "existing-thread")):
            reply = await owner.handle(connection, ref, {"operation": "preview", "sdp": "v=0 offer", "voice": "juniper"})
            self.assertEqual(reply, {"sdp": "v=0 answer"})
            await asyncio.wait_for(spoken.wait(), 2)
            for _ in range(20):
                polled = await owner.handle(connection, ref, {"operation": "events", "after": 0})
                if any(event["type"] == "result" for event in polled["events"]):
                    break
                await asyncio.sleep(0.05)
            else:
                self.fail("Preview call did not emit a completion result")
            self.assertEqual(await owner.handle(connection, ref, {"operation": "stop"}), {})
        start_params = next(params for method, params in self.native.requests if method == "thread/realtime/start")
        self.assertEqual(start_params["voice"], "juniper")
        self.assertTrue(start_params["clientManagedHandoffs"])
        self.native.close.assert_called_once_with()

    async def test_preview_rejects_unknown_voice(self):
        connection = SimpleNamespace(actor=SimpleNamespace(capabilities={"session:submit"}), authority=SimpleNamespace())
        ref = SimpleNamespace(session_id=None)
        with self.assertRaisesRegex(Refusal, "invalid_params"):
            await owner.handle(connection, ref, {"operation": "preview", "sdp": "v=0 offer", "voice": "unknown"})
