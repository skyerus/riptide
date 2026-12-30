"""Multiplex multiple authorized Riptide ACP channels over a single SSH connection.

Each virtual channel requires a fresh Ed25519 signature over the per-connection
random challenge using the profile's authorized device key, preserving strict
per-key workspace and option isolation while cutting N SSH connections to 1.
"""

import asyncio
import base64
from contextlib import suppress
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import sqlite3
import stat
import sys
from urllib.parse import urlparse

import agent_profile
import ssh_acp


MUX_VERSION = 1
MAX_MUX_CHANNELS = 32
MAX_DISCOVER_KEYS = 32
MAX_CONCURRENT_DISCOVER = 4
MAX_MUX_FRAME = ssh_acp.MAX_FRAME + 8192
DEFAULT_WS_AUTH_TIMEOUT_SECONDS = 10.0
DEFAULT_WS_MAX_AUTH_FAILURES = 3
DEFAULT_WS_OUTBOUND_QUEUE_MAXSIZE = 8192
DEFAULT_WS_OUTBOUND_DRAIN_TIMEOUT_SECONDS = 1.5

SUBPROCESS_SERVICE_COMMANDS: dict[str, str] = {
    "terminal": "riptide-terminal",
    "screen": "riptide-hermes-screen",
    "dictation": "riptide-dictation",
    "antigravity-dictation": "riptide-antigravity-dictation",
    "hermes-talk": "riptide-hermes-talk",
    "antigravity-talk": "riptide-antigravity-talk",
    "hermes-groups": "riptide-hermes-groups",
    "private-file": "riptide-private-file",
    "pair-hermes": "riptide-pair-hermes",
}

SUPPORTED_MUX_SERVICES: frozenset[str] = frozenset({
    "acp",
    "attention",
    "notification-reply",
    *SUBPROCESS_SERVICE_COMMANDS.keys(),
})


def validate_ws_mux_url(url: object) -> str | None:
    """Validate an advertised `wss://` multiplexed endpoint URL."""
    if not isinstance(url, str):
        return None
    candidate = url.strip()
    if not candidate or len(candidate) > 512 or any(ch.isspace() for ch in candidate):
        return None
    parsed = urlparse(candidate)
    if (parsed.scheme != "wss" or not parsed.hostname
            or parsed.username is not None or parsed.password is not None
            or parsed.fragment):
        return None
    return candidate

_CRYPTO_IMPORTS = None


def _load_crypto():
    global _CRYPTO_IMPORTS
    if _CRYPTO_IMPORTS is None:
        from cryptography.exceptions import InvalidSignature
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
        from cryptography.hazmat.primitives.serialization import load_ssh_public_key
        _CRYPTO_IMPORTS = (InvalidSignature, Ed25519PublicKey, load_ssh_public_key)
    return _CRYPTO_IMPORTS

_OPTION = re.compile(r'[A-Za-z0-9-]+(?:="(?:\\"|\\(?!")|[^"\\\r\n])*")?')
_ANCHORED_ED25519_KEY = re.compile(r"^(ssh-ed25519 [A-Za-z0-9+/=]{50,120})(?=[ \t\r\n]|$)")
_FORBIDDEN_SSH_OPTIONS = frozenset({
    "agent-forwarding",
    "port-forwarding",
    "pty",
    "user-rc",
    "x11-forwarding",
    "cert-authority",
})
_CHANNEL_ID = re.compile(r"^[A-Za-z0-9._:-]{1,128}$")


@dataclass(frozen=True)
class AuthorizedMuxEntry:
    public_key: str
    workspace: str
    cli_args: tuple[str, ...]
    command: tuple[str, ...]
    script_path: str = ""
    python_executable: str = ""
    notification_device: str | None = None


def mux_challenge_message(challenge: str, channel_id: str, workspace: str, service: str | None = None) -> bytes:
    if not service or service == "acp":
        return f"riptide-mux-v1\n{challenge}\n{channel_id}\n{workspace}".encode("utf-8")
    return f"riptide-mux-v1\n{challenge}\n{channel_id}\n{workspace}\n{service}".encode("utf-8")


def mux_discover_message(challenge: str, public_key: str) -> bytes:
    return f"riptide-mux-v1\n{challenge}\ndiscover\n{public_key}".encode("utf-8")


def verify_discover_signature(public_key: str, challenge: str, signature_b64: str) -> bool:
    if not isinstance(public_key, str) or not isinstance(challenge, str) or not isinstance(signature_b64, str):
        return False
    InvalidSignature, Ed25519PublicKey, load_ssh_public_key = _load_crypto()
    try:
        raw_sig = base64.b64decode(signature_b64, validate=True)
        if len(raw_sig) != 64:
            return False
        key = load_ssh_public_key(public_key.encode("ascii"))
        if not isinstance(key, Ed25519PublicKey):
            return False
        key.verify(raw_sig, mux_discover_message(challenge, public_key))
        return True
    except (ValueError, TypeError, InvalidSignature, UnicodeEncodeError):
        return False


