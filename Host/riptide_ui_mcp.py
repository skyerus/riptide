#!/usr/bin/env python3
"""Zero-dependency MCP stdio server for generic Riptide interactive UI cards.

Standalone attachment for any MCP-capable harness (e.g. Hermes, Codex, OpenClaw):

    python3 -B /path/to/Host/riptide_ui_mcp.py

Or enable automatically on a paired SSH route via `ssh_acp.py --enable-ui-cards`
(and `update_ssh_release.py --enable-ui-cards`).
"""

import argparse
import json
from pathlib import Path
import re
import sys
from urllib.parse import urlparse
from uuid import uuid4

from mcp_stdio import MCPServer
from riptide_demo_media import (
    MAX_HTML_BYTES,
    MAX_SVG_BYTES,
    default_media_dir,
    detect_media_mime,
    stage_media_bytes,
    stage_media_file,
)

SERVER = "riptide_ui"
PRESENT_UI_CARD = "present_ui_card"
PRESENT_DEMO = "present_demo"
PRESENT_JOB_CARD = "present_job_card"

KINDS = ("approval", "review", "choice", "input", "info", "browser")
DEMO_ITEM_KINDS = ("html", "video", "svg")
JOB_ACTIONS = ("created", "updated", "paused", "resumed", "removed", "triggered")
JOB_STATUSES = ("active", "paused", "completed", "removed", "error")
ACTION_STYLES = ("primary", "secondary", "destructive")
ALLOWED_ARG_KEYS = frozenset({
    "kind",
    "title",
    "subtitle",
    "badge",
    "body",
    "url",
    "metadata",
    "media",
    "editable_text",
    "actions",
    "card_id",
})
ALLOWED_DEMO_ARG_KEYS = frozenset({
    "demo_id",
    "title",
    "subtitle",
    "badge",
    "caption",
    "items",
    # Single-item shorthand fields
    "kind",
    "label",
    "path",
    "poster_path",
    "html",
    "svg",
    "url",
    "poster_url",
    "aspect_ratio",
    "height",
    "autoplay",
    "loop",
    "muted",
})
ALLOWED_DEMO_ITEM_KEYS = frozenset({
    "id",
    "label",
    "kind",
    "path",
    "poster_path",
    "html",
    "svg",
    "url",
    "poster_url",
    "aspect_ratio",
    "height",
    "autoplay",
    "loop",
    "muted",
})
ALLOWED_JOB_ARG_KEYS = frozenset({
    "action",
    "job_id",
    "name",
    "schedule",
    "cron",
    "timezone",
    "status",
    "prompt",
    "next_run",
    "deliver",
    "skills",
    "model",
    "changes",
    "note",
})

CARD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
JOB_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$")
ACTION_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,47}$")

MAX_TITLE_LEN = 160
MAX_SUBTITLE_LEN = 160
MAX_BADGE_LEN = 40
MAX_BODY_LEN = 4000
MAX_META_ITEMS = 6
MAX_META_LABEL_LEN = 60
MAX_META_VALUE_LEN = 160
MAX_MEDIA_ITEMS = 4
MAX_MEDIA_LABEL_LEN = 80
MAX_URL_LEN = 2048
MAX_EDITABLE_LABEL_LEN = 80
MAX_EDITABLE_VALUE_LEN = 4000
MAX_EDITABLE_PLACEHOLDER_LEN = 120
MAX_ACTIONS = 6
MAX_ACTION_LABEL_LEN = 48
MAX_ACTION_PLACEHOLDER_LEN = 120
MAX_DEMO_ITEMS = 4
MAX_DEMO_LABEL_LEN = 40
MAX_DEMO_CAPTION_LEN = 500
INLINE_DEMO_BYTE_LIMIT = 48 * 1024

DEFAULT_ACTIONS = {
    "approval": (
        {"id": "approve", "label": "Approve", "style": "primary"},
        {"id": "edit", "label": "Edit", "style": "secondary", "collects_input": True},
        {"id": "reject", "label": "Reject", "style": "destructive"},
    ),
    "review": (
        {"id": "approve", "label": "Approve", "style": "primary"},
        {"id": "request_changes", "label": "Request changes", "style": "secondary", "collects_input": True},
        {"id": "dismiss", "label": "Dismiss", "style": "destructive"},
    ),
    "input": (
        {"id": "submit", "label": "Submit", "style": "primary", "collects_input": True},
        {"id": "cancel", "label": "Cancel", "style": "secondary"},
    ),
    "choice": (),
    "info": (),
    "browser": (
        {"id": "open_browser", "label": "Open Browser", "style": "primary"},
    ),
}

