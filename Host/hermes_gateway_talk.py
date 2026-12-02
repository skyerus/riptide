"""One subscription call attached to one existing Hermes gateway session."""

import asyncio
from collections import deque
from contextlib import AsyncExitStack, suppress
from hashlib import sha256
import json
import os
from pathlib import Path
import sys

# The launcher uses isolated Python; only the versioned host payload is added here.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from codex_dictation import DictationError, codex_login
from hermes_ssh_talk import MAX_REQUEST, TalkError, identifier, sdp
from ssh_pairing_files import read_owned

MAX_SPOKEN_REPLY_BYTES = 990 * 4  # Codex bounds final speech to 990 approximate tokens.


class Call:
    def __init__(self, profile, workspace, auth, gateway, transport):
        self.profile, self.workspace, self.auth = profile, workspace, auth
        self.gateway, self.transport = gateway, transport
        self.stack = AsyncExitStack()
        self.client = self.session = None
        self.target = None
        self.event_cursor = 0
        self.activity = deque(maxlen=256)
        self.recent = deque(maxlen=12)
        self.open_turns = {}
        self.finished_turns = deque(maxlen=256)
        self.work = None
        self.reader = self.drain = None

    async def gateway_client(self):
        owner = await asyncio.to_thread(self.gateway.discover_gateway_endpoint, self.profile)
        if owner.state != "ready" or owner.endpoint is None:
            raise TalkError("unavailable")
        return await self.stack.enter_async_context(self.gateway.connect_gateway(endpoint=owner.endpoint))

    def subscription(self):
        try:
            _, mode = read_owned(self.auth)
            if mode != 0o600:
                raise ValueError
            access, account = codex_login(self.auth, None)
        except (OSError, ValueError, DictationError):
            raise TalkError("subscription") from None
        return self.transport.auth.TalkAuth(access, self.transport.auth.SOURCE_CODEX_OAUTH,
                                            "Codex CLI login", account_id=account)

    def voices(self):
        return self.transport.config.SUBSCRIPTION_VOICES

    async def start(self, held, offer, voice=None):
        if self.client is not None or not identifier(held) or not sdp(offer):
            raise TalkError("invalidRequest")
        if voice is not None and voice not in self.voices():
            raise TalkError("invalidRequest")
        auth = self.subscription()
        target = await asyncio.to_thread(self.gateway.target, self.profile, self.workspace, held)
        if target is None:
            raise TalkError("wrongChat")
        self.client = await self.gateway_client()
        snapshot = await self.client.rpc("session.resume", session_id=target, omit_messages=True)
        if snapshot.get("session_id") != target or snapshot.get("running") or snapshot.get("pending") or snapshot.get("prompts"):
            raise TalkError("wrongChat")
        self.target = target
        self.drain = asyncio.create_task(self.drain_gateway())
        instructions = (
            "You are the voice of the Hermes agent in the user's open chat. The client sends each "
            "completed utterance to that chat, where Hermes can read earlier messages and use tools. "
            "Wait silently for a message on the speakable channel and speak that reply. "
            "Stop speaking when the user interrupts."
        )
        config = self.transport.config.LiveConfig(auth_mode="subscription", voice=voice or "")
        rt = self.transport.events
        setup = rt.SessionSetup(model=config.model, voice=config.voice, instructions=instructions,
                                turn_detection=rt.RealtimeTurnDetection(rt.RealtimeTurnDetectionMode.PROVIDER_NATIVE))
        media = await self.transport.negotiate(offer, setup, auth, config)
        self.session = await self.transport.open_session(media)
        self.reader = asyncio.create_task(self.listen())
        return {"ok": True, "sdp": media.answer_sdp, "playback": "chatReplies"}

    async def drain_gateway(self):
        while True:
            event = await self.client.events.get()
            if isinstance(event, Exception):
                self.emit("error")
                return
            payload = event.get("params", {})
            if (payload.get("session_id") == self.target and payload.get("type") in ("approval.request", "clarify.request")
                    and self.work is not None and not self.work.done()):
                # The paired ACP chat already owns the permission cards. This viewer has no reply path for them.
                self.emit("operation", pending=True)

    def emit(self, kind, **fields):
        self.event_cursor += 1
        self.activity.append({"sequence": self.event_cursor, "type": kind, **fields})

    def events(self, after):
        if (self.session is None or type(after) is not int or not 0 <= after <= self.event_cursor
                or self.activity and after < self.activity[0]["sequence"] - 1):
            raise TalkError("invalidRequest")
        return {"ok": True, "cursor": self.event_cursor,
                "events": [event for event in self.activity if event["sequence"] > after]}

    def transcript(self, event):
        role = str(event.role)
        if event.final and event.item_id is not None:
            identity = (role, event.item_id)
            if identity in self.finished_turns:
                return None
            self.finished_turns.append(identity)
        text = event.text.strip() if event.final else event.text
        # Frameless transcript items each have their own IDs. The final turn has a
        # different ID and can arrive after the other speaker has already started.
        if text:
            turn = self.open_turns.setdefault(role, f"voice-turn-{self.event_cursor + 1}")
            self.emit("transcript", role=role, text=text[:4000], final=event.final, item_id=turn)
        if event.final:
            turn = self.open_turns.pop(role, None)
            if text:
                return event.item_id or turn, text[:4000]
        return None

    async def listen(self):
        rt = self.transport.events
        try:
            async for event in self.session:
                if isinstance(event, rt.Transcript):
                    completed = self.transcript(event)
                    if completed is None:
                        continue
                    turn, text = completed
                    if event.role is rt.TranscriptRole.USER:
                        # A completed user turn is the input. Delegation is optional on the
                        # provider wire and must never cause the same utterance to run twice.
                        if self.work is None or self.work.done():
                            context = "\n".join(f"{role}: {value}" for role, value in self.recent)[-5500:]
                            self.work = asyncio.create_task(self.submit_utterance(turn, text, context))
                        else:
                            await self.transport.speak_final("I'm still working on your previous request. You can follow up in chat.")
                    self.recent.append((str(event.role), text[-1500:]))
                elif isinstance(event, (rt.ProviderFailure, rt.SessionTerminated)):
                    break
        except (OSError, ValueError, rt.RealtimeSessionError):
            pass
        self.emit("error")

    async def submit_utterance(self, turn, text, context):
        rt = self.transport.events
        try:
            key = sha256(f"{self.session.session_id}\0{turn}".encode()).hexdigest()
            receipt = await self.client.rpc("prompt.submit", session_id=self.target, input_id=f"riptide-voice-{key}",
                                            text=text, surface="voice-live", voice_context=context, queued=True)
            if receipt.get("ref", {}).get("session_id") != self.target or not identifier(receipt.get("admission_id")):
                raise TalkError("invalidReply")
            self.emit("operation", pending=True)
            reply = await self.result(receipt["admission_id"])
            if reply and len(reply.encode("utf-8")) > MAX_SPOKEN_REPLY_BYTES:
                reply = "I've put the full answer in the chat."
            await self.transport.speak_final(reply or "Check the chat for the result of that request.")
            self.emit("operation", pending=False)
            self.emit("result")
        except (OSError, ValueError, TimeoutError, TalkError, rt.RealtimeSessionError):
            self.emit("operation", pending=False)
            with suppress(rt.RealtimeSessionError, OSError):
                await self.transport.speak_final("Check the Hermes chat for the status of that request.")

    async def result(self, admission):
        async with asyncio.timeout(600):
            while True:
                receipt = await self.client.rpc("prompt.receipt", session_id=self.target, admission_id=admission,
                                                include_result=True)
                if receipt.get("ref", {}).get("session_id") != self.target or receipt.get("admission_id") != admission:
                    raise TalkError("invalidReply")
                if receipt.get("status") == "terminal":
                    result = receipt.get("result") or {}
                    reply = result.get("final_response")
                    if isinstance(reply, str) and reply.strip() and not result.get("failed"):
                        return reply.strip()
                    return None
                if receipt.get("status") not in ("queued", "started"):
                    raise TalkError("unavailable")
                await asyncio.sleep(0.75)

    async def close(self):
        tasks = [task for task in (self.reader, self.work, self.drain) if task is not None]
        for task in tasks:
            task.cancel()
        # An admitted turn belongs to Hermes. Dropping the viewer does not cancel or retry it.
        await asyncio.gather(*tasks, return_exceptions=True)
        try:
            if self.session is not None:
                await self.session.close()
        finally:
            await self.stack.aclose()


