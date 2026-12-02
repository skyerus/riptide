"""Start realtime on the Codex app-server already owned by a Hermes chat."""

import asyncio
from collections import deque
from contextlib import suppress
from functools import partial
from uuid import uuid4

from agent.transports.codex_app_server import CodexAppServerError, CodexAppServerTransportError
from gateway.session_busy_controls import authorize
from persistence.core.errors import AuthorityRefusal


METHOD = "riptide.codexVoice"
VOICES = ("arbor", "breeze", "cove", "ember", "juniper", "maple", "sol", "spruce", "vale")
MAX_HISTORY_BYTES = 16_000
MAX_HISTORY_MESSAGES = 40
CONTEXT_START = "The following messages are earlier text from this same chat. Use them as background for the call."
CONTEXT_END = "The earlier chat ends here. Wait for the caller's next request."


def initial_items(thread):
    """Keep recent user/final-assistant text in its original roles and order."""
    history = []
    remaining = MAX_HISTORY_BYTES
    for turn in reversed(thread.get("turns", [])):
        for item in reversed(turn.get("items", [])):
            kind = item.get("type")
            if kind == "userMessage":
                text = "\n".join(part["text"] for part in item.get("content", [])
                                 if part.get("type") == "text" and isinstance(part.get("text"), str))
                role = "user"
            elif kind == "agentMessage" and item.get("phase") in (None, "finalAnswer"):
                text = item.get("text", "")
                role = "assistant"
            else:
                continue
            if not isinstance(text, str) or not text.strip():
                continue
            text = text.strip().encode()[-remaining:].decode(errors="ignore")
            history.append({"role": role, "text": text})
            remaining -= len(text.encode())
            if remaining < 4 or len(history) == MAX_HISTORY_MESSAGES:
                break
        if remaining < 4 or len(history) == MAX_HISTORY_MESSAGES:
            break
    if not history:
        return []
    return [{"role": "developer", "text": CONTEXT_START}, *reversed(history),
            {"role": "developer", "text": CONTEXT_END}]


class OwnedCall:
    def __init__(self, session_id, live, client, thread_id, retire):
        self.session_id = session_id
        self.live = live
        self.client = client
        self.thread_id = thread_id
        self.retire = retire
        self.id = str(uuid4())
        self.cursor = 0
        self.events = deque(maxlen=256)
        self.reader = None
        self.closed = False
        self.stopped = False
        self.stopping = False
        self.requested = False
        self.answer = None
        self.started = False
        self.turn = None

    async def request(self, method, **params):
        return await asyncio.to_thread(self.client.request, method, {"threadId": self.thread_id, **params}, 10)

    def emit(self, kind, **fields):
        self.cursor += 1
        self.events.append({"sequence": self.cursor, "type": kind, **fields})

    async def start(self, offer, voice):
        account = await asyncio.to_thread(self.client.request, "account/read", {}, 5)
        if (account.get("account") or {}).get("type") != "chatgpt":
            raise AuthorityRefusal("voice_subscription_required")
        snapshot = await self.request("thread/read", includeTurns=True)
        thread = snapshot.get("thread", {})
        if thread.get("id") != self.thread_id:
            raise AuthorityRefusal("voice_unavailable")
        # Discard queued display notifications from completed text turns before entering realtime.
        for _ in range(1024):
            if self.client.take_notification() is None:
                break
        else:
            raise AuthorityRefusal("session_busy")
        if self.client.has_server_requests():
            raise AuthorityRefusal("session_busy")
        self.requested = True
        try:
            await self.request("thread/realtime/start", version="v3", outputModality="audio",
                               includeStartupContext=False, initialItems=initial_items(thread),
                               realtimeSessionId=self.id, voiceSessionId=self.id,
                               transport={"type": "webrtc", "sdp": offer},
                               **({"voice": voice} if voice else {}))
        except CodexAppServerError as exc:
            self.requested = isinstance(exc, CodexAppServerTransportError)
            raise
        async with asyncio.timeout(22):
            while not self.closed and not (self.started and self.answer):
                await self.read_next()
        if self.closed:
            raise AuthorityRefusal("voice_unavailable")
        self.reader = asyncio.create_task(self.read())
        return self.answer

    def accept(self, message):
        method, params = message.get("method"), message.get("params") or {}
        if params.get("threadId") != self.thread_id:
            return
        if method == "thread/realtime/started":
            self.started = (params.get("realtimeSessionId") or params.get("sessionId")) == self.id
        elif method == "thread/realtime/sdp":
            answer = params.get("sdp")
            if isinstance(answer, str) and answer.startswith("v=0") and len(answer.encode()) <= 65_536:
                self.answer = answer
        elif method == "thread/realtime/transcript/done":
            role, text = params.get("role"), params.get("text")
            if role in ("user", "assistant") and isinstance(text, str) and text.strip():
                self.emit("transcript", role=role, text=text[:4000], final=True)
        elif method == "turn/started":
            self.turn = (params.get("turn") or {}).get("id")
            self.emit("operation", pending=True)
        elif method == "turn/completed":
            if self.turn and (params.get("turn") or {}).get("id") == self.turn:
                self.turn = None
                self.emit("operation", pending=False)
                self.emit("result")
        elif method == "thread/realtime/closed":
            self.stopped = self.closed = True
        elif method == "thread/realtime/error":
            self.closed = True

    async def read_next(self):
        request = self.client.take_server_request()
        if request is not None:
            # An approval owned by a Hermes admission cannot be answered on a voice lease.
            # Refuse the request through Codex's protocol rather than authorizing it implicitly.
            await asyncio.to_thread(self.client.respond_error, request["id"], -32601,
                                    "This request needs approval in a Hermes chat turn.")
        message = await asyncio.to_thread(self.client.take_notification, 0.15)
        if message is not None:
            self.accept(message)
        if not self.client.is_alive():
            self.closed = True

    async def read(self):
        try:
            while not self.closed:
                await self.read_next()
        except (CodexAppServerError, OSError):
            self.closed = True
        if not self.stopping:
            self.emit("error")

    async def stop(self):
        self.stopping = True
        try:
            if self.requested and not self.stopped and self.client.is_alive():
                with suppress(CodexAppServerError, TimeoutError, OSError):
                    await self.request("thread/realtime/stop")
            if self.reader is not None:
                # Give the server a chance to send the final transcript, but bound a broken peer.
                with suppress(TimeoutError):
                    await asyncio.wait_for(self.reader, 3)
            if self.requested and not self.stopped and self.client.is_alive():
                with suppress(CodexAppServerError, TimeoutError, OSError):
                    async with asyncio.timeout(3):
                        while not self.stopped and self.client.is_alive():
                            await self.read_next()
            if self.turn and self.client.is_alive():
                with suppress(CodexAppServerError, TimeoutError, OSError):
                    await self.request("turn/interrupt", turnId=self.turn)
        finally:
            self.closed = True
            try:
                if self.requested and not self.stopped and self.client.is_alive():
                    await asyncio.to_thread(self.retire)
            finally:
                self.live.claim_gate.release()


