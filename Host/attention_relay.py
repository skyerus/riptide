import argparse
import base64
import hashlib
import hmac
import json
import logging
import os
import re
import stat
import tempfile
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote


MAX_DEVICES = 8
MAX_EVENTS = 250
WORKSPACE_ID = r"[A-Za-z0-9._-]{1,160}"
CHAT_ID = r"[A-Za-z0-9._:-]{1,240}"
UUID_PATTERN = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
CALL_MUTE_SECONDS = 120
HOLD_SECONDS = 600
APNS_ALERT_EXPIRATION_SECONDS = 24 * 60 * 60
MAX_DELIVERY_RETRIES = 6
MAX_FLUSH_ATTEMPTS = 8
PRESENCE_SECONDS = 45
FOCUS_GRACE_SECONDS = 12
INBOX_SECONDS = 3600
LIVE_ACTIVITY_NAME = "AgentActivity"
LIVE_ACTIVITY_STALE_SECONDS = 10 * 60
LIVE_ACTIVITY_DISMISS_SECONDS = 5 * 60
LIVE_ACTIVITY_MAX_BYTES = 4096
LIVE_ACTIVITY_MAX_ROWS = 5
LIVE_ACTIVITY_TERMINAL_TTL_SECONDS = 15 * 60
LIVE_ACTIVITY_PHASE_PRIORITY = {
    "waiting_for_approval": 0,
    "waiting_for_input": 0,
    "failed": 1,
    "starting": 2,
    "running": 2,
    "completed": 3,
    "stale": 3,
}
LIVE_ACTIVITY_PHASE_STATUS = {
    "waiting_for_approval": "Approval",
    "waiting_for_input": "Input",
    "failed": "Failed",
    "starting": "Connecting",
    "running": "Working",
    "completed": "Done",
    "stale": "Out of date",
}
REASONS = {
    "approval": "Approval needed",
    "input": "Waiting for your input",
    "reply": "Reply ready",
}


def truncate_live_text(value, max_length):
    text = (value or "").strip()
    if len(text) <= max_length:
        return text
    if max_length <= 3:
        return text[:max_length]
    return text[: max_length - 3].rstrip() + "..."


def live_activity_deep_link(workspace, chat):
    if not workspace or not chat:
        return "/"
    return f"/thread?workspace={quote(workspace, safe='')}&chat={quote(chat, safe='')}"


def build_live_activity_aggregate(workspace, rows, now):
    now_iso = datetime.fromtimestamp(now, tz=timezone.utc).isoformat().replace("+00:00", "Z")
    active = []
    recent_terminal = []
    for row in rows:
        phase = row.get("phase")
        if phase not in LIVE_ACTIVITY_PHASE_STATUS:
            continue
        updated = float(row.get("updatedAt", now))
        if phase in ("completed", "failed"):
            if 0 <= now - updated <= LIVE_ACTIVITY_TERMINAL_TTL_SECONDS:
                recent_terminal.append(row)
        else:
            active.append(row)

    def format_row(row):
        phase = row["phase"]
        updated = float(row.get("updatedAt", now))
        updated_iso = datetime.fromtimestamp(updated, tz=timezone.utc).isoformat().replace("+00:00", "Z")
        return {
            "environmentId": workspace,
            "threadId": row["chat"],
            "projectTitle": truncate_live_text(row.get("projectTitle") or "Agent", 120),
            "threadTitle": truncate_live_text(row.get("threadTitle") or "Main Chat", 120),
            "modelTitle": truncate_live_text(row.get("modelTitle") or "", 120),
            "phase": phase,
            "status": LIVE_ACTIVITY_PHASE_STATUS[phase],
            "updatedAt": updated_iso,
            "deepLink": live_activity_deep_link(workspace, row["chat"]),
        }

    recent_terminal.sort(key=lambda r: float(r.get("updatedAt", 0)), reverse=True)
    if not active:
        if not recent_terminal:
            return None
        newest = recent_terminal[0]
        return {
            "title": "Riptide",
            "subtitle": "Agent work failed" if newest["phase"] == "failed" else "Agent work completed",
            "activeCount": 0,
            "updatedAt": now_iso,
            "activities": [format_row(r) for r in recent_terminal[:LIVE_ACTIVITY_MAX_ROWS]],
        }

    active.sort(key=lambda r: (LIVE_ACTIVITY_PHASE_PRIORITY.get(r["phase"], 3), -float(r.get("updatedAt", 0))))
    displayed = active[:LIVE_ACTIVITY_MAX_ROWS]
    if len(displayed) < LIVE_ACTIVITY_MAX_ROWS:
        active_chats = {r["chat"] for r in displayed}
        for row in recent_terminal:
            if row["chat"] not in active_chats:
                displayed.append(row)
                if len(displayed) == LIVE_ACTIVITY_MAX_ROWS:
                    break
    return {
        "title": "Riptide",
        "subtitle": "Agent work in progress",
        "activeCount": len(active),
        "updatedAt": now_iso,
        "activities": [format_row(r) for r in displayed],
    }


def fit_live_activity_payload(event_kind, state_payload, now, alert=None):
    timestamp = int(now)

    def make_payload(state, current_alert):
        aps = {"timestamp": timestamp, "event": event_kind}
        if state is not None:
            aps["content-state"] = {
                "name": LIVE_ACTIVITY_NAME,
                "props": json.dumps(state, separators=(",", ":"), ensure_ascii=False),
            }
        if current_alert:
            aps["alert"] = {
                "title": current_alert["title"],
                "body": current_alert["body"],
                "sound": "default",
            }
        if event_kind == "end":
            aps["dismissal-date"] = timestamp + (LIVE_ACTIVITY_DISMISS_SECONDS if state is not None else 15)
        else:
            aps["stale-date"] = timestamp + LIVE_ACTIVITY_STALE_SECONDS
        return {"aps": aps}

    payload = make_payload(state_payload, alert)
    if state_payload is None:
        return payload

    def fits(candidate):
        return len(json.dumps(candidate, separators=(",", ":"), ensure_ascii=False).encode("utf-8")) <= LIVE_ACTIVITY_MAX_BYTES

    activities = state_payload.get("activities") or []
    row_count = len(activities)
    max_text = 120
    while not fits(payload) and (row_count > 0 or max_text > 8):
        if max_text > 8:
            max_text = max(8, int(max_text * 0.8))
        else:
            row_count -= 1
            max_text = 120
        trimmed_state = {
            **state_payload,
            "activities": [
                {
                    **row,
                    "projectTitle": truncate_live_text(row.get("projectTitle", ""), max_text),
                    "threadTitle": truncate_live_text(row.get("threadTitle", ""), max_text),
                    "modelTitle": truncate_live_text(row.get("modelTitle", ""), max_text),
                }
                for row in activities[:row_count]
            ],
        }
        trimmed_alert = (
            {
                "title": truncate_live_text(alert["title"], max_text),
                "body": truncate_live_text(alert["body"], max_text),
            }
            if alert
            else None
        )
        payload = make_payload(trimmed_state, trimmed_alert)
    return payload


