"""Multiplex multiple authorized Riptide ACP channels over a single SSH connection.

Each virtual channel requires a fresh Ed25519 signature over the per-connection
random challenge using the profile's authorized device key, preserving strict
per-key workspace and option isolation while cutting N SSH connections to 1.
"""

import asyncio
import base64
from contextlib import suppress
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import stat
import sys

import ssh_acp


MUX_VERSION = 1
MAX_MUX_CHANNELS = 32
MAX_MUX_FRAME = ssh_acp.MAX_FRAME + 8192

_CRYPTO_IMPORTS = None


def _load_crypto():
    global _CRYPTO_IMPORTS
    if _CRYPTO_IMPORTS is None:
        from cryptography.exceptions import InvalidSignature
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
        from cryptography.hazmat.primitives.serialization import load_ssh_public_key
        _CRYPTO_IMPORTS = (InvalidSignature, Ed25519PublicKey, load_ssh_public_key)
    return _CRYPTO_IMPORTS

_COMMAND_OPTION = re.compile(r'command="((?:[^"\\]|\\.)*)"')
_ED25519_KEY = re.compile(r"(?:^|[ \t])(ssh-ed25519 [A-Za-z0-9+/=]{50,120})(?=[ \t\r\n]|$)")
_CHANNEL_ID = re.compile(r"^[A-Za-z0-9._:-]{1,128}$")


@dataclass(frozen=True)
class AuthorizedMuxEntry:
    public_key: str
    workspace: str
    cli_args: tuple[str, ...]
    command: tuple[str, ...]


def mux_challenge_message(challenge: str, channel_id: str, workspace: str) -> bytes:
    return f"riptide-mux-v1\n{challenge}\n{channel_id}\n{workspace}".encode("utf-8")


def verify_mux_signature(public_key: str, challenge: str, channel_id: str, workspace: str, signature_b64: str) -> bool:
    if (not isinstance(public_key, str) or not isinstance(challenge, str)
            or not isinstance(channel_id, str) or not isinstance(workspace, str)
            or not isinstance(signature_b64, str)):
        return False
    InvalidSignature, Ed25519PublicKey, load_ssh_public_key = _load_crypto()
    try:
        raw_sig = base64.b64decode(signature_b64, validate=True)
        if len(raw_sig) != 64:
            return False
        key = load_ssh_public_key(public_key.encode("ascii"))
        if not isinstance(key, Ed25519PublicKey):
            return False
        key.verify(raw_sig, mux_challenge_message(challenge, channel_id, workspace))
        return True
    except (ValueError, TypeError, InvalidSignature, UnicodeEncodeError):
        return False


def parse_authorized_mux_entries(text: str) -> dict[str, AuthorizedMuxEntry]:
    """Parse authorized `ssh-ed25519` lines targeting `ssh_acp.py` into channel entries."""
    entries: dict[str, AuthorizedMuxEntry] = {}
    ambiguous: set[str] = set()
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        cmd_match = _COMMAND_OPTION.search(line)
        key_match = _ED25519_KEY.search(line)
        if not cmd_match or not key_match:
            continue
        pub_key = key_match.group(1)
        raw_command = cmd_match.group(1).replace(r'\"', '"').replace(r"\\", "\\")
        try:
            argv = shlex.split(raw_command)
        except ValueError:
            continue
        script_idx = next((idx for idx, token in enumerate(argv) if Path(token).name == "ssh_acp.py"), None)
        if script_idx is None or "--" not in argv[script_idx + 1:]:
            continue
        cli_tail = argv[script_idx + 1:]
        sep = cli_tail.index("--")
        prefix = cli_tail[:sep]
        agent_command = cli_tail[sep + 1:]
        if "--notification-device" in prefix or "--workspace" not in prefix:
            continue
        ws_idx = prefix.index("--workspace")
        if ws_idx + 1 >= len(prefix):
            continue
        workspace = prefix[ws_idx + 1]
        if not os.path.isabs(workspace) or not agent_command or not os.path.isabs(agent_command[0]):
            continue
        entry = AuthorizedMuxEntry(
            public_key=pub_key,
            workspace=workspace,
            cli_args=tuple(cli_tail),
            command=tuple(agent_command),
        )
        if pub_key in entries:
            if entries[pub_key] != entry:
                ambiguous.add(pub_key)
        else:
            entries[pub_key] = entry
    for dup in ambiguous:
        entries.pop(dup, None)
    return entries


