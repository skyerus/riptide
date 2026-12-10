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
from antigravity_call_media import CallMedia, append_media_diag, available as audio_available
from antigravity_handoff import SESSION_CONFIG_ID, parse_session_binding, plan_handoff, stage_call_home
from hermes_gateway_talk import Call, Gateway, serve
from hermes_ssh_talk import TalkError, identifier, sdp
from mcp_stdio import MCPServer, ToolContent


AGENT = "riptide-call-operator"
PREVIEW_AGENT = "riptide-voice-preview"
TOOL_SERVER = "riptide-hermes"
TOOL = "answer_in_chat"
VOICES = ("Fola", "Arlo", "Cleo", "Finn", "Gero", "Lora", "Neno", "Olin", "Tari")
MAX_TEXT = 4000
START_VOICE = b"\x1b[17~"  # F6 in the xterm-256color terminal used by the CLI.
DA1_RESPONSE = b"\x1b[?62;c"  # Instant DA1 reply avoids the CLI's 1s terminal probe timeout.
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


def write_agent(directory, python, script, socket_path, *, extra_context=None):
    settings = directory / ".agents"
    (settings / "agents").mkdir(parents=True, exist_ok=True)
    (settings / "rules").mkdir(parents=True, exist_ok=True)
    base_instructions = (
        f"You are speaking live with the caller in their open Hermes chat.\n"
        f"Answer directly and concisely in voice for normal conversation, brainstorming, explanations,\n"
        f"follow-ups, and questions already answered by the chat history or this call.\n"
        f"Only call {TOOL} when the caller asks to inspect or change files, run commands, browse,\n"
        f"check live workspace or external state, or perform an action that needs Hermes tools.\n"
        f"When you do call {TOOL}, pass the request faithfully, wait for Hermes, and summarize the result\n"
        f"naturally without inventing actions or facts.\n"
        f"The bound chat owns its workspace, tools, and approvals. Ask the caller to review approval\n"
        f"prompts in that chat and never treat spoken consent as permission for any workspace action.\n"
        f"Never call local shell, file, browser, or web tools directly. Stop speaking when interrupted."
    )
    context_section = f"\n\n{extra_context.strip()}" if isinstance(extra_context, str) and extra_context.strip() else ""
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

{base_instructions}{context_section}
''')
    # Resumed native conversations retain their original tool definitions, so an always-on
    # workspace rule keeps every call turn routed through answer_in_chat from the first hop.
    (settings / "rules" / f"{AGENT}.md").write_text(f'''---
trigger: always_on
---
{base_instructions}{context_section}
''')
    (settings / "mcp_config.json").write_text(json.dumps({"mcpServers": {TOOL_SERVER: {
        "command": python, "args": ["-IB", script, "mcp", str(socket_path)], "timeoutSeconds": 590,
        "enabledTools": [TOOL], "tools": {TOOL: {"eager": True}},
    }}}))


def write_preview_agent(directory, voice):
    settings = directory / ".agents"
    (settings / "agents").mkdir(parents=True, exist_ok=True)
    (settings / "rules").mkdir(parents=True, exist_ok=True)
    instructions = (
        f"You are previewing the {voice} voice for the user in Riptide. "
        f"Reply with one short, natural, friendly sentence introducing yourself as {voice}. "
        f"Do not call any tools, run commands, read files, or browse the web."
    )
    (settings / "agents" / f"{PREVIEW_AGENT}.md").write_text(f'''---
name: {PREVIEW_AGENT}
description: Plays a short spoken preview of the selected Antigravity voice.
mainAgent: true
subagent: false
commandExecutionPolicy: "off"
tools: []
inheritMcp: false
inheritCustomizations: false
---
# System Prompt

{instructions}
''')
    (settings / "rules" / f"{PREVIEW_AGENT}.md").write_text(f'''---
