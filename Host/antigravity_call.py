"""Use the official Antigravity voice UI with the existing Hermes chat as its tool."""

import asyncio
from contextlib import suppress
from hashlib import sha256
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import socket
import stat
import struct
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from antigravity_dictation import ACCOUNT, AGY, RUN_TERMINAL, RUNUSER, DictationTerminal, ensure_onboarding, stop_process
from antigravity_call_media import CallMedia, available as audio_available
from hermes_gateway_talk import Call, Gateway, serve
from hermes_ssh_talk import TalkError, identifier, sdp
from mcp_stdio import MCPServer, ToolContent


AGENT = "riptide-call-operator"
TOOL_SERVER = "riptide-hermes"
TOOL = "answer_in_chat"
MAX_TEXT = 4000
START_VOICE = "/voice live"
TOOL_SPEC = {
    "name": TOOL,
    "description": "Submit the caller's actual words to the existing Hermes chat and wait for its reply. "
                   "All workspace access, tools and explicit approvals belong to that chat.",
    "inputSchema": {"type": "object", "properties": {"text": {"type": "string", "maxLength": MAX_TEXT}},
                    "required": ["text"], "additionalProperties": False},
}


def available():
    if not sys.platform.startswith("linux") or not audio_available() or not os.access(AGY, os.X_OK):
        return False
    import importlib.util
    return all(importlib.util.find_spec(name) is not None for name in ("aiortc", "av"))


def bridge_mcp(address):
    def call_tool(name, args, _):
        if name != TOOL or not isinstance(args, dict) or args.keys() != {"text"}:
            return {"error": "Only the bound Hermes chat tool is available"}
        text = args["text"]
        if not isinstance(text, str) or not text.strip() or len(text) > MAX_TEXT:
            return {"error": "A spoken request is required"}
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as channel:
            try:
                channel.settimeout(585)
                channel.connect(address)
                channel.sendall(json.dumps({"id": uuid.uuid4().hex, "text": text}).encode() + b"\n")
                with channel.makefile("rb") as reply:
                    result = json.loads(reply.readline(64 * 1024))
            except (OSError, ValueError):
                return {"error": "Check the Hermes chat for the result"}
        if isinstance(result.get("text"), str):
            return ToolContent([{"type": "text", "text": result["text"]}])
        return result

    MCPServer(TOOL_SERVER, [TOOL_SPEC], call_tool, sys.stdin.buffer, sys.stdout.buffer).serve()


def write_agent(directory, python, script, socket_path):
    settings = directory / ".agents"
    (settings / "agents").mkdir(parents=True)
    (settings / "agents" / f"{AGENT}.md").write_text(f'''---
name: {AGENT}
description: Speaks with the caller and responds through the bound Hermes chat.
mainAgent: true
subagent: false
commandExecutionPolicy: "off"
tools: [send_message]
inheritMcp: true
inheritCustomizations: false
---
# System Prompt

You speak with the caller in their open Hermes chat. Pass each spoken message as faithfully
as possible to {TOOL}. Wait for the Hermes result and speak it without inventing actions or facts.
The bound chat owns its workspace, tools and approvals. Ask the caller to review approval prompts
in that chat and never treat spoken consent as permission for any workspace action.
''')
    (settings / "mcp_config.json").write_text(json.dumps({"mcpServers": {TOOL_SERVER: {
        "command": python, "args": ["-IB", script, "mcp", str(socket_path)], "timeoutSeconds": 590,
        "enabledTools": [TOOL], "tools": {TOOL: {"eager": True}},
    }}}))


