"""Give a paired Codex App Server chat access to Chrome through Hermes computer use."""

import argparse
import base64
from contextlib import contextmanager, nullcontext, redirect_stdout
from importlib import import_module
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
from threading import Event, Thread
import time
import urllib.request

from hermes_chrome_profile import BrowserRoute, browser_route, profile_slug
from hermes_screen import BrowserWindow, ScreenError
from mcp_stdio import MCPServer, ToolContent

SERVER = "riptide_hermes_browser"
HANDOFF = "Browser handoff complete"
INPUT_ACTIONS = {"click", "scroll", "type", "key"}
INPUT_FIELDS = {"action", "element", "coordinate", "direction", "amount", "text", "keys"}
HANDOFF_ACTIVITY_INTERVAL = 2
HANDOFF_SOCKET_ENV = "RIPTIDE_HANDOFF_SOCKET"
HANDOFF_TOKEN_ENV = "RIPTIDE_HANDOFF_TOKEN"
HANDOFF_BRIDGE_TIMEOUT = 300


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


def tool_definitions(schema):
    properties = schema["parameters"]["properties"]
    input_properties = {key: value for key, value in properties.items() if key in INPUT_FIELDS}
    input_properties["action"] = {**properties["action"], "enum": sorted(INPUT_ACTIONS)}
    return [
        {"name": "computer_use",
         "description": "Use action=status before sign-in or when the user asks for an existing Chrome profile or login. "
         "It reports this chat's desktop route and whether shared Chrome is configured, without opening Chrome. "
         "Confirm the Chrome profile independently before navigating. "
         "Use action=capture for a fresh view before chrome_input and chrome_handoff for manual steps.",
         "inputSchema": {"type": "object", "properties": {
             "action": {**properties["action"], "enum": ["status", "capture"]}, "mode": properties["mode"],
         }, "required": ["action"], "additionalProperties": False}},
        {"name": "chrome_input",
         "description": "Click, scroll, type or send a foreground key to the paired Chrome window after a fresh capture. "
         "Use Chrome's address bar for navigation. Use chrome_handoff for credentials, payment, verification "
         "or steps that require the user.",
         "inputSchema": {"type": "object", "properties": input_properties, "required": ["action"],
                         "additionalProperties": False}},
        {"name": "chrome_handoff",
         "description": "Pause while the user completes a manual step in the same Chrome window. "
         "Riptide shows the browser controls and resumes after handback.",
         "inputSchema": {"type": "object", "properties": {"reason": {
             "type": "string", "maxLength": 120,
             "description": "Name the site and describe only what the user needs to do inside Chrome.",
         }},
                         "required": ["reason"], "additionalProperties": False}},
    ]


def ask_handoff_via_socket(socket_path, token, message, *, timeout=HANDOFF_BRIDGE_TIMEOUT):
    payload = json.dumps({"token": token, "reason": message}, ensure_ascii=True).encode("utf-8") + b"\n"
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(socket_path)
            conn.sendall(payload)
            conn.shutdown(socket.SHUT_WR)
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


def ask_handoff(elicit, message):
    if elicit is not None:
        reply = elicit({"mode": "form", "message": message,
                       "requestedSchema": {"type": "object", "properties": {
                           "browser": {"type": "string", "enum": [HANDOFF]},
                       }}}) or {}
        return reply.get("action") == "accept" and reply.get("content") == {"browser": HANDOFF}
    sock_path = os.environ.get(HANDOFF_SOCKET_ENV, "").strip()
    token = os.environ.get(HANDOFF_TOKEN_ENV, "").strip()
    if sock_path and token:
        return ask_handoff_via_socket(sock_path, token, message)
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
        req = urllib.request.Request(
            self.base_url + path,
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))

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
            # Hermes computer_use deduplicates byte-identical consecutive frames by returning
            # {"screen_unchanged": True, ...} without an image block. Reuse the exact cached frame
            # (or screenshot_path if provided) so Agent Signet refreshes its TTL and capture_sha256.
            if result.get("screen_unchanged") is True and self._last_screenshot is not None:
                return self._last_screenshot
            b64, mime = self._screenshot_from_path(result.get("screenshot_path"))
            if b64:
                return b64, mime
        return "", ""

    def observe_capture(self, result):
        screenshot_b64, screenshot_mime = self._extract_screenshot(result)
        if not screenshot_b64:
            return ""
        self._last_screenshot = (screenshot_b64, screenshot_mime)
        try:
            resp = self._post(
                "/v1/browser/observe",
                {
                    "scope_key": self.scope_key,
                    "page_id": "default",
                    "screenshot_b64": screenshot_b64,
                    "screenshot_mime": screenshot_mime,
                },
                timeout=10,
            )
            return str((resp or {}).get("capture_sha256") or "")
        except Exception as exc:
            print(f"signet browser observe failed: {exc}", file=sys.stderr)
            return ""

    def verify_lease(self, tool_name, tool_args, capture_sha256):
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
            return bool(resp and resp.get("valid") is True)
        except Exception as exc:
            print(f"signet browser verify-lease failed: {exc}", file=sys.stderr)
            return False