trigger: always_on
---
{instructions}
''')


class GoogleCall(Call):
    def __init__(self, profile, workspace, gateway, *, media_factory=CallMedia, acp_home=None):
        super().__init__(profile, workspace, None, gateway, None)
        self.media_factory = media_factory
        self.acp_home = Path(acp_home) if acp_home is not None else Path.home()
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
        return VOICES

    def supports_preview(self):
        return True

    async def check_runtime(self):
        choice = await self.client.rpc("config.get", session_id=self.target, key="execution_runtime")
        if choice.get("value") != "antigravity_acp" or "antigravity_acp" not in choice.get("options", {}):
            raise TalkError("wrongChat")

    async def read_antigravity_session(self):
        try:
            response = await self.client.rpc("config.get", session_id=self.target, key=SESSION_CONFIG_ID)
        except Exception:
            return None
        return parse_session_binding(response)

    @staticmethod
    def build_cli_settings(terminal, *, voice=None, allow_chat_tool=True):
        permissions = {
            "deny": [f"{kind}(*)" for kind in ("command", "read_file", "write_file", "read_url", "execute_url")],
        }
        if allow_chat_tool:
            permissions["allow"] = [f"mcp({TOOL_SERVER}/{TOOL})"]
        extra = {"permissions": permissions, "allowNonWorkspaceAccess": False}
        if voice is not None:
            extra["voice"] = {"voice": voice}
        return json.dumps(terminal.cli_settings(**extra))

    @staticmethod
    def build_cli_command(settings, *, conversation_id=None, agent=AGENT):
        argv = [AGY, "--sandbox", "--agent", agent]
        if conversation_id:
            argv.extend(["--conversation", conversation_id])
        argv.extend(["--settings", settings])
        return shlex.join(argv)

    @staticmethod
    async def cli_output(directory, *args):
        cli = await asyncio.create_subprocess_exec(
            *RUNUSER, AGY, *args, cwd=directory, start_new_session=True, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "AGY_CLI_DISABLE_AUTO_UPDATE": "true"},
        )
        try:
            output, _ = await asyncio.wait_for(cli.communicate(), 12)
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
                            lambda _: None, lambda _: None, timeout=10,
                            extra_env={"AGY_CLI_DISABLE_AUTO_UPDATE": "true"}) as process:
                process.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                process.call("session/list", {})

        try:
            await asyncio.to_thread(probe)
        except ACPFailure as error:
            if error.code == -32000:
                raise TalkError("googleSignIn") from error
            raise TalkError("unavailable") from error

    async def start(self, held, offer, voice=None):
        if (self.client is not None or self.session is not None or not identifier(held) or not sdp(offer)
                or (voice is not None and voice not in self.voices())):
            raise TalkError("invalidRequest")
        self.subscription()
        target = await asyncio.to_thread(self.gateway.target, self.profile, self.workspace, held)
        if target is None:
            raise TalkError("wrongChat")
        self.client = await self.gateway_client()
        snapshot = await self.client.rpc("session.resume", session_id=target)
        if snapshot.get("session_id") != target or snapshot.get("running") or snapshot.get("pending") or snapshot.get("prompts"):
            raise TalkError("wrongChat")
        self.target = target
        await self.check_runtime()
        binding = await self.read_antigravity_session()
        self.drain = asyncio.create_task(self.drain_gateway())
        directory = Path(self.stack.enter_context(tempfile.TemporaryDirectory(prefix="riptide-agy-call-"))).resolve()
        os.chown(directory, -1, self.account.pw_gid)
        directory.chmod(0o750)
        relay = directory / "hermes.sock"
        t0 = asyncio.get_running_loop().time()
        await ensure_onboarding(directory)
        plan = plan_handoff(binding, self.workspace, snapshot.get("messages"))
        call_home = None
        if plan.conversation_id:
            call_home = await asyncio.to_thread(
                stage_call_home, directory, self.account.pw_dir, self.acp_home,
                plan.conversation_id, plan.gemini_dir, self.account.pw_uid, self.account.pw_gid,
            )
            if call_home is None:
                plan = plan_handoff(None, self.workspace, snapshot.get("messages"))
        write_agent(directory, "/usr/bin/python3", str(Path(__file__).resolve()), relay,
                    extra_context=plan.extra_context)
        terminal = DictationTerminal(directory, self.account.pw_uid, self.account.pw_gid)
        settings = self.build_cli_settings(terminal, voice=voice)
        self.session = self._make_media(directory)
        prepare_audio = getattr(self.session, "prepare_audio", None)
        negotiate = getattr(self.session, "negotiate", None)
        preflight_tasks = [
            self.confirm_google_sign_in(directory),
            self.cli_output(directory, "--settings", settings, "plugin", "list", "--json"),
            self.cli_output(directory, "--settings", settings, "agents"),
        ]
        if callable(prepare_audio) and callable(negotiate):
            preflight_tasks.append(prepare_audio())
        _, plugins_raw, catalog_raw, *_ = await asyncio.gather(*preflight_tasks)
        t_preflight = asyncio.get_running_loop().time()
        # A second MCP server could present actions outside the bound Hermes chat.
        if json.loads(plugins_raw) != []:
            raise TalkError("disabled")
        # Discovery and the interactive call must see the same trusted scratch workspace.
        catalog = catalog_raw.decode("utf-8", "replace")
        if not re.search(rf"(?<![\w-]){re.escape(AGENT)}(?![\w-])", catalog):
            # Interactive --agent can fall back to the default agent when discovery fails.
            raise TalkError("googleCallConfiguration")
        server = await asyncio.start_unix_server(self.receive, relay, limit=32 * 1024)
        await self.stack.enter_async_context(server)
        os.chown(relay, -1, self.account.pw_gid)
        relay.chmod(0o660)
        answer = None
        if not (callable(prepare_audio) and callable(negotiate)):
            answer = await self.session.start(offer)

        await self.stack.enter_async_context(await terminal.start())
        command = self.build_cli_command(settings, conversation_id=plan.conversation_id if call_home else None)
        env_args = ["/usr/bin/env", "SHELL=/bin/sh", "AGY_CLI_DISABLE_AUTO_UPDATE=true"]
        if call_home is not None:
            env_args.append(f"HOME={call_home}")
        cli = await self.session.process(*env_args, RUN_TERMINAL, "--quiet", "--return", "--flush",
                                         "--echo", "never", "--command", command, "/dev/null",
                                         stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL)
        await asyncio.sleep(0.12)
        with suppress(Exception):
            await terminal.keys(cli, DA1_RESPONSE)
        if await terminal.draft(cli, require_text=False):
            raise TalkError("invalidReply")
        await terminal.keys(cli, START_VOICE)
        await self.session.wait_for_voice_input(cli, retry=lambda: terminal.keys(cli, START_VOICE), retry_interval=0.5)
        t_voice = asyncio.get_running_loop().time()
        if answer is None:
            answer = await negotiate(offer)
        t_done = asyncio.get_running_loop().time()
        append_media_diag(
            "call_ready",
            call=self.call_id[:8],
            resumed=bool(call_home),
            preflight_ms=round((t_preflight - t0) * 1000),
            voice_ms=round((t_voice - t_preflight) * 1000),
            negotiate_ms=round((t_done - t_voice) * 1000),
            total_ms=round((t_done - t0) * 1000),
        )
        self.reader = asyncio.create_task(self.watch_cli(cli))
        return {"ok": True, "sdp": answer}

    def _make_media(self, directory):
        try:
            return self.media_factory(directory, self.account.pw_uid, self.account.pw_gid, call_id=self.call_id)
        except TypeError:
            return self.media_factory(directory, self.account.pw_uid, self.account.pw_gid)

    async def preview(self, voice, offer):
        if self.client is not None or self.session is not None or not sdp(offer) or voice not in self.voices():
            raise TalkError("invalidRequest")
        self.subscription()
        directory = Path(self.stack.enter_context(tempfile.TemporaryDirectory(prefix="riptide-agy-preview-"))).resolve()
        os.chown(directory, -1, self.account.pw_gid)
        directory.chmod(0o750)
        await ensure_onboarding(directory)
        write_preview_agent(directory, voice)
        terminal = DictationTerminal(directory, self.account.pw_uid, self.account.pw_gid)
        settings = self.build_cli_settings(terminal, voice=voice, allow_chat_tool=False)
        self.session = self._make_media(directory)
        prepare_audio = getattr(self.session, "prepare_audio", None)
        negotiate = getattr(self.session, "negotiate", None)
        preflight_tasks = [
            self.confirm_google_sign_in(directory),
            self.cli_output(directory, "--settings", settings, "plugin", "list", "--json"),
            self.cli_output(directory, "--settings", settings, "agents"),
        ]
        if callable(prepare_audio) and callable(negotiate):
            preflight_tasks.append(prepare_audio())
        _, plugins_raw, catalog_raw, *_ = await asyncio.gather(*preflight_tasks)
        if json.loads(plugins_raw) != []:
            raise TalkError("disabled")
        catalog = catalog_raw.decode("utf-8", "replace")
        if not re.search(rf"(?<![\w-]){re.escape(PREVIEW_AGENT)}(?![\w-])", catalog):
            raise TalkError("googleCallConfiguration")
        answer = None
        if not (callable(prepare_audio) and callable(negotiate)):
            answer = await self.session.start(offer)

        await self.stack.enter_async_context(await terminal.start())
        command = self.build_cli_command(settings, agent=PREVIEW_AGENT)
        env_args = ["/usr/bin/env", "SHELL=/bin/sh", "AGY_CLI_DISABLE_AUTO_UPDATE=true"]
        cli = await self.session.process(*env_args, RUN_TERMINAL, "--quiet", "--return", "--flush",
                                         "--echo", "never", "--command", command, "/dev/null",
                                         stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL)
        await asyncio.sleep(0.12)
        with suppress(Exception):
            await terminal.keys(cli, DA1_RESPONSE)
        if await terminal.draft(cli, require_text=False):
            raise TalkError("invalidReply")
        await terminal.keys(cli, START_VOICE)
        await self.session.wait_for_voice_input(cli, retry=lambda: terminal.keys(cli, START_VOICE), retry_interval=0.5)
        if answer is None:
            answer = await negotiate(offer)
        await terminal.keys(cli, f"Hi! Introduce yourself as {voice} in one short sentence.\r".encode("utf-8"))
        self.reader = asyncio.create_task(self.watch_preview(cli))
        return {"ok": True, "sdp": answer}

    async def watch_preview(self, cli):
        try:
            await asyncio.wait_for(cli.wait(), 12)
            self.emit("error")
        except TimeoutError:
            self.emit("result")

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