class _AuthorizedKeysCache:
    def __init__(self, path: Path):
        self.path = Path(path)
        self._stamp = None
        self._entries: dict[str, AuthorizedMuxEntry] = {}

    def lookup(self, public_key: str) -> AuthorizedMuxEntry | None:
        try:
            info = self.path.stat()
        except OSError:
            return None
        if info.st_uid != os.geteuid() or not stat.S_ISREG(info.st_mode) or info.st_mode & 0o022:
            return None
        stamp = (info.st_mtime_ns, info.st_size)
        if stamp != self._stamp:
            try:
                text = self.path.read_text(encoding="utf-8")
            except OSError:
                return None
            self._entries = parse_authorized_mux_entries(text)
            self._stamp = stamp
        return self._entries.get(public_key)


class _MuxChannel:
    def __init__(self, channel_id: str, queue: asyncio.Queue, task: asyncio.Task):
        self.channel_id = channel_id
        self.queue = queue
        self.task = task
        self.closed_by_client = False


async def serve_mux(authorized_keys_path: Path, *, daemon_socket=None, reader=None, writer=None):
    """Run the multiplexed ACP server loop over stdio (or injected asyncio streams for tests)."""
    loop = asyncio.get_running_loop()
    owned_stdin = None
    if reader is None:
        reader = asyncio.StreamReader(limit=MAX_MUX_FRAME)
        owned_stdin, _ = await loop.connect_read_pipe(
            lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer
        )

    def send_raw(payload: bytes):
        try:
            if writer is not None:
                writer.write(payload)
            else:
                sys.stdout.buffer.write(payload)
                sys.stdout.buffer.flush()
        except OSError:
            pass

    def send_control(obj: dict):
        send_raw(json.dumps(obj, separators=(",", ":")).encode("utf-8") + b"\n")

    challenge = secrets.token_hex(32)
    keys_cache = _AuthorizedKeysCache(Path(authorized_keys_path))
    parser = ssh_acp.build_parser()
    channels: dict[str, _MuxChannel] = {}
    pending_queues: dict[str, asyncio.Queue[bytes]] = {}
    pending_open_tasks: dict[str, asyncio.Task] = {}
    open_tasks: set[asyncio.Task] = set()
    closing = False

    async def open_channel(frame: dict, ch: str, queue: asyncio.Queue[bytes]):
        workspace = frame.get("workspace")
        pub_key = frame.get("publicKey")
        signature = frame.get("signature")
        try:
            await crypto_warm
            if not isinstance(workspace, str) or not isinstance(pub_key, str) or not isinstance(signature, str):
                send_control({"mux": "error", "ch": ch, "code": "invalid_request",
                              "message": "Missing channel authentication fields."})
                return
            entry = keys_cache.lookup(pub_key)
            if entry is None or entry.workspace != workspace:
                send_control({"mux": "error", "ch": ch, "code": "unauthorized",
                              "message": "This device key is not authorized for that workspace."})
                return
            if not verify_mux_signature(pub_key, challenge, ch, workspace, signature):
                send_control({"mux": "error", "ch": ch, "code": "unauthorized",
                              "message": "Channel challenge signature verification failed."})
                return

            try:
                parsed = parser.parse_args(list(entry.cli_args))
                command = parsed.command[1:] if parsed.command[:1] == ["--"] else parsed.command
                kwargs = ssh_acp.resolve_channel_kwargs(parsed, command)
                if daemon_socket is not None and not parsed.no_daemon:
                    kwargs["daemon_socket"] = daemon_socket
            except (SystemExit, ValueError, OSError):
                send_control({"mux": "error", "ch": ch, "code": "invalid_configuration",
                              "message": "This profile pairing configuration is unavailable."})
                return

            ch_prefix = b'{"mux":"data","ch":' + json.dumps(ch, separators=(",", ":")).encode("utf-8") + b',"msg":'
            ready = asyncio.Event()

            async def ch_read_line():
                return await queue.get()

            def ch_write_line(line: bytes):
                body = line.rstrip(b"\r\n")
                if not body:
                    return
                send_raw(ch_prefix + body + b"}\n")

            def ch_on_ready():
                ready.set()

            async def run_channel():
                try:
                    await ssh_acp.serve_channel(ch_read_line, ch_write_line, on_ready=ch_on_ready, **kwargs)
                except asyncio.CancelledError:
                    raise
                except (OSError, ValueError, json.JSONDecodeError):
                    pass
                finally:
                    ready.set()
                    record = channels.pop(ch, None)
                    if not closing and record is not None and not record.closed_by_client:
                        send_control({"mux": "closed", "ch": ch})

            task = asyncio.create_task(run_channel())
            channels[ch] = _MuxChannel(ch, queue, task)
            pending_queues.pop(ch, None)
            await ready.wait()
            if ch in channels and not task.done():
                send_control({"mux": "opened", "ch": ch})
            else:
                send_control({"mux": "error", "ch": ch, "code": "channel_failed",
                              "message": "The ACP channel could not start."})
        except asyncio.CancelledError:
            raise
        except Exception:
            if not closing:
                send_control({"mux": "error", "ch": ch, "code": "channel_failed",
                              "message": "The ACP channel could not start."})
        finally:
            pending_queues.pop(ch, None)
            pending_open_tasks.pop(ch, None)

    crypto_warm = None
    try:
        send_control({"mux": "hello", "version": MUX_VERSION, "challenge": challenge, "pipelining": True})
        # Warm Ed25519 verification imports concurrently while `hello` is in flight over the network.
        crypto_warm = asyncio.create_task(asyncio.to_thread(_load_crypto))
        while line := await reader.readline():
            if len(line) > MAX_MUX_FRAME or not line.endswith(b"\n"):
                break
            try:
                frame = json.loads(line)
            except ValueError:
                break
            if not isinstance(frame, dict):
                break
            op = frame.get("mux")
            if op == "ping":
                send_control({"mux": "pong", "id": frame.get("id")})
            elif op == "open":
                ch = frame.get("ch")
                if not isinstance(ch, str) or not _CHANNEL_ID.fullmatch(ch):
                    send_control({"mux": "error", "ch": str(ch or ""), "code": "invalid_channel",
                                  "message": "Invalid channel identifier."})
                    continue
                if ch in channels or ch in pending_queues:
                    send_control({"mux": "error", "ch": ch, "code": "duplicate_channel",
                                  "message": "Channel is already open."})
                    continue
                if len(channels) + len(pending_queues) >= MAX_MUX_CHANNELS:
                    send_control({"mux": "error", "ch": ch, "code": "too_many_channels",
                                  "message": "Maximum multiplexed channel limit reached."})
                    continue
                queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=256)
                pending_queues[ch] = queue
                open_task = asyncio.create_task(open_channel(frame, ch, queue))
                pending_open_tasks[ch] = open_task
                open_tasks.add(open_task)
                open_task.add_done_callback(open_tasks.discard)
            elif op == "data":
                ch = frame.get("ch")
                msg = frame.get("msg")
                if isinstance(ch, str) and isinstance(msg, dict):
                    record = channels.get(ch)
                    target_queue = record.queue if record is not None else pending_queues.get(ch)
                    if target_queue is not None:
                        encoded = json.dumps(msg, separators=(",", ":"), allow_nan=False).encode("utf-8") + b"\n"
                        if len(encoded) <= ssh_acp.MAX_FRAME:
                            if record is not None:
                                await target_queue.put(encoded)
                            else:
                                with suppress(asyncio.QueueFull):
                                    target_queue.put_nowait(encoded)
            elif op == "close":
                ch = frame.get("ch")
                if isinstance(ch, str):
                    pending_queues.pop(ch, None)
                    pending_task = pending_open_tasks.pop(ch, None)
                    if pending_task is not None:
                        pending_task.cancel()
                        with suppress(asyncio.CancelledError, Exception):
                            await pending_task
                record = channels.pop(ch, None) if isinstance(ch, str) else None
                if record is not None:
                    record.closed_by_client = True
                    record.task.cancel()
                    with suppress(asyncio.CancelledError, Exception):
                        await record.task
                if isinstance(ch, str):
                    send_control({"mux": "closed", "ch": ch})
            else:
                break
    finally:
        closing = True
        pending_opens = list(open_tasks)
        open_tasks.clear()
        for task in pending_opens:
            task.cancel()
        if pending_opens:
            await asyncio.gather(*pending_opens, return_exceptions=True)
        active = list(channels.values())
        channels.clear()
        for record in active:
            record.task.cancel()
        if active:
            await asyncio.gather(*(record.task for record in active), return_exceptions=True)
        if owned_stdin is not None:
            owned_stdin.close()