async def close(connection, session_id=None):
    call = getattr(connection, "_riptide_owned_call", None)
    if call is not None and (session_id is None or call.session_id == session_id):
        del connection._riptide_owned_call
        await call.stop()


async def _start(connection, ref, params):
    offer, voice = params.get("sdp"), params.get("voice")
    if (not isinstance(offer, str) or not offer.startswith("v=0") or len(offer.encode()) > 65_536
            or (voice is not None and (not isinstance(voice, str) or voice not in VOICES))):
        raise AuthorityRefusal("invalid_params")
    authority = connection.authority
    authority._require_admission_open()
    live = authority.sessions[ref.session_id]
    if getattr(connection, "_riptide_owned_call", None) is not None or live.claim_gate.locked():
        raise AuthorityRefusal("session_busy")
    await live.claim_gate.acquire()
    call = None
    try:
        if await asyncio.to_thread(authority._pending_rows, ref):
            raise AuthorityRefusal("session_busy")
        from gateway.session_persistence import authority_persistence
        from .owner import ACP, _selected

        if _selected(authority_persistence(authority), ref.session_id) == ACP:
            raise AuthorityRefusal("voice_unavailable")
        agent = authority.agent(ref)
        session = getattr(agent, "_codex_session", None)
        client = getattr(session, "_client", None)
        thread = getattr(session, "_thread_id", None)
        if (getattr(agent, "session_id", None) != ref.session_id or not thread
                or client is None or not client.is_alive() or session._active_turn_id is not None):
            raise AuthorityRefusal("voice_unavailable")

        def retire():
            from agent.codex_runtime import _close_codex_session

            if getattr(agent, "_codex_session", None) is session:
                _close_codex_session(agent)

        call = OwnedCall(ref.session_id, live, client, thread, retire)
        connection._riptide_owned_call = call
        return {"sdp": await call.start(offer, voice)}
    except (CodexAppServerError, TimeoutError, OSError) as exc:
        raise AuthorityRefusal("voice_unavailable") from exc
    finally:
        if call is None:
            live.claim_gate.release()
        elif call.reader is None:
            await close(connection)


async def handle(connection, ref, params):
    operation = params.get("operation")
    if operation == "status" and set(params) == {"operation"}:
        if "session:submit" not in connection.actor.capabilities:
            raise AuthorityRefusal("permission_denied")
        return {"voices": list(VOICES)}
    if not isinstance(ref.session_id, str) or not ref.session_id or ref.session_id not in connection.subscriptions:
        raise AuthorityRefusal("permission_denied")
    authorize(connection, ref, params, "session:submit")
    if operation == "start" and set(params) <= {"operation", "session_id", "sdp", "voice"}:
        return await _start(connection, ref, params)
    call = getattr(connection, "_riptide_owned_call", None)
    if call is None or call.session_id != ref.session_id:
        raise AuthorityRefusal("voice_unavailable")
    if operation == "stop" and set(params) == {"operation", "session_id"}:
        await close(connection)
        return {}
    if operation == "events" and set(params) == {"operation", "session_id", "after"}:
        after = params.get("after")
        if type(after) is not int or not 0 <= after <= call.cursor or (call.events and after < call.events[0]["sequence"] - 1):
            raise AuthorityRefusal("invalid_params")
        return {"cursor": call.cursor, "events": [event for event in call.events if event["sequence"] > after]}
    raise AuthorityRefusal("invalid_params")


def handler(connection):
    return partial(handle, connection)