def _infer_remote_kind(command: tuple[str, ...] | list[str]) -> str:
    tokens = [Path(tok).name.lower() for tok in command if isinstance(tok, str)]
    if any("hermes" in tok for tok in tokens):
        return "hermes"
    if any("openclaw" in tok for tok in tokens):
        return "openClaw"
    return "acp"


def _infer_profile_slug(command: tuple[str, ...] | list[str], workspace: str, attention_profile: str | None = None) -> str:
    if isinstance(attention_profile, str) and attention_profile.strip():
        return attention_profile.strip()
    for flag in ("-p", "--profile"):
        if flag in command:
            idx = list(command).index(flag)
            if idx + 1 < len(command) and isinstance(command[idx + 1], str) and command[idx + 1].strip():
                return command[idx + 1].strip()
    ws = Path(workspace)
    if ws.name == ".hermes":
        return "default"
    if ws.name == "workspace" and ws.parent.parent.name == "profiles":
        return ws.parent.name
    if ws.parent.name == "profiles":
        return ws.name
    return ws.name or "default"


def _read_owner_json(path: Path) -> dict | None:
    try:
        info = path.stat()
        if info.st_uid != os.geteuid() or not stat.S_ISREG(info.st_mode) or (info.st_mode & 0o022):
            return None
        parsed = json.loads(path.read_text(encoding="utf-8"))
        return parsed if isinstance(parsed, dict) else None
    except (OSError, ValueError):
        return None


def _find_manifest_target(workspace: str, profile_slug: str, explicit_manifest: Path | None) -> tuple[dict, dict]:
    candidates: list[Path] = []
    if explicit_manifest is not None:
        candidates.append(Path(explicit_manifest))
    ws = Path(workspace)
    candidates.append(ws / "riptide-pairing-manifest.json")
    if ws.name == "workspace" and ws.parent.parent.name == "profiles":
        candidates.append(ws.parent.parent.parent / "riptide-pairing-manifest.json")
    elif ws.parent.name == "profiles":
        candidates.append(ws.parent.parent / "riptide-pairing-manifest.json")
    ws_real = os.path.realpath(workspace)
    seen: set[str] = set()
    for path in candidates:
        key = str(path)
        if key in seen:
            continue
        seen.add(key)
        manifest = _read_owner_json(path)
        if not manifest:
            continue
        targets = manifest.get("targets")
        if not isinstance(targets, dict):
            continue
        direct = targets.get(profile_slug)
        if isinstance(direct, dict):
            return direct, manifest
        for target in targets.values():
            if not isinstance(target, dict):
                continue
            target_ws = target.get("workspace")
            if isinstance(target_ws, str) and (target_ws == workspace or os.path.realpath(target_ws) == ws_real):
                return target, manifest
    return {}, {}


def _latest_session_id_from_sqlite(workspace: str) -> str | None:
    ws = Path(workspace)
    candidates = [ws / "state.db"]
    if ws.name == "workspace":
        candidates.append(ws.parent / "state.db")
    ws_real = os.path.realpath(workspace)
    for db_path in candidates:
        if not db_path.is_file():
            continue
        conn = None
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.05)
            cols = {row[1] for row in conn.execute("PRAGMA table_info(sessions)").fetchall()}
            if not {"id", "cwd"} <= cols:
                continue
            order_col = next(
                (col for col in ("last_activity_at", "updated_at", "started_at") if col in cols),
                "rowid",
            )
            rows = conn.execute(
                f"SELECT id, cwd FROM sessions WHERE cwd IS NOT NULL ORDER BY {order_col} DESC LIMIT 50"
            ).fetchall()
            for sid, cwd in rows:
                if (isinstance(sid, str) and sid and isinstance(cwd, str)
                        and (cwd == workspace or os.path.realpath(cwd) == ws_real)):
                    return sid
        except (sqlite3.Error, OSError):
            continue
        finally:
            if conn is not None:
                with suppress(Exception):
                    conn.close()
    return None


