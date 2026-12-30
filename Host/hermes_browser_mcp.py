"""Give a paired Codex App Server chat access to Chrome through Hermes computer use."""

import argparse
import base64
from contextlib import contextmanager, nullcontext, redirect_stdout
import hmac
import http.client
from importlib import import_module
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
from threading import Event, Lock, Thread
import time
import urllib.error
import urllib.parse
import urllib.request

from hermes_chrome_profile import BrowserRoute, browser_route, profile_slug
from hermes_screen import BrowserWindow, ScreenError, VIEWER_MARKER_NAME
from mcp_stdio import MCPServer, ToolContent

SERVER = "riptide_hermes_browser"
PURCHASE_CHOICE_PREFIX = "Approve purchase: "
PURCHASE_APPROVAL_FIELDS = {
    "merchant", "items", "total_minor", "currency", "total_display",
    "shipping_address", "payment_method", "checkout_action", "ttl_seconds",
    "wait_for_approval",
}
INPUT_ACTIONS = {"click", "scroll", "type", "key"}
INPUT_FIELDS = {"action", "element", "element_token", "coordinate", "direction", "amount", "text", "keys"}
CUA_OBSERVE_TARGETS = {
    "status": None,
    "window": "get_window_state",
    "browser": "get_browser_state",
    "page": "page",
    "extract": None,
    "desktop": "get_desktop_state",
    "windows": "list_windows",
    "apps": "list_apps",
}
CUA_OBSERVE_FIELDS = {
    "target", "pid", "window_id", "target_id", "tab_id", "query", "since",
    "include_screenshot", "include_snapshot", "max_elements", "format",
    "snapshot_format", "scope_ref", "continuation", "max_image_dimension",
    "screenshot_clip", "screenshot_format", "screenshot_quality", "session",
    "page_action", "css_selector", "attributes",
    "queries", "include_text", "max_text_chars", "include_browser_state",
}
CUA_EXTRACT_MAX_QUERIES = 12
CUA_BROWSER_ACTIONS = {
    "prepare": "browser_prepare",
    "navigate": "browser_navigate",
    "click": "browser_click",
    "type": "browser_type",
    "select": "browser_select",
    "pointer": "browser_pointer",
    "dialog": "browser_dialog",
    "batch": None,
}
CUA_BROWSER_FIELDS = {
    "action", "pid", "window_id", "target_id", "tab_id", "url", "ref", "x", "y",
    "from_x", "from_y", "to_x", "to_y", "text", "replace", "mode", "label", "value",
    "button", "delivery_mode", "input_route", "strategy", "dialog_id", "accept",
    "prompt_text", "pointer_action", "direction", "amount", "session",
    "steps", "delay_ms", "observe_after",
}
CUA_BATCH_MAX_STEPS = 12
CUA_BATCH_STEP_ACTIONS = {
    "click": "browser_click",
    "type": "browser_type",
    "select": "browser_select",
    "pointer": "browser_pointer",
    "wait": None,
}
CUA_BATCH_POINTER_ACTIONS = {"scroll", "hover", "move"}
CUA_BATCH_STEP_FIELDS = {
    "action", "ref", "text", "replace", "mode", "label", "value",
    "button", "pointer_action", "direction", "amount", "ms",
}
CUA_BROWSER_AUTO_OBSERVE_ACTIONS = {"navigate", "click", "type", "select", "dialog"}
CUA_DESKTOP_ACTIONS = {
    "click", "double_click", "right_click", "type_text", "set_value",
    "press_key", "hotkey", "scroll", "drag", "invoke_menu", "launch_app", "bring_to_front",
    "batch",
}
CUA_DESKTOP_FIELDS = {
    "action", "pid", "window_id", "target", "element_token", "x", "y",
    "from_x", "from_y", "to_x", "to_y", "text", "value", "key", "keys",
    "modifier", "button", "direction", "amount", "delivery_mode", "menu_path",
    "app", "app_name", "session", "post_action_wait",
    "steps", "delay_ms", "observe_after",
}
CUA_DESKTOP_BATCH_STEP_ACTIONS = {
    "click", "double_click", "set_value", "type_text",
    "scroll", "move_cursor", "press_key", "hotkey", "wait",
}
CUA_DESKTOP_BATCH_STEP_FIELDS = {
    "action", "element_token", "text", "value", "key", "keys",
    "button", "direction", "amount", "delivery_mode", "post_action_wait", "ms",
}
CUA_DESKTOP_SAFE_NAV_KEYS = {
    "up", "down", "left", "right", "pageup", "pagedown", "page_up", "page_down",
    "home", "end", "escape", "tab", "f5", "shift+tab",
    "ctrl+l", "cmd+l", "ctrl+t", "cmd+t", "ctrl+f", "cmd+f",
    "ctrl+a", "cmd+a", "ctrl+r", "cmd+r",
}
_CUA_KEY_ALIASES = {
    "control": "ctrl", "ctrl": "ctrl", "command": "cmd", "cmd": "cmd",
    "meta": "cmd", "super": "cmd", "win": "cmd", "esc": "escape",
    "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right",
    "prior": "pageup", "next": "pagedown",
}


def _normalize_desktop_key_combo(step):
    raw = step.get("keys")
    if raw is None:
        raw = step.get("key")
    if isinstance(raw, list):
        parts = [str(p).strip().lower() for p in raw if str(p).strip()]
    elif isinstance(raw, str):
        parts = [p.strip().lower() for p in raw.strip().split("+") if p.strip()]
    else:
        return ""
    if not parts or len(parts) > 2:
        return ""
    norm = [_CUA_KEY_ALIASES.get(p, p) for p in parts]
    if len(norm) == 2:
        if norm[0] not in {"ctrl", "cmd", "shift", "alt", "option"} or norm[1] in {"ctrl", "cmd", "shift", "alt", "option"}:
            return ""
        return f"{norm[0]}+{norm[1]}"
    return norm[0]
HANDOFF_ACTIVITY_INTERVAL = 2
HANDOFF_SOCKET_ENV = "RIPTIDE_HANDOFF_SOCKET"
HANDOFF_TOKEN_ENV = "RIPTIDE_HANDOFF_TOKEN"
HANDOFF_BRIDGE_TIMEOUT = 300
PURCHASE_APPROVAL_BRIDGE_TIMEOUT = 1800
PURCHASE_BINDING_TTL_SECONDS = PURCHASE_APPROVAL_BRIDGE_TIMEOUT + 300
_SAFE_MANDATE_ID_RE = re.compile(r"^pm_[A-Za-z0-9_-]{8,64}$")
_BROWSER_REF_BUCKETS = ("refs", "action_refs", "elements", "content_refs", "nodes", "interactive_elements")
_REBINDABLE_BROWSER_ERROR_CODES = {
    "browser_ref_stale",
    "browser_consent_required",
    "browser_requires_setup",
    "browser_binding_stale",
    "browser_binding_lost",
    "browser_not_bound",
    "browser_target_not_found",
    "browser_tab_not_found",
    "browser_session_not_found",
    "browser_session_expired",
    "invalid_target",
    "unknown_target",
    "target_not_found",
    "tab_not_found",
    "stale_ref",
}
_REBINDABLE_BROWSER_ERROR_SUBSTRINGS = (
    "not a live binding",
    "requires an explicit session",
    "no live binding",
    "not bound",
    "unknown target",
    "unknown tab",
    "unknown session",
    "session not found",
    "session expired",
    "stale ref",
    "ref is stale",
    "browser_ref_stale",
    "browser_consent_required",
    "browser_requires_setup",
    "browser_binding_stale",
    "browser_binding_lost",
    "browser_target_not_found",
    "browser_tab_not_found",
    "browser_session_not_found",
    "call get_browser_state",
    "call browser_prepare",
)
_PREPARE_BROWSER_ERROR_CODES = {"browser_requires_setup", "browser_consent_required"}
_PREPARE_BROWSER_ERROR_SUBSTRINGS = (
    "browser_requires_setup",
    "browser_consent_required",
    "browser_prepare",
)


def _extract_cua_result_dict(result):
    if isinstance(result, dict):
        return result
    if isinstance(result, ToolContent):
        candidates = []
        for block in result.content:
            if not isinstance(block, dict) or block.get("type") != "text":
                continue
            txt = str(block.get("text") or "").strip()
            if not txt.startswith("{"):
                continue
            try:
                parsed = json.loads(txt)
            except ValueError:
                continue
            if isinstance(parsed, dict):
                candidates.append(parsed)
        if not candidates:
            return None
        if len(candidates) == 1:
            return candidates[0]
        for cand in candidates:
            if any(
                k in cand
                for k in (
                    "refs",
                    "action_refs",
                    "elements",
                    "content_refs",
                    "tabs",
                    "target_id",
                    "error",
                    "refusal",
                    "effect",
                )
            ):
                return cand
        return candidates[0]
    return None


def _format_driver_error_value(val):
    if val is None or val is False:
        return ""
    if isinstance(val, str):
        return val.strip()
    if isinstance(val, dict):
        code = str(val.get("code") or "").strip()
        msg = ""
        for k in ("message", "reason", "error"):
            v = val.get(k)
            if isinstance(v, str) and v.strip():
                msg = v.strip()
                break
        if not msg:
            detail = val.get("detail")
            if isinstance(detail, str) and detail.strip():
                msg = detail.strip()
            elif isinstance(detail, dict):
                for k in ("message", "reason"):
                    v = detail.get(k)
                    if isinstance(v, str) and v.strip():
                        msg = v.strip()
                        break
        if code and msg:
            if msg.lower().startswith(code.lower()):
                return msg
            return f"{code}: {msg}"
        if msg:
            return msg
        if code:
            return code
        return json.dumps(val, sort_keys=True, ensure_ascii=True) if val else ""
    return str(val).strip()


def _checkout_action_error(result):
    """Return a non-empty error description if a checkout driver result failed or was refused."""
    data = _extract_cua_result_dict(result)
    if not isinstance(data, dict):
        return ""
    top_code = str(data.get("code") or "").strip()

    def _with_top_code(msg):
        if top_code and not msg.lower().startswith(top_code.lower()):
            return f"{top_code}: {msg}"
        return msg

    if "error" in data and data["error"] not in (None, False, "", {}):
        formatted = _format_driver_error_value(data["error"])
        if formatted:
            return _with_top_code(formatted)
    if "refusal" in data and data["refusal"] not in (None, False, "", {}):
        formatted = _format_driver_error_value(data["refusal"])
        if formatted:
            return _with_top_code(formatted)
    effect = str(data.get("effect") or "").strip().lower()
    if effect == "refused":
        msg = ""
        for k in ("message", "reason", "text"):
            v = data.get(k)
            if isinstance(v, str) and v.strip():
                msg = v.strip()
                break
        if top_code and msg:
            return f"{top_code}: {msg}"
        return msg or top_code or "action refused by driver"
    if data.get("ok") is False:
        msg = ""
        for k in ("reason", "message", "text"):
            v = data.get(k)
            if isinstance(v, str) and v.strip():
                msg = v.strip()
                break
        if top_code and msg:
            return f"{top_code}: {msg}"
        return msg or top_code or "action returned ok=false"
    return ""


def _extract_driver_error_codes(data):
    codes = set()
    if not isinstance(data, dict):
        return codes
    for container in (data, data.get("error"), data.get("refusal"), data.get("detail")):
        if isinstance(container, dict):
            code = str(container.get("code") or "").strip().lower()
            if code:
                codes.add(code)
            nested_detail = container.get("detail")
            if isinstance(nested_detail, dict):
                ncode = str(nested_detail.get("code") or "").strip().lower()
                if ncode:
                    codes.add(ncode)
    return codes


def _is_rebindable_browser_error(result):
    err_text = _checkout_action_error(result)
    if not err_text:
        return False
    data = _extract_cua_result_dict(result) or {}
    if _extract_driver_error_codes(data) & _REBINDABLE_BROWSER_ERROR_CODES:
        return True
    lower = err_text.lower()
    return any(sub in lower for sub in _REBINDABLE_BROWSER_ERROR_SUBSTRINGS)


def _needs_browser_prepare(result):
    data = _extract_cua_result_dict(result)
    if not isinstance(data, dict):
        return False
    if _extract_driver_error_codes(data) & _PREPARE_BROWSER_ERROR_CODES:
        return True
    for container in (data, data.get("error"), data.get("refusal")):
        if not isinstance(container, dict):
            continue
        detail = container.get("detail")
        if isinstance(detail, dict):
            if str(detail.get("next_action") or "").strip().lower() == "browser_prepare":
                return True
            next_call = detail.get("next_call")
            if isinstance(next_call, dict):
                tool = str(next_call.get("tool") or next_call.get("name") or "").strip().lower()
                if tool == "browser_prepare":
                    return True
    err_text = _checkout_action_error(result).lower()
    return any(sub in err_text for sub in _PREPARE_BROWSER_ERROR_SUBSTRINGS)


def _url_origin(url):
    raw = str(url or "").strip()
    if not raw:
        return ""
    try:
        parsed = urllib.parse.urlsplit(raw)
    except ValueError:
        return ""
    scheme = (parsed.scheme or "").lower()
    if scheme not in ("http", "https") or not parsed.netloc:
        return ""
    return f"{scheme}://{parsed.netloc.lower()}"


def _url_without_fragment(url):
    raw = str(url or "").strip()
    if not raw:
        return ""
    try:
        parsed = urllib.parse.urlsplit(raw)
    except ValueError:
        return raw
    return urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, parsed.path, parsed.query, ""))


def _normalize_ref_frame(item):
    raw = item.get("frame")
    if raw is None:
        raw = item.get("frame_kind")
    if isinstance(raw, str):
        return raw.strip()
    if isinstance(raw, dict):
        stable = {}
        for k in ("kind", "name", "origin", "url", "is_main"):
            v = raw.get(k)
            if isinstance(v, str) and v.strip():
                stable[k] = v.strip()
            elif isinstance(v, bool):
                stable[k] = v
        if stable:
            if set(stable) == {"kind"}:
                return str(stable["kind"])
            return json.dumps(stable, sort_keys=True, separators=(",", ":"))
        return json.dumps(raw, sort_keys=True, separators=(",", ":"))
    return ""


def _extract_browser_url_from_payload(payload, *, tab_id=""):
    if not isinstance(payload, dict):
        return ""
    for key in ("url", "page_url"):
        val = payload.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    for tab_key in ("active_tab", "tab", "page"):
        obj = payload.get(tab_key)
        if isinstance(obj, dict):
            for key in ("url", "page_url"):
                val = obj.get(key)
                if isinstance(val, str) and val.strip():
                    return val.strip()
    if tab_id and isinstance(payload.get("tabs"), list):
        for tab in payload["tabs"]:
            if not isinstance(tab, dict):
                continue
            tid = str(tab.get("tab_id") or tab.get("id") or "").strip()
            if tid == tab_id:
                for key in ("url", "page_url"):
                    val = tab.get(key)
                    if isinstance(val, str) and val.strip():
                        return val.strip()
    return ""


def _iter_browser_ref_buckets(payload):
    if not isinstance(payload, dict):
        return
    seen_buckets = set()
    for bucket in _BROWSER_REF_BUCKETS:
        items = payload.get(bucket)
        if isinstance(items, list):
            seen_buckets.add(bucket)
            yield bucket, items
    for container_key in ("semantic", "snapshot"):
        nested = payload.get(container_key)
        if isinstance(nested, dict):
            for bucket in _BROWSER_REF_BUCKETS:
                if bucket in seen_buckets:
                    continue
                items = nested.get(bucket)
                if isinstance(items, list):
                    seen_buckets.add(bucket)
                    yield bucket, items


def _ref_descriptor_identity_key(desc):
    actions = desc.get("actions") or []
    norm_actions = tuple(sorted({str(a).strip().lower() for a in actions if isinstance(a, str) and a.strip()}))
    return (
        str(desc.get("bucket") or "").strip(),
        str(desc.get("frame") or "").strip(),
        " ".join(str(desc.get("role") or "").split()).lower(),
        " ".join(str(desc.get("node") or "").split()).lower(),
        " ".join(str(desc.get("name") or "").split()),
        " ".join(str(desc.get("label") or "").split()),
        "" if desc.get("value") is None else str(desc.get("value")).strip(),
        norm_actions,
    )


def _has_ref_identity(desc):
    if not isinstance(desc, dict):
        return False
    for k in ("role", "node", "name", "label", "value"):
        v = desc.get(k)
        if isinstance(v, str) and v.strip():
            return True
    return False


