"""Detect and sanitize unreadable inline media in Antigravity conversation DBs."""

from __future__ import annotations

import argparse
from contextlib import closing
from dataclasses import dataclass
import os
from pathlib import Path
import re
import shutil
import sqlite3
import sys
import time

try:
    from .antigravity_session import ACP_GEMINI_DIR, valid_conversation_id
except ImportError:
    ACP_GEMINI_DIR = ".riptide-antigravity"
    _CONVERSATION_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")

    def valid_conversation_id(value):
        return isinstance(value, str) and bool(_CONVERSATION_ID_RE.fullmatch(value))

_POISONED_MEDIA_ERROR_RE = re.compile(
    r"INVALID_ARGUMENT\s*\(\s*code\s*400\s*\)\s*:\s*.*"
    r"(?:file or media data|empty,\s*corrupted,\s*or\s*malformed|unable to process input)",
    re.IGNORECASE | re.DOTALL,
)
_LEADING_ERROR_MARKER_RE = re.compile(
    r"^(?:[\u26a0\ufe0f\u274c]\s*|error:\s*)*INVALID_ARGUMENT\b",
    re.IGNORECASE,
)
_PREFIX_STARTS = (
    "\u26a0\ufe0f INVALID_ARGUMENT",
    "\u26a0 INVALID_ARGUMENT",
    "\u274c INVALID_ARGUMENT",
    "INVALID_ARGUMENT",
    "Error: INVALID_ARGUMENT",
)
_PURE_TRANSIENT_NOT_FOUND_RE = re.compile(
    r"^(?:[\u26a0\ufe0f\u274c]\s*|error:\s*)*NOT_FOUND\s*\(\s*code\s*404\s*\)\s*:\s*"
    r"Requested entity was not found\.?$",
    re.IGNORECASE,
)
_TRANSIENT_NOT_FOUND_PREFIX_STARTS = (
    "\u26a0\ufe0f NOT_FOUND",
    "\u26a0 NOT_FOUND",
    "\u274c NOT_FOUND",
    "NOT_FOUND",
    "Error: NOT_FOUND",
)
_MEDIA_MIME_RE = re.compile(
    r"^(?:application/pdf|image/[a-z0-9.+-]+|audio/[a-z0-9.+-]+|video/[a-z0-9.+-]+)$",
    re.IGNORECASE,
)
_PDF_ENCRYPT_RE = re.compile(rb"/Encrypt(?:\s|/|<|\[|\d)")
_NOTE_MARKER = "[Riptide note:"


@dataclass(frozen=True)
class SanitizeResult:
    db_path: Path
    stripped_steps: tuple[int, ...] = ()
    stripped_count: int = 0
    reasons: tuple[str, ...] = ()
    backup_path: Path | None = None


def is_poisoned_media_error(text: str | None) -> bool:
    if not isinstance(text, str) or not text:
        return False
    return bool(_POISONED_MEDIA_ERROR_RE.search(text))


def is_pure_poisoned_media_reply(text: str | None, tools: dict | list | None = None) -> bool:
    if tools or not isinstance(text, str):
        return False
    stripped = text.strip()
    if not stripped or len(stripped) > 500:
        return False
    return bool(_LEADING_ERROR_MARKER_RE.match(stripped) and is_poisoned_media_error(stripped))


def ends_with_poisoned_media_error(text: str | None) -> bool:
    if not isinstance(text, str) or not text.strip():
        return False
    lines = [line.strip() for line in text.strip().splitlines() if line.strip()]
    if not lines:
        return False
    tail = lines[-1]
    if len(tail) <= 500 and _LEADING_ERROR_MARKER_RE.match(tail) and is_poisoned_media_error(tail):
        return True
    # Also handle multi-line wrapped error messages at the very end.
    tail_block = "\n".join(lines[-3:])
    return bool(
        len(tail_block) <= 500
        and _LEADING_ERROR_MARKER_RE.match(tail_block)
        and is_poisoned_media_error(tail_block)
    )


def could_be_poisoned_media_prefix(text: str | None) -> bool:
    if not isinstance(text, str):
        return False
    stripped = text.lstrip()
    if not stripped:
        return len(text) <= 16
    if len(stripped) > 500:
        return False
    upper = stripped.upper()
    for prefix in _PREFIX_STARTS:
        p_upper = prefix.upper()
        if p_upper.startswith(upper):
            return True
        if upper.startswith(p_upper):
            return True
    return False