TOOLS = [
    {
        "name": PRESENT_UI_CARD,
        "description": (
            "Build a validated, non-blocking interactive Riptide UI card block for the current chat. "
            "Use this whenever the user should approve, review, edit, choose, submit structured input, "
            "or take over the live VPS browser (`kind: 'browser'`) with native iOS controls instead of "
            "blocking the turn. Include the returned `card_block` verbatim in your reply."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["title"],
            "additionalProperties": False,
            "properties": {
                "kind": {
                    "type": "string",
                    "enum": list(KINDS),
                    "default": "approval",
                    "description": "Card intent. Defaults to 'approval'. Also infers default actions when `actions` is omitted.",
                },
                "title": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_TITLE_LEN,
                    "description": "Short headline for the card.",
                },
                "subtitle": {
                    "type": "string",
                    "maxLength": MAX_SUBTITLE_LEN,
                    "description": "Optional secondary line (e.g. timing, target, or status).",
                },
                "badge": {
                    "type": "string",
                    "maxLength": MAX_BADGE_LEN,
                    "description": "Optional short pill label.",
                },
                "body": {
                    "type": "string",
                    "maxLength": MAX_BODY_LEN,
                    "description": "Optional markdown or plain preview text.",
                },
                "url": {
                    "type": "string",
                    "maxLength": MAX_URL_LEN,
                    "description": "Optional http:// or https:// URL currently open in the VPS browser (for kind='browser').",
                },
                "metadata": {
                    "type": "array",
                    "maxItems": MAX_META_ITEMS,
                    "items": {
                        "type": "object",
                        "required": ["label", "value"],
                        "additionalProperties": False,
                        "properties": {
                            "label": {"type": "string", "minLength": 1, "maxLength": MAX_META_LABEL_LEN},
                            "value": {"type": "string", "minLength": 1, "maxLength": MAX_META_VALUE_LEN},
                        },
                    },
                },
                "media": {
                    "type": "array",
                    "maxItems": MAX_MEDIA_ITEMS,
                    "items": {
                        "type": "object",
                        "additionalProperties": False,
                        "properties": {
                            "label": {"type": "string", "maxLength": MAX_MEDIA_LABEL_LEN},
                            "url": {"type": "string", "maxLength": MAX_URL_LEN},
                            "image_url": {"type": "string", "maxLength": MAX_URL_LEN},
                        },
                    },
                },
                "editable_text": {
                    "type": "object",
                    "required": ["value"],
                    "additionalProperties": False,
                    "properties": {
                        "label": {"type": "string", "maxLength": MAX_EDITABLE_LABEL_LEN},
                        "value": {"type": "string", "maxLength": MAX_EDITABLE_VALUE_LEN},
                        "placeholder": {"type": "string", "maxLength": MAX_EDITABLE_PLACEHOLDER_LEN},
                    },
                },
                "actions": {
                    "type": "array",
                    "maxItems": MAX_ACTIONS,
                    "items": {
                        "type": "object",
                        "required": ["id", "label"],
                        "additionalProperties": False,
                        "properties": {
                            "id": {"type": "string", "minLength": 1, "maxLength": 48},
                            "label": {"type": "string", "minLength": 1, "maxLength": MAX_ACTION_LABEL_LEN},
                            "style": {"type": "string", "enum": list(ACTION_STYLES), "default": "secondary"},
                            "collects_input": {"type": "boolean"},
                            "input_placeholder": {"type": "string", "maxLength": MAX_ACTION_PLACEHOLDER_LEN},
                        },
                    },
                },
                "card_id": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": 64,
                    "description": "Optional stable card ID (alphanumeric plus `_`, `-`, `.`). Auto-generated if omitted.",
                },
            },
        },
    },
    {
        "name": PRESENT_DEMO,
        "description": (
            "Present a live native interactive HTML5/Canvas/SVG demo, playable MP4/MOV video, or crisp vector SVG "
            "inline in the Riptide iOS chat transcript (with native fullscreen expansion and optional multi-view "
            "segmented tabs). Use this whenever you built an interactive web/canvas prototype, rendered a local MP4/MOV "
            "video, or created an SVG graphic so the user can view and interact with it natively inside Riptide "
            "instead of opening an external viewer. Pass local host file paths (staged securely and streamed to iOS), "
            "inline HTML/SVG strings, or `items` for multiple switchable views (e.g. Interactive + Video + SVG). "
            "Include the returned `demo_block` verbatim in your reply."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["title"],
            "additionalProperties": False,
            "properties": {
                "demo_id": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": 64,
                    "description": "Optional stable demo ID (alphanumeric plus `_`, `-`, `.`). Auto-generated if omitted.",
                },
                "title": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_TITLE_LEN,
                    "description": "Short headline for the demo card.",
                },
                "subtitle": {
                    "type": "string",
                    "maxLength": MAX_SUBTITLE_LEN,
                    "description": "Optional secondary line (e.g. specs, frame rate, or layer count).",
                },
                "badge": {
                    "type": "string",
                    "maxLength": MAX_BADGE_LEN,
                    "description": "Optional short pill label (e.g. '60fps', 'Interactive', 'H.264').",
                },
                "caption": {
                    "type": "string",
                    "maxLength": MAX_DEMO_CAPTION_LEN,
                    "description": "Optional short footer note under the stage.",
                },
                "items": {
                    "type": "array",
                    "minItems": 1,
                    "maxItems": MAX_DEMO_ITEMS,
                    "description": (
                        "1 to 4 switchable demo views (renders a native segmented picker when 2+ items are supplied). "
                        "Omit when supplying single-item shorthand fields directly at top level."
                    ),
                    "items": {
                        "type": "object",
                        "required": ["kind"],
                        "additionalProperties": False,
                        "properties": {
                            "id": {"type": "string", "minLength": 1, "maxLength": 48},
                            "label": {"type": "string", "minLength": 1, "maxLength": MAX_DEMO_LABEL_LEN},
                            "kind": {"type": "string", "enum": list(DEMO_ITEM_KINDS)},
                            "path": {"type": "string", "description": "Local host file path (.html, .mp4/.mov/.m4v, or .svg)."},
                            "poster_path": {"type": "string", "description": "Optional local poster PNG/JPG/WebP path for video items."},
                            "html": {"type": "string", "description": "Self-contained HTML document string for kind='html'."},
                            "svg": {"type": "string", "description": "Standalone <svg> markup string for kind='svg'."},
                            "url": {"type": "string", "maxLength": MAX_URL_LEN, "description": "Optional https:// video URL for kind='video'."},
                            "poster_url": {"type": "string", "maxLength": MAX_URL_LEN, "description": "Optional https:// poster image URL."},
                            "aspect_ratio": {"type": "number", "minimum": 0.25, "maximum": 4.0},
                            "height": {"type": "integer", "minimum": 160, "maximum": 480},
                            "autoplay": {"type": "boolean"},
                            "loop": {"type": "boolean"},
                            "muted": {"type": "boolean"},
                        },
                    },
                },
                "kind": {
                    "type": "string",
                    "enum": list(DEMO_ITEM_KINDS),
                    "description": "Single-item shorthand kind ('html', 'video', or 'svg') when `items` is omitted.",
                },
                "label": {"type": "string", "minLength": 1, "maxLength": MAX_DEMO_LABEL_LEN},
                "path": {"type": "string", "description": "Single-item shorthand local host file path."},
                "poster_path": {"type": "string", "description": "Single-item shorthand local poster PNG/JPG/WebP path for video."},
                "html": {"type": "string", "description": "Single-item shorthand self-contained HTML string."},
                "svg": {"type": "string", "description": "Single-item shorthand standalone <svg> markup string."},
                "url": {"type": "string", "maxLength": MAX_URL_LEN},
                "poster_url": {"type": "string", "maxLength": MAX_URL_LEN},
                "aspect_ratio": {"type": "number", "minimum": 0.25, "maximum": 4.0},
                "height": {"type": "integer", "minimum": 160, "maximum": 480},
                "autoplay": {"type": "boolean"},
                "loop": {"type": "boolean"},
                "muted": {"type": "boolean"},
            },
        },
    },
    {
        "name": PRESENT_JOB_CARD,
        "description": (
            "Build a native Riptide scheduled-job card block for the current chat whenever you create, edit, "
            "pause, resume, trigger, or remove a cron job or recurring schedule. Shows the human-readable schedule, "
            "cron expression, prompt preview, before→after edit diffs (`changes`), and live Pause/Run/Jobs controls. "
            "Include the returned `card_block` verbatim in your reply."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["name", "schedule"],
            "additionalProperties": False,
            "properties": {
                "action": {
                    "type": "string",
                    "enum": list(JOB_ACTIONS),
                    "default": "created",
                    "description": "What happened to the job: created, updated, paused, resumed, removed, or triggered.",
                },
                "job_id": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": 128,
                    "description": "The runtime's stable job ID so live Pause/Resume/Run controls target this job.",
                },
                "name": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_TITLE_LEN,
                    "description": "Short human-readable job name.",
                },
                "schedule": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_SUBTITLE_LEN,
                    "description": "Human-readable schedule (e.g. 'Daily at 08:30', 'Every 2 hours') or 5-field cron.",
                },
                "cron": {
                    "type": "string",
                    "maxLength": 120,
                    "description": "Optional raw cron or interval expression (e.g. '30 8 * * *').",
                },
                "timezone": {
                    "type": "string",
                    "maxLength": 80,
                    "description": "Optional IANA timezone (e.g. 'Europe/London', 'UTC').",
                },
                "status": {
                    "type": "string",
                    "enum": list(JOB_STATUSES),
                    "description": "Current job status (inferred from `action` when omitted).",
                },
                "prompt": {
                    "type": "string",
                    "maxLength": MAX_BODY_LEN,
                    "description": "The instructions or prompt the scheduled job executes.",
                },
                "next_run": {
                    "type": "string",
                    "maxLength": 80,
                    "description": "Optional next run time (ISO-8601 timestamp or short label).",
                },
                "deliver": {
                    "type": "string",
                    "maxLength": 100,
                    "description": "Optional delivery destination (e.g. 'Main Chat', 'Telegram').",
                },
                "skills": {
                    "type": "array",
                    "maxItems": 8,
                    "items": {"type": "string", "minLength": 1, "maxLength": 80},
                },
                "model": {
                    "type": "string",
                    "maxLength": 120,
                },
                "changes": {
                    "type": "array",
                    "maxItems": 8,
                    "description": "For edits (`action: 'updated'`), list each modified field with before and after values.",
                    "items": {
                        "type": "object",
                        "required": ["field", "before", "after"],
                        "additionalProperties": False,
                        "properties": {
                            "field": {"type": "string", "minLength": 1, "maxLength": 60},
                            "before": {"type": "string", "minLength": 1, "maxLength": 240},
                            "after": {"type": "string", "minLength": 1, "maxLength": 240},
                        },
                    },
                },
                "note": {
                    "type": "string",
                    "maxLength": 280,
                    "description": "Optional concise summary note.",
                },
            },
        },
    },
]