def _extract_browser_ref_descriptors(payload, *, req_args=None, fallback_url=""):
    if not isinstance(payload, dict):
        return []
    req_args = req_args or {}
    tab_id = str(payload.get("tab_id") or req_args.get("tab_id") or "").strip()
    url = _extract_browser_url_from_payload(payload, tab_id=tab_id) or str(fallback_url or "").strip()
    snap_fmt = str(payload.get("snapshot_format") or "").strip()
    if not snap_fmt and isinstance(payload.get("snapshot"), dict):
        snap_fmt = str(payload["snapshot"].get("format") or payload["snapshot"].get("snapshot_format") or "").strip()
    if not snap_fmt:
        snap_fmt = str(req_args.get("snapshot_format") or "").strip()
    query = str(req_args.get("query") or payload.get("query") or "").strip()

    extracted = []
    seen_refs = set()
    for bucket, items in _iter_browser_ref_buckets(payload):
        bucket_entries = []
        counts = {}
        for item in items:
            if not isinstance(item, dict):
                continue
            ref_str = str(item.get("ref") or "").strip()
            if not ref_str or ref_str in seen_refs:
                continue
            seen_refs.add(ref_str)
            frame = _normalize_ref_frame(item)
            role = " ".join(str(item.get("role") or "").split()).lower()
            node = " ".join(str(item.get("node") or item.get("tag") or item.get("kind") or "").split()).lower()
            name = " ".join(str(item.get("name") or "").split())
            label = " ".join(str(item.get("label") or "").split())
            if not name and not label:
                label = " ".join(
                    str(item.get("text") or item.get("title") or item.get("placeholder") or "").split()
                )
            raw_val = item.get("value")
            value = "" if raw_val is None else str(raw_val).strip()
            raw_actions = item.get("actions")
            actions = (
                sorted({str(a).strip().lower() for a in raw_actions if isinstance(a, str) and a.strip()})
                if isinstance(raw_actions, list)
                else []
            )
            desc = {
                "bucket": bucket,
                "snapshot_format": snap_fmt,
                "url": url,
                "query": query,
                "frame": frame,
                "role": role,
                "node": node,
                "name": name,
                "label": label,
                "value": value,
                "actions": actions,
            }
            id_key = _ref_descriptor_identity_key(desc)
            counts[id_key] = counts.get(id_key, 0) + 1
            bucket_entries.append((ref_str, desc, id_key))

        indices = {}
        for ref_str, desc, id_key in bucket_entries:
            occ_idx = indices.get(id_key, 0)
            indices[id_key] = occ_idx + 1
            desc["occurrence_index"] = occ_idx
            desc["occurrence_count"] = counts[id_key]
            extracted.append((ref_str, desc))
    return extracted


def _match_ref_descriptor(expected_desc, candidates):
    if not _has_ref_identity(expected_desc):
        return None, "Stored checkout ref descriptor lacks identifying attributes."
    expected_count = expected_desc.get("occurrence_count", 1)
    expected_index = expected_desc.get("occurrence_index", 0)
    if (
        isinstance(expected_count, bool)
        or not isinstance(expected_count, int)
        or expected_count < 1
        or isinstance(expected_index, bool)
        or not isinstance(expected_index, int)
        or not (0 <= expected_index < expected_count)
    ):
        return None, "Stored checkout ref descriptor has invalid occurrence metadata."

    expected_key = _ref_descriptor_identity_key(expected_desc)
    matches = [ref_str for ref_str, cand_desc in candidates if _ref_descriptor_identity_key(cand_desc) == expected_key]
    if not matches:
        return None, "No matching checkout element found in refreshed snapshot."
    if expected_count == 1:
        if len(matches) == 1:
            return matches[0], ""
        return None, f"Ambiguous checkout element match: expected 1 match, found {len(matches)}."
    if len(matches) == expected_count:
        return matches[expected_index], ""
    return (
        None,
        f"Ambiguous duplicate checkout element count changed: expected {expected_count} matches, found {len(matches)}.",
    )


def _extract_bind_tabs(bind_data):
    if not isinstance(bind_data, dict):
        return []
    raw_tabs = []
    if isinstance(bind_data.get("tabs"), list):
        raw_tabs = bind_data["tabs"]
    else:
        for key in ("active_tab", "tab"):
            if isinstance(bind_data.get(key), dict):
                raw_tabs = [bind_data[key]]
                break
        if not raw_tabs and bind_data.get("tab_id"):
            raw_tabs = [
                {
                    "tab_id": bind_data.get("tab_id"),
                    "url": _extract_browser_url_from_payload(bind_data),
                    "active": True,
                }
            ]
    tabs = []
    for tab in raw_tabs:
        if not isinstance(tab, dict):
            continue
        tid = str(tab.get("tab_id") or tab.get("id") or "").strip()
        if not tid:
            continue
        turl = str(tab.get("url") or tab.get("page_url") or "").strip()
        tabs.append(
            {
                "tab_id": tid,
                "url": turl,
                "origin": _url_origin(turl),
                "active": tab.get("active"),
            }
        )
    return tabs


def _select_rebind_tab(tabs, *, expected_url="", grounded_origin=""):
    if not tabs:
        return None, "No browser tabs returned when rebinding checkout target."
    clean_expected_url = str(expected_url or "").strip()
    grounded = _url_origin(grounded_origin)
    expected_origin = _url_origin(clean_expected_url)
    if grounded and expected_origin and grounded != expected_origin:
        return (
            None,
            f"Checkout binding origin ({expected_origin}) does not match approved mandate origin ({grounded}).",
        )
    required_origin = grounded or expected_origin

    active_tabs = [t for t in tabs if t.get("active") is True]
    if len(active_tabs) > 1:
        return None, "Ambiguous active tabs returned when rebinding checkout target."
    if len(active_tabs) == 1:
        active = active_tabs[0]
        if required_origin:
            if active["origin"] != required_origin:
                observed = active["origin"] or active["url"] or "<unknown>"
                return (
                    None,
                    f"Active checkout tab origin mismatch: expected {required_origin}, observed {observed}.",
                )
            return active, ""
        if clean_expected_url:
            if active["url"] != clean_expected_url and _url_without_fragment(active["url"]) != _url_without_fragment(clean_expected_url):
                return (
                    None,
                    f"Active checkout tab URL mismatch: expected {clean_expected_url}, observed {active['url'] or '<unknown>'}.",
                )
            return active, ""
        return active, ""

    # No uniquely proven active tab (active is None/False on all tabs).
    if required_origin:
        origin_matches = [t for t in tabs if t["origin"] == required_origin]
        if not origin_matches:
            observed = ", ".join(t["origin"] or t["url"] or "<unknown>" for t in tabs)
            return (
                None,
                f"Checkout tab origin mismatch: expected {required_origin}, observed [{observed}].",
            )
        if len(origin_matches) == 1:
            return origin_matches[0], ""
        if clean_expected_url:
            exact = [t for t in origin_matches if t["url"] == clean_expected_url]
            if len(exact) == 1:
                return exact[0], ""
            no_frag = [
                t for t in origin_matches if _url_without_fragment(t["url"]) == _url_without_fragment(clean_expected_url)
            ]
            if len(no_frag) == 1:
                return no_frag[0], ""
        return None, f"Ambiguous checkout tabs on origin {required_origin} with no uniquely active tab."

    if clean_expected_url:
        exact = [t for t in tabs if t["url"] == clean_expected_url]
        if len(exact) == 1:
            return exact[0], ""
        no_frag = [t for t in tabs if _url_without_fragment(t["url"]) == _url_without_fragment(clean_expected_url)]
        if len(no_frag) == 1:
            return no_frag[0], ""
        return None, f"Checkout tab URL mismatch: expected {clean_expected_url}."

    if len(tabs) == 1:
        return tabs[0], ""
    return None, "Ambiguous browser tabs when rebinding checkout target."


def _is_coord_number(val):
    return isinstance(val, (int, float)) and not isinstance(val, bool)


def find_cua_driver(explicit=None, home=None):
    """Locate an installed cua-driver executable without installing anything at runtime."""
    candidates = []
    if explicit:
        candidates.append(Path(explicit))
    env_bin = os.environ.get("CUA_DRIVER_BIN", "").strip()
    if env_bin:
        candidates.append(Path(env_bin))
    if home:
        candidates.append(Path(home) / "bin" / "cua-driver")
    candidates.extend([
        Path.home() / ".hermes" / "bin" / "cua-driver",
        Path.home() / ".local" / "bin" / "cua-driver",
        Path("/usr/local/bin/cua-driver"),
    ])
    which = shutil.which("cua-driver")
    if which:
        candidates.append(Path(which))
    for path in candidates:
        try:
            if path.is_file() and os.access(path, os.X_OK):
                return path
        except OSError:
            continue
    return None


