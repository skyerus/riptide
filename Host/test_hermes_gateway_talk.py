from enum import StrEnum
import json
from pathlib import Path
from types import SimpleNamespace as Object
import unittest
from unittest.mock import AsyncMock, Mock

from hermes_gateway_talk import Call
from hermes_ssh_talk import TalkError


class Role(StrEnum):
    USER = 'user'
    ASSISTANT = 'assistant'


class HermesGatewayTalkTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.gateway = Mock()
        self.transport = Mock()
        self.transport.events.RealtimeSessionError = RuntimeError
        self.transport.events.TranscriptRole = Role
        self.transport.config.SUBSCRIPTION_VOICES = ("cove", "juniper")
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
        self.call.gateway_client = AsyncMock(return_value=Object(rpc=AsyncMock(side_effect=[
            {"session_id": "paired-chat"}, {"session_id": "paired-chat", "rows": [], "next_cursor": None},
        ])))
        self.call.listen = AsyncMock()
        self.call.drain_gateway = AsyncMock()
        self.transport.negotiate = AsyncMock(return_value=Object(
            answer_sdp="v=0 answer", open_session=AsyncMock(), close=AsyncMock(),
        ))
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

    async def test_call_starts_with_the_selected_chats_messages_in_order(self):
        self.call.subscription = Mock()
        self.gateway.target.return_value = "canonical-chat"
        tool_rows = [{"row_kind": "message", "role": "tool", "text": "Internal tool data"}] * 63
        rpc = AsyncMock(side_effect=[
            {"session_id": "canonical-chat"},
            {"session_id": "canonical-chat", "next_cursor": "previous-page", "rows": [
                *tool_rows,
                {"row_kind": "message", "role": "user", "text": "Keep planning the trip."},
            ]},
            {"session_id": "canonical-chat", "next_cursor": None, "rows": [
                {"row_kind": "message", "role": "user", "text": "Which day did we choose?"},
                {"row_kind": "message", "role": "assistant", "text": "We chose Friday."},
                {"row_kind": "message", "role": "assistant", "text": "  ", "reasoning": "Private notes"},
            ]},
        ])
        self.call.gateway_client = AsyncMock(return_value=Object(rpc=rpc))
        self.call.listen = AsyncMock()
        self.call.drain_gateway = AsyncMock()
        self.transport.negotiate = AsyncMock(return_value=Object(
            answer_sdp="v=0 answer", open_session=AsyncMock(), close=AsyncMock(),
        ))
        try:
            await self.call.start("paired-chat", "v=0 offer")
            first, older = rpc.await_args_list[1:]
            self.assertEqual(first.args, ("session.transcript",))
            self.assertEqual(older.args, first.args)
            self.assertEqual(older.kwargs["cursor"], "previous-page")
            self.assertEqual(older.kwargs["session_id"], "canonical-chat")
            instructions = self.transport.events.SessionSetup.call_args.kwargs["instructions"]
            self.assertEqual(json.loads(instructions.split("\n", 1)[1]), [
                ["user", "Which day did we choose?"],
                ["assistant", "We chose Friday."],
                ["user", "Keep planning the trip."],
            ])
        finally:
            await self.call.close()

    async def test_rejects_transcript_from_another_chat(self):
        self.call.target = "paired-chat"
        self.call.client = Object(rpc=AsyncMock(return_value={"session_id": "other-chat", "rows": []}))
        with self.assertRaisesRegex(TalkError, "^wrongChat$"):
            await self.call.startup_history()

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
        self.call.speak.assert_awaited_once_with('delegation-id', 'We chose Friday.')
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