_CARD_LANGUAGES = frozenset({
    "shopping",
    "products",
    "purchase-approval",
    "signet-connect",
    "signet-cron-mandate",
    "action-card",
    "job-card",
    "demo",
})
_HTML_COMMENT_RE = re.compile(r"<!--[\s\S]*?-->")
_TABLE_SEPARATOR_RE = re.compile(r"^\|?\s*:?-{2,}:?\s*(?:\|\s*:?-{2,}:?\s*)+\|?$")
_BACKSLASH_ESCAPE_RE = re.compile(r"\\([\\`*_{}\[\]()#+\-.!~|>])")
_URL_PART = r"(?:<[^>\r\n]+>|[^()\s]+(?:\([^()\s]*\)[^()\s]*)*)(?:\s+(?:\"[^\"\r\n]*\"|'[^'\r\n]*'))?"
_INLINE_IMAGE_RE = re.compile(rf"!\[([^\]]*)\]\(\s*{_URL_PART}\s*\)")
_REF_IMAGE_RE = re.compile(r"!\[([^\]]*)\]\[[^\]]*\]")
_INLINE_LINK_RE = re.compile(rf"\[([^\]]+)\]\(\s*{_URL_PART}\s*\)")
_REF_LINK_RE = re.compile(r"\[([^\]]+)\]\[[^\]]*\]")
_AUTOLINK_RE = re.compile(
    r"<((?:https?://|mailto:)[^\s>]+|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})>",
    re.IGNORECASE,
)
_HTML_BREAK_RE = re.compile(r"<br\s*/?>", re.IGNORECASE)
_HTML_INLINE_TAG_RE = re.compile(
    r"</?(?:a|b|code|del|em|i|ins|kbd|mark|p|s|small|span|strong|sub|sup|u)(?:\s+[^>]*)?/?>",
    re.IGNORECASE,
)
_TRIPLE_ASTERISK_RE = re.compile(r"(?<!\*)\*\*\*(?!\s)(.+?)(?<!\s)\*\*\*(?!\*)")
_TRIPLE_UNDERSCORE_RE = re.compile(r"(?<!\w)___(?!\s)(.+?)(?<!\s)___(?!\w)")
_BOLD_ASTERISK_RE = re.compile(r"(?<!\*)\*\*(?!\s)(.+?)(?<!\s)\*\*(?!\*)")
_BOLD_UNDERSCORE_RE = re.compile(r"(?<!\w)__(?!\s)(.+?)(?<!\s)__(?!\w)")
_STRIKETHROUGH_RE = re.compile(r"~~(?!\s)(.+?)(?<!\s)~~")
_ITALIC_ASTERISK_RE = re.compile(r"(?<!\*)\*(?!\s)(.+?)(?<!\s)\*(?!\*)")
_ITALIC_UNDERSCORE_RE = re.compile(r"(?<!\w)_(?!\s)(.+?)(?<!\s)_(?!\w)")
_WS_RUN_RE = re.compile(r"[ \t\u00A0]+")
_CRON_QUOTED_RE = re.compile(
    r'^\[(?:cronjob|cron job|scheduled job|scheduled task)\s+"((?:\\.|[^"\\])+)"[^\]]*\]',
    re.IGNORECASE,
)
_CRON_OPENCLAW_RE = re.compile(r"^\[cron:([A-Za-z0-9][A-Za-z0-9_.:-]{0,127})(?:\s+([^\]]+))?\]", re.IGNORECASE)
_CRON_RIPTIDE_RE = re.compile(r"^\[riptide (?:cron|job):\s+([^\]]+)\]$", re.IGNORECASE)
_CRON_HEADING_RE = re.compile(r"^#{1,2}\s+cron\s+job:\s*.*$", re.IGNORECASE)
_CRON_BOLD_META_RE = re.compile(r"^\*\*[^*]+:\*\*\s*.+$")


def _truncate_preview(text, max_length=180):
    if len(text) <= max_length:
        return text
    return text[: max_length - 1].rstrip() + "…"


def _normalize_whitespace(text):
    return _WS_RUN_RE.sub(" ", text).strip()


def _is_thematic_or_setext_rule(line):
    stripped = line.replace(" ", "").replace("\t", "")
    return len(stripped) >= 3 and stripped[0] in "-*_=" and all(ch == stripped[0] for ch in stripped)


def _strip_trailing_atx_hashes(text):
    result = text.strip(" \t")
    if not result.endswith("#"):
        return result
    without_hashes = result.rstrip("#")
    if not without_hashes:
        return ""
    if without_hashes[-1] in (" ", "\t"):
        return without_hashes.strip(" \t")
    return result


def _parse_fence_opener(line):
    content = line[:-1] if line.endswith("\r") else line
    cursor = 0
    while cursor < len(content) and content[cursor] == " " and cursor < 3:
        cursor += 1
    if cursor >= len(content) or content[cursor] not in ("`", "~"):
        return None
    fence_char = content[cursor]
    end = cursor
    while end < len(content) and content[end] == fence_char:
        end += 1
    length = end - cursor
    if length < 3:
        return None
    info = content[end:]
    if fence_char == "`" and "`" in info:
        return None
    parts = info.strip().split()
    language = parts[0].lower() if parts else ""
    return fence_char, length, language


def _is_fence_closer(line, fence_char, min_length):
    content = line[:-1] if line.endswith("\r") else line
    cursor = 0
    while cursor < len(content) and content[cursor] == " " and cursor < 3:
        cursor += 1
    end = cursor
    while end < len(content) and content[end] == fence_char:
        end += 1
    if end - cursor < min_length:
        return False
    return content[end:].strip(" \t") == ""