async def _query_main_session_via_acp(
    workspace: str,
    command: list[str],
    *,
    daemon_socket: Path | None = None,
    timeout: float = 5.0,
) -> str | None:
    ws_real = os.path.realpath(workspace)

    async def pick_from_stream(reader: asyncio.StreamReader, writer) -> str | None:
        async def rpc(req_id: int, method: str, params: dict) -> dict | None:
            frame = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params},
                               separators=(",", ":")).encode("utf-8") + b"\n"
            writer.write(frame)
            await writer.drain()
            while True:
                line = await reader.readline()
                if not line:
                    return None
                try:
                    pkt = json.loads(line)
                except ValueError:
                    continue
                if isinstance(pkt, dict) and pkt.get("id") == req_id:
                    result = pkt.get("result")
                    return result if isinstance(result, dict) else None

        init_res = await rpc(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
        if init_res is None:
            return None
        list_res = await rpc(2, "session/list", {"cwd": workspace})
        sessions = list_res.get("sessions") if isinstance(list_res, dict) else None
        if not isinstance(sessions, list):
            return None
        for row in sessions:
            if not isinstance(row, dict):
                continue
            sid = row.get("sessionId")
            cwd = row.get("cwd")
            if (isinstance(sid, str) and sid and isinstance(cwd, str)
                    and (cwd == workspace or os.path.realpath(cwd) == ws_real)):
                return sid
        return None

    if daemon_socket is not None:
        writer = None
        try:
            async with asyncio.timeout(timeout):
                reader, writer = await asyncio.open_unix_connection(str(daemon_socket), limit=MAX_MUX_FRAME)
                attach = {"operation": "attach", "workspace": workspace, "command": list(command)}
                writer.write(json.dumps(attach, separators=(",", ":")).encode("utf-8") + b"\n")
                await writer.drain()
                handshake_line = await reader.readline()
                handshake = json.loads(handshake_line) if handshake_line else None
                if not isinstance(handshake, dict) or handshake.get("ok") is not True:
                    return None
                return await pick_from_stream(reader, writer)
        except (TimeoutError, OSError, ValueError):
            return None
        finally:
            if writer is not None:
                writer.close()
                with suppress(Exception):
                    await writer.wait_closed()

    proc = None
    try:
        async with asyncio.timeout(timeout):
            proc = await asyncio.create_subprocess_exec(
                *command,
                cwd=workspace,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL,
                limit=ssh_acp.MAX_FRAME,
            )
            assert proc.stdout is not None and proc.stdin is not None
            return await pick_from_stream(proc.stdout, proc.stdin)
    except (TimeoutError, OSError, ValueError):
        return None
    finally:
        if proc is not None and proc.returncode is None:
            with suppress(ProcessLookupError):
                proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), timeout=1.0)
            except TimeoutError:
                with suppress(ProcessLookupError):
                    proc.kill()
                with suppress(Exception):
                    await proc.wait()


async def resolve_discovered_profile(
    entry: AuthorizedMuxEntry,
    parser,
    *,
    daemon_socket: Path | None = None,
    profile_meta: dict | None = None,
) -> dict | None:
    if entry.notification_device is not None:
        return None
    try:
        parsed = parser.parse_args(list(entry.cli_args))
    except (SystemExit, ValueError):
        return None
    command = parsed.command[1:] if parsed.command[:1] == ["--"] else parsed.command
    if not command:
        return None
    workspace = entry.workspace
    kind = _infer_remote_kind(command)
    profile_slug = _infer_profile_slug(command, workspace, parsed.attention_profile)
    manifest_target, manifest = _find_manifest_target(workspace, profile_slug, parsed.pairing_config)

    resolved_name = None
    if parsed.agent_profile_state is not None:
        with suppress(OSError, ValueError):
            resolved_name = agent_profile.read_name(Path(parsed.agent_profile_state))
    if resolved_name is None:
        resolved_name = agent_profile.display_name(manifest_target.get("name"))
    if resolved_name is None:
        if kind == "hermes" and profile_slug == "default":
            resolved_name = "Main Hermes"
        else:
            pretty = " ".join(part.capitalize() for part in re.split(r"[-_]+", profile_slug) if part)
            resolved_name = agent_profile.display_name(pretty) or "Agent"

    resolved_sender = ssh_acp.validate_sender(
        parsed.sender if parsed.sender is not None else manifest_target.get("sender", manifest.get("sender"))
    )

    main_session_id = manifest_target.get("mainSessionID") or manifest_target.get("mainSessionId")
    if not isinstance(main_session_id, str) or not main_session_id.strip():
        meta = (profile_meta or {}).get((workspace, tuple(command))) or {}
        candidate = meta.get("primary_session_id")
        main_session_id = candidate if isinstance(candidate, str) and candidate.strip() else None
    if main_session_id is None:
        main_session_id = await asyncio.to_thread(_latest_session_id_from_sqlite, workspace)
    if main_session_id is None:
        main_session_id = await _query_main_session_via_acp(workspace, list(command), daemon_socket=daemon_socket)
    if not isinstance(main_session_id, str) or not main_session_id.strip():
        return None

    result = {
        "publicKey": entry.public_key,
        "kind": kind,
        "profile": profile_slug,
        "name": resolved_name,
        "workspace": workspace,
        "mainSessionID": main_session_id.strip(),
    }
    if resolved_sender is not None:
        result["sender"] = resolved_sender
    return result


def verify_mux_signature(
    public_key: str,
    challenge: str,
    channel_id: str,
    workspace: str,
    signature_b64: str,
    service: str | None = None,
) -> bool:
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
        key.verify(raw_sig, mux_challenge_message(challenge, channel_id, workspace, service=service))
        return True
    except (ValueError, TypeError, InvalidSignature, UnicodeEncodeError):
        return False