class Chrome:
    def __init__(self, home, lease, desktop, placement, native, *, codex_reviewed_input=False,
                 signet_reviewed_input=False, signet_client=None, shared=None, paired_home=None):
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
        self.captured = None
        self.captured_sha256 = ""

    def route_status(self):
        route = (browser_route(self.paired_home) if self.paired_home is not None
                 else BrowserRoute(self.shared, self.shared is not None))
        if route.shared != self.shared:
            return {"status": "reconnect_required",
                    "scope": "shared" if route.shared else "isolated",
                    "message": "The sharing policy changed. Reconnect this chat before using Chrome."}
        return {"status": "ready", "scope": "shared" if self.shared else "isolated",
                "paired_profile": profile_slug(self.paired_home or self.home),
                "desktop_profile": profile_slug(self.home),
                "shared_desktop_configured": route.sharing_configured}

    def epoch(self):
        current = self.lease.get(str(self.home))
        if current.holder != self.lease.AGENT:
            raise HumanControl("The user has control of Chrome. Wait for handback.")
        return current.epoch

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
        if self.epoch() != epoch:
            raise ScreenError("Chrome control changed. Capture it again after handback.")
        if open_or_activate:
            window.open_or_activate()
        deadline = time.monotonic() + 8
        fitting = set()
        while self.epoch() == epoch:
            if active := window.active_browser(activate=open_or_activate):
                window_id = active[0]
                if pid := window.process_id(window_id):
                    if not fit_capture or window.capture_fits(window_id):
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

    def call(self, name, args, elicit):
        try:
            if name == "computer_use" and args == {"action": "status"}:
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
        if name == "chrome_handoff":
            reason = args.get("reason")
            if set(args) != {"reason"} or not isinstance(reason, str) or len(reason) > 120 or not reason.strip():
                return {"error": "Provide a short description of the manual step."}
            self.captured = None
            display, _, pid = self.window(epoch, open_or_activate=True)
            with keep_desktop_active(self.desktop):
                accepted = ask_handoff(elicit, reason.strip())
            if not accepted:
                return {"status": "cancelled"}
            returned_epoch = self.epoch()
            if returned_epoch <= epoch:
                return {"error": "Chrome was not handed back. Ask the user to take over and tap Hand back."}
            try:
                returned_display, _, returned_pid = self.window(
                    returned_epoch, open_or_activate=False, start_if_needed=False)
            except HumanControl:
                raise
            except ScreenError:
                return {"error": "Control was returned, but the original Chrome window is unavailable. "
                        "Do not assume one-time content or copied credentials survived.",
                        "code": "browser_unavailable"}
            if (returned_display, returned_pid) != (display, pid):
                return {"error": "Chrome restarted during handoff. One-time content and clipboard data may be lost.",
                        "code": "browser_restarted"}
            self.desktop.touch_activity()
            return {"status": "handed_back"}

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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hermes-source", type=Path, required=True)
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--codex-reviewed-input", action="store_true")
    parser.add_argument("--signet-reviewed-input", action="store_true")
    parser.add_argument("--signet-url", default=os.environ.get("SIGNET_URL", "http://127.0.0.1:8787"))
    parser.add_argument("--signet-token-file", type=Path, default=None)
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
    chrome = Chrome(home, lease, desktop, placement, native,
                    codex_reviewed_input=args.codex_reviewed_input,
                    signet_reviewed_input=args.signet_reviewed_input,
                    signet_client=signet_client,
                    shared=shared, paired_home=args.profile)
    MCPServer(SERVER, tool_definitions(schema), chrome.call, sys.stdin.buffer, writer).serve()


if __name__ == "__main__":
    main()
