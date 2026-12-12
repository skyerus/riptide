"""Phone-sized view of the leased Chrome tab. Only fixed browser actions cross SSH."""

import asyncio
import contextlib
import json
import re
import secrets
from urllib.parse import urlsplit
import time

import websockets

from hermes_browser_webrtc import sanitize_navigation_url


class ChromeError(Exception):
    pass


class DialogPending(ChromeError):
    """The website paused the current command for an explicit user decision."""


def debug_endpoint(profile):
    port, path = (profile / "DevToolsActivePort").read_text().splitlines()
    if not (re.fullmatch(r"[0-9]{1,5}", port) and 0 < int(port) <= 65535
            and re.fullmatch(r"/devtools/browser/[0-9a-fA-F-]+", path)):
        raise ChromeError("Invalid Chrome endpoint")
    return f"ws://127.0.0.1:{port}{path}"


def viewport_size(viewport):
    width, height = viewport.get("width"), viewport.get("height")
    if type(width) is not int or type(height) is not int:
        raise ChromeError("Invalid viewport")
    return max(240, min(width, 1200)), max(160, min(height, 1400))


# Run only in an isolated world. Never read the contents of an input or expose a
# script bridge to the website. A focus change invalidates queued keyboard input.
FOCUS = """(() => {
    let field = document.activeElement;
    while (field) {
        const next = field.shadowRoot?.activeElement ||
            (field.tagName === 'IFRAME' && field.contentDocument?.activeElement);
        if (!next) break;
        field = next;
    }
    const kind = field?.isContentEditable ? 'textarea' : field?.type;
    if (field !== globalThis.lastField || kind !== globalThis.lastKind) {
        globalThis.lastField = field;
        globalThis.lastKind = kind;
        globalThis.focusID = Math.random().toString(36).slice(2);
    }
    if (!field || field.disabled || field.readOnly) return null;
    if (!['text','search','email','tel','url','password','number','textarea'].includes(kind)) return null;
    return {kind, token: globalThis.focusID, label: (field.placeholder || '').slice(0, 60)};
})()"""

KEYS = {
    "BackSpace": ("Backspace", 8), "Return": ("Enter", 13),
    "Tab": ("Tab", 9), "Escape": ("Escape", 27),
    "Left": ("ArrowLeft", 37), "Right": ("ArrowRight", 39),
}


