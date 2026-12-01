import asyncio
from dataclasses import dataclass
from enum import StrEnum
from pathlib import Path
from types import SimpleNamespace as Object
import unittest
from unittest.mock import AsyncMock, MagicMock, Mock, call

from hermes_gateway_talk import Call, MAX_SPOKEN_REPLY_BYTES, Transport
from hermes_ssh_talk import TalkError


class Role(StrEnum):
    USER = 'user'
    ASSISTANT = 'assistant'


@dataclass
class Delegation:
    delegation_id: str
    prompt: str
    offset_ms: int | None = None


class HermesGatewayTalkTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.gateway = Mock()
        self.transport = Mock()
        self.transport.events.RealtimeSessionError = RuntimeError
        self.transport.events.TranscriptRole = Role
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
                             {"ok": True, "sdp": "v=0 answer"})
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
        self.transport.events.DelegationRequested = Delegation
        self.transport.events.Transcript = type("Transcript", (), {})
        self.transport.open_session = AsyncMock()
        session = MagicMock(session_id="audio-id", close=AsyncMock())
        gate = asyncio.Event()

        async def events():
            yield Delegation("first-question", "What day did we choose earlier?")
            await gate.wait()

        session.__aiter__.side_effect = events
        self.transport.open_session.return_value = session
        final = asyncio.Event()
        self.transport.speak_final.side_effect = lambda _: final.set()
        try:
            self.assertEqual(await self.call.start("paired-chat", "v=0 offer"), {"ok": True, "sdp": "v=0 answer"})
            await asyncio.wait_for(final.wait(), timeout=2)
            resume, submit, receipt = rpc.await_args_list
            self.assertEqual(resume, call("session.resume", session_id="canonical-chat", omit_messages=True))
            self.assertEqual(submit.args, ("prompt.submit",))
            self.assertEqual(submit.kwargs["session_id"], "canonical-chat")
            self.assertEqual(submit.kwargs["text"], "What day did we choose earlier?")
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

    async def test_delegation_uses_the_exact_chat_and_returns_the_durable_result(self):
        self.call.target = 'paired-chat'
        self.call.transcript(Object(role=Role.USER, text='What did', start_ms=4, end_ms=500, final=False))
        self.call.transcript(Object(role=Role.ASSISTANT, text='Mm-hmm.', final=False))
        self.call.transcript(Object(role=Role.USER, text=' we decide?', start_ms=550, end_ms=900, final=False))
        self.call.session = Object(session_id='audio-id')
        self.call.speak = AsyncMock()
        self.call.client = Object(rpc=AsyncMock(side_effect=[
            {'ref': {'session_id': 'paired-chat'}, 'admission_id': 'work-id'},
            {'ref': {'session_id': 'paired-chat'}, 'admission_id': 'work-id', 'status': 'terminal',
             'result': {'final_response': 'We chose Friday.'}},
        ]))
        await self.call.delegate(Object(delegation_id='delegation-id', prompt=None, offset_ms=1000))
        submit, receipt = self.call.client.rpc.await_args_list
        self.assertEqual(submit.args, ('prompt.submit',))
        self.assertEqual(submit.kwargs['session_id'], 'paired-chat')
        self.assertEqual(submit.kwargs['text'], 'What did we decide?')
        self.assertTrue(submit.kwargs['queued'])
        self.assertTrue(submit.kwargs['input_id'].startswith('riptide-voice-'))
        self.assertEqual(receipt.args, ('prompt.receipt',))
        self.assertEqual(receipt.kwargs['admission_id'], 'work-id')
        self.transport.speak_final.assert_awaited_once_with('We chose Friday.')
        self.assertEqual(self.call.events(0)['events'], [
            {'type': 'operation', 'sequence': 1, 'pending': True},
            {'type': 'operation', 'sequence': 2, 'pending': False},
            {'type': 'result', 'sequence': 3},
        ])
        self.call.transcript(Object(role=Role.USER, text='What did we decide?', start_ms=4, end_ms=900, final=True))
        self.assertEqual(self.call.user_delta, '')

    async def test_accepts_the_transcript_on_a_frameless_delegation(self):
        self.call.target = 'paired-chat'
        self.call.user_delta = 'The last fragment'
        self.call.session = Object(session_id='audio-id')
        self.call.speak = AsyncMock()
        self.call.result = AsyncMock(return_value='We chose Friday.')
        self.call.client = Object(rpc=AsyncMock(return_value={
            'ref': {'session_id': 'paired-chat'}, 'admission_id': 'work-id',
        }))
        await self.call.delegate(Object(delegation_id='delegation-id', prompt='What day did we choose?', offset_ms=None))
        self.assertEqual(self.call.client.rpc.await_args.kwargs['text'], 'What day did we choose?')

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
        session.attach_transport.assert_called_once_with(sideband, media.setup, session_id="audio-id", media=False)
        await transport.speak_final("We chose Friday.")
        sideband.send_json.assert_awaited_once_with({
            "type": "session.context.append",
            "content": [{"type": "input_text", "text": "We chose Friday."}],
            "channel": "speakable",
        })
        sideband.send_json.reset_mock()
        await transport.speak_final("é" * (MAX_SPOKEN_REPLY_BYTES // 2 + 1))
        sideband.send_json.assert_not_called()