def _extract_inline_code_spans(text, protect):
    if "`" not in text:
        return text
    output = []
    cursor = 0
    length = len(text)
    while cursor < length:
        open_start = text.find("`", cursor)
        if open_start == -1:
            output.append(text[cursor:])
            break
        output.append(text[cursor:open_start])
        open_end = open_start
        while open_end < length and text[open_end] == "`":
            open_end += 1
        ticks = open_end - open_start
        search = open_end
        closing = None
        while search < length:
            cand_start = text.find("`", search)
            if cand_start == -1:
                break
            cand_end = cand_start
            while cand_end < length and text[cand_end] == "`":
                cand_end += 1
            if cand_end - cand_start == ticks:
                closing = (cand_start, cand_end)
                break
            search = cand_end
        if closing is not None:
            content = text[open_end:closing[0]]
            if len(content) >= 2 and content[0] == " " and content[-1] == " " and content.strip(" "):
                content = content[1:-1]
            output.append(protect(content))
            cursor = closing[1]
        else:
            output.append(text[open_start:open_end])
            cursor = open_end
    return "".join(output)


def _render_inline_markdown(text):
    result = text.strip()
    if not result:
        return ""
    sentinel = "\uE000"
    while sentinel in result:
        sentinel += "\uE001"
    protected = []

    def protect(value):
        token = f"{sentinel}{len(protected)}{sentinel}"
        protected.append(value)
        return token

    result = _extract_inline_code_spans(result, protect)
    result = _BACKSLASH_ESCAPE_RE.sub(lambda m: protect(m.group(1)), result)
    result = _INLINE_IMAGE_RE.sub(lambda m: m.group(1), result)
    result = _REF_IMAGE_RE.sub(lambda m: m.group(1), result)
    result = _INLINE_LINK_RE.sub(lambda m: m.group(1), result)
    result = _REF_LINK_RE.sub(lambda m: m.group(1), result)
    result = _AUTOLINK_RE.sub(
        lambda m: m.group(1)[7:] if m.group(1).lower().startswith("mailto:") else m.group(1),
        result,
    )
    result = _HTML_BREAK_RE.sub(" ", result)
    result = _HTML_INLINE_TAG_RE.sub("", result)

    for _ in range(3):
        before = result
        result = _TRIPLE_ASTERISK_RE.sub(r"\1", result)
        result = _TRIPLE_UNDERSCORE_RE.sub(r"\1", result)
        result = _BOLD_ASTERISK_RE.sub(r"\1", result)
        result = _BOLD_UNDERSCORE_RE.sub(r"\1", result)
        result = _STRIKETHROUGH_RE.sub(r"\1", result)
        result = _ITALIC_ASTERISK_RE.sub(r"\1", result)
        result = _ITALIC_UNDERSCORE_RE.sub(r"\1", result)
        if result == before:
            break

    result = result.replace("**", "").replace("~~", "").replace("`", "")
    if "&" in result:
        for entity, replacement in (
            ("&nbsp;", " "),
            ("&quot;", '"'),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&amp;", "&"),
        ):
            result = result.replace(entity, replacement)
    for idx in range(len(protected) - 1, -1, -1):
        result = result.replace(f"{sentinel}{idx}{sentinel}", protected[idx])
    return _normalize_whitespace(result)


def _render_block_line(raw_line):
    line = (raw_line[:-1] if raw_line.endswith("\r") else raw_line).strip()
    if not line or _is_thematic_or_setext_rule(line) or _TABLE_SEPARATOR_RE.match(line):
        return None
    checkbox_prefix = ""
    while line:
        if line.startswith(">"):
            line = line[1:].lstrip(" \t")
            if _is_thematic_or_setext_rule(line) or _TABLE_SEPARATOR_RE.match(line):
                return None
            continue
        if line.startswith("#"):
            hashes = len(line) - len(line.lstrip("#"))
            if hashes <= 6:
                rest = line[hashes:]
                if not rest:
                    return None
                if rest[0] in (" ", "\t"):
                    line = _strip_trailing_atx_hashes(rest.lstrip(" \t"))
                    continue
        if len(line) >= 2 and line[0] in ("-", "*", "+") and line[1] in (" ", "\t"):
            rest = line[1:].lstrip(" \t")
            if len(rest) >= 3 and rest[0] == "[" and rest[1] in (" ", "x", "X") and rest[2] == "]" and (
                len(rest) == 3 or rest[3] in (" ", "\t")
            ):
                if rest[1] in ("x", "X") and not checkbox_prefix:
                    checkbox_prefix = "✓ "
                line = rest[3:].lstrip(" \t")
                continue
            line = rest
            continue
        break
    if not line or _is_thematic_or_setext_rule(line) or _TABLE_SEPARATOR_RE.match(line):
        return None
    if "|" in line and (line.startswith("|") or line.endswith("|") or line.count("|") >= 2):
        inner = line[1:] if line.startswith("|") else line
        inner = inner[:-1] if inner.endswith("|") else inner
        cells = [cell.strip() for cell in inner.split("|")]
        if len(cells) >= 2:
            rendered_cells = [c for c in (_render_inline_markdown(cell) for cell in cells) if c]
            if not rendered_cells:
                return None
            rendered = " · ".join(rendered_cells)
        else:
            rendered = _render_inline_markdown(line)
    else:
        rendered = _render_inline_markdown(line)
    combined = _normalize_whitespace(checkbox_prefix + rendered)
    return combined or None


def _card_block_fallback(language, body):
    if language not in _CARD_LANGUAGES:
        return None
    try:
        parsed = json.loads(body.strip())
    except (ValueError, TypeError):
        return None
    if language in ("shopping", "products"):
        if isinstance(parsed, dict):
            title = parsed.get("title")
            items = parsed.get("items")
            if isinstance(title, str) and title.strip():
                return _render_inline_markdown(title)
            if isinstance(items, list) and items and isinstance(items[0], dict):
                first = items[0].get("title")
                if isinstance(first, str) and first.strip():
                    return _render_inline_markdown(first)
                return "Product options"
            return None
        if isinstance(parsed, list) and parsed and isinstance(parsed[0], dict):
            first = parsed[0].get("title")
            return _render_inline_markdown(first) if isinstance(first, str) and first.strip() else "Product options"
        return None
    if not isinstance(parsed, dict):
        return None
    if language == "purchase-approval":
        mandate_id = parsed.get("mandate_id") or parsed.get("mandateId")
        return "Purchase approval requested" if isinstance(mandate_id, str) and mandate_id.strip() else None
    if language == "signet-connect":
        integration = parsed.get("integration") or parsed.get("integration_id") or parsed.get("integrationId") or parsed.get("provider")
        if not isinstance(integration, str) or not integration.strip():
            return None
        label = parsed.get("label")
        name = label.strip() if isinstance(label, str) and label.strip() else integration.strip()
        return _render_inline_markdown(f"Connect {name}")
    if language == "signet-cron-mandate":
        job_id = parsed.get("job_id") or parsed.get("jobId")
        if not isinstance(job_id, str) or not job_id.strip():
            return None
        name = parsed.get("name") or parsed.get("title") or job_id
        return _render_inline_markdown(str(name))
    if language == "action-card":
        title = parsed.get("title")
        return _render_inline_markdown(title) if isinstance(title, str) and title.strip() else None
    if language == "job-card":
        name = parsed.get("name")
        return _render_inline_markdown(name) if isinstance(name, str) and name.strip() else None
    if language == "demo":
        title = parsed.get("title")
        return _render_inline_markdown(title) if isinstance(title, str) and title.strip() else None
    return None