class Gateway:
    def __init__(self):
        from hermes_cli.gateway_client import connect_gateway
        from hermes_cli.gateway_runtime import discover_gateway_endpoint

        self.connect_gateway = connect_gateway
        self.discover_gateway_endpoint = discover_gateway_endpoint

    @staticmethod
    def target(home, workspace, held):
        from acp_adapter.catalog import logical_session_id
        from acp_adapter.session import _normalize_cwd_for_compare
        from persistence_assembly import open_persistence_reader, store_exists, profile_scope

        scope = profile_scope(home=home)
        if not store_exists(scope):
            return None
        target = logical_session_id(home, held)
        with open_persistence_reader(home) as store:
            row = store.sessions.get(held)
            if row is None or (row.source != "acp" and row.created_source != "acp"):
                return None
            cwd = row.cwd or row.model_config.get("cwd")
            if cwd and _normalize_cwd_for_compare(cwd) == _normalize_cwd_for_compare(str(workspace)):
                return target
        return None


class ChatReplySideband:
    """Keep the transcript aligned with the audio the phone is allowed to play."""

    def __init__(self, socket):
        self.socket = socket
        self.reply_start = None
        self.reply_text = ""

    @property
    def final_usage(self):
        return self.socket.final_usage

    async def send_json(self, frame):
        await self.socket.send_json(frame)

    async def close(self):
        await self.socket.close()

    async def __aiter__(self):
        async for frame in self.socket:
            kind = frame.get("type")
            turn = frame.get("turn")
            turn = turn if isinstance(turn, dict) else {}
            if kind == "turn.created" and turn.get("role") == "user":
                self.reply_start = None
                self.reply_text = ""
            elif kind == "session.context.appended" and type(frame.get("end_ms")) is int and frame["end_ms"] >= 0:
                # The adapter sends only speakable appends. The provider broadcasts
                # their media offset to the data channel as well as the sideband.
                if self.reply_start is None:
                    self.reply_start = frame["end_ms"]
            elif kind in ("output_transcript.added", "session.output_transcript.delta"):
                item = frame.get("item") if kind == "output_transcript.added" else frame
                if not isinstance(item, dict):
                    continue
                end = item.get("end_ms")
                if self.reply_start is None or type(end) is int and end <= self.reply_start:
                    continue
                text = item.get("text" if kind == "output_transcript.added" else "delta")
                if isinstance(text, str):
                    self.reply_text = (self.reply_text + text)[:4000]
            elif kind == "turn.done" and turn.get("role") == "assistant":
                end = turn.get("end_ms")
                if self.reply_start is None or type(end) is int and end <= self.reply_start:
                    continue
                start = turn.get("start_ms")
                if type(start) is not int or start < self.reply_start:
                    # A speakable append can be spoken inside a turn that started
                    # before the append. Its final text includes the muted prefix.
                    frame = {**frame, "turn": {**turn, "transcript": self.reply_text}}
                self.reply_start = None
                self.reply_text = ""
            yield frame


