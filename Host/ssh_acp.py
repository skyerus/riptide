import argparse
import asyncio
import base64
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import socket
import stat
import sys
import tempfile

PROFILE_UPDATE = "_riptide/agent/profile"
USAGE_READ = "_riptide/usage/read"
JOBS_LIST = "_riptide/jobs/list"
JOBS_MUTATE = "_riptide/jobs/mutate"
JOBS_CHANGED = "_riptide/jobs/changed"
PURCHASE_READ = "_riptide/purchase/read"
PURCHASE_DECIDE = "_riptide/purchase/decide"
SIGNET_OAUTH_STATUS = "_riptide/signet/status"
SIGNET_OAUTH_START = "_riptide/signet/oauth/start"
SIGNET_OAUTH_COMPLETE = "_riptide/signet/oauth/complete"
SIGNET_OVERVIEW = "_riptide/signet/overview"
SIGNET_OAUTH_CLIENT_SAVE = "_riptide/signet/oauth/client/save"
SIGNET_CONNECT = "_riptide/signet/connect"
SIGNET_DISCONNECT = "_riptide/signet/disconnect"
SIGNET_AGENT_GRANTS = "_riptide/signet/agent/grants"
SIGNET_AGENT_CREATE = "_riptide/signet/agent/create"
SIGNET_JUDGE_UPDATE = "_riptide/signet/judge/update"
SIGNET_JUDGE_TEST = "_riptide/signet/judge/test"
SIGNET_ESCALATION_RESOLVE = "_riptide/signet/escalation/resolve"
SIGNET_CRON_MANDATE_UPSERT = "_riptide/signet/cron-mandate/upsert"
SIGNET_CRON_MANDATE_DELETE = "_riptide/signet/cron-mandate/delete"
SIGNET_OWNER_KEY_ENROLL = "_riptide/signet/owner-key/enroll"
SIGNET_OWNER_KEY_STATUS = "_riptide/signet/owner-key/status"
SIGNET_METHODS = frozenset({
    SIGNET_OAUTH_STATUS, SIGNET_OAUTH_START, SIGNET_OAUTH_COMPLETE,
    SIGNET_OVERVIEW, SIGNET_OAUTH_CLIENT_SAVE, SIGNET_CONNECT, SIGNET_DISCONNECT,
    SIGNET_AGENT_GRANTS, SIGNET_AGENT_CREATE, SIGNET_JUDGE_UPDATE, SIGNET_JUDGE_TEST,
    SIGNET_ESCALATION_RESOLVE, SIGNET_CRON_MANDATE_UPSERT, SIGNET_CRON_MANDATE_DELETE,
    SIGNET_OWNER_KEY_ENROLL, SIGNET_OWNER_KEY_STATUS,
})

MAX_FRAME = 2 * 1024 * 1024
MAX_ATTACHMENT_BYTES = 1024 * 1024
PRIVATE_FILE_LIMIT = 100 * 1024 * 1024
PRIVATE_FILE_CHUNK = 512 * 1024
PRIVATE_FILE_GREETING = {"version": 1, "streaming": {"chunkBytes": PRIVATE_FILE_CHUNK, "byteLimit": PRIVATE_FILE_LIMIT}}
STAGE_ATTACHMENTS = "riptide/stageAttachments"
FAST_RESUME = "_riptide/session/resume"
RECENT_HISTORY = "_riptide/session/recent"
READ_IMAGE = "_riptide/image/read"
READ_MEDIA = "_riptide/media/read"
SESSION_OPENINGS = ("session/new", "session/load", FAST_RESUME)
REQUESTS = {
    "initialize": {"protocolVersion", "clientCapabilities", "clientInfo"},
    "session/list": {"cursor", "cwd"},
    "session/new": {"cwd", "mcpServers"},
    "session/load": {"sessionId", "cwd", "mcpServers"},
    FAST_RESUME: {"sessionId", "cwd", "mcpServers", "checkpoint"},
    RECENT_HISTORY: {"sessionId", "cwd"},
    READ_IMAGE: {"sessionId", "imageId", "offset"},
    "session/prompt": {"sessionId", "prompt"},
    "_riptide/session/steer": {"sessionId", "text", "prompt", "admissionId"},
    "session/cancel": {"sessionId"},
    "session/set_config_option": {"sessionId", "configId", "type", "value"},
    USAGE_READ: {"sessionId", "runtime"},
    JOBS_LIST: set(),
    JOBS_MUTATE: {"jobId", "action"},
    PURCHASE_READ: {"mandateId"},
    PURCHASE_DECIDE: {
        "mandateId", "decision", "mandateSha256", "signatureBase64",
        "publicKeyBase64", "deviceId", "authMethod", "note",
    },
    SIGNET_OAUTH_STATUS: set(),
    SIGNET_OAUTH_START: {"integrationId", "instanceId", "label", "scopes", "redirectUri", "grantAgentId", "oauthClientKey"},
    SIGNET_OAUTH_COMPLETE: {"state", "code", "grantAgentId"},
    SIGNET_OVERVIEW: set(),
    SIGNET_OAUTH_CLIENT_SAVE: {"integrationId", "clientId", "clientSecret"},
    SIGNET_CONNECT: {"integrationId", "instanceId", "label", "authType", "token", "url", "transport", "grantAgentId"},
    SIGNET_DISCONNECT: {"upstreamId", "deleteAccount"},
    SIGNET_AGENT_GRANTS: {"agentId", "grants", "ownerChallengeId", "ownerSignatureHex"},
    SIGNET_AGENT_CREATE: {"id", "name", "description", "grants", "escalationMode", "ownerChallengeId", "ownerSignatureHex"},
    SIGNET_JUDGE_UPDATE: {"provider", "model", "baseUrl", "timeoutSeconds"},
    SIGNET_JUDGE_TEST: set(),
    SIGNET_ESCALATION_RESOLVE: {"escalationId", "approve", "note"},
    SIGNET_CRON_MANDATE_UPSERT: {
        "agentId", "jobId", "name", "instruction", "allowedTools",
        "maxWritesPerRun", "expiresAt", "enabled",
        "ownerChallengeId", "ownerSignatureHex",
    },
    SIGNET_CRON_MANDATE_DELETE: {"mandateId", "ownerChallengeId", "ownerSignatureHex"},
    SIGNET_OWNER_KEY_ENROLL: {"pubkeyHex", "label", "keyType", "publicBaseUrl"},
    SIGNET_OWNER_KEY_STATUS: {"requestId"},
}
HOST_HANDLED_METHODS = frozenset({
    USAGE_READ,
    JOBS_LIST,
    JOBS_MUTATE,
    PURCHASE_READ,
    PURCHASE_DECIDE,
    *SIGNET_METHODS,
})
BOOLEAN_CONFIG_CAPABILITY = {"configOptions": {"boolean": {}}}
CHAT_SETTING_CATEGORIES = {"model", "model_config", "speed", "thought_level", "service_tier"}
SENDER_METADATA_KEY = "riptide.app/sender"
HUMAN_ORIGIN_GRANT_KEY = "riptide.app/humanOriginGrant"
HUMAN_ORIGIN_CONTROL_VERB = "riptide-human-origin"
SENDER_PREFIX = "[Riptide sender: "
SENDER_SUFFIX = "]"
SENDER_MAX_LENGTH = 64
_FORBIDDEN_SENDER_CHARS = frozenset('[]"`\\$')


def _canonical_content_digest(text, image_digests=()):
    h = hashlib.sha256()
    h.update(b"riptide-human-content-v1\x00")
    encoded = (text or "").encode("utf-8")
    h.update(len(encoded).to_bytes(8, "big") + encoded)
    h.update(len(image_digests).to_bytes(4, "big"))
    for img_hex in image_digests:
        b = str(img_hex).encode("ascii")
        h.update(len(b).to_bytes(4, "big") + b)
    return h.hexdigest()


def _packet_content_digest(packet):
    method = packet.get("method")
    params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
    if method == "session/prompt":
        blocks = params.get("prompt")
    elif method == "_riptide/session/steer" and isinstance(params.get("prompt"), list):
        blocks = params.get("prompt")
    elif method == "_riptide/session/steer" and isinstance(params.get("text"), str):
        return _canonical_content_digest(params["text"])
    else:
        return ""
    if not isinstance(blocks, list):
        return ""
    text_parts = []
    img_digests = []
    for block in blocks:
        if not isinstance(block, dict):
            continue
        btype = block.get("type")
        if btype == "text":
            txt = block.get("text")
            if isinstance(txt, str) and txt:
                text_parts.append(txt)
        elif btype == "image":
            raw_b64 = block.get("data")
            if isinstance(raw_b64, str) and raw_b64:
                try:
                    raw_bytes = base64.b64decode(raw_b64, validate=True)
                except ValueError:
                    return ""
                img_digests.append(hashlib.sha256(raw_bytes).hexdigest())
    return _canonical_content_digest("\n".join(text_parts), img_digests)


def _resolve_profile_home(workspace, hermes_screen_home=None):
    if hermes_screen_home:
        return Path(hermes_screen_home).expanduser().resolve(strict=False)
    ws = Path(workspace).expanduser().resolve(strict=False)
    if ws.name == "workspace" and ws.parent.parent.name == "profiles":
        return ws.parent
    return ws