def _cua_desktop_env(window):
    """Build the isolated X11 environment for cua-driver on the paired bot-desktop."""
    if window is None or window.env is None:
        return None
    env = dict(window.env)
    env_file = window.state / "env"
    if env_file.is_file():
        try:
            for line in env_file.read_text("utf-8", errors="replace").splitlines():
                key, _, value = line.partition("=")
                if key in {"DBUS_SESSION_BUS_ADDRESS", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME"}:
                    env[key] = value
        except OSError:
            pass
    env.pop("WAYLAND_DISPLAY", None)
    env.update(GDK_BACKEND="x11", XDG_SESSION_TYPE="x11")
    env.setdefault("CUA_DRIVER_FAST_PATH", os.environ.get("CUA_DRIVER_FAST_PATH", "on"))
    BrowserWindow.ensure_at_spi(env)
    return env


class CuaDriverClient:
    """Zero-dependency stdio MCP client talking to cua-driver scoped to the paired bot-desktop."""

    def __init__(self, binary, *, timeout=30.0):
        self.binary = str(binary)
        self.timeout = float(timeout)
        self._lock = Lock()
        self._proc = None
        self._env_key = None
        self._req_id = 0

    def close(self):
        proc = self._proc
        self._proc = None
        self._env_key = None
        if proc is None:
            return
        try:
            if proc.stdin:
                proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
            except OSError:
                pass

    def _drain_stderr(self, stream):
        try:
            while True:
                line = stream.readline()
                if not line:
                    break
        except OSError:
            pass

    def _ensure_started(self, env):
        env_key = (env.get("DISPLAY"), env.get("XAUTHORITY"), env.get("DBUS_SESSION_BUS_ADDRESS"))
        if self._proc is not None and self._proc.poll() is None and self._env_key == env_key:
            return
        self.close()
        spawn_env = dict(env)
        spawn_env.setdefault("CUA_DRIVER_FAST_PATH", os.environ.get("CUA_DRIVER_FAST_PATH", "on"))
        proc = subprocess.Popen(
            [self.binary, "mcp", "--grant", "existing-profile"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=spawn_env,
        )
        if proc.stderr is not None:
            Thread(target=self._drain_stderr, args=(proc.stderr,), name="cua-driver-stderr", daemon=True).start()
        self._proc = proc
        self._env_key = env_key
        init_resp = self._rpc(
            "initialize",
            {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": SERVER, "version": "1"},
            },
        )
        if "error" in init_resp:
            self.close()
            raise ScreenError(f"cua-driver MCP initialize failed: {init_resp['error']}")
        self._notify("notifications/initialized", {})

    def _notify(self, method, params):
        if self._proc is None or self._proc.stdin is None:
            raise ScreenError("cua-driver process is not running.")
        frame = json.dumps({"jsonrpc": "2.0", "method": method, "params": params}, separators=(",", ":")) + "\n"
        self._proc.stdin.write(frame.encode("utf-8"))
        self._proc.stdin.flush()

    def _read_line_with_timeout(self):
        if self._proc is None or self._proc.stdout is None:
            raise ScreenError("cua-driver process is not running.")
        result = []
        done = Event()

        def reader():
            try:
                result.append(self._proc.stdout.readline())
            except OSError:
                result.append(b"")
            finally:
                done.set()

        t = Thread(target=reader, daemon=True)
        t.start()
        if not done.wait(self.timeout):
            self.close()
            raise ScreenError("cua-driver timed out waiting for an MCP response.")
        return result[0] if result else b""

    def _rpc(self, method, params):
        if self._proc is None or self._proc.stdin is None:
            raise ScreenError("cua-driver process is not running.")
        self._req_id += 1
        req_id = self._req_id
        frame = json.dumps(
            {"jsonrpc": "2.0", "id": req_id, "method": method, "params": params},
            separators=(",", ":"),
        ) + "\n"
        self._proc.stdin.write(frame.encode("utf-8"))
        self._proc.stdin.flush()
        while True:
            raw = self._read_line_with_timeout()
            if not raw:
                self.close()
                raise ScreenError("cua-driver exited unexpectedly.")
            line = raw.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if isinstance(msg, dict) and msg.get("id") == req_id:
                return msg

    def call_tool(self, tool_name, arguments, *, env):
        with self._lock:
            self._ensure_started(env)
            resp = self._rpc("tools/call", {"name": tool_name, "arguments": arguments})
        if "error" in resp:
            err = resp["error"]
            msg = err.get("message") if isinstance(err, dict) else str(err)
            return {"error": f"cua-driver {tool_name} failed: {msg}"}
        res = resp.get("result")
        if not isinstance(res, dict):
            return {"error": f"cua-driver {tool_name} returned an invalid response."}
        structured = res.get("structuredContent") if isinstance(res.get("structuredContent"), dict) else None
        content = res.get("content")
        if not isinstance(content, list):
            return structured if structured is not None else res
        if res.get("isError"):
            texts = [str(b.get("text") or "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
            return {"error": "\n".join(t for t in texts if t).strip() or f"cua-driver {tool_name} failed."}
        has_image = any(isinstance(b, dict) and b.get("type") == "image" and b.get("data") for b in content)
        if has_image:
            blocks = []
            for block in content:
                if not isinstance(block, dict):
                    continue
                btype = block.get("type")
                if btype == "text":
                    blocks.append({"type": "text", "text": str(block.get("text") or "")})
                elif btype == "image" and block.get("data"):
                    blocks.append({
                        "type": "image",
                        "mimeType": str(block.get("mimeType") or "image/png"),
                        "data": str(block["data"]),
                    })
            if structured is not None and not any(
                b.get("type") == "text" and b.get("text", "").lstrip().startswith("{") for b in blocks
            ):
                blocks.append({"type": "text", "text": json.dumps(structured, separators=(",", ":"))})
            return ToolContent(blocks)
        texts = [str(b.get("text") or "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
        joined = "\n".join(t for t in texts if t).strip()
        if structured is not None:
            if joined and "text" not in structured:
                return {**structured, "text": joined}
            return structured
        if joined.startswith("{"):
            try:
                parsed = json.loads(joined)
                if isinstance(parsed, dict):
                    return parsed
            except ValueError:
                pass
        return {"text": joined} if joined else {"ok": True}


def _profile_signet_credential_name(home):
    home = Path(home)
    slug = home.name if home.parent.name == "profiles" and home.name else "main"
    safe = "".join(c if (c.isalnum() or c in "._-") else "-" for c in slug)
    candidates = [f"signet-{safe}"]
    if not safe.startswith("vps-"):
        candidates.append(f"signet-vps-{safe}")
    if not safe.startswith(("vps-hermes-", "hermes-")):
        candidates.append(f"signet-vps-hermes-{safe}")
        candidates.append(f"signet-hermes-{safe}")
    cfg = home / "config.yaml"
    if cfg.is_file():
        try:
            text = cfg.read_text("utf-8", errors="replace")
            for line in text.splitlines():
                stripped = line.strip()
                if stripped.startswith("SIGNET_TOKEN_CREDENTIAL:"):
                    val = stripped.split(":", 1)[1].strip().strip("'\"")
                    if val:
                        return val
        except OSError:
            pass
    cred_dir_raw = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
    if cred_dir_raw:
        cred_dir = Path(cred_dir_raw)
        for cand in candidates:
            try:
                if (cred_dir / cand).is_file():
                    return cand
            except OSError:
                continue
        try:
            mounted = sorted(
                p.name
                for p in cred_dir.iterdir()
                if p.name.startswith("signet-") and not p.name.startswith("signet-host-key-") and p.is_file()
            )
        except OSError:
            mounted = []
        if len(mounted) == 1:
            return mounted[0]
    for cand in candidates:
        try:
            if (Path("/etc/credstore.encrypted") / f"{cand}.cred").is_file():
                return cand
        except OSError:
            continue
    return None


def connector(python, source, home, *, signet_reviewed_input=None):
    args = [str(Path(__file__).resolve()), "--hermes-source", str(source), "--profile", str(home)]
    if signet_reviewed_input is None:
        use_signet = (Path(home) / "signet.token").is_file() or _profile_signet_credential_name(home) is not None
    else:
        use_signet = bool(signet_reviewed_input)
    if use_signet:
        args.append("--signet-reviewed-input")
    return {"name": SERVER, "command": str(python), "args": args, "env": []}


def tool_definitions(schema, *, cua_available=False):
    properties = schema["parameters"]["properties"]
    input_properties = {key: value for key, value in properties.items() if key in INPUT_FIELDS}
    input_properties["action"] = {**properties["action"], "enum": sorted(INPUT_ACTIONS)}
    mcp_first = (
        "API/MCP-FIRST: Before using browser or desktop computer use for any connected service "
        "(Gmail, Google Workspace, GitHub, Netlify, FreeAgent, etc.), check Agent Signet (signet_search). "
        "If an integration is missing an API endpoint or OAuth scope, prefer expanding the Signet MCP server "
        "or asking the user to add/re-authorize it rather than grinding through slow multi-step browser clicking. "
    )
    legacy_tools = [
        {"name": "computer_use",
         "description": mcp_first
         + "Legacy pixel-capture fallback (only when cua-driver is unavailable). "
         "Use action=status before sign-in to check the Chrome route, action=capture before chrome_input, "
         "and pass the browser naturally in your reply (with present_ui_card kind='browser' when available) for manual steps.",
         "inputSchema": {"type": "object", "properties": {
             "action": {**properties["action"], "enum": ["status", "capture"]}, "mode": properties["mode"],
         }, "required": ["action"], "additionalProperties": False}},
        {"name": "chrome_input",
         "description": mcp_first
         + "Legacy pixel-input fallback (only when cua-driver is unavailable). "
         "Click, scroll, type or send a foreground key to the paired Chrome window after a fresh capture. "
         "For credentials, payment, verification, or manual steps, leave Chrome on that page and tell the user in your reply.",
         "inputSchema": {"type": "object", "properties": input_properties, "required": ["action"],
                         "additionalProperties": False}},
    ]
    checkout_tools = ["cua_browser", "cua_desktop"] if cua_available else ["cua_browser", "cua_desktop", "chrome_input"]
    cua_tools = [
        {"name": "cua_observe",
         "description": mcp_first
         + "Read-only desktop or browser observation via cua-driver. "
         "Use target='status' before sign-in to check whether shared Chrome is configured without opening Chrome, "
         "target='browser' for semantic DOM refs via CDP (supports snapshot_format='semantic_v2', scope_ref, query, continuation), "
         "target='page' for read-only page text or a single CSS DOM query (page_action='get_text'|'query_dom'), "
         "target='extract' to batch up to 12 read-only CSS DOM queries + page text (+ optional semantic_v2 browser state) in ONE call, "
         "target='window' for accessibility tree + element_token + screenshot (pass since='latest' and include_screenshot=false for fast diff reads), "
         "or target='desktop', 'windows', 'apps'. "
         "Pushes fresh trusted observations to Agent Signet before cua_browser / cua_desktop actions.",
         "inputSchema": {"type": "object", "properties": {
             "target": {"type": "string", "enum": sorted(CUA_OBSERVE_TARGETS), "default": "browser"},
             "pid": {"type": "integer"},
             "window_id": {"type": "integer"},
             "target_id": {"type": "string"},
             "tab_id": {"type": "string"},
             "query": {"type": "string"},
             "since": {"type": "string"},
             "include_screenshot": {"type": "boolean", "default": True},
             "include_snapshot": {"type": "boolean"},
             "max_elements": {"type": "integer"},
             "format": {"type": "string"},
             "snapshot_format": {"type": "string", "enum": ["dom_refs_v1", "semantic_v2"]},
             "scope_ref": {"type": "string"},
             "continuation": {"type": "string"},
             "max_image_dimension": {"type": "integer"},
             "screenshot_clip": {"type": "object"},
             "screenshot_format": {"type": "string", "enum": ["png", "jpeg"]},
             "screenshot_quality": {"type": "integer"},
             "session": {"type": "string"},
             "page_action": {"type": "string", "enum": ["get_text", "query_dom"]},
             "css_selector": {"type": "string"},
             "attributes": {"type": "array", "items": {"type": "string"}},
             "queries": {
                 "type": "array",
                 "maxItems": CUA_EXTRACT_MAX_QUERIES,
                 "items": {
                     "type": "object",
                     "properties": {
                         "name": {"type": "string", "maxLength": 64},
                         "css_selector": {"type": "string", "maxLength": 240},
                         "attributes": {"type": "array", "items": {"type": "string"}},
                         "limit": {"type": "integer", "minimum": 1, "maximum": 200},
                     },
                     "required": ["name", "css_selector"],
                     "additionalProperties": False,
                 },
             },
             "include_text": {"type": "boolean"},
             "max_text_chars": {"type": "integer", "minimum": 200, "maximum": 20000},
             "include_browser_state": {"type": "boolean"},
         }, "additionalProperties": False}},
        {"name": "cua_browser",
         "description": mcp_first
         + "Typed Chromium CDP browser actions via cua-driver (prepare, navigate, click, type, select, pointer, dialog, batch). "
         "Always prefer semantic refs from cua_observe(target='browser') over pixel coordinates. "
         "Single actions (navigate, click, type, select, dialog) and batch return a fresh semantic_v2 observation automatically "
         "when observe_after=true (default) and refresh Agent Signet's capture so you can chain the next action without a separate cua_observe turn. "
         "Use action='batch' with 1-12 declarative steps (click/type/select by semantic ref, scroll/hover pointer, or wait) "
         "to execute low-risk multi-step sequences (e.g. filling form fields or selecting options) in ONE Signet-reviewed turn. "
         "For credentials, 2FA, CAPTCHA, or manual steps, leave Chrome on that page and pass the browser to the user in your reply "
         "(using present_ui_card with kind='browser' when available) rather than waiting.",
         "inputSchema": {"type": "object", "properties": {
             "action": {"type": "string", "enum": sorted(CUA_BROWSER_ACTIONS)},
             "pid": {"type": "integer"},
             "window_id": {"type": "integer"},
             "target_id": {"type": "string"},
             "tab_id": {"type": "string"},
             "url": {"type": "string"},
             "ref": {"type": "string"},
             "x": {"type": "number"},
             "y": {"type": "number"},
             "from_x": {"type": "number"},
             "from_y": {"type": "number"},
             "to_x": {"type": "number"},
             "to_y": {"type": "number"},
             "text": {"type": "string"},
             "replace": {"type": "boolean"},
             "mode": {"type": "string"},
             "label": {"type": "string"},
             "value": {"type": "string"},
             "button": {"type": "string"},
             "delivery_mode": {"type": "string", "enum": ["background", "foreground"]},
             "input_route": {"type": "string"},
             "strategy": {"type": "object"},
             "dialog_id": {"type": "string"},
             "accept": {"type": "boolean"},
             "prompt_text": {"type": "string"},
             "pointer_action": {"type": "string"},
             "direction": {"type": "string"},
             "amount": {"type": "number"},
             "session": {"type": "string"},
             "steps": {
                 "type": "array",
                 "minItems": 1,
                 "maxItems": CUA_BATCH_MAX_STEPS,
                 "items": {
                     "type": "object",
                     "properties": {
                         "action": {"type": "string", "enum": sorted(CUA_BATCH_STEP_ACTIONS)},
                         "ref": {"type": "string"},
                         "text": {"type": "string"},
                         "replace": {"type": "boolean"},
                         "mode": {"type": "string"},
                         "label": {"type": "string"},
                         "value": {"type": "string"},
                         "button": {"type": "string"},
                         "pointer_action": {"type": "string", "enum": sorted(CUA_BATCH_POINTER_ACTIONS)},
                         "direction": {"type": "string"},
                         "amount": {"type": "number"},
                         "ms": {"type": "number", "minimum": 0, "maximum": 3000},
                     },
                     "required": ["action"],
                     "additionalProperties": False,
                 },
             },
             "delay_ms": {"type": "integer", "minimum": 0, "maximum": 1000},
             "observe_after": {"type": "boolean", "default": True},
         }, "required": ["action"], "additionalProperties": False}},
        {"name": "cua_desktop",
         "description": mcp_first
         + "Native desktop window actions via cua-driver (click, double_click, right_click, type_text, "
         "set_value, press_key, hotkey, scroll, drag, invoke_menu, launch_app, bring_to_front, batch). "
         "Prefer element_token from cua_observe(target='window') over pixel coordinates. "
         "Use action='batch' with 1-12 element_token-grounded steps and observe_after=true to execute multi-step native UI flows in ONE Signet-reviewed turn.",
         "inputSchema": {"type": "object", "properties": {
             "action": {"type": "string", "enum": sorted(CUA_DESKTOP_ACTIONS)},
             "pid": {"type": "integer"},
             "window_id": {"type": "integer"},
             "target": {"type": "object"},
             "element_token": {"type": "string"},
             "x": {"type": "number"},
             "y": {"type": "number"},
             "from_x": {"type": "number"},
             "from_y": {"type": "number"},
             "to_x": {"type": "number"},
             "to_y": {"type": "number"},
             "text": {"type": "string"},
             "value": {"type": "string"},
             "key": {"type": "string"},
             "keys": {"type": "array", "items": {"type": "string"}},
             "modifier": {"type": "array", "items": {"type": "string"}},
             "button": {"type": "string"},
             "direction": {"type": "string"},
             "amount": {"type": "number"},
             "delivery_mode": {"type": "string", "enum": ["background", "foreground"]},
             "menu_path": {"type": "array", "items": {"type": "string"}},
             "app": {"type": "string"},
             "app_name": {"type": "string"},
             "session": {"type": "string"},
             "post_action_wait": {"type": "string", "enum": ["default", "none"]},
             "steps": {
                 "type": "array",
                 "minItems": 1,
                 "maxItems": CUA_BATCH_MAX_STEPS,
                 "items": {
                     "type": "object",
                     "properties": {
                         "action": {"type": "string", "enum": sorted(CUA_DESKTOP_BATCH_STEP_ACTIONS)},
                         "element_token": {"type": "string"},
                         "text": {"type": "string"},
                         "value": {"type": "string"},
                         "key": {"type": "string"},
                         "keys": {"type": "array", "items": {"type": "string"}},
                         "button": {"type": "string"},
                         "direction": {"type": "string"},
                         "amount": {"type": "number"},
                         "delivery_mode": {"type": "string", "enum": ["background", "foreground"]},
                         "post_action_wait": {"type": "string", "enum": ["default", "none"]},
                         "ms": {"type": "number", "minimum": 0, "maximum": 3000},
                     },
                     "required": ["action"],
                     "additionalProperties": False,
                 },
             },
             "delay_ms": {"type": "integer", "minimum": 0, "maximum": 1000},
             "observe_after": {"type": "boolean"},
         }, "required": ["action"], "additionalProperties": False}},
        {"name": "request_purchase_approval",
         "description": (
             "Register an exact-order AP2 Cart Mandate in Agent Signet for the latest observed checkout "
             "screenshot and return an inline ```purchase-approval block immediately (non-blocking) so "
             "Riptide renders the native Face ID PurchaseApprovalCard and delivers a push notification "
             "without hitting MCP tool timeouts. Include the returned purchase_block verbatim in your reply "
             "and end your turn. Once the user approves with Face ID, call execute_approved_purchase(mandate_id). "
             "Always call cua_observe on the final checkout screen immediately before calling this tool."
         ),
         "inputSchema": {"type": "object", "properties": {
             "merchant": {"type": "string", "maxLength": 120},
             "items": {
                 "type": "array",
                 "minItems": 1,
                 "maxItems": 20,
                 "items": {
                     "type": "object",
                     "properties": {
                         "title": {"type": "string", "maxLength": 200},
                         "quantity": {"type": "integer", "minimum": 1, "maximum": 999},
                         "unit_price": {"type": "string", "maxLength": 40},
                         "variant": {"type": "string", "maxLength": 120},
                     },
                     "required": ["title", "quantity"],
                     "additionalProperties": False,
                 },
             },
             "total_minor": {"type": "integer", "minimum": 1},
             "currency": {"type": "string", "minLength": 3, "maxLength": 3},
             "total_display": {"type": "string", "maxLength": 40},
             "shipping_address": {"type": "string", "maxLength": 240},
             "payment_method": {"type": "string", "maxLength": 120},
             "ttl_seconds": {"type": "integer", "minimum": 30, "maximum": 300},
             "wait_for_approval": {
                 "type": "boolean",
                 "default": False,
                 "description": "Default false (non-blocking inline approval card). Set true only to block synchronously via elicit/clarify.",
             },
             "checkout_action": {
                 "type": "object",
                 "properties": {
                     "tool": {"type": "string", "enum": checkout_tools},
                     "args": {"type": "object"},
                 },
                 "required": ["tool", "args"],
                 "additionalProperties": False,
             },
         }, "required": ["merchant", "items", "total_minor", "currency", "total_display", "checkout_action"],
            "additionalProperties": False}},
        {"name": "execute_approved_purchase",
         "description": (
             "Verify a user's Face ID-signed Cart Mandate in Agent Signet against a fresh live capture of "
             "the checkout window, atomically consume the single-use mandate, and execute the exact signed "
             "Place Order click stored in Agent Signet. Fails closed if not approved, expired, already used, "
             "or if the checkout screen changed."
         ),
         "inputSchema": {"type": "object", "properties": {
             "mandate_id": {"type": "string", "minLength": 11, "maxLength": 67},
         }, "required": ["mandate_id"], "additionalProperties": False}},
    ]
    return cua_tools if cua_available else [*legacy_tools, *cua_tools]


def ask_purchase_approval_via_socket(socket_path, token, mandate_id, summary, *, timeout=PURCHASE_APPROVAL_BRIDGE_TIMEOUT):
    payload = json.dumps(
        {
            "token": token,
            "kind": "purchase_approval",
            "mandate_id": mandate_id,
            "summary": summary,
        },
        ensure_ascii=True,
    ).encode("utf-8") + b"\n"
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(socket_path)
            conn.sendall(payload)
            try:
                conn.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            chunks = []
            received = 0
            while received < 4096:
                chunk = conn.recv(4096 - received)
                if not chunk:
                    break
                chunks.append(chunk)
                received += len(chunk)
                if b"\n" in chunk:
                    break
        line = b"".join(chunks).split(b"\n", 1)[0].decode("utf-8", errors="replace").strip()
        if not line:
            return False
        reply = json.loads(line)
        return isinstance(reply, dict) and reply.get("accepted") is True
    except (OSError, ValueError):
        return False


def ask_purchase_approval(elicit, mandate_id, summary):
    # Prefer the explicit Riptide handoff socket when injected (e.g. Antigravity ACP 1.5.26+,
    # which advertises MCP elicitation capabilities during initialize but rejects elicitation/create
    # in headless ACP mode).
    sock_path = os.environ.get(HANDOFF_SOCKET_ENV, "").strip()
    token = os.environ.get(HANDOFF_TOKEN_ENV, "").strip()
    if sock_path and token:
        return ask_purchase_approval_via_socket(sock_path, token, mandate_id, summary)
    choice = f"{PURCHASE_CHOICE_PREFIX}{mandate_id}"
    if elicit is not None:
        reply = elicit({
            "mode": "form",
            "message": summary,
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "purchase": {"type": "string", "enum": [choice]},
                },
            },
        }) or {}
        return reply.get("action") == "accept" and reply.get("content") == {"purchase": choice}
    return False


@contextmanager
def keep_desktop_active(desktop):
    """Preserve the existing desktop during the bounded Riptide handoff only."""
    finished = Event()

    def refresh():
        while not finished.wait(HANDOFF_ACTIVITY_INTERVAL):
            desktop.touch_activity()

    desktop.touch_activity()
    heartbeat = Thread(target=refresh, name="riptide-chrome-handoff", daemon=True)
    heartbeat.start()
    try:
        yield
    finally:
        finished.set()
        heartbeat.join()


def tool_result(result):
    if isinstance(result, str):
        return json.loads(result)
    if not result.get("_multimodal"):
        return result
    content = []
    for block in result["content"]:
        if block["type"] == "text":
            content.append(block)
        elif block["type"] == "image_url":
            header, _, data = block["image_url"]["url"].partition(",")
            mime = header.removeprefix("data:").removesuffix(";base64")
            if mime in {"image/png", "image/jpeg", "image/webp"} and data:
                content.append({"type": "image", "mimeType": mime, "data": data})
    return ToolContent(content)


class HumanControl(ScreenError):
    pass


class SignetBrowserClient:
    """Thin trusted adapter pushing captures to Agent Signet and verifying action leases."""

    _MIME_BY_SUFFIX = {
        ".png": "image/png",
        ".jpg": "image/jpeg",
        ".jpeg": "image/jpeg",
        ".webp": "image/webp",
    }

    def __init__(self, base_url, token_file, scope_key):
        self.base_url = str(base_url).rstrip("/")
        self.token_file = Path(token_file) if token_file else None
        self.scope_key = str(scope_key)
        self._last_screenshot = None  # (screenshot_b64, screenshot_mime)
        self.last_verify_reason = ""
        self._http_lock = Lock()
        self._http_conn = None
        self._http_last_used = 0.0
        self._parsed_base = urllib.parse.urlsplit(self.base_url)

    def _close_http_locked(self):
        conn = self._http_conn
        self._http_conn = None
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass

    def close(self):
        with self._http_lock:
            self._close_http_locked()

    def _post_keepalive(self, path, data_bytes, token, timeout=10):
        scheme = (self._parsed_base.scheme or "http").lower()
        host = self._parsed_base.hostname or "127.0.0.1"
        port = self._parsed_base.port or (443 if scheme == "https" else 80)
        base_path = self._parsed_base.path.rstrip("/")
        target = f"{base_path}{path}"
        headers = {
            "Content-Type": "application/json",
            "Authorization": f"Bearer {token}",
            "Connection": "keep-alive",
        }
        with self._http_lock:
            for attempt in range(2):
                now = time.monotonic()
                reused = False
                conn = self._http_conn
                if conn is not None and conn.sock is not None and (now - self._http_last_used) <= 45.0:
                    reused = True
                else:
                    self._close_http_locked()
                    if scheme == "https":
                        conn = http.client.HTTPSConnection(host, port, timeout=timeout, context=ssl.create_default_context())
                    else:
                        conn = http.client.HTTPConnection(host, port, timeout=timeout)
                    self._http_conn = conn
                try:
                    conn.timeout = timeout
                    if conn.sock is None:
                        conn.connect()
                    if conn.sock is not None:
                        try:
                            conn.sock.settimeout(timeout)
                            conn.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        except OSError:
                            pass
                    conn.request("POST", target, body=data_bytes, headers=headers)
                    resp = conn.getresponse()
                    raw = resp.read()
                    status = resp.status
                    reason = resp.reason
                    resp_headers = resp.headers
                    if resp.will_close:
                        self._close_http_locked()
                    else:
                        self._http_last_used = time.monotonic()
                    if status >= 400:
                        import io
                        raise urllib.error.HTTPError(
                            self.base_url + path, status, reason, resp_headers, io.BytesIO(raw)
                        )
                    return json.loads(raw.decode("utf-8")) if raw else {}
                except urllib.error.HTTPError:
                    raise
                except (http.client.HTTPException, BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
                    self._close_http_locked()
                    if reused and attempt == 0:
                        continue
                    raise
        return {}

    def has_cached_screenshot(self):
        return self._last_screenshot is not None

    def _token(self):
        tok = os.environ.get("SIGNET_TOKEN", "").strip()
        if tok:
            return tok
        cred_name = os.environ.get("SIGNET_TOKEN_CREDENTIAL", "").strip()
        if not cred_name and self.token_file:
            cred_name = _profile_signet_credential_name(self.token_file.parent) or ""
        if cred_name:
            cred_dir = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
            if cred_dir:
                p = Path(cred_dir) / cred_name
                if p.is_file():
                    val = p.read_text("utf-8").strip()
                    if val:
                        return val
            try:
                src_dir = "/opt/agent-signet/src"
                if Path(src_dir).is_dir() and src_dir not in sys.path:
                    sys.path.insert(0, src_dir)
                from agent_signet.token_store import resolve_agent_token

                val = resolve_agent_token({**os.environ, "SIGNET_TOKEN_CREDENTIAL": cred_name})
                if val:
                    return val
            except Exception:
                pass
        if self.token_file and self.token_file.is_file():
            return self.token_file.read_text("utf-8").strip()
        return ""

    def _post(self, path, payload, timeout=10):
        token = self._token()
        if not token:
            return None
        data_bytes = json.dumps(payload).encode("utf-8")
        return self._post_keepalive(path, data_bytes, token, timeout=timeout)

    def _screenshot_from_path(self, path_value):
        if not isinstance(path_value, str) or not path_value.strip():
            return "", ""
        path = Path(path_value.strip())
        if not path.is_file():
            return "", ""
        mime = self._MIME_BY_SUFFIX.get(path.suffix.lower())
        if not mime:
            return "", ""
        try:
            raw = path.read_bytes()
        except OSError:
            return "", ""
        if not raw:
            return "", ""
        return base64.b64encode(raw).decode("ascii"), mime

    def _extract_screenshot(self, result):
        if isinstance(result, ToolContent):
            for block in result.content:
                if isinstance(block, dict) and block.get("type") == "image" and block.get("data"):
                    return str(block["data"]), str(block.get("mimeType") or "image/png")
            return "", ""
        if isinstance(result, dict):
            shot = result.get("screenshot")
            if isinstance(shot, dict) and isinstance(shot.get("data"), str) and shot["data"].strip():
                return shot["data"].strip(), str(shot.get("mime_type") or shot.get("mimeType") or "image/png")
            # Hermes computer_use deduplicates byte-identical consecutive frames by returning
            # {"screen_unchanged": True, ...} without an image block. Reuse the exact cached frame
            # (or screenshot_path if provided) so Agent Signet refreshes its TTL and capture_sha256.
            if result.get("screen_unchanged") is True and self._last_screenshot is not None:
                return self._last_screenshot
            b64, mime = self._screenshot_from_path(result.get("screenshot_path"))
            if b64:
                return b64, mime
        return "", ""

    def _extract_cua_json(self, result):
        if isinstance(result, dict):
            return result
        if isinstance(result, ToolContent):
            for block in result.content:
                if isinstance(block, dict) and block.get("type") == "text":
                    txt = str(block.get("text") or "").strip()
                    if txt.startswith("{"):
                        return txt
        return None

    def observe_capture(self, result, *, page_id="default"):
        screenshot_b64, screenshot_mime = self._extract_screenshot(result)
        cua_obs = self._extract_cua_json(result)
        if not screenshot_b64 and not cua_obs:
            return ""
        if screenshot_b64:
            self._last_screenshot = (screenshot_b64, screenshot_mime)
        payload = {"scope_key": self.scope_key, "page_id": page_id}
        if screenshot_b64:
            payload["screenshot_b64"] = screenshot_b64
            payload["screenshot_mime"] = screenshot_mime
        if cua_obs:
            payload["cua_observation"] = cua_obs
        try:
            resp = self._post("/v1/browser/observe", payload, timeout=10)
            return str((resp or {}).get("capture_sha256") or "")
        except Exception as exc:
            print(f"signet browser observe failed: {exc}", file=sys.stderr)
            return ""

    def verify_lease(self, tool_name, tool_args, capture_sha256):
        self.last_verify_reason = ""
        try:
            resp = self._post(
                "/v1/browser/verify-lease",
                {
                    "tool_name": tool_name,
                    "tool_args": tool_args,
                    "capture_sha256": capture_sha256,
                },
                timeout=10,
            )
            if resp and resp.get("valid") is True:
                return True
            if isinstance(resp, dict) and isinstance(resp.get("reason"), str):
                self.last_verify_reason = resp["reason"].strip()
            return False
        except Exception as exc:
            print(f"signet browser verify-lease failed: {exc}", file=sys.stderr)
            return False

    def create_purchase_mandate(self, payload):
        token = self._token()
        if not token:
            return None, "Agent Signet token is unavailable on this profile."
        body = {**payload, "scope_key": self.scope_key}
        req = urllib.request.Request(
            self.base_url + "/v1/purchases/mandates",
            data=json.dumps(body, ensure_ascii=True).encode("utf-8"),
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                parsed = json.loads(resp.read().decode("utf-8"))
                return parsed.get("mandate"), None
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace")
            try:
                err = json.loads(raw).get("error") or raw
            except Exception:
                err = raw or f"HTTP {exc.code}"
            return None, str(err)
        except Exception as exc:
            return None, f"Could not create purchase mandate in Agent Signet: {exc}"

    def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
        token = self._token()
        if not token:
            return False, "Agent Signet token is unavailable on this profile.", None
        quoted = urllib.parse.quote(str(mandate_id), safe="")
        body = {"capture_sha256": capture_sha256, "scope_key": self.scope_key}
        if action_tool:
            body["action_tool"] = action_tool
        if action_args is not None:
            body["action_args"] = action_args
        req = urllib.request.Request(
            f"{self.base_url}/v1/purchases/mandates/{quoted}/consume",
            data=json.dumps(body, ensure_ascii=True).encode("utf-8"),
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                parsed = json.loads(resp.read().decode("utf-8"))
                return bool(parsed.get("ok") is True), str(parsed.get("reason") or ""), parsed.get("mandate")
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace")
            try:
                err = json.loads(raw).get("error") or raw
            except Exception:
                err = raw or f"HTTP {exc.code}"
            return False, str(err), None
        except Exception as exc:
            return False, f"Could not verify purchase approval in Agent Signet: {exc}", None


class Chrome:
    def __init__(self, home, lease, desktop, placement, native, *, codex_reviewed_input=False,
                 signet_reviewed_input=False, signet_client=None, shared=None, paired_home=None,
                 cua_driver=None):
        self.home = home
        self.lease = lease
        self.desktop = desktop
        self.placement = placement
        self.native = native
        self.codex_reviewed_input = codex_reviewed_input
        self.signet_reviewed_input = signet_reviewed_input
        self.signet_client = signet_client
        self.shared = shared
        self.paired_home = paired_home
        self.cua_driver = cua_driver
        self.captured = None
        self.captured_sha256 = ""
        self._last_capture_context = None
        self._last_desktop_env = None
        self._browser_tab_urls = {}
        self._browser_ref_descriptors = {}
        self._browser_ref_by_ref = {}
        self._purchase_bindings = {}

    def _record_browser_observation(self, result, req_args=None):
        if _checkout_action_error(result):
            return
        payload = _extract_cua_result_dict(result)
        if not isinstance(payload, dict):
            return
        req_args = req_args or {}
        target_id = str(payload.get("target_id") or req_args.get("target_id") or "").strip()
        tab_id = str(payload.get("tab_id") or req_args.get("tab_id") or "").strip()

        def _store_tab_url(tid_target, tid_tab, url_val):
            clean = str(url_val or "").strip()
            if not tid_tab or not clean:
                return
            key = (tid_target, tid_tab)
            self._browser_tab_urls.pop(key, None)
            self._browser_tab_urls[key] = clean
            while len(self._browser_tab_urls) > 256:
                self._browser_tab_urls.pop(next(iter(self._browser_tab_urls)))

        if isinstance(payload.get("tabs"), list):
            for tab in payload["tabs"]:
                if not isinstance(tab, dict):
                    continue
                tid = str(tab.get("tab_id") or tab.get("id") or "").strip()
                turl = str(tab.get("url") or tab.get("page_url") or "").strip()
                if tid and turl:
                    _store_tab_url(target_id, tid, turl)

        for tab_key in ("active_tab", "tab", "page"):
            obj = payload.get(tab_key)
            if isinstance(obj, dict):
                tid = str(obj.get("tab_id") or obj.get("id") or tab_id).strip()
                turl = str(obj.get("url") or obj.get("page_url") or "").strip()
                if tid and turl:
                    _store_tab_url(target_id, tid, turl)

        direct_url = _extract_browser_url_from_payload(payload, tab_id=tab_id)
        if direct_url and tab_id:
            _store_tab_url(target_id, tab_id, direct_url)
        known_url = (
            direct_url
            or self._browser_tab_urls.get((target_id, tab_id), "")
            or self._browser_tab_urls.get(("", tab_id), "")
        )

        descriptors = _extract_browser_ref_descriptors(payload, req_args=req_args, fallback_url=known_url)
        for ref_str, desc in descriptors:
            key = (target_id, tab_id, ref_str)
            self._browser_ref_descriptors.pop(key, None)
            self._browser_ref_descriptors[key] = desc
            self._browser_ref_by_ref.pop(ref_str, None)
            self._browser_ref_by_ref[ref_str] = desc
        while len(self._browser_ref_descriptors) > 2000:
            self._browser_ref_descriptors.pop(next(iter(self._browser_ref_descriptors)))
        while len(self._browser_ref_by_ref) > 2000:
            self._browser_ref_by_ref.pop(next(iter(self._browser_ref_by_ref)))

    def _lookup_observed_ref_descriptor(self, act_args):
        ref_str = str(act_args.get("ref") or "").strip()
        if not ref_str:
            return None
        target_id = str(act_args.get("target_id") or "").strip()
        tab_id = str(act_args.get("tab_id") or "").strip()
        desc = None
        if target_id and tab_id:
            desc = self._browser_ref_descriptors.get((target_id, tab_id, ref_str))
        else:
            desc = self._browser_ref_descriptors.get((target_id, tab_id, ref_str)) or self._browser_ref_by_ref.get(ref_str)
        if not isinstance(desc, dict):
            return None
        copied = dict(desc)
        if isinstance(desc.get("actions"), list):
            copied["actions"] = list(desc["actions"])
        return copied

    def _lookup_observed_browser_url(self, act_args, *, ref_descriptor=None, mandate=None):
        if isinstance(ref_descriptor, dict):
            desc_url = str(ref_descriptor.get("url") or "").strip()
            if desc_url:
                return desc_url
        target_id = str(act_args.get("target_id") or "").strip()
        tab_id = str(act_args.get("tab_id") or "").strip()
        if tab_id:
            url = self._browser_tab_urls.get((target_id, tab_id)) or self._browser_tab_urls.get(("", tab_id))
            if url:
                return url
        if isinstance(mandate, dict):
            g_url = str(mandate.get("grounded_url") or "").strip()
            if g_url:
                return g_url
        return ""

    def _purchase_bindings_dir(self):
        bot_dir = Path(self.home) / "bot-desktop"
        if not bot_dir.is_dir():
            return None
        return bot_dir / "purchase-bindings"

    def _purchase_binding_path(self, mandate_id):
        if not isinstance(mandate_id, str) or not _SAFE_MANDATE_ID_RE.fullmatch(mandate_id):
            return None
        bdir = self._purchase_bindings_dir()
        if bdir is None:
            return None
        return bdir / f"{mandate_id}.json"

    def _prune_purchase_bindings(self, *, now=None):
        now = time.time() if now is None else float(now)
        expired_mem = [
            mid
            for mid, rec in list(self._purchase_bindings.items())
            if not isinstance(rec, dict)
            or isinstance(rec.get("expires_at"), bool)
            or not isinstance(rec.get("expires_at"), (int, float))
            or now > float(rec["expires_at"])
        ]
        for mid in expired_mem:
            self._purchase_bindings.pop(mid, None)

        bdir = self._purchase_bindings_dir()
        if bdir is None or not bdir.is_dir():
            return
        try:
            entries = list(bdir.iterdir())
        except OSError:
            return
        for entry in entries:
            try:
                if entry.is_symlink():
                    continue
                name = entry.name
                if name.endswith(".tmp"):
                    st = entry.stat()
                    if (now - st.st_mtime) > 300:
                        entry.unlink(missing_ok=True)
                    continue
                if not name.endswith(".json"):
                    continue
                expired = False
                try:
                    raw = json.loads(entry.read_text("utf-8"))
                    if isinstance(raw, dict) and isinstance(raw.get("expires_at"), (int, float)):
                        expired = now > float(raw["expires_at"])
                    else:
                        st = entry.stat()
                        expired = (now - st.st_mtime) > PURCHASE_BINDING_TTL_SECONDS
                except (OSError, ValueError):
                    st = entry.stat()
                    expired = (now - st.st_mtime) > PURCHASE_BINDING_TTL_SECONDS
                if expired:
                    entry.unlink(missing_ok=True)
            except OSError:
                continue

    def _persist_purchase_binding(self, mandate, *, capture_sha256, act_args, ttl_seconds=None, capture_context=None):
        mandate_id = str(mandate.get("mandate_id") or "").strip()
        if not _SAFE_MANDATE_ID_RE.fullmatch(mandate_id):
            return
        now = time.time()
        ttl = PURCHASE_BINDING_TTL_SECONDS
        if isinstance(ttl_seconds, (int, float)) and not isinstance(ttl_seconds, bool):
            ttl = max(ttl, float(ttl_seconds) + 300.0)
        ref_str = str(act_args.get("ref") or "").strip()
        ref_descriptor = self._lookup_observed_ref_descriptor(act_args) if ref_str else None
        url = self._lookup_observed_browser_url(act_args, ref_descriptor=ref_descriptor, mandate=mandate)
        cap_ctx = capture_context if isinstance(capture_context, dict) else {}
        capture_mode = "browser" if cap_ctx.get("mode") == "browser" else "window"
        target_id = str(cap_ctx.get("target_id") or act_args.get("target_id") or "").strip()
        tab_id = str(cap_ctx.get("tab_id") or act_args.get("tab_id") or "").strip()
        session = str(cap_ctx.get("session") or act_args.get("session") or "").strip()
        if not url:
            url = str(cap_ctx.get("url") or "").strip()
        record = {
            "mandate_id": mandate_id,
            "mandate_sha256": str(mandate.get("mandate_sha256") or "").strip(),
            "capture_sha256": str(capture_sha256 or "").strip(),
            "capture_mode": capture_mode,
            "target_id": target_id,
            "tab_id": tab_id,
            "session": session,
            "ref": ref_str,
            "ref_descriptor": ref_descriptor,
            "url": url,
            "created_at": now,
            "expires_at": now + ttl,
        }
        self._prune_purchase_bindings(now=now)
        self._purchase_bindings[mandate_id] = record

        target_path = self._purchase_binding_path(mandate_id)
        if target_path is None:
            return
        bdir = target_path.parent
        tmp_path = None
        try:
            bdir.mkdir(mode=0o700, exist_ok=True)
            try:
                os.chmod(bdir, 0o700)
            except OSError:
                pass
            tmp_path = bdir / f".{mandate_id}.{os.getpid()}.{secrets.token_hex(6)}.tmp"
            payload_bytes = (json.dumps(record, ensure_ascii=True, separators=(",", ":")) + "\n").encode("utf-8")
            fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            fh = None
            try:
                try:
                    os.fchmod(fd, 0o600)
                except OSError:
                    pass
                fh = os.fdopen(fd, "wb")
            except Exception:
                try:
                    os.close(fd)
                except OSError:
                    pass
                raise
            with fh:
                fh.write(payload_bytes)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(str(tmp_path), str(target_path))
            tmp_path = None
        except OSError as exc:
            print(f"purchase binding persist failed: {exc}", file=sys.stderr)
        finally:
            if tmp_path is not None:
                try:
                    tmp_path.unlink(missing_ok=True)
                except OSError:
                    pass

    def _peek_purchase_binding(self, mandate_id):
        """Non-destructively read persisted Turn-1 capture metadata before mandate consumption."""
        if not isinstance(mandate_id, str) or not _SAFE_MANDATE_ID_RE.fullmatch(mandate_id):
            return None
        now = time.time()
        self._prune_purchase_bindings(now=now)
        mem_record = self._purchase_bindings.get(mandate_id)
        if isinstance(mem_record, dict):
            return dict(mem_record)
        path = self._purchase_binding_path(mandate_id)
        if path is None or not path.exists() or path.is_symlink():
            return None
        try:
            parsed = json.loads(path.read_text("utf-8"))
        except (OSError, ValueError):
            return None
        if not isinstance(parsed, dict):
            return None
        expires_at = parsed.get("expires_at")
        if isinstance(expires_at, (int, float)) and not isinstance(expires_at, bool) and now > float(expires_at):
            return None
        return parsed

    def _delete_purchase_binding(self, mandate_id):
        if isinstance(mandate_id, str) and mandate_id:
            self._purchase_bindings.pop(mandate_id, None)
        path = self._purchase_binding_path(mandate_id)
        if path is not None:
            try:
                if not path.is_symlink():
                    path.unlink(missing_ok=True)
            except OSError:
                pass

    def _consume_purchase_binding(self, mandate_id, *, mandate_sha256="", capture_sha256="", expected_ref=""):
        """Read and unlink a single-use binding sidecar and verify it against the consumed mandate."""
        if not isinstance(mandate_id, str) or not _SAFE_MANDATE_ID_RE.fullmatch(mandate_id):
            return None, ""
        now = time.time()
        self._prune_purchase_bindings(now=now)

        mem_record = self._purchase_bindings.pop(mandate_id, None)
        disk_record = None
        disk_present = False
        disk_error = ""
        path = self._purchase_binding_path(mandate_id)
        if path is not None and (path.exists() or path.is_symlink()):
            disk_present = True
            try:
                if path.is_symlink():
                    disk_error = "Purchase binding sidecar must not be a symlink."
                else:
                    raw = path.read_text("utf-8")
                    parsed = json.loads(raw)
                    if isinstance(parsed, dict):
                        disk_record = parsed
                    else:
                        disk_error = "Purchase binding sidecar is not a JSON object."
            except (OSError, ValueError):
                disk_error = "Purchase binding sidecar could not be parsed."
            finally:
                try:
                    if not path.is_symlink():
                        path.unlink(missing_ok=True)
                except OSError:
                    pass

        record = mem_record if isinstance(mem_record, dict) else disk_record
        if record is None:
            if disk_present:
                return None, disk_error or "Purchase binding sidecar is invalid."
            return None, ""

        expires_at = record.get("expires_at")
        if isinstance(expires_at, (int, float)) and not isinstance(expires_at, bool):
            if now > float(expires_at):
                return None, "Purchase binding sidecar has expired."
        if str(record.get("mandate_id") or "").strip() != mandate_id:
            return None, "Purchase binding mandate_id mismatch."

        exp_sha = str(mandate_sha256 or "").strip().lower()
        rec_sha = str(record.get("mandate_sha256") or "").strip().lower()
        if not exp_sha or not rec_sha or not hmac.compare_digest(rec_sha, exp_sha):
            return None, "Purchase binding mandate_sha256 mismatch."

        exp_cap = str(capture_sha256 or "").strip().lower()
        rec_cap = str(record.get("capture_sha256") or "").strip().lower()
        if exp_cap:
            if not rec_cap or not hmac.compare_digest(rec_cap, exp_cap):
                return None, "Purchase binding capture_sha256 mismatch."

        if str(record.get("ref") or "").strip() != str(expected_ref or "").strip():
            return None, "Purchase binding ref mismatch."

        return record, ""

    def route_status(self):
        route = (browser_route(self.paired_home) if self.paired_home is not None
                 else BrowserRoute(self.shared, self.shared is not None))
        if route.shared != self.shared:
            return {"status": "reconnect_required",
                    "scope": "shared" if route.shared else "isolated",
                    "message": "The sharing policy changed. Reconnect this chat before using Chrome."}
        out = {"status": "ready", "scope": "shared" if self.shared else "isolated",
               "paired_profile": profile_slug(self.paired_home or self.home),
               "desktop_profile": profile_slug(self.home),
               "shared_desktop_configured": route.sharing_configured}
        if self.cua_driver is not None:
            out["cua_driver"] = "available"
            out["recommended_tools"] = ["cua_observe", "cua_browser", "cua_desktop"]
        return out

    def _reclaim_orphaned_riptide_viewer(self, current):
        current_viewer_id = getattr(current, "viewer_id", None)
        if not isinstance(current_viewer_id, str) or not current_viewer_id:
            return False
        marker = Path(self.home) / "bot-desktop" / VIEWER_MARKER_NAME
        try:
            data = json.loads(marker.read_text("utf-8"))
        except (OSError, ValueError):
            return False
        if not isinstance(data, dict) or data.get("viewer_id") != current_viewer_id:
            return False
        pid = data.get("pid")
        if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
            return False
        try:
            os.kill(pid, 0)
            return False
        except ProcessLookupError:
            pass
        except OSError:
            return False
        self.lease.release(current_viewer_id, profile_key=str(self.home), epoch=current.epoch)
        try:
            latest = json.loads(marker.read_text("utf-8"))
            if (isinstance(latest, dict)
                    and latest.get("viewer_id") == current_viewer_id
                    and latest.get("pid") == pid):
                marker.unlink()
        except (OSError, ValueError):
            pass
        return True

    def epoch(self):
        current = self.lease.get(str(self.home))
        if current.holder != self.lease.AGENT:
            if self._reclaim_orphaned_riptide_viewer(current):
                current = self.lease.get(str(self.home))
        if current.holder != self.lease.AGENT:
            raise HumanControl("The user has control of Chrome. Wait for handback.")
        return current.epoch

    def _desktop_env(self, *, start_if_needed=True):
        if self.placement is None or self.desktop is None:
            return self._last_desktop_env or dict(os.environ)
        if self.placement.resolve().where != self.placement.GATEWAY:
            raise ScreenError("Chrome computer use requires the paired Hermes gateway desktop.")
        if start_if_needed:
            self.desktop.ensure_started_for_tool()
        elif not self.desktop.is_running():
            raise ScreenError("The Chrome desktop stopped during the handoff.")
        view = self.desktop.status()
        window = BrowserWindow({"placement": "gateway", "display": view.display, "socket": view.socket}, self.home)
        env = _cua_desktop_env(window)
        if env is None:
            raise ScreenError("Open Hermes browser in Riptide to start the paired desktop.")
        self._last_desktop_env = env
        return env

    def window(self, epoch, *, open_or_activate, fit_capture=False, start_if_needed=True):
        if self.placement.resolve().where != self.placement.GATEWAY:
            raise ScreenError("Chrome computer use requires the paired Hermes gateway desktop.")
        if start_if_needed:
            self.desktop.ensure_started_for_tool()
        elif not self.desktop.is_running():
            raise ScreenError("The Chrome desktop stopped during the handoff.")
        view = self.desktop.status()
        window = BrowserWindow({"placement": "gateway", "display": view.display, "socket": view.socket}, self.home)
        if window.env is None:
            raise ScreenError("Open Hermes browser in Riptide to start the paired desktop.")
        self._last_desktop_env = _cua_desktop_env(window)
        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Capture it again after handback.")
        if open_or_activate:
            window.open_or_activate()
        deadline = time.monotonic() + 8
        fitting = set()
        while self.epoch() == epoch:
            if active := window.active_browser(activate=open_or_activate):
                window_id, details = active[0], active[1]
                is_dialog = isinstance(details, str) and "_NET_WM_WINDOW_TYPE_DIALOG" in details
                if pid := window.process_id(window_id):
                    if not fit_capture or is_dialog or window.capture_fits(window_id):
                        return (view.display, window_id, pid)
                    if window_id not in fitting:
                        if self.epoch() != epoch:
                            break
                        if not window.set_state(window_id, window.STATES, enable=True):
                            raise ScreenError("Could not fit Chrome within the Hermes desktop for capture.")
                        fitting.add(window_id)
            if not open_or_activate or time.monotonic() >= deadline:
                break
            time.sleep(0.1)
        if fitting and self.epoch() == epoch:
            raise ScreenError("Chrome is partly outside the Hermes desktop. Open Hermes browser and fit the window.")
        raise ScreenError("Chrome is no longer in front. Capture it again before sending input.")

    def _validate_batch_steps(self, args):
        steps = args.get("steps")
        if not isinstance(steps, list) or not steps:
            return "cua_browser batch requires a non-empty steps list."
        if len(steps) > CUA_BATCH_MAX_STEPS:
            return f"cua_browser batch allows at most {CUA_BATCH_MAX_STEPS} steps."
        delay_ms = args.get("delay_ms", 0)
        if isinstance(delay_ms, bool) or not isinstance(delay_ms, (int, float)) or delay_ms < 0 or delay_ms > 1000:
            return "cua_browser batch delay_ms must be between 0 and 1000."
        for idx, step in enumerate(steps):
            if not isinstance(step, dict):
                return f"Batch step {idx} must be an object."
            if not step.keys() <= CUA_BATCH_STEP_FIELDS:
                return f"Batch step {idx} contains disallowed fields."
            s_action = step.get("action")
            if not isinstance(s_action, str) or s_action not in CUA_BATCH_STEP_ACTIONS:
                return f"Batch step {idx} has unsupported action: {s_action}."
            if s_action == "wait":
                ms = step.get("ms", 0)
                if isinstance(ms, bool) or not isinstance(ms, (int, float)) or ms < 0 or ms > 3000:
                    return f"Batch step {idx} wait ms must be between 0 and 3000."
            elif s_action == "pointer":
                p_action = str(step.get("pointer_action") or "").strip().lower()
                if p_action not in CUA_BATCH_POINTER_ACTIONS:
                    return f"Batch step {idx} pointer_action must be one of {sorted(CUA_BATCH_POINTER_ACTIONS)}."
            else:
                ref = step.get("ref")
                if not isinstance(ref, str) or not ref.strip():
                    return f"Batch step {idx} ({s_action}) requires a semantic DOM ref."
        return None

    def _validate_desktop_batch_steps(self, args):
        steps = args.get("steps")
        if not isinstance(steps, list) or not steps:
            return "cua_desktop batch requires a non-empty steps list."
        if len(steps) > CUA_BATCH_MAX_STEPS:
            return f"cua_desktop batch allows at most {CUA_BATCH_MAX_STEPS} steps."
        delay_ms = args.get("delay_ms", 0)
        if isinstance(delay_ms, bool) or not isinstance(delay_ms, (int, float)) or delay_ms < 0 or delay_ms > 1000:
            return "cua_desktop batch delay_ms must be between 0 and 1000."
        for idx, step in enumerate(steps):
            if not isinstance(step, dict):
                return f"Desktop batch step {idx} must be an object."
            if not step.keys() <= CUA_DESKTOP_BATCH_STEP_FIELDS:
                return f"Desktop batch step {idx} contains disallowed fields."
            s_action = step.get("action")
            if not isinstance(s_action, str) or s_action not in CUA_DESKTOP_BATCH_STEP_ACTIONS:
                return f"Desktop batch step {idx} has unsupported action: {s_action}."
            if s_action == "wait":
                ms = step.get("ms", 0)
                if isinstance(ms, bool) or not isinstance(ms, (int, float)) or ms < 0 or ms > 3000:
                    return f"Desktop batch step {idx} wait ms must be between 0 and 3000."
            elif s_action in ("press_key", "hotkey"):
                combo = _normalize_desktop_key_combo(step)
                if not combo or combo not in CUA_DESKTOP_SAFE_NAV_KEYS:
                    return f"Desktop batch step {idx} ({s_action}) key '{combo or '<unknown>'}' is not allowed in batches."
            elif s_action in ("click", "double_click", "set_value", "type_text"):
                tok = step.get("element_token")
                if not isinstance(tok, str) or not tok.strip():
                    return f"Desktop batch step {idx} ({s_action}) requires a semantic element_token."
        return None

    def _perform_cua_extract(self, args, epoch, target, env, *, turn=None):
        _, window_id, pid = target
        queries = args.get("queries")
        if queries is not None:
            if not isinstance(queries, list) or len(queries) > CUA_EXTRACT_MAX_QUERIES:
                return {"error": f"cua_observe extract queries must be a list of at most {CUA_EXTRACT_MAX_QUERIES} items."}
            for idx, q in enumerate(queries):
                if (
                    not isinstance(q, dict)
                    or not isinstance(q.get("name"), str)
                    or not q["name"].strip()
                    or not isinstance(q.get("css_selector"), str)
                    or not q["css_selector"].strip()
                ):
                    return {"error": f"Invalid extract query at index {idx}: name and css_selector are required."}
        include_text = args.get("include_text")
        if include_text is None:
            include_text = not bool(queries)
        max_text_chars = args.get("max_text_chars", 4000)
        if isinstance(max_text_chars, bool) or not isinstance(max_text_chars, int):
            max_text_chars = 4000
        max_text_chars = max(200, min(20000, max_text_chars))
        include_browser_state = bool(args.get("include_browser_state") is True)
        session = args.get("session")

        out = {"mode": "extract", "window_id": window_id, "pid": pid}
        if args.get("target_id"):
            out["target_id"] = args["target_id"]
        if args.get("tab_id"):
            out["tab_id"] = args["tab_id"]

        if include_text:
            if self.epoch() != epoch:
                raise ScreenError("Chrome control changed. Observe again after handback.")
            p_args = {"action": "get_text", "pid": pid, "window_id": window_id}
            if session:
                p_args["session"] = session
            res = self.cua_driver.call_tool("page", p_args, env=env)
            text_err = _checkout_action_error(res)
            if text_err:
                out["text_error"] = text_err
            else:
                raw_txt = res.get("text", "") if isinstance(res, dict) else str(res)
                if len(raw_txt) > max_text_chars:
                    out["text"] = raw_txt[:max_text_chars]
                    out["text_truncated"] = True
                else:
                    out["text"] = raw_txt
                    out["text_truncated"] = False

        if queries:
            extracted = {}
            for q in queries:
                if self.epoch() != epoch:
                    raise ScreenError("Chrome control changed. Observe again after handback.")
                q_args = {
                    "action": "query_dom",
                    "pid": pid,
                    "window_id": window_id,
                    "css_selector": q["css_selector"].strip(),
                }
                if isinstance(q.get("attributes"), list):
                    q_args["attributes"] = [str(a) for a in q["attributes"] if str(a).strip()]
                if session:
                    q_args["session"] = session
                res = self.cua_driver.call_tool("page", q_args, env=env)
                limit = q.get("limit")
                if isinstance(res, dict) and isinstance(res.get("text"), str) and isinstance(limit, int) and limit > 0:
                    lines = res["text"].splitlines()
                    if len(lines) > limit:
                        res = {**res, "text": "\n".join(lines[:limit]), "truncated_to": limit, "total_lines": len(lines)}
                extracted[q["name"].strip()] = res
            out["extracted"] = extracted

        if include_browser_state:
            if self.epoch() != epoch:
                raise ScreenError("Chrome control changed. Observe again after handback.")
            b_args = {}
            if args.get("target_id") and args.get("tab_id"):
                b_args["target_id"] = args["target_id"]
                b_args["tab_id"] = args["tab_id"]
                b_args["snapshot_format"] = args.get("snapshot_format") or "semantic_v2"
                for k in ("scope_ref", "query", "continuation", "include_screenshot"):
                    if k in args:
                        b_args[k] = args[k]
            else:
                b_args["pid"] = pid
                b_args["window_id"] = window_id
            if session:
                b_args["session"] = session
            bs = self.cua_driver.call_tool("get_browser_state", b_args, env=env)
            self._record_browser_observation(bs, b_args)
            out["browser_state"] = bs

        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Observe again after handback.")
        self.captured = (epoch, target, turn)
        if (
            args.get("include_browser_state")
            and args.get("include_screenshot")
            and args.get("target_id")
            and args.get("tab_id")
        ):
            self._last_capture_context = {
                "mode": "browser",
                "target_id": str(args["target_id"]),
                "tab_id": str(args["tab_id"]),
                "session": str(args.get("session") or ""),
                "url": self._lookup_observed_browser_url(args),
            }
        else:
            self._last_capture_context = None
        if self.signet_client is not None:
            surface = (
                f"tab:{args['target_id']}:{args['tab_id']}"
                if args.get("target_id") and args.get("tab_id")
                else f"win:{window_id}"
            )
            self.captured_sha256 = self.signet_client.observe_capture(out, page_id=surface)
        return out

    def _refresh_post_action_observation(self, *, is_browser, args, epoch, target, env, turn=None):
        """Fetch a lightweight post-action semantic/AX observation and refresh Signet grounding."""
        if self.epoch() != epoch:
            return None
        _, window_id, pid = target
        if is_browser and args.get("target_id") and args.get("tab_id"):
            obs_args = {
                "target_id": args["target_id"],
                "tab_id": args["tab_id"],
                "snapshot_format": "semantic_v2",
            }
            if args.get("session"):
                obs_args["session"] = args["session"]
            obs = self.cua_driver.call_tool("get_browser_state", obs_args, env=env)
            surface = f"tab:{args['target_id']}:{args['tab_id']}"
        else:
            obs_args = {
                "pid": args.get("pid") or pid,
                "window_id": args.get("window_id") or window_id,
                "include_screenshot": False,
                "since": "latest",
            }
            if args.get("session"):
                obs_args["session"] = args["session"]
            obs = self.cua_driver.call_tool("get_window_state", obs_args, env=env)
            surface = f"win:{obs_args['window_id']}"
        if self.epoch() == epoch and isinstance(obs, (ToolContent, dict)) and not _checkout_action_error(obs):
            if is_browser and args.get("target_id") and args.get("tab_id"):
                self._record_browser_observation(obs, obs_args)
            self.captured = (epoch, target, turn)
            self._last_capture_context = None
            if self.signet_client is not None:
                self.captured_sha256 = self.signet_client.observe_capture(obs, page_id=surface)
            return obs if isinstance(obs, dict) else "captured"
        return None

    def _perform_cua_browser_batch(self, args, epoch, target, env, *, turn=None):
        _, window_id, pid = target
        steps = args["steps"]
        delay_ms = float(args.get("delay_ms", 0))
        observe_after = bool(args.get("observe_after", True))
        shared_ctx = {}
        for k in ("target_id", "tab_id", "session", "delivery_mode"):
            if k in args and args[k] is not None:
                shared_ctx[k] = args[k]

        results = []
        completed = 0
        for idx, step in enumerate(steps):
            if self.epoch() != epoch:
                return {
                    "ok": False,
                    "completed_steps": completed,
                    "failed_step": idx,
                    "may_have_mutated": completed > 0,
                    "error": "Chrome control changed during batch execution. Observe again after handback.",
                    "results": results,
                }
            s_action = step["action"]
            if s_action == "wait":
                ms = float(step.get("ms", 0))
                if ms > 0:
                    time.sleep(ms / 1000.0)
                results.append({"step": idx, "action": "wait", "ms": ms, "ok": True})
                completed += 1
                continue

            driver_tool = CUA_BATCH_STEP_ACTIONS[s_action]
            step_args = {**shared_ctx, **{k: v for k, v in step.items() if k != "action"}}
            if s_action == "pointer" and "pointer_action" in step_args:
                step_args["action"] = step_args.pop("pointer_action")
            elif s_action == "click" and "delivery_mode" not in step_args and sys.platform.startswith("linux"):
                step_args["delivery_mode"] = "foreground"

            res = self.cua_driver.call_tool(driver_tool, step_args, env=env)
            step_err = _checkout_action_error(res)
            if step_err:
                results.append({"step": idx, "action": s_action, "ok": False, "error": step_err})
                return {
                    "ok": False,
                    "completed_steps": completed,
                    "failed_step": idx,
                    "may_have_mutated": completed > 0,
                    "error": f"Batch stopped at step {idx} ({s_action}): {step_err}",
                    "results": results,
                }
            results.append({"step": idx, "action": s_action, "ok": True, "result": res if isinstance(res, dict) else "ok"})
            completed += 1
            if delay_ms > 0 and idx + 1 < len(steps):
                time.sleep(delay_ms / 1000.0)

        out = {
            "ok": True,
            "completed_steps": completed,
            "results": results,
        }
        if observe_after and self.epoch() == epoch:
            if args.get("target_id") and args.get("tab_id"):
                obs = self._refresh_post_action_observation(
                    is_browser=True, args=args, epoch=epoch, target=target, env=env, turn=turn
                )
            else:
                obs = self.cua_driver.call_tool(
                    "get_window_state",
                    {"pid": pid, "window_id": window_id, "include_screenshot": False},
                    env=env,
                )
                if self.epoch() == epoch and isinstance(obs, (ToolContent, dict)) and not _checkout_action_error(obs):
                    self.captured = (epoch, target, turn)
                    if self.signet_client is not None:
                        self.captured_sha256 = self.signet_client.observe_capture(obs, page_id=f"win:{window_id}")
                    obs = obs if isinstance(obs, dict) else "captured"
                else:
                    obs = None
            if obs is not None:
                out["observation"] = obs
        return out

    def _perform_cua_desktop_batch(self, args, epoch, target, env, *, turn=None):
        _, window_id, pid = target
        steps = args["steps"]
        delay_ms = int(args.get("delay_ms", 0))
        observe_after = bool(args.get("observe_after", True))
        target_pid = args.get("pid") or pid
        target_win = args.get("window_id") or window_id

        run_steps_list = []
        for idx, step in enumerate(steps):
            s_action = step["action"]
            if s_action == "wait":
                ms = float(step.get("ms", 0))
                if ms > 0:
                    time.sleep(ms / 1000.0)
                continue
            s_args = {k: v for k, v in step.items() if k not in ("action", "ms")}
            if s_action in ("click", "double_click", "set_value", "type_text") and "post_action_wait" not in s_args and idx + 1 < len(steps):
                s_args["post_action_wait"] = "none"
            run_steps_list.append({"tool": s_action, "args": s_args})

        if not run_steps_list:
            return {"ok": True, "completed_steps": len(steps), "results": []}

        driver_args = {
            "pid": target_pid,
            "window_id": target_win,
            "steps": run_steps_list,
        }
        if delay_ms > 0:
            driver_args["delay_ms"] = delay_ms
        if args.get("delivery_mode"):
            driver_args["delivery_mode"] = args["delivery_mode"]
        if args.get("session"):
            driver_args["session"] = args["session"]
        if observe_after:
            driver_args["observe"] = {"include_screenshot": False}

        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Observe again after handback.")
        res = self.cua_driver.call_tool("run_steps", driver_args, env=env)
        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Observe again after handback.")
        if observe_after and isinstance(res, (ToolContent, dict)) and not _checkout_action_error(res):
            self.captured = (epoch, target, turn)
            if self.signet_client is not None:
                self.captured_sha256 = self.signet_client.observe_capture(res, page_id=f"win:{target_win}")
        return res

    def _perform_cua(self, name, args, epoch, *, turn=None):
        if self.cua_driver is None:
            return {"error": "cua-driver is not installed on this host. Run hermes computer-use install or use computer_use/chrome_input."}
        if name == "cua_observe":
            if not args.keys() <= CUA_OBSERVE_FIELDS:
                return {"error": "Invalid cua_observe fields."}
            obs_target = str(args.get("target") or "browser").strip().lower()
            if obs_target == "status":
                return self.route_status()
            if obs_target not in CUA_OBSERVE_TARGETS:
                return {"error": f"Unsupported cua_observe target: {obs_target}"}
            driver_tool = CUA_OBSERVE_TARGETS[obs_target]
            need_chrome = obs_target in ("window", "browser", "page", "extract") and not args.get("target_id") and not args.get("window_id")
            if obs_target in ("windows", "apps", "desktop"):
                try:
                    target = self.window(epoch, open_or_activate=False, fit_capture=False)
                except ScreenError:
                    if self.epoch() != epoch:
                        raise ScreenError("Chrome control changed. Observe again after handback.")
                    env = self._desktop_env(start_if_needed=True)
                    target = (env.get("DISPLAY", ""), None, None)
            else:
                target = self.window(epoch, open_or_activate=need_chrome, fit_capture=(obs_target == "window" and not args.get("window_id")))
            _, window_id, pid = target
            env = self._last_desktop_env or self._desktop_env(start_if_needed=False)
            if obs_target == "extract":
                return self._perform_cua_extract(args, epoch, target, env, turn=turn)
            if obs_target == "page":
                page_action = str(args.get("page_action") or ("query_dom" if args.get("css_selector") else "get_text")).strip().lower()
                if page_action not in ("get_text", "query_dom"):
                    return {"error": f"Unsupported page_action: {page_action}"}
                cua_args = {"action": page_action, "pid": args.get("pid") or pid, "window_id": args.get("window_id") or window_id}
                if args.get("css_selector"):
                    cua_args["css_selector"] = args["css_selector"]
                if isinstance(args.get("attributes"), list):
                    cua_args["attributes"] = args["attributes"]
                if args.get("session"):
                    cua_args["session"] = args["session"]
            else:
                cua_args = {
                    k: v for k, v in args.items()
                    if k not in ("target", "page_action", "css_selector", "attributes", "queries", "include_text", "max_text_chars", "include_browser_state")
                }
                if obs_target in ("windows", "apps", "desktop"):
                    cua_args.pop("include_screenshot", None)
                elif obs_target == "browser" and not (cua_args.get("target_id") and cua_args.get("tab_id")):
                    cua_args.pop("include_screenshot", None)
                elif obs_target == "browser" and cua_args.get("target_id") and cua_args.get("tab_id"):
                    if cua_args.get("include_snapshot") is not False:
                        cua_args.setdefault("snapshot_format", "semantic_v2")
                if obs_target in ("window", "browser") and not cua_args.get("target_id"):
                    cua_args.setdefault("pid", pid)
                    cua_args.setdefault("window_id", window_id)
                if obs_target == "window":
                    cua_args.setdefault("include_screenshot", True)
            result = self.cua_driver.call_tool(driver_tool, cua_args, env=env)
            if self.epoch() != epoch:
                raise ScreenError("Chrome control changed. Observe again after handback.")
            if isinstance(result, (ToolContent, dict)) and not _checkout_action_error(result):
                if obs_target == "browser":
                    self._record_browser_observation(result, cua_args)
                self.captured = (epoch, target, turn)
                if obs_target == "browser" and cua_args.get("target_id") and cua_args.get("tab_id"):
                    has_browser_shot = bool(cua_args.get("include_screenshot")) or (
                        isinstance(result, ToolContent)
                        and any(isinstance(b, dict) and b.get("type") == "image" and b.get("data") for b in result.content)
                    ) or (
                        isinstance(result, dict)
                        and isinstance(result.get("screenshot"), dict)
                        and bool(str(result["screenshot"].get("data") or "").strip())
                    )
                    self._last_capture_context = (
                        {
                            "mode": "browser",
                            "target_id": str(cua_args["target_id"]),
                            "tab_id": str(cua_args["tab_id"]),
                            "session": str(cua_args.get("session") or ""),
                            "url": self._lookup_observed_browser_url(cua_args),
                        }
                        if has_browser_shot
                        else None
                    )
                elif obs_target == "window":
                    self._last_capture_context = {
                        "mode": "window",
                        "window_id": cua_args.get("window_id") or window_id,
                        "pid": cua_args.get("pid") or pid,
                    }
                else:
                    self._last_capture_context = None
                if self.signet_client is not None:
                    observed_window_id = cua_args.get("window_id") or window_id
                    surface = "desktop" if obs_target == "desktop" else f"win:{observed_window_id}"
                    if cua_args.get("target_id") and cua_args.get("tab_id"):
                        surface = f"tab:{cua_args['target_id']}:{cua_args['tab_id']}"
                    self.captured_sha256 = self.signet_client.observe_capture(result, page_id=surface)
            return result

        # Mutating CUA tools: cua_browser / cua_desktop
        action = args.get("action")
        if name == "cua_browser":
            if not isinstance(action, str) or action not in CUA_BROWSER_ACTIONS or not args.keys() <= CUA_BROWSER_FIELDS:
                return {"error": "Invalid cua_browser action or fields."}
            if action == "batch":
                batch_err = self._validate_batch_steps(args)
                if batch_err:
                    return {"error": batch_err}
            driver_tool = CUA_BROWSER_ACTIONS[action]
        else:
            if not isinstance(action, str) or action not in CUA_DESKTOP_ACTIONS or not args.keys() <= CUA_DESKTOP_FIELDS:
                return {"error": "Invalid cua_desktop action or fields."}
            if action == "batch":
                batch_err = self._validate_desktop_batch_steps(args)
                if batch_err:
                    return {"error": batch_err}
            driver_tool = action

        if not self.codex_reviewed_input and not self.signet_reviewed_input:
            return {"error": "Computer-use input requires the paired Codex App Server or Agent Signet approval route."}

        target = self.window(epoch, open_or_activate=False, fit_capture=False)
        was_captured, self.captured = self.captured, None
        was_sha256, self.captured_sha256 = self.captured_sha256, ""
        previous_turn = None if turn is None else turn - 1
        if was_captured != (epoch, target, previous_turn):
            return {"error": "Observe the paired window again (cua_observe or computer_use capture) before acting."}
        if self.signet_reviewed_input and not self.codex_reviewed_input:
            if self.signet_client is None or not self.signet_client.verify_lease(name, args, was_sha256):
                detail = getattr(self.signet_client, "last_verify_reason", "") if self.signet_client is not None else ""
                if isinstance(detail, str) and detail.strip():
                    return {"error": f"{name} was not approved by Agent Signet: {detail.strip()}"}
                return {"error": f"{name} was not approved by Agent Signet for this observation and action."}

        _, window_id, pid = target
        env = self._last_desktop_env or self._desktop_env(start_if_needed=False)
        if name == "cua_browser" and action == "batch":
            return self._perform_cua_browser_batch(args, epoch, target, env, turn=turn)
        if name == "cua_desktop" and action == "batch":
            return self._perform_cua_desktop_batch(args, epoch, target, env, turn=turn)
        cua_args = {k: v for k, v in args.items() if k not in ("action", "steps", "delay_ms", "observe_after")}
        if name == "cua_browser":
            if action == "prepare":
                cua_args.setdefault("pid", pid)
                cua_args.setdefault("window_id", window_id)
                cua_args.setdefault("strategy", {"kind": "existing_profile"})
            elif action == "pointer" and "pointer_action" in cua_args:
                cua_args["action"] = cua_args.pop("pointer_action")
            elif action in ("click", "dialog") and "delivery_mode" not in cua_args and sys.platform.startswith("linux"):
                cua_args["delivery_mode"] = "foreground"
        else:
            if action not in ("launch_app",) and "target" not in cua_args:
                cua_args.setdefault("pid", pid)
                cua_args.setdefault("window_id", window_id)
            if (
                action in ("click", "double_click", "right_click", "type_text", "press_key", "hotkey", "scroll", "drag")
                and "delivery_mode" not in cua_args
                and not cua_args.get("element_token")
                and sys.platform.startswith("linux")
            ):
                cua_args["delivery_mode"] = "foreground"

        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Observe again after handback.")
        result = self.cua_driver.call_tool(driver_tool, cua_args, env=env)
        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Observe again after handback.")

        # Auto-refresh lightweight observation after successful actions so the next step can
        # chain immediately without burning a separate cua_observe turn.
        action_ok = isinstance(result, (ToolContent, dict)) and not _checkout_action_error(result)
        if action_ok and name == "cua_browser":
            auto_obs = action in CUA_BROWSER_AUTO_OBSERVE_ACTIONS and bool(args.get("target_id") and args.get("tab_id"))
            want_obs = bool(args.get("observe_after", auto_obs))
            if want_obs and args.get("target_id") and args.get("tab_id"):
                obs = self._refresh_post_action_observation(
                    is_browser=True, args=args, epoch=epoch, target=target, env=env, turn=turn
                )
                if obs is not None and isinstance(result, dict):
                    result = {**result, "observation": obs}
        elif action_ok and name == "cua_desktop" and args.get("observe_after") is True:
            obs = self._refresh_post_action_observation(
                is_browser=False, args=args, epoch=epoch, target=target, env=env, turn=turn
            )
            if obs is not None and isinstance(result, dict):
                result = {**result, "observation": obs}
        return result

    def call(self, name, args, elicit):
        try:
            if (name == "computer_use" and args == {"action": "status"}) or (
                name == "cua_observe" and args == {"target": "status"}
            ):
                return self.route_status()
            if self.route_status()["status"] != "ready":
                self.captured = None
                return {"error": "Chrome sharing changed. Reconnect this chat before using Chrome.",
                        "code": "browser_route_changed"}
            with redirect_stdout(sys.stderr), (self.shared.turn() if self.shared else nullcontext()) as turn:
                return self.perform(name, args, elicit, turn=turn)
        except HumanControl as error:
            return {"error": str(error), "code": "human_has_control"}
        except BlockingIOError:
            return {"error": "Another agent is using shared Chrome. Capture it again when the browser is available."}
        except ScreenError as error:
            return {"error": str(error)}
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            return {"error": "Could not use the paired Chrome window. Open Hermes browser and retry."}

    def perform(self, name, args, elicit, *, turn=None):
        if not isinstance(args, dict):
            return {"error": "Invalid Chrome tool arguments."}
        epoch = self.epoch()
        if name == "request_purchase_approval":
            return self._perform_purchase_approval(args, epoch, elicit, turn=turn)

        if name == "execute_approved_purchase":
            return self._perform_execute_approved_purchase(args, epoch, turn=turn)

        if name in ("cua_observe", "cua_browser", "cua_desktop"):
            return self._perform_cua(name, args, epoch, turn=turn)

        if self.cua_driver is not None and name in ("computer_use", "chrome_input"):
            return {
                "error": (
                    "Legacy pixel-only computer_use/chrome_input is disabled because cua-driver is available. "
                    "First check Agent Signet MCP tools (prefer expanding MCP API tools over browser clicking); "
                    "if browser UI is genuinely required, use cua_observe(target='browser' or 'window') "
                    "with cua_browser or cua_desktop."
                ),
                "code": "use_cua_tools",
            }

        action = args.get("action")
        capture = name == "computer_use" and action == "capture" and args.keys() <= {"action", "mode"}
        if not capture:
            if (name != "chrome_input" or not isinstance(action, str) or action not in INPUT_ACTIONS
                    or not args.keys() <= INPUT_FIELDS):
                return {"error": "Invalid Chrome action or fields. Use computer_use to capture and chrome_input to act."}
            if not self.codex_reviewed_input and not self.signet_reviewed_input:
                return {"error": "Chrome input requires the paired Codex App Server approval route."}
        target = self.window(epoch, open_or_activate=capture, fit_capture=capture)
        was_captured, self.captured = self.captured, None
        was_sha256, self.captured_sha256 = self.captured_sha256, ""
        previous_turn = None if turn is None else turn - 1
        if not capture and was_captured != (epoch, target, previous_turn):
            return {"error": "Capture the Chrome window again before sending input."}
        if not capture and self.signet_reviewed_input and not self.codex_reviewed_input:
            if self.signet_client is None or not self.signet_client.verify_lease(name, args, was_sha256):
                detail = getattr(self.signet_client, "last_verify_reason", "") if self.signet_client is not None else ""
                if isinstance(detail, str) and detail.strip():
                    return {"error": f"Chrome input was not approved by Agent Signet: {detail.strip()}"}
                return {"error": "Chrome input was not approved by Agent Signet for this capture and action."}
        _, window_id, pid = target

        def approve(_target, _description, **_scopes):
            # Codex has reviewed the input before dispatch. Still check the native target and lease
            # at the driver boundary in case focus or control changed after the capture.
            still_targeted = not capture and self.epoch() == epoch and self.window(
                epoch, open_or_activate=False) == target
            return "once" if still_targeted else "deny"

        self.native.set_approval_callback(approve)
        try:
            if self.epoch() != epoch:
                raise ScreenError("Chrome control changed. Capture it again after handback.")
            payload = {**args, "app": "chrome"}
            if capture:
                payload.update(mode=args.get("mode", "vision"), pid=pid, window_id=window_id)
            else:
                # Linux Chromium filters background synthetic input. The lease and window checks
                # keep foreground delivery on this profile's active browser.
                payload["delivery_mode"] = "foreground"
            result = tool_result(self.native.handle_computer_use(payload, session_id=SERVER))
            if (
                capture
                and self.signet_client is not None
                and isinstance(result, dict)
                and result.get("screen_unchanged") is True
                and not (callable(getattr(self.signet_client, "has_cached_screenshot", None))
                         and self.signet_client.has_cached_screenshot())
                and not result.get("screenshot_path")
                and callable(getattr(self.native, "reset_screenshot_dedup", None))
            ):
                self.native.reset_screenshot_dedup(SERVER)
                result = tool_result(self.native.handle_computer_use(payload, session_id=SERVER))
        finally:
            self.native.set_approval_callback(None)
        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Capture it again after handback.")
        if capture and (isinstance(result, ToolContent) or "error" not in result):
            self.captured = (epoch, target, turn)
            self._last_capture_context = {"mode": "window"}
            if self.signet_client is not None:
                self.captured_sha256 = self.signet_client.observe_capture(result)
        return result

    def _recapture_live_checkout(self, epoch, target, *, capture_context=None, mandate_id=None):
        """Capture a fresh live frame matching Turn 1's capture surface (browser viewport vs OS window)."""
        ctx = capture_context if isinstance(capture_context, dict) else self._peek_purchase_binding(mandate_id)
        want_browser = (
            self.cua_driver is not None
            and isinstance(ctx, dict)
            and (ctx.get("mode") == "browser" or ctx.get("capture_mode") == "browser")
        )
        _, window_id, pid = target
        if want_browser:
            env = self._last_desktop_env or self._desktop_env(start_if_needed=False)
            target_id = str(ctx.get("target_id") or "").strip()
            tab_id = str(ctx.get("tab_id") or "").strip()
            session = str(ctx.get("session") or "").strip()
            expected_url = str(ctx.get("url") or "").strip()

            obs_result = None
            live_target_id = target_id
            live_tab_id = tab_id
            live_url = expected_url
            used_req_args = {}

            if target_id and tab_id:
                req_args = {
                    "target_id": target_id,
                    "tab_id": tab_id,
                    "include_screenshot": True,
                    "include_snapshot": False,
                }
                if session:
                    req_args["session"] = session
                used_req_args = req_args
                obs_result = self.cua_driver.call_tool("get_browser_state", req_args, env=env)

            if obs_result is None or _checkout_action_error(obs_result):
                # Re-bind browser tab (e.g. fresh Turn-2 cua-driver process) and recapture viewport + URL.
                bind_session = session or (
                    f"checkout-{mandate_id[-16:]}"[:32] if isinstance(mandate_id, str) and mandate_id else ""
                )
                bind_args = {"pid": pid, "window_id": window_id}
                if bind_session:
                    bind_args["session"] = bind_session
                bind_res = self.cua_driver.call_tool("get_browser_state", bind_args, env=env)
                if _needs_browser_prepare(bind_res):
                    if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
                        return ""
                    prepare_args = {
                        "pid": pid,
                        "window_id": window_id,
                        "strategy": {"kind": "existing_profile"},
                    }
                    if bind_session:
                        prepare_args["session"] = bind_session
                    if sys.platform.startswith("linux"):
                        prepare_args["delivery_mode"] = "foreground"
                    prep_res = self.cua_driver.call_tool("browser_prepare", prepare_args, env=env)
                    if _checkout_action_error(prep_res):
                        return ""
                    bind_res = self.cua_driver.call_tool("get_browser_state", bind_args, env=env)
                if _checkout_action_error(bind_res):
                    return ""
                bind_data = _extract_cua_result_dict(bind_res)
                if not isinstance(bind_data, dict):
                    return ""
                live_target_id = str(bind_data.get("target_id") or "").strip()
                if not live_target_id:
                    return ""
                self._record_browser_observation(bind_res, bind_args)
                tabs = _extract_bind_tabs(bind_data)
                selected_tab, tab_err = _select_rebind_tab(
                    tabs,
                    expected_url=expected_url,
                    grounded_origin=_url_origin(expected_url),
                )
                if tab_err or selected_tab is None:
                    return ""
                live_tab_id = selected_tab["tab_id"]
                live_url = selected_tab.get("url") or expected_url
                req_args = {
                    "target_id": live_target_id,
                    "tab_id": live_tab_id,
                    "include_screenshot": True,
                    "include_snapshot": False,
                }
                if bind_session:
                    req_args["session"] = bind_session
                used_req_args = req_args
                obs_result = self.cua_driver.call_tool("get_browser_state", req_args, env=env)

            if _checkout_action_error(obs_result) or not isinstance(obs_result, (ToolContent, dict)):
                return ""
            self._record_browser_observation(obs_result, used_req_args)
            obs_for_signet = obs_result
            if isinstance(obs_result, dict) and not _extract_browser_url_from_payload(obs_result, tab_id=live_tab_id):
                resolved_url = live_url or self._lookup_observed_browser_url(used_req_args)
                if resolved_url:
                    obs_for_signet = {**obs_result, "url": resolved_url}
            return self.signet_client.observe_capture(obs_for_signet, page_id=f"tab:{live_target_id}:{live_tab_id}")

        if self.cua_driver is not None:
            env = self._last_desktop_env or self._desktop_env(start_if_needed=False)
            obs_result = self.cua_driver.call_tool(
                "get_window_state",
                {"pid": pid, "window_id": window_id, "include_screenshot": True},
                env=env,
            )
            if not _checkout_action_error(obs_result) and isinstance(obs_result, (ToolContent, dict)):
                return self.signet_client.observe_capture(obs_result, page_id=f"win:{window_id}")
            return ""

        if self.native is not None:
            if callable(getattr(self.native, "reset_screenshot_dedup", None)):
                self.native.reset_screenshot_dedup(SERVER)
            obs_result = tool_result(self.native.handle_computer_use(
                {"action": "capture", "mode": "vision", "app": "chrome", "pid": pid, "window_id": window_id},
                session_id=SERVER,
            ))
            if self.epoch() != epoch:
                return ""
            if isinstance(obs_result, dict) and obs_result.get("screen_unchanged") is True and not obs_result.get("screenshot_path"):
                return ""
            if not _checkout_action_error(obs_result) and isinstance(obs_result, (ToolContent, dict)):
                return self.signet_client.observe_capture(obs_result)
        return ""

    def _perform_purchase_approval(self, args, epoch, elicit, *, turn=None):
        if not args.keys() <= PURCHASE_APPROVAL_FIELDS:
            return {"error": "Invalid request_purchase_approval fields."}
        if self.signet_client is None:
            return {"error": "Purchase approval requires Agent Signet to be enabled for this browser route."}

        checkout_action = args.get("checkout_action")
        if not isinstance(checkout_action, dict) or set(checkout_action) != {"tool", "args"}:
            return {"error": "checkout_action must specify {'tool', 'args'}."}
        act_tool = checkout_action.get("tool")
        act_args = checkout_action.get("args")
        if not isinstance(act_args, dict):
            return {"error": "checkout_action.args must be an object."}
        action = act_args.get("action")
        if act_tool == "cua_browser":
            if self.cua_driver is None:
                return {"error": "cua-driver is not installed on this host."}
            if not isinstance(action, str) or action == "batch" or action not in CUA_BROWSER_ACTIONS or not act_args.keys() <= CUA_BROWSER_FIELDS:
                return {"error": "Invalid cua_browser checkout_action."}
        elif act_tool == "cua_desktop":
            if self.cua_driver is None:
                return {"error": "cua-driver is not installed on this host."}
            if not isinstance(action, str) or action == "batch" or action not in CUA_DESKTOP_ACTIONS or not act_args.keys() <= CUA_DESKTOP_FIELDS:
                return {"error": "Invalid cua_desktop checkout_action."}
        elif act_tool == "chrome_input":
            if not isinstance(action, str) or action not in INPUT_ACTIONS or not act_args.keys() <= INPUT_FIELDS:
                return {"error": "Invalid chrome_input checkout_action."}
        else:
            return {"error": f"Unsupported checkout_action tool: {act_tool}"}

        target = self.window(epoch, open_or_activate=False, fit_capture=False)
        was_captured, self.captured = self.captured, None
        was_sha256, self.captured_sha256 = self.captured_sha256, ""
        turn1_capture_ctx, self._last_capture_context = self._last_capture_context, None
        previous_turn = None if turn is None else turn - 1
        if was_captured != (epoch, target, previous_turn) or not was_sha256:
            return {
                "error": (
                    "Observe the final checkout screen (cua_observe or computer_use capture) "
                    "immediately before calling request_purchase_approval."
                )
            }

        mandate_payload = {
            "merchant": args.get("merchant"),
            "items": args.get("items"),
            "total_minor": args.get("total_minor"),
            "currency": args.get("currency"),
            "total_display": args.get("total_display"),
            "shipping_address": args.get("shipping_address") or "",
            "payment_method": args.get("payment_method") or "",
            "review_ttl_seconds": args.get("ttl_seconds", 90),
            "await_ttl_seconds": PURCHASE_APPROVAL_BRIDGE_TIMEOUT,
            "capture_sha256": was_sha256,
            "action_tool": act_tool,
            "action_args": act_args,
        }
        mandate, err = self.signet_client.create_purchase_mandate(mandate_payload)
        if err or not isinstance(mandate, dict) or not mandate.get("mandate_id"):
            return {"error": err or "Could not register Cart Mandate with Agent Signet."}

        mandate_id = str(mandate["mandate_id"])
        if act_tool == "cua_browser" or (isinstance(turn1_capture_ctx, dict) and turn1_capture_ctx.get("mode") == "browser"):
            self._persist_purchase_binding(
                mandate,
                capture_sha256=was_sha256,
                act_args=act_args,
                ttl_seconds=args.get("ttl_seconds", 90),
                capture_context=turn1_capture_ctx,
            )
        wait_for_approval = bool(args.get("wait_for_approval") is True)
        if not wait_for_approval:
            self.desktop.touch_activity()
            purchase_block = (
                "```purchase-approval\n"
                + json.dumps({"mandate_id": mandate_id}, ensure_ascii=True)
                + "\n```"
            )
            return {
                "status": "awaiting_approval",
                "mandate_id": mandate_id,
                "mandate_sha256": mandate.get("mandate_sha256", ""),
                "verification_code": mandate.get("verification_code", ""),
                "merchant": mandate.get("merchant", ""),
                "total_display": mandate.get("total_display", ""),
                "purchase_block": purchase_block,
                "next_step": (
                    "Start your reply with a short plain-text summary line (for the push notification preview), "
                    "include purchase_block verbatim on its own lines so Riptide renders the native Face ID "
                    "PurchaseApprovalCard, then end your turn immediately. After the user approves, "
                    "call execute_approved_purchase with this mandate_id."
                ),
            }

        summary = f"Approve {mandate.get('total_display')} purchase at {mandate.get('merchant')}"[:160]
        with keep_desktop_active(self.desktop):
            ask_purchase_approval(elicit, mandate_id, summary)

        if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
            self._delete_purchase_binding(mandate_id)
            return {
                "error": "Chrome control or window changed during purchase approval. Observe again before retrying.",
                "mandate_id": mandate_id,
            }

        # Always recapture live checkout state after approval wait so Signet verifies visual/origin drift.
        live_sha256 = self._recapture_live_checkout(
            epoch,
            target,
            capture_context=turn1_capture_ctx,
            mandate_id=mandate_id,
        )
        if not live_sha256:
            self._delete_purchase_binding(mandate_id)
            return {
                "status": "declined",
                "mandate_id": mandate_id,
                "reason": "Could not capture the live checkout screen to verify against the approved Cart Mandate.",
            }

        # Always verify cryptographic approval & single-use consumption with Agent Signet (fail-closed).
        ok, reason, consumed = self.signet_client.consume_purchase_mandate(
            mandate_id,
            capture_sha256=live_sha256,
            action_tool=act_tool,
            action_args=act_args,
        )
        if not ok:
            self._delete_purchase_binding(mandate_id)
            return {
                "status": "declined",
                "mandate_id": mandate_id,
                "reason": reason or "Purchase was not approved.",
            }

        if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
            self._delete_purchase_binding(mandate_id)
            return {
                "error": "Chrome control or window changed during purchase approval. Observe again before retrying.",
                "mandate_id": mandate_id,
            }

        effective_mandate = {**mandate, **consumed} if isinstance(consumed, dict) else mandate
        action_result = self._execute_checkout_action(act_tool, act_args, epoch, target, mandate=effective_mandate)
        action_err = _checkout_action_error(action_result)
        safe_result = (
            action_result
            if isinstance(action_result, (dict, list, str, int, float, bool))
            else (_extract_cua_result_dict(action_result) or ("failed" if action_err else "executed"))
        )
        if action_err:
            return {
                "status": "execution_failed",
                "error": f"Checkout action failed after approval: {action_err}",
                "mandate_id": mandate_id,
                "mandate_sha256": effective_mandate.get("mandate_sha256", ""),
                "verification_code": effective_mandate.get("verification_code", ""),
                "merchant": mandate.get("merchant", ""),
                "total_display": mandate.get("total_display", ""),
                "action_result": safe_result,
            }
        return {
            "status": "approved_and_executed",
            "mandate_id": mandate_id,
            "mandate_sha256": effective_mandate.get("mandate_sha256", ""),
            "verification_code": effective_mandate.get("verification_code", ""),
            "merchant": mandate.get("merchant", ""),
            "total_display": mandate.get("total_display", ""),
            "action_result": safe_result,
        }

    def _perform_execute_approved_purchase(self, args, epoch, *, turn=None):
        if set(args) != {"mandate_id"}:
            return {"error": "execute_approved_purchase expects only {'mandate_id'}."}
        mandate_id = args.get("mandate_id")
        if not isinstance(mandate_id, str) or not mandate_id.startswith("pm_") or not (11 <= len(mandate_id) <= 67):
            return {"error": "Invalid mandate_id."}
        if self.signet_client is None:
            return {"error": "Purchase approval requires Agent Signet to be enabled for this browser route."}

        # Never reuse a stale pre-approval capture digest; always force a fresh live capture
        # bound to this (epoch, target, turn) before consuming the Cart Mandate.
        self.captured = None
        self.captured_sha256 = ""
        target = self.window(epoch, open_or_activate=True, fit_capture=False)
        live_sha256 = self._recapture_live_checkout(epoch, target, mandate_id=mandate_id)

        if not live_sha256 or self.epoch() != epoch:
            return {
                "status": "not_executed",
                "mandate_id": mandate_id,
                "reason": "Could not capture the live checkout window to verify against the approved Cart Mandate.",
            }
        self.captured = (epoch, target, turn)
        self.captured_sha256 = live_sha256
        if self.captured != (epoch, target, turn):
            return {
                "status": "not_executed",
                "mandate_id": mandate_id,
                "reason": "Checkout capture turn did not match active browser turn.",
            }

        ok, reason, consumed = self.signet_client.consume_purchase_mandate(
            mandate_id,
            capture_sha256=live_sha256,
        )
        self.captured = None
        self.captured_sha256 = ""
        if not ok or not isinstance(consumed, dict):
            return {
                "status": "not_executed",
                "mandate_id": mandate_id,
                "reason": reason or "Approved purchase mandate could not be verified.",
            }

        signed_action = consumed.get("action") or {}
        act_tool = signed_action.get("tool_name")
        act_args = signed_action.get("tool_args")
        if not isinstance(act_tool, str) or not isinstance(act_args, dict):
            self._delete_purchase_binding(mandate_id)
            return {
                "status": "not_executed",
                "mandate_id": mandate_id,
                "reason": "Consumed mandate did not include a valid signed checkout action.",
            }

        if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
            self._delete_purchase_binding(mandate_id)
            return {
                "error": "Chrome control or window changed during purchase execution.",
                "mandate_id": mandate_id,
            }

        action_result = self._execute_checkout_action(act_tool, act_args, epoch, target, mandate=consumed)
        action_err = _checkout_action_error(action_result)
        safe_result = (
            action_result
            if isinstance(action_result, (dict, list, str, int, float, bool))
            else (_extract_cua_result_dict(action_result) or ("failed" if action_err else "executed"))
        )
        if action_err:
            return {
                "status": "execution_failed",
                "error": f"Checkout action failed after approval: {action_err}",
                "mandate_id": mandate_id,
                "mandate_sha256": consumed.get("mandate_sha256", ""),
                "verification_code": consumed.get("verification_code", ""),
                "merchant": consumed.get("merchant", ""),
                "total_display": consumed.get("total_display", ""),
                "action_result": safe_result,
            }
        return {
            "status": "approved_and_executed",
            "mandate_id": mandate_id,
            "mandate_sha256": consumed.get("mandate_sha256", ""),
            "verification_code": consumed.get("verification_code", ""),
            "merchant": consumed.get("merchant", ""),
            "total_display": consumed.get("total_display", ""),
            "action_result": safe_result,
        }

    def _rebind_and_execute_browser_checkout(self, act_args, driver_tool, cua_args, epoch, target, env, *, mandate=None):
        _, window_id, pid = target
        if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
            return {
                "error": "Chrome control or window changed before checkout rebind.",
                "code": "checkout_window_changed",
            }

        mandate = mandate if isinstance(mandate, dict) else {}
        mandate_id = str(mandate.get("mandate_id") or "").strip()
        mandate_sha256 = str(mandate.get("mandate_sha256") or "").strip()
        expected_capture_sha256 = str(mandate.get("capture_sha256") or "").strip()
        orig_ref = str(act_args.get("ref") or "").strip()

        binding, invalid_reason = self._consume_purchase_binding(
            mandate_id,
            mandate_sha256=mandate_sha256,
            capture_sha256=expected_capture_sha256,
            expected_ref=orig_ref,
        )
        if invalid_reason:
            return {
                "error": f"Verified checkout binding is invalid: {invalid_reason}",
                "code": "checkout_binding_invalid",
            }

        if cua_args.get("destination_ref"):
            return {
                "error": "Cross-turn checkout rebind does not support destination_ref actions.",
                "code": "checkout_ref_rebind_unavailable",
            }

        ref_descriptor = None
        if orig_ref:
            if not isinstance(binding, dict) or not isinstance(binding.get("ref_descriptor"), dict) or not _has_ref_identity(binding["ref_descriptor"]):
                return {
                    "error": f"Cannot rebind checkout ref '{orig_ref}' without a verified Turn-1 element descriptor.",
                    "code": "checkout_ref_rebind_unavailable",
                }
            ref_descriptor = binding["ref_descriptor"]
        else:
            action = act_args.get("action")
            has_coords = (
                (_is_coord_number(act_args.get("x")) and _is_coord_number(act_args.get("y")))
                or (
                    _is_coord_number(act_args.get("from_x"))
                    and _is_coord_number(act_args.get("from_y"))
                    and _is_coord_number(act_args.get("to_x"))
                    and _is_coord_number(act_args.get("to_y"))
                )
            )
            if not has_coords and action != "navigate":
                return {
                    "error": f"Cannot rebind checkout browser action '{action}' without ref or coordinates.",
                    "code": "checkout_ref_rebind_unavailable",
                }

        session = str(act_args.get("session") or "").strip()
        if not session:
            suffix = mandate_id[-16:] if mandate_id else secrets.token_hex(6)
            session = f"checkout-{suffix}"[:32]

        bind_args = {"pid": pid, "window_id": window_id, "session": session}
        bind_res = self.cua_driver.call_tool("get_browser_state", bind_args, env=env)
        if _needs_browser_prepare(bind_res):
            if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
                return {
                    "error": "Chrome control or window changed before browser_prepare during checkout rebind.",
                    "code": "checkout_window_changed",
                }
            prepare_args = {
                "pid": pid,
                "window_id": window_id,
                "session": session,
                "strategy": {"kind": "existing_profile"},
            }
            if sys.platform.startswith("linux"):
                prepare_args["delivery_mode"] = "foreground"
            prep_res = self.cua_driver.call_tool("browser_prepare", prepare_args, env=env)
            prep_err = _checkout_action_error(prep_res)
            if prep_err:
                return {
                    "error": f"browser_prepare failed during checkout rebind: {prep_err}",
                    "code": "checkout_rebind_prepare_failed",
                }
            if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
                return {
                    "error": "Chrome control or window changed after browser_prepare during checkout rebind.",
                    "code": "checkout_window_changed",
                }
            bind_res = self.cua_driver.call_tool("get_browser_state", bind_args, env=env)

        bind_err = _checkout_action_error(bind_res)
        if bind_err:
            return {
                "error": f"get_browser_state bind failed during checkout rebind: {bind_err}",
                "code": "checkout_rebind_failed",
            }
        bind_data = _extract_cua_result_dict(bind_res)
        if not isinstance(bind_data, dict):
            return {
                "error": "get_browser_state bind returned an unreadable response during checkout rebind.",
                "code": "checkout_rebind_failed",
            }
        if bind_data.get("mutation_allowed") is False or (
            isinstance(bind_data.get("binding_quality"), str)
            and bind_data["binding_quality"].strip()
            and bind_data["binding_quality"].strip().lower() != "exact"
        ):
            return {
                "error": "Rebound browser target is not an exact mutable binding.",
                "code": "checkout_rebind_failed",
            }
        new_target_id = str(bind_data.get("target_id") or "").strip()
        if not new_target_id:
            return {
                "error": "get_browser_state bind did not return a target_id during checkout rebind.",
                "code": "checkout_rebind_failed",
            }
        self._record_browser_observation(bind_res, bind_args)

        binding_url = str((binding or {}).get("url") or "").strip()
        desc_url = str((ref_descriptor or {}).get("url") or "").strip()
        grounded_url = str(mandate.get("grounded_url") or "").strip()
        grounded_origin = str(mandate.get("grounded_origin") or "").strip()
        expected_url = binding_url or desc_url or grounded_url

        tabs = _extract_bind_tabs(bind_data)
        selected_tab, tab_err = _select_rebind_tab(
            tabs,
            expected_url=expected_url,
            grounded_origin=grounded_origin,
        )
        if tab_err or selected_tab is None:
            return {
                "error": tab_err or "Could not verify checkout browser tab.",
                "code": "checkout_tab_mismatch",
            }
        new_tab_id = selected_tab["tab_id"]
        required_origin = _url_origin(grounded_origin) or _url_origin(expected_url)

        new_ref = ""
        if orig_ref:
            snap_fmt = str(ref_descriptor.get("snapshot_format") or "").strip()
            if snap_fmt not in ("semantic_v2", "dom_refs_v1"):
                snap_fmt = "semantic_v2"
            snap_args = {
                "target_id": new_target_id,
                "tab_id": new_tab_id,
                "session": session,
                "snapshot_format": snap_fmt,
            }
            snap_query = str(ref_descriptor.get("query") or "").strip()
            if snap_query:
                snap_args["query"] = snap_query

            matched_ref = None
            last_match_err = ""
            current_snap_args = snap_args
            for _page_attempt in range(4):
                snap_res = self.cua_driver.call_tool("get_browser_state", current_snap_args, env=env)
                snap_err = _checkout_action_error(snap_res)
                if snap_err:
                    return {
                        "error": f"Checkout snapshot failed during rebind: {snap_err}",
                        "code": "checkout_ref_rebind_failed",
                    }
                snap_data = _extract_cua_result_dict(snap_res)
                if not isinstance(snap_data, dict):
                    return {
                        "error": "Checkout snapshot returned an unreadable response during rebind.",
                        "code": "checkout_ref_rebind_failed",
                    }
                snap_url = _extract_browser_url_from_payload(snap_data, tab_id=new_tab_id)
                has_explicit_url_field = any(k in snap_data for k in ("url", "page_url"))
                if required_origin and (snap_url or has_explicit_url_field):
                    snap_origin = _url_origin(snap_url)
                    if snap_origin != required_origin:
                        return {
                            "error": f"Checkout page origin drifted during snapshot: expected {required_origin}, observed {snap_origin or snap_url or '<unknown>'}.",
                            "code": "checkout_tab_mismatch",
                        }
                self._record_browser_observation(snap_res, current_snap_args)
                candidates = _extract_browser_ref_descriptors(
                    snap_data,
                    req_args=current_snap_args,
                    fallback_url=snap_url or selected_tab["url"],
                )
                matched_ref, last_match_err = _match_ref_descriptor(ref_descriptor, candidates)
                if matched_ref:
                    break
                # Only follow continuation if zero candidates matched on this page in semantic_v2.
                if "No matching checkout element" not in last_match_err or snap_fmt != "semantic_v2":
                    break
                cont = str(snap_data.get("continuation") or "").strip()
                if not cont and isinstance(snap_data.get("snapshot"), dict):
                    cont = str(snap_data["snapshot"].get("continuation") or "").strip()
                if not cont:
                    break
                current_snap_args = {
                    "target_id": new_target_id,
                    "tab_id": new_tab_id,
                    "session": session,
                    "snapshot_format": snap_fmt,
                    "continuation": cont,
                }

            if not matched_ref:
                return {
                    "error": last_match_err or f"Could not uniquely rebind checkout element '{orig_ref}'.",
                    "code": "checkout_ref_rebind_failed",
                }
            new_ref = matched_ref

        if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
            return {
                "error": "Chrome control or window changed before executing rebound checkout action.",
                "code": "checkout_window_changed",
            }

        rebound_args = dict(cua_args)
        rebound_args["target_id"] = new_target_id
        rebound_args["tab_id"] = new_tab_id
        rebound_args["session"] = session
        if orig_ref:
            rebound_args["ref"] = new_ref
        return self.cua_driver.call_tool(driver_tool, rebound_args, env=env)

    def _execute_checkout_action(self, act_tool, act_args, epoch, target, *, mandate=None):
        action = act_args.get("action")
        _, window_id, pid = target
        mandate_id = str((mandate or {}).get("mandate_id") or "").strip()
        if act_tool in ("cua_browser", "cua_desktop"):
            env = self._last_desktop_env or self._desktop_env(start_if_needed=False)
            if act_tool == "cua_browser":
                if not isinstance(action, str) or action == "batch" or action not in CUA_BROWSER_ACTIONS:
                    return {"error": f"Invalid cua_browser checkout action: {action}"}
                driver_tool = CUA_BROWSER_ACTIONS[action]
            else:
                if not isinstance(action, str) or action == "batch" or action not in CUA_DESKTOP_ACTIONS:
                    return {"error": f"Invalid cua_desktop checkout action: {action}"}
                driver_tool = action
            cua_args = {k: v for k, v in act_args.items() if k not in ("action", "steps", "delay_ms", "observe_after")}
            if act_tool == "cua_browser":
                if action == "prepare":
                    cua_args.setdefault("pid", pid)
                    cua_args.setdefault("window_id", window_id)
                    cua_args.setdefault("strategy", {"kind": "existing_profile"})
                else:
                    if action == "pointer" and "pointer_action" in cua_args:
                        cua_args["action"] = cua_args.pop("pointer_action")
                    if action in ("click", "dialog", "pointer") and "delivery_mode" not in cua_args and sys.platform.startswith("linux"):
                        cua_args["delivery_mode"] = "foreground"
            else:
                if action not in ("launch_app",) and "target" not in cua_args:
                    cua_args.setdefault("pid", pid)
                    cua_args.setdefault("window_id", window_id)
                if (
                    action in ("click", "double_click", "right_click", "type_text", "press_key", "hotkey", "scroll", "drag")
                    and "delivery_mode" not in cua_args
                    and not cua_args.get("element_token")
                    and sys.platform.startswith("linux")
                ):
                    cua_args["delivery_mode"] = "foreground"
            first_result = self.cua_driver.call_tool(driver_tool, cua_args, env=env)
            if act_tool == "cua_browser" and action != "prepare" and _is_rebindable_browser_error(first_result):
                return self._rebind_and_execute_browser_checkout(
                    act_args, driver_tool, cua_args, epoch, target, env, mandate=mandate
                )
            if mandate_id and not _checkout_action_error(first_result):
                self._delete_purchase_binding(mandate_id)
            return first_result

        def approve_once(_target, _description, **_scopes):
            still_targeted = self.epoch() == epoch and self.window(epoch, open_or_activate=False) == target
            return "once" if still_targeted else "deny"

        self.native.set_approval_callback(approve_once)
        try:
            payload = {**act_args, "app": "chrome", "delivery_mode": "foreground"}
            return tool_result(self.native.handle_computer_use(payload, session_id=SERVER))
        finally:
            self.native.set_approval_callback(None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hermes-source", type=Path, required=True)
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--codex-reviewed-input", action="store_true")
    parser.add_argument("--signet-reviewed-input", action="store_true")
    parser.add_argument("--signet-url", default=os.environ.get("SIGNET_URL", "http://127.0.0.1:8787"))
    parser.add_argument("--signet-token-file", type=Path, default=None)
    parser.add_argument("--cua-driver", type=Path, default=None)
    args = parser.parse_args()
    if not all(path.is_absolute() and path.is_dir() for path in (args.hermes_source, args.profile)):
        parser.error("Use the installed Hermes source and the paired profile’s absolute paths.")
    shared = browser_route(args.profile).shared
    home = shared.home if shared else args.profile
    os.environ.update(HERMES_HOME=str(home), HERMES_INTERACTIVE="1", RIPTIDE_CODEX_COMPUTER_USE="1")
    sys.path.insert(0, str(args.hermes_source))
    writer = sys.stdout.buffer
    with redirect_stdout(sys.stderr):
        lease = import_module("tools.bot_desktop.lease")
        desktop = import_module("tools.bot_desktop.runtime")
        placement = import_module("tools.bot_desktop.placement")
        native = import_module("tools.computer_use.tool")
        schema = import_module("tools.computer_use.schema").COMPUTER_USE_SCHEMA
    signet_client = None
    if args.signet_reviewed_input:
        tok_file = args.signet_token_file or Path(os.environ.get("SIGNET_TOKEN_FILE") or str(args.profile / "signet.token"))
        signet_client = SignetBrowserClient(args.signet_url, tok_file, scope_key=str(args.profile))
    cua_bin = find_cua_driver(args.cua_driver, home=home)
    cua_client = CuaDriverClient(cua_bin) if cua_bin is not None else None
    chrome = Chrome(home, lease, desktop, placement, native,
                    codex_reviewed_input=args.codex_reviewed_input,
                    signet_reviewed_input=args.signet_reviewed_input,
                    signet_client=signet_client,
                    shared=shared, paired_home=args.profile,
                    cua_driver=cua_client)
    try:
        MCPServer(
            SERVER,
            tool_definitions(schema, cua_available=(cua_client is not None)),
            chrome.call,
            sys.stdin.buffer,
            writer,
        ).serve()
    finally:
        if cua_client is not None:
            cua_client.close()


if __name__ == "__main__":
    main()