def _clean_line(value, max_len):
    if not isinstance(value, str):
        return None
    cleaned = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", value)
    cleaned = re.sub(r"[\r\n\t]+", " ", cleaned).strip()
    if not cleaned:
        return None
    return cleaned[:max_len]


def _clean_multiline(value, max_len):
    if not isinstance(value, str):
        return None
    cleaned = value.replace("\r\n", "\n").replace("\r", "\n")
    cleaned = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", cleaned).strip()
    if not cleaned:
        return None
    return cleaned[:max_len]


def sanitize_web_url(raw):
    if not isinstance(raw, str):
        return None
    candidate = raw.strip()
    if not candidate or len(candidate) > MAX_URL_LEN:
        return None
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in candidate):
        return None
    try:
        parsed = urlparse(candidate)
    except ValueError:
        return None
    if parsed.scheme.lower() not in ("http", "https"):
        return None
    if not parsed.netloc or not parsed.hostname:
        return None
    return candidate


def _parse_metadata(raw):
    if raw is None:
        return []
    if not isinstance(raw, list):
        raise ValueError("`metadata` must be a list of {label, value} objects.")
    if len(raw) > MAX_META_ITEMS:
        raise ValueError(f"`metadata` accepts at most {MAX_META_ITEMS} items.")
    items = []
    for entry in raw:
        if not isinstance(entry, dict):
            raise ValueError("Each `metadata` item must be an object with `label` and `value`.")
        label = _clean_line(entry.get("label"), MAX_META_LABEL_LEN)
        value = _clean_line(entry.get("value"), MAX_META_VALUE_LEN)
        if not label or not value:
            raise ValueError("Each `metadata` item requires non-empty `label` and `value` strings.")
        items.append({"label": label, "value": value})
    return items


