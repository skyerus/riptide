"""Run dictation in Google's interactive CLI and return its unsent prompt draft."""

import asyncio
import base64
from contextlib import AsyncExitStack, suppress
import fcntl
import json
import os
from pathlib import Path
import pwd
import shlex
import signal
import socket
import stat
import struct
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from codex_dictation import MAX_AUDIO, MAX_REQUEST
from hermes_ssh_talk import identifier


ACCOUNT = "riptide-antigravity"
AGY = "/var/lib/riptide-antigravity/.local/bin/agy"
PYTHON = "/usr/bin/python3"
RUNUSER = ("/usr/sbin/runuser", "-u", ACCOUNT, "--")
FFMPEG = "/usr/bin/ffmpeg"
RUN_TERMINAL = "/usr/bin/script"
SAMPLE_BYTES_PER_SECOND = 32_000
MAX_SECONDS = 120
MAX_DRAFT = 32_768
F5 = b"\x1b[15~"
EDIT_PROMPT = b"\x07"
EDITOR_HELPER = f"""import socket, sys
with open(sys.argv[2], "rb") as draft:
    data = draft.read({MAX_DRAFT + 1})
if len(data) > {MAX_DRAFT}:
    raise SystemExit(1)
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as relay:
    relay.settimeout(3)
    relay.connect(sys.argv[1])
    relay.sendall(data)
"""
ONBOARDING_HELPER = """import json, os
from pathlib import Path
path = Path.home() / ".gemini" / "antigravity-cli" / "cache" / "onboarding.json"
path.parent.mkdir(parents=True, exist_ok=True)
data = {}
try:
    loaded = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(loaded, dict):
        data = loaded
except (FileNotFoundError, ValueError):
    pass
if data.get("onboardingComplete") is True and data.get("consumerOnboardingComplete") is True:
    raise SystemExit(0)
data["consumerOnboardingComplete"] = True
data.setdefault("enterpriseOnboardingComplete", False)
data["onboardingComplete"] = True
tmp = path.with_name(f".onboarding.{os.getpid()}.tmp")
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2)
os.replace(tmp, path)
"""


class DictationFailure(Exception):
    pass


def audio_tools_available():
    return all(os.access(path, os.X_OK) for path in (AGY, FFMPEG, RUN_TERMINAL, PYTHON))


def local_tcp_uid(remote, local):
    # For an accepted IPv4 socket, find the opposite endpoint's kernel UID.
    def address(endpoint):
        host, port = endpoint
        return socket.inet_aton(host)[::-1].hex().upper() + f":{port:04X}"

    client, server = address(remote), address(local)
    with open("/proc/net/tcp", encoding="ascii") as entries:
        next(entries)
        for line in entries:
            columns = line.split()
            if columns[1:4] == [client, server, "01"]:
                return int(columns[7])
    return None


def editor_draft(address, prompt_file):
    """Implement the CLI's documented external-editor handoff under its own UID."""
    with open(prompt_file, "rb") as draft:
        data = draft.read(MAX_DRAFT + 1)
    if len(data) > MAX_DRAFT:
        return 1
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as relay:
        relay.settimeout(3)
        relay.connect(address)
        relay.sendall(data)
    return 0


async def stop_process(process):
    if process.returncode is None:
        with suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGTERM)
        try:
            await asyncio.wait_for(process.wait(), 4)
        except TimeoutError:
            with suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            await process.wait()


async def ensure_onboarding(directory):
    process = await asyncio.create_subprocess_exec(
        *RUNUSER, PYTHON, "-IBc", ONBOARDING_HELPER,
        cwd=directory, start_new_session=True, stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
        env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"},
    )
    try:
        await asyncio.wait_for(process.wait(), 5)
        if process.returncode:
            raise DictationFailure("unavailable")
    finally:
        await stop_process(process)


async def decode_audio(audio, directory):
    process = await asyncio.create_subprocess_exec(
        *RUNUSER, FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error",
        "-protocol_whitelist", "cache,pipe", "-read_ahead_limit", "-1", "-f", "mov", "-i", "cache:pipe:0", "-vn",
        "-ac", "1", "-ar", "16000", "-t", str(MAX_SECONDS), "-f", "s16le", "pipe:1",
        cwd=directory, start_new_session=True, stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
        env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "TMPDIR": "/dev/shm"},
    )
    try:
        data, _ = await asyncio.wait_for(process.communicate(audio), 12)
        if process.returncode or len(data) % 2 or not 0 < len(data) <= SAMPLE_BYTES_PER_SECOND * MAX_SECONDS:
            raise DictationFailure("invalidAudio")
        return data
    finally:
        await stop_process(process)


