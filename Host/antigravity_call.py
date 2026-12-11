"""Use the official Antigravity voice UI with the existing Hermes chat as its tool."""

import asyncio
from contextlib import suppress
from hashlib import sha256
import json
import os
from pathlib import Path
import pty
import pwd
import re
import shlex
import socket
import sqlite3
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
_ANSI_ESCAPE_RE = re.compile(
    rb"\x1b\[[0-9;?<>!=]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()][A-Za-z0-9]|\x1b[>=<M78]"
)
PTY_QUERY_REPLIES = (
    (b"\x1b[c", DA1_RESPONSE),
    (b"\x1b[0c", DA1_RESPONSE),
    (b"\x1b]11;?", b"\x1b]11;rgb:0000/0000/0000\x1b\\"),
    (b"\x1b]10;?", b"\x1b]10;rgb:ffff/ffff/ffff\x1b\\"),
    (b"\x1b[6n", b"\x1b[1;1R"),
    (b"\x1b[?u", b"\x1b[?0u"),
    (b"\x1b[>q", b"\x1bP>|xterm(370)\x1b\\"),
    (b"\x1b[?2026$p", b"\x1b[?2026;2$y"),
    (b"\x1b[?2027$p", b"\x1b[?2027;2$y"),
)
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


def check_no_plugins(account_home, directory):
    """Fast filesystem check that no third-party Antigravity CLI plugins are installed."""
    for base in (Path(account_home) / ".gemini" / "antigravity-cli" / "plugins",
                 Path(directory) / ".agents" / "plugins"):
        try:
            for entry in base.iterdir():
                if not entry.name.startswith("."):
                    raise TalkError("disabled")
        except FileNotFoundError:
            continue
        except OSError as error:
            raise TalkError("disabled") from error


async def ensure_onboarding_fast(account_home, directory):
    """Avoid spawning a helper subprocess when onboarding.json is already complete."""
    path = Path(account_home) / ".gemini" / "antigravity-cli" / "cache" / "onboarding.json"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict) and data.get("onboardingComplete") is True and data.get("consumerOnboardingComplete") is True:
            return
    except (OSError, ValueError):
        pass
    await ensure_onboarding(directory)


def read_session_messages_fast(profile, session_id):
    """Read active visible user/assistant turns directly from state.db to skip 1-2s JSON-RPC serialization."""
    messages, _ = read_session_state_fast(profile, session_id)
    return messages


def read_session_state_fast(profile, session_id):
    """Read active visible messages and Antigravity session binding directly from state.db in ~5ms."""
    db_path = Path(profile) / "state.db"
    if not db_path.is_file():
        return None, None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.5)
        try:
            rows = conn.execute(
                "SELECT id, role, content FROM messages "
                "WHERE session_id = ? AND COALESCE(active, 1) = 1 AND COALESCE(compacted, 0) = 0 "
                "AND role IN ('user', 'assistant') AND content IS NOT NULL AND content != '' "
                "ORDER BY id ASC",
                (session_id,),
            ).fetchall()
            messages = [{"row_id": row[0], "role": row[1], "content": row[2]} for row in rows]
            binding = None
            try:
                meta_row = conn.execute(
                    "SELECT value FROM state_meta WHERE key = ?",
                    (f"riptide.antigravity_session.v1:{session_id}",),
                ).fetchone()
                if meta_row and isinstance(meta_row[0], str) and meta_row[0]:
                    raw = json.loads(meta_row[0])
                    if isinstance(raw, dict):
                        binding = parse_session_binding({
                            "key": SESSION_CONFIG_ID,
                            "value": raw.get("conversation_id", ""),
                            "options": {
                                "workspace": raw.get("workspace", ""),
                                "synced_count": str(raw.get("synced_count", "")),
                                "synced_digest": raw.get("synced_digest", ""),
                                "gemini_dir": raw.get("gemini_dir", ".riptide-antigravity"),
                            },
                        })
            except (sqlite3.Error, ValueError):
                binding = None
            return messages, binding
        finally:
            conn.close()
    except (OSError, sqlite3.Error):
        return None, None