def is_pure_transient_not_found_reply(text: str | None) -> bool:
    if not isinstance(text, str):
        return False
    stripped = text.strip()
    if not stripped or len(stripped) > 500:
        return False
    joined = " ".join(line.strip() for line in stripped.splitlines() if line.strip())
    return bool(joined and len(joined) <= 500 and _PURE_TRANSIENT_NOT_FOUND_RE.fullmatch(joined))


def ends_with_transient_not_found_error(text: str | None) -> bool:
    if not isinstance(text, str) or not text.strip():
        return False
    lines = [line.strip() for line in text.strip().splitlines() if line.strip()]
    if not lines:
        return False
    for width in (1, 2, 3):
        if len(lines) < width:
            continue
        candidate = " ".join(lines[-width:])
        if len(candidate) <= 500 and _PURE_TRANSIENT_NOT_FOUND_RE.fullmatch(candidate):
            return True
    return False


def strip_trailing_transient_not_found_error(text: str | None) -> str:
    if not isinstance(text, str) or not text.strip():
        return ""
    raw_lines = text.splitlines()
    while raw_lines and not raw_lines[-1].strip():
        raw_lines.pop()
    non_empty_indices = [idx for idx, line in enumerate(raw_lines) if line.strip()]
    for width in (1, 2, 3):
        if len(non_empty_indices) < width:
            continue
        start_idx = non_empty_indices[-width]
        candidate = " ".join(line.strip() for line in raw_lines[start_idx:] if line.strip())
        if len(candidate) <= 500 and _PURE_TRANSIENT_NOT_FOUND_RE.fullmatch(candidate):
            kept = raw_lines[:start_idx]
            while kept and not kept[-1].strip():
                kept.pop()
            return "\n".join(kept).rstrip()
    return text


def could_be_transient_not_found_prefix(text: str | None) -> bool:
    if not isinstance(text, str):
        return False
    stripped = text.lstrip()
    if not stripped:
        return len(text) <= 16
    if len(stripped) > 200:
        return False
    upper = stripped.upper()
    for prefix in _TRANSIENT_NOT_FOUND_PREFIX_STARTS:
        p_upper = prefix.upper()
        if p_upper.startswith(upper):
            return True
        if upper.startswith(p_upper):
            return True
    return False


def could_be_recoverable_error_prefix(text: str | None) -> bool:
    return could_be_poisoned_media_prefix(text) or could_be_transient_not_found_prefix(text)


def gemini_dir_from_argv(argv) -> str:
    items = list(argv or ())
    for idx, item in enumerate(items):
        if item == "--gemini-dir" and idx + 1 < len(items) and isinstance(items[idx + 1], str) and items[idx + 1]:
            return items[idx + 1]
        if isinstance(item, str) and item.startswith("--gemini-dir="):
            value = item.split("=", 1)[1]
            if value:
                return value
    return ACP_GEMINI_DIR


def conversation_db_path(conversation_id: str | None, *, argv=None, home: str | Path | None = None) -> Path | None:
    if not valid_conversation_id(conversation_id):
        return None
    gemini_dir = gemini_dir_from_argv(argv)
    base_home = Path(home) if home is not None else Path(os.path.expanduser("~"))
    root = Path(gemini_dir) if Path(gemini_dir).is_absolute() else (base_home / gemini_dir)
    return root / "antigravity-cli" / "conversations" / f"{conversation_id}.db"


def _read_varint(buf: bytes, pos: int) -> tuple[int, int]:
    result = 0
    shift = 0
    n = len(buf)
    while True:
        if pos >= n or shift > 63:
            raise ValueError("Truncated or oversized varint")
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not (byte & 0x80):
            return result, pos
        shift += 7


def _encode_varint(value: int) -> bytes:
    if value < 0:
        raise ValueError("Negative varint")
    out = bytearray()
    while True:
        chunk = value & 0x7F
        value >>= 7
        if value:
            out.append(chunk | 0x80)
        else:
            out.append(chunk)
            return bytes(out)


def _parse_fields(buf: bytes) -> list[tuple[int, int, int | bytes]]:
    pos = 0
    n = len(buf)
    fields: list[tuple[int, int, int | bytes]] = []
    while pos < n:
        tag, pos = _read_varint(buf, pos)
        field_num = tag >> 3
        wire_type = tag & 0x7
        if field_num <= 0:
            raise ValueError("Invalid protobuf field number 0")
        if wire_type == 0:
            val, pos = _read_varint(buf, pos)
        elif wire_type == 1:
            if pos + 8 > n:
                raise ValueError("Truncated fixed64")
            val = buf[pos : pos + 8]
            pos += 8
        elif wire_type == 2:
            length, pos = _read_varint(buf, pos)
            if pos + length > n:
                raise ValueError("Truncated length-delimited field")
            val = buf[pos : pos + length]
            pos += length
        elif wire_type == 5:
            if pos + 4 > n:
                raise ValueError("Truncated fixed32")
            val = buf[pos : pos + 4]
            pos += 4
        else:
            raise ValueError(f"Unsupported protobuf wire type {wire_type}")
        fields.append((field_num, wire_type, val))
    return fields


