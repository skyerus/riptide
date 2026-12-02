import asyncio
from dataclasses import dataclass
from enum import StrEnum
from pathlib import Path
from types import SimpleNamespace as Object
import unittest
from unittest.mock import AsyncMock, MagicMock, Mock, call

from hermes_gateway_talk import Call, ChatReplySideband, MAX_SPOKEN_REPLY_BYTES, Transport
from hermes_ssh_talk import TalkError


class Role(StrEnum):
    USER = 'user'
    ASSISTANT = 'assistant'


@dataclass
class Delegation:
    delegation_id: str
    prompt: str


@dataclass
class Transcript:
    role: Role
    text: str
    item_id: str
    final: bool = False


class HermesGatewayTalkTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.gateway = Mock()
        self.transport = Mock()
        self.transport.events = Object(Transcript=Transcript, TranscriptRole=Role,
                                       RealtimeSessionError=RuntimeError,
                                       ProviderFailure=type("ProviderFailure", (), {}),
                                       SessionTerminated=type("SessionTerminated", (), {}))
        self.transport.events.SessionSetup = Mock()
        self.transport.events.RealtimeTurnDetection = Mock()
        self.transport.events.RealtimeTurnDetectionMode = Mock()
        self.transport.config.SUBSCRIPTION_VOICES = ("cove", "juniper")
        self.transport.speak_final = AsyncMock()
        self.call = Call(Path('/profile'), Path('/workspace'), Path('/auth'), self.gateway, self.transport)

    async def test_refuses_an_unknown_chat_before_calling_the_provider(self):
        self.call.subscription = Mock()
        self.gateway.target.return_value = None
        with self.assertRaisesRegex(TalkError, '^wrongChat$'):
            await self.call.start('some-other-chat', 'v=0 offer')
        self.gateway.connect_gateway.assert_not_called()
        self.transport.negotiate.assert_not_called()

    async def test_voice_override_uses_the_subscription_catalog_before_negotiating(self):
        self.call.subscription = Mock()
        with self.assertRaisesRegex(TalkError, "^invalidRequest$"):
            await self.call.start("paired-chat", "v=0 offer", voice="unknown")
        self.call.subscription.assert_not_called()

        self.gateway.target.return_value = "paired-chat"
        self.call.gateway_client = AsyncMock(return_value=Object(rpc=AsyncMock(return_value={"session_id": "paired-chat"})))
        self.call.listen = AsyncMock()
        self.call.drain_gateway = AsyncMock()
        self.transport.negotiate = AsyncMock(return_value=Object(answer_sdp="v=0 answer"))
        self.transport.open_session = AsyncMock(return_value=Object(close=AsyncMock()))
        config = Object(model="gpt-live-1-codex", voice="juniper")
        self.transport.config.LiveConfig.return_value = config
        try:
            self.assertEqual(await self.call.start("paired-chat", "v=0 offer", voice="juniper"),
                             {"ok": True, "sdp": "v=0 answer", "playback": "chatReplies"})
            self.transport.config.LiveConfig.assert_called_once_with(auth_mode="subscription", voice="juniper")
            self.assertEqual(self.transport.events.SessionSetup.call_args.kwargs["voice"], "juniper")
        finally:
            await self.call.close()

    async def test_never_connects_to_a_stopped_or_draining_gateway(self):
        self.gateway.discover_gateway_endpoint.return_value = Object(state='draining', endpoint=None)
        with self.assertRaisesRegex(TalkError, '^unavailable$'):
            await self.call.gateway_client()
        self.gateway.connect_gateway.assert_not_called()

    async def test_first_spoken_request_uses_the_existing_chat_without_replaying_its_history(self):
        self.call.subscription = Mock()
        self.gateway.target.return_value = "canonical-chat"
        typed_history = {"canonical-chat": "We chose Friday.", "unrelated-chat": "We chose Monday."}
        rpc = AsyncMock(side_effect=[
            {"session_id": "canonical-chat", "messages_omitted": True},
            {"ref": {"session_id": "canonical-chat"}, "admission_id": "work-id"},
            {"ref": {"session_id": "canonical-chat"}, "admission_id": "work-id", "status": "terminal",
             "result": {"final_response": typed_history["canonical-chat"]}},
        ])
        self.call.gateway_client = AsyncMock(return_value=Object(rpc=rpc))
        self.call.drain_gateway = AsyncMock()
        self.transport.negotiate = AsyncMock(return_value=Object(answer_sdp="v=0 answer"))
        self.transport.open_session = AsyncMock()
        session = MagicMock(session_id="audio-id", close=AsyncMock())
        gate = asyncio.Event()

        async def events():
            yield Transcript(Role.USER, "What", "word-1")
            yield Transcript(Role.USER, " day did we choose earlier?", "word-2")
            yield Transcript(Role.USER, "What day did we choose earlier?", "turn-1", final=True)
            await gate.wait()

        session.__aiter__.side_effect = events
        self.transport.open_session.return_value = session
        final = asyncio.Event()
        self.transport.speak_final.side_effect = lambda _: final.set()
        try:
            self.assertEqual(await self.call.start("paired-chat", "v=0 offer"),
                             {"ok": True, "sdp": "v=0 answer", "playback": "chatReplies"})
            await asyncio.wait_for(final.wait(), timeout=2)
            resume, submit, receipt = rpc.await_args_list
            self.assertEqual(resume, call("session.resume", session_id="canonical-chat", omit_messages=True))
            self.assertEqual(submit.args, ("prompt.submit",))
            self.assertEqual(submit.kwargs["session_id"], "canonical-chat")
            self.assertEqual(submit.kwargs["text"], "What day did we choose earlier?")
            self.assertTrue(submit.kwargs["queued"])
            self.assertEqual(submit.kwargs["surface"], "voice-live")
            self.assertEqual(submit.kwargs["voice_context"], "")
            self.assertTrue(submit.kwargs["input_id"].startswith("riptide-voice-"))
            self.assertEqual(receipt, call("prompt.receipt", session_id="canonical-chat", admission_id="work-id", include_result=True))
            instructions = self.transport.events.SessionSetup.call_args.kwargs["instructions"]
            self.assertNotIn("Friday", instructions)
            self.assertNotIn("Monday", instructions)
            self.transport.speak_final.assert_awaited_once_with("We chose Friday.")
        finally:
            await self.call.close()
        session.close.assert_awaited_once()

    async def test_refuses_to_attach_the_call_to_another_chat(self):
        self.call.subscription = Mock()
        self.gateway.target.return_value = "paired-chat"
        self.call.gateway_client = AsyncMock(return_value=Object(rpc=AsyncMock(return_value={"session_id": "other-chat"})))
        with self.assertRaisesRegex(TalkError, "^wrongChat$"):
            await self.call.start("paired-chat", "v=0 offer")
        self.transport.negotiate.assert_not_called()

    async def test_transcript_updates_each_speaker_in_place_across_overlapping_turns(self):
        self.call.session = Object(session_id="audio-id")
        for event in (
            Transcript(Role.USER, "What", "user-word-1"),
            Transcript(Role.ASSISTANT, "Mm", "agent-word-1"),
            Transcript(Role.USER, " did we decide", "user-word-2"),
            Transcript(Role.ASSISTANT, "-hmm", "agent-word-2"),
            Transcript(Role.ASSISTANT, "Mm-hmm.", "agent-turn-1", final=True),
            Transcript(Role.USER, "What did we decide?", "user-turn-1", final=True),
            Transcript(Role.USER, "What did we decide?", "user-turn-1", final=True),
            Transcript(Role.USER, "What did we decide?", "user-turn-2", final=True),
        ):
            self.call.transcript(event)

        rows = self.call.events(0)["events"]
        self.assertEqual(len(rows), 7)
        self.assertEqual([row["item_id"] for row in rows], [
            "voice-turn-1", "voice-turn-2", "voice-turn-1", "voice-turn-2",
            "voice-turn-2", "voice-turn-1", "voice-turn-7",
        ])
        self.assertEqual([(row["role"], row["text"]) for row in rows if row["final"]], [
            ("assistant", "Mm-hmm."), ("user", "What did we decide?"), ("user", "What did we decide?"),
        ])

    async def test_duplicate_final_and_provider_delegation_do_not_submit_another_turn(self):
        self.call.target = "paired-chat"
        self.call.submit_utterance = AsyncMock()
        session = MagicMock(session_id="audio-id")
        final = Transcript(Role.USER, "What did we decide?", "user-turn-1", final=True)

        async def events():
            yield Delegation("before", "A rewritten provider prompt")
            yield final
            yield Delegation("after", "A rewritten provider prompt")
            yield final
            await asyncio.sleep(0)

        session.__aiter__.side_effect = events
        self.call.session = session
        await self.call.listen()
        self.call.submit_utterance.assert_awaited_once_with("user-turn-1", "What did we decide?", "")

    async def test_sideband_discards_speech_from_before_the_chat_reply(self):
        socket = MagicMock()

        def fragment(text, end):
            return {"type": "output_transcript.added", "item": {"text": text, "end_ms": end}}

        def finished(text, start, end):
            return {"type": "turn.done", "turn": {"role": "assistant", "transcript": text,
                                                    "start_ms": start, "end_ms": end}}

        cue = {"type": "session.context.appended", "start_ms": 1600, "end_ms": 1800}
        user = {"type": "turn.created", "turn": {"role": "user"}}
        answer = fragment(" We chose Friday.", 2500)
        async def frames():
            for frame in (user, fragment("I have no past context.", 1000), cue,
                          fragment(" Remind me?", 1700), answer,
                          finished("I have no past context. Remind me? We chose Friday.", 900, 2700),
                          fragment(" Are you still there?", 3500)):
                yield frame

        socket.__aiter__.side_effect = frames
        self.assertEqual([frame async for frame in ChatReplySideband(socket)],
                         [user, cue, answer, finished(" We chose Friday.", 900, 2700)])

    async def test_refuses_to_speak_any_result_from_another_chat(self):
        self.call.target = 'paired-chat'
        self.call.client = Object(rpc=AsyncMock(return_value={
            'ref': {'session_id': 'another-chat'}, 'admission_id': 'work-id', 'status': 'terminal',
            'result': {'final_response': 'Private text'},
        }))
        with self.assertRaisesRegex(TalkError, '^invalidReply$'):
            await self.call.result('work-id')

    async def test_final_reply_uses_the_codex_speakable_channel_on_the_existing_call(self):
        transport = Transport.__new__(Transport)
        transport.sideband_type = Mock(return_value=Object(open=AsyncMock(), close=AsyncMock(), send_json=AsyncMock()))
        transport.session_type = Mock(return_value=Object(attach_transport=Mock()))
        transport.chunk_text = lambda text: (text,)
        media = Object(auth="fixture-auth", config="fixture-config", sideband_url="wss://example.test/call",
                       request_headers={"fixture": "header"}, session_id="audio-id", setup="fixture-setup")

        session = await transport.open_session(media)
        sideband = transport.sideband_type.return_value
        sideband.open.assert_awaited_once_with(url=media.sideband_url, headers=media.request_headers)
        session.attach_transport.assert_called_once()
        filtered, setup = session.attach_transport.call_args.args
        self.assertIs(filtered.socket, sideband)
        self.assertEqual(setup, media.setup)
        self.assertEqual(session.attach_transport.call_args.kwargs, {"session_id": "audio-id", "media": False})
        await transport.speak_final("We chose Friday.")
        sideband.send_json.assert_awaited_once_with({
            "type": "session.context.append",
            "content": [{"type": "input_text", "text": "We chose Friday."}],
            "channel": "speakable",
        })
        sideband.send_json.reset_mock()
        await transport.speak_final("é" * (MAX_SPOKEN_REPLY_BYTES // 2 + 1))
        sideband.send_json.assert_not_called()
