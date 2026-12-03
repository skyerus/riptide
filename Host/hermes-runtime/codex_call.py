"""Start native Codex realtime in the thread owned by a Hermes chat."""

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
    def messages():
        for turn in reversed(thread.get("turns", [])):
            for item in reversed(turn.get("items", [])):
                kind = item.get("type")
                if kind == "userMessage":
                    yield "user", text_content(item.get("content"))
                elif kind == "agentMessage" and item.get("phase") in (None, "finalAnswer"):
                    yield "assistant", item.get("text")

    return bounded_items(messages())


def text_content(content):
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(part["text"] for part in content if isinstance(part, dict)
                     and part.get("type") in ("text", "input_text", "output_text")
                     and isinstance(part.get("text"), str))


def bounded_items(newest_first):
    history = []
    remaining = MAX_HISTORY_BYTES
    for role, text in newest_first:
        if not isinstance(text, str) or not text.strip():
            continue
        text = text.strip().encode()[-remaining:].decode(errors="ignore")
        history.append({"role": role, "text": text})
        remaining -= len(text.encode())
        if remaining < 4 or len(history) == MAX_HISTORY_MESSAGES:
            break
    if not history:
        return []
    return [{"role": "developer", "text": CONTEXT_START}, *reversed(history),
            {"role": "developer", "text": CONTEXT_END}]


class OwnedCall:
    def __init__(self, session_id, live, client, thread_id, retire, *, startup_items=None, close_on_stop=False):
        self.session_id = session_id
        self.live = live
        self.client = client
        self.thread_id = thread_id
        self.retire = retire
        self.startup_items = startup_items
        self.close_on_stop = close_on_stop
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
        items = self.startup_items
        if items is None:
            snapshot = await self.request("thread/read", includeTurns=True)
            thread = snapshot.get("thread", {})
            if thread.get("id") != self.thread_id:
                raise AuthorityRefusal("voice_unavailable")
            items = initial_items(thread)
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
                               includeStartupContext=False, initialItems=items,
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
                if self.close_on_stop or (self.requested and not self.stopped and self.client.is_alive()):
                    await asyncio.to_thread(self.retire)
            finally:
                self.live.claim_gate.release()


class PreviewCall:
    """Short-lived ephemeral realtime session for auditioning a Codex voice."""

    def __init__(self, client, thread_id, retire, voice):
        self.client = client
        self.thread_id = thread_id
        self.retire = retire
        self.voice = voice
        self.id = str(uuid4())
        self.cursor = 0
        self.events = deque(maxlen=64)
        self.reader = None
        self.closed = False
        self.stopped = False
        self.stopping = False
        self.requested = False
        self.answer = None
        self.started = False
        self.finished = False

    async def request(self, method, **params):
        return await asyncio.to_thread(self.client.request, method, {"threadId": self.thread_id, **params}, 10)

    def emit(self, kind, **fields):
        self.cursor += 1
        self.events.append({"sequence": self.cursor, "type": kind, **fields})

    async def start(self, offer):
        account = await asyncio.to_thread(self.client.request, "account/read", {}, 5)
        if (account.get("account") or {}).get("type") != "chatgpt":
            raise AuthorityRefusal("voice_subscription_required")
        self.requested = True
        try:
            await self.request(
                "thread/realtime/start",
                version="v3",
                outputModality="audio",
                includeStartupContext=False,
                clientManagedHandoffs=True,
                realtimeSessionId=self.id,
                voiceSessionId=self.id,
                transport={"type": "webrtc", "sdp": offer},
                voice=self.voice,
            )
        except CodexAppServerError as exc:
            self.requested = isinstance(exc, CodexAppServerTransportError)
            raise
        async with asyncio.timeout(22):
            while not self.closed and not (self.started and self.answer):
                await self.read_next()
        if self.closed:
            raise AuthorityRefusal("voice_unavailable")
        self.reader = asyncio.create_task(self.run_preview())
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
            if params.get("role") == "assistant" and not self.finished:
                self.finished = True
                self.emit("result")
        elif method == "thread/realtime/closed":
            self.stopped = self.closed = True
        elif method == "thread/realtime/error":
            self.closed = True

    async def read_next(self):
        request = self.client.take_server_request()
        if request is not None:
            await asyncio.to_thread(self.client.respond_error, request["id"], -32601,
                                    "Voice previews do not support tool approvals.")
        message = await asyncio.to_thread(self.client.take_notification, 0.15)
        if message is not None:
            self.accept(message)
        if not self.client.is_alive():
            self.closed = True

    async def run_preview(self):
        name = self.voice.capitalize()
        try:
            await self.request("thread/realtime/appendSpeech",
                               text=f"Hi, I'm {name}. Ready whenever you want to talk.")
            async with asyncio.timeout(15):
                while not self.closed and not self.finished:
                    await self.read_next()
        except (CodexAppServerError, OSError, TimeoutError):
            if not self.finished and not self.stopping:
                self.emit("error")
        if self.closed and not self.finished and not self.stopping:
            self.emit("error")

    async def stop(self):
        self.stopping = True
        try:
            if self.requested and not self.stopped and self.client.is_alive():
                with suppress(CodexAppServerError, TimeoutError, OSError):
                    await self.request("thread/realtime/stop")
            if self.reader is not None:
                self.reader.cancel()
                with suppress(asyncio.CancelledError, TimeoutError):
                    await asyncio.wait_for(self.reader, 2)
        finally:
            self.closed = True
            with suppress(Exception):
                await asyncio.to_thread(self.retire)