def _encode_fields(fields: list[tuple[int, int, int | bytes]]) -> bytes:
    parts: list[bytes] = []
    for field_num, wire_type, val in fields:
        parts.append(_encode_varint((field_num << 3) | wire_type))
        if wire_type == 0:
            assert isinstance(val, int)
            parts.append(_encode_varint(val))
        elif wire_type in (1, 5):
            assert isinstance(val, (bytes, bytearray))
            parts.append(bytes(val))
        elif wire_type == 2:
            assert isinstance(val, (bytes, bytearray))
            parts.append(_encode_varint(len(val)))
            parts.append(bytes(val))
        else:
            raise ValueError(f"Unsupported wire type {wire_type}")
    return b"".join(parts)


def _extract_media_info(blob: bytes) -> tuple[str, bytes] | None:
    if not blob:
        return None
    try:
        fields = _parse_fields(blob)
    except ValueError:
        return None
    if not fields:
        return None
    f1_values = [val for fn, wt, val in fields if fn == 1 and wt == 2 and isinstance(val, bytes)]
    f2_values = [val for fn, wt, val in fields if fn == 2 and wt == 2 and isinstance(val, bytes)]
    if len(f1_values) != 1 or len(f2_values) > 1:
        return None
    if any(fn > 16 for fn, _, _ in fields):
        return None
    try:
        mime = f1_values[0].decode("ascii")
    except UnicodeDecodeError:
        return None
    if not _MEDIA_MIME_RE.fullmatch(mime):
        return None
    if len(f2_values) == 1:
        return mime.lower(), f2_values[0]
    # Proto3 omits empty bytes fields; treat a Media message without field 2 and
    # without a field 3 URI as an empty inline media payload.
    has_uri = any(fn == 3 and wt == 2 and isinstance(val, bytes) and len(val) > 0 for fn, wt, val in fields)
    if not has_uri:
        return mime.lower(), b""
    return None