def _candidate_gateway_sockets(profile_home):
    candidates = [profile_home / "gateway.sock"]
    pointer = profile_home / "gateway.sock.path"
    try:
        if pointer.is_file():
            target = pointer.read_text(encoding="utf-8-sig").strip()
            if target:
                candidates.append(Path(target))
    except OSError:
        pass
    if profile_home.parent.name == "profiles":
        root_home = profile_home.parent.parent
        candidates.append(root_home / "gateway.sock")
        root_pointer = root_home / "gateway.sock.path"
        try:
            if root_pointer.is_file():
                target = root_pointer.read_text(encoding="utf-8-sig").strip()
                if target:
                    candidates.append(Path(target))
        except OSError:
            pass
    seen = set()
    out = []
    for path in candidates:
        key = str(path)
        if key not in seen:
            seen.add(key)
            out.append(path)
    return out


def mint_human_origin_grant(workspace, sender, action, *, session_id=None, content_sha256="",
                            hermes_screen_home=None, timeout=1.0):
    """Mint a single-use human-origin grant from the owning Hermes gateway's 0600 control socket."""
    name = validate_sender(sender)
    if not name or action not in ("create", "prompt", "steer"):
        return None
    if action != "create" and (not isinstance(session_id, str) or not session_id or not content_sha256):
        return None
    profile_home = _resolve_profile_home(workspace, hermes_screen_home)
    params = {
        "profile_id": str(profile_home),
        "principal": name,
        "action": action,
    }
    if action != "create":
        params["session_id"] = session_id
        params["content_sha256"] = content_sha256
    req_line = (json.dumps({"protocol": 1, "verb": HUMAN_ORIGIN_CONTROL_VERB, "params": params},
                           separators=(",", ":")) + "\n").encode("utf-8")
    for sock_path in _candidate_gateway_sockets(profile_home):
        try:
            info = sock_path.stat()
            if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.geteuid() or (info.st_mode & 0o077):
                continue
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(timeout)
                sock.connect(str(sock_path))
                sock.sendall(req_line)
                buf = bytearray()
                while len(buf) < 16384:
                    chunk = sock.recv(4096)
                    if not chunk:
                        break
                    buf.extend(chunk)
                    if b"\n" in chunk:
                        break
            line = bytes(buf).split(b"\n", 1)[0]
            if not line:
                continue
            resp = json.loads(line.decode("utf-8"))
            if isinstance(resp, dict) and resp.get("ok") is True:
                result = resp.get("result")
                grant = result.get("grant") if isinstance(result, dict) else None
                if isinstance(grant, str) and grant:
                    return grant
        except (OSError, ValueError, TimeoutError):
            continue
    return None


def attach_human_origin_grant(packet, grant):
    if not grant or not isinstance(packet, dict):
        return packet
    params = packet.get("params")
    if not isinstance(params, dict):
        return packet
    existing_meta = params.get("_meta")
    meta = dict(existing_meta) if isinstance(existing_meta, dict) else {}
    meta[HUMAN_ORIGIN_GRANT_KEY] = grant
    return {**packet, "params": {**params, "_meta": meta}}


def validate_sender(value):
    if value is None:
        return None
    if not isinstance(value, str):
        raise ValueError("Invalid sender name.")
    name = value.strip()
    if not (1 <= len(name) <= SENDER_MAX_LENGTH):
        raise ValueError("Sender name must be 1 to 64 characters.")
    if any(ord(ch) < 0x20 or ord(ch) == 0x7f or ch in _FORBIDDEN_SENDER_CHARS for ch in name):
        raise ValueError("Sender name contains unsupported characters.")
    return name


DEFAULT_OWNER_PRINCIPAL = "owner"


def human_origin_principal(sender):
    """Return the verified human-origin principal for an authenticated SSH/WSS channel.

    Multi-human pairings with ``--sender`` keep their restricted sender principal; single-owner
    pairings without ``--sender`` receive the unambiguous ``DEFAULT_OWNER_PRINCIPAL`` while
    keeping display-prefix stamping conditional on ``sender is not None``.
    """
    if sender is not None:
        return validate_sender(sender)
    return DEFAULT_OWNER_PRINCIPAL


def format_sender_header(sender):
    name = validate_sender(sender)
    if name is None:
        raise ValueError("A sender name is required.")
    return f"{SENDER_PREFIX}{name}{SENDER_SUFFIX}"


def stamp_sender_text(text, sender):
    header = format_sender_header(sender)
    if not text:
        return header
    return f"{header}\n{text}"


def stamp_sender_packet(packet, sender):
    name = validate_sender(sender)
    if not name or not isinstance(packet, dict):
        return packet
    method = packet.get("method")
    params = packet.get("params")
    if not isinstance(params, dict):
        return packet
    if method == "session/prompt":
        blocks = params.get("prompt")
        if isinstance(blocks, list) and blocks:
            stamped_blocks = list(blocks)
            first = stamped_blocks[0]
            if isinstance(first, dict) and first.get("type") == "text" and isinstance(first.get("text"), str):
                stamped_blocks[0] = {**first, "text": stamp_sender_text(first["text"], name)}
            else:
                stamped_blocks.insert(0, {"type": "text", "text": format_sender_header(name)})
            return {**packet, "params": {**params, "prompt": stamped_blocks}}
    elif method == "_riptide/session/steer":
        blocks = params.get("prompt")
        if isinstance(blocks, list) and blocks:
            stamped_blocks = list(blocks)
            first = stamped_blocks[0]
            if isinstance(first, dict) and first.get("type") == "text" and isinstance(first.get("text"), str):
                stamped_blocks[0] = {**first, "text": stamp_sender_text(first["text"], name)}
            else:
                stamped_blocks.insert(0, {"type": "text", "text": format_sender_header(name)})
            return {**packet, "params": {**params, "prompt": stamped_blocks}}
        text = params.get("text")
        if isinstance(text, str):
            return {**packet, "params": {**params, "text": stamp_sender_text(text, name)}}
    return packet


def rpc_id(value):
    return type(value) in (int, str)


def advertise_host_capabilities(packet, *, dictation_enabled=False, antigravity_dictation_enabled=False,
                                antigravity_call_enabled=False, usage_enabled=False, jobs_enabled=False,
                                purchase_enabled=False, signet_oauth_enabled=False, demo_media_enabled=False,
                                sender=None):
    result = packet.get("result")
    if not isinstance(result, dict) or result.get("protocolVersion") != 1:
        return
    capabilities = result.get("agentCapabilities")
    if not isinstance(capabilities, dict):
        capabilities = result["agentCapabilities"] = {}
    metadata = capabilities.get("_meta")
    if not isinstance(metadata, dict):
        metadata = capabilities["_meta"] = {}
    metadata["riptide.app/attachments"] = 1
    for key, enabled in (("riptide.app/dictation", dictation_enabled),
                         ("riptide.app/antigravity-dictation", antigravity_dictation_enabled),
                         ("riptide.app/antigravity-call", antigravity_call_enabled),
                         ("riptide.app/jobs", jobs_enabled),
                         ("riptide.app/purchase-approval", purchase_enabled),
                         ("riptide.app/signet-oauth", signet_oauth_enabled),
                         ("riptide.app/demo-media", demo_media_enabled)):
        if enabled:
            metadata[key] = 1
        else:
            metadata.pop(key, None)
    if usage_enabled:
        metadata["riptide.app/usage"] = 1
    sender_name = validate_sender(sender)
    if sender_name is not None:
        metadata[SENDER_METADATA_KEY] = sender_name
    else:
        metadata.pop(SENDER_METADATA_KEY, None)
    return True


def antigravity_gateway(path, home, command):
    from hermes_ssh_talk import TalkError, gateway_config, gateway_home

    if path is None:
        return None
    try:
        gateway = gateway_config(path)
        if gateway is not None:
            return gateway, gateway_home(gateway, home, command)
    except (OSError, ValueError, TalkError):
        pass
    return None


