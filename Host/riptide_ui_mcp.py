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

SERVER = "riptide_ui"
PRESENT_UI_CARD = "present_ui_card"

KINDS = ("approval", "review", "choice", "input", "info")
ACTION_STYLES = ("primary", "secondary", "destructive")
ALLOWED_ARG_KEYS = frozenset({
    "kind",
    "title",
    "subtitle",
    "badge",
    "body",
    "metadata",
    "media",
    "editable_text",
    "actions",
    "card_id",
})

CARD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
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
}

TOOLS = [
    {
        "name": PRESENT_UI_CARD,
        "description": (
            "Build a validated, non-blocking interactive Riptide UI card block for the current chat. "
            "Use this whenever the user should approve, review, edit, choose, or submit structured input "
            "with native iOS buttons instead of replying with raw text. Include the returned `card_block` "
            "verbatim in your reply."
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
    }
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


def connector(python_executable=None, host_dir=None):
    base = Path(host_dir).resolve() if host_dir is not None else Path(__file__).resolve().parent
    py = str(python_executable or sys.executable)
    return {
        "name": SERVER,
        "command": py,
        "args": [str(base / "riptide_ui_mcp.py")],
        "env": [],
    }


def call_tool(name, arguments, _elicit):
    if name != PRESENT_UI_CARD:
        return {"error": f"Unknown tool: {name}"}
    try:
        return build_card_payload(arguments)
    except ValueError as error:
        return {"error": str(error)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()
    MCPServer(SERVER, TOOLS, call_tool, sys.stdin.buffer, sys.stdout.buffer).serve()


if __name__ == "__main__":
    main()