def _parse_restricted_authorized_key_line(line: str) -> tuple[str, str] | None:
    """Parse an anchored, restricted OpenSSH authorized_keys line into (raw_command, ssh_ed25519_key)."""
    options: list[str] = []
    pos = 0
    while opt := _OPTION.match(line, pos):
        options.append(opt.group(0))
        pos = opt.end()
        if line[pos:pos + 1] != ",":
            break
        pos += 1
    if not options or line[pos:pos + 1] not in (" ", "\t"):
        return None
    remainder = line[pos:].lstrip(" \t")
    key_match = _ANCHORED_ED25519_KEY.match(remainder)
    if not key_match:
        return None
    option_names = {item.split("=", 1)[0].lower() for item in options}
    if "restrict" not in option_names or not option_names.isdisjoint(_FORBIDDEN_SSH_OPTIONS):
        return None
    commands = [item for item in options if item.lower().startswith('command="') and item.endswith('"')]
    if len(commands) != 1:
        return None
    quoted_cmd = commands[0].split("=", 1)[1][1:-1]
    raw_command = re.sub(r'\\(["\\])', r"\1", quoted_cmd)
    return raw_command, key_match.group(1)


def parse_authorized_mux_entries(text: str) -> dict[str, AuthorizedMuxEntry]:
    """Parse authorized `ssh-ed25519` lines targeting `ssh_acp.py` into channel entries."""
    entries: dict[str, AuthorizedMuxEntry] = {}
    ambiguous: set[str] = set()
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        parsed_line = _parse_restricted_authorized_key_line(line)
        if parsed_line is None:
            continue
        raw_command, pub_key = parsed_line
        try:
            argv = shlex.split(raw_command)
        except ValueError:
            continue
        script_idx = next((idx for idx, token in enumerate(argv) if Path(token).name == "ssh_acp.py"), None)
        if script_idx is None:
            continue
        script_path = argv[script_idx]
        python_executable = argv[0] if script_idx > 0 and os.path.isabs(argv[0]) else sys.executable
        cli_tail = argv[script_idx + 1:]

        # Notification-reply keys have `--notification-device <uuid>` and no `-- <agent>` command.
        if "--notification-device" in cli_tail:
            if "--workspace" not in cli_tail:
                continue
            nd_idx = cli_tail.index("--notification-device")
            ws_idx = cli_tail.index("--workspace")
            if nd_idx + 1 >= len(cli_tail) or ws_idx + 1 >= len(cli_tail):
                continue
            notification_device = cli_tail[nd_idx + 1]
            workspace = cli_tail[ws_idx + 1]
            if not os.path.isabs(workspace) or not notification_device:
                continue
            entry = AuthorizedMuxEntry(
                public_key=pub_key,
                workspace=workspace,
                cli_args=tuple(cli_tail),
                command=(),
                script_path=script_path,
                python_executable=python_executable,
                notification_device=notification_device,
            )
        else:
            if "--" not in cli_tail:
                continue
            sep = cli_tail.index("--")
            prefix = cli_tail[:sep]
            agent_command = cli_tail[sep + 1:]
            if "--workspace" not in prefix:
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
                script_path=script_path,
                python_executable=python_executable,
                notification_device=None,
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


