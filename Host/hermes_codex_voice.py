"""Connect a stock Codex media call to one existing Hermes chat."""

import asyncio
from contextlib import suppress
from hashlib import sha256
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

# The restricted launcher uses isolated Python.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from codex_dictation import DictationError, codex_login
from hermes_gateway_talk import Call, Gateway, MAX_SPOKEN_REPLY_BYTES, serve
from hermes_ssh_talk import TalkError, identifier, sdp


SUBSCRIPTION_VOICES = ("arbor", "breeze", "cove", "ember", "juniper", "maple", "sol", "spruce", "vale")
MAX_BRIDGE_FRAME = 512 * 1024
OWNED_CALL = "riptide.codexVoice"


class CodexMedia:
    def __init__(self, process):
        self.process = process

    @classmethod
    async def start(cls, binary, *, offer, chat, voice, access, account):
        process = await asyncio.create_subprocess_exec(
            binary, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL, limit=MAX_BRIDGE_FRAME,
        )
        media = cls(process)
        try:
            await media.send(offer=offer, chat=chat, voice=voice, access=access, account=account)
            reply = await media.receive()
            if reply.get("type") != "started" or not identifier(reply.get("id")) or not sdp(reply.get("sdp")):
                raise TalkError("unavailable")
            media.session_id = reply["id"]
            return media, reply["sdp"]
        except BaseException:
            await media.close()
            raise

    async def send(self, **frame):
        self.process.stdin.write(json.dumps(frame, allow_nan=False).encode() + b"\n")
        await self.process.stdin.drain()

    async def receive(self):
        raw = await self.process.stdout.readline()
        if not raw:
            return {"type": "error"}
        frame = json.loads(raw)
        if not isinstance(frame, dict):
            raise TalkError("invalidReply")
        return frame

    async def speak(self, text):
        if len(text.encode("utf-8")) > MAX_SPOKEN_REPLY_BYTES:
            text = "I've put the full answer in the chat."
        await self.send(type="speak", text=text)

    async def close(self):
        if self.process.returncode is not None:
            return
        with suppress(OSError):
            await asyncio.wait_for(self.send(type="close"), 1)
        self.process.stdin.close()
        try:
            await asyncio.wait_for(self.process.wait(), 3)
        except TimeoutError:
            with suppress(ProcessLookupError):
                self.process.kill()
            await self.process.wait()


class CodexCall(Call):
    def __init__(self, profile, workspace, auth, gateway, binary):
        super().__init__(profile, workspace, auth, gateway, None)
        self.binary = binary
        self.utterance = 0
        self.awaiting_reply = False

    def subscription(self):
        try:
            mode = self.binary.lstat()
            if (not stat.S_ISREG(mode.st_mode) or mode.st_uid != os.getuid()
                    or mode.st_mode & (stat.S_IWGRP | stat.S_IWOTH) or not os.access(self.binary, os.X_OK)):
                raise TalkError("disabled")
            version = subprocess.run([self.binary, "--version"], capture_output=True, timeout=3, check=True).stdout
            if version != b"riptide-codex-voice 0.1.0\n":
                raise TalkError("disabled")
            return codex_login(self.auth, None)
        except (OSError, subprocess.SubprocessError):
            raise TalkError("disabled") from None
        except DictationError:
            raise TalkError("subscription") from None

    def voices(self):
        return SUBSCRIPTION_VOICES

    def supports_preview(self):
        return True

    async def start(self, held, offer, voice=None):
        if voice is not None and voice not in self.voices():
            raise TalkError("invalidRequest")
        if self.client is not None or self.session is not None or not identifier(held) or not sdp(offer):
            raise TalkError("invalidRequest")
        access, account = self.subscription()
        await self.bind(held)
        self.session, answer = await CodexMedia.start(
            self.binary, offer=offer, chat=self.target, voice=voice, access=access, account=account,
        )
        self.reader = asyncio.create_task(self.listen())
        return {"ok": True, "sdp": answer, "playback": "chatReplies"}

    async def preview(self, voice, offer):
        if self.client is not None or self.session is not None or not sdp(offer) or voice not in self.voices():
            raise TalkError("invalidRequest")
        access, account = self.subscription()
        self.session, answer = await CodexMedia.start(
            self.binary, offer=offer, chat=f"preview-{voice}", voice=voice, access=access, account=account,
        )
        self.reader = asyncio.create_task(self.listen_preview(voice.capitalize()))
        return {"ok": True, "sdp": answer}

    async def listen_preview(self, name):
        try:
            await self.session.speak(f"Hi, I'm {name}. Ready whenever you want to talk.")
            async with asyncio.timeout(15):
                while True:
                    event = await self.session.receive()
                    kind = event.get("type")
                    if kind == "error":
                        break
                    if kind == "reply":
                        self.emit("result")
                        return
        except (OSError, ValueError, TimeoutError, TalkError):
            pass
        self.emit("error")

    async def say(self, text):
        self.awaiting_reply = True
        await self.session.speak(text)

    async def listen(self):
        try:
            while True:
                event = await self.session.receive()
                kind = event.get("type")
                if kind == "error":
                    break
                text = event.get("text")
                if not isinstance(text, str) or not text.strip():
                    continue
                text = text.strip()[:4000]
                if kind == "utterance":
                    # The native completed transcript exists even if the realtime model
                    # answered independently and never emitted a delegation request.
                    self.utterance += 1
                    self.emit("transcript", role="user", text=text, final=True)
                    if self.work is None or self.work.done():
                        self.work = asyncio.create_task(self.submit(self.utterance, text))
                    else:
                        await self.say("I'm still working on your previous request. You can follow up in chat.")
                elif kind == "reply" and self.awaiting_reply:
                    self.awaiting_reply = False
                    self.emit("transcript", role="assistant", text=text, final=True)
        except (OSError, ValueError, TalkError):
            pass
        self.emit("error")

    async def submit(self, utterance, text):
        try:
            key = sha256(f"{self.session.session_id}\0{utterance}".encode()).hexdigest()
            receipt = await self.client.rpc("prompt.submit", session_id=self.target, input_id=f"riptide-voice-{key}",
                                            text=text, surface="voice-live", queued=True)
            if receipt.get("ref", {}).get("session_id") != self.target or not identifier(receipt.get("admission_id")):
                raise TalkError("invalidReply")
            self.emit("operation", pending=True)
            reply = await self.result(receipt["admission_id"])
            await self.say(reply or "Check the chat for the result of that request.")
            self.emit("operation", pending=False)
            self.emit("result")
        except (OSError, ValueError, TimeoutError, TalkError):
            self.emit("operation", pending=False)
            with suppress(OSError):
                await self.say("Check the Hermes chat for the status of that request.")