class PtyVoiceMonitor:
    """Track agy PTY readiness, prevent F6 mute toggles, and self-heal if agy ever mutes."""

    def __init__(self, *, unmute_cooldown=0.6):
        self.prompt_ready = asyncio.Event()
        self.voice_started = asyncio.Event()
        self.listening = asyncio.Event()
        self.muted_count = 0
        self._unmute_cooldown = unmute_cooldown
        self._last_unmute_at = -10.0
        self._tail = ""

    @staticmethod
    def strip_ansi(chunk):
        return _ANSI_ESCAPE_RE.sub(b"", chunk).decode("utf-8", "ignore")

    def feed(self, chunk, *, now, send_keys):
        for query, reply in PTY_QUERY_REPLIES:
            if query in chunk:
                send_keys(reply)
        text = self.strip_ansi(chunk).replace("\r", "\n")
        if not text:
            return
        window = (self._tail + text)[-512:]
        self._tail = window[-160:]
        low = window.lower()

        if not self.prompt_ready.is_set():
            if (
                "\n>" in window
                or window.lstrip().startswith("> ")
                or "auto is now the default" in low
                or "google ai" in low
                or "? for shortcuts" in low
            ):
                self.prompt_ready.set()

        if "started voice chat" in low:
            self.prompt_ready.set()
            self.voice_started.set()

        if "listening" in low and ("f6 mute" in low or "hang up" in low):
            self.prompt_ready.set()
            self.voice_started.set()
            self.listening.set()

        if self.voice_started.is_set() and (
            ("muted" in low and "f6" in low) or "f6 unmute" in low
        ):
            if now - self._last_unmute_at >= self._unmute_cooldown:
                self._last_unmute_at = now
                self.muted_count += 1
                self._tail = ""
                send_keys(START_VOICE)