def media_invalid_reason(mime_type: str, data: bytes) -> str | None:
    mime = mime_type.lower()
    if len(data) == 0:
        return "empty media data"
    if mime == "application/pdf":
        if b"%PDF-" not in data[:1024]:
            return "malformed PDF header"
        if _PDF_ENCRYPT_RE.search(data):
            return "encrypted/password-protected PDF"
        return None
    if mime == "image/png":
        return None if data.startswith(b"\x89PNG\r\n\x1a\n") else "malformed PNG header"
    if mime in ("image/jpeg", "image/jpg"):
        return None if data.startswith(b"\xff\xd8\xff") else "malformed JPEG header"
    if mime == "image/gif":
        return None if (data.startswith(b"GIF87a") or data.startswith(b"GIF89a")) else "malformed GIF header"
    if mime == "image/webp":
        return None if (len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP") else "malformed WebP header"
    return None


def _strip_media_from_message(
    buf: bytes,
    *,
    predicate,
    depth: int = 0,
    max_depth: int = 6,
) -> tuple[bytes, list[tuple[str, str]]]:
    try:
        fields = _parse_fields(buf)
    except ValueError:
        return buf, []

    out_fields: list[tuple[int, int, int | bytes]] = []
    direct_stripped: list[tuple[str, str]] = []
    nested_stripped: list[tuple[str, str]] = []
    changed = False

    for fn, wt, val in fields:
        if wt == 2 and isinstance(val, bytes):
            media = _extract_media_info(val)
            if media is not None:
                mime, data = media
                reason = predicate(mime, data)
                if reason:
                    direct_stripped.append((mime, str(reason)))
                    changed = True
                    continue
                out_fields.append((fn, wt, val))
                continue
            if depth < max_depth and len(val) > 4:
                new_val, sub_stripped = _strip_media_from_message(
                    val, predicate=predicate, depth=depth + 1, max_depth=max_depth,
                )
                if sub_stripped:
                    nested_stripped.extend(sub_stripped)
                    changed = True
                    out_fields.append((fn, wt, new_val))
                    continue
        out_fields.append((fn, wt, val))

    if not changed:
        return buf, []

    if direct_stripped:
        # When stripping inline media from a tool response that has a UTF-8 text
        # summary in field 1 (e.g. "Showing binary file of type application/pdf"),
        # append a short note so the model knows not to call read_file on it again.
        summary_parts = ", ".join(f"{mime} ({reason})" for mime, reason in direct_stripped)
        note = (
            f"\n{_NOTE_MARKER} removed inline media {summary_parts} because the model "
            "rejected it as unreadable. Do not call read_file on this binary again; "
            "inspect or decrypt it with a command-line tool or ask the user.]"
        )
        for idx, (fn, wt, val) in enumerate(out_fields):
            if fn == 1 and wt == 2 and isinstance(val, bytes):
                try:
                    text = val.decode("utf-8")
                except UnicodeDecodeError:
                    continue
                if text.isprintable() or "\n" in text:
                    if _NOTE_MARKER not in text:
                        out_fields[idx] = (fn, wt, (text + note).encode("utf-8"))
                    break

    return _encode_fields(out_fields), direct_stripped + nested_stripped


def sanitize_step_payload(payload: bytes, *, strip_any_media: bool = False) -> tuple[bytes, list[tuple[str, str]]]:
    if not isinstance(payload, (bytes, bytearray)) or not payload:
        return bytes(payload or b""), []
    raw = bytes(payload)
    predicate = (
        (lambda _mime, _data: "rejected by model (INVALID_ARGUMENT 400)")
        if strip_any_media
        else media_invalid_reason
    )
    return _strip_media_from_message(raw, predicate=predicate)


def sanitize_conversation_db(
    db_path: Path | str | None,
    *,
    strip_latest_fallback: bool = False,
    backup: bool = False,
) -> SanitizeResult:
    if db_path is None:
        return SanitizeResult(Path(""))
    path = Path(db_path)
    if not path.is_file():
        return SanitizeResult(path)

    updates: list[tuple[int, bytes, list[tuple[str, str]]]] = []
    try:
        with closing(sqlite3.connect(str(path), timeout=5.0)) as con:
            rows = con.execute(
                "SELECT idx, step_payload FROM steps WHERE step_payload IS NOT NULL ORDER BY idx ASC"
            ).fetchall()
            for idx, blob in rows:
                if not isinstance(blob, (bytes, bytearray)):
                    continue
                new_blob, stripped = sanitize_step_payload(bytes(blob), strip_any_media=False)
                if stripped:
                    updates.append((int(idx), new_blob, stripped))

            if not updates and strip_latest_fallback:
                for idx, blob in reversed(rows):
                    if not isinstance(blob, (bytes, bytearray)):
                        continue
                    new_blob, stripped = sanitize_step_payload(bytes(blob), strip_any_media=True)
                    if stripped:
                        updates.append((int(idx), new_blob, stripped))
                        break

            if not updates:
                return SanitizeResult(path)

            backup_path: Path | None = None
            if backup:
                backup_path = path.with_name(f"{path.name}.bak.{int(time.time())}")
                shutil.copy2(path, backup_path)
                os.chmod(backup_path, 0o600)

            con.execute("BEGIN IMMEDIATE")
            try:
                for idx, new_blob, _ in updates:
                    con.execute("UPDATE steps SET step_payload = ? WHERE idx = ?", (sqlite3.Binary(new_blob), idx))
                con.commit()
            except BaseException:
                con.rollback()
                raise
    except (OSError, sqlite3.Error):
        return SanitizeResult(path)

    stripped_steps = tuple(idx for idx, _, _ in updates)
    reasons = tuple(f"{mime}: {reason}" for _, _, items in updates for mime, reason in items)
    return SanitizeResult(
        db_path=path,
        stripped_steps=stripped_steps,
        stripped_count=len(reasons),
        reasons=reasons,
        backup_path=backup_path,
    )


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("db_path", type=Path, help="Path to an Antigravity conversation SQLite .db file")
    parser.add_argument("--strip-latest-fallback", action="store_true",
                        help="Strip the most recent inline media step if no specific invalid media signature matched")
    parser.add_argument("--backup", action="store_true",
                        help="Write a timestamped .bak copy before modifying the database")
    args = parser.parse_args(argv)
    result = sanitize_conversation_db(
        args.db_path,
        strip_latest_fallback=args.strip_latest_fallback,
        backup=args.backup,
    )
    if result.stripped_count:
        print(
            f"Sanitized {result.db_path}: stripped {result.stripped_count} media blob(s) "
            f"from step(s) {list(result.stripped_steps)} ({'; '.join(result.reasons)})"
        )
        if result.backup_path:
            print(f"Backup written to: {result.backup_path}")
    else:
        print(f"No unreadable inline media found in {result.db_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