def _parse_media(raw):
    if raw is None:
        return []
    if not isinstance(raw, list):
        raise ValueError("`media` must be a list of media objects.")
    if len(raw) > MAX_MEDIA_ITEMS:
        raise ValueError(f"`media` accepts at most {MAX_MEDIA_ITEMS} items.")
    items = []
    for entry in raw:
        if not isinstance(entry, dict):
            raise ValueError("Each `media` item must be an object.")
        if "url" in entry and entry["url"] is not None and not isinstance(entry["url"], str):
            raise ValueError("`media[].url` must be a string.")
        if "image_url" in entry and entry["image_url"] is not None and not isinstance(entry["image_url"], str):
            raise ValueError("`media[].image_url` must be a string.")
        url = sanitize_web_url(entry.get("url"))
        image_url = sanitize_web_url(entry.get("image_url"))
        if url is None and image_url is None:
            # Drop media entries whose URLs used unsafe or invalid schemes.
            continue
        item = {}
        label = _clean_line(entry.get("label"), MAX_MEDIA_LABEL_LEN)
        if label:
            item["label"] = label
        if url is not None:
            item["url"] = url
        if image_url is not None:
            item["image_url"] = image_url
        items.append(item)
    return items


def _parse_editable_text(raw):
    if raw is None:
        return None
    if not isinstance(raw, dict):
        raise ValueError("`editable_text` must be an object with a `value` string.")
    raw_value = raw.get("value")
    if not isinstance(raw_value, str):
        raise ValueError("`editable_text.value` must be a string.")
    cleaned_value = raw_value.replace("\r\n", "\n").replace("\r", "\n")
    cleaned_value = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", cleaned_value)[:MAX_EDITABLE_VALUE_LEN]
    result = {"value": cleaned_value}
    label = _clean_line(raw.get("label"), MAX_EDITABLE_LABEL_LEN)
    if label:
        result["label"] = label
    placeholder = _clean_line(raw.get("placeholder"), MAX_EDITABLE_PLACEHOLDER_LEN)
    if placeholder:
        result["placeholder"] = placeholder
    return result