class GoogleCall(Call):
    def __init__(self, profile, workspace, gateway, *, media_factory=CallMedia, acp_home=None):
        super().__init__(profile, workspace, None, gateway, None)
        self.media_factory = media_factory
        self.acp_home = Path(acp_home) if acp_home is not None else Path.home()
        self.call_id = uuid.uuid4().hex
        self.account = None
        self._event_signal = asyncio.Event()
        self._startup_done = asyncio.Event()
        self._startup_done.set()
        self._boot_task = None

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

    def emit(self, kind, **fields):
        super().emit(kind, **fields)
        self._event_signal.set()

    async def poll_events(self, after):
        if not self._startup_done.is_set() and after == self.event_cursor:
            self._event_signal.clear()
            if not self._startup_done.is_set() and after == self.event_cursor:
                with suppress(TimeoutError):
                    await asyncio.wait_for(self._event_signal.wait(), 2.0)
        return self.events(after)

    @staticmethod
    def build_cli_argv(settings, *, conversation_id=None, agent=AGENT):
        argv = [AGY, "--sandbox", "--agent", agent]
        if conversation_id:
            argv.extend(["--conversation", conversation_id])
        argv.extend(["--settings", settings])
        return argv

    @staticmethod
    def build_cli_command(settings, *, conversation_id=None, agent=AGENT):
        return shlex.join(GoogleCall.build_cli_argv(settings, conversation_id=conversation_id, agent=agent))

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

    async def _spawn_cli_pty(self, directory, settings, *, conversation_id=None, agent=AGENT, call_home=None):
        """Launch agy directly in a native PTY with instant terminal-probe replies and voice state tracking."""
        master, slave = pty.openpty()
        os.set_blocking(master, False)
        env = dict(self.session.environment or {})
        env["SHELL"] = "/bin/sh"
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        if call_home is not None:
            env["HOME"] = str(call_home)
        argv = self.build_cli_argv(settings, conversation_id=conversation_id, agent=agent)
        try:
            cli = await asyncio.create_subprocess_exec(
                *RUNUSER, *argv, cwd=directory, env=env, start_new_session=True,
                stdin=slave, stdout=slave, stderr=slave,
            )
        except BaseException:
            os.close(slave)
            os.close(master)
            raise
        os.close(slave)

        loop = asyncio.get_running_loop()
        monitor = PtyVoiceMonitor()
        closed = False

        def send_keys(data):
            if closed or cli.returncode is not None:
                return
            with suppress(OSError):
                os.write(master, data)

        async def async_send_keys(data):
            send_keys(data)

        def on_pty_read():
            if closed:
                return
            try:
                chunk = os.read(master, 8192)
            except BlockingIOError:
                return
            except OSError:
                loop.remove_reader(master)
                return
            if not chunk:
                loop.remove_reader(master)
                return
            monitor.feed(chunk, now=loop.time(), send_keys=send_keys)

        loop.add_reader(master, on_pty_read)

        async def cleanup_cli():
            nonlocal closed
            closed = True
            with suppress(Exception):
                loop.remove_reader(master)
            with suppress(OSError):
                os.close(master)
            await stop_process(cli)

        self.stack.push_async_callback(cleanup_cli)
        return cli, async_send_keys, monitor

    async def _await_voice_ready(self, cli, send_keys, directory, *, t0, t_spawn, resumed, monitor=None, initial_prompt=None):
        loop = asyncio.get_running_loop()
        try:
            await asyncio.sleep(0.04)
            await send_keys(DA1_RESPONSE)
            # Wait for agy's prompt before sending F6 so we never queue extra F6 toggles that mute the mic.
            if monitor is not None:
                prompt_deadline = loop.time() + 2.5
                while not monitor.prompt_ready.is_set() and cli.returncode is None and loop.time() < prompt_deadline:
                    with suppress(TimeoutError):
                        await asyncio.wait_for(monitor.prompt_ready.wait(), min(0.1, max(0.01, prompt_deadline - loop.time())))

            async def maybe_start_voice():
                if monitor is not None and monitor.voice_started.is_set():
                    return
                mic_connected = getattr(self.session, "_mic_connected", None)
                if mic_connected is not None and mic_connected.is_set():
                    return
                await send_keys(START_VOICE)

            await maybe_start_voice()
            await self.session.wait_for_voice_input(
                cli, retry=maybe_start_voice, retry_interval=0.40,
            )
            t_mic = loop.time()
            # Wait for agy's status bar to show "listening" so the call answers only once Gemini Live is live.
            if monitor is not None and not monitor.listening.is_set():
                listen_deadline = loop.time() + 5.0
                while not monitor.listening.is_set() and cli.returncode is None and loop.time() < listen_deadline:
                    with suppress(TimeoutError):
                        await asyncio.wait_for(monitor.listening.wait(), min(0.1, max(0.01, listen_deadline - loop.time())))
            t_voice = loop.time()
            append_media_diag(
                "call_ready",
                call=self.call_id[:8],
                resumed=resumed,
                spawn_ms=round((t_spawn - t0) * 1000),
                mic_ms=round((t_mic - t_spawn) * 1000),
                voice_ms=round((t_voice - t_spawn) * 1000),
                total_ms=round((t_voice - t0) * 1000),
                unmutes=monitor.muted_count if monitor is not None else 0,
            )
            if initial_prompt is not None:
                await send_keys(initial_prompt)
            return True
        except Exception:
            if cli.returncode is not None:
                with suppress(Exception):
                    await self.confirm_google_sign_in(directory)
            raise

    async def _bind_gateway(self, target):
        """Connect to Hermes gateway and validate the target chat concurrently with agy startup."""
        client = await self.gateway_client()
        snapshot = await client.rpc("session.resume", session_id=target, omit_messages=True)
        if snapshot.get("session_id") != target or snapshot.get("running") or snapshot.get("pending") or snapshot.get("prompts"):
            raise TalkError("wrongChat")
        self.client = client
        self.target = target
        await self.check_runtime()
        self.drain = asyncio.create_task(self.drain_gateway())

    async def start(self, held, offer, voice=None, *, early_answer=False):
        if (self.client is not None or self.session is not None or not identifier(held) or not sdp(offer)
                or (voice is not None and voice not in self.voices())):
            raise TalkError("invalidRequest")
        t0 = asyncio.get_running_loop().time()
        self.subscription()
        directory = Path(self.stack.enter_context(tempfile.TemporaryDirectory(prefix="riptide-agy-call-"))).resolve()
        os.chown(directory, -1, self.account.pw_gid)
        directory.chmod(0o750)
        check_no_plugins(self.account.pw_dir, directory)
        self.session = self._make_media(directory)
        prepare_audio = getattr(self.session, "prepare_audio", None)
        negotiate = getattr(self.session, "negotiate", None)

        local_tasks = [
            asyncio.to_thread(self.gateway.target, self.profile, self.workspace, held),
            ensure_onboarding_fast(self.account.pw_dir, directory),
        ]
        if callable(prepare_audio) and callable(negotiate):
            local_tasks.append(prepare_audio())
        target, *_ = await asyncio.gather(*local_tasks)
        if target is None:
            raise TalkError("wrongChat")

        fast_messages, fast_binding = await asyncio.to_thread(read_session_state_fast, self.profile, target)
        gateway_bind_task = None
        if early_answer and fast_messages is not None:
            # Overlap Hermes gateway connect + session.resume + runtime check with agy boot and WebRTC negotiate.
            messages = fast_messages
            binding = fast_binding
            gateway_bind_task = asyncio.create_task(self._bind_gateway(target))
        else:
            self.client = await self.gateway_client()
            if fast_messages is not None:
                snapshot = await self.client.rpc("session.resume", session_id=target, omit_messages=True)
                messages = fast_messages
            else:
                snapshot = await self.client.rpc("session.resume", session_id=target)
                messages = snapshot.get("messages")
            if snapshot.get("session_id") != target or snapshot.get("running") or snapshot.get("pending") or snapshot.get("prompts"):
                raise TalkError("wrongChat")
            self.target = target
            _, binding = await asyncio.gather(self.check_runtime(), self.read_antigravity_session())
            self.drain = asyncio.create_task(self.drain_gateway())

        relay = directory / "hermes.sock"
        plan = plan_handoff(binding, self.workspace, messages)
        call_home = None
        if plan.conversation_id:
            call_home = await asyncio.to_thread(
                stage_call_home, directory, self.account.pw_dir, self.acp_home,
                plan.conversation_id, plan.gemini_dir, self.account.pw_uid, self.account.pw_gid,
            )
            if call_home is None:
                plan = plan_handoff(None, self.workspace, messages)
        write_agent(directory, "/usr/bin/python3", str(Path(__file__).resolve()), relay,
                    extra_context=plan.extra_context)
        terminal = DictationTerminal(directory, self.account.pw_uid, self.account.pw_gid)
        settings = self.build_cli_settings(terminal, voice=voice)
        server = await asyncio.start_unix_server(self.receive, relay, limit=32 * 1024)
        await self.stack.enter_async_context(server)
        os.chown(relay, -1, self.account.pw_gid)
        relay.chmod(0o660)

        t_spawn = asyncio.get_running_loop().time()
        cli, send_keys, monitor = await self._spawn_cli_pty(
            directory, settings, conversation_id=plan.conversation_id if call_home else None, call_home=call_home,
        )
        answer = await (negotiate(offer) if callable(prepare_audio) and callable(negotiate) else self.session.start(offer))

        if early_answer:
            # Return the SDP immediately so iOS finishes ICE/DTLS while agy boots, then emit "ready".
            self._startup_done.clear()

            async def complete_startup():
                try:
                    startup_coros = [
                        self._await_voice_ready(
                            cli, send_keys, directory, t0=t0, t_spawn=t_spawn, resumed=bool(call_home), monitor=monitor,
                        ),
                    ]
                    if gateway_bind_task is not None:
                        startup_coros.append(gateway_bind_task)
                    await asyncio.gather(*startup_coros)
                    self.emit("ready")
                    self._startup_done.set()
                    self.reader = asyncio.create_task(self.watch_cli(cli))
                except asyncio.CancelledError:
                    if gateway_bind_task is not None and not gateway_bind_task.done():
                        gateway_bind_task.cancel()
                        with suppress(asyncio.CancelledError, Exception):
                            await gateway_bind_task
                    self._startup_done.set()
                except Exception:
                    if gateway_bind_task is not None and not gateway_bind_task.done():
                        gateway_bind_task.cancel()
                        with suppress(asyncio.CancelledError, Exception):
                            await gateway_bind_task
                    await stop_process(cli)
                    self._startup_done.set()
                    self.emit("error")

            self._boot_task = asyncio.create_task(complete_startup())
            return {"ok": True, "sdp": answer, "awaitingReady": True}

        await self._await_voice_ready(
            cli, send_keys, directory, t0=t0, t_spawn=t_spawn, resumed=bool(call_home), monitor=monitor,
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
        t0 = asyncio.get_running_loop().time()
        self.subscription()
        directory = Path(self.stack.enter_context(tempfile.TemporaryDirectory(prefix="riptide-agy-preview-"))).resolve()
        os.chown(directory, -1, self.account.pw_gid)
        directory.chmod(0o750)
        check_no_plugins(self.account.pw_dir, directory)
        write_preview_agent(directory, voice)
        terminal = DictationTerminal(directory, self.account.pw_uid, self.account.pw_gid)
        settings = self.build_cli_settings(terminal, voice=voice, allow_chat_tool=False)
        self.session = self._make_media(directory)
        prepare_audio = getattr(self.session, "prepare_audio", None)
        negotiate = getattr(self.session, "negotiate", None)
        prep_tasks = [ensure_onboarding_fast(self.account.pw_dir, directory)]
        if callable(prepare_audio) and callable(negotiate):
            prep_tasks.append(prepare_audio())
        await asyncio.gather(*prep_tasks)

        t_spawn = asyncio.get_running_loop().time()
        cli, send_keys, monitor = await self._spawn_cli_pty(directory, settings, agent=PREVIEW_AGENT)
        answer = await (negotiate(offer) if callable(prepare_audio) and callable(negotiate) else self.session.start(offer))
        await self._await_voice_ready(
            cli, send_keys, directory, t0=t0, t_spawn=t_spawn, resumed=False, monitor=monitor,
            initial_prompt=f"Hi! Introduce yourself as {voice} in one short sentence.\r".encode("utf-8"),
        )
        self.reader = asyncio.create_task(self.watch_preview(cli))
        return {"ok": True, "sdp": answer}

    async def close(self):
        if self._boot_task is not None and not self._boot_task.done():
            self._boot_task.cancel()
            with suppress(asyncio.CancelledError):
                await self._boot_task
        self._startup_done.set()
        self._event_signal.set()
        await super().close()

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
            if (self.account is None or self.account.pw_uid != uid or self.session is None
                    or not self.session.connected or self.client is None or self.target is None):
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