class Transport:
    def __init__(self):
        import talk_auth
        import talk_live_config
        import talk_realtime
        from talk_live_protocol import chunk_append_text
        from talk_live_realtime import LiveRealtimeSession
        from talk_live_transport import LiveWebSocketTransport, negotiate_live_browser

        self.auth = talk_auth
        self.config = talk_live_config
        self.events = talk_realtime
        self.negotiate = negotiate_live_browser
        self.chunk_text = chunk_append_text
        self.session_type = LiveRealtimeSession
        self.sideband_type = LiveWebSocketTransport
        self.sideband = None

    async def open_session(self, media):
        sideband = self.sideband_type(auth=media.auth, config=media.config)
        try:
            await sideband.open(url=media.sideband_url, headers=media.request_headers)
            sideband.session_id = media.session_id
            session = self.session_type(auth=media.auth, config=media.config)
            session.attach_transport(ChatReplySideband(sideband), media.setup, session_id=media.session_id, media=False)
        except BaseException:
            await sideband.close()
            raise
        self.sideband = sideband
        return session

    async def speak_final(self, text):
        # Codex's client-managed handoff sends visible final answers on the call's speakable channel.
        if len(text.encode("utf-8")) > MAX_SPOKEN_REPLY_BYTES:
            return
        for chunk in self.chunk_text(text):
            await self.sideband.send_json({
                "type": "session.context.append",
                "content": [{"type": "input_text", "text": chunk}],
                "channel": "speakable",
            })


async def serve(call):
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=MAX_REQUEST)
    stdin, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    try:
        while frame := await asyncio.wait_for(reader.readline(), timeout=30):
            if not frame.endswith(b"\n"):
                raise TalkError("invalidRequest")
            request = json.loads(frame)
            if not isinstance(request, dict):
                raise TalkError("invalidRequest")
            operation = request.get("operation")
            if operation == "status" and request.keys() == {"operation"} and call.client is None:
                call.subscription()
                client = await call.gateway_client()
                await client.rpc("runtime.describe", _timeout=4)
                await call.stack.aclose()
                reply = {"ok": True, "voices": call.voices()}
            elif operation == "start" and request.keys() in (
                {"operation", "sessionID", "sdp"}, {"operation", "sessionID", "sdp", "voice"}
            ):
                # Leave time for a bounded reply before the phone's 44-second setup deadline.
                async with asyncio.timeout(38):
                    reply = await call.start(request["sessionID"], request["sdp"], request.get("voice"))
            elif operation == "events" and request.keys() == {"operation", "after"}:
                reply = call.events(request["after"])
            else:
                raise TalkError("invalidRequest")
            print(json.dumps(reply), flush=True)
    finally:
        stdin.close()
        await call.close()


def main():
    profile, source, talk, auth, workspace = map(Path, sys.argv[1:])
    os.environ["HERMES_HOME"] = str(profile)
    sys.path[1:1] = [str(source), str(talk)]
    try:
        asyncio.run(serve(Call(profile, workspace, auth, Gateway(), Transport())))
    except BrokenPipeError:
        pass
    except TalkError as error:
        with suppress(BrokenPipeError):
            print(json.dumps({"error": str(error)}), flush=True)
    except Exception as error:
        with suppress(BrokenPipeError):
            print(json.dumps({"error": "unavailable"}), flush=True)
            print(f"Hermes voice could not continue ({type(error).__name__}).", file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