def _strip_cron_output_header(raw_body):
    normalized = raw_body.replace("\r\n", "\n").replace("\r", "\n").strip()
    if normalized.startswith("---\n"):
        end = normalized.find("\n---\n", 4)
        if end != -1:
            normalized = normalized[end + 5 :].strip()
        elif normalized.endswith("\n---"):
            return ""
    lines = normalized.split("\n")
    idx = 0
    while idx < len(lines) and not lines[idx].strip():
        idx += 1
    if idx < len(lines) and _CRON_HEADING_RE.match(lines[idx].strip()):
        idx += 1
        while idx < len(lines):
            cur = lines[idx].strip()
            if not cur or _CRON_BOLD_META_RE.match(cur):
                idx += 1
                continue
            if _is_thematic_or_setext_rule(cur):
                idx += 1
            break
        return "\n".join(lines[idx:]).strip()
    return normalized


def _parse_cron_invocation_preview(raw_text):
    normalized = raw_text.replace("\r\n", "\n").replace("\r", "\n").strip()
    if not normalized.startswith("["):
        return None
    first_line, sep, rest = normalized.partition("\n")
    job_name = None
    m = _CRON_QUOTED_RE.match(first_line)
    if m:
        job_name = re.sub(r"\\(.)", r"\1", m.group(1)).strip()
        tail = first_line[m.end() :].strip()
        raw_body = (tail + ("\n" + rest if rest else "")).strip() if tail else rest.strip()
    else:
        m = _CRON_OPENCLAW_RE.match(first_line)
        if m:
            job_id = m.group(1)
            raw_name = (m.group(2) or "").strip()
            if len(raw_name) >= 2 and raw_name[0] == '"' and raw_name[-1] == '"':
                raw_name = raw_name[1:-1].strip()
            job_name = raw_name or f"Job {job_id[:8]}"
            tail = first_line[m.end() :].strip()
            raw_body = (tail + ("\n" + rest if rest else "")).strip() if tail else rest.strip()
        else:
            m = _CRON_RIPTIDE_RE.match(first_line)
            if m:
                inner = m.group(1)
                name_match = re.search(r'name="((?:\\.|[^"\\])+)"', inner)
                id_match = re.search(r"\bid=([A-Za-z0-9][A-Za-z0-9_.:-]{0,127})\b", inner)
                if name_match:
                    job_name = re.sub(r"\\(.)", r"\1", name_match.group(1)).strip()
                elif id_match:
                    job_name = f"Job {id_match.group(1)[:8]}"
                raw_body = rest.strip()
            else:
                return None
    if not job_name:
        return None
    job_name = _normalize_whitespace(job_name)[:160]
    cleaned_body = _strip_cron_output_header(raw_body) if raw_body else ""
    line = _plain_text_line(cleaned_body) if cleaned_body else None
    if line:
        return _truncate_preview(f"{job_name}: {line}")
    return _truncate_preview(f"Scheduled run · {job_name}")


def _swallowed_card_recovery(lines, open_idx, close_idx):
    """If an unclosed card fence swallowed prose and a valid inner card, return `(inner_idx, prose_lines)`."""
    inner_openers = []
    for pos in range(open_idx + 1, close_idx):
        parsed = _parse_fence_opener(lines[pos])
        if parsed is not None and parsed[2] in _CARD_LANGUAGES:
            inner_openers.append((pos, parsed))
    if not inner_openers:
        return None
    has_valid_inner = False
    for pos, (f_char, f_len, f_lang) in reversed(inner_openers):
        if _is_fence_closer(lines[close_idx], f_char, f_len):
            if _card_block_fallback(f_lang, "\n".join(lines[pos + 1 : close_idx])) is not None:
                has_valid_inner = True
                break
    if not has_valid_inner:
        return None
    first_inner = inner_openers[0][0]
    prefix = lines[open_idx + 1 : first_inner]
    cursor = 0
    while cursor < len(prefix) and not prefix[cursor].strip():
        cursor += 1
    if cursor >= len(prefix):
        return (first_inner, [])
    first_stripped = prefix[cursor].strip()
    if not first_stripped.startswith(("{", "[")):
        return (first_inner, prefix[cursor:])
    # Skip aborted JSON lines until the first non-JSON prose line.
    saw_blank = False
    for offset in range(cursor, len(prefix)):
        raw = prefix[offset]
        stripped = raw.strip()
        if not stripped:
            saw_blank = True
            continue
        if saw_blank:
            if not raw.startswith((" ", "\t")) and not stripped.startswith(("{", "[", "}", "]")):
                return (first_inner, prefix[offset:])
        if not stripped.startswith(("{", "[", "}", "]", '"', ",")) and not re.match(r"^-?\d|^(?:true|false|null)\b", stripped):
            return (first_inner, prefix[offset:])
        saw_blank = False
    return (first_inner, [])


