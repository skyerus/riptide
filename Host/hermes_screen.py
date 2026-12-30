#!/usr/bin/env python3
"""SSH adapter for Hermes's native Bot Screen, scoped to the paired profile."""

import asyncio
import base64
from ctypes import CDLL, Structure, Union, byref, c_char_p, c_int, c_long, c_ulong, c_void_p
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time
from urllib.parse import urlencode, urlsplit, urlunsplit

from hermes_browser_webrtc import (
    MobileWebRTCSession,
    StealthChromeController,
    X11MJPEGStream,
    X11WebRTCSession,
    fallback_stream_available,
    mobile_framebuffer_size,
    root_geometry,
    webrtc_available,
    xrandr_resize,
)


def _websockets():
    ws = globals().get("websockets")
    if ws is not None:
        return ws
    import websockets as ws_mod
    globals()["websockets"] = ws_mod
    return ws_mod


def _ws_exception_types():
    ws = globals().get("websockets")
    if ws is None:
        try:
            import websockets.exceptions as ws_exc
        except ModuleNotFoundError:
            return ()
        return (ws_exc.WebSocketException,)
    exc_mod = getattr(ws, "exceptions", None)
    if exc_mod is None:
        try:
            import websockets.exceptions as exc_mod
        except ModuleNotFoundError:
            return ()
    return (exc_mod.WebSocketException,)


def _ws_connection_closed_types():
    ws = globals().get("websockets")
    if ws is None:
        try:
            import websockets.exceptions as ws_exc
        except ModuleNotFoundError:
            return ()
        return (ws_exc.ConnectionClosed,)
    exc_mod = getattr(ws, "exceptions", None)
    if exc_mod is None:
        try:
            import websockets.exceptions as exc_mod
        except ModuleNotFoundError:
            return ()
    return (exc_mod.ConnectionClosed,)


def _mobile_chrome_types():
    chrome_err = globals().get("ChromeError")
    mobile_cls = globals().get("MobileChrome")
    if chrome_err is not None and mobile_cls is not None:
        return chrome_err, mobile_cls
    from mobile_chrome import ChromeError as err_cls, MobileChrome as mc_cls
    globals()["ChromeError"] = err_cls
    globals()["MobileChrome"] = mc_cls
    return err_cls, mc_cls


def _chrome_error_types():
    chrome_err = globals().get("ChromeError")
    if chrome_err is not None:
        return (chrome_err,)
    try:
        from mobile_chrome import ChromeError as err_cls
    except ModuleNotFoundError:
        return ()
    globals()["ChromeError"] = err_cls
    return (err_cls,)


def __getattr__(name):
    if name == "websockets":
        return _websockets()
    if name in ("ChromeError", "MobileChrome"):
        chrome_err, mobile_cls = _mobile_chrome_types()
        return chrome_err if name == "ChromeError" else mobile_cls
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")


MAX_LINE = 128 * 1024
VIEWER_MARKER_NAME = "riptide-viewer.json"


class ScreenError(Exception):
    pass


class XWindowMessage(Structure):
    _fields_ = [
        ("type", c_int), ("serial", c_ulong), ("send_event", c_int), ("display", c_void_p),
        ("window", c_ulong), ("message_type", c_ulong), ("format", c_int), ("data", c_long * 5),
    ]


class XEvent(Union):
    _fields_ = [("message", XWindowMessage), ("padding", c_long * 24)]