async def close(connection, session_id=None):
    call = getattr(connection, "_riptide_owned_call", None)
    if call is not None and (session_id is None or call.session_id == session_id):
        del connection._riptide_owned_call
        await call.stop()
    if session_id is None:
        preview = getattr(connection, "_riptide_preview_call", None)
        if preview is not None:
            del connection._riptide_preview_call
            await preview.stop()


def open_preview_codex(authority):
    """Open an isolated ephemeral Codex app-server thread for voice preview only."""
    import os
    from agent.transports.codex_app_server import CodexAppServerClient
    from gateway.session_authorities import owner_scope

    with owner_scope(authority, hydrate_secrets=True):
        codex_bin = os.environ.get("CODEX_BIN") or "codex"
        codex_home = os.environ.get("CODEX_HOME")
        client = CodexAppServerClient(codex_bin=codex_bin, codex_home=codex_home)
        try:
            client.initialize(client_name="hermes", client_title="Hermes Agent",
                              client_version="riptide-preview", capabilities={"experimentalApi": True})
            response = client.request("thread/start", {
                "ephemeral": True,
                "cwd": "/tmp",
                "sandbox": "read-only",
                "approvalPolicy": "never",
                "baseInstructions": "Voice preview only.",
            }, 10)
            thread_id = (response.get("thread") or {}).get("id")
            if not isinstance(thread_id, str) or not thread_id:
                raise AuthorityRefusal("voice_unavailable")
            return client, thread_id
        except BaseException:
            with suppress(Exception):
                client.close()
            raise


def resume_codex(authority, ref):
    """Open the saved thread under the same profile and launch policy as its next text turn."""
    from agent.codex_runtime import _ensure_codex_session, _stored_codex_thread_id
    from gateway.session_authorities import owner_scope
    from gateway.session_cold_review import cold_review_parent
    from gateway.session_detached import running_key
    from gateway.session_local_recovery import transcript_target
    from gateway.session_persistence import authority_persistence
    from gateway.session_policy import policy_for_source
    from hermes_cli.auth_constants import AuthError
    from persistence.conversation.messages import ConversationRequest

    live = authority.sessions[ref.session_id]
    runner = authority.runner
    with owner_scope(authority, hydrate_secrets=True):
        if policy_for_source(runner, live.source) is None:
            raise AuthorityRefusal("voice_unavailable")
        target = transcript_target(authority, ref)
        store = authority_persistence(authority)
        row = store.sessions.get(target)
        if row is None or row.archived:
            raise AuthorityRefusal("voice_unavailable")
        key = running_key(runner, live.route, ref.session_id)
        try:
            with cold_review_parent(runner, live.source, key, target) as agent:
                if agent.api_mode != "codex_app_server":
                    raise AuthorityRefusal("voice_unavailable")
                agent._cached_system_prompt = row.system_prompt
                saved = _stored_codex_thread_id(agent)
                _ensure_codex_session(agent)
                session = agent._codex_session
                items = None
                if saved is None:
                    # Older Hermes chats can lack a native binding. Use only their own visible text
                    # as initial items on a native thread started with this chat's launch policy.
                    rows = store.messages.read_conversation(target, ConversationRequest(include_lineage=True))
                    messages = (row.as_openai_message() for row in reversed(rows))
                    items = bounded_items((msg["role"], text_content(msg.get("content"))) for msg in messages
                                          if msg.get("role") in {"user", "assistant"}
                                          and not msg.get("display_kind") and not msg.get("_compressed_summary"))
                thread = session.ensure_started()
                if saved is not None and saved != thread:
                    raise AuthorityRefusal("voice_unavailable")
                # Transfer only the native connection. The parent releases its other resources.
                agent._codex_session = None
                return session, thread, items
        except AuthError as exc:
            raise AuthorityRefusal("voice_subscription_required") from exc


