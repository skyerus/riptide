#!/usr/bin/env python3
"""Zero-dependency MCP stdio server for generic Riptide interactive UI cards.

Standalone attachment for any MCP-capable harness (e.g. Hermes, Codex, OpenClaw):

    python3 -B /path/to/Host/riptide_ui_mcp.py

Or enable automatically on a paired SSH route via `ssh_acp.py --enable-ui-cards`
(and `update_ssh_release.py --enable-ui-cards`).
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import gzip
from html.parser import HTMLParser
import http.client
import ipaddress
import json
from pathlib import Path
import re
import socket
import ssl
import sys
import time
from urllib.parse import urljoin, urlparse
from uuid import uuid4
import zlib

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
PRESENT_SHOPPING_CARDS = "present_shopping_cards"
PRESENT_CRON_MANDATE = "present_cron_mandate"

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
ALLOWED_SHOPPING_ARG_KEYS = frozenset({
    "title",
    "items",
    "enrich",
})
ALLOWED_SHOPPING_ITEM_KEYS = frozenset({
    "id",
    "title",
    "price",
    "merchant",
    "summary",
    "url",
    "image_url",
    "badge",
    "variant",
    "rating",
})
ALLOWED_CRON_MANDATE_ARG_KEYS = frozenset({
    "agent_id",
    "job_id",
    "name",
    "instruction",
    "allowed_tools",
    "max_writes_per_run",
    "schedule",
    "reason",
})
MAX_CRON_MANDATE_TOOLS = 20
MAX_CRON_MANDATE_TOOL_LEN = 160
MAX_CRON_MANDATE_INSTRUCTION_LEN = 4000
MAX_CRON_MANDATE_SCHEDULE_LEN = 120
MAX_CRON_MANDATE_REASON_LEN = 280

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

# Shopping card limits — kept in 1:1 parity with Sources/RiptideCore/ShoppingCards.swift.
MAX_SHOPPING_TITLE_LEN = 120
MAX_SHOPPING_ITEMS = 20
MAX_SHOPPING_ITEM_TITLE_LEN = 160
MAX_SHOPPING_PRICE_LEN = 40
MAX_SHOPPING_MERCHANT_LEN = 80
MAX_SHOPPING_SUMMARY_LEN = 280
MAX_SHOPPING_BADGE_LEN = 40
MAX_SHOPPING_VARIANT_LEN = 100
MAX_SHOPPING_RATING_LEN = 32

ENRICH_TIMEOUT_SECONDS = 4.0
ENRICH_TOTAL_BUDGET_SECONDS = 6.0
MAX_ENRICH_REDIRECTS = 5
MAX_ENRICH_BODY_BYTES = 256 * 1024
ENRICH_USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
_CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")
_BLOCKED_HOST_SUFFIXES = (".localhost", ".local", ".internal", ".home.arpa")
_BLOCKED_EXACT_HOSTS = frozenset({"localhost", "metadata", "metadata.google.internal"})
_REDIRECT_HOSTS = frozenset({
    "vertexaisearch.cloud.google.com",
    "t.co",
    "bit.ly",
    "tinyurl.com",
    "ow.ly",
    "goo.gl",
    "amzn.to",
    "l.facebook.com",
    "lm.facebook.com",
    "r.search.yahoo.com",
})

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
    {
        "name": PRESENT_SHOPPING_CARDS,
        "description": (
            "Build a validated Riptide horizontal `shopping` product carousel block whenever recommending, "
            "comparing, or shortlisting purchasable products (use this instead of plain bullet lists). "
            "Optionally follows search/shortener redirects and extracts product images (`og:image`, "
            "`twitter:image`, JSON-LD `Product.image`) on a best-effort basis when `image_url` is omitted "
            "or `url` is a redirect link. Include the returned `card_block` verbatim in your reply."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["items"],
            "additionalProperties": False,
            "properties": {
                "title": {
                    "type": "string",
                    "maxLength": MAX_SHOPPING_TITLE_LEN,
                    "description": "Optional short shelf heading (e.g. 'Firm hypoallergenic pillows under £50').",
                },
                "enrich": {
                    "type": "boolean",
                    "default": True,
                    "description": (
                        "Best-effort server-side redirect unwrapping and product image extraction when "
                        "`image_url` is omitted or `url` is a redirect link. Defaults to true; never fails "
                        "card creation if a retailer blocks automated fetches."
                    ),
                },
                "items": {
                    "type": "array",
                    "minItems": 1,
                    "maxItems": MAX_SHOPPING_ITEMS,
                    "description": "1 to 20 product recommendations rendered as swipeable cards.",
                    "items": {
                        "type": "object",
                        "required": ["title", "price", "summary", "url"],
                        "additionalProperties": False,
                        "properties": {
                            "id": {
                                "type": "string",
                                "minLength": 1,
                                "maxLength": 64,
                                "description": "Optional stable item ID (alphanumeric plus `_`, `-`, `.`).",
                            },
                            "title": {
                                "type": "string",
                                "minLength": 1,
                                "maxLength": MAX_SHOPPING_ITEM_TITLE_LEN,
                                "description": "Product name.",
                            },
                            "price": {
                                "type": "string",
                                "minLength": 1,
                                "maxLength": MAX_SHOPPING_PRICE_LEN,
                                "description": "Formatted display price (e.g. '£34.99').",
                            },
                            "merchant": {
                                "type": "string",
                                "maxLength": MAX_SHOPPING_MERCHANT_LEN,
                                "description": "Store or retailer name (derived from `url` host if omitted).",
                            },
                            "summary": {
                                "type": "string",
                                "minLength": 1,
                                "maxLength": MAX_SHOPPING_SUMMARY_LEN,
                                "description": "Concise 1-2 line reason this product fits the user's criteria.",
                            },
                            "url": {
                                "type": "string",
                                "minLength": 1,
                                "maxLength": MAX_URL_LEN,
                                "description": "Product page http:// or https:// URL.",
                            },
                            "image_url": {
                                "type": "string",
                                "maxLength": MAX_URL_LEN,
                                "description": "Optional https:// product image URL (auto-discovered when omitted).",
                            },
                            "badge": {
                                "type": "string",
                                "maxLength": MAX_SHOPPING_BADGE_LEN,
                                "description": "Optional short highlight pill (e.g. 'Best pick', 'Budget').",
                            },
                            "variant": {
                                "type": "string",
                                "maxLength": MAX_SHOPPING_VARIANT_LEN,
                                "description": "Optional size, color, pack, or spec variant.",
                            },
                            "rating": {
                                "type": "string",
                                "maxLength": MAX_SHOPPING_RATING_LEN,
                                "description": "Optional short rating string (e.g. '4.8 ★ (312)').",
                            },
                        },
                    },
                },
            },
        },
    },
    {
        "name": PRESENT_CRON_MANDATE,
        "description": (
            "Build a native Face ID-backed Agent Signet Cron Mandate card block for the current chat so the user can "
            "review and cryptographically seal permissions for an unattended scheduled job with one tap. "
            "Use this whenever creating a scheduled job that performs external writes, or when the user asks you to "
            "check whether your crons need Signet permissions (inspect existing mandates first via "
            "`signet.cron_mandates()` in `signet_execute`). Include the returned `mandate_block` verbatim in your reply."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["job_id", "name", "allowed_tools", "instruction"],
            "additionalProperties": False,
            "properties": {
                "agent_id": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": 64,
                    "description": "Optional Agent Signet agent ID (e.g. 'vps-sable-accountant'). Inferred from the active chat if omitted.",
                },
                "job_id": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": 128,
                    "description": "Scheduled cron job ID (exact `id` from cron jobs list).",
                },
                "name": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_TITLE_LEN,
                    "description": "Human-readable name of the scheduled job.",
                },
                "allowed_tools": {
                    "type": "array",
                    "minItems": 1,
                    "maxItems": MAX_CRON_MANDATE_TOOLS,
                    "description": (
                        "Concrete write tool references required by the job "
                        "(e.g. 'freeagent/sable:update_bank_transaction_explanation'). Catch-all wildcards are rejected."
                    ),
                    "items": {"type": "string", "minLength": 1, "maxLength": MAX_CRON_MANDATE_TOOL_LEN},
                },
                "instruction": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_CRON_MANDATE_INSTRUCTION_LEN,
                    "description": "Exact standing scope instruction that the Alignment Judge will enforce on unattended runs.",
                },
                "max_writes_per_run": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 500,
                    "default": 25,
                    "description": "Maximum allowed write calls per scheduled run (default 25).",
                },
                "schedule": {
                    "type": "string",
                    "maxLength": MAX_CRON_MANDATE_SCHEDULE_LEN,
                    "description": "Optional human-readable schedule summary (e.g. 'Mondays at 08:00').",
                },
                "reason": {
                    "type": "string",
                    "maxLength": MAX_CRON_MANDATE_REASON_LEN,
                    "description": "Optional 1-line summary of why this cron needs these write permissions.",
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


def sanitize_web_url(raw, *, require_https=False):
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
    scheme = parsed.scheme.lower()
    if require_https:
        if scheme != "https":
            return None
    elif scheme not in ("http", "https"):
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


def _display_host(url):
    host = (urlparse(url).hostname or "store").lower()
    return host[4:] if host.startswith("www.") else host


def _looks_like_redirect_url(url):
    try:
        parsed = urlparse(url)
    except ValueError:
        return False
    host = (parsed.hostname or "").lower()
    if host in _REDIRECT_HOSTS:
        return True
    path = (parsed.path or "").lower()
    if host.endswith(".google.com") or host == "google.com":
        if path in ("/url", "/aclk") or "grounding-api-redirect" in path:
            return True
    if host.endswith(".bing.com") or host == "bing.com":
        if path.startswith("/ck/"):
            return True
    if host.endswith("duckduckgo.com") and path.startswith("/l/"):
        return True
    if "grounding-api-redirect" in path:
        return True
    return False


def _is_public_ip(raw_ip):
    try:
        ip = ipaddress.ip_address(str(raw_ip).split("%", 1)[0])
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    if (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    ):
        return False
    if isinstance(ip, ipaddress.IPv4Address) and ip in _CGNAT_NET:
        return False
    return bool(ip.is_global)


def _resolve_public_target(raw_url):
    clean = sanitize_web_url(raw_url)
    if clean is None:
        raise ValueError("Invalid URL")
    parsed = urlparse(clean)
    if parsed.username or parsed.password:
        raise ValueError("URL credentials are not allowed")
    scheme = parsed.scheme.lower()
    port = parsed.port or (443 if scheme == "https" else 80)
    if port not in (80, 443):
        raise ValueError("Only standard HTTP/HTTPS ports are allowed")
    host = (parsed.hostname or "").rstrip(".").lower()
    if not host or host in _BLOCKED_EXACT_HOSTS or any(host.endswith(suf) for suf in _BLOCKED_HOST_SUFFIXES):
        raise ValueError("Blocked non-public hostname")
    try:
        ipaddress.ip_address(host)
    except ValueError:
        pass
    else:
        if not _is_public_ip(host):
            raise ValueError("Blocked non-public IP address")
        return parsed, host, port, host
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except OSError as exc:
        raise ValueError(f"DNS lookup failed: {exc}") from exc
    resolved_ips = []
    for info in infos:
        sockaddr = info[4]
        if not sockaddr:
            continue
        ip_str = sockaddr[0]
        if not _is_public_ip(ip_str):
            raise ValueError("Blocked non-public resolved IP address")
        if ip_str not in resolved_ips:
            resolved_ips.append(ip_str)
    if not resolved_ips:
        raise ValueError("DNS lookup returned no addresses")
    return parsed, host, port, resolved_ips[0]


class _PinnedHTTPConnection(http.client.HTTPConnection):
    def __init__(self, host, port, *, pinned_ip, timeout):
        super().__init__(host, port=port, timeout=timeout)
        self._pinned_ip = pinned_ip

    def connect(self):
        self.sock = socket.create_connection((self._pinned_ip, self.port), self.timeout)


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    def __init__(self, host, port, *, pinned_ip, timeout, context):
        super().__init__(host, port=port, timeout=timeout, context=context)
        self._pinned_ip = pinned_ip

    def connect(self):
        raw_sock = socket.create_connection((self._pinned_ip, self.port), self.timeout)
        self.sock = self._context.wrap_socket(raw_sock, server_hostname=self.host)


class _ProductMetadataParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.meta_images = {}
        self.jsonld_blocks = []
        self._in_jsonld = False
        self._jsonld_chunks = []

    def handle_starttag(self, tag, attrs):
        tag_lower = tag.lower()
        attr_map = {k.lower(): v for k, v in attrs if k}
        if tag_lower == "meta":
            key = (attr_map.get("property") or attr_map.get("name") or "").strip().lower()
            content = (attr_map.get("content") or "").strip()
            if key in ("og:image:secure_url", "og:image", "twitter:image", "twitter:image:src") and content:
                self.meta_images.setdefault(key, content)
        elif tag_lower == "script":
            script_type = (attr_map.get("type") or "").split(";", 1)[0].strip().lower()
            if script_type == "application/ld+json":
                self._in_jsonld = True
                self._jsonld_chunks = []

    def handle_data(self, data):
        if self._in_jsonld:
            self._jsonld_chunks.append(data)

    def handle_endtag(self, tag):
        if tag.lower() == "script" and self._in_jsonld:
            self._in_jsonld = False
            block = "".join(self._jsonld_chunks).strip()
            if block:
                self.jsonld_blocks.append(block)
            self._jsonld_chunks = []


def _extract_jsonld_image_urls(node):
    urls = []
    if isinstance(node, list):
        for item in node:
            urls.extend(_extract_jsonld_image_urls(item))
        return urls
    if not isinstance(node, dict):
        return urls
    raw_type = node.get("@type")
    types = raw_type if isinstance(raw_type, list) else ([raw_type] if raw_type is not None else [])
    is_product = any(
        isinstance(t, str) and t.rsplit("/", 1)[-1].lower() == "product"
        for t in types
    )
    if is_product and "image" in node:
        image_val = node["image"]
        candidates = image_val if isinstance(image_val, list) else [image_val]
        for cand in candidates:
            if isinstance(cand, str) and cand.strip():
                urls.append(cand.strip())
            elif isinstance(cand, dict):
                for key in ("url", "contentUrl"):
                    val = cand.get(key)
                    if isinstance(val, str) and val.strip():
                        urls.append(val.strip())
                        break
    for key, value in node.items():
        if key == "image":
            continue
        if isinstance(value, (dict, list)):
            urls.extend(_extract_jsonld_image_urls(value))
    return urls


def extract_product_image_from_html(html_text, base_url):
    if not html_text:
        return None
    parser = _ProductMetadataParser()
    try:
        parser.feed(html_text)
        parser.close()
    except Exception:
        pass

    jsonld_candidates = []
    for raw_block in parser.jsonld_blocks:
        try:
            parsed = json.loads(raw_block)
        except ValueError:
            continue
        jsonld_candidates.extend(_extract_jsonld_image_urls(parsed))

    ordered_candidates = []
    for key in ("og:image:secure_url", "og:image"):
        if key in parser.meta_images:
            ordered_candidates.append(parser.meta_images[key])
    ordered_candidates.extend(jsonld_candidates)
    for key in ("twitter:image", "twitter:image:src"):
        if key in parser.meta_images:
            ordered_candidates.append(parser.meta_images[key])

    for candidate in ordered_candidates:
        resolved = urljoin(base_url, candidate.strip())
        clean = sanitize_web_url(resolved, require_https=True)
        if clean is not None:
            return clean
    return None


def _read_bounded_body(response, encoding, max_bytes=MAX_ENRICH_BODY_BYTES):
    chunks = []
    total = 0
    while total < max_bytes:
        chunk = response.read(min(16384, max_bytes - total))
        if not chunk:
            break
        chunks.append(chunk)
        total += len(chunk)
    raw = b"".join(chunks)
    enc = (encoding or "").strip().lower()
    if enc == "gzip":
        decompressor = zlib.decompressobj(16 + zlib.MAX_WBITS)
        try:
            return decompressor.decompress(raw, max_bytes)
        except zlib.error:
            try:
                return gzip.decompress(raw)[:max_bytes]
            except OSError:
                return b""
    if enc == "deflate":
        for wbits in (zlib.MAX_WBITS, -zlib.MAX_WBITS):
            try:
                return zlib.decompressobj(wbits).decompress(raw, max_bytes)
            except zlib.error:
                continue
        return b""
    return raw


def _fetch_shopping_metadata(raw_url, *, resolve_image=True, timeout=ENRICH_TIMEOUT_SECONDS):
    """Best-effort, SSRF-guarded redirect unwrap and HTML product image extraction."""
    deadline = time.monotonic() + max(timeout, ENRICH_TOTAL_BUDGET_SECONDS)
    current_url = raw_url
    last_safe_url = None
    ssl_context = ssl.create_default_context()
    method = "GET" if resolve_image else "HEAD"

    for _hop in range(MAX_ENRICH_REDIRECTS + 1):
        remaining = deadline - time.monotonic()
        if remaining <= 0.1:
            return {"final_url": last_safe_url, "image_url": None, "error": "timeout"}
        try:
            parsed, host, port, pinned_ip = _resolve_public_target(current_url)
        except ValueError as exc:
            return {"final_url": last_safe_url, "image_url": None, "error": str(exc)}

        last_safe_url = current_url
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"
        headers = {
            "Host": host if (port in (80, 443)) else f"{host}:{port}",
            "User-Agent": ENRICH_USER_AGENT,
            "Accept": "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-GB,en;q=0.9",
            "Accept-Encoding": "gzip, deflate",
            "Connection": "close",
        }
        hop_timeout = min(timeout, remaining)
        conn = None
        try:
            if parsed.scheme.lower() == "https":
                conn = _PinnedHTTPSConnection(
                    host, port, pinned_ip=pinned_ip, timeout=hop_timeout, context=ssl_context,
                )
            else:
                conn = _PinnedHTTPConnection(host, port, pinned_ip=pinned_ip, timeout=hop_timeout)
            conn.request(method, path, headers=headers)
            resp = conn.getresponse()
            status = resp.status
            if status in (301, 302, 303, 307, 308):
                location = resp.getheader("Location")
                resp.read(1024)
                if not location:
                    return {"final_url": last_safe_url, "image_url": None, "error": "empty_redirect"}
                next_url = urljoin(current_url, location.strip())
                if sanitize_web_url(next_url) is None:
                    return {"final_url": last_safe_url, "image_url": None, "error": "unsafe_redirect"}
                current_url = next_url
                continue
            if method == "HEAD" and status in (405, 501):
                resp.read(1024)
                method = "GET"
                continue
            if not (200 <= status < 300):
                return {"final_url": last_safe_url, "image_url": None, "error": f"http_{status}"}
            if not resolve_image:
                return {"final_url": last_safe_url, "image_url": None, "error": None}
            content_type = (resp.getheader("Content-Type") or "").lower()
            if content_type and not any(t in content_type for t in ("text/html", "application/xhtml", "text/plain")):
                return {"final_url": last_safe_url, "image_url": None, "error": "non_html"}
            body = _read_bounded_body(resp, resp.getheader("Content-Encoding"))
            charset = "utf-8"
            charset_match = re.search(r"charset=([A-Za-z0-9._-]+)", content_type)
            if charset_match:
                charset = charset_match.group(1)
            try:
                html_text = body.decode(charset, errors="replace")
            except LookupError:
                html_text = body.decode("utf-8", errors="replace")
            image_url = extract_product_image_from_html(html_text, last_safe_url)
            return {
                "final_url": last_safe_url,
                "image_url": image_url,
                "error": None if image_url else "no_image_found",
            }
        except (OSError, http.client.HTTPException, ssl.SSLError) as exc:
            return {"final_url": last_safe_url, "image_url": None, "error": type(exc).__name__}
        finally:
            if conn is not None:
                try:
                    conn.close()
                except OSError:
                    pass
    return {"final_url": last_safe_url, "image_url": None, "error": "too_many_redirects"}


def _parse_shopping_item(raw, index, *, seen_ids):
    if not isinstance(raw, dict):
        raise ValueError(f"Shopping item at index {index} must be a JSON object.")
    unknown = set(raw) - ALLOWED_SHOPPING_ITEM_KEYS
    if unknown:
        raise ValueError(f"Unexpected shopping item field(s) at index {index}: {', '.join(sorted(unknown))}.")

    title = _clean_line(raw.get("title"), MAX_SHOPPING_ITEM_TITLE_LEN)
    if not title:
        raise ValueError(f"Shopping item at index {index} requires a non-empty `title`.")

    price = _clean_line(raw.get("price"), MAX_SHOPPING_PRICE_LEN)
    if not price:
        raise ValueError(f"Shopping item {title!r} requires a non-empty `price`.")

    summary = _clean_line(raw.get("summary"), MAX_SHOPPING_SUMMARY_LEN)
    if not summary:
        raise ValueError(f"Shopping item {title!r} requires a non-empty `summary`.")

    raw_url = raw.get("url")
    if not isinstance(raw_url, str) or not raw_url.strip():
        raise ValueError(f"Shopping item {title!r} requires a valid http:// or https:// `url`.")
    url = sanitize_web_url(raw_url, require_https=False)
    if url is None:
        raise ValueError(f"Shopping item {title!r} has an invalid `url` (must be http:// or https://).")

    raw_id = raw.get("id")
    if raw_id is None or (isinstance(raw_id, str) and not raw_id.strip()):
        item_id = f"item_{index + 1}"
        while item_id in seen_ids:
            item_id = f"item_{index + 1}_{len(seen_ids) + 1}"
    elif isinstance(raw_id, str) and CARD_ID_RE.fullmatch(raw_id.strip()):
        item_id = raw_id.strip()
        if item_id in seen_ids:
            raise ValueError(f"Duplicate shopping item `id`: {item_id!r}.")
    else:
        raise ValueError("Shopping item `id` must match ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$.")
    seen_ids.add(item_id)

    for opt_key in ("merchant", "image_url", "badge", "variant", "rating"):
        if opt_key in raw and raw[opt_key] is not None and not isinstance(raw[opt_key], str):
            raise ValueError(f"Shopping item {item_id!r} `{opt_key}` must be a string.")

    raw_image = raw.get("image_url")
    image_url = None
    if isinstance(raw_image, str) and raw_image.strip():
        image_url = sanitize_web_url(raw_image, require_https=True)
        if image_url is None:
            raise ValueError(
                f"Shopping item {item_id!r} `image_url` must be a valid https:// URL (or omit it for auto-discovery)."
            )

    explicit_merchant = _clean_line(raw.get("merchant"), MAX_SHOPPING_MERCHANT_LEN)
    item = {
        "id": item_id,
        "title": title,
        "price": price,
        "merchant": explicit_merchant or _display_host(url)[:MAX_SHOPPING_MERCHANT_LEN],
        "summary": summary,
        "url": url,
    }
    if image_url is not None:
        item["image_url"] = image_url
    for key, max_len in (
        ("badge", MAX_SHOPPING_BADGE_LEN),
        ("variant", MAX_SHOPPING_VARIANT_LEN),
        ("rating", MAX_SHOPPING_RATING_LEN),
    ):
        cleaned = _clean_line(raw.get(key), max_len)
        if cleaned:
            item[key] = cleaned
    return item, explicit_merchant is None


def build_shopping_cards_payload(arguments, *, fetcher=None):
    if not isinstance(arguments, dict):
        raise ValueError("Tool arguments must be a JSON object.")
    unknown = set(arguments) - ALLOWED_SHOPPING_ARG_KEYS
    if unknown:
        raise ValueError(f"Unexpected argument(s): {', '.join(sorted(unknown))}.")

    if "title" in arguments and arguments["title"] is not None and not isinstance(arguments["title"], str):
        raise ValueError("`title` must be a string.")
    shelf_title = _clean_line(arguments.get("title"), MAX_SHOPPING_TITLE_LEN)

    enrich = arguments.get("enrich", True)
    if not isinstance(enrich, bool):
        raise ValueError("`enrich` must be a boolean.")

    raw_items = arguments.get("items")
    if not isinstance(raw_items, list) or not (1 <= len(raw_items) <= MAX_SHOPPING_ITEMS):
        raise ValueError(f"`items` must be a list of 1 to {MAX_SHOPPING_ITEMS} products.")

    seen_ids = set()
    parsed_entries = [_parse_shopping_item(entry, idx, seen_ids=seen_ids) for idx, entry in enumerate(raw_items)]
    items = [entry[0] for entry in parsed_entries]
    derived_merchant = [entry[1] for entry in parsed_entries]

    resolved_urls = 0
    resolved_images = 0
    enrichment_attempted = False
    enrichment_errors = {}

    if enrich:
        fetch_fn = fetcher if callable(fetcher) else _fetch_shopping_metadata
        targets = []
        for idx, item in enumerate(items):
            needs_image = "image_url" not in item
            needs_unwrap = _looks_like_redirect_url(item["url"])
            if needs_image or needs_unwrap:
                targets.append((idx, item["url"], needs_image))
        if targets:
            enrichment_attempted = True

            def _run_one(target):
                idx, url, needs_image = target
                try:
                    return idx, fetch_fn(url, resolve_image=needs_image)
                except Exception as exc:
                    return idx, {"final_url": None, "image_url": None, "error": type(exc).__name__}

            max_workers = min(4, len(targets))
            if max_workers == 1:
                results = [_run_one(targets[0])]
            else:
                with ThreadPoolExecutor(max_workers=max_workers) as pool:
                    results = list(pool.map(_run_one, targets))

            for idx, meta in results:
                if not isinstance(meta, dict):
                    continue
                item = items[idx]
                final_url = sanitize_web_url(meta.get("final_url"), require_https=False)
                if final_url and final_url != item["url"]:
                    item["url"] = final_url
                    resolved_urls += 1
                    if derived_merchant[idx]:
                        item["merchant"] = _display_host(final_url)[:MAX_SHOPPING_MERCHANT_LEN]
                if "image_url" not in item:
                    discovered_img = sanitize_web_url(meta.get("image_url"), require_https=True)
                    if discovered_img:
                        item["image_url"] = discovered_img
                        resolved_images += 1
                    elif meta.get("error"):
                        enrichment_errors[item["id"]] = str(meta["error"])

    shelf = {"items": items}
    if shelf_title:
        shelf = {"title": shelf_title, "items": items}

    serialized = json.dumps(shelf, ensure_ascii=False, indent=2).replace("```", r"\u0060\u0060\u0060")
    result = {
        "item_count": len(items),
        "card_block": f"```shopping\n{serialized}\n```",
        "instruction": "Include card_block verbatim in your reply.",
    }
    unresolved_images = [item["id"] for item in items if "image_url" not in item]
    if unresolved_images:
        result["unresolved_images"] = unresolved_images
    if enrichment_attempted:
        enrichment_info = {
            "resolved_urls": resolved_urls,
            "resolved_images": resolved_images,
        }
        if enrichment_errors:
            enrichment_info["notes"] = enrichment_errors
        result["enrichment"] = enrichment_info
    return result


def build_cron_mandate_payload(arguments):
    if not isinstance(arguments, dict):
        raise ValueError("Arguments must be a JSON object.")
    unknown = sorted(set(arguments) - ALLOWED_CRON_MANDATE_ARG_KEYS)
    if unknown:
        raise ValueError(f"Unknown argument(s): {', '.join(unknown)}")

    job_id = str(arguments.get("job_id") or "").strip()
    if not job_id or not JOB_ID_RE.fullmatch(job_id):
        raise ValueError("job_id must be 1..128 alphanumeric, '.', '_', ':', or '-' characters.")
    name = str(arguments.get("name") or "").strip()
    if not name or len(name) > MAX_TITLE_LEN:
        raise ValueError(f"name is required (max {MAX_TITLE_LEN} chars).")
    instruction = str(arguments.get("instruction") or "").strip()
    if not instruction or len(instruction) > MAX_CRON_MANDATE_INSTRUCTION_LEN:
        raise ValueError(f"instruction is required (max {MAX_CRON_MANDATE_INSTRUCTION_LEN} chars).")

    raw_tools = arguments.get("allowed_tools")
    if not isinstance(raw_tools, list) or not raw_tools or len(raw_tools) > MAX_CRON_MANDATE_TOOLS:
        raise ValueError(f"allowed_tools must be a list of 1..{MAX_CRON_MANDATE_TOOLS} concrete tool references.")
    allowed_tools = []
    seen = set()
    for item in raw_tools:
        if not isinstance(item, str):
            raise ValueError("allowed_tools items must be strings.")
        pat = item.strip()
        if not pat or len(pat) > MAX_CRON_MANDATE_TOOL_LEN:
            raise ValueError(f"Each allowed tool must be 1..{MAX_CRON_MANDATE_TOOL_LEN} chars.")
        low = pat.lower()
        stripped = low[4:] if low.startswith("mcp:") else low
        if stripped in ("*", "*:*", "*/*", "*/*:*") or stripped.startswith("*/") or stripped.startswith("*:"):
            raise ValueError(f"Catch-all wildcard pattern rejected in allowed_tools: {pat!r}")
        if pat not in seen:
            seen.add(pat)
            allowed_tools.append(pat)

    raw_max = arguments.get("max_writes_per_run", 25)
    if isinstance(raw_max, bool) or not isinstance(raw_max, int) or raw_max < 1 or raw_max > 500:
        raise ValueError("max_writes_per_run must be an integer between 1 and 500.")

    mandate = {
        "job_id": job_id,
        "name": name,
        "allowed_tools": allowed_tools,
        "instruction": instruction,
        "max_writes_per_run": raw_max,
    }
    agent_id = str(arguments.get("agent_id") or "").strip()
    if agent_id:
        if len(agent_id) > 64:
            raise ValueError("agent_id must be at most 64 chars.")
        mandate["agent_id"] = agent_id
    schedule = str(arguments.get("schedule") or "").strip()
    if schedule:
        if len(schedule) > MAX_CRON_MANDATE_SCHEDULE_LEN:
            raise ValueError(f"schedule must be at most {MAX_CRON_MANDATE_SCHEDULE_LEN} chars.")
        mandate["schedule"] = schedule
    reason = str(arguments.get("reason") or "").strip()
    if reason:
        if len(reason) > MAX_CRON_MANDATE_REASON_LEN:
            raise ValueError(f"reason must be at most {MAX_CRON_MANDATE_REASON_LEN} chars.")
        mandate["reason"] = reason

    serialized = json.dumps(mandate, ensure_ascii=False, indent=2).replace("```", r"\u0060\u0060\u0060")
    return {
        "ok": True,
        "job_id": job_id,
        "mandate": mandate,
        "mandate_block": f"```signet-cron-mandate\n{serialized}\n```",
        "instruction": "Include mandate_block verbatim in your reply so Riptide renders the native Face ID Cron Mandate card.",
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
            if name == PRESENT_SHOPPING_CARDS:
                return build_shopping_cards_payload(arguments)
            if name == PRESENT_CRON_MANDATE:
                return build_cron_mandate_payload(arguments)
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