class BrowserWindow:
    STATES = ("_NET_WM_STATE_MAXIMIZED_HORZ", "_NET_WM_STATE_MAXIMIZED_VERT")
    CHROMIUM = {
        "chrome", "chrome-for-testing", "google-chrome", "google-chrome-beta",
        "google-chrome-stable", "google-chrome-unstable", "chromium", "chromium-browser",
    }

    def __init__(self, view, home):
        self.window = None
        self.states = ()
        self.env = None
        display = view.get("display") or ""
        self.state = state = Path(home) / "bot-desktop"
        if (view.get("placement") == "gateway" and re.fullmatch(r":\d{1,5}", display)
                and view.get("socket") == str(state / "rfb.sock") and (state / "Xauthority").is_file()):
            self.env = {**os.environ, "DISPLAY": display, "XAUTHORITY": str(state / "Xauthority")}

    def properties(self, *args):
        return subprocess.run(["xprop", *args], env=self.env, capture_output=True, text=True,
                              check=True, timeout=1).stdout

    @staticmethod
    def is_dialog(details):
        return bool(details and "_NET_WM_WINDOW_TYPE_DIALOG" in details)

    def browser_details(self, window, *, _depth=0):
        details = self.properties(
            "-id", hex(window),
            "WM_CLASS", "_NET_WM_STATE", "WM_NORMAL_HINTS", "WM_TRANSIENT_FOR", "_NET_WM_WINDOW_TYPE", "_NET_WM_PID",
        )
        classes = set(re.findall(r'"([^"]+)"', details.lower()))
        if classes & self.CHROMIUM:
            return details
        if _depth == 0:
            transient = re.search(
                r"WM_TRANSIENT_FOR\(WINDOW\):\s+window id #\s+(0x[0-9a-fA-F]+)", details
            )
            if transient:
                parent = int(transient[1], 16)
                if parent and parent != window:
                    try:
                        if self.browser_details(parent, _depth=1) is not None:
                            return details
                    except subprocess.CalledProcessError:
                        return None
        return None

    def active_browser(self, *, activate=False):
        if self.env is None:
            return
        root = self.properties("-root", "_NET_ACTIVE_WINDOW")
        match = re.search(r"# (0x[0-9a-fA-F]+)", root)
        if match and (window := int(match[1], 16)) and (details := self.browser_details(window)):
            return window, details
        if activate:
            self.activate_existing()

    def minimum_width(self, *, activate=False):
        active = self.active_browser(activate=activate)
        if active is None:
            return None
        _, details = active
        minimum = re.search(r"minimum size: (\d+) by", details)
        # Chromium's minimum is for the client area. Leave room for the window frame.
        return int(minimum[1]) + 12 if minimum else 512

    def activate_existing(self):
        windows = self.properties("-root", "_NET_CLIENT_LIST_STACKING")
        for identifier in reversed(re.findall(r"0x[0-9a-fA-F]+", windows)):
            window = int(identifier, 16)
            try:
                details = self.browser_details(window)
            except subprocess.CalledProcessError:
                continue  # The window was closed after the list was read.
            if details:
                return self.send_window_message(window, "_NET_ACTIVE_WINDOW", 2)
        return False

    @staticmethod
    def _find_at_spi_launcher():
        for candidate in (
            "/usr/libexec/at-spi-bus-launcher",
            "/usr/lib/at-spi2-core/at-spi-bus-launcher",
            shutil.which("at-spi-bus-launcher"),
        ):
            if candidate and os.access(candidate, os.X_OK):
                return candidate
        return None

    @classmethod
    def ensure_at_spi(cls, env):
        """Ensure the isolated bot-desktop D-Bus has a live AT-SPI bus for Chrome/cua-driver."""
        if not isinstance(env, dict):
            return env
        env.pop("NO_AT_BRIDGE", None)
        env.pop("GTK_A11Y", None)
        env["ACCESSIBILITY_ENABLED"] = "1"
        if not sys.platform.startswith("linux") or not env.get("DBUS_SESSION_BUS_ADDRESS"):
            return env

        dbus_send = shutil.which("dbus-send")

        def a11y_ready():
            if not dbus_send:
                return False
            try:
                proc = subprocess.run(
                    [dbus_send, "--session", "--print-reply", "--dest=org.a11y.Bus",
                     "/org/a11y/bus", "org.a11y.Bus.GetAddress"],
                    env=env, capture_output=True, text=True, timeout=1.5,
                )
                return proc.returncode == 0 and "unix:" in proc.stdout
            except (OSError, subprocess.SubprocessError):
                return False

        if not a11y_ready():
            launcher = cls._find_at_spi_launcher()
            if launcher:
                try:
                    subprocess.Popen(
                        [launcher, "--launch-immediately"],
                        env=env, stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    deadline = time.monotonic() + 2.0
                    while time.monotonic() < deadline:
                        if a11y_ready():
                            break
                        time.sleep(0.05)
                except OSError:
                    pass

        if dbus_send:
            for prop in ("IsEnabled", "ScreenReaderEnabled"):
                try:
                    subprocess.run(
                        [dbus_send, "--session", "--type=method_call", "--dest=org.a11y.Bus",
                         "/org/a11y/bus", "org.freedesktop.DBus.Properties.Set",
                         "string:org.a11y.Status", f"string:{prop}", "variant:boolean:true"],
                        env=env, stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5,
                    )
                except (OSError, subprocess.SubprocessError):
                    break
        return env

    def open_or_activate(self):
        if self.active_browser() or self.activate_existing():
            return

        # Use the same Desktop Entry the Hermes dock uses. Its Exec line selects
        # the agent's Chromium executable, persistent profile, and launch flags.
        launcher = self.launcher()
        env = dict(self.env)
        for key, _, value in (line.partition("=") for line in (self.state / "env").read_text().splitlines()):
            if key in {"DBUS_SESSION_BUS_ADDRESS", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME"}:
                env[key] = value
        env.pop("WAYLAND_DISPLAY", None)
        env.update(GDK_BACKEND="x11", XDG_SESSION_TYPE="x11")
        self.ensure_at_spi(env)
        # Detach gio launch into its own session/process group so Chrome survives
        # per-turn MCP worker process-group cleanup (os.killpg).
        subprocess.run(["gio", "launch", str(launcher)], env=env, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=3,
                       start_new_session=True)

    def launcher(self):
        panel = self.state / "xdg" / "xfce4" / "panel"
        marker = panel / ".hermes-browser-launcher"
        launcher_id = marker.read_text().strip() if marker.is_file() else ""
        if not re.fullmatch(r"\d{1,8}", launcher_id):
            raise ScreenError("Hermes has no browser launcher for this profile.")
        launcher = panel / f"launcher-{launcher_id}" / "hermes.desktop"
        if not launcher.is_file():
            raise ScreenError("Hermes has no browser launcher for this profile.")
        return launcher

    @staticmethod
    def pid_from_details(details):
        if not details:
            return None
        match = re.search(r"_NET_WM_PID\(CARDINAL\) = (\d+)\b", details)
        return int(match[1]) if match else None

    def process_id(self, window):
        property_value = self.properties("-id", hex(window), "_NET_WM_PID")
        match = re.fullmatch(r"_NET_WM_PID\(CARDINAL\) = (\d+)\s*", property_value)
        return int(match[1]) if match else None

    def capture_fits(self, window):
        def geometry(target):
            result = subprocess.run(["xwininfo", *target], env={**self.env, "LC_ALL": "C"},
                                    capture_output=True, text=True, check=True, timeout=1)
            fields = re.findall(r"^\s*(Absolute upper-left [XY]|Width|Height):\s*(-?\d+)\s*$",
                                result.stdout, re.MULTILINE)
            return {name: int(value) for name, value in fields}

        desktop = geometry(["-root"])
        client = geometry(["-id", hex(window)])
        left, top = client["Absolute upper-left X"], client["Absolute upper-left Y"]
        # XGetImage requires the entire client area to be inside the screen.
        return (0 <= left and left + client["Width"] <= desktop["Width"]
                and 0 <= top and top + client["Height"] <= desktop["Height"])

    def is_maximized(self):
        active = self.active_browser()
        return active is not None and ("_NET_WM_STATE_FULLSCREEN" in active[1]
                                       or all(state in active[1] for state in self.STATES))

    def maximize(self):
        if self.window is not None:
            return
        active = self.active_browser()
        if active is None:
            return
        window, details = active
        if "_NET_WM_STATE_FULLSCREEN" in details or self.is_dialog(details):
            return
        states = tuple(state for state in self.STATES if state not in details)
        if not states:
            # Reapply existing maximization after the portrait framebuffer is active.
            if self.set_state(window, self.STATES, enable=False):
                time.sleep(0.08)
                self.set_state(window, self.STATES, enable=True)
        elif self.set_state(window, states, enable=True):
            self.window, self.states = window, states

    def enter_mobile_fullscreen(self):
        """Hide desktop Chrome tabs/omnibox by setting EWMH fullscreen on the active browser window."""
        active = self.active_browser(activate=True)
        if active is None:
            return False
        window, details = active
        if self.is_dialog(details):
            return False
        if "_NET_WM_STATE_FULLSCREEN" in details:
            return True
        if self.set_state(window, ("_NET_WM_STATE_FULLSCREEN",), enable=True):
            self.window = window
            self.states = ("_NET_WM_STATE_FULLSCREEN",)
            return True
        return False

    def restore(self):
        if self.window is not None:
            self.set_state(self.window, self.states, enable=False)
            self.window = None
            self.states = ()

    def set_state(self, window, states, *, enable):
        return self.send_window_message(window, "_NET_WM_STATE", int(enable),
                                        states[0], states[1] if len(states) == 2 else 0, 2)

    def send_window_message(self, window, message, *data):
        # EWMH asks this profile's window manager to change its Chromium window.
        # Xlib reads XAUTHORITY from this adapter's environment.
        library = CDLL("libX11.so.6")
        library.XOpenDisplay.argtypes = [c_char_p]
        library.XOpenDisplay.restype = c_void_p
        library.XDefaultRootWindow.argtypes = [c_void_p]
        library.XDefaultRootWindow.restype = c_ulong
        library.XInternAtom.argtypes = [c_void_p, c_char_p, c_int]
        library.XInternAtom.restype = c_ulong
        library.XSendEvent.argtypes = [c_void_p, c_ulong, c_int, c_long, c_void_p]
        library.XCloseDisplay.argtypes = [c_void_p]
        old_authority = os.environ.get("XAUTHORITY")
        os.environ["XAUTHORITY"] = self.env["XAUTHORITY"]
        try:
            display = library.XOpenDisplay(self.env["DISPLAY"].encode())
        finally:
            if old_authority is None:
                os.environ.pop("XAUTHORITY", None)
            else:
                os.environ["XAUTHORITY"] = old_authority
        if not display:
            return False
        try:
            def atom(name):
                return library.XInternAtom(display, name.encode(), 0)

            event = XEvent(message=XWindowMessage(
                type=33, window=window, message_type=atom(message), format=32,
                data=(c_long * 5)(*(atom(item) if isinstance(item, str) else item for item in data)),
            ))
            return bool(library.XSendEvent(display, library.XDefaultRootWindow(display), 0,
                                           (1 << 20) | (1 << 19), byref(event)))
        finally:
            library.XCloseDisplay(display)


def report(event, **fields):
    print(json.dumps({"event": event, **fields}, separators=(",", ":")), flush=True)


def _attach_direct(home):
    """Fast in-process gateway attach (~0.1s) bypassing full Hermes CLI boot (~6-7s)."""
    source = os.environ.get("RIPTIDE_HERMES_SOURCE")
    if not source or not os.path.isabs(source) or not os.path.isdir(source):
        return None
    if source not in sys.path:
        sys.path.insert(0, source)
    try:
        from hermes_cli.gateway_client import gateway_ws_target
        from hermes_cli.gateway_runtime_attach import attach_gateway
    except Exception:
        return None
    try:
        attached = attach_gateway(Path(home), start=False, timeout=5.0)
    except Exception:
        return None
    if not getattr(attached, "ticket", None):
        return None
    receipt = getattr(attached, "receipt", None)
    ep_info = getattr(receipt, "endpoint", None)
    if ep_info is None or getattr(ep_info, "profile_id", None) != home:
        return None
    url, protocols = gateway_ws_target(ep_info, attached.ticket)
    endpoint = urlsplit(url)
    if (endpoint.scheme != "ws" or endpoint.hostname not in {"127.0.0.1", "::1"}
            or endpoint.username is not None or endpoint.path != "/api/ws"
            or endpoint.query or endpoint.fragment):
        return None
    return endpoint, protocols


async def attach(hermes, home):
    try:
        direct = await asyncio.wait_for(asyncio.to_thread(_attach_direct, home), timeout=5)
    except TimeoutError:
        direct = None
    if direct is not None:
        return direct
    proc = await asyncio.create_subprocess_exec(
        hermes, "gateway", "attach", "--json",
        env={**os.environ, "HERMES_HOME": home}, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        output, _ = await asyncio.wait_for(proc.communicate(), timeout=10)
    except TimeoutError:
        proc.kill()
        await proc.wait()
        raise ScreenError("Hermes did not answer the screen request.") from None
    if proc.returncode:
        raise ScreenError("The Hermes gateway is unavailable for this profile.")
    info = json.loads(output)
    endpoint = urlsplit(info["url"])
    if (endpoint.scheme != "ws" or endpoint.hostname not in {"127.0.0.1", "::1"}
            or endpoint.username is not None or endpoint.path != "/api/ws"
            or endpoint.query or endpoint.fragment or info["endpoint"]["profile_id"] != home):
        raise ScreenError("Hermes did not return a local gateway for the paired profile.")
    return endpoint, info["protocols"]


class Display:
    MOBILE_LEASE_CHECK_INTERVAL = 0.25

    def __init__(self, gateway, endpoint, home):
        self.gateway = gateway
        self.endpoint = endpoint
        self.request_id = 0
        self.viewer = None
        self.stream = None
        self.home = home
        self.browser = None
        self.native_mode = False
        self.mobile = None
        self.last_lease_check = 0
        self.controller = None
        self.webrtc = None
        self.mjpeg = None
        self._poll_task = None
        self._original_size = None
        self._viewport_size = (520, 960)
        self._last_page_state = None
        self._zoomed = False
        self._owns_lease = False
        self._owned_before_release = False
        self._released = False
        self._gateway_lock = asyncio.Lock()
        self._input_lock = asyncio.Lock()

    def _viewer_marker_path(self):
        return Path(self.home) / "bot-desktop" / VIEWER_MARKER_NAME

    def _write_viewer_marker(self):
        if not self.viewer or not self.home:
            return
        marker = self._viewer_marker_path()
        payload = json.dumps({
            "viewer_id": self.viewer,
            "pid": os.getpid(),
            "started_at": time.time(),
        }, separators=(",", ":"))
        tmp = marker.parent / f".{VIEWER_MARKER_NAME}.{os.getpid()}.tmp"
        try:
            marker.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    os.fchmod(handle.fileno(), 0o600)
                    handle.write(payload)
                os.replace(tmp, marker)
            except OSError:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
        except OSError:
            pass

    def _remove_viewer_marker(self):
        if not self.viewer or not self.home:
            return
        marker = self._viewer_marker_path()
        try:
            data = json.loads(marker.read_text("utf-8"))
        except (OSError, ValueError):
            return
        if (isinstance(data, dict)
                and data.get("viewer_id") == self.viewer
                and data.get("pid") == os.getpid()):
            try:
                marker.unlink()
            except OSError:
                pass

    async def release_lease(self):
        if not self.viewer or self._released:
            return None, self._owned_before_release
        if self.mobile:
            # Quiesce the page before returning control, even if closing the
            # DevTools socket takes longer than the handback itself.
            self.mobile.streaming = False
            self.mobile.emit = lambda *_args, **_fields: None
        had_lease = self._owns_lease or (self.browser is not None and self.browser.window is not None)
        result = await self.call("display.lease.release", viewer_id=self.viewer)
        self._released = True
        self._owns_lease = False
        self._remove_viewer_marker()
        in_use = bool(result["lease"]["holder"] == "human")
        self._owned_before_release = had_lease and not in_use
        return result, self._owned_before_release

    async def call(self, method, **params):
        async with self._gateway_lock:
            self.request_id += 1
            request_id = self.request_id
            await self.gateway.send(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                                "method": method, "params": params}))
            async with asyncio.timeout(20):
                while True:
                    reply = json.loads(await self.gateway.recv())
                    if reply.get("id") == request_id:
                        break
        if "error" in reply:
            raise ScreenError("Hermes could not " + {
                "display.status": "check Bot Screen.", "display.start": "start Bot Screen.",
                "display.observe": "open the live view.", "display.lease.acquire": "give you control.",
                "display.lease.release": "return control to the agent.",
            }[method])
        return reply["result"]

    async def open(self, *, native_mode=False, viewport=None, initial_url=None, touch=False, delta=False, layout=None):
        self.native_mode = bool(native_mode)
        status = await self.call("display.status")
        if not status.get("running"):
            report("status", message="Starting VPS desktop…")
            await self.call("display.start")
        view = await self.call("display.observe")
        self.viewer = view["viewer_id"]
        self.browser = BrowserWindow(view, self.home)
        if not self.native_mode:
            url = urlunsplit(self.endpoint._replace(path="/api/display/ws",
                              query=urlencode({"display_ticket": view["ticket"]})))
            self.stream = await _websockets().connect(url, open_timeout=8, close_timeout=2, max_size=MAX_LINE)
            report("opened", in_use=view["lease"]["holder"] == "human", browser_visible=await self.browser_visible())
            return

        # Native browser mode: run real unmodified Chrome over X11 + WebRTC (no CDP emulation or UA spoofing).
        # Determine mobile (narrow portrait) vs desktop (wide) layout, preserving compatibility with older clients
        # that omitted `layout` and sent `touch_version=1` for phone layout vs `touch_version=None` for desktop.
        if layout in ("mobile", "desktop"):
            desktop_layout = layout == "desktop"
        else:
            desktop_layout = (not touch) and isinstance(viewport, dict)

        lease_result = await self.call("display.lease.acquire", viewer_id=self.viewer)
        owns_lease = self.owns(lease_result)
        if owns_lease:
            self._owns_lease = True
            self._released = False
            self._write_viewer_marker()
        in_use = lease_result["lease"]["holder"] == "human"
        browser_visible = False
        if owns_lease and self.browser.env is not None:
            self.last_lease_check = time.monotonic()
            if await self.frame_browser(self.browser.active_browser) is None:
                report("status", message="Opening Chrome…")
            min_width = await self.prepare_browser()
            self._original_size = await asyncio.to_thread(root_geometry, self.browser.env)
            browser_visible = True
            if desktop_layout:
                if self._original_size[0] < 1024:
                    if await asyncio.to_thread(xrandr_resize, self.browser.env, 1280, 800):
                        await asyncio.sleep(0.12)
                self._viewport_size = await asyncio.to_thread(root_geometry, self.browser.env)
                await self.frame_browser(self.browser.maximize)
                await asyncio.sleep(0.1)
                self.controller = StealthChromeController(self.browser.env, self.browser, home=self.home)
            else:
                target_w, target_h = mobile_framebuffer_size(
                    (viewport or {}).get("width", 393),
                    (viewport or {}).get("height", 740),
                    minimum_width=min_width or 512,
                )
                if await asyncio.to_thread(xrandr_resize, self.browser.env, target_w, target_h):
                    await asyncio.sleep(0.12)
                self._viewport_size = await asyncio.to_thread(root_geometry, self.browser.env)
                await self.frame_browser(self.browser.enter_mobile_fullscreen)
                await asyncio.sleep(0.1)
                self.controller = StealthChromeController(self.browser.env, self.browser, home=self.home)
                # Nudge page zoom slightly when framebuffer width exceeds mobile CSS breakpoint (~480px)
                # so responsive websites render their mobile layout without CDP flags or UA overrides.
                if self._viewport_size[0] >= 500:
                    await asyncio.to_thread(self.controller.x11.browser_zoom_in)
                    self._zoomed = True
            if isinstance(initial_url, str) and initial_url.strip():
                await asyncio.to_thread(self.controller.navigate, initial_url.strip())
        elif self.browser.env is not None:
            self._viewport_size = await asyncio.to_thread(root_geometry, self.browser.env)
            self.controller = StealthChromeController(self.browser.env, self.browser, home=self.home)
            browser_visible = await self.browser_visible() or False

        page = (await asyncio.to_thread(self.controller.query_page_state)) if self.controller else None
        self._last_page_state = page
        report(
            "opened",
            mode="native",
            held=owns_lease,
            in_use=in_use,
            browser_visible=browser_visible,
            webrtc_supported=bool(self.browser.env is not None and webrtc_available()),
            fallback_supported=bool(self.browser.env is not None and fallback_stream_available()),
            viewport={"width": self._viewport_size[0], "height": self._viewport_size[1]},
            page=page,
        )
        if self.controller is not None:
            self._poll_task = asyncio.create_task(self._poll_page_state())

    async def open_mobile(self, viewport, *, delta=False):
        active = await self.frame_browser(self.browser.active_browser)
        if not active or self.browser.is_dialog(active[1]):
            return False
        pid = BrowserWindow.pid_from_details(active[1])
        if not pid:
            pid = await self.frame_browser(lambda: self.browser.process_id(active[0]))
        if not pid:
            return False
        deadline = asyncio.get_running_loop().time() + 8.0
        profile = self.browser.state / "browser-profile"
        page = None
        announced_wait = False
        chrome_error_cls, mobile_chrome_cls = _mobile_chrome_types()
        ws_errors = _ws_exception_types()
        while True:
            mobile = mobile_chrome_cls(report, delta=delta)
            self.mobile = mobile
            remaining = max(0.5, deadline - asyncio.get_running_loop().time())
            try:
                async with asyncio.timeout(min(5.0, remaining)):
                    page = await mobile.open(profile, pid, viewport or {})
                break
            except (chrome_error_cls, OSError, ValueError, KeyError, TimeoutError, *ws_errors) as exc:
                await mobile.close()
                self.mobile = None
                # On a cold Chrome launch, the X11 window appears before DevToolsActivePort
                # is written or listening. Retry briefly before falling back to X11.
                retryable = isinstance(exc, (FileNotFoundError, ConnectionRefusedError, OSError)) or (
                    isinstance(exc, chrome_error_cls) and "paired window" in str(exc)
                )
                if not retryable or asyncio.get_running_loop().time() + 0.2 >= deadline:
                    return False
                if not announced_wait:
                    announced_wait = True
                    report("status", message="Connecting to Chrome tab…")
                await asyncio.sleep(0.15)
        await self.check_mobile_lease()
        mobile.last_state = page
        report("opened", mode="touch_v1", held=True, in_use=True, page=page)
        mobile.streaming = True
        mobile.flush_frame()
        return True

    async def _poll_page_state(self):
        while True:
            try:
                await asyncio.sleep(1.2)
                await self._emit_page_state()
            except asyncio.CancelledError:
                break
            except Exception:
                pass

    async def _emit_page_state(self, *, force=False):
        if self.controller is None:
            return
        state = await asyncio.to_thread(self.controller.query_page_state)
        if force or state != self._last_page_state:
            self._last_page_state = state
            report("page_state", page=state)

    async def _handle_browser_input(self, command):
        async with self._input_lock:
            await self._handle_browser_input_locked(command)

    async def _handle_browser_input_locked(self, command):
        if self.controller is None or not self._owns_lease or self._released:
            return
        name = command.get("command")
        x11 = self.controller.x11
        refresh_state = False
        if name == "tap":
            await asyncio.to_thread(x11.tap, command.get("x", 0.5), command.get("y", 0.5))
            refresh_state = True
        elif name == "long_press":
            await asyncio.to_thread(x11.long_press, command.get("x", 0.5), command.get("y", 0.5))
        elif name == "pointer_down":
            await asyncio.to_thread(x11.pointer_down, command.get("x", 0.5), command.get("y", 0.5))
        elif name == "pointer_move":
            await asyncio.to_thread(x11.pointer_move, command.get("x", 0.5), command.get("y", 0.5))
        elif name == "pointer_up":
            await asyncio.to_thread(x11.pointer_up, command.get("x", 0.5), command.get("y", 0.5))
            refresh_state = True
        elif name == "scroll":
            await asyncio.to_thread(
                x11.scroll,
                command.get("x", 0.5),
                command.get("y", 0.5),
                command.get("dx", 0.0),
                command.get("dy", 0.0),
            )
        elif name == "drag":
            await asyncio.to_thread(
                x11.drag,
                command.get("from_x", 0.5),
                command.get("from_y", 0.5),
                command.get("to_x", 0.5),
                command.get("to_y", 0.5),
            )
            refresh_state = True
        elif name == "type_text":
            await asyncio.to_thread(
                x11.type_text,
                command.get("text", ""),
                sensitive=bool(command.get("sensitive", False)),
            )
        elif name == "press_key":
            mods = tuple(command.get("modifiers") or ())
            await asyncio.to_thread(x11.press_key, command.get("key", ""), mods, command.get("count", 1))
            if command.get("key") in ("Return", "Enter"):
                refresh_state = True
        elif name == "navigate":
            ok, navigated_url = await asyncio.to_thread(self.controller.navigate, command.get("url", ""))
            if ok and navigated_url:
                report("navigating", url=navigated_url)
                refresh_state = True
        elif name == "back":
            await asyncio.to_thread(x11.browser_back)
            refresh_state = True
        elif name == "forward":
            await asyncio.to_thread(x11.browser_forward)
            refresh_state = True
        elif name == "reload":
            await asyncio.to_thread(x11.browser_reload)
            refresh_state = True
        elif name == "new_tab":
            await asyncio.to_thread(x11.browser_new_tab)
            if isinstance(command.get("url"), str) and command["url"].strip():
                await asyncio.sleep(0.15)
                await asyncio.to_thread(self.controller.navigate, command["url"])
            refresh_state = True
        elif name == "close_tab":
            await asyncio.to_thread(self.controller.close_tab, command.get("tab_id"), command.get("index"))
            refresh_state = True
        elif name == "switch_tab":
            await asyncio.to_thread(self.controller.switch_tab, command.get("tab_id"), command.get("index"))
            refresh_state = True
        elif name == "zoom":
            direction = command.get("direction")
            if direction == "in":
                await asyncio.to_thread(x11.browser_zoom_in)
            elif direction == "out":
                await asyncio.to_thread(x11.browser_zoom_out)
            elif direction == "reset":
                await asyncio.to_thread(x11.browser_zoom_reset)

        if refresh_state:
            await asyncio.sleep(0.25)
            await self._emit_page_state(force=True)

    async def _handle_mobile_command(self, command):
        if not self.mobile or not self._owns_lease or self._released:
            return
        name = command.get("command")
        if name in ("close", "release", "webrtc_offer", "start_fallback_stream"):
            return
        continuing_drag = (name == "touch" and command.get("phase") == "touchMove"
                           and self.mobile.touching)
        if (not (name == "frame_ack" or continuing_drag)
                or time.monotonic() - self.last_lease_check >= self.MOBILE_LEASE_CHECK_INTERVAL):
            await self.check_mobile_lease()
        try:
            await self.mobile.handle(command)
        except (*_chrome_error_types(), TimeoutError):
            self.mobile.world = None
            self.mobile._observer_installed = False
            self.mobile.changed.set()

    async def _start_webrtc(self, offer_sdp):
        if self.mobile is not None:
            report("webrtc_error", message="Mobile touch mode uses ordered Delta-WebP streaming.")
            return
        if not webrtc_available():
            report("webrtc_error", message="WebRTC dependencies are unavailable on this host.")
            return
        if self.browser is None or self.browser.env is None:
            report("webrtc_error", message="No display available for WebRTC.")
            return
        await self._stop_streams()
        width, height = self._viewport_size
        session = X11WebRTCSession(
            self.browser.env,
            width,
            height,
            on_input=self._handle_browser_input,
            on_state_change=lambda state: report("webrtc_state", state=state),
        )
        try:
            answer_sdp = await session.start(offer_sdp)
            self.webrtc = session
            report("webrtc_answer", sdp=answer_sdp, width=width, height=height)
        except Exception as exc:
            await session.close()
            report("webrtc_error", message=str(exc) or "Could not negotiate WebRTC stream.")

    async def _start_fallback_stream(self):
        if self.mobile is not None:
            await self._stop_streams()
            await self.mobile.detach_webrtc()
            report("stream_mode", mode="delta_webp")
            return
        if self.browser is None or self.browser.env is None or not fallback_stream_available():
            return
        await self._stop_streams()
        width, height = self._viewport_size
        stream = X11MJPEGStream(
            self.browser.env,
            width,
            height,
            on_frame=lambda data, w, h: report("viewport_frame", data=data, width=w, height=h),
        )
        await stream.start()
        self.mjpeg = stream
        report("stream_mode", mode="mjpeg", width=width, height=height)

    async def _stop_streams(self):
        if self.webrtc is not None:
            session, self.webrtc = self.webrtc, None
            await session.close()
        if self.mjpeg is not None:
            stream, self.mjpeg = self.mjpeg, None
            await stream.close()

    async def output(self):
        if self.mobile:
            try:
                await self.mobile.observe()
            except _chrome_error_types():
                if not self._released:
                    raise ScreenError("The Chrome tab stopped responding. Reconnect or use the desktop view.") from None
                return
        if self.stream is None:
            # Native mode streams via WebRTC or X11MJPEGStream; wait until cancelled or input closes.
            await asyncio.Future()
            return
        async for frame in self.stream:
            if not isinstance(frame, bytes):
                raise ScreenError("Hermes returned an unexpected screen frame.")
            report("frame", data=base64.b64encode(frame).decode("ascii"))

    async def check_mobile_lease(self):
        if not self._owns_lease or not self.owns(await self.call("display.status")):
            self._owns_lease = False
            self.mobile.streaming = False
            raise ScreenError("Someone else took control of the browser.")
        self.last_lease_check = time.monotonic()

    async def next_command(self, reader):
        # Keep a single reader for gateway replies, including during idle tabs.
        while self.mobile:
            try:
                async with asyncio.timeout(1):
                    return await reader.readline()
            except TimeoutError:
                await self.check_mobile_lease()
        return await reader.readline()

    async def input(self, reader):
        while line := await self.next_command(reader):
            command = json.loads(line)
            if not isinstance(command, dict):
                raise ScreenError("Riptide sent an invalid screen command.")
            name = command.get("command")
            if self.mobile and name not in ("close", "release", "webrtc_offer", "start_fallback_stream"):
                # Never reuse a lease check for typing, taps, navigation or a
                # dialog answer. Only coalesce samples within an active drag.
                await self._handle_mobile_command(command)
            elif name == "frame" and set(command) == {"command", "data"} and self.stream is not None:
                await self.stream.send(base64.b64decode(command["data"], validate=True))
            elif name == "webrtc_offer" and isinstance(command.get("sdp"), str):
                await self._start_webrtc(command["sdp"])
            elif name == "start_fallback_stream":
                await self._start_fallback_stream()
            elif name in (
                "tap", "long_press", "pointer_down", "pointer_move", "pointer_up",
                "scroll", "drag", "type_text", "press_key",
                "navigate", "back", "forward", "reload", "new_tab", "close_tab", "switch_tab", "zoom",
            ):
                await self._handle_browser_input(command)
            elif name == "acquire":
                result = await self.call("display.lease.acquire", viewer_id=self.viewer)
                owns_lease = self.owns(result)
                if owns_lease:
                    self._owns_lease = True
                    self._released = False
                    self._write_viewer_marker()
                width = await self.prepare_browser() if owns_lease and self.browser.env is not None else None
                report("control", held=owns_lease, in_use=result["lease"]["holder"] == "human",
                       minimum_browser_width=width)
            elif name == "fit":
                if self.browser.env is not None and self.owns(await self.call("display.status")):
                    await self.frame_browser(self.browser.maximize)
                    if not await self.wait_for_browser(self.browser.is_maximized, 2):
                        raise ScreenError("Hermes could not fit the browser to this screen.")
                    report("fitted")
            elif name in ("release", "close"):
                result, owned_before_release = await self.release_lease()
                in_use = bool(result["lease"]["holder"] == "human") if result else False
                if name == "close":
                    report("released", in_use=in_use, browser_visible=None)
                    await self.cleanup_native(owned_before_release=owned_before_release)
                    return
                await self.cleanup_native(owned_before_release=owned_before_release)
                report("released", in_use=in_use,
                       browser_visible=await self.browser_visible())
            else:
                raise ScreenError("Riptide sent an unsupported screen command.")

    async def cleanup_native(self, *, owned_before_release=None):
        if self.mobile:
            mobile, self.mobile = self.mobile, None
            await mobile.close()
        if self._poll_task is not None:
            self._poll_task.cancel()
            try:
                await self._poll_task
            except asyncio.CancelledError:
                pass
            self._poll_task = None
        await self._stop_streams()
        if self._zoomed and self.controller is not None:
            self._zoomed = False
            if owned_before_release is not False:
                await asyncio.to_thread(self.controller.x11.browser_zoom_reset)
        await self.restore_browser(owned_before_release=owned_before_release)
        if self._original_size is not None and self.browser is not None and self.browser.env is not None:
            orig_w, orig_h = self._original_size
            self._original_size = None
            if orig_w < 900:
                orig_w, orig_h = 1440, 900
            if owned_before_release is not False:
                await asyncio.to_thread(xrandr_resize, self.browser.env, orig_w, orig_h)
        if self.controller is not None:
            self.controller.close()
            self.controller = None

    async def browser_visible(self):
        # A terminal-hosted display does not expose its local window manager to the SSH adapter.
        if self.browser.env is not None:
            return await self.frame_browser(self.browser.minimum_width) is not None

    async def prepare_browser(self):
        try:
            await asyncio.to_thread(self.browser.open_or_activate)
        except (OSError, subprocess.SubprocessError):
            raise ScreenError("Hermes could not start or bring forward its browser.") from None
        width = await self.wait_for_browser(lambda: self.browser.minimum_width(activate=True), 10)
        if width is None:
            raise ScreenError("Hermes started its browser, but no browser window appeared.")
        if self.owns(await self.call("display.status")):
            self.last_lease_check = time.monotonic()
            return width
        raise ScreenError("Someone else took control of the Hermes screen.")

    async def wait_for_browser(self, operation, seconds):
        deadline = asyncio.get_running_loop().time() + seconds
        while asyncio.get_running_loop().time() < deadline:
            if value := await self.frame_browser(operation):
                return value
            await asyncio.sleep(0.1)

    def owns(self, result):
        lease = result["lease"]
        return lease["holder"] == "human" and lease.get("viewer_hash") == sha256(self.viewer.encode()).hexdigest()[:12]

    async def restore_browser(self, *, owned_before_release=None):
        if self.browser is None or self.browser.window is None:
            return
        if owned_before_release is None:
            owned_before_release = self.owns(await self.call("display.status"))
        if owned_before_release:
            await self.frame_browser(self.browser.restore)

    @staticmethod
    async def frame_browser(operation):
        try:
            return await asyncio.to_thread(operation)
        except (OSError, subprocess.SubprocessError):
            return None


async def serve(hermes, home):
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=MAX_LINE)
    stdin, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    try:
        opening = json.loads(await reader.readline() or b"null")
        if not isinstance(opening, dict) or opening.get("command") != "open":
            return
        native_mode = opening.get("mode") == "native"
        endpoint, protocols = await attach(hermes, home)
        async with _websockets().connect(urlunsplit(endpoint), subprotocols=protocols,
                                         open_timeout=8, close_timeout=2) as gateway:
            if gateway.subprotocol != protocols[0]:
                raise ScreenError("Hermes did not accept the native gateway connection.")
            display = Display(gateway, endpoint, home)
            active_tasks = []

            def cancel_active():
                for task in list(active_tasks):
                    task.cancel()

            for sig in (signal.SIGTERM, signal.SIGHUP):
                try:
                    loop.add_signal_handler(sig, cancel_active)
                except (NotImplementedError, RuntimeError):
                    pass
            try:
                open_task = asyncio.create_task(display.open(
                    native_mode=native_mode,
                    touch=opening.get("touch_version") == 1,
                    delta=opening.get("frame_encoding") == "delta_webp",
                    layout=opening.get("layout") if opening.get("layout") in ("mobile", "desktop") else None,
                    viewport=opening.get("viewport") if isinstance(opening.get("viewport"), dict) else None,
                    initial_url=opening.get("url") if isinstance(opening.get("url"), str) else None,
                ))
                active_tasks.append(open_task)
                try:
                    await open_task
                except asyncio.CancelledError:
                    return
                finally:
                    active_tasks.clear()
                pumps = [asyncio.create_task(display.input(reader)), asyncio.create_task(display.output())]
                active_tasks.extend(pumps)
                done, pending = await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
                for task in pending:
                    task.cancel()
                await asyncio.gather(*pending, return_exceptions=True)
                for task in done:
                    if not task.cancelled():
                        task.result()
            finally:
                # Defer further SIGHUP/SIGTERM during bounded lease release and teardown so a
                # follow-up signal cannot terminate the process before display.lease.release finishes.
                for sig in (signal.SIGTERM, signal.SIGHUP):
                    try:
                        loop.add_signal_handler(sig, lambda: None)
                    except (NotImplementedError, RuntimeError):
                        pass
                try:
                    owned_before_release = display._owned_before_release or display._owns_lease
                    if display.viewer and not display._released:
                        try:
                            async with asyncio.timeout(2.5):
                                _, owned_before_release = await display.release_lease()
                        except (ScreenError, TimeoutError, *_ws_connection_closed_types(), Exception):
                            pass
                    try:
                        async with asyncio.timeout(2.5):
                            await display.cleanup_native(owned_before_release=owned_before_release)
                    except (ScreenError, TimeoutError, *_ws_connection_closed_types(), Exception):
                        pass
                    if display.stream is not None:
                        try:
                            await display.stream.close()
                        except Exception:
                            pass
                finally:
                    for sig in (signal.SIGTERM, signal.SIGHUP):
                        try:
                            loop.remove_signal_handler(sig)
                        except (NotImplementedError, RuntimeError):
                            pass
    finally:
        stdin.close()


if __name__ == "__main__":
    try:
        asyncio.run(serve(*sys.argv[1:]))
    except ScreenError as error:
        report("error", message=str(error))
    except _ws_connection_closed_types() as error:
        report("error", message="Someone else took control of Bot Screen." if getattr(error, "code", None) == 4000
               else "The Hermes screen disconnected. Reopen it to reconnect.")
    except (OSError, ValueError, TypeError, KeyError, *_ws_exception_types()):
        report("error", message="Could not connect to the native Hermes screen.")