async def open_codex(authority, ref, live):
    agent = authority.agent(ref)
    session = getattr(agent, "_codex_session", None)
    client = getattr(session, "_client", None)
    if client is not None and client.is_alive():
        if getattr(agent, "session_id", None) != ref.session_id or not session._thread_id:
            raise AuthorityRefusal("voice_unavailable")
        if session._active_turn_id is not None:
            raise AuthorityRefusal("session_busy")

        def retire():
            from agent.codex_runtime import _close_codex_session

            if getattr(agent, "_codex_session", None) is session:
                _close_codex_session(agent)

        return OwnedCall(ref.session_id, live, client, session._thread_id, retire)

    opening = asyncio.create_task(asyncio.to_thread(resume_codex, authority, ref))
    try:
        session, thread, items = await asyncio.shield(opening)
    except asyncio.CancelledError:
        with suppress(Exception):
            session, _, _ = await opening
            await asyncio.to_thread(session.close)
        raise
    return OwnedCall(ref.session_id, live, session._client, thread, session.close,
                     startup_items=items, close_on_stop=True)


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
        call = await open_codex(authority, ref, live)
        connection._riptide_owned_call = call
        return {"sdp": await call.start(offer, voice)}
    except (CodexAppServerError, TimeoutError, OSError) as exc:
        raise AuthorityRefusal("voice_unavailable") from exc
    finally:
        if call is None:
            live.claim_gate.release()
        elif call.reader is None:
            await close(connection)


async def _preview(connection, params):
    offer, voice = params.get("sdp"), params.get("voice")
    if (not isinstance(offer, str) or not offer.startswith("v=0") or len(offer.encode()) > 65_536
            or not isinstance(voice, str) or voice not in VOICES):
        raise AuthorityRefusal("invalid_params")
    previous = getattr(connection, "_riptide_preview_call", None)
    if previous is not None:
        del connection._riptide_preview_call
        await previous.stop()
    preview = None
    try:
        client, thread_id = await asyncio.to_thread(open_preview_codex, connection.authority)
        preview = PreviewCall(client, thread_id, client.close, voice)
        connection._riptide_preview_call = preview
        return {"sdp": await preview.start(offer)}
    except (CodexAppServerError, TimeoutError, OSError) as exc:
        raise AuthorityRefusal("voice_unavailable") from exc
    finally:
        if preview is not None and preview.reader is None:
            if getattr(connection, "_riptide_preview_call", None) is preview:
                del connection._riptide_preview_call
            await preview.stop()


async def handle(connection, ref, params):
    operation = params.get("operation")
    if operation == "status" and set(params) == {"operation"}:
        if "session:submit" not in connection.actor.capabilities:
            raise AuthorityRefusal("permission_denied")
        return {"voices": list(VOICES), "preview": True}
    if operation == "preview" and set(params) == {"operation", "sdp", "voice"}:
        if "session:submit" not in connection.actor.capabilities:
            raise AuthorityRefusal("permission_denied")
        return await _preview(connection, params)
    if ref.session_id is None:
        if "session:submit" not in connection.actor.capabilities:
            raise AuthorityRefusal("permission_denied")
        preview = getattr(connection, "_riptide_preview_call", None)
        if preview is None:
            raise AuthorityRefusal("voice_unavailable")
        if operation == "stop" and set(params) == {"operation"}:
            del connection._riptide_preview_call
            await preview.stop()
            return {}
        if operation == "events" and set(params) == {"operation", "after"}:
            after = params.get("after")
            if type(after) is not int or not 0 <= after <= preview.cursor or (preview.events and after < preview.events[0]["sequence"] - 1):
                raise AuthorityRefusal("invalid_params")
            return {"cursor": preview.cursor, "events": [event for event in preview.events if event["sequence"] > after]}
        raise AuthorityRefusal("invalid_params")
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