def antigravity_audio_capabilities(route):
    if route is None:
        return False, False
    from antigravity_call_media import available as call_audio_available
    from antigravity_dictation import AGY, audio_tools_available

    dictation = audio_tools_available()
    if not os.access(AGY, os.X_OK) or not call_audio_available():
        return dictation, False
    import subprocess
    try:
        gateway, _ = route
        libraries = subprocess.run([str(gateway["python"]), "-IB", "-c",
                                    "from importlib.util import find_spec; raise SystemExit(not (find_spec('aiortc') and find_spec('av')))"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
        return dictation, libraries.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return dictation, False


def stage_attachments(packet):
    response = {"jsonrpc": "2.0", "id": packet.get("id")}
    try:
        if set(packet) != {"jsonrpc", "id", "method", "params"} or not rpc_id(response["id"]):
            raise ValueError
        params = packet["params"]
        if not isinstance(params, dict) or set(params) != {"files"}:
            raise ValueError
        files = params["files"]
        if not isinstance(files, list) or not 1 <= len(files) <= 4:
            raise ValueError
        response["result"] = {"paths": store_files(files, prefix="riptide-attachments-")}
    except (ValueError, OSError):
        response["error"] = {"code": -32602, "message": "The host couldn’t stage these attachments (1 MB total)."}
    return response


def store_files(files, *, prefix):
    decoded = []
    total = 0
    for item in files:
        if not isinstance(item, dict) or set(item) != {"name", "dataBase64"}:
            raise ValueError
        name, encoded = item["name"], item["dataBase64"]
        if not valid_filename(name) or not isinstance(encoded, str):
            raise ValueError
        data = base64.b64decode(encoded, validate=True)
        total += len(data)
        if total > MAX_ATTACHMENT_BYTES:
            raise ValueError
        decoded.append((name, data))
    # A private random directory keeps files owner-only and avoids overwrites.
    directory = Path(tempfile.mkdtemp(prefix=prefix))
    try:
        paths = []
        for index, (name, data) in enumerate(decoded, start=1):
            path = directory / f"{index}-{name}"
            with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as file:
                file.write(data)
            paths.append(str(path))
        return paths
    except (ValueError, OSError):
        shutil.rmtree(directory, ignore_errors=True)
        raise


def valid_filename(name):
    return (isinstance(name, str) and name not in (".", "..")
            and re.fullmatch(r"[A-Za-z0-9._-]{1,120}", name) is not None)


async def private_file_frame(source):
    line = await asyncio.wait_for(source.readline(), 60)
    if not line:
        return None
    if not line.endswith(b"\n"):
        raise ValueError
    frame = json.loads(line)
    if not isinstance(frame, dict):
        raise ValueError
    return frame


async def receive_file_chunks(source, header):
    filename, size = header["name"], header["size"]
    if not valid_filename(filename) or type(size) is not int or not 0 <= size <= PRIVATE_FILE_LIMIT:
        raise ValueError
    directory = Path(tempfile.mkdtemp(prefix="riptide-private-file-"))
    partial = directory / ".partial"
    received = 0
    completed = False
    try:
        with os.fdopen(os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as file:
            print('{"received":0}', flush=True)
            while received < size:
                chunk = await private_file_frame(source)
                if chunk is None or set(chunk) != {"dataBase64"} or not isinstance(chunk["dataBase64"], str):
                    raise ValueError
                data = base64.b64decode(chunk["dataBase64"], validate=True)
                if not 0 < len(data) <= min(PRIVATE_FILE_CHUNK, size - received):
                    raise ValueError
                file.write(data)
                received += len(data)
                print(json.dumps({"received": received}), flush=True)
            finish = await private_file_frame(source)
            if finish is None or set(finish) != {"complete"} or finish["complete"] is not True:
                raise ValueError
        path = directory / f"1-{filename}"
        partial.rename(path)
        completed = True
        return str(path)
    finally:
        if not completed:
            shutil.rmtree(directory, ignore_errors=True)


async def receive_private_file():
    loop = asyncio.get_running_loop()
    source = asyncio.StreamReader(limit=MAX_FRAME - 1)
    stdin, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(source), sys.stdin.buffer)
    # The client waits for this handshake before sending any file bytes.
    try:
        print(json.dumps(PRIVATE_FILE_GREETING), flush=True)
        try:
            header = await private_file_frame(source)
            if header is None:
                return
            if set(header) == {"name", "size"}:
                path = await receive_file_chunks(source, header)
            else:
                path, = store_files([header], prefix="riptide-private-file-")
        except (ValueError, OSError, asyncio.TimeoutError):
            print('{"error":"uploadRejected"}', flush=True)
            return
        try:
            print(json.dumps({"path": path}), flush=True)
        except OSError:
            shutil.rmtree(Path(path).parent, ignore_errors=True)
            raise
    finally:
        stdin.close()


def prompt_block(block):
    if not isinstance(block, dict):
        return False
    if block.get("type") == "text":
        return set(block) == {"type", "text"} and isinstance(block["text"], str)
    if (block.get("type") != "image" or set(block) != {"type", "mimeType", "data"}
            or not isinstance(block["data"], str)):
        return False
    if block["mimeType"] not in ("image/jpeg", "image/png"):
        return False
    try:
        data = base64.b64decode(block["data"], validate=True)
    except ValueError:
        return False
    signature = b"\xff\xd8\xff" if block["mimeType"] == "image/jpeg" else b"\x89PNG\r\n\x1a\n"
    return len(data) <= MAX_ATTACHMENT_BYTES and data.startswith(signature)


def advertised_settings(options):
    settings = {}
    for option in options[:64]:
        if not isinstance(option, dict) or not isinstance(option.get("id"), str):
            continue
        option_id = option["id"]
        category = option.get("category")
        if not (isinstance(category, str) and (category in CHAT_SETTING_CATEGORIES
                or category == "other" and option_id in {"service_tier", "execution_runtime"})):
            continue
        if category == "speed" and option.get("type") == "boolean":
            settings[option_id] = (bool, (False, True))
        elif option.get("type") == "select" and isinstance(option.get("options"), list):
            choices = set()
            for entry in option["options"]:
                if not isinstance(entry, dict):
                    continue
                group = entry.get("options", [entry])
                if isinstance(group, list):
                    choices.update(item["value"] for item in group
                                   if isinstance(item, dict) and isinstance(item.get("value"), str))
            settings[option_id] = (str, choices)
    return settings


def _opt_str(params, *keys, allow_none=False):
    for key in keys:
        if key not in params:
            continue
        value = params[key]
        if value is None and allow_none:
            continue
        if not isinstance(value, str):
            return False
    return True


def _req_nonempty_str(params, *keys):
    return all(isinstance(params.get(key), str) and bool(params[key].strip()) for key in keys)


def _valid_signet_params(method, params):
    if method in (SIGNET_OAUTH_STATUS, SIGNET_OVERVIEW, SIGNET_JUDGE_TEST):
        return params == {}
    if method == SIGNET_OAUTH_START:
        return (
            _req_nonempty_str(params, "integrationId")
            and _opt_str(params, "instanceId", "label", "scopes", "redirectUri", "grantAgentId", "oauthClientKey", allow_none=True)
        )
    if method == SIGNET_OAUTH_COMPLETE:
        return _req_nonempty_str(params, "state", "code") and _opt_str(params, "grantAgentId")
    if method == SIGNET_OAUTH_CLIENT_SAVE:
        return _req_nonempty_str(params, "integrationId", "clientId") and _opt_str(params, "clientSecret")
    if method == SIGNET_CONNECT:
        return (
            _req_nonempty_str(params, "integrationId")
            and _opt_str(params, "instanceId", "label", "authType", "token", "url", "transport", "grantAgentId")
        )
    if method == SIGNET_DISCONNECT:
        return (
            _req_nonempty_str(params, "upstreamId")
            and ("deleteAccount" not in params or type(params["deleteAccount"]) is bool)
        )
    if method == SIGNET_AGENT_GRANTS:
        grants = params.get("grants")
        return (
            _req_nonempty_str(params, "agentId")
            and isinstance(grants, list)
            and all(isinstance(item, dict) for item in grants)
            and _opt_str(params, "ownerChallengeId", "ownerSignatureHex")
        )
    if method == SIGNET_AGENT_CREATE:
        grants = params.get("grants")
        return (
            _req_nonempty_str(params, "id")
            and ("grants" not in params or (isinstance(grants, list) and all(isinstance(item, dict) for item in grants)))
            and _opt_str(params, "name", "description", "escalationMode", "ownerChallengeId", "ownerSignatureHex")
        )
    if method == SIGNET_JUDGE_UPDATE:
        if not _req_nonempty_str(params, "provider") or not _opt_str(params, "model", "baseUrl"):
            return False
        if "timeoutSeconds" in params and params["timeoutSeconds"] is not None:
            raw_timeout = params["timeoutSeconds"]
            if isinstance(raw_timeout, bool) or not isinstance(raw_timeout, (int, float)):
                return False
            if not math.isfinite(raw_timeout) or not (0 < float(raw_timeout) <= 300):
                return False
        return True
    if method == SIGNET_ESCALATION_RESOLVE:
        return (
            _req_nonempty_str(params, "escalationId")
            and type(params.get("approve")) is bool
            and _opt_str(params, "note")
        )
    if method == SIGNET_CRON_MANDATE_UPSERT:
        if not _req_nonempty_str(params, "agentId", "jobId", "instruction"):
            return False
        if not _opt_str(params, "name", "ownerChallengeId", "ownerSignatureHex"):
            return False
        allowed_tools = params.get("allowedTools")
        if not (isinstance(allowed_tools, list) and bool(allowed_tools)
                and all(isinstance(item, str) and bool(item.strip()) for item in allowed_tools)):
            return False
        if "maxWritesPerRun" in params and params["maxWritesPerRun"] is not None:
            max_writes = params["maxWritesPerRun"]
            if type(max_writes) is not int or not (1 <= max_writes <= 500):
                return False
        if "expiresAt" in params and params["expiresAt"] is not None:
            expires_at = params["expiresAt"]
            if type(expires_at) is not int or expires_at < 0:
                return False
        if "enabled" in params and type(params["enabled"]) is not bool:
            return False
        return True
    if method == SIGNET_CRON_MANDATE_DELETE:
        return _req_nonempty_str(params, "mandateId") and _opt_str(params, "ownerChallengeId", "ownerSignatureHex")
    if method == SIGNET_OWNER_KEY_ENROLL:
        return _req_nonempty_str(params, "pubkeyHex") and _opt_str(params, "label", "keyType", "publicBaseUrl")
    if method == SIGNET_OWNER_KEY_STATUS:
        return _req_nonempty_str(params, "requestId")
    return False


def admitted(packet, workspace, pending, session_settings=None):
    if not isinstance(packet, dict) or packet.get("jsonrpc") != "2.0":
        return False
    method = packet.get("method")
    if method is None:
        request_id = packet.get("id")
        if not rpc_id(request_id) or request_id not in pending:
            return False
        if not (set(packet) in ({"jsonrpc", "id", "result"}, {"jsonrpc", "id", "error"})):
            return False
        pending.remove(request_id)
        return True
    params = packet.get("params")
    if (not isinstance(method, str) or method not in REQUESTS or
            not isinstance(params, dict) or params.keys() - REQUESTS[method] or
            packet.keys() - {"jsonrpc", "id", "method", "params"}):
        return False
    if method != "session/cancel" and not rpc_id(packet.get("id")):
        return False
    if method == "initialize":
        if params.get("protocolVersion") != 1:
            return False
        capabilities = params.get("clientCapabilities")
        if not isinstance(capabilities, dict):
            return False
        if "session" in capabilities:
            if capabilities["session"] != BOOLEAN_CONFIG_CAPABILITY:
                return False
            capabilities = {key: value for key, value in capabilities.items() if key != "session"}
        if capabilities == {}:
            return True
        if capabilities.keys() != {"_meta"}:
            return False
        metadata = capabilities["_meta"]
        return (isinstance(metadata, dict)
                and "app.riptide.assistantProgress" in metadata
                and metadata.keys() <= {"app.riptide.assistantProgress", "app.riptide.fastResume",
                                        "app.riptide.generatedImage"}
                and all(value is True for value in metadata.values()))
    if method == "session/list":
        return params.get("cwd", workspace) == workspace
    if method == USAGE_READ:
        return (("sessionId" not in params or isinstance(params.get("sessionId"), str))
                and ("runtime" not in params or isinstance(params.get("runtime"), str)))
    if method == JOBS_LIST:
        return params == {}
    if method == JOBS_MUTATE:
        job_id = params.get("jobId")
        action = params.get("action")
        return (
            isinstance(job_id, str)
            and bool(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}", job_id.strip()))
            and isinstance(action, str)
            and action in {"pause", "resume", "delete", "run"}
        )
    if method == PURCHASE_READ:
        mandate_id = params.get("mandateId")
        return isinstance(mandate_id, str) and bool(re.fullmatch(r"pm_[A-Za-z0-9_-]{8,64}", mandate_id))
    if method == PURCHASE_DECIDE:
        mandate_id = params.get("mandateId")
        decision = params.get("decision")
        if not (isinstance(mandate_id, str) and bool(re.fullmatch(r"pm_[A-Za-z0-9_-]{8,64}", mandate_id))):
            return False
        if decision not in ("approve", "decline"):
            return False
        for key in ("mandateSha256", "signatureBase64", "publicKeyBase64", "deviceId", "authMethod", "note"):
            if key in params and not isinstance(params[key], str):
                return False
        return True
    if method in SIGNET_METHODS:
        return _valid_signet_params(method, params)
    if method in SESSION_OPENINGS:
        if params.get("cwd") != workspace or params.get("mcpServers") != []:
            return False
    if method in (FAST_RESUME, RECENT_HISTORY):
        sid = params.get("sessionId")
        if (params.get("cwd") != workspace or not isinstance(sid, str)
                or not re.fullmatch(r"[A-Za-z0-9._:-]{1,240}", sid)):
            return False
        if "checkpoint" in params:
            checkpoint = params["checkpoint"]
            if (not isinstance(checkpoint, dict) or set(checkpoint) != {"rows", "digest"}
                    or type(checkpoint["rows"]) is not int or not 0 <= checkpoint["rows"] <= 1_000_000
                    or not isinstance(checkpoint["digest"], str)
                    or not re.fullmatch(r"[0-9a-f]{64}", checkpoint["digest"])):
                return False
    if method != "session/new" and not isinstance(params.get("sessionId"), str):
        return False
    if method == "session/set_config_option":
        config_id, value = params.get("configId"), params.get("value")
        if not isinstance(config_id, str):
            return False
        kind = params.get("type", "select")
        expected_type = bool if kind == "boolean" else str
        if kind not in ("boolean", "select") or type(value) is not expected_type:
            return False
        settings = (session_settings or {}).get(params["sessionId"])
        if settings is not None:
            allowed = settings.get(config_id)
            return allowed is not None and allowed[0] is expected_type and value in allowed[1]
        if expected_type is bool:
            return False
        if params.get("configId") == "service_tier":
            return (isinstance(params.get("value"), str) and
                    params["value"] in ("normal", "fast", "auto", "cold", "ultrafast"))
        return params.get("configId") in ("model", "effort", "reasoning_effort") and isinstance(params.get("value"), str)
    if method == "_riptide/session/steer":
        admission = params.get("admissionId")
        if "admissionId" in params and not (isinstance(admission, str) and 0 < len(admission) <= 256):
            return False
        if "prompt" in params:
            blocks = params.get("prompt")
            if not (isinstance(blocks, list) and bool(blocks) and all(map(prompt_block, blocks))):
                return False
            if "text" in params:
                text = params.get("text")
                if not (isinstance(text, str) and len(text) <= 65_536):
                    return False
            return True
        text = params.get("text")
        return isinstance(text, str) and bool(text.strip()) and len(text) <= 65_536
    if method == READ_IMAGE:
        ref, offset = params.get("imageId"), params.get("offset")
        return (isinstance(ref, str) and bool(re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", ref))
                and type(offset) is int and 0 <= offset < 16 * 1024 * 1024 and offset % (512 * 1024) == 0)
    if method == "session/prompt":
        blocks = params.get("prompt")
        return isinstance(blocks, list) and bool(blocks) and all(map(prompt_block, blocks))
    return True


DEFAULT_DAEMON_SOCKET = Path("/run/riptide-acp/daemon.sock")


class _DaemonAgent:
    """Thin adapter exposing a Unix-socket daemon attachment with subprocess-like pipes."""

    is_daemon = True

    def __init__(self, reader, writer):
        self.stdout = reader
        self.stdin = writer
        self.returncode = None

    async def close(self):
        try:
            self.stdin.close()
            await self.stdin.wait_closed()
        except Exception:
            pass


async def _connect_daemon(socket_path, workspace, command, *, talk_config=None, screen_home=None, owner_key=None):
    if socket_path is None:
        return None, None
    path = Path(socket_path)
    try:
        info = path.stat()
        if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
            return None, None
        reader, writer = await asyncio.wait_for(
            asyncio.open_unix_connection(str(path), limit=MAX_FRAME),
            timeout=1.0,
        )
    except (OSError, TimeoutError):
        return None, None
    try:
        payload = {"operation": "attach", "workspace": workspace, "command": list(command)}
        if talk_config is not None:
            payload["hermesTalkConfig"] = str(talk_config)
        if screen_home is not None:
            payload["hermesScreenHome"] = str(screen_home)
        if owner_key is not None:
            payload["ownerKey"] = str(owner_key)
        writer.write(json.dumps(payload, separators=(",", ":")).encode("utf-8") + b"\n")
        await writer.drain()
        line = await asyncio.wait_for(reader.readline(), timeout=3.0)
        reply = json.loads(line) if line else None
        if not isinstance(reply, dict) or reply.get("ok") is not True:
            raise ValueError("Daemon declined attach.")
        caps = reply.get("audioCapabilities")
        audio_caps = (bool(caps[0]), bool(caps[1])) if isinstance(caps, list) and len(caps) == 2 else None
        return _DaemonAgent(reader, writer), audio_caps
    except Exception:
        try:
            writer.close()
            await writer.wait_closed()
        except Exception:
            pass
        return None, None


def build_connectors(browser_mcp=None, pairing_config=None, profile_state=None, workspace=None,
                     *, ui_cards=False, python_executable=None, host_dir=None):
    base = Path(host_dir).resolve() if host_dir is not None else Path(__file__).resolve().parent
    py = str(python_executable or sys.executable)
    connectors = [browser_mcp] if browser_mcp else []
    if pairing_config is not None:
        connectors.append({
            "name": "riptide_pairing", "command": py,
            "args": [str(base / "agent_pairing_mcp.py"),
                     "--config", str(pairing_config)],
            "env": [],
        })
    if profile_state is not None:
        from agent_profile import connector as profile_connector
        conn = profile_connector(profile_state, workspace)
        if python_executable is not None or host_dir is not None:
            args = [str(base / "agent_profile.py"), "--state", str(profile_state)]
            if "--workspace" in conn.get("args", []) and workspace is not None:
                args.extend(["--workspace", str(workspace)])
            conn = {
                **conn,
                "command": py,
                "args": args,
            }
        connectors.append(conn)
    if ui_cards:
        from riptide_demo_media import default_media_dir
        from riptide_ui_mcp import connector as ui_connector
        media_dir = default_media_dir(workspace) if workspace is not None else None
        connectors.append(ui_connector(
            python_executable=py,
            host_dir=base,
            workspace=workspace,
            media_dir=media_dir,
        ))
    return connectors


async def serve_channel(read_line, write_line, workspace, command, browser_mcp=None, attention_socket=None,
                        pairing_config=None, profile_state=None, attention_scope=None, *, dictation_enabled=False,
                        antigravity_dictation_enabled=False, antigravity_call_enabled=False,
                        antigravity_audio_probe=None, usage_config=None, jobs_config=None, purchase_config=None,
                        daemon_socket=None, hermes_talk_config=None, hermes_screen_home=None, sender=None,
                        ui_cards=False, enable_signet_admin=False, owner_key=None, python_executable=None,
                        on_ready=None, drain_outbound=None):
    sender = validate_sender(sender)
    if sender is not None:
        # Restricted --sender keys must never gain Signet Admin or purchase-approval access.
        purchase_config = None
    elif purchase_config is None and enable_signet_admin:
        try:
            from purchase_approval import default_config as default_purchase_config
            purchase_config = default_purchase_config()
        except Exception:
            purchase_config = None
    agent = None
    daemon_audio_caps = None
    if daemon_socket is not None:
        agent, daemon_audio_caps = await _connect_daemon(
            daemon_socket, workspace, command,
            talk_config=hermes_talk_config, screen_home=hermes_screen_home,
            owner_key=owner_key,
        )
    if agent is None:
        agent = await asyncio.create_subprocess_exec(
            *command, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            cwd=workspace, limit=MAX_FRAME,
        )
    if daemon_audio_caps is not None:
        antigravity_dictation_enabled, antigravity_call_enabled = daemon_audio_caps
        audio_probe_task = None
    else:
        audio_probe_task = (
            asyncio.create_task(asyncio.to_thread(antigravity_audio_probe))
            if antigravity_audio_probe is not None else None
        )
    connectors = build_connectors(
        browser_mcp=browser_mcp,
        pairing_config=pairing_config,
        profile_state=profile_state,
        workspace=workspace,
        ui_cards=ui_cards,
        python_executable=python_executable,
    )
    pending = set()
    openings = {}
    opened = set()
    config_requests = {}
    session_settings = {}
    resume_requests = {}  # req_id -> [session_id, history_count, ambiguous]
    initialize_id = None
    initialized = asyncio.Event()

    from riptide_demo_media import default_media_dir, read_media_chunk
    demo_media_dir = default_media_dir(workspace)

    async def write_paced(message):
        if drain_outbound is not None:
            await drain_outbound()
        write_line(message)

    async def write_json(obj):
        await write_paced(json.dumps(obj, separators=(",", ":"), allow_nan=False).encode("utf-8") + b"\n")

    async def send_profile(packet):
        await write_json(packet)

    side_tasks = set()

    def spawn_side_task(coro):
        task = asyncio.create_task(coro)
        side_tasks.add(task)
        task.add_done_callback(side_tasks.discard)
        return task

    async def handle_stage_attachments(packet):
        reply = await asyncio.to_thread(stage_attachments, packet)
        await write_json(reply)

    async def handle_read_media(packet):
        params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
        try:
            if set(params) != {"assetId", "offset"}:
                raise ValueError("Invalid media read parameters.")
            result = await asyncio.to_thread(
                read_media_chunk, demo_media_dir, params["assetId"], params["offset"]
            )
            await write_json({"jsonrpc": "2.0", "id": packet["id"], "result": result})
        except (ValueError, OSError) as error:
            await write_json({
                "jsonrpc": "2.0",
                "id": packet["id"],
                "error": {"code": -32602, "message": str(error)},
            })

    async def handle_usage_read(packet):
        try:
            from agent_usage import read_usage
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            runtime = params.get("runtime") if isinstance(params.get("runtime"), str) else None
            result = await read_usage(usage_config, runtime=runtime)
            await write_json({"jsonrpc": "2.0", "id": packet["id"], "result": result})
        except asyncio.CancelledError:
            raise
        except Exception:
            await write_json({
                "jsonrpc": "2.0",
                "id": packet["id"],
                "error": {"code": -32603, "message": "Usage read failed."},
            })

    async def handle_jobs_list(packet):
        try:
            from agent_jobs import list_jobs
            result = await asyncio.to_thread(list_jobs, jobs_config)
            await write_json({"jsonrpc": "2.0", "id": packet["id"], "result": result})
        except asyncio.CancelledError:
            raise
        except Exception:
            await write_json({
                "jsonrpc": "2.0",
                "id": packet["id"],
                "error": {"code": -32603, "message": "Jobs list failed."},
            })

    async def handle_jobs_mutate(packet):
        try:
            from agent_jobs import mutate_job
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            result = await mutate_job(
                jobs_config,
                job_id=params.get("jobId", ""),
                action=params.get("action", ""),
            )
            await write_json({"jsonrpc": "2.0", "id": packet["id"], "result": result})
        except asyncio.CancelledError:
            raise
        except Exception:
            await write_json({
                "jsonrpc": "2.0",
                "id": packet["id"],
                "error": {"code": -32603, "message": "Jobs mutation failed."},
            })

    async def handle_purchase_read(packet):
        try:
            from purchase_approval import read_purchase
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            result = await read_purchase(purchase_config, params.get("mandateId", ""))
            await write_json({"jsonrpc": "2.0", "id": packet["id"], "result": result})
        except asyncio.CancelledError:
            raise
        except Exception:
            await write_json({
                "jsonrpc": "2.0",
                "id": packet["id"],
                "error": {"code": -32603, "message": "Purchase read failed."},
            })

    async def handle_purchase_decide(packet):
        try:
            from purchase_approval import decide_purchase
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            result = await decide_purchase(
                purchase_config,
                mandate_id=params.get("mandateId", ""),
                decision=params.get("decision", ""),
                mandate_sha256=params.get("mandateSha256", ""),
                signature_b64=params.get("signatureBase64", ""),
                public_key_b64=params.get("publicKeyBase64", ""),
                device_id=params.get("deviceId", ""),
                auth_method=params.get("authMethod", "face_id_secure_enclave"),
                note=params.get("note", ""),
            )
            await write_json({"jsonrpc": "2.0", "id": packet["id"], "result": result})
        except asyncio.CancelledError:
            raise
        except Exception:
            await write_json({
                "jsonrpc": "2.0",
                "id": packet["id"],
                "error": {"code": -32603, "message": "Purchase decision failed."},
            })

    async def handle_signet_rpc_packet(method, packet):
        try:
            from signet_oauth import handle_signet_rpc
            params = packet.get("params") if isinstance(packet.get("params"), dict) else {}
            result = await handle_signet_rpc(method, params, purchase_config)
            await write_json({"jsonrpc": "2.0", "id": packet["id"], "result": result})
        except asyncio.CancelledError:
            raise
        except Exception:
            await write_json({
                "jsonrpc": "2.0",
                "id": packet["id"],
                "error": {"code": -32603, "message": "Signet RPC failed."},
            })

    async def notify_attention_watch(session_id):
        from hermes_attention import exchange
        try:
            request = {"operation": "watch", "chat": session_id}
            if attention_scope is not None:
                request["scope"] = attention_scope
            await exchange(attention_socket, request)
        except (OSError, ValueError, TimeoutError):
            pass  # Alert availability must never interrupt a chat.

    async def to_agent():
        nonlocal initialize_id
        while line := await read_line():
            packet = json.loads(line)
            method = packet.get("method") if isinstance(packet, dict) else None
            if method == STAGE_ATTACHMENTS and initialized.is_set() and packet.get("jsonrpc") == "2.0":
                # Keep attachment staging off the event loop; await inline so a subsequent
                # session/prompt referencing the staged attachment sees the file on disk.
                await handle_stage_attachments(packet)
            elif (method == READ_MEDIA and initialized.is_set()
                  and packet.get("jsonrpc") == "2.0" and rpc_id(packet.get("id"))):
                spawn_side_task(handle_read_media(packet))
            elif method in HOST_HANDLED_METHODS:
                feature_enabled = (
                    (method == USAGE_READ and usage_config is not None and usage_config.enabled)
                    or (method in (JOBS_LIST, JOBS_MUTATE) and jobs_config is not None and jobs_config.enabled)
                    or (method in (PURCHASE_READ, PURCHASE_DECIDE, *SIGNET_METHODS)
                        and purchase_config is not None and purchase_config.enabled)
                )
                if feature_enabled and initialized.is_set() and admitted(packet, workspace, pending, session_settings):
                    if method == USAGE_READ:
                        spawn_side_task(handle_usage_read(packet))
                    elif method == JOBS_LIST:
                        spawn_side_task(handle_jobs_list(packet))
                    elif method == JOBS_MUTATE:
                        spawn_side_task(handle_jobs_mutate(packet))
                    elif method == PURCHASE_READ:
                        spawn_side_task(handle_purchase_read(packet))
                    elif method == PURCHASE_DECIDE:
                        spawn_side_task(handle_purchase_decide(packet))
                    else:
                        spawn_side_task(handle_signet_rpc_packet(method, packet))
                elif isinstance(packet, dict) and rpc_id(packet.get("id")):
                    await write_json({
                        "jsonrpc": "2.0", "id": packet["id"],
                        "error": {"code": -32602, "message": "Request is outside this SSH ACP pairing’s allowed scope."},
                    })
            elif admitted(packet, workspace, pending, session_settings):
                if method == "initialize":
                    initialize_id = packet["id"]
                if method in (*SESSION_OPENINGS, "session/set_config_option") and len(config_requests) < 128:
                    config_requests[packet["id"]] = packet["params"].get("sessionId")
                if method == "_riptide/session/resume" and rpc_id(packet.get("id")) and len(resume_requests) < 128:
                    resume_sid = packet["params"].get("sessionId")
                    if isinstance(resume_sid, str) and resume_sid:
                        ambiguous = False
                        for existing in resume_requests.values():
                            if existing[0] == resume_sid:
                                existing[2] = True
                                ambiguous = True
                        resume_requests[packet["id"]] = [resume_sid, 0, ambiguous]
                should_watch_attention = False
                if attention_socket:
                    if method in SESSION_OPENINGS and len(openings) < 128:
                        openings[packet["id"]] = packet["params"].get("sessionId")
                    if method == "session/prompt" and packet["params"]["sessionId"] in opened:
                        should_watch_attention = True
                if connectors and method in SESSION_OPENINGS:
                    # Only the host can attach connectors to a validated ACP request.
                    packet["params"]["mcpServers"] = connectors
                if sender is not None:
                    packet = stamp_sender_packet(packet, sender)
                if method in ("session/new", "session/prompt", "_riptide/session/steer"):
                    origin_action = {
                        "session/new": "create",
                        "session/prompt": "prompt",
                        "_riptide/session/steer": "steer",
                    }[method]
                    origin_sid = packet["params"].get("sessionId") if origin_action != "create" else None
                    origin_digest = _packet_content_digest(packet) if origin_action != "create" else ""
                    origin_principal = human_origin_principal(sender)
                    grant = await asyncio.to_thread(
                        mint_human_origin_grant,
                        workspace,
                        origin_principal,
                        origin_action,
                        session_id=origin_sid,
                        content_sha256=origin_digest,
                        hermes_screen_home=hermes_screen_home,
                    )
                    if grant:
                        packet = attach_human_origin_grant(packet, grant)
                agent.stdin.write(json.dumps(packet, allow_nan=False).encode() + b"\n")
                await agent.stdin.drain()
                if should_watch_attention:
                    # Never delay prompt dispatch waiting for the attention daemon socket RTT.
                    spawn_side_task(notify_attention_watch(packet["params"]["sessionId"]))
            elif isinstance(packet, dict) and rpc_id(packet.get("id")):
                await write_json({
                    "jsonrpc": "2.0", "id": packet["id"],
                    "error": {"code": -32602, "message": "Request is outside this SSH ACP pairing’s allowed scope."},
                })

    async def from_agent():
        nonlocal antigravity_dictation_enabled, antigravity_call_enabled, audio_probe_task
        while line := await agent.stdout.readline():
            packet = json.loads(line)
            if packet.get("method") in (PROFILE_UPDATE, JOBS_CHANGED):
                continue
            request_id = packet.get("id")
            if rpc_id(request_id) and "method" not in packet and request_id == initialize_id:
                if audio_probe_task is not None:
                    try:
                        antigravity_dictation_enabled, antigravity_call_enabled = await audio_probe_task
                    except Exception:
                        antigravity_dictation_enabled, antigravity_call_enabled = False, False
                    audio_probe_task = None
                if advertise_host_capabilities(packet, dictation_enabled=dictation_enabled,
                                               antigravity_dictation_enabled=antigravity_dictation_enabled,
                                               antigravity_call_enabled=antigravity_call_enabled,
                                               usage_enabled=bool(usage_config and usage_config.enabled),
                                               jobs_enabled=bool(jobs_config and jobs_config.enabled),
                                               purchase_enabled=bool(purchase_config and purchase_config.enabled),
                                               signet_oauth_enabled=bool(purchase_config and purchase_config.enabled),
                                               demo_media_enabled=True,
                                               sender=sender):
                    initialized.set()
                line = json.dumps(packet).encode() + b"\n"
            if rpc_id(request_id) and "method" not in packet and request_id in config_requests:
                session_id = config_requests.pop(request_id)
                result = packet.get("result")
                if isinstance(result, dict):
                    session_id = session_id or result.get("sessionId")
                    if isinstance(session_id, str) and (session_id in session_settings or len(session_settings) < 128):
                        options = result.get("configOptions")
                        if isinstance(options, list):
                            session_settings[session_id] = advertised_settings(options)
                        else:
                            session_settings.setdefault(session_id, None)
            if packet.get("method") == "session/update":
                params = packet.get("params")
                if isinstance(params, dict) and isinstance(params.get("sessionId"), str):
                    session_id = params["sessionId"]
                    update = params.get("update")
                    if session_id in session_settings and isinstance(update, dict) and update.get("sessionUpdate") == "config_option_update":
                        options = update.get("configOptions")
                        if isinstance(options, list):
                            session_settings[session_id] = advertised_settings(options)
            if rpc_id(request_id) and "method" not in packet and request_id in openings:
                held_id = openings.pop(request_id)
                if isinstance(packet.get("result"), dict):
                    chat = held_id or packet["result"].get("sessionId")
                    if isinstance(chat, str) and len(opened) < 128:
                        opened.add(chat)
            if packet.get("method") == "_riptide/session/history":
                params = packet.get("params")
                if isinstance(params, dict) and isinstance(params.get("sessionId"), str):
                    history_sid = params["sessionId"]
                    matches = [entry for entry in resume_requests.values() if entry[0] == history_sid]
                    if len(matches) > 1:
                        for entry in matches:
                            entry[2] = True
                    for entry in matches:
                        entry[1] += 1
            if rpc_id(request_id) and "method" not in packet and request_id in resume_requests:
                _, observed_count, ambiguous = resume_requests.pop(request_id)
                result = packet.get("result")
                if isinstance(result, dict):
                    raw_count = result.get("historyUpdateCount")
                    if raw_count is not None:
                        if not ambiguous and (
                            type(raw_count) is not int or raw_count < 0 or raw_count != observed_count
                        ):
                            line = json.dumps({
                                "jsonrpc": "2.0",
                                "id": request_id,
                                "error": {
                                    "code": -32000,
                                    "message": "History replay was incomplete; reconnect to reload.",
                                },
                            }, separators=(",", ":")).encode("utf-8") + b"\n"
                    elif not ambiguous:
                        result["historyUpdateCount"] = observed_count
                        line = json.dumps(packet, separators=(",", ":")).encode("utf-8") + b"\n"
            if isinstance(packet.get("method"), str) and rpc_id(request_id):
                if len(pending) >= 128:
                    raise ValueError("Too many pending ACP requests.")
                pending.add(request_id)
            await write_paced(line)

    if callable(on_ready):
        on_ready()

    pumps = [asyncio.create_task(action()) for action in (to_agent, from_agent)]
    if profile_state is not None:
        from agent_profile import publish_changes
        pumps.append(asyncio.create_task(publish_changes(profile_state, initialized, send_profile)))
    if jobs_config is not None and jobs_config.enabled:
        from agent_jobs import publish_changes as publish_job_changes
        pumps.append(asyncio.create_task(publish_job_changes(jobs_config, initialized, send_profile)))
    try:
        done, _ = await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
    finally:
        if audio_probe_task is not None:
            audio_probe_task.cancel()
        for task in list(side_tasks):
            task.cancel()
        for task in pumps:
            task.cancel()
        await asyncio.gather(*pumps, *list(side_tasks), *([audio_probe_task] if audio_probe_task is not None else []),
                             return_exceptions=True)
        if getattr(agent, "is_daemon", False):
            await agent.close()
        else:
            agent.stdin.close()
            if agent.returncode is None:
                try:
                    await asyncio.wait_for(agent.wait(), timeout=2)
                except TimeoutError:
                    try:
                        agent.kill()
                    except ProcessLookupError:
                        pass
                    await agent.wait()


async def serve(workspace, command, browser_mcp=None, attention_socket=None, pairing_config=None,
                profile_state=None, attention_scope=None, *, dictation_enabled=False, antigravity_dictation_enabled=False,
                antigravity_call_enabled=False, antigravity_audio_probe=None, usage_config=None, jobs_config=None,
                daemon_socket=None, hermes_talk_config=None, hermes_screen_home=None, sender=None, ui_cards=False,
                enable_signet_admin=False):
    loop = asyncio.get_running_loop()
    source = asyncio.StreamReader(limit=MAX_FRAME)
    stdin, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(source), sys.stdin.buffer)

    def write(message):
        sys.stdout.buffer.write(message)
        sys.stdout.buffer.flush()

    try:
        await serve_channel(
            source.readline, write, workspace, command,
            browser_mcp=browser_mcp, attention_socket=attention_socket, pairing_config=pairing_config,
            profile_state=profile_state, attention_scope=attention_scope,
            dictation_enabled=dictation_enabled,
            antigravity_dictation_enabled=antigravity_dictation_enabled,
            antigravity_call_enabled=antigravity_call_enabled,
            antigravity_audio_probe=antigravity_audio_probe,
            usage_config=usage_config, jobs_config=jobs_config, daemon_socket=daemon_socket,
            hermes_talk_config=hermes_talk_config, hermes_screen_home=hermes_screen_home,
            sender=sender, ui_cards=ui_cards, enable_signet_admin=enable_signet_admin,
        )
    finally:
        stdin.close()


def build_parser():
    parser = argparse.ArgumentParser(description="Narrow a dedicated OpenSSH key to Riptide’s ACP client.")
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--sender", help="Authenticated human sender name bound to this SSH key.")
    parser.add_argument("--hermes-groups", nargs=2, metavar=("PROFILE_HOME", "HERMES"))
    parser.add_argument("--hermes-screen", nargs=2, metavar=("PROFILE_HOME", "HERMES"))
    parser.add_argument("--codex-dictation-auth", metavar="CODEX_AUTH_FILE")
    parser.add_argument("--hermes-talk-config", type=Path)
    parser.add_argument("--hermes-browser-mcp", nargs=2, metavar=("PYTHON", "HERMES_SOURCE"))
    parser.add_argument("--attention-socket", type=Path)
    parser.add_argument("--attention-profile")
    parser.add_argument("--notification-device")
    parser.add_argument("--pairing-config", type=Path)
    parser.add_argument("--agent-profile-state", type=Path)
    parser.add_argument("--enable-ui-cards", action="store_true",
                        help="Attach the generic Riptide interactive UI card MCP server.")
    parser.add_argument("--enable-terminal", action="store_true",
                        help="Explicitly authorize the interactive riptide-terminal shell for this owner key.")
    parser.add_argument("--disable-terminal", action="store_true",
                        help="Explicitly deny the interactive riptide-terminal shell for this owner key.")
    parser.add_argument("--enable-signet-admin", action="store_true",
                        help="Explicitly authorize Signet Admin and purchase approval RPCs for this owner key.")
    parser.add_argument("--disable-signet-admin", action="store_true",
                        help="Explicitly deny Signet Admin and purchase approval RPCs for this owner key.")
    parser.add_argument("--usage-provider", choices=("antigravity", "codex", "http"))
    parser.add_argument("--usage-source")
    parser.add_argument("--usage-token-file", type=Path)
    parser.add_argument("--usage-account")
    parser.add_argument("--usage-command")
    parser.add_argument("--usage-name")
    parser.add_argument("--jobs-file", type=Path, default=None,
                        help="Optional explicit absolute path to a scheduled jobs JSON file.")
    parser.add_argument("--daemon-socket", type=Path, default=DEFAULT_DAEMON_SOCKET)
    parser.add_argument("--no-daemon", action="store_true")
    parser.add_argument("--authorized-keys", type=Path, default=None)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    return parser


def terminal_authorized(args) -> bool:
    """Interactive terminal access is permitted for owner keys unless --disable-terminal is set,
    and is unconditionally denied for --sender and --notification-device keys."""
    if getattr(args, "sender", None) is not None:
        return False
    if getattr(args, "notification_device", None) is not None:
        return False
    if bool(getattr(args, "disable_terminal", False)):
        return False
    return True


def signet_admin_authorized(args) -> bool:
    """Signet Admin / purchase RPC access is permitted for owner keys unless --disable-signet-admin is set,
    and is unconditionally denied for --sender and --notification-device keys."""
    if getattr(args, "sender", None) is not None:
        return False
    if getattr(args, "notification_device", None) is not None:
        return False
    if bool(getattr(args, "disable_signet_admin", False)):
        return False
    return True


def resolve_channel_kwargs(args, command):
    sender = validate_sender(args.sender)
    if args.agent_profile_state and not args.agent_profile_state.is_absolute():
        raise ValueError("An absolute agent profile state path is required.")
    if args.pairing_config and not args.pairing_config.is_absolute():
        raise ValueError("An absolute pairing manifest path is required.")
    if args.attention_socket and not args.attention_socket.is_absolute():
        raise ValueError("An absolute notification relay socket path is required.")
    attention_scope = None
    if args.attention_profile is not None:
        from ssh_pairing_files import PROFILE
        if args.attention_socket is None or not PROFILE.fullmatch(args.attention_profile):
            raise ValueError("A Hermes profile and private relay socket are required for scoped alerts.")
        attention_scope = {"profile": args.attention_profile, "workspace": args.workspace}
    if not command or not os.path.isabs(command[0]):
        raise ValueError("An absolute agent command is required.")
    if not os.path.isabs(args.workspace) or not os.path.isdir(args.workspace):
        raise ValueError("An existing absolute workspace is required.")
    browser_mcp = None
    if args.hermes_browser_mcp:
        python, source = map(Path, args.hermes_browser_mcp)
        if args.hermes_screen is None or not python.is_absolute() or not source.is_absolute() or not source.is_dir():
            raise ValueError("The Chrome connector requires --hermes-screen and the absolute Hermes Python and source paths.")
        home = Path(args.hermes_screen[0])
        if not home.is_absolute() or not home.is_dir():
            raise ValueError("Use an existing absolute Hermes screen profile.")
        from hermes_browser_mcp import connector
        browser_mcp = connector(python, source, home.resolve())
    route = antigravity_gateway(
        args.hermes_talk_config, args.hermes_screen[0] if args.hermes_screen else None, command
    )
    audio_probe = (lambda: antigravity_audio_capabilities(route)) if route is not None else None
    from agent_usage import UsageConfig, validate_config as validate_usage_config
    usage_config = UsageConfig(
        provider=args.usage_provider,
        source_url=args.usage_source,
        token_file=args.usage_token_file,
        account_id=args.usage_account,
        command=args.usage_command,
        provider_name=args.usage_name,
        codex_auth_file=args.codex_dictation_auth,
        antigravity_enabled=route is not None or Path("/etc/riptide/hermes-execution-runtime.json").is_file(),
        workspace=args.workspace,
    )
    if usage_config.enabled:
        validate_usage_config(usage_config)
    from agent_jobs import discover_jobs_config
    jobs_config = discover_jobs_config(
        workspace=args.workspace,
        hermes_screen_home=args.hermes_screen[0] if args.hermes_screen else None,
        hermes_binary=args.hermes_screen[1] if args.hermes_screen else (args.hermes_groups[1] if args.hermes_groups else None),
        command=command,
        jobs_file=args.jobs_file,
    )
    return {
        "workspace": args.workspace,
        "command": command,
        "browser_mcp": browser_mcp,
        "attention_socket": args.attention_socket,
        "pairing_config": args.pairing_config,
        "profile_state": args.agent_profile_state,
        "attention_scope": attention_scope,
        "dictation_enabled": bool(args.codex_dictation_auth),
        "antigravity_audio_probe": audio_probe,
        "usage_config": usage_config if usage_config.enabled else None,
        "jobs_config": jobs_config,
        "daemon_socket": None if args.no_daemon else args.daemon_socket,
        "hermes_talk_config": args.hermes_talk_config,
        "hermes_screen_home": args.hermes_screen[0] if args.hermes_screen else None,
        "sender": sender,
        "ui_cards": args.enable_ui_cards,
        "enable_signet_admin": signet_admin_authorized(args),
    }


if __name__ == "__main__":
    parser = build_parser()
    args = parser.parse_args()
    try:
        sender = validate_sender(args.sender)
    except ValueError as error:
        parser.error(str(error))
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    requested = os.environ.get("SSH_ORIGINAL_COMMAND")
    if args.agent_profile_state and not args.agent_profile_state.is_absolute():
        parser.error("An absolute agent profile state path is required.")
    if args.pairing_config and not args.pairing_config.is_absolute():
        parser.error("An absolute pairing manifest path is required.")
    if args.attention_socket and not args.attention_socket.is_absolute():
        parser.error("An absolute notification relay socket path is required.")
    attention_scope = None
    if args.attention_profile is not None:
        from ssh_pairing_files import PROFILE
        if args.attention_socket is None or not PROFILE.fullmatch(args.attention_profile):
            parser.error("A Hermes profile and private relay socket are required for scoped alerts.")
        attention_scope = {"profile": args.attention_profile, "workspace": args.workspace}
    if args.notification_device is not None:
        import uuid
        if requested != "riptide-notification-reply" or args.attention_socket is None:
            parser.exit(1, "This key is only authorized to fetch a notification reply.\n")
        try:
            uuid.UUID(args.notification_device)
        except ValueError:
            parser.exit(1, "Invalid notification device.\n")
        from hermes_attention import serve_ssh
        asyncio.run(serve_ssh(args.attention_socket, attention_scope, device=args.notification_device))
        sys.exit(0)
    if requested == "riptide-acp-mux":
        from ssh_acp_mux import serve_mux, validate_ws_mux_url
        auth_keys = args.authorized_keys or (Path.home() / ".ssh" / "authorized_keys")
        ws_mux_url = None
        if not args.no_daemon:
            daemon_cfg = Path("/etc/riptide/acp-daemon.json")
            try:
                cfg_info = daemon_cfg.stat()
                if (cfg_info.st_uid == os.geteuid() and stat.S_ISREG(cfg_info.st_mode)
                        and not (cfg_info.st_mode & 0o022)):
                    parsed_cfg = json.loads(daemon_cfg.read_text(encoding="utf-8"))
                    if isinstance(parsed_cfg, dict):
                        ws_mux_url = validate_ws_mux_url(parsed_cfg.get("wsMuxUrl"))
            except (OSError, ValueError):
                ws_mux_url = None
        try:
            asyncio.run(serve_mux(
                auth_keys,
                daemon_socket=None if args.no_daemon else args.daemon_socket,
                ws_mux_url=ws_mux_url,
            ))
        except (OSError, ValueError):
            parser.exit(1, "The multiplexed ACP transport closed.\n")
        sys.exit(0)
    if requested == "riptide-pair-hermes":
        if args.pairing_config is None:
            print(json.dumps({"error": "This SSH pairing cannot connect additional Hermes profiles."}))
            sys.exit(1)
        from hermes_pairing import serve as serve_pairing
        profile_state_dir = args.agent_profile_state.parent if args.agent_profile_state is not None else None
        sys.exit(serve_pairing(args.pairing_config, Path(__file__).resolve(),
                               codex_dictation_auth=args.codex_dictation_auth, attention_socket=args.attention_socket,
                               hermes_talk_config=args.hermes_talk_config, sender=sender,
                               agent_profile_state_dir=profile_state_dir,
                               enable_ui_cards=args.enable_ui_cards))
    if requested == "riptide-attention":
        if args.attention_socket is None:
            print('{"ok":false}')
            sys.exit(0)
        from hermes_attention import serve_ssh
        asyncio.run(serve_ssh(args.attention_socket, attention_scope))
        sys.exit(0)
    if requested == "riptide-dictation":
        if args.codex_dictation_auth is None:
            print(json.dumps({"error": "disabled"}))
            sys.exit(1)
        if not os.path.isabs(args.codex_dictation_auth):
            parser.error("An absolute Codex auth file path is required.")
        from codex_dictation import serve_ssh
        asyncio.run(serve_ssh(args.codex_dictation_auth))
        sys.exit(0)
    if requested in ("riptide-antigravity-dictation", "riptide-antigravity-talk"):
        try:
            route = antigravity_gateway(args.hermes_talk_config, args.hermes_screen[0] if args.hermes_screen else None, command)
            is_call = requested == "riptide-antigravity-talk"
            if is_call:
                from antigravity_call_media import available as call_audio_available
                from antigravity_dictation import AGY
                ready = os.access(AGY, os.X_OK) and call_audio_available()
            else:
                dictation, _ = antigravity_audio_capabilities(route)
                ready = dictation
            if route is None or not ready or not Path(args.workspace).is_absolute():
                raise ValueError
            gateway, profile = route
            root = Path(__file__).resolve().parent
            adapter = root / ("antigravity_call.py" if is_call else "antigravity_dictation.py")
            env = os.environ.copy()
            if is_call:
                env["OPENSSL_CONF"] = str(root / "antigravity-call-openssl.cnf")
            os.execve(str(gateway["python"]), [str(gateway["python"]), "-IB", str(adapter), str(profile),
                                              str(gateway["source"]), args.workspace], env)
        except (OSError, ValueError):
            print(json.dumps({"error": "disabled"}))
            sys.exit(0)
    if requested == "riptide-hermes-talk":
        from hermes_ssh_talk import serve as serve_talk
        serve_talk(args.hermes_talk_config, home=args.hermes_screen[0] if args.hermes_screen else None,
                   workspace=args.workspace, command=command)
        sys.exit(0)
    if requested == "riptide-hermes-groups":
        if args.hermes_groups is None:
            print(json.dumps({"error": {"code": -32601, "message": "Group chats are not enabled for this SSH pairing."}}))
            sys.exit(0)
        home, hermes = args.hermes_groups
        if not os.path.isabs(home) or not os.path.isdir(home) or not os.path.isabs(hermes):
            parser.error("An absolute Hermes profile and launcher are required.")
        adapter = os.path.join(os.path.dirname(os.path.realpath(__file__)), "hermes_groups.py")
        os.execv(sys.executable, [sys.executable, adapter, hermes, os.path.realpath(home)])
    if requested == "riptide-browser-proxy":
        if args.hermes_screen is None:
            sys.exit(1)
        root = Path(__file__).resolve().parent
        proxy = str(root / "vps_browser_proxy.py")
        os.execv(sys.executable, [sys.executable, "-B", proxy])
    if requested == "riptide-hermes-screen":
        if args.hermes_screen is None:
            print(json.dumps({"event": "error", "message": "This SSH pairing has no Hermes screen."}))
            sys.exit(1)
        home, hermes = args.hermes_screen
        if not os.path.isabs(home) or not os.path.isdir(home) or not os.path.isabs(hermes):
            parser.error("An absolute Hermes profile and launcher are required.")
        from hermes_chrome_profile import browser_route
        paired_home = Path(home).resolve()
        try:
            shared = browser_route(paired_home).shared if args.hermes_browser_mcp else None
        except (OSError, ValueError):
            print(json.dumps({"event": "error", "message": "The shared Chrome policy is invalid."}))
            sys.exit(1)
        root = Path(__file__).resolve().parent
        adapter = str(root / "hermes_screen.py")
        target_home = str(shared.home if shared else paired_home)
        screen_python = sys.executable
        screen_env = os.environ.copy()
        if args.hermes_browser_mcp:
            candidate_python = Path(args.hermes_browser_mcp[0])
            hermes_source = args.hermes_browser_mcp[1]
            if os.path.isabs(hermes_source) and os.path.isdir(hermes_source):
                screen_env["RIPTIDE_HERMES_SOURCE"] = hermes_source
            if candidate_python.is_absolute() and os.access(candidate_python, os.X_OK):
                # Distinct virtual environments can symlink the very same binary.
                if candidate_python == Path(sys.executable):
                    screen_python = str(candidate_python)
                else:
                    # Fast filesystem site-packages check (~0.5ms) avoids spawning a
                    # 650ms subprocess probe on every browser open.
                    venv_root = candidate_python.parent.parent
                    site_dirs = list(venv_root.glob("lib/python*/site-packages"))
                    if site_dirs and any(
                        all((sp / pkg).exists() for pkg in ("websockets", "aiortc", "av"))
                        for sp in site_dirs
                    ):
                        screen_python = str(candidate_python)
                    else:
                        import subprocess
                        try:
                            probe = subprocess.run(
                                [str(candidate_python), "-IB", "-c",
                                 "from importlib.util import find_spec; raise SystemExit(not (find_spec('websockets') and find_spec('aiortc') and find_spec('av')))"],
                                stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL,
                                timeout=3,
                            )
                            if probe.returncode == 0:
                                screen_python = str(candidate_python)
                        except (OSError, subprocess.SubprocessError):
                            pass
        openssl_cnf = root / "antigravity-call-openssl.cnf"
        if openssl_cnf.is_file():
            screen_env["OPENSSL_CONF"] = str(openssl_cnf)
        os.execve(screen_python, [screen_python, "-B", adapter, hermes, target_home], screen_env)
    if requested == "riptide-terminal":
        if not terminal_authorized(args):
            parser.exit(1, "This key is not authorized for interactive terminal access.\n")
        if not os.path.isabs(args.workspace) or not os.path.isdir(args.workspace):
            parser.error("An existing absolute workspace is required.")
        adapter = os.path.join(os.path.dirname(os.path.realpath(__file__)), "riptide_terminal.py")
        os.execv(sys.executable, [sys.executable, adapter, os.path.realpath(args.workspace)])
    if requested not in ("riptide-acp", "riptide-private-file") or not command or not os.path.isabs(command[0]):
        parser.exit(1, "This key is only authorized for Riptide ACP.\n")
    if not os.path.isabs(args.workspace) or not os.path.isdir(args.workspace):
        parser.error("An existing absolute workspace is required.")
    if requested == "riptide-private-file":
        try:
            asyncio.run(receive_private_file())
        except OSError:
            parser.exit(1, "The private file transport closed.\n")
        sys.exit(0)
    browser_mcp = None
    if args.hermes_browser_mcp:
        python, source = map(Path, args.hermes_browser_mcp)
        if args.hermes_screen is None or not python.is_absolute() or not source.is_absolute() or not source.is_dir():
            parser.error("The Chrome connector requires --hermes-screen and the absolute Hermes Python and source paths.")
        home = Path(args.hermes_screen[0])
        if not home.is_absolute() or not home.is_dir():
            parser.error("Use an existing absolute Hermes screen profile.")
        from hermes_browser_mcp import connector
        browser_mcp = connector(python, source, home.resolve())
    try:
        route = antigravity_gateway(
            args.hermes_talk_config, args.hermes_screen[0] if args.hermes_screen else None, command
        )
        audio_probe = (lambda: antigravity_audio_capabilities(route)) if route is not None else None
        from agent_usage import UsageConfig, validate_config as validate_usage_config
        usage_config = UsageConfig(
            provider=args.usage_provider,
            source_url=args.usage_source,
            token_file=args.usage_token_file,
            account_id=args.usage_account,
            command=args.usage_command,
            provider_name=args.usage_name,
            codex_auth_file=args.codex_dictation_auth,
            antigravity_enabled=route is not None or Path("/etc/riptide/hermes-execution-runtime.json").is_file(),
            workspace=args.workspace,
        )
        if usage_config.enabled:
            validate_usage_config(usage_config)
        from agent_jobs import discover_jobs_config
        jobs_config = discover_jobs_config(
            workspace=args.workspace,
            hermes_screen_home=args.hermes_screen[0] if args.hermes_screen else None,
            hermes_binary=args.hermes_screen[1] if args.hermes_screen else (args.hermes_groups[1] if args.hermes_groups else None),
            command=command,
            jobs_file=args.jobs_file,
        )
        asyncio.run(serve(args.workspace, command, browser_mcp, args.attention_socket,
                          args.pairing_config, args.agent_profile_state, attention_scope,
                          dictation_enabled=bool(args.codex_dictation_auth),
                          antigravity_audio_probe=audio_probe,
                          usage_config=usage_config if usage_config.enabled else None,
                          jobs_config=jobs_config,
                          daemon_socket=None if args.no_daemon else args.daemon_socket,
                          hermes_talk_config=args.hermes_talk_config,
                          hermes_screen_home=args.hermes_screen[0] if args.hermes_screen else None,
                          sender=sender,
                          ui_cards=args.enable_ui_cards,
                          enable_signet_admin=signet_admin_authorized(args)))
    except (OSError, ValueError):
        parser.exit(1, "The ACP transport closed.\n")
