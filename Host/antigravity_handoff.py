"""Stage a single Antigravity conversation snapshot into an isolated per-call home."""

from contextlib import closing
from dataclasses import dataclass
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat


SESSION_CONFIG_ID = "antigravity_session"
DEFAULT_ACP_GEMINI_DIR = ".riptide-antigravity"
MAX_FALLBACK_MESSAGES = 40
MAX_FALLBACK_BYTES = 16_000
MAX_BRAIN_FILES = 256
MAX_BRAIN_BYTES = 16 * 1024 * 1024

_CONVERSATION_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
_GEMINI_DIR = re.compile(r"^\.[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_DIGEST = re.compile(r"^[0-9a-f]{64}$")
_SCREENSHOT_MARKER = re.compile(r"^\[screenshot(?:\s+detail=[A-Za-z0-9_-]+)?\]$")

EXCLUDED_CLI_ENTRIES = frozenset({
    "annotations",
    "brain",
    "cli.log",
    "conversation_summaries.db",
    "conversation_summaries.db-shm",
    "conversation_summaries.db-wal",
    "conversations",
    "crashes",
    "history.jsonl",
    "implicit",
    "jetbox_summaries_proto.pb",
    "log",
    "mcp",
    "plugins",
    "presence",
})
EXCLUDED_CACHE_ENTRIES = frozenset({
    "conversation_metadata.json",
    "last_conversations.json",
})
LINKED_CLI_DIRS = frozenset({"bin", "builtin", "updater"})
LINKED_HOME_DIRS = frozenset({".config", ".local"})


@dataclass(frozen=True)
class SessionBinding:
    conversation_id: str
    workspace: str
    synced_count: int
    synced_digest: str
    gemini_dir: str = DEFAULT_ACP_GEMINI_DIR


@dataclass(frozen=True)
class HandoffPlan:
    conversation_id: str | None = None
    gemini_dir: str | None = None
    extra_context: str | None = None


def valid_conversation_id(value):
    return isinstance(value, str) and bool(_CONVERSATION_ID.fullmatch(value))


def valid_gemini_dir(value):
    return isinstance(value, str) and value not in (".", "..") and bool(_GEMINI_DIR.fullmatch(value))


def _strip_image_markers(text):
    if not text:
        return ""
    lines = [line for line in text.splitlines() if not _SCREENSHOT_MARKER.fullmatch(line.strip())]
    return "\n".join(lines).strip()


def text_content(content):
    if isinstance(content, str):
        return _strip_image_markers(content)
    if not isinstance(content, list):
        return ""
    joined = "\n".join(
        part["text"]
        for part in content
        if isinstance(part, dict)
        and part.get("type") in ("text", "input_text", "output_text")
        and isinstance(part.get("text"), str)
    )
    return _strip_image_markers(joined)


def _coalesce_turns(turns):
    """Merge adjacent same-role text entries so handoff digests match antigravity_session."""
    coalesced = []
    for role, text in turns:
        if coalesced and coalesced[-1][0] == role:
            coalesced[-1] = (role, coalesced[-1][1] + "\n" + text)
        else:
            coalesced.append((role, text))
    return coalesced


def visible_turns(messages):
    """Extract canonical user/assistant text turns in chronological order."""
    items = [message for message in (messages or ()) if isinstance(message, dict)]
    if any(isinstance(message.get("row_id"), int) for message in items):
        items = [message for _, message in sorted(
            enumerate(items), key=lambda pair: (pair[1].get("row_id") or 0, pair[0]),
        )]
    turns = []
    for message in items:
        role = message.get("role")
        if role not in ("user", "assistant"):
            continue
        if message.get("display_kind") or message.get("_compressed_summary") or message.get("archived"):
            continue
        text = text_content(message.get("content"))
        if text:
            turns.append((role, text))
    return _coalesce_turns(turns)


def fingerprint(turns):
    payload = json.dumps(turns, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return len(turns), sha256(payload).hexdigest()


def parse_session_binding(response):
    if not isinstance(response, dict):
        return None
    conversation_id = response.get("value")
    options = response.get("options")
    if not valid_conversation_id(conversation_id) or not isinstance(options, dict):
        return None
    workspace = options.get("workspace")
    synced_digest = options.get("synced_digest")
    gemini_dir = options.get("gemini_dir", DEFAULT_ACP_GEMINI_DIR)
    try:
        synced_count = int(options.get("synced_count"))
    except (TypeError, ValueError):
        return None
    if (not isinstance(workspace, str) or not workspace
            or synced_count < 0
            or not isinstance(synced_digest, str) or not _DIGEST.fullmatch(synced_digest)
            or not valid_gemini_dir(gemini_dir)):
        return None
    return SessionBinding(
        conversation_id=conversation_id,
        workspace=workspace,
        synced_count=synced_count,
        synced_digest=synced_digest,
        gemini_dir=gemini_dir,
    )


def format_context_turns(turns, *, header):
    selected = []
    remaining = MAX_FALLBACK_BYTES
    for role, text in reversed(turns):
        encoded = text.encode("utf-8")
        if len(encoded) > remaining:
            if remaining < 32:
                break
            text = encoded[-remaining:].decode("utf-8", errors="ignore").strip()
            if not text:
                break
        label = "User" if role == "user" else "Assistant"
        line = f"{label}: {text}"
        selected.append(line)
        remaining -= len(line.encode("utf-8"))
        if remaining < 32 or len(selected) == MAX_FALLBACK_MESSAGES:
            break
    if not selected:
        return None
    return "\n\n".join((header, *reversed(selected)))


def plan_handoff(binding, workspace, messages):
    """Choose native resume, native resume + delta, or bounded fallback context."""
    turns = visible_turns(messages)
    if binding is not None and workspace and binding.workspace == str(workspace):
        count, digest = fingerprint(turns)
        if count == binding.synced_count and digest == binding.synced_digest:
            return HandoffPlan(conversation_id=binding.conversation_id, gemini_dir=binding.gemini_dir)
        if count > binding.synced_count:
            prefix_count, prefix_digest = fingerprint(turns[:binding.synced_count])
            if prefix_count == binding.synced_count and prefix_digest == binding.synced_digest:
                delta = format_context_turns(
                    turns[binding.synced_count:],
                    header="Additional messages occurred in this chat after the resumed Antigravity turn:",
                )
                return HandoffPlan(
                    conversation_id=binding.conversation_id,
                    gemini_dir=binding.gemini_dir,
                    extra_context=delta,
                )
    fallback = format_context_turns(
        turns,
        header="Earlier messages from this same Hermes chat (use as background context for the call):",
    )
    return HandoffPlan(extra_context=fallback)


def _chown_mode(path: Path, uid, gid, mode):
    path.chmod(mode)
    if os.geteuid() == 0 and uid is not None and gid is not None:
        os.chown(path, uid, gid)


def _mkdir(path: Path, uid, gid, mode=0o700):
    path.mkdir(parents=True, exist_ok=True)
    _chown_mode(path, uid, gid, mode)


def _copy_regular(src: Path, dst: Path, uid, gid, mode=0o600):
    info = os.lstat(src)
    if not stat.S_ISREG(info.st_mode):
        return False
    _mkdir(dst.parent, uid, gid)
    shutil.copyfile(src, dst)
    _chown_mode(dst, uid, gid, mode)
    return True


def _backup_sqlite(src: Path, dst: Path, uid, gid):
    info = os.lstat(src)
    if not stat.S_ISREG(info.st_mode):
        raise OSError("Conversation database is not a regular file")
    _mkdir(dst.parent, uid, gid)
    with closing(sqlite3.connect(f"file:{src}?mode=ro", uri=True, timeout=3)) as source, closing(sqlite3.connect(dst)) as target:
        source.backup(target)
    _chown_mode(dst, uid, gid, 0o600)


def _copy_brain_tree(src_root: Path, dst_root: Path, uid, gid):
    try:
        root_info = os.lstat(src_root)
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(root_info.st_mode):
        return
    files_copied = 0
    bytes_copied = 0
    _mkdir(dst_root, uid, gid)
    for dirpath, dirnames, filenames in os.walk(src_root, followlinks=False):
        current = Path(dirpath)
        rel_dir = current.relative_to(src_root)
        target_dir = dst_root / rel_dir
        _mkdir(target_dir, uid, gid)
        dirnames[:] = [name for name in dirnames if not (current / name).is_symlink()]
        for name in filenames:
            src_file = current / name
            try:
                info = os.lstat(src_file)
            except OSError:
                continue
            if not stat.S_ISREG(info.st_mode):
                continue
            if files_copied >= MAX_BRAIN_FILES or bytes_copied + info.st_size > MAX_BRAIN_BYTES:
                return
            shutil.copyfile(src_file, target_dir / name)
            _chown_mode(target_dir / name, uid, gid, 0o600)
            files_copied += 1
            bytes_copied += info.st_size


def _mirror_voice_home(voice_home: Path, call_home: Path, uid, gid):
    for name in LINKED_HOME_DIRS:
        source = voice_home / name
        if source.exists():
            os.symlink(source, call_home / name)

    src_gemini = voice_home / ".gemini"
    dst_gemini = call_home / ".gemini"
    _mkdir(dst_gemini, uid, gid)
    if src_gemini.is_dir():
        for entry in src_gemini.iterdir():
            if entry.name in ("config", "antigravity-cli", "sandbox") or entry.is_symlink():
                continue
            if entry.is_file():
                _copy_regular(entry, dst_gemini / entry.name, uid, gid)

    src_config = src_gemini / "config"
    dst_config = dst_gemini / "config"
    if src_config.is_dir():
        _mkdir(dst_config, uid, gid)
        for entry in src_config.iterdir():
            if entry.is_symlink():
                continue
            if entry.is_file():
                _copy_regular(entry, dst_config / entry.name, uid, gid)

    src_cli = src_gemini / "antigravity-cli"
    dst_cli = dst_gemini / "antigravity-cli"
    _mkdir(dst_cli, uid, gid)
    if src_cli.is_dir():
        for entry in src_cli.iterdir():
            if entry.name in EXCLUDED_CLI_ENTRIES or entry.is_symlink():
                continue
            if entry.name in LINKED_CLI_DIRS and entry.is_dir():
                os.symlink(entry, dst_cli / entry.name)
            elif entry.name == "cache" and entry.is_dir():
                dst_cache = dst_cli / "cache"
                _mkdir(dst_cache, uid, gid)
                for cached in entry.iterdir():
                    if cached.name in EXCLUDED_CACHE_ENTRIES or cached.is_symlink():
                        continue
                    if cached.is_dir():
                        os.symlink(cached, dst_cache / cached.name)
                    elif cached.is_file():
                        _copy_regular(cached, dst_cache / cached.name, uid, gid)
            elif entry.is_file():
                _copy_regular(entry, dst_cli / entry.name, uid, gid)


def stage_call_home(call_dir, voice_home, acp_home, conversation_id, gemini_dir, uid, gid):
    """Create a disposable HOME containing voice auth and a snapshot of one ACP conversation."""
    if not valid_conversation_id(conversation_id) or not valid_gemini_dir(gemini_dir):
        return None
    source_cli = Path(acp_home) / gemini_dir / "antigravity-cli"
    source_db = source_cli / "conversations" / f"{conversation_id}.db"
    if not source_db.exists() or source_db.is_symlink():
        return None

    call_home = Path(call_dir) / "home"
    try:
        _mkdir(call_home, uid, gid)
        _mirror_voice_home(Path(voice_home), call_home, uid, gid)
        dst_cli = call_home / ".gemini" / "antigravity-cli"
        _backup_sqlite(source_db, dst_cli / "conversations" / f"{conversation_id}.db", uid, gid)
        annotation = source_cli / "annotations" / f"{conversation_id}.pbtxt"
        if annotation.exists() and not annotation.is_symlink():
            _copy_regular(annotation, dst_cli / "annotations" / f"{conversation_id}.pbtxt", uid, gid)
        _copy_brain_tree(source_cli / "brain" / conversation_id, dst_cli / "brain" / conversation_id, uid, gid)
        return call_home
    except (OSError, sqlite3.Error):
        shutil.rmtree(call_home, ignore_errors=True)
        return None