class DictationTerminal:
    def __init__(self, directory, uid, gid):
        self.directory = Path(directory).resolve()
        self.uid, self.gid = uid, gid
        self.drafts = asyncio.Queue(maxsize=2)
        self.microphones = asyncio.Queue(maxsize=1)
        self.prompt_socket = self.directory / "prompt.sock"
        self.editor_script = self.directory / "editor.py"
        self.mic_port = None

    async def receive_draft(self, reader, writer):
        try:
            peer = writer.get_extra_info("socket")
            _, uid, _ = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
            if uid != self.uid:
                return
            # Only an EOF before this limit is a valid editor response.
            await asyncio.wait_for(reader.readexactly(MAX_DRAFT + 1), 4)
        except asyncio.IncompleteReadError as complete:
            try:
                self.drafts.put_nowait(complete.partial.decode("utf-8"))
            except (UnicodeDecodeError, asyncio.QueueFull):
                pass
        except (OSError, TimeoutError):
            pass
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async def start(self):
        os.chown(self.directory, -1, self.gid)
        self.directory.chmod(0o750)
        self.editor_script.write_text(EDITOR_HELPER, encoding="ascii")
        os.chown(self.editor_script, -1, self.gid)
        self.editor_script.chmod(0o640)
        server = await asyncio.start_unix_server(self.receive_draft, path=self.prompt_socket)
        os.chown(self.prompt_socket, -1, self.gid)
        self.prompt_socket.chmod(0o660)
        return server

    def editor_command(self, python=PYTHON):
        return shlex.join((python, "-IB", str(self.editor_script), str(self.prompt_socket)))

    def cli_settings(self, *, python=PYTHON, **extra):
        return {
            "editor": self.editor_command(python=python),
            "trustedWorkspaces": [str(self.directory)],
            **extra,
        }

    async def request_microphone(self, reader, writer):
        try:
            uid = local_tcp_uid(writer.get_extra_info("peername"), writer.get_extra_info("sockname"))
            if uid == self.uid:
                self.microphones.put_nowait(writer)
                return
        except (OSError, asyncio.QueueFull):
            pass
        writer.close()
        with suppress(OSError):
            await writer.wait_closed()

    async def open_cli(self):
        args = shlex.join((AGY, "--sandbox", "--mode", "plan", "--settings", json.dumps(self.cli_settings())))
        return await asyncio.create_subprocess_exec(
            *RUNUSER, "/usr/bin/env", "SHELL=/bin/sh", "AGY_CLI_DISABLE_AUTO_UPDATE=true",
            f"ANTIGRAVITY_MIC=127.0.0.1:{self.mic_port}", RUN_TERMINAL, "--quiet", "--return", "--flush",
            "--echo", "never", "--command", args, "/dev/null",
            cwd=self.directory, start_new_session=True, stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
            env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "TERM": "xterm-256color",
                 "ANTIGRAVITY_MIC": f"127.0.0.1:{self.mic_port}"},
        )

    @staticmethod
    async def keys(cli, data):
        if cli.returncode is not None:
            raise DictationFailure("unavailable")
        cli.stdin.write(data)
        await cli.stdin.drain()

    async def draft(self, cli, *, require_text):
        for _ in range(7):
            await self.keys(cli, EDIT_PROMPT)
            try:
                value = (await asyncio.wait_for(self.drafts.get(), 1.6)).strip()
                if value or not require_text:
                    return value
            except TimeoutError:
                continue
        raise DictationFailure("noSpeech" if require_text else "unavailable")

    async def play_recording(self, cli, pcm):
        loop = asyncio.get_running_loop()
        writer = await asyncio.wait_for(self.microphones.get(), 14)
        try:
            samples = b"\0" * (SAMPLE_BYTES_PER_SECOND // 2) + pcm + b"\0" * SAMPLE_BYTES_PER_SECOND
            chunk = SAMPLE_BYTES_PER_SECOND // 20
            start = loop.time()
            for index in range(0, len(samples), chunk):
                if cli.returncode is not None or loop.time() > start + index / SAMPLE_BYTES_PER_SECOND + 4:
                    raise DictationFailure("unavailable")
                writer.write(samples[index:index + chunk])
                await asyncio.wait_for(writer.drain(), 2)
                await asyncio.sleep(max(0, start + (index + chunk) / SAMPLE_BYTES_PER_SECOND - loop.time()))
            # Stop with the documented dictation key, which keeps the text in the CLI's draft.
            await self.keys(cli, F5)
        finally:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()

    async def capture(self, pcm):
        async with AsyncExitStack() as stack:
            await stack.enter_async_context(await self.start())
            microphone = await stack.enter_async_context(await asyncio.start_server(self.request_microphone, "127.0.0.1", 0))
            self.mic_port = microphone.sockets[0].getsockname()[1]
            cli = await self.open_cli()
            try:
                if await self.draft(cli, require_text=False):
                    raise DictationFailure("unavailable")
                while not self.drafts.empty():
                    self.drafts.get_nowait()
                await self.keys(cli, F5)
                await self.play_recording(cli, pcm)
                return await self.draft(cli, require_text=True)
            finally:
                await stop_process(cli)
                # A client may have connected just before cancellation.
                while not self.microphones.empty():
                    self.microphones.get_nowait().close()


async def transcribe(audio):
    account = pwd.getpwnam(ACCOUNT)
    if not audio_tools_available():
        raise DictationFailure("disabled")
    fd = os.open("/run/lock/riptide-antigravity-dictation.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "rb") as lock:
        info = os.fstat(fd)
        if info.st_uid != os.geteuid() or not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
            raise DictationFailure("disabled")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise DictationFailure("busy") from None
        with tempfile.TemporaryDirectory(prefix="riptide-agy-") as temp:
            path = Path(temp)
            os.chown(path, -1, account.pw_gid)
            path.chmod(0o750)
            await ensure_onboarding(path)
            pcm = await decode_audio(audio, path)
            return await DictationTerminal(path, account.pw_uid, account.pw_gid).capture(pcm)


async def serve(profile, workspace):
    from hermes_gateway_talk import Gateway

    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=MAX_REQUEST)
    pipe, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    service = Gateway()
    try:
        frame = await asyncio.wait_for(reader.readline(), 12)
        request = json.loads(frame)
        if not isinstance(request, dict) or set(request) != {"audio", "sessionId"} or not identifier(request["sessionId"]):
            raise ValueError
        audio = base64.b64decode(request["audio"], validate=True)
        if not 8 < len(audio) <= MAX_AUDIO or audio[4:8] != b"ftyp":
            raise ValueError
        held = request["sessionId"]
        target = await asyncio.to_thread(service.target, profile, workspace, held)
        if target is None:
            raise DictationFailure("wrongChat")
        owner = await asyncio.to_thread(service.discover_gateway_endpoint, profile)
        if owner.state != "ready" or owner.endpoint is None:
            raise DictationFailure("unavailable")
        async with AsyncExitStack() as stack:
            client = await stack.enter_async_context(service.connect_gateway(endpoint=owner.endpoint))
            await client.rpc("session.resume", session_id=target, omit_messages=True)
            choice = await client.rpc("config.get", session_id=target, key="execution_runtime")
            if choice.get("value") != "antigravity_acp" or "antigravity_acp" not in choice.get("options", {}):
                raise DictationFailure("wrongChat")
        recording = asyncio.create_task(transcribe(audio))
        disconnect = asyncio.create_task(reader.read(1))
        try:
            done, _ = await asyncio.wait({recording, disconnect}, return_when=asyncio.FIRST_COMPLETED)
            if disconnect in done:
                return
            reply = {"text": recording.result()}
        finally:
            for task in (recording, disconnect):
                task.cancel()
            await asyncio.gather(recording, disconnect, return_exceptions=True)
    except DictationFailure as error:
        reply = {"error": str(error)}
    except (TypeError, ValueError):
        reply = {"error": "invalidAudio"}
    except (OSError, KeyError, RuntimeError, TimeoutError):
        reply = {"error": "unavailable"}
    finally:
        pipe.close()
    with suppress(BrokenPipeError):
        print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "editor":
        sys.exit(editor_draft(*sys.argv[2:]))
    profile, source, workspace = map(Path, sys.argv[1:])
    os.environ["HERMES_HOME"] = str(profile)
    sys.path[1:1] = [str(Path(__file__).resolve().parent), str(source)]
    asyncio.run(serve(profile, workspace))