def _parse_actions(raw, kind):
    if raw is None:
        return [dict(action) for action in DEFAULT_ACTIONS[kind]]
    if not isinstance(raw, list):
        raise ValueError("`actions` must be a list of action objects.")
    if len(raw) > MAX_ACTIONS:
        raise ValueError(f"`actions` accepts at most {MAX_ACTIONS} items.")
    seen_ids = set()
    parsed = []
    for entry in raw:
        if not isinstance(entry, dict):
            raise ValueError("Each action must be an object with `id` and `label`.")
        raw_id = entry.get("id")
        if not isinstance(raw_id, str) or not ACTION_ID_RE.fullmatch(raw_id.strip()):
            raise ValueError("Each action `id` must match ^[A-Za-z0-9][A-Za-z0-9_.-]{0,47}$.")
        action_id = raw_id.strip()
        if action_id in seen_ids:
            raise ValueError(f"Duplicate action `id`: {action_id!r}.")
        seen_ids.add(action_id)
        label = _clean_line(entry.get("label"), MAX_ACTION_LABEL_LEN)
        if not label:
            raise ValueError(f"Action {action_id!r} requires a non-empty `label`.")
        style = entry.get("style", "secondary")
        if style not in ACTION_STYLES:
            raise ValueError(f"Action {action_id!r} has invalid `style`; choose one of {', '.join(ACTION_STYLES)}.")
        item = {"id": action_id, "label": label, "style": style}
        collects_input = entry.get("collects_input")
        if collects_input is not None:
            if not isinstance(collects_input, bool):
                raise ValueError(f"Action {action_id!r} `collects_input` must be a boolean.")
            if collects_input:
                item["collects_input"] = True
        placeholder = _clean_line(entry.get("input_placeholder"), MAX_ACTION_PLACEHOLDER_LEN)
        if placeholder:
            item["input_placeholder"] = placeholder
        parsed.append(item)
    return parsed


def build_card_payload(arguments):
    if not isinstance(arguments, dict):
        raise ValueError("Tool arguments must be a JSON object.")
    unknown = set(arguments) - ALLOWED_ARG_KEYS
    if unknown:
        raise ValueError(f"Unexpected argument(s): {', '.join(sorted(unknown))}.")

    raw_kind = arguments.get("kind")
    if raw_kind is None:
        kind = "approval"
    elif isinstance(raw_kind, str) and raw_kind in KINDS:
        kind = raw_kind
    else:
        raise ValueError(f"`kind` must be one of {', '.join(KINDS)}.")

    title = _clean_line(arguments.get("title"), MAX_TITLE_LEN)
    if not title:
        raise ValueError("`title` is required and must be a non-empty string.")

    raw_card_id = arguments.get("card_id")
    if raw_card_id is None or (isinstance(raw_card_id, str) and not raw_card_id.strip()):
        card_id = f"card_{uuid4().hex[:12]}"
    elif isinstance(raw_card_id, str) and CARD_ID_RE.fullmatch(raw_card_id.strip()):
        card_id = raw_card_id.strip()
    else:
        raise ValueError("`card_id` must match ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$.")

    if "subtitle" in arguments and arguments["subtitle"] is not None and not isinstance(arguments["subtitle"], str):
        raise ValueError("`subtitle` must be a string.")
    if "badge" in arguments and arguments["badge"] is not None and not isinstance(arguments["badge"], str):
        raise ValueError("`badge` must be a string.")
    if "body" in arguments and arguments["body"] is not None and not isinstance(arguments["body"], str):
        raise ValueError("`body` must be a string.")
    if "url" in arguments and arguments["url"] is not None and not isinstance(arguments["url"], str):
        raise ValueError("`url` must be a string.")

    card = {
        "card_id": card_id,
        "kind": kind,
        "title": title,
    }
    subtitle = _clean_line(arguments.get("subtitle"), MAX_SUBTITLE_LEN)
    if subtitle:
        card["subtitle"] = subtitle
    badge = _clean_line(arguments.get("badge"), MAX_BADGE_LEN)
    if badge:
        card["badge"] = badge
    body = _clean_multiline(arguments.get("body"), MAX_BODY_LEN)
    if body:
        card["body"] = body
    raw_url = arguments.get("url")
    if isinstance(raw_url, str) and raw_url.strip():
        clean_url = sanitize_web_url(raw_url)
        if clean_url is None:
            raise ValueError("`url` must be a valid http:// or https:// URL.")
        card["url"] = clean_url

    metadata = _parse_metadata(arguments.get("metadata"))
    if metadata:
        card["metadata"] = metadata

    media = _parse_media(arguments.get("media"))
    if media:
        card["media"] = media

    editable_text = _parse_editable_text(arguments.get("editable_text"))
    if editable_text is not None:
        card["editable_text"] = editable_text

    actions = _parse_actions(arguments.get("actions"), kind)
    if actions:
        card["actions"] = actions

    # Escape triple backticks inside JSON strings so no payload can prematurely close the fence.
    serialized = json.dumps(card, ensure_ascii=False, indent=2).replace("```", r"\u0060\u0060\u0060")
    return {
        "card_id": card_id,
        "card_block": f"```action-card\n{serialized}\n```",
        "instruction": "Include card_block verbatim in your reply.",
    }


def _default_demo_label(kind):
    return {"html": "Interactive", "video": "Video", "svg": "SVG"}[kind]