async def serve_mux(
    authorized_keys_path: Path,
    *,
    daemon_socket=None,
    profile_meta: dict | None = None,
    reader=None,
    writer=None,
    ws_mux_url: str | None = None,
    require_auth_timeout: float | None = None,
    max_auth_failures: int = DEFAULT_WS_MAX_AUTH_FAILURES,
    send_frame=None,
    drain_outbound=None,
    on_abort=None,
):
    """Run the multiplexed ACP server loop over stdio, WebSocket adapter, or test streams."""
    loop = asyncio.get_running_loop()
    owned_stdin = None
    if reader is None:
        reader = asyncio.StreamReader(limit=MAX_MUX_FRAME)
        owned_stdin, _ = await loop.connect_read_pipe(
            lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer
        )

    abort_event = asyncio.Event()

    def trigger_abort(reason: str):
        if not abort_event.is_set():
            abort_event.set()
            if on_abort is not None:
                with suppress(Exception):
                    on_abort(reason)

    def send_raw(payload: bytes):
        try:
            if send_frame is not None:
                send_frame(payload)
            elif writer is not None:
                writer.write(payload)
            else:
                sys.stdout.buffer.write(payload)
                sys.stdout.buffer.flush()
        except OSError:
            trigger_abort("stdout_error")

    async def wait_outbound_ready():
        if abort_event.is_set():
            raise ConnectionError("Multiplexed connection aborted.")
        if drain_outbound is not None:
            await drain_outbound()
        elif writer is not None:
            try:
                await writer.drain()
            except OSError:
                trigger_abort("stdout_error")
                raise

    def send_control(obj: dict):
        send_raw(json.dumps(obj, separators=(",", ":")).encode("utf-8") + b"\n")

    challenge = secrets.token_hex(32)
    keys_cache = _AuthorizedKeysCache(Path(authorized_keys_path))
    parser = ssh_acp.build_parser()
    channels: dict[str, _MuxChannel] = {}
    pending_queues: dict[str, asyncio.Queue[bytes]] = {}
    pending_open_tasks: dict[str, asyncio.Task] = {}
    discover_tasks: set[asyncio.Task] = set()
    open_tasks: set[asyncio.Task] = set()
    closing = False
    authenticated = require_auth_timeout is None
    auth_event = asyncio.Event()
    if authenticated:
        auth_event.set()
    auth_failures = 0

    def note_auth_failure():
        nonlocal auth_failures
        if require_auth_timeout is None:
            return
        auth_failures += 1
        if auth_failures >= max(1, max_auth_failures):
            trigger_abort("auth_failures")

    async def run_subprocess_service(
        entry: AuthorizedMuxEntry,
        ssh_command: str,
        ch_read_line,
        ch_write_line,
        on_ready,
    ):
        script = entry.script_path or str(Path(__file__).with_name("ssh_acp.py").resolve())
        py_exe = entry.python_executable or sys.executable
        env = {**os.environ, "SSH_ORIGINAL_COMMAND": ssh_command}
        proc = await asyncio.create_subprocess_exec(
            py_exe,
            script,
            *entry.cli_args,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            env=env,
            limit=ssh_acp.MAX_FRAME,
        )
        on_ready()

        async def pump_in():
            assert proc.stdin is not None
            try:
                while True:
                    line = await ch_read_line()
                    if not line:
                        break
                    proc.stdin.write(line)
                    await proc.stdin.drain()
            except (asyncio.CancelledError, BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                with suppress(Exception):
                    proc.stdin.close()

        async def pump_out():
            assert proc.stdout is not None
            try:
                while line := await proc.stdout.readline():
                    await wait_outbound_ready()
                    ch_write_line(line)
            except (asyncio.CancelledError, OSError, ValueError):
                pass

        in_task = asyncio.create_task(pump_in())
        out_task = asyncio.create_task(pump_out())
        try:
            _, pending_sub = await asyncio.wait({in_task, out_task}, return_when=asyncio.FIRST_COMPLETED)
            # When client stops sending (or stdout ends), wait briefly for stdout to flush before reaping.
            if out_task in pending_sub:
                with suppress(TimeoutError, asyncio.CancelledError, Exception):
                    await asyncio.wait_for(out_task, timeout=2.0)
            for t in (in_task, out_task):
                if not t.done():
                    t.cancel()
            await asyncio.gather(in_task, out_task, return_exceptions=True)
        finally:
            for t in (in_task, out_task):
                if not t.done():
                    t.cancel()
            await asyncio.gather(in_task, out_task, return_exceptions=True)
            if proc.returncode is None:
                with suppress(ProcessLookupError):
                    proc.terminate()
                try:
                    await asyncio.wait_for(proc.wait(), timeout=2.0)
                except TimeoutError:
                    with suppress(ProcessLookupError):
                        proc.kill()
                    with suppress(Exception):
                        await proc.wait()

    async def open_channel(frame: dict, ch: str, queue: asyncio.Queue[bytes]):
        nonlocal authenticated
        workspace = frame.get("workspace")
        pub_key = frame.get("publicKey")
        signature = frame.get("signature")
        raw_service = frame.get("service")
        service = "acp" if raw_service is None else raw_service
        try:
            await crypto_warm
            if (not isinstance(workspace, str) or not isinstance(pub_key, str)
                    or not isinstance(signature, str) or not isinstance(service, str)):
                send_control({"mux": "error", "ch": ch, "code": "invalid_request",
                              "message": "Missing channel authentication fields."})
                note_auth_failure()
                return
            if service not in SUPPORTED_MUX_SERVICES:
                send_control({"mux": "error", "ch": ch, "code": "unsupported_service",
                              "message": f"Unsupported multiplexed service: {service}"})
                return
            entry = keys_cache.lookup(pub_key)
            if entry is None or entry.workspace != workspace:
                send_control({"mux": "error", "ch": ch, "code": "unauthorized",
                              "message": "This device key is not authorized for that workspace."})
                note_auth_failure()
                return
            # Strictly enforce notification-reply key isolation.
            if entry.notification_device is not None:
                if service != "notification-reply":
                    send_control({"mux": "error", "ch": ch, "code": "unauthorized",
                                  "message": "This key is only authorized to fetch notification replies."})
                    note_auth_failure()
                    return
            elif service == "notification-reply":
                send_control({"mux": "error", "ch": ch, "code": "unauthorized",
                              "message": "A dedicated notification-reply device key is required."})
                note_auth_failure()
                return
            if not verify_mux_signature(pub_key, challenge, ch, workspace, signature, service=service):
                send_control({"mux": "error", "ch": ch, "code": "unauthorized",
                              "message": "Channel challenge signature verification failed."})
                note_auth_failure()
                return
            authenticated = True
            auth_event.set()

            ch_prefix = b'{"mux":"data","ch":' + json.dumps(ch, separators=(",", ":")).encode("utf-8") + b',"msg":'
            ready = asyncio.Event()
            started = False

            async def ch_read_line():
                return await queue.get()

            def _reject_nan_constant(_token: str):
                raise ValueError("Non-finite JSON constant")

            def ch_write_line(line: bytes):
                body = line.rstrip(b"\r\n")
                if not body:
                    return
                try:
                    parsed_msg = json.loads(body.decode("utf-8"), parse_constant=_reject_nan_constant)
                    encoded_msg = json.dumps(parsed_msg, separators=(",", ":"), allow_nan=False).encode("utf-8")
                except (UnicodeDecodeError, ValueError, TypeError):
                    return
                send_raw(ch_prefix + encoded_msg + b"}\n")

            def ch_on_ready():
                nonlocal started
                started = True
                ready.set()

            if service == "acp":
                try:
                    parsed = parser.parse_args(list(entry.cli_args))
                    command = parsed.command[1:] if parsed.command[:1] == ["--"] else parsed.command
                    kwargs = ssh_acp.resolve_channel_kwargs(parsed, command)
                    kwargs["owner_key"] = hashlib.sha256(pub_key.encode("utf-8")).hexdigest()[:32]
                    if entry.python_executable and os.path.isabs(entry.python_executable):
                        kwargs["python_executable"] = entry.python_executable
                    if daemon_socket is not None and not parsed.no_daemon:
                        kwargs["daemon_socket"] = daemon_socket
                except (SystemExit, ValueError, OSError):
                    send_control({"mux": "error", "ch": ch, "code": "invalid_configuration",
                                  "message": "This profile pairing configuration is unavailable."})
                    return

                async def run_channel():
                    try:
                        await ssh_acp.serve_channel(
                            ch_read_line,
                            ch_write_line,
                            on_ready=ch_on_ready,
                            drain_outbound=wait_outbound_ready,
                            **kwargs,
                        )
                    except asyncio.CancelledError:
                        raise
                    except (OSError, ValueError, json.JSONDecodeError):
                        pass
                    finally:
                        ready.set()
                        record = channels.pop(ch, None)
                        if not closing and record is not None and not record.closed_by_client:
                            send_control({"mux": "closed", "ch": ch})
            elif service in ("attention", "notification-reply"):
                try:
                    parsed = parser.parse_args(list(entry.cli_args))
                    attention_socket = parsed.attention_socket
                    if attention_socket is not None and not attention_socket.is_absolute():
                        raise ValueError("An absolute notification relay socket path is required.")
                    attention_scope = None
                    if parsed.attention_profile is not None:
                        from ssh_pairing_files import PROFILE
                        if attention_socket is None or not PROFILE.fullmatch(parsed.attention_profile):
                            raise ValueError("A Hermes profile and private relay socket are required for scoped alerts.")
                        attention_scope = {"profile": parsed.attention_profile, "workspace": parsed.workspace}
                    if service == "notification-reply":
                        import uuid
                        if attention_socket is None or not entry.notification_device:
                            raise ValueError("Missing notification socket or device.")
                        uuid.UUID(entry.notification_device)
                except (SystemExit, ValueError, OSError):
                    send_control({"mux": "error", "ch": ch, "code": "invalid_configuration",
                                  "message": "Attention service configuration is unavailable."})
                    return

                async def run_channel():
                    try:
                        ch_on_ready()
                        if attention_socket is None:
                            ch_write_line(b'{"ok":false}\n')
                            return
                        from hermes_attention import serve_channel as serve_attention_channel
                        await serve_attention_channel(
                            ch_read_line,
                            ch_write_line,
                            attention_socket,
                            attention_scope,
                            device=entry.notification_device if service == "notification-reply" else None,
                            authorized_keys_path=authorized_keys_path,
                        )
                    except asyncio.CancelledError:
                        raise
                    except (OSError, ValueError, json.JSONDecodeError):
                        pass
                    finally:
                        ready.set()
                        record = channels.pop(ch, None)
                        if not closing and record is not None and not record.closed_by_client:
                            send_control({"mux": "closed", "ch": ch})
            else:
                if service == "terminal":
                    try:
                        parsed = parser.parse_args(list(entry.cli_args))
                    except (SystemExit, ValueError, OSError):
                        send_control({"mux": "error", "ch": ch, "code": "invalid_configuration",
                                      "message": "Terminal service configuration is unavailable."})
                        return
                    if not ssh_acp.terminal_authorized(parsed):
                        send_control({"mux": "error", "ch": ch, "code": "unauthorized",
                                      "message": "This device key is not authorized for interactive terminal access."})
                        return
                ssh_command = SUBPROCESS_SERVICE_COMMANDS[service]

                async def run_channel():
                    try:
                        await run_subprocess_service(entry, ssh_command, ch_read_line, ch_write_line, ch_on_ready)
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
            if started:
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

    async def handle_discover(frame: dict):
        nonlocal authenticated
        req_id = frame.get("id")
        raw_keys = frame.get("keys")
        try:
            await crypto_warm
            if not isinstance(raw_keys, list) or not (1 <= len(raw_keys) <= MAX_DISCOVER_KEYS):
                send_control({"mux": "error", "id": req_id, "code": "invalid_request",
                              "message": "Provide between 1 and 32 signed device keys to discover."})
                note_auth_failure()
                return
            matched_entries: list[AuthorizedMuxEntry] = []
            seen_keys: set[str] = set()
            for item in raw_keys:
                if not isinstance(item, dict):
                    note_auth_failure()
                    if abort_event.is_set():
                        return
                    continue
                pub_key = item.get("publicKey")
                signature = item.get("signature")
                if not isinstance(pub_key, str) or not isinstance(signature, str):
                    note_auth_failure()
                    if abort_event.is_set():
                        return
                    continue
                if pub_key in seen_keys:
                    continue
                seen_keys.add(pub_key)
                # Look up authorized keys BEFORE running Ed25519 signature verification to prevent CPU DoS.
                entry = keys_cache.lookup(pub_key)
                if entry is None or entry.notification_device is not None:
                    continue
                verified = await asyncio.to_thread(verify_discover_signature, pub_key, challenge, signature)
                if not verified:
                    note_auth_failure()
                    if abort_event.is_set():
                        return
                    continue
                matched_entries.append(entry)
            if not matched_entries:
                note_auth_failure()
                if not closing and not abort_event.is_set():
                    reply = {"mux": "discovered", "id": req_id, "profiles": []}
                    if valid_ws_url is not None:
                        reply["wsMuxUrl"] = valid_ws_url
                    send_control(reply)
                return
            authenticated = True
            auth_event.set()
            discovered_profiles = []
            for entry in matched_entries:
                resolved = await resolve_discovered_profile(
                    entry,
                    parser,
                    daemon_socket=daemon_socket,
                    profile_meta=profile_meta,
                )
                if resolved is not None:
                    discovered_profiles.append(resolved)
            if not closing:
                reply = {"mux": "discovered", "id": req_id, "profiles": discovered_profiles}
                if valid_ws_url is not None:
                    reply["wsMuxUrl"] = valid_ws_url
                send_control(reply)
        except asyncio.CancelledError:
            raise
        except Exception:
            if not closing:
                send_control({"mux": "error", "id": req_id, "code": "discover_failed",
                              "message": "Could not inspect authorized profiles on this host."})

    crypto_warm = None
    auth_watchdog = None
    valid_ws_url = validate_ws_mux_url(ws_mux_url)
    try:
        hello_payload = {
            "mux": "hello",
            "version": MUX_VERSION,
            "challenge": challenge,
            "pipelining": True,
            "discover": True,
            "services": sorted(SUPPORTED_MUX_SERVICES),
        }
        if valid_ws_url is not None:
            hello_payload["wsMuxUrl"] = valid_ws_url
        send_control(hello_payload)
        # Warm Ed25519 verification imports concurrently while `hello` is in flight over the network.
        crypto_warm = asyncio.create_task(asyncio.to_thread(_load_crypto))
        if require_auth_timeout is not None:
            async def _watch_auth():
                try:
                    await asyncio.wait_for(auth_event.wait(), timeout=require_auth_timeout)
                except TimeoutError:
                    trigger_abort("auth_timeout")
            auth_watchdog = asyncio.create_task(_watch_auth())
        while not abort_event.is_set():
            read_task = asyncio.create_task(reader.readline())
            abort_wait = asyncio.create_task(abort_event.wait())
            done, pending = await asyncio.wait(
                {read_task, abort_wait}, return_when=asyncio.FIRST_COMPLETED
            )
            for task in pending:
                task.cancel()
                with suppress(asyncio.CancelledError, Exception):
                    await task
            if abort_event.is_set() or read_task not in done:
                break
            line = read_task.result()
            if not line:
                break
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
                if authenticated:
                    send_control({"mux": "pong", "id": frame.get("id")})
            elif op == "discover":
                if len(discover_tasks) >= MAX_CONCURRENT_DISCOVER:
                    send_control({
                        "mux": "error",
                        "id": frame.get("id"),
                        "code": "too_many_requests",
                        "message": "Too many concurrent discover requests.",
                    })
                    if not authenticated:
                        note_auth_failure()
                    continue
                disc_task = asyncio.create_task(handle_discover(frame))
                discover_tasks.add(disc_task)
                open_tasks.add(disc_task)
                disc_task.add_done_callback(discover_tasks.discard)
                disc_task.add_done_callback(open_tasks.discard)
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
                            try:
                                target_queue.put_nowait(encoded)
                            except asyncio.QueueFull:
                                if record is not None:
                                    channels.pop(ch, None)
                                    record.closed_by_client = True
                                    record.task.cancel()

                                    async def _drain_cancelled(task):
                                        with suppress(asyncio.CancelledError, Exception):
                                            await task

                                    cleanup = asyncio.create_task(_drain_cancelled(record.task))
                                    open_tasks.add(cleanup)
                                    cleanup.add_done_callback(open_tasks.discard)
                                else:
                                    pending_queues.pop(ch, None)
                                    pending_task = pending_open_tasks.pop(ch, None)
                                    if pending_task is not None:
                                        pending_task.cancel()
                                send_control({
                                    "mux": "error",
                                    "ch": ch,
                                    "code": "channel_overflow",
                                    "message": "Channel inbound queue overflowed; closing stalled channel.",
                                })
                                send_control({"mux": "closed", "ch": ch})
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
        if auth_watchdog is not None:
            auth_watchdog.cancel()
            with suppress(asyncio.CancelledError, Exception):
                await auth_watchdog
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


class _WebSocketLineReader:
    def __init__(self, queue: asyncio.Queue[bytes]):
        self._queue = queue

    async def readline(self) -> bytes:
        return await self._queue.get()


async def serve_mux_websocket(
    websocket,
    authorized_keys_path: Path,
    *,
    daemon_socket=None,
    profile_meta: dict | None = None,
    ws_mux_url: str | None = None,
    require_auth_timeout: float = DEFAULT_WS_AUTH_TIMEOUT_SECONDS,
    max_auth_failures: int = DEFAULT_WS_MAX_AUTH_FAILURES,
    outbound_queue_maxsize: int = DEFAULT_WS_OUTBOUND_QUEUE_MAXSIZE,
    outbound_drain_timeout: float = DEFAULT_WS_OUTBOUND_DRAIN_TIMEOUT_SECONDS,
):
    """Bridge one WebSocket connection into `serve_mux` using Ed25519 per-channel auth."""
    in_queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=256)
    out_queue: asyncio.Queue[bytes | None] = asyncio.Queue(maxsize=max(1, int(outbound_queue_maxsize)))
    outbound_space = asyncio.Event()
    outbound_space.set()
    reader = _WebSocketLineReader(in_queue)
    abort_reason: list[str] = []

    def wake_reader_eof():
        while True:
            try:
                in_queue.put_nowait(b"")
                return
            except asyncio.QueueFull:
                with suppress(asyncio.QueueEmpty):
                    in_queue.get_nowait()

    def on_abort(reason: str):
        if not abort_reason or abort_reason[-1] != reason:
            abort_reason.append(reason)
        outbound_space.set()
        wake_reader_eof()

    async def drain_outbound():
        """Apply bounded async backpressure while the WebSocket drains long replay bursts.

        Healthy slow links pace upstream reads smoothly with zero dropped frames; truly
        wedged/suspended sockets that stop draining past `outbound_drain_timeout` still
        abort promptly with code 1008 so clients reconnect cleanly.
        """
        while out_queue.full() and not abort_reason:
            outbound_space.clear()
            if not out_queue.full() or abort_reason:
                break
            try:
                await asyncio.wait_for(outbound_space.wait(), timeout=outbound_drain_timeout)
            except TimeoutError:
                on_abort("outbound_overflow")
                raise ConnectionError("WebSocket outbound queue stalled.")
        if abort_reason:
            raise ConnectionError("WebSocket connection aborted.")

    def enqueue_outbound(payload: bytes):
        if abort_reason:
            return
        frame = payload.rstrip(b"\r\n")
        if not frame:
            return
        try:
            out_queue.put_nowait(frame)
            if out_queue.full():
                outbound_space.clear()
        except asyncio.QueueFull:
            # Never silently drop frames while keeping the socket alive for pings;
            # abort immediately so the client reconnects and reconciles cleanly.
            on_abort("outbound_overflow")

    async def pump_inbound():
        try:
            async for message in websocket:
                raw = message.encode("utf-8") if isinstance(message, str) else bytes(message)
                if len(raw) > MAX_MUX_FRAME or b"\n" in raw:
                    break
                await in_queue.put(raw + b"\n")
        except Exception:
            pass
        finally:
            wake_reader_eof()

    async def pump_outbound():
        try:
            while True:
                item = await out_queue.get()
                if not out_queue.full():
                    outbound_space.set()
                if item is None:
                    break
                await websocket.send(item.decode("utf-8"))
        except asyncio.CancelledError:
            raise
        except Exception:
            on_abort("outbound_error")
        finally:
            outbound_space.set()

    inbound_task = asyncio.create_task(pump_inbound())
    outbound_task = asyncio.create_task(pump_outbound())
    try:
        await serve_mux(
            authorized_keys_path,
            daemon_socket=daemon_socket,
            profile_meta=profile_meta,
            reader=reader,
            ws_mux_url=ws_mux_url,
            require_auth_timeout=require_auth_timeout,
            max_auth_failures=max_auth_failures,
            send_frame=enqueue_outbound,
            drain_outbound=drain_outbound,
            on_abort=on_abort,
        )
    finally:
        inbound_task.cancel()
        with suppress(asyncio.CancelledError, Exception):
            await inbound_task
        if abort_reason:
            outbound_task.cancel()
            with suppress(asyncio.CancelledError, Exception):
                await outbound_task
        else:
            with suppress(asyncio.QueueFull):
                out_queue.put_nowait(None)
            try:
                await asyncio.wait_for(outbound_task, timeout=1.0)
            except (TimeoutError, asyncio.CancelledError, Exception):
                outbound_task.cancel()
                with suppress(asyncio.CancelledError, Exception):
                    await outbound_task
        code = 1008 if abort_reason else 1000
        with suppress(Exception):
            await websocket.close(code=code)