def _plain_text_line(raw_text):
    if not raw_text:
        return None
    normalized = raw_text.replace("\r\n", "\n").replace("\r", "\n")
    cleaned_comments = _HTML_COMMENT_RE.sub("", normalized) if "<!--" in normalized else normalized
    lines = cleaned_comments.split("\n")
    fallback_card = None
    saw_image = False
    idx = 0
    while idx < len(lines):
        line = lines[idx]
        opener = _parse_fence_opener(line)
        if opener is not None:
            fence_char, fence_len, language = opener
            closing_idx = None
            body_lines = []
            scan = idx + 1
            while scan < len(lines):
                if _is_fence_closer(lines[scan], fence_char, fence_len):
                    closing_idx = scan
                    break
                body_lines.append(lines[scan])
                scan += 1
            if closing_idx is not None:
                card_summary = _card_block_fallback(language, "\n".join(body_lines))
                if card_summary is not None:
                    if fallback_card is None and card_summary:
                        fallback_card = card_summary
                    idx = closing_idx + 1
                    continue
                if language in _CARD_LANGUAGES:
                    recovered = _swallowed_card_recovery(lines, idx, closing_idx)
                    if recovered is not None:
                        inner_idx, prose_lines = recovered
                        for prose_line in prose_lines:
                            rendered = _render_block_line(prose_line)
                            if rendered:
                                return _truncate_preview(rendered)
                        idx = inner_idx
                        continue
                for code_line in body_lines:
                    cleaned_code = _normalize_whitespace(code_line[:-1] if code_line.endswith("\r") else code_line)
                    if cleaned_code:
                        return _truncate_preview(cleaned_code)
                idx = closing_idx + 1
                continue
            if language in _CARD_LANGUAGES:
                break
            idx += 1
            continue
        if not saw_image and (_INLINE_IMAGE_RE.search(line) or _REF_IMAGE_RE.search(line)):
            saw_image = True
        rendered = _render_block_line(line)
        if rendered:
            return _truncate_preview(rendered)
        idx += 1
    if fallback_card:
        return _truncate_preview(fallback_card)
    if saw_image:
        return "Sent an image"
    return None


def reply_preview(text):
    if not isinstance(text, str):
        return None
    preview = _parse_cron_invocation_preview(text)
    if preview is None:
        preview = _plain_text_line(text)
    if not preview:
        return None
    return preview.encode("utf-8", errors="replace").decode("utf-8")


def read_secret(path):
    file = Path(path)
    permissions = file.stat().st_mode
    if not stat.S_ISREG(permissions) or permissions & 0o077:
        raise ValueError("Credential files must be private regular files (mode 0600).")
    return file.read_text(encoding="utf-8").strip()