def _parse_demo_item(raw, index, *, media_dir, workspace, seen_ids, staged_assets):
    if not isinstance(raw, dict):
        raise ValueError("Each demo item must be a JSON object.")
    unknown = set(raw) - ALLOWED_DEMO_ITEM_KEYS
    if unknown:
        raise ValueError(f"Unexpected demo item field(s): {', '.join(sorted(unknown))}.")
    kind = raw.get("kind")
    if not isinstance(kind, str) or kind not in DEMO_ITEM_KINDS:
        raise ValueError(f"Demo item `kind` must be one of {', '.join(DEMO_ITEM_KINDS)}.")

    raw_id = raw.get("id")
    if raw_id is None or (isinstance(raw_id, str) and not raw_id.strip()):
        item_id = f"{kind}_{index + 1}"
    elif isinstance(raw_id, str) and ACTION_ID_RE.fullmatch(raw_id.strip()):
        item_id = raw_id.strip()
    else:
        raise ValueError("Demo item `id` must match ^[A-Za-z0-9][A-Za-z0-9_.-]{0,47}$.")
    if item_id in seen_ids:
        raise ValueError(f"Duplicate demo item `id`: {item_id!r}.")
    seen_ids.add(item_id)

    label = _clean_line(raw.get("label"), MAX_DEMO_LABEL_LEN) or _default_demo_label(kind)
    item = {
        "id": item_id,
        "kind": kind,
        "label": label,
    }

    has_path = raw.get("path") is not None
    has_html = raw.get("html") is not None
    has_svg = raw.get("svg") is not None
    has_url = raw.get("url") is not None
    source_count = sum(1 for flag in (has_path, has_html, has_svg, has_url) if flag)
    if source_count != 1:
        raise ValueError(
            f"Demo item {item_id!r} must specify exactly one source: `path`, `html`, `svg`, or `url`."
        )

    if has_path:
        staged = stage_media_file(raw["path"], kind=kind, media_dir=media_dir, workspace=workspace)
        item["asset_id"] = staged["asset_id"]
        item["mime_type"] = staged["mime_type"]
        item["byte_size"] = staged["byte_size"]
        item["sha256"] = staged["sha256"]
        staged_assets.append(staged)
    elif has_html:
        if kind != "html":
            raise ValueError("`html` can only be used with `kind: 'html'`.")
        html = raw["html"]
        if not isinstance(html, str) or not html.strip():
            raise ValueError("`html` must be a non-empty string.")
        encoded = html.encode("utf-8")
        if len(encoded) > MAX_HTML_BYTES:
            raise ValueError(f"`html` exceeds the {MAX_HTML_BYTES // (1024 * 1024)} MiB limit.")
        detect_media_mime("html", encoded)
        if len(encoded) <= INLINE_DEMO_BYTE_LIMIT:
            item["html"] = html
            item["mime_type"] = "text/html"
            item["byte_size"] = len(encoded)
        else:
            staged = stage_media_bytes(encoded, kind="html", media_dir=media_dir, filename="demo.html")
            item["asset_id"] = staged["asset_id"]
            item["mime_type"] = staged["mime_type"]
            item["byte_size"] = staged["byte_size"]
            item["sha256"] = staged["sha256"]
            staged_assets.append(staged)
    elif has_svg:
        if kind != "svg":
            raise ValueError("`svg` can only be used with `kind: 'svg'`.")
        svg = raw["svg"]
        if not isinstance(svg, str) or not svg.strip():
            raise ValueError("`svg` must be a non-empty string.")
        encoded = svg.encode("utf-8")
        if len(encoded) > MAX_SVG_BYTES:
            raise ValueError(f"`svg` exceeds the {MAX_SVG_BYTES // (1024 * 1024)} MiB limit.")
        detect_media_mime("svg", encoded)
        if len(encoded) <= INLINE_DEMO_BYTE_LIMIT:
            item["svg"] = svg
            item["mime_type"] = "image/svg+xml"
            item["byte_size"] = len(encoded)
        else:
            staged = stage_media_bytes(encoded, kind="svg", media_dir=media_dir, filename="graphic.svg")
            item["asset_id"] = staged["asset_id"]
            item["mime_type"] = staged["mime_type"]
            item["byte_size"] = staged["byte_size"]
            item["sha256"] = staged["sha256"]
            staged_assets.append(staged)
    elif has_url:
        if kind != "video":
            raise ValueError("Remote `url` is only supported for `kind: 'video'` (use `path` or inline `html`/`svg` for local web/vector demos).")
        url = sanitize_web_url(raw["url"])
        if url is None:
            raise ValueError("`url` must be a valid http:// or https:// URL.")
        item["url"] = url
        item["mime_type"] = "video/mp4"

    if raw.get("poster_path") is not None:
        if kind != "video":
            raise ValueError("`poster_path` is only valid for `kind: 'video'`.")
        poster = stage_media_file(raw["poster_path"], kind="image", media_dir=media_dir, workspace=workspace)
        item["poster_asset_id"] = poster["asset_id"]
        staged_assets.append(poster)
    elif raw.get("poster_url") is not None:
        if kind != "video":
            raise ValueError("`poster_url` is only valid for `kind: 'video'`.")
        poster_url = sanitize_web_url(raw["poster_url"])
        if poster_url is None:
            raise ValueError("`poster_url` must be a valid http:// or https:// URL.")
        item["poster_url"] = poster_url

    aspect_ratio = raw.get("aspect_ratio")
    if aspect_ratio is not None:
        if isinstance(aspect_ratio, bool) or not isinstance(aspect_ratio, (int, float)):
            raise ValueError("`aspect_ratio` must be a number between 0.25 and 4.0.")
        ratio = float(aspect_ratio)
        if not (0.25 <= ratio <= 4.0):
            raise ValueError("`aspect_ratio` must be between 0.25 and 4.0.")
        item["aspect_ratio"] = round(ratio, 4)

    height = raw.get("height")
    if height is not None:
        if type(height) is not int or not (160 <= height <= 480):
            raise ValueError("`height` must be an integer between 160 and 480.")
        item["height"] = height

    for flag in ("autoplay", "loop", "muted"):
        if raw.get(flag) is not None:
            if not isinstance(raw[flag], bool):
                raise ValueError(f"`{flag}` must be a boolean.")
            if raw[flag]:
                item[flag] = True

    return item