class OwnedCodexCall(Call):
    """Forward call control to the gateway that holds the paired chat's native writer."""

    def __init__(self, profile, workspace, auth, gateway, transport):
        super().__init__(profile, workspace, auth, gateway, transport)
        self.previewing = False

    async def rpc(self, client, operation, **params):
        from hermes_cli.gateway_client import GatewayRPCError

        try:
            return await client.rpc(OWNED_CALL, operation=operation, **params)
        except GatewayRPCError as error:
            reason = str(error)
            if reason == "voice_subscription_required":
                raise TalkError("subscription") from None
            if reason == "session_busy":
                raise TalkError("wrongChat") from None
            raise TalkError("unavailable") from None

    async def status(self):
        client = await self.gateway_client()
        reply = await self.rpc(client, "status", _timeout=4)
        return {"ok": True, "voices": reply["voices"], "preview": bool(reply.get("preview"))}

    async def start(self, held, offer, voice=None):
        if self.client is not None or self.previewing or not identifier(held) or not sdp(offer):
            raise TalkError("invalidRequest")
        await self.bind(held)
        reply = await self.rpc(self.client, "start", session_id=self.target, sdp=offer, voice=voice, _timeout=36)
        if not sdp(reply.get("sdp")):
            raise TalkError("invalidReply")
        return {"ok": True, "sdp": reply["sdp"]}

    async def preview(self, voice, offer):
        if self.client is not None or self.previewing or not isinstance(voice, str) or not sdp(offer):
            raise TalkError("invalidRequest")
        self.client = await self.gateway_client()
        reply = await self.rpc(self.client, "preview", sdp=offer, voice=voice, _timeout=36)
        if not sdp(reply.get("sdp")):
            raise TalkError("invalidReply")
        self.previewing = True
        return {"ok": True, "sdp": reply["sdp"]}

    async def poll_events(self, after):
        if (self.target is None and not self.previewing) or type(after) is not int or after < 0:
            raise TalkError("invalidRequest")
        params = {"after": after}
        if self.target is not None:
            params["session_id"] = self.target
        reply = await self.rpc(self.client, "events", _timeout=4, **params)
        return {"ok": True, "cursor": reply["cursor"], "events": reply["events"]}

    async def close(self):
        try:
            if self.target is not None:
                with suppress(TalkError, OSError, TimeoutError):
                    await self.rpc(self.client, "stop", session_id=self.target, _timeout=5)
            elif self.previewing and self.client is not None:
                with suppress(TalkError, OSError, TimeoutError):
                    await self.rpc(self.client, "stop", _timeout=5)
        finally:
            self.previewing = False
            await super().close()


def main():
    owned = sys.argv[1:2] == ["--owner-app-server"]
    if owned:
        profile, source, workspace = map(Path, sys.argv[2:])
    else:
        profile, source, binary, auth, workspace = map(Path, sys.argv[1:])
    os.environ["HERMES_HOME"] = str(profile)
    sys.path.insert(1, str(source))
    try:
        call = (OwnedCodexCall(profile, workspace, None, Gateway(), None) if owned
                else CodexCall(profile, workspace, auth, Gateway(), binary))
        asyncio.run(serve(call))
    except BrokenPipeError:
        pass
    except TalkError as error:
        with suppress(BrokenPipeError):
            print(json.dumps({"error": str(error)}), flush=True)
    except Exception:
        with suppress(BrokenPipeError):
            print('{"error":"unavailable"}', flush=True)


if __name__ == "__main__":
    main()