def valid(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def token_from(path):
    value = read_secret(path)
    if not valid(value, r"[A-Za-z0-9_.~+/=-]{32,512}"):
        raise ValueError("Use a long random relay token.")
    return value


def atomic_json(path, contents):
    descriptor, temporary = tempfile.mkstemp(prefix=".riptide-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(contents, stream)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


@dataclass(frozen=True)
class AttentionEvent:
    workspace: str
    chat: str
    reason: str
    event_id: str
    preview: str | None = None
    reply_row: int | None = None

    @property
    def target(self):
        return (self.workspace, self.chat, self.reason)

    @property
    def delivery_target(self):
        return (*self.target, self.event_id) if self.reason == "reply" else self.target

    @classmethod
    def parse(cls, body):
        workspace, chat, reason, event_id = (body.get(key) for key in ("workspace", "chat", "reason", "eventID"))
        if (not valid(workspace, WORKSPACE_ID)
                or not valid(chat, CHAT_ID)
                or not isinstance(reason, str) or reason not in REASONS
                or not valid(event_id, r"[A-Za-z0-9._:-]{1,160}")):
            raise ValueError("Invalid event identifiers.")
        preview = reply_preview(body.get("preview")) if reason == "reply" else None
        row = body.get("replyRow")
        return cls(workspace, chat, reason, event_id, preview,
                   row if reason == "reply" and type(row) is int and 0 < row < 2**63 else None)


class AttentionState:
    def __init__(self, *, send=None, send_live_activity=None, device_file=None, clock=time.time):
        self.send = send
        self.send_live_activity = send_live_activity
        self.device_file = device_file
        self.clock = clock
        self.presence = {}
        self.devices = {}
        self.pending = {}
        self.seen = {}
        self.inbox = {}
        self.reply_receipts = {}
        self._inflight_deliveries = set()
        if device_file and device_file.exists():
            for row in json.loads(read_secret(device_file)).values():
                self.register(row, save=False)
                mute = row.get("callReplyMute")
                if row["id"] in self.devices and isinstance(mute, dict) and mute.get("expires", 0) > self.clock():
                    self.devices[row["id"]]["callReplyMute"] = mute

    def report_presence(self, body):
        workspace = body.get("workspace")
        if not valid(workspace, WORKSPACE_ID):
            raise ValueError("Presence must name a paired workspace.")
        if type(body.get("active")) is not bool:
            raise ValueError("Presence must be an explicit boolean.")
        now = self.clock()
        self.presence = {key: row for key, row in self.presence.items() if now - row[0] <= PRESENCE_SECONDS}
        previous = self.presence.get(workspace)
        if previous is None and len(self.presence) >= 100:
            oldest = min(self.presence, key=lambda key: self.presence[key][0])
            self.presence.pop(oldest)
        active = body["active"]
        self.presence[workspace] = (now, active, now if active else (previous[2] if previous else None))

    def effective_presence(self, workspace):
        sample = self.presence.get(workspace)
        now = self.clock()
        if sample is None or not 0 <= now - sample[0] <= PRESENCE_SECONDS:
            return None
        observed, active, last_active = sample
        if not active and last_active is not None and 0 <= now - last_active < FOCUS_GRACE_SECONDS:
            return {"active": True, "observedAt": last_active}
        return {"active": active, "observedAt": observed}

    def latest_presence(self):
        fresh = (self.effective_presence(workspace) for workspace in self.presence)
        return max((sample for sample in fresh if sample is not None),
                   key=lambda sample: (sample["active"], sample["observedAt"]), default=None)

    def register(self, body, *, save=True):
        device, token, environment, policy = (body.get(key) for key in ("id", "token", "environment", "policy"))
        if not valid(device, r"[0-9a-fA-F-]{36}") or environment not in ("development", "production"):
            raise ValueError("Invalid device registration.")
        workspace = body.get("workspace")
        if workspace is not None and not valid(workspace, WORKSPACE_ID):
            raise ValueError("Invalid device workspace.")
        if not isinstance(policy, dict) or policy.get("delivery") not in ("off", "whenAway", "always"):
            raise ValueError("Invalid alert settings.")
        if not all(type(policy.get(key)) is bool for key in ("approvals", "replies")):
            raise ValueError("Invalid alert settings.")
        live_activities_enabled = policy.get("liveActivities", True)
        if type(live_activities_enabled) is not bool:
            raise ValueError("Invalid alert settings.")
        if token is None or policy["delivery"] == "off":
            self.remove(device, save=save)
            return
        if not valid(token, r"[0-9a-f]{32,256}") or len(token) % 2 != 0:
            raise ValueError("Invalid device token.")
        has_live_token = "liveActivityToken" in body
        live_activity_token = body.get("liveActivityToken")
        if live_activity_token is not None:
            if not valid(live_activity_token, r"[0-9a-f]{32,256}") or len(live_activity_token) % 2 != 0:
                raise ValueError("Invalid live activity token.")
        if self.send is None:
            raise RuntimeError("APNs is not configured.")
        if device not in self.devices and len(self.devices) >= MAX_DEVICES:
            raise RuntimeError("Device capacity reached.")
        previous = self.devices.get(device, {})
        resolved_live_token = (
            (live_activity_token if has_live_token else previous.get("liveActivityToken"))
            if live_activities_enabled
            else None
        )
        self.devices[device] = {
            "id": device,
            "token": token,
            "environment": environment,
            "policy": {
                "delivery": policy["delivery"],
                "approvals": policy["approvals"],
                "replies": policy["replies"],
                "liveActivities": live_activities_enabled,
            },
            "workspace": workspace,
            "replyPreload": body.get("replyPreload") is True,
            "liveActivityToken": resolved_live_token,
        }
        mute = previous.get("callReplyMute")
        if mute and previous["workspace"] == workspace and mute["expires"] > self.clock():
            self.devices[device]["callReplyMute"] = mute
        if save:
            self.persist()

    def update_call_reply_mute(self, body):
        device, call, workspace, chat, active = (
            body.get(key) for key in ("id", "call", "workspace", "chat", "active")
        )
        if (not valid(device, UUID_PATTERN) or not valid(call, UUID_PATTERN)
                or not valid(workspace, WORKSPACE_ID) or not valid(chat, CHAT_ID)
                or type(active) is not bool):
            raise ValueError("Invalid call reply mute.")
        registration = self.devices.get(device)
        if registration is None:
            return
        if registration["workspace"] not in (None, workspace):
            raise ValueError("Call must belong to the device workspace.")
        current = registration.get("callReplyMute")
        if active:
            now = self.clock()
            registration["callReplyMute"] = {"call": call, "workspace": workspace, "chat": chat,
                                             "expires": now + CALL_MUTE_SECONDS}
            self.pending = {
                key: item for key, item in self.pending.items()
                if key[0] != device or not self.call_mutes_reply(registration, item[0], now)
            }
        elif current and current["call"] == call and (current["workspace"], current["chat"]) == (workspace, chat):
            del registration["callReplyMute"]
        else:
            return
        self.persist()

    @staticmethod
    def call_mutes_reply(registration, event, now):
        mute = registration.get("callReplyMute")
        return (event.reason == "reply" and mute is not None and mute["expires"] > now
                and (mute["workspace"], mute["chat"]) == (event.workspace, event.chat))

    def remove(self, device, *, save=True):
        if self.devices.pop(device, None) is not None:
            self.pending = {key: value for key, value in self.pending.items() if key[0] != device}
            if save:
                self.persist()

    def persist(self):
        if self.device_file is not None:
            atomic_json(self.device_file, self.devices)

    def publish(self, body):
        event = AttentionEvent.parse(body)
        disposition = body.get("state", "active")
        key = (*event.target, event.event_id)
        now = self.clock()
        if disposition == "resolved":
            self.remember(key, now)
            self.reply_receipts.pop(key, None)
            self.pending = {
                key: item for key, item in self.pending.items()
                if key[1] != event.delivery_target or item[0].event_id != event.event_id
            }
            current = self.inbox.get(event.target)
            if current and current[0].event_id == event.event_id:
                self.inbox.pop(event.target)
            return
        if disposition != "active":
            raise ValueError("Invalid activity state.")
        if key in self.seen:
            return
        self.remember(key, now)
        self.inbox[event.target] = (event, now)
        if event.reply_row is not None:
            self.reply_receipts[key] = (event, now)
            if len(self.reply_receipts) > MAX_EVENTS:
                self.reply_receipts.pop(next(iter(self.reply_receipts)))
        if len(self.inbox) > 100:
            self.inbox.pop(next(iter(self.inbox)))
        for device, registration in self.devices.items():
            if (registration["workspace"] in (None, event.workspace)
                    and not self.call_mutes_reply(registration, event, now)):
                self.pending[(device, event.delivery_target)] = (event, now, now, 0)
        while len(self.pending) > MAX_EVENTS:
            self.pending.pop(next(iter(self.pending)))

    def remember(self, key, now):
        self.seen.pop(key, None)
        self.seen[key] = now
        if len(self.seen) > MAX_EVENTS * 2:
            self.seen.pop(next(iter(self.seen)))

    def entries(self):
        now = self.clock()
        self.inbox = {key: row for key, row in self.inbox.items() if 0 <= now - row[1] <= INBOX_SECONDS}
        latest = sorted(self.inbox.values(), key=lambda row: row[1], reverse=True)
        return [{"workspace": event.workspace, "chat": event.chat, "eventID": event.event_id,
                 "reason": event.reason, "observedAt": date} for event, date in latest]

    def take_flush_batch(self):
        """Snapshot due deliveries under state_lock so network I/O runs with the lock released."""
        now = self.clock()
        if self.send is None:
            return []
        batch = []
        for key, entry in list(self.pending.items()):
            if key not in self.pending or key in self._inflight_deliveries:
                continue
            device_id, _ = key
            device = self.devices.get(device_id)
            event, created, due, retries = entry
            if not device or now - created > HOLD_SECONDS:
                self.pending.pop(key, None)
                continue
            policy = device["policy"]
            enabled = policy["replies"] if event.reason == "reply" else policy["approvals"]
            if not enabled:
                self.pending.pop(key, None)
                continue
            desktop_active = (self.effective_presence(event.workspace) or {}).get("active", False)
            if due > now or (desktop_active and policy["delivery"] == "whenAway"):
                continue
            self._inflight_deliveries.add(key)
            batch.append((key, dict(device), event, created, retries))
            if len(batch) >= MAX_FLUSH_ATTEMPTS:
                break
        return batch

    def record_flush_outcome(self, key, event, created, retries, outcome):
        """Commit one delivery result under state_lock after releasing it during APNs I/O."""
        self._inflight_deliveries.discard(key)
        device_id, _ = key
        if outcome == "invalid":
            self.remove(device_id)
            return
        current = self.pending.get(key)
        if current is None or current[0] != event or current[1] != created:
            return
        if outcome == "retry" and retries < MAX_DELIVERY_RETRIES:
            now = self.clock()
            self.pending[key] = (event, created, now + (3 << retries), retries + 1)
        elif outcome is not None:
            self.pending.pop(key, None)

    def flush(self, *, lock=None):
        if self.send is None:
            return
        if lock is None:
            batch = self.take_flush_batch()
        else:
            with lock:
                batch = self.take_flush_batch()
        if not batch:
            return
        invalidated = set()
        for key, device, event, created, retries in batch:
            device_id, _ = key
            if device_id in invalidated:
                outcome = None
            else:
                try:
                    outcome = self.send(device, event)
                except Exception:
                    outcome = "retry"
            if lock is None:
                self.record_flush_outcome(key, event, created, retries, outcome)
            else:
                with lock:
                    self.record_flush_outcome(key, event, created, retries, outcome)
            if outcome == "invalid":
                invalidated.add(device_id)

    def snapshot_live_activity(self, workspace, rows):
        """Snapshot Live Activity targets under state_lock before blocking APNs HTTP/2 sends."""
        if self.send_live_activity is None:
            return None
        now = self.clock()
        aggregate = build_live_activity_aggregate(workspace, rows, now)
        if aggregate is None:
            return None
        event_kind = "update" if aggregate["activeCount"] > 0 else "end"
        targets = []
        for device in list(self.devices.values()):
            if device["workspace"] not in (None, workspace):
                continue
            if not device["policy"].get("liveActivities", True):
                continue
            if not device.get("liveActivityToken"):
                continue
            targets.append(dict(device))
        if not targets:
            return None
        return event_kind, aggregate, targets

    def record_live_activity_outcomes(self, event_kind, results):
        """Record Live Activity push outcomes under state_lock and persist token updates."""
        changed = False
        for device_id, token, outcome in results:
            if outcome == "invalid" or event_kind == "end":
                live_device = self.devices.get(device_id)
                if live_device is not None and live_device.get("liveActivityToken") == token:
                    live_device["liveActivityToken"] = None
                    changed = True
        if changed:
            self.persist()

    def push_live_activity(self, workspace, rows, *, lock=None):
        if self.send_live_activity is None:
            return
        if lock is None:
            plan = self.snapshot_live_activity(workspace, rows)
        else:
            with lock:
                plan = self.snapshot_live_activity(workspace, rows)
        if plan is None:
            return
        event_kind, aggregate, targets = plan
        results = []
        for device in targets:
            try:
                outcome = self.send_live_activity(device, event_kind, aggregate)
            except Exception:
                outcome = "retry"
            results.append((device["id"], device.get("liveActivityToken"), outcome))
        if lock is None:
            self.record_live_activity_outcomes(event_kind, results)
        else:
            with lock:
                self.record_live_activity_outcomes(event_kind, results)


class APNs:
    def __init__(self, *, team, key_id, topic, key_file):
        import httpx
        from cryptography.hazmat.primitives.serialization import load_pem_private_key
        from cryptography.hazmat.primitives.asymmetric import ec

        if not valid(team, r"[A-Z0-9]{10}") or not valid(key_id, r"[A-Z0-9]{10}") or not valid(topic, r"[A-Za-z0-9.-]{3,180}"):
            raise ValueError("Set a valid Apple team, key ID, and bundle ID.")
        self.key = load_pem_private_key(read_secret(key_file).encode(), password=None)
        if not isinstance(self.key, ec.EllipticCurvePrivateKey) or not isinstance(self.key.curve, ec.SECP256R1):
            raise ValueError("APNs requires an ES256 signing key.")
        self.team, self.key_id, self.topic = team, key_id, topic
        self.authorization = None
        self.created = 0
        self._lock = threading.Lock()
        self._httpx = httpx
        self.client = self._new_client()
        self._managed_client = self.client
        self.network_error = httpx.RequestError

    def _new_client(self):
        return self._httpx.Client(http2=True, follow_redirects=False, trust_env=False, timeout=4)

    def _reset_managed_client(self):
        if self.client is not self._managed_client:
            return
        old = self.client
        self.client = self._new_client()
        self._managed_client = self.client
        try:
            old.close()
        except Exception:
            pass

    def bearer(self):
        from cryptography.hazmat.primitives import hashes
        from cryptography.hazmat.primitives.asymmetric import ec
        from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

        def b64(data):
            return base64.urlsafe_b64encode(data).rstrip(b"=")

        now = int(time.time())
        if self.authorization is None or now - self.created >= 2400:
            headers = json.dumps({"alg": "ES256", "kid": self.key_id}).encode()
            claims = json.dumps({"iss": self.team, "iat": now}).encode()
            body = b".".join((b64(headers), b64(claims)))
            left, right = decode_dss_signature(self.key.sign(body, ec.ECDSA(hashes.SHA256())))
            signature = left.to_bytes(32, "big") + right.to_bytes(32, "big")
            self.authorization = "Bearer " + (body + b"." + b64(signature)).decode("ascii")
            self.created = now
        return self.authorization

    def send(self, device, event):
        host = "api.sandbox.push.apple.com" if device["environment"] == "development" else "api.push.apple.com"
        key = hashlib.sha256("\n".join(event.delivery_target).encode()).hexdigest()
        payload = {
            "aps": {"alert": {"title": "Riptide", "body": event.preview or REASONS[event.reason]}, "sound": "default"},
            "workspace": event.workspace,
            "chat": event.chat,
        }
        if device.get("replyPreload") and event.reply_row is not None:
            payload["aps"]["mutable-content"] = 1
            payload["replyEventID"] = event.event_id
        with self._lock:
            headers = {
                "authorization": self.bearer(),
                "apns-topic": self.topic,
                "apns-push-type": "alert",
                "apns-priority": "10",
                "apns-expiration": str(int(time.time()) + APNS_ALERT_EXPIRATION_SECONDS),
                "apns-collapse-id": key,
            }
            try:
                response = self.client.post(f"https://{host}/3/device/{device['token']}", headers=headers, json=payload)
            except self.network_error:
                self._reset_managed_client()
                logging.getLogger(__name__).warning("APNs connection failed; delivery will be retried")
                return "retry"
        if response.status_code == 200:
            logging.getLogger(__name__).info("APNs delivery response: HTTP 200")
            return "sent"
        try:
            reason = response.json().get("reason")
        except ValueError:
            reason = None
        logging.getLogger(__name__).warning(
            "APNs delivery response: HTTP %d (%s)", response.status_code, reason or "unknown"
        )
        if response.status_code in (429, 500, 503):
            return "retry"
        if response.status_code == 410 or reason in ("BadDeviceToken", "DeviceTokenNotForTopic"):
            return "invalid"
        return "refused"

    def send_live_activity(self, device, event_kind, state_payload, *, alert=None):
        token = device.get("liveActivityToken")
        if not token or event_kind not in ("update", "end"):
            return "invalid"
        host = "api.sandbox.push.apple.com" if device["environment"] == "development" else "api.push.apple.com"
        now = int(time.time())
        payload = fit_live_activity_payload(event_kind, state_payload, now, alert=alert)
        with self._lock:
            headers = {
                "authorization": self.bearer(),
                "apns-topic": f"{self.topic}.push-type.liveactivity",
                "apns-push-type": "liveactivity",
                "apns-priority": "10" if (event_kind == "end" or alert) else "5",
                "apns-expiration": str(now + 300),
            }
            try:
                response = self.client.post(f"https://{host}/3/device/{token}", headers=headers, json=payload)
            except self.network_error:
                self._reset_managed_client()
                logging.getLogger(__name__).warning("APNs Live Activity connection failed")
                return "retry"
        if response.status_code == 200:
            logging.getLogger(__name__).info("APNs Live Activity response: HTTP 200")
            return "sent"
        try:
            reason = response.json().get("reason")
        except ValueError:
            reason = None
        logging.getLogger(__name__).warning(
            "APNs Live Activity response: HTTP %d (%s)", response.status_code, reason or "unknown"
        )
        if response.status_code in (429, 500, 503):
            return "retry"
        if response.status_code == 410 or reason in ("BadDeviceToken", "DeviceTokenNotForTopic"):
            return "invalid"
        return "refused"


class Relay(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, port, state, client_token, publisher_token):
        self.state, self.client_token, self.publisher_token = state, client_token, publisher_token
        self.state_lock = threading.RLock()
        self._flush_lock = threading.Lock()
        self._flush_thread = None
        super().__init__(("127.0.0.1", port), Handler)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(6)
        return connection, address

    def _run_flush(self):
        try:
            self.state.flush(lock=self.state_lock)
        finally:
            with self._flush_lock:
                self._flush_thread = None

    def service_actions(self):
        if self.state.send is None:
            return
        with self.state_lock:
            has_pending = bool(self.state.pending)
        if not has_pending:
            return
        with self._flush_lock:
            if self._flush_thread is not None and self._flush_thread.is_alive():
                return
            thread = threading.Thread(target=self._run_flush, daemon=True)
            self._flush_thread = thread
            thread.start()

    def server_close(self):
        super().server_close()
        with self._flush_lock:
            thread = self._flush_thread
        if thread is not None and thread.is_alive() and thread is not threading.current_thread():
            thread.join(timeout=2.0)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, code, payload):
        body = json.dumps(payload, separators=(",", ":")).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def verify(self, expected):
        headers = self.headers.get_all("Authorization") or []
        allowed = len(headers) == 1 and hmac.compare_digest(headers[0].encode(), f"Bearer {expected}".encode())
        if not allowed:
            self.reply(401, {"ok": False})
        return allowed

    def do_GET(self):
        path, separator, query = self.path.partition("?")
        if path not in ("/v1/presence", "/v1/inbox"):
            self.reply(404, {"ok": False})
            return
        if not self.verify(self.server.client_token):
            return
        if separator:
            try:
                options = parse_qs(query, strict_parsing=True, max_num_fields=1)
                workspace, = options.get("workspace", [])
                if path != "/v1/presence" or not valid(workspace, WORKSPACE_ID):
                    raise ValueError("Invalid presence workspace.")
            except ValueError:
                self.reply(400, {"ok": False})
            else:
                with self.server.state_lock:
                    payload = self.server.state.effective_presence(workspace)
                self.reply(200, payload)
        else:
            with self.server.state_lock:
                payload = self.server.state.latest_presence() if path == "/v1/presence" else self.server.state.entries()
            self.reply(200, payload)

    def do_POST(self):
        handlers = {
            "/v1/devices": (self.server.client_token, self.server.state.register),
            "/v1/call-reply-mute": (self.server.client_token, self.server.state.update_call_reply_mute),
            "/v1/presence": (self.server.publisher_token, self.server.state.report_presence),
            "/v1/events": (self.server.publisher_token, self.server.state.publish),
        }
        chosen = handlers.get(self.path)
        if chosen is None:
            self.reply(404, {"ok": False})
            return
        token, handler = chosen
        if not self.verify(token):
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
            if not 0 < length <= 8192:
                raise ValueError("Invalid request length.")
            body = json.loads(self.rfile.read(length))
            if not isinstance(body, dict):
                raise ValueError("Expected an object.")
            with self.server.state_lock:
                handler(body)
        except (ValueError, TimeoutError):
            self.reply(400, {"ok": False})
        except (RuntimeError, OSError):
            self.reply(503, {"ok": False})
        else:
            self.reply(200, {"ok": True})


def main():
    parser = argparse.ArgumentParser(description="Single-user desktop presence and optional APNs relay, bound to loopback.")
    parser.add_argument("--port", type=int, default=8766)
    parser.add_argument("--client-token-file", required=True)
    parser.add_argument("--publisher-token-file", required=True)
    parser.add_argument("--device-file", type=Path)
    parser.add_argument("--apns-key-file")
    parser.add_argument("--apns-team")
    parser.add_argument("--apns-key-id")
    parser.add_argument("--apns-topic", default="app.riptide.client")
    args = parser.parse_args()
    client, publisher = token_from(args.client_token_file), token_from(args.publisher_token_file)
    if hmac.compare_digest(client, publisher):
        parser.error("Use different client and publisher credentials.")
    send = None
    send_live_activity = None
    if args.apns_key_file:
        if not all((args.apns_team, args.apns_key_id, args.device_file)):
            parser.error("APNs requires a team ID, key ID, and a device state file in a private directory.")
        apns = APNs(team=args.apns_team, key_id=args.apns_key_id, topic=args.apns_topic, key_file=args.apns_key_file)
        send = apns.send
        send_live_activity = apns.send_live_activity
    if args.device_file and args.device_file.parent.stat().st_mode & 0o077:
        parser.error("The device state directory must be private (mode 0700).")
    state = AttentionState(device_file=args.device_file, send=send, send_live_activity=send_live_activity)
    with Relay(args.port, state, client, publisher) as relay:
        print(f"Attention relay on 127.0.0.1:{relay.server_port}", flush=True)
        relay.serve_forever(poll_interval=1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
