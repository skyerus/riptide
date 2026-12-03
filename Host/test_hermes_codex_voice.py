import asyncio
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch

from hermes_codex_voice import CodexCall, OwnedCodexCall


class CodexCallTests(unittest.IsolatedAsyncioTestCase):
    async def test_completed_native_utterance_runs_in_the_bound_chat(self):
        gateway = SimpleNamespace(target=Mock(return_value="existing-chat"))
        call = CodexCall(Path("/profile"), Path("/workspace"), Path("/auth"), gateway, Path("/bridge"))
        call.subscription = Mock(return_value=("fixture-access", "fixture-account"))
        rpc = AsyncMock(side_effect=[
            {"session_id": "existing-chat"},
            {"ref": {"session_id": "existing-chat"}, "admission_id": "voice-turn"},
            {"ref": {"session_id": "existing-chat"}, "admission_id": "voice-turn", "status": "terminal",
             "result": {"final_response": "We chose Friday."}},
        ])
        call.gateway_client = AsyncMock(return_value=SimpleNamespace(rpc=rpc, events=asyncio.Queue()))
        incoming = asyncio.Queue()
        incoming.put_nowait({"type": "reply", "text": "I don't know what we were discussing."})
        incoming.put_nowait({"type": "utterance", "text": "What were we just talking about?"})
        spoken = asyncio.Event()

        async def speak(text):
            incoming.put_nowait({"type": "reply", "text": text})
            spoken.set()

        media = SimpleNamespace(session_id="native-session", receive=incoming.get,
                                speak=AsyncMock(side_effect=speak), close=AsyncMock())
        with patch("hermes_codex_voice.CodexMedia.start", AsyncMock(return_value=(media, "v=0 answer"))) as start:
            try:
                result = await call.start("phone-chat", "v=0 offer", "juniper")
                self.assertEqual(result, {"ok": True, "sdp": "v=0 answer", "playback": "chatReplies"})
                await asyncio.wait_for(spoken.wait(), 2)
                await asyncio.sleep(0)
                start.assert_awaited_once_with(Path("/bridge"), offer="v=0 offer", chat="existing-chat",
                                              voice="juniper", access="fixture-access", account="fixture-account")
                resume, submit, result = rpc.await_args_list
                self.assertEqual(resume.args, ("session.resume",))
                self.assertEqual(submit.args, ("prompt.submit",))
                self.assertEqual(submit.kwargs["session_id"], "existing-chat")
                self.assertEqual(submit.kwargs["text"], "What were we just talking about?")
                self.assertEqual(result.args, ("prompt.receipt",))
                media.speak.assert_awaited_once_with("We chose Friday.")
                transcript = [(event["role"], event["text"]) for event in call.activity if event["type"] == "transcript"]
                self.assertEqual(transcript, [("user", "What were we just talking about?"), ("assistant", "We chose Friday.")])
            finally:
                await call.close()
        media.close.assert_awaited_once()

    async def test_codex_preview_speaks_sample_and_emits_result(self):
        call = CodexCall(Path("/profile"), Path("/workspace"), Path("/auth"), None, Path("/bridge"))
        call.subscription = Mock(return_value=("fixture-access", "fixture-account"))
        incoming = asyncio.Queue()

        async def speak(text):
            incoming.put_nowait({"type": "reply", "text": text})

        media = SimpleNamespace(session_id="preview-session", receive=incoming.get,
                                speak=AsyncMock(side_effect=speak), close=AsyncMock())
        with patch("hermes_codex_voice.CodexMedia.start", AsyncMock(return_value=(media, "v=0 answer"))) as start:
            try:
                result = await call.preview("juniper", "v=0 offer")
                self.assertEqual(result, {"ok": True, "sdp": "v=0 answer"})
                await asyncio.wait_for(call.reader, 2)
                start.assert_awaited_once_with(Path("/bridge"), offer="v=0 offer", chat="preview-juniper",
                                              voice="juniper", access="fixture-access", account="fixture-account")
                self.assertEqual([event["type"] for event in call.activity], ["result"])
            finally:
                await call.close()
        media.close.assert_awaited_once()

    async def test_owned_codex_call_forwards_preview_and_status(self):
        call = OwnedCodexCall(Path("/profile"), Path("/workspace"), None, None, None)
        rpc = AsyncMock(side_effect=[
            {"voices": ["arbor", "juniper"], "preview": True},
            {"sdp": "v=0 preview"},
            {"cursor": 1, "events": [{"sequence": 1, "type": "result"}]},
            {},
        ])
        call.gateway_client = AsyncMock(return_value=SimpleNamespace(rpc=rpc))
        with patch.dict(sys.modules, {"hermes_cli": SimpleNamespace(),
                                      "hermes_cli.gateway_client": SimpleNamespace(GatewayRPCError=RuntimeError)}):
            self.assertEqual(await call.status(), {"ok": True, "voices": ["arbor", "juniper"], "preview": True})
            self.assertEqual(await call.preview("juniper", "v=0 offer"), {"ok": True, "sdp": "v=0 preview"})
            self.assertEqual(await call.poll_events(0), {"ok": True, "cursor": 1, "events": [{"sequence": 1, "type": "result"}]})
            await call.close()
        self.assertEqual([entry.kwargs["operation"] for entry in rpc.await_args_list], ["status", "preview", "events", "stop"])