def build_demo_payload(arguments, *, workspace=None, media_dir=None):
    if not isinstance(arguments, dict):
        raise ValueError("Tool arguments must be a JSON object.")
    unknown = set(arguments) - ALLOWED_DEMO_ARG_KEYS
    if unknown:
        raise ValueError(f"Unexpected argument(s): {', '.join(sorted(unknown))}.")

    title = _clean_line(arguments.get("title"), MAX_TITLE_LEN)
    if not title:
        raise ValueError("`title` is required and must be a non-empty string.")

    raw_demo_id = arguments.get("demo_id")
    if raw_demo_id is None or (isinstance(raw_demo_id, str) and not raw_demo_id.strip()):
        demo_id = f"demo_{uuid4().hex[:12]}"
    elif isinstance(raw_demo_id, str) and CARD_ID_RE.fullmatch(raw_demo_id.strip()):
        demo_id = raw_demo_id.strip()
    else:
        raise ValueError("`demo_id` must match ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$.")

    for field in ("subtitle", "badge", "caption"):
        if field in arguments and arguments[field] is not None and not isinstance(arguments[field], str):
            raise ValueError(f"`{field}` must be a string.")

    target_media_dir = Path(media_dir) if media_dir is not None else default_media_dir(workspace)

    raw_items = arguments.get("items")
    shorthand_keys = {k for k in ALLOWED_DEMO_ITEM_KEYS if k in arguments and arguments[k] is not None}
    if raw_items is not None:
        if shorthand_keys:
            raise ValueError("Pass either `items` or top-level single-item fields, not both.")
        if not isinstance(raw_items, list) or not (1 <= len(raw_items) <= MAX_DEMO_ITEMS):
            raise ValueError(f"`items` must be a list of 1 to {MAX_DEMO_ITEMS} demo views.")
        item_inputs = raw_items
    else:
        if not shorthand_keys:
            raise ValueError("Supply either `items` or single-item fields (`kind` + `path`/`html`/`svg`/`url`).")
        item_inputs = [{k: arguments[k] for k in shorthand_keys}]

    seen_ids = set()
    staged_assets = []
    parsed_items = [
        _parse_demo_item(
            entry,
            index,
            media_dir=target_media_dir,
            workspace=workspace,
            seen_ids=seen_ids,
            staged_assets=staged_assets,
        )
        for index, entry in enumerate(item_inputs)
    ]

    demo = {
        "demo_id": demo_id,
        "title": title,
        "items": parsed_items,
    }
    subtitle = _clean_line(arguments.get("subtitle"), MAX_SUBTITLE_LEN)
    if subtitle:
        demo["subtitle"] = subtitle
    badge = _clean_line(arguments.get("badge"), MAX_BADGE_LEN)
    if badge:
        demo["badge"] = badge
    caption = _clean_multiline(arguments.get("caption"), MAX_DEMO_CAPTION_LEN)
    if caption:
        demo["caption"] = caption

    serialized = json.dumps(demo, ensure_ascii=False, indent=2).replace("```", r"\u0060\u0060\u0060")
    result = {
        "demo_id": demo_id,
        "demo_block": f"```demo\n{serialized}\n```",
        "instruction": "Include demo_block verbatim in your reply.",
    }
    if staged_assets:
        result["staged_assets"] = staged_assets
    return result


