"""Give a paired Codex App Server chat access to Chrome through Hermes computer use."""

import argparse
import base64
from contextlib import contextmanager, nullcontext, redirect_stdout
import http.client
from importlib import import_module
import json
import os
from pathlib import Path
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
    default_cred = f"signet-{''.join(c if (c.isalnum() or c in '._-') else '-' for c in slug)}"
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
    cred_dir = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
    if cred_dir and (Path(cred_dir) / default_cred).is_file():
        return default_cred
    if (Path("/etc/credstore.encrypted") / f"{default_cred}.cred").is_file():
        return default_cred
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
        body = {"capture_sha256": capture_sha256}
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
        self._last_desktop_env = None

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
            if isinstance(res, dict) and "error" in res:
                out["text_error"] = res["error"]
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
            out["browser_state"] = bs

        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Observe again after handback.")
        self.captured = (epoch, target, turn)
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
        if self.epoch() == epoch and (isinstance(obs, ToolContent) or (isinstance(obs, dict) and "error" not in obs)):
            self.captured = (epoch, target, turn)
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
            if isinstance(res, dict) and "error" in res:
                results.append({"step": idx, "action": s_action, "ok": False, "error": res["error"]})
                return {
                    "ok": False,
                    "completed_steps": completed,
                    "failed_step": idx,
                    "may_have_mutated": completed > 0,
                    "error": f"Batch stopped at step {idx} ({s_action}): {res['error']}",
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
                if self.epoch() == epoch and (isinstance(obs, ToolContent) or (isinstance(obs, dict) and "error" not in obs)):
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
        if observe_after and (isinstance(res, ToolContent) or (isinstance(res, dict) and "error" not in res)):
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
            if isinstance(result, ToolContent) or (isinstance(result, dict) and "error" not in result):
                self.captured = (epoch, target, turn)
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
        action_ok = isinstance(result, ToolContent) or (isinstance(result, dict) and "error" not in result)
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
            if self.signet_client is not None:
                self.captured_sha256 = self.signet_client.observe_capture(result)
        return result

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

        # Always verify cryptographic approval & single-use consumption with Agent Signet (fail-closed).
        ok, reason, consumed = self.signet_client.consume_purchase_mandate(
            mandate_id,
            capture_sha256=was_sha256,
            action_tool=act_tool,
            action_args=act_args,
        )
        if not ok:
            return {
                "status": "declined",
                "mandate_id": mandate_id,
                "reason": reason or "Purchase was not approved.",
            }

        if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
            return {
                "error": "Chrome control or window changed during purchase approval. Observe again before retrying.",
                "mandate_id": mandate_id,
            }

        action_result = self._execute_checkout_action(act_tool, act_args, epoch, target)
        return {
            "status": "approved_and_executed",
            "mandate_id": mandate_id,
            "mandate_sha256": (consumed or mandate).get("mandate_sha256", ""),
            "verification_code": (consumed or mandate).get("verification_code", ""),
            "merchant": mandate.get("merchant", ""),
            "total_display": mandate.get("total_display", ""),
            "action_result": action_result if isinstance(action_result, (dict, list, str, int, float, bool)) else "executed",
        }

    def _perform_execute_approved_purchase(self, args, epoch, *, turn=None):
        if set(args) != {"mandate_id"}:
            return {"error": "execute_approved_purchase expects only {'mandate_id'}."}
        mandate_id = args.get("mandate_id")
        if not isinstance(mandate_id, str) or not mandate_id.startswith("pm_") or not (11 <= len(mandate_id) <= 67):
            return {"error": "Invalid mandate_id."}
        if self.signet_client is None:
            return {"error": "Purchase approval requires Agent Signet to be enabled for this browser route."}

        # Refresh a live capture from Chrome so Agent Signet verifies the exact checkout pixels haven't drifted.
        target = self.window(epoch, open_or_activate=True, fit_capture=False)
        live_sha256 = ""
        if self.cua_driver is not None:
            _, window_id, pid = target
            env = self._last_desktop_env or self._desktop_env(start_if_needed=False)
            obs_result = self.cua_driver.call_tool(
                "get_window_state",
                {"pid": pid, "window_id": window_id, "include_screenshot": True},
                env=env,
            )
            if isinstance(obs_result, ToolContent) or (isinstance(obs_result, dict) and "error" not in obs_result):
                live_sha256 = self.signet_client.observe_capture(obs_result, page_id=f"win:{window_id}")
        elif self.captured and self.captured[0] == epoch and self.captured[1] == target and self.captured_sha256:
            live_sha256 = self.captured_sha256
        elif self.native is not None:
            _, window_id, pid = target
            obs_result = tool_result(self.native.handle_computer_use(
                {"action": "capture", "mode": "vision", "app": "chrome", "pid": pid, "window_id": window_id},
                session_id=SERVER,
            ))
            if isinstance(obs_result, ToolContent) or (isinstance(obs_result, dict) and "error" not in obs_result):
                live_sha256 = self.signet_client.observe_capture(obs_result)

        if not live_sha256:
            return {
                "status": "not_executed",
                "mandate_id": mandate_id,
                "reason": "Could not capture the live checkout window to verify against the approved Cart Mandate.",
            }

        ok, reason, consumed = self.signet_client.consume_purchase_mandate(
            mandate_id,
            capture_sha256=live_sha256,
        )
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
            return {
                "status": "not_executed",
                "mandate_id": mandate_id,
                "reason": "Consumed mandate did not include a valid signed checkout action.",
            }

        if self.epoch() != epoch or self.window(epoch, open_or_activate=False) != target:
            return {
                "error": "Chrome control or window changed during purchase execution.",
                "mandate_id": mandate_id,
            }

        action_result = self._execute_checkout_action(act_tool, act_args, epoch, target)
        return {
            "status": "approved_and_executed",
            "mandate_id": mandate_id,
            "mandate_sha256": consumed.get("mandate_sha256", ""),
            "verification_code": consumed.get("verification_code", ""),
            "merchant": consumed.get("merchant", ""),
            "total_display": consumed.get("total_display", ""),
            "action_result": action_result if isinstance(action_result, (dict, list, str, int, float, bool)) else "executed",
        }

    def _execute_checkout_action(self, act_tool, act_args, epoch, target):
        action = act_args.get("action")
        _, window_id, pid = target
        if act_tool in ("cua_browser", "cua_desktop"):
            env = self._last_desktop_env or self._desktop_env(start_if_needed=False)
            driver_tool = CUA_BROWSER_ACTIONS[action] if act_tool == "cua_browser" else action
            cua_args = {k: v for k, v in act_args.items() if k != "action"}
            if act_tool == "cua_browser":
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
            return self.cua_driver.call_tool(driver_tool, cua_args, env=env)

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