class GoogleCall(Call):
    def __init__(self, profile, workspace, gateway, *, media_factory=CallMedia):
        super().__init__(profile, workspace, None, gateway, None)
        self.media_factory = media_factory
        self.call_id = uuid.uuid4().hex
        self.account = None

    def subscription(self):
        if not available():
            raise TalkError("disabled")
        try:
            self.account = pwd.getpwnam(ACCOUNT)
        except KeyError as error:
            raise TalkError("disabled") from error
        # The call front end loads the one workspace tool. The dedicated account's
        # ACP turns may still receive project servers through their own session.
        config = Path(self.account.pw_dir) / ".gemini/config/mcp_config.json"
        try:
            fd = os.open(config, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
            with os.fdopen(fd, "rb") as settings:
                info = os.fstat(fd)
                if not stat.S_ISREG(info.st_mode) or info.st_uid != self.account.pw_uid or info.st_size > 32768:
                    raise TalkError("disabled")
                # The CLI can leave an empty placeholder for an unconfigured manifest.
                payload = settings.read(32769)
                if len(payload) > 32768 or (payload and json.loads(payload).get("mcpServers")):
                    raise TalkError("disabled")
        except FileNotFoundError:
            pass
        except (OSError, ValueError, AttributeError) as error:
            raise TalkError("disabled") from error

    def voices(self):
        return ()

    async def check_runtime(self):
        choice = await self.client.rpc("config.get", session_id=self.target, key="execution_runtime")
        if choice.get("value") != "antigravity_acp" or "antigravity_acp" not in choice.get("options", {}):
            raise TalkError("wrongChat")

    @staticmethod
    async def cli_output(directory, *args):
        cli = await asyncio.create_subprocess_exec(
            *RUNUSER, AGY, *args, cwd=directory, start_new_session=True, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL, env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"},
        )
        try:
            output, _ = await asyncio.wait_for(cli.communicate(), 6)
            if cli.returncode or len(output) > 32768:
                raise TalkError("unavailable")
            return output
        finally:
            await stop_process(cli)

    @staticmethod
    async def confirm_google_sign_in(directory):
        # The OAuth credential remains inside the official CLI. A catalogue probe is read-only.
        from agent.riptide_execution.transport import ACPFailure, ACPProcess

        def probe():
            with ACPProcess((*RUNUSER, AGY, "acp", "--sandbox"), str(directory), lambda: False,
                            lambda _: None, lambda _: None, timeout=4) as process:
                process.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                process.call("session/list", {})

        try:
            await asyncio.to_thread(probe)
        except ACPFailure as error:
            if error.code == -32000:
                raise TalkError("googleSignIn") from error
            raise TalkError("unavailable") from error

    async def start(self, held, offer, voice=None):
        if self.client is not None or not identifier(held) or not sdp(offer) or voice is not None:
            raise TalkError("invalidRequest")
        self.subscription()
        target = await asyncio.to_thread(self.gateway.target, self.profile, self.workspace, held)
        if target is None:
            raise TalkError("wrongChat")
        self.client = await self.gateway_client()
        snapshot = await self.client.rpc("session.resume", session_id=target, omit_messages=True)
        if snapshot.get("session_id") != target or snapshot.get("running") or snapshot.get("pending") or snapshot.get("prompts"):
            raise TalkError("wrongChat")
        self.target = target
        await self.check_runtime()
        self.drain = asyncio.create_task(self.drain_gateway())
        directory = Path(self.stack.enter_context(tempfile.TemporaryDirectory(prefix="riptide-agy-call-"))).resolve()
        os.chown(directory, -1, self.account.pw_gid)
        directory.chmod(0o750)
        relay = directory / "hermes.sock"
        write_agent(directory, "/usr/bin/python3", str(Path(__file__).resolve()), relay)
        await self.confirm_google_sign_in(directory)
        await ensure_onboarding(directory)
        terminal = DictationTerminal(directory, self.account.pw_uid, self.account.pw_gid)
        permissions = {"allow": [f"mcp({TOOL_SERVER}/{TOOL})"],
                       "deny": [f"{kind}(*)" for kind in ("command", "read_file", "write_file", "read_url", "execute_url")]}
        settings = json.dumps(terminal.cli_settings(
            permissions=permissions, allowNonWorkspaceAccess=False, toolPermission="strict",
        ))
        # A second MCP server could present actions outside the bound Hermes chat.
        if json.loads(await self.cli_output(directory, "--settings", settings, "plugin", "list", "--json")) != []:
            raise TalkError("disabled")
        # Discovery and the interactive call must see the same trusted scratch workspace.
        catalog = (await self.cli_output(directory, "--settings", settings, "agents")).decode("utf-8", "replace")
        if not re.search(rf"(?<![\w-]){re.escape(AGENT)}(?![\w-])", catalog):
            # Interactive --agent can fall back to the default agent when discovery fails.
            raise TalkError("googleCallConfiguration")
        server = await asyncio.start_unix_server(self.receive, relay, limit=32 * 1024)
        await self.stack.enter_async_context(server)
        os.chown(relay, -1, self.account.pw_gid)
        relay.chmod(0o660)
        self.session = self.media_factory(directory, self.account.pw_uid, self.account.pw_gid)
        answer = await self.session.start(offer)

        await self.stack.enter_async_context(await terminal.start())
        command = shlex.join((AGY, "--sandbox", "--agent", AGENT, "--settings", settings))
        cli = await self.session.process("/usr/bin/env", "SHELL=/bin/sh", "AGY_CLI_DISABLE_AUTO_UPDATE=true",
                                         RUN_TERMINAL, "--quiet", "--return", "--flush",
                                         "--echo", "never", "--command", command, "/dev/null",
                                         stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL)
        if await terminal.draft(cli, require_text=False):
            raise TalkError("invalidReply")
        # Dismiss any startup announcement before running the CLI's explicit Live command.
        await terminal.keys(cli, b"\x1b")
        if await terminal.draft(cli, require_text=False):
            raise TalkError("invalidReply")
        await terminal.keys(cli, START_VOICE.encode())
        if await terminal.draft(cli, require_text=True) != START_VOICE:
            raise TalkError("googleCallConfiguration")
        await terminal.keys(cli, b"\r")
        await self.session.wait_for_voice_input(cli)
        self.reader = asyncio.create_task(self.watch_cli(cli))
        return {"ok": True, "sdp": answer}

    async def watch_cli(self, cli):
        await cli.wait()
        self.emit("error")

    async def receive(self, reader, writer):
        result = None
        try:
            peer = writer.get_extra_info("socket")
            _, uid, _ = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
            if self.account is None or self.account.pw_uid != uid or self.session is None or not self.session.connected:
                return
            request = json.loads(await asyncio.wait_for(reader.readline(), 3))
            if (not isinstance(request, dict) or request.keys() != {"id", "text"}
                    or not identifier(request["id"], 48) or not isinstance(request["text"], str)
                    or not 0 < len(request["text"].strip()) <= MAX_TEXT):
                raise TalkError("invalidRequest")
            if self.work is not None and not self.work.done():
                raise TalkError("busy")
            self.work = asyncio.current_task()
            result = {"text": await self.submit(request["id"], request["text"].strip())}
        except (OSError, RuntimeError, ValueError, TimeoutError, TalkError):
            result = {"error": "Check the open Hermes chat for approvals or the result"}
        finally:
            try:
                if result is not None:
                    writer.write(json.dumps(result).encode() + b"\n")
                    with suppress(OSError):
                        await asyncio.wait_for(writer.drain(), 2)
            finally:
                writer.close()
                with suppress(OSError):
                    await writer.wait_closed()

    async def submit(self, request_id, spoken):
        await self.check_runtime()
        self.emit("transcript", role="user", text=spoken, item_id=request_id, final=True)
        key = sha256(f"{self.call_id}\0{request_id}".encode()).hexdigest()
        receipt = await self.client.rpc("prompt.submit", session_id=self.target, input_id=f"riptide-voice-{key}",
                                        text=spoken, surface="voice-live", queued=True)
        if receipt.get("ref", {}).get("session_id") != self.target or not identifier(receipt.get("admission_id")):
            raise TalkError("invalidReply")
        self.emit("operation", pending=True)
        try:
            reply = await self.result(receipt["admission_id"])
            if reply:
                self.emit("transcript", role="assistant", text=reply[:MAX_TEXT], item_id=receipt["admission_id"], final=True)
                return reply[:4800]
            return "Check the open Hermes chat for the result."
        finally:
            self.emit("operation", pending=False)
            self.emit("result")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "mcp":
        bridge_mcp(sys.argv[2])
    else:
        profile, source, workspace = map(Path, sys.argv[1:])
        os.environ["HERMES_HOME"] = str(profile)
        sys.path.insert(1, str(source))
        try:
            asyncio.run(serve(GoogleCall(profile, workspace, Gateway())))
        except BrokenPipeError:
            pass
        except TalkError as error:
            print(json.dumps({"error": str(error)}), flush=True)
        except Exception as error:
            print('{"error":"unavailable"}', flush=True)
            print(f"Antigravity voice could not continue ({type(error).__name__}).", file=sys.stderr, flush=True)