def build_job_card_payload(arguments):
    if not isinstance(arguments, dict):
        raise ValueError("Tool arguments must be a JSON object.")
    unknown = set(arguments) - ALLOWED_JOB_ARG_KEYS
    if unknown:
        raise ValueError(f"Unexpected argument(s): {', '.join(sorted(unknown))}.")

    raw_action = arguments.get("action")
    if raw_action is None:
        action = "created"
    elif isinstance(raw_action, str) and raw_action in JOB_ACTIONS:
        action = raw_action
    else:
        raise ValueError(f"`action` must be one of {', '.join(JOB_ACTIONS)}.")

    name = _clean_line(arguments.get("name"), MAX_TITLE_LEN)
    if not name:
        raise ValueError("`name` is required and must be a non-empty string.")

    schedule_raw = _clean_line(arguments.get("schedule"), MAX_SUBTITLE_LEN)
    if not schedule_raw:
        raise ValueError("`schedule` is required and must be a non-empty string.")

    raw_job_id = arguments.get("job_id")
    if raw_job_id is None or (isinstance(raw_job_id, str) and not raw_job_id.strip()):
        job_id = f"job_{uuid4().hex[:12]}"
    elif isinstance(raw_job_id, str) and JOB_ID_RE.fullmatch(raw_job_id.strip()):
        job_id = raw_job_id.strip()
    else:
        raise ValueError("`job_id` must match ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$.")

    cron = _clean_line(arguments.get("cron"), 120)
    schedule = schedule_raw
    if cron is None and len(schedule_raw.split()) == 5:
        try:
            from agent_jobs import describe_cron_expression
            described = describe_cron_expression(schedule_raw)
            if described != schedule_raw:
                cron = schedule_raw
                schedule = described
        except Exception:
            pass

    raw_status = arguments.get("status")
    if raw_status is None:
        status = {
            "paused": "paused",
            "removed": "removed",
        }.get(action, "active")
    elif isinstance(raw_status, str) and raw_status in JOB_STATUSES:
        status = raw_status
    else:
        raise ValueError(f"`status` must be one of {', '.join(JOB_STATUSES)}.")

    card = {
        "job_id": job_id,
        "action": action,
        "name": name,
        "schedule": schedule,
        "status": status,
    }
    if cron:
        card["cron"] = cron
    for key, max_len in (("timezone", 80), ("next_run", 80), ("deliver", 100), ("model", 120), ("note", 280)):
        if key in arguments and arguments[key] is not None and not isinstance(arguments[key], str):
            raise ValueError(f"`{key}` must be a string.")
        cleaned = _clean_line(arguments.get(key), max_len)
        if cleaned:
            card[key] = cleaned

    if "prompt" in arguments and arguments["prompt"] is not None and not isinstance(arguments["prompt"], str):
        raise ValueError("`prompt` must be a string.")
    prompt = _clean_multiline(arguments.get("prompt"), MAX_BODY_LEN)
    if prompt:
        card["prompt"] = prompt

    raw_skills = arguments.get("skills")
    if raw_skills is not None:
        if not isinstance(raw_skills, list):
            raise ValueError("`skills` must be a list of strings.")
        skills = []
        for entry in raw_skills[:8]:
            cleaned = _clean_line(entry, 80)
            if cleaned:
                skills.append(cleaned)
        if skills:
            card["skills"] = skills

    raw_changes = arguments.get("changes")
    if raw_changes is not None:
        if not isinstance(raw_changes, list):
            raise ValueError("`changes` must be a list of {field, before, after} objects.")
        if len(raw_changes) > 8:
            raise ValueError("`changes` accepts at most 8 items.")
        parsed_changes = []
        for entry in raw_changes:
            if not isinstance(entry, dict):
                raise ValueError("Each item in `changes` must be an object with `field`, `before`, and `after`.")
            field = _clean_line(entry.get("field"), 60)
            before = _clean_line(entry.get("before"), 240)
            after = _clean_line(entry.get("after"), 240)
            if not field or not before or not after:
                raise ValueError("Each `changes` entry requires non-empty `field`, `before`, and `after` strings.")
            parsed_changes.append({"field": field, "before": before, "after": after})
        if parsed_changes:
            card["changes"] = parsed_changes

    serialized = json.dumps(card, ensure_ascii=False, indent=2).replace("```", r"\u0060\u0060\u0060")
    return {
        "job_id": job_id,
        "card_block": f"```job-card\n{serialized}\n```",
        "instruction": "Include card_block verbatim in your reply.",
    }


def connector(python_executable=None, host_dir=None, *, workspace=None, media_dir=None):
    base = Path(host_dir).resolve() if host_dir is not None else Path(__file__).resolve().parent
    py = str(python_executable or sys.executable)
    args = [str(base / "riptide_ui_mcp.py")]
    if workspace is not None:
        args.extend(["--workspace", str(Path(workspace).resolve())])
    if media_dir is not None:
        args.extend(["--media-dir", str(Path(media_dir).resolve())])
    return {
        "name": SERVER,
        "command": py,
        "args": args,
        "env": [],
    }


def make_call_tool(*, workspace=None, media_dir=None):
    def _dispatch(name, arguments, _elicit):
        try:
            if name == PRESENT_UI_CARD:
                return build_card_payload(arguments)
            if name == PRESENT_DEMO:
                return build_demo_payload(arguments, workspace=workspace, media_dir=media_dir)
            if name == PRESENT_JOB_CARD:
                return build_job_card_payload(arguments)
            return {"error": f"Unknown tool: {name}"}
        except ValueError as error:
            return {"error": str(error)}

    return _dispatch


def call_tool(name, arguments, _elicit):
    return make_call_tool()(name, arguments, _elicit)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", type=Path, default=None,
                        help="Workspace directory used to resolve relative demo paths and confine local staging.")
    parser.add_argument("--media-dir", type=Path, default=None,
                        help="Private directory where staged demo media assets are stored.")
    args = parser.parse_args()
    workspace = str(args.workspace.resolve()) if args.workspace is not None else None
    media_dir = str(args.media_dir.resolve()) if args.media_dir is not None else None
    MCPServer(
        SERVER,
        TOOLS,
        make_call_tool(workspace=workspace, media_dir=media_dir),
        sys.stdin.buffer,
        sys.stdout.buffer,
    ).serve()


if __name__ == "__main__":
    main()