class MobileChrome:
    def __init__(self, emit):
        self.emit = emit
        self.socket = self.reader = None
        self.sequence = 0
        self.pending = {}
        self.session = self.target = self.world = None
        self.tabs = {}
        self.context = None
        self.viewport = None
        self.touching = False
        self.touch_start = 0
        self.last_state = None
        self.lock = asyncio.Lock()
        self.changed = asyncio.Event()
        self.streaming = False
        self.frame_id = 0
        self.in_flight = set()
        self.latest = None
        self.last_frame = 0
        self.refinement = None
        self.capturing = False
        self.dialog = None

    async def open(self, profile, pid, viewport):
        endpoint = await asyncio.to_thread(debug_endpoint, profile)
        self.socket = await websockets.connect(endpoint, open_timeout=1, close_timeout=0.5,
                                               compression=None, max_size=8 * 1024 * 1024)
        self.reader = asyncio.create_task(self._read())
        info = await self.call("SystemInfo.getProcessInfo")
        if not pid or not any(p["type"] == "browser" and p["id"] == pid for p in info["processInfo"]):
            raise ChromeError("Chrome did not match the paired window")
        self.viewport = viewport_size(viewport)
        await self._targets()
        # An action card can be stale or contain a one-time redirect. Attaching
        # must never reload a form, navigate the active tab or replay its URL.
        await self._follow_active()
        return await self.page_state()

    async def close(self):
        self.streaming = False
        if self.refinement:
            self.refinement.cancel()
            await asyncio.gather(self.refinement, return_exceptions=True)
        if self.reader:
            self.reader.cancel()
            await asyncio.gather(self.reader, return_exceptions=True)
        if self.socket:
            # Chrome drops session-scoped emulation when the debugger disconnects.
            await self.socket.close()

    async def _send(self, method, params, session=None):
        self.sequence += 1
        request = {"id": self.sequence, "method": method, "params": params}
        if session:
            request["sessionId"] = session
        await self.socket.send(json.dumps(request))

    async def call(self, method, params=None, *, session=None):
        if self.reader.done():
            raise ChromeError("Chrome disconnected")
        number = self.sequence + 1
        future = self.pending[number] = asyncio.get_running_loop().create_future()
        try:
            await self._send(method, params or {}, session)
            async with asyncio.timeout(2):
                return await future
        finally:
            self.pending.pop(number, None)

    async def _read(self):
        try:
            async for raw in self.socket:
                message = json.loads(raw)
                reply = self.pending.get(message.get("id"))
                if reply and not reply.done():
                    if "error" in message:
                        reply.set_exception(ChromeError("Chrome rejected a page action"))
                    else:
                        reply.set_result(message["result"])
                    continue
                if not self.session or message.get("sessionId") != self.session:
                    continue
                method = message.get("method")
                params = message.get("params", {})
                if method == "Page.screencastFrame":
                    await self._send("Page.screencastFrameAck", {"sessionId": params["sessionId"]}, self.session)
                    if not self.capturing and len(params["data"]) < 2_000_000:
                        self.latest = params["data"]
                        self.last_frame = time.monotonic()
                        self.flush_frame()
                        if self.refinement is None or self.refinement.done():
                            self.refinement = asyncio.create_task(self._sharpen())
                elif method == "Page.javascriptDialogOpening":
                    self.dialog = secrets.token_hex(12)
                    # The command that caused the dialog can block until it is
                    # answered. Let the SSH reader receive that answer now.
                    for future in self.pending.values():
                        if not future.done():
                            future.set_exception(DialogPending())
                    self.emit("page_dialog", dialog={
                        "id": self.dialog, "kind": params["type"],
                        "host": urlsplit(params["url"]).hostname or "",
                        "message": params.get("message", "")[:2048],
                        "initial": params.get("defaultPrompt", "")[:1024],
                    })
                elif method == "Page.javascriptDialogClosed":
                    self.dialog = None
                    self.emit("dialog_closed")
                    self.changed.set()
                elif method in ("Page.frameNavigated", "Page.navigatedWithinDocument",
                                "Page.frameStoppedLoading", "Page.screencastVisibilityChanged"):
                    if method == "Page.frameNavigated":
                        self.world = None
                    self.changed.set()
        finally:
            for future in self.pending.values():
                if not future.done():
                    future.set_exception(ChromeError("Chrome disconnected"))
            self.changed.set()

    async def _sharpen(self):
        # Screencast paints are often at 1x. Replace the final one with a
        # sharp still. Capturing can itself generate a screencast paint.
        while True:
            paint = self.last_frame
            await asyncio.sleep(0.18)
            if paint == self.last_frame and not self.touching:
                break
        with contextlib.suppress(ChromeError, TimeoutError, websockets.exceptions.WebSocketException):
            await self._still()

    async def _still(self):
        session = self.session
        self.capturing = True
        try:
            still = await self.page("Page.captureScreenshot", {
                "format": "jpeg", "quality": 95, "fromSurface": True, "captureBeyondViewport": False,
            })
            if session == self.session and len(still["data"]) < 2_000_000:
                self.latest = still["data"]
                self.flush_frame()
        finally:
            self.capturing = False

    def flush_frame(self):
        # Cap outstanding frames independently of input. Under congestion, send
        # the latest paint instead of replaying a queue of old scroll positions.
        if self.streaming and self.latest and len(self.in_flight) < 3:
            self.frame_id += 1
            self.in_flight.add(self.frame_id)
            self.emit("viewport_frame", data=self.latest, frame_id=self.frame_id, tab_id=self.target)
            self.latest = None

    async def _targets(self):
        result = await self.call("Target.getTargets")
        self.tabs = {t["targetId"]: t for t in result["targetInfos"]
                     if t["type"] == "page" and not t.get("subtype")
                     and (not self.context or t.get("browserContextId") == self.context)
                     and not t["url"].startswith(("devtools:", "chrome-extension:"))}

    async def _attach(self, target):
        return (await self.call("Target.attachToTarget", {"targetId": target, "flatten": True}))["sessionId"]

    async def _follow_active(self):
        # Chrome's target list isn't tab order. Check visibility and window
        # focus, including after a link opens a new foreground tab.
        visible = []
        for target in self.tabs:
            session = None
            try:
                session = await self._attach(target)
                status = await self.call("Runtime.evaluate", {
                    "expression": "document.hidden ? 0 : (document.hasFocus() ? 2 : 1)",
                    "returnByValue": True,
                }, session=session)
                focus = status["result"].get("value")
                if focus == 2:
                    await self._select(target, session)
                    session = None
                    return
                if focus == 1:
                    visible.append(target)
            except ChromeError:
                continue
            finally:
                if session:
                    with contextlib.suppress(ChromeError):
                        await self.call("Target.detachFromTarget", {"sessionId": session})
        if len(visible) != 1:
            raise ChromeError("No unambiguous active Chrome tab")
        await self._select(visible[0], await self._attach(visible[0]))

    async def _select(self, target, session):
        old = self.session
        if not old:
            self.context = self.tabs[target].get("browserContextId")
        self.session, self.target, self.world = session, target, None
        self.touching = False
        self.latest = None
        if self.refinement:
            self.refinement.cancel()
            await asyncio.gather(self.refinement, return_exceptions=True)
        if old:
            with contextlib.suppress(ChromeError):
                await self.call("Target.detachFromTarget", {"sessionId": old})
        await self.page("Page.enable")
        await self.page("Emulation.setTouchEmulationEnabled", {"enabled": True, "maxTouchPoints": 5})
        await self._resize()
        # A static tab need not produce a compositor update when attached.
        # Seed every newly selected tab before subscribing to future changes.
        await self._still()
        await self.page("Page.startScreencast", {"format": "jpeg", "quality": 82, "everyNthFrame": 1,
                                                 "maxWidth": 1200, "maxHeight": 1400})
        self.changed.set()

    async def page(self, method, params=None):
        return await self.call(method, params, session=self.session)

    async def _resize(self):
        width, height = self.viewport
        await self.page("Emulation.setDeviceMetricsOverride", {
            "width": width, "height": height, "mobile": True, "deviceScaleFactor": 2,
            "screenWidth": width, "screenHeight": height,
        })

    async def focus(self):
        if self.world is None:
            frame = (await self.page("Page.getFrameTree"))["frameTree"]["frame"]["id"]
            self.world = (await self.page("Page.createIsolatedWorld", {
                "frameId": frame, "worldName": "RiptideKeyboard",
            }))["executionContextId"]
        result = await self.page("Runtime.evaluate", {
            "expression": FOCUS, "contextId": self.world, "returnByValue": True,
        })
        return result["result"].get("value")

    async def page_state(self):
        await self._targets()
        if self.target not in self.tabs or not (await self.page("Runtime.evaluate", {
            "expression": "!document.hidden", "returnByValue": True,
        }))["result"].get("value"):
            await self._follow_active()
        history = await self.page("Page.getNavigationHistory")
        index = history["currentIndex"]
        tab = self.tabs[self.target]
        return {
            "url": tab["url"][:8192], "title": tab["title"][:256], "focused_input": await self.focus(),
            "can_go_back": index > 0, "can_go_forward": index + 1 < len(history["entries"]),
            "tabs": [{"id": tid, "index": i, "active": tid == self.target,
                      "title": info["title"][:160], "url": info["url"][:2048]}
                     for i, (tid, info) in enumerate(self.tabs.items())],
        }

    async def observe(self):
        failures = 0
        while not self.reader.done():
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(self.changed.wait(), 0.55)
            self.changed.clear()
            if self.dialog:
                continue
            try:
                async with self.lock:
                    state = await self.page_state()
                if state != self.last_state:
                    self.last_state = state
                    self.emit("page_state", page=state)
                failures = 0
            except (ChromeError, TimeoutError, KeyError):
                self.world = None
                failures += 1
                if failures >= 4:
                    break
        raise ChromeError("The active Chrome tab is unavailable")

    async def _touch(self, command):
        phase = command.get("phase")
        points = command.get("points")
        if phase not in ("touchStart", "touchMove", "touchCancel", "touchEnd"):
            return
        if not self.touching and phase != "touchStart":
            return
        if not isinstance(points, list) or len(points) > 5 or bool(points) != (phase in ("touchStart", "touchMove")):
            return
        mapped = []
        for point in points:
            if not isinstance(point, dict) or type(point.get("id")) is not int or not all(
                    type(point.get(k)) in (int, float) and 0 <= point[k] <= 1 for k in ("x", "y")):
                return
            mapped.append({"id": point["id"], "x": point["x"] * self.viewport[0],
                           "y": point["y"] * self.viewport[1]})
        if not self.touching:
            self.touch_start = time.time()
        elapsed = command.get("elapsed", 0)
        if type(elapsed) not in (int, float) or not 0 <= elapsed <= 3600:
            return
        self.touching = bool(mapped)
        payload = {"type": phase, "touchPoints": mapped, "timestamp": self.touch_start + elapsed}
        if phase == "touchMove":
            # Chrome acknowledges moves after compositor work. Keep delivering
            # samples in order without waiting an extra frame for every move.
            await self._send("Input.dispatchTouchEvent", payload, self.session)
        else:
            await self.page("Input.dispatchTouchEvent", payload)
        if not self.touching:
            self.changed.set()

    async def _keyboard(self, cmd):
        field = await self.focus()
        if (not field or not field.get("token") or field["token"] != cmd.get("focus_token")
                or (cmd.get("sensitive") and field.get("kind") != "password")):
            self.changed.set()
            return
        if cmd["command"] == "blur":
            await self.page("Runtime.evaluate", {
                "expression": "globalThis.lastField?.blur()", "contextId": self.world,
            })
            self.changed.set()
        elif cmd["command"] == "type_text":
            text = cmd.get("text")
            if isinstance(text, str) and 0 < len(text) <= 4096:
                await self.page("Input.insertText", {"text": text})
                self.changed.set()
        elif cmd.get("key") in KEYS:
            key, code = KEYS[cmd["key"]]
            args = {"key": key, "code": key, "windowsVirtualKeyCode": code,
                    "modifiers": 8 if cmd.get("modifiers") == ["Shift"] else 0}
            if key == "Enter":
                args["text"] = "\r"
            await self.page("Input.dispatchKeyEvent", dict(args, type="keyDown"))
            args.pop("text", None)
            await self.page("Input.dispatchKeyEvent", dict(args, type="keyUp"))
            self.changed.set()

    async def handle(self, command):
        with contextlib.suppress(DialogPending):
            await self._handle(command)

    async def _handle(self, command):
        name = command.get("command")
        if name == "frame_ack":
            if type(command.get("frame_id")) is not int:
                return
            self.in_flight.discard(command["frame_id"])
            self.flush_frame()
            return
        if self.dialog:
            # An open JS dialog can suspend the dispatch which triggered it.
            # Only the explicit answer for this exact dialog may resolve it.
            if (name == "dialog_reply" and command.get("dialog_id") == self.dialog
                    and type(command.get("accept")) is bool):
                params = {"accept": command["accept"]}
                if params["accept"] and isinstance(command.get("text"), str):
                    params["promptText"] = command["text"][:4096]
                await self.page("Page.handleJavaScriptDialog", params)
            return
        async with self.lock:
            if name == "resize":
                size = viewport_size(command.get("viewport") or {})
                if self.viewport != size:
                    self.viewport = size
                    await self._resize()
                    if await self.focus():
                        await self.page("Runtime.evaluate", {
                            "expression": "globalThis.lastField?.scrollIntoView({block:'nearest'})",
                            "contextId": self.world,
                        })
                return
            if name == "touch":
                if command.get("tab_id") == self.target:
                    await self._touch(command)
                return
            if name in ("type_text", "press_key", "blur"):
                await self._keyboard(command)
                return
            if name in ("back", "forward"):
                history = await self.page("Page.getNavigationHistory")
                index = history["currentIndex"] + (1 if name == "forward" else -1)
                if 0 <= index < len(history["entries"]):
                    await self.page("Page.navigateToHistoryEntry", {"entryId": history["entries"][index]["id"]})
            elif name == "reload":
                await self.page("Page.reload")
            elif name == "navigate":
                url = sanitize_navigation_url(command.get("url"))
                if url:
                    await self.page("Page.navigate", {"url": url})
            elif name in ("new_tab", "switch_tab", "close_tab"):
                await self._targets()
                target = command.get("tab_id")
                if name == "new_tab":
                    target = (await self.call("Target.createTarget", {"url": "about:blank"}))["targetId"]
                elif target not in self.tabs:
                    return
                if name == "close_tab":
                    if len(self.tabs) > 1:
                        await self.call("Target.closeTarget", {"targetId": target})
                elif target != self.target:
                    await self.call("Target.activateTarget", {"targetId": target})
                    await self._select(target, await self._attach(target))
            elif name == "zoom":
                if command.get("direction") == "reset":
                    await self.page("Emulation.resetPageScaleFactor")
                else:
                    scale = (await self.page("Page.getLayoutMetrics"))["cssVisualViewport"]["scale"]
                    factor = 1.25 if command.get("direction") == "in" else 0.8
                    await self.page("Emulation.setPageScaleFactor", {"pageScaleFactor": max(0.25, min(5, scale * factor))})
            self.changed.set()
