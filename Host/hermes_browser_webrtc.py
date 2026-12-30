#!/usr/bin/env python3
"""Native VPS browser streaming (WebRTC + JPEG fallback), X11 input, and stealth Chrome control."""

import asyncio
import base64
from contextlib import suppress
from ctypes import CDLL, c_char_p, c_int, c_uint, c_ulong, c_void_p
from fractions import Fraction
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import threading
import time
from urllib.parse import urlparse
import urllib.request


DEFAULT_FPS = 30
FALLBACK_FPS = 15
MAX_URL_LENGTH = 2048
MAX_TEXT_LENGTH = 4096
MAX_INPUT_QUEUE = 128
DEFAULT_GEOMETRY_TTL_SECONDS = 5.0

_X11_ENV_LOCK = threading.Lock()


def _read_xauthority_cookie(xauth_path, display_str):
    """Parse the MIT-MAGIC-COOKIE-1 (or matching display) entry from an Xauthority file."""
    if not xauth_path or not isinstance(xauth_path, str):
        return None
    disp_num = ""
    if isinstance(display_str, str) and ":" in display_str:
        disp_num = display_str.rsplit(":", 1)[1].split(".", 1)[0].strip()
    try:
        raw = Path(xauth_path).read_bytes()
    except OSError:
        return None
    pos = 0
    total = len(raw)
    fallback = None
    while pos + 2 <= total:
        _family = struct.unpack_from(">H", raw, pos)[0]
        pos += 2
        fields = []
        ok = True
        for _ in range(4):
            if pos + 2 > total:
                ok = False
                break
            n = struct.unpack_from(">H", raw, pos)[0]
            pos += 2
            if pos + n > total:
                ok = False
                break
            fields.append(raw[pos:pos + n])
            pos += n
        if not ok:
            break
        _addr, num_bytes, name_bytes, data_bytes = fields
        if not name_bytes or not data_bytes:
            continue
        if disp_num and num_bytes.decode("latin1", errors="ignore") == disp_num:
            return name_bytes, data_bytes
        if fallback is None:
            fallback = (name_bytes, data_bytes)
    return fallback

# Common X11 KeySyms for special keys and modifiers.
KEYSYMS = {
    "Return": 0xFF0D,
    "Enter": 0xFF0D,
    "BackSpace": 0xFF08,
    "Backspace": 0xFF08,
    "Tab": 0xFF09,
    "Escape": 0xFF1B,
    "Delete": 0xFFFF,
    "Home": 0xFF50,
    "Left": 0xFF51,
    "Up": 0xFF52,
    "Right": 0xFF53,
    "Down": 0xFF54,
    "Page_Up": 0xFF55,
    "Page_Down": 0xFF56,
    "End": 0xFF57,
    "Control_L": 0xFFE3,
    "Control": 0xFFE3,
    "Shift_L": 0xFFE1,
    "Shift": 0xFFE1,
    "Alt_L": 0xFFE9,
    "Alt": 0xFFE9,
    "Super_L": 0xFFEB,
    "Meta": 0xFFEB,
    "F11": 0xFFC8,
    "space": 0x0020,
    "plus": 0x002B,
    "equal": 0x003D,
    "minus": 0x002D,
}

SHIFTED_ASCII = set('~!@#$%^&*()_+{}|:"<>?ABCDEFGHIJKLMNOPQRSTUVWXYZ')


def webrtc_available():
    """Return True when aiortc, PyAV, and ffmpeg are available for WebRTC video streaming."""
    return (
        importlib.util.find_spec("aiortc") is not None
        and importlib.util.find_spec("av") is not None
        and shutil.which("ffmpeg") is not None
    )


def fallback_stream_available():
    """Return True when ffmpeg can stream MJPEG viewport frames over SSH."""
    return shutil.which("ffmpeg") is not None


def sanitize_navigation_url(raw):
    """Normalize user omnibox input into a safe URL or Google search URL."""
    if not isinstance(raw, str):
        return None
    text = raw.strip()
    if not text or len(text) > MAX_URL_LENGTH:
        return None
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in text):
        return None
    parsed = urlparse(text)
    if parsed.scheme.lower() in ("http", "https") and parsed.netloc:
        return text
    if " " not in text and (text.startswith("localhost") or text.startswith("127.0.0.1")):
        candidate = f"http://{text}"
        if urlparse(candidate).netloc:
            return candidate
    if not parsed.scheme and " " not in text and "." in text:
        candidate = f"https://{text}"
        check = urlparse(candidate)
        if check.netloc:
            return candidate
    # Treat anything else as a search query, just like mobile Chrome's omnibox.
    from urllib.parse import quote_plus

    return f"https://www.google.com/search?q={quote_plus(text)}"


def root_geometry(env):
    """Read the X11 root display width and height."""
    if not env:
        return 520, 960
    try:
        result = subprocess.run(
            ["xwininfo", "-root"],
            env={**env, "LC_ALL": "C"},
            capture_output=True,
            text=True,
            check=True,
            timeout=1.5,
        )
        width_match = re.search(r"^\s*Width:\s*(\d+)\s*$", result.stdout, re.MULTILINE)
        height_match = re.search(r"^\s*Height:\s*(\d+)\s*$", result.stdout, re.MULTILINE)
        if width_match and height_match:
            return max(320, int(width_match[1])), max(320, int(height_match[1]))
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    return 520, 960


def mobile_framebuffer_size(viewport_width, viewport_height, minimum_width=512):
    """Compute an even-dimension portrait framebuffer matching the iPhone viewport aspect ratio."""
    try:
        vw = float(viewport_width)
        vh = float(viewport_height)
    except (TypeError, ValueError):
        return 520, 960
    if vw < 200 or vh < 200:
        return 520, 960
    aspect = max(0.35, min(2.5, vh / vw))
    width = max(int(minimum_width or 512), int(round(vw)))
    # Video encoders (H.264 / VP8 / yuv420p) require even dimensions; aligning
    # width up to a 32-pixel boundary also keeps Y and U/V planes 16-byte aligned.
    width = min(1280, ((width + 31) // 32) * 32)
    height = int(round(width * aspect))
    height = max(360, min(height, 1920))
    height = height - (height % 2)
    return width, height


def xrandr_resize(env, width, height):
    """Attempt to resize the virtual X11 display via xrandr; returns True on success."""
    if not env or not shutil.which("xrandr"):
        return False
    width = max(320, int(width))
    height = max(320, int(height))
    width -= width % 2
    height -= height % 2
    mode_name = f"riptide_{width}x{height}"
    try:
        query = subprocess.run(
            ["xrandr", "--query"],
            env={**env, "LC_ALL": "C"},
            capture_output=True,
            text=True,
            timeout=2.0,
        )
        if query.returncode != 0:
            return False
        output_match = re.search(r"^(\S+)\s+connected\b", query.stdout, re.MULTILINE)
        if not output_match:
            return False
        output = output_match[1]
        # Try direct mode if already listed (e.g., TigerVNC/Xvnc dynamic modes).
        if re.search(rf"^\s+{width}x{height}\b", query.stdout, re.MULTILINE):
            res = subprocess.run(
                ["xrandr", "--output", output, "--mode", f"{width}x{height}"],
                env=env,
                capture_output=True,
                timeout=2.0,
            )
            if res.returncode == 0:
                return True
        # Otherwise create a synthetic CVT/simple modeline on Xvnc/Xvfb.
        clock = round((width * height * 60) / 1_000_000.0, 2)
        h_sync_start = width + 16
        h_sync_end = width + 48
        h_total = width + 96
        v_sync_start = height + 3
        v_sync_end = height + 9
        v_total = height + 24
        subprocess.run(
            [
                "xrandr",
                "--newmode",
                mode_name,
                str(clock),
                str(width),
                str(h_sync_start),
                str(h_sync_end),
                str(h_total),
                str(height),
                str(v_sync_start),
                str(v_sync_end),
                str(v_total),
            ],
            env=env,
            capture_output=True,
            timeout=2.0,
        )
        subprocess.run(
            ["xrandr", "--addmode", output, mode_name],
            env=env,
            capture_output=True,
            timeout=2.0,
        )
        res = subprocess.run(
            ["xrandr", "--output", output, "--mode", mode_name],
            env=env,
            capture_output=True,
            timeout=2.0,
        )
        return res.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


class X11InputController:
    """Direct libX11 + libXtst input injection scoped to bot-desktop's DISPLAY/XAUTHORITY."""

    def __init__(self, env, *, geometry_ttl=DEFAULT_GEOMETRY_TTL_SECONDS):
        self.env = dict(env) if env else None
        self._x11 = None
        self._xtst = None
        self._loaded = False
        self._lock = threading.RLock()
        self._display = None
        self._geometry = None
        self._geometry_at = 0.0
        self._geometry_ttl = max(0.0, float(geometry_ttl))
        self._scroll_rem_x = 0.0
        self._scroll_rem_y = 0.0
        self._last_scroll_at = 0.0
        self._pointer_down = False

    def _load(self):
        if self._loaded:
            return self._x11 is not None and self._xtst is not None
        self._loaded = True
        try:
            x11 = CDLL("libX11.so.6")
            xtst = CDLL("libXtst.so.6")
            x11.XOpenDisplay.argtypes = [c_char_p]
            x11.XOpenDisplay.restype = c_void_p
            x11.XCloseDisplay.argtypes = [c_void_p]
            x11.XFlush.argtypes = [c_void_p]
            x11.XSync.argtypes = [c_void_p, c_int]
            x11.XKeysymToKeycode.argtypes = [c_void_p, c_ulong]
            x11.XKeysymToKeycode.restype = c_int
            with suppress(AttributeError):
                x11.XDefaultScreen.argtypes = [c_void_p]
                x11.XDefaultScreen.restype = c_int
                x11.XDisplayWidth.argtypes = [c_void_p, c_int]
                x11.XDisplayWidth.restype = c_int
                x11.XDisplayHeight.argtypes = [c_void_p, c_int]
                x11.XDisplayHeight.restype = c_int
            with suppress(AttributeError):
                x11.XSetAuthorization.argtypes = [c_char_p, c_int, c_char_p, c_int]
                x11.XSetAuthorization.restype = None
            xtst.XTestFakeMotionEvent.argtypes = [c_void_p, c_int, c_int, c_int, c_ulong]
            xtst.XTestFakeButtonEvent.argtypes = [c_void_p, c_uint, c_int, c_ulong]
            xtst.XTestFakeKeyEvent.argtypes = [c_void_p, c_uint, c_int, c_ulong]
            self._x11 = x11
            self._xtst = xtst
            return True
        except OSError:
            return False

    def close(self):
        with self._lock:
            display, self._display = self._display, None
            self._geometry = None
            self._geometry_at = 0.0
            if display and self._x11 is not None:
                with suppress(Exception):
                    self._x11.XCloseDisplay(display)

    def invalidate_geometry(self):
        with self._lock:
            self._geometry = None
            self._geometry_at = 0.0

    def _open_display_locked(self):
        display_name = self.env.get("DISPLAY") if isinstance(self.env, dict) else None
        if not display_name:
            return None
        target_auth = self.env.get("XAUTHORITY")
        # Pass Xauthority explicitly via XSetAuthorization when available so we never
        # mutate process-global os.environ["XAUTHORITY"].
        set_auth = getattr(self._x11, "XSetAuthorization", None)
        if target_auth and callable(set_auth):
            cookie = _read_xauthority_cookie(target_auth, display_name)
            if cookie is not None:
                auth_name, auth_data = cookie
                with _X11_ENV_LOCK:
                    set_auth(auth_name, len(auth_name), auth_data, len(auth_data))
                    return self._x11.XOpenDisplay(display_name.encode())
        # Avoid touching os.environ whenever XAUTHORITY is already unset/matching.
        if not target_auth or os.environ.get("XAUTHORITY") == target_auth:
            return self._x11.XOpenDisplay(display_name.encode())
        with _X11_ENV_LOCK:
            old_auth = os.environ.get("XAUTHORITY")
            os.environ["XAUTHORITY"] = target_auth
            try:
                return self._x11.XOpenDisplay(display_name.encode())
            finally:
                if old_auth is None:
                    os.environ.pop("XAUTHORITY", None)
                else:
                    os.environ["XAUTHORITY"] = old_auth

    def _ensure_display_locked(self):
        if self._display:
            return self._display
        display = self._open_display_locked()
        if display:
            self._display = display
        return display

    def _with_display(self, fn):
        with self._lock:
            if not self.env or not self._load():
                return False
            display = self._ensure_display_locked()
            if not display:
                return False
            try:
                fn(display)
                self._x11.XFlush(display)
                self._x11.XSync(display, 0)
                return True
            except Exception:
                self.close()
                raise

    def _root_geometry_locked(self):
        now = time.monotonic()
        if self._geometry is not None and (now - self._geometry_at) < self._geometry_ttl:
            return self._geometry
        if self.env and self._load():
            display = self._ensure_display_locked()
            if display:
                default_screen = getattr(self._x11, "XDefaultScreen", None)
                display_width = getattr(self._x11, "XDisplayWidth", None)
                display_height = getattr(self._x11, "XDisplayHeight", None)
                if callable(default_screen) and callable(display_width) and callable(display_height):
                    try:
                        screen = default_screen(display)
                        w = int(display_width(display, screen))
                        h = int(display_height(display, screen))
                        if w > 0 and h > 0:
                            self._geometry = (max(320, w), max(320, h))
                            self._geometry_at = now
                            return self._geometry
                    except Exception:
                        pass
        geom = root_geometry(self.env)
        self._geometry = geom
        self._geometry_at = now
        return geom

    def _pixel_coords(self, nx, ny):
        with self._lock:
            width, height = self._root_geometry_locked()
        x = max(0, min(width - 1, int(round(float(nx) * width))))
        y = max(0, min(height - 1, int(round(float(ny) * height))))
        return x, y

    def tap(self, nx, ny, button=1):
        x, y = self._pixel_coords(nx, ny)

        def run(display):
            self._xtst.XTestFakeMotionEvent(display, -1, x, y, 0)
            # Let Xfwm4/Chrome register pointer enter/hover on floating popup
            # windows before pressing and releasing the mouse button.
            self._xtst.XTestFakeButtonEvent(display, button, 1, 10)
            self._xtst.XTestFakeButtonEvent(display, button, 0, 20)

        return self._with_display(run)

    def long_press(self, nx, ny):
        return self.tap(nx, ny, button=3)

    def pointer_down(self, nx, ny, button=1):
        x, y = self._pixel_coords(nx, ny)
        self._pointer_down = True

        def run(display):
            self._xtst.XTestFakeMotionEvent(display, -1, x, y, 0)
            self._xtst.XTestFakeButtonEvent(display, button, 1, 10)

        return self._with_display(run)

    def pointer_move(self, nx, ny):
        x, y = self._pixel_coords(nx, ny)

        def run(display):
            self._xtst.XTestFakeMotionEvent(display, -1, x, y, 0)

        return self._with_display(run)

    def pointer_up(self, nx, ny, button=1):
        x, y = self._pixel_coords(nx, ny)
        self._pointer_down = False

        def run(display):
            self._xtst.XTestFakeMotionEvent(display, -1, x, y, 0)
            self._xtst.XTestFakeButtonEvent(display, button, 0, 8)

        return self._with_display(run)

    def scroll(self, nx, ny, delta_x=0.0, delta_y=0.0):
        with self._lock:
            x, y = self._pixel_coords(nx, ny)
            now = time.monotonic()
            if now - self._last_scroll_at > 0.25:
                self._scroll_rem_x = 0.0
                self._scroll_rem_y = 0.0
            self._last_scroll_at = now
            # Accumulate sub-tick deltas across gesture frames for smooth, continuous X11 scrolling.
            total_y = self._scroll_rem_y + float(delta_y)
            total_x = self._scroll_rem_x + float(delta_x)
            step_px_y = 28.0
            step_px_x = 40.0
            v_steps = int(total_y / step_px_y)
            h_steps = int(total_x / step_px_x)
            self._scroll_rem_y = total_y - v_steps * step_px_y
            self._scroll_rem_x = total_x - h_steps * step_px_x
            v_steps = max(-12, min(12, v_steps))
            h_steps = max(-8, min(8, h_steps))
            if v_steps == 0 and h_steps == 0:
                return True

            def run(display):
                self._xtst.XTestFakeMotionEvent(display, -1, x, y, 0)
                if v_steps != 0:
                    button = 5 if v_steps > 0 else 4
                    for _ in range(abs(v_steps)):
                        self._xtst.XTestFakeButtonEvent(display, button, 1, 0)
                        self._xtst.XTestFakeButtonEvent(display, button, 0, 0)
                if h_steps != 0:
                    button = 7 if h_steps > 0 else 6
                    for _ in range(abs(h_steps)):
                        self._xtst.XTestFakeButtonEvent(display, button, 1, 0)
                        self._xtst.XTestFakeButtonEvent(display, button, 0, 0)

            return self._with_display(run)

    def drag(self, from_nx, from_ny, to_nx, to_ny, steps=8):
        x0, y0 = self._pixel_coords(from_nx, from_ny)
        x1, y1 = self._pixel_coords(to_nx, to_ny)
        steps = max(2, min(20, int(steps)))

        def run(display):
            self._xtst.XTestFakeMotionEvent(display, -1, x0, y0, 0)
            self._xtst.XTestFakeButtonEvent(display, 1, 1, 0)
            for idx in range(1, steps + 1):
                px = int(round(x0 + (x1 - x0) * idx / steps))
                py = int(round(y0 + (y1 - y0) * idx / steps))
                self._xtst.XTestFakeMotionEvent(display, -1, px, py, 8)
            self._xtst.XTestFakeButtonEvent(display, 1, 0, 8)

        return self._with_display(run)

    def press_key(self, key, modifiers=(), count=1):
        keysym = KEYSYMS.get(key)
        if keysym is None and isinstance(key, str) and len(key) == 1:
            code = ord(key)
            keysym = code if code <= 0xFF else (0x01000000 | code)
        if keysym is None:
            return False

        repeat = max(1, min(20, int(count or 1)))
        mod_syms = [KEYSYMS[m] for m in modifiers if m in KEYSYMS]

        def run(display):
            mod_codes = [self._x11.XKeysymToKeycode(display, sym) for sym in mod_syms]
            key_code = self._x11.XKeysymToKeycode(display, keysym)
            if not key_code:
                return
            for mc in mod_codes:
                if mc:
                    self._xtst.XTestFakeKeyEvent(display, mc, 1, 0)
            for _ in range(repeat):
                self._xtst.XTestFakeKeyEvent(display, key_code, 1, 0)
                self._xtst.XTestFakeKeyEvent(display, key_code, 0, 0)
            for mc in reversed(mod_codes):
                if mc:
                    self._xtst.XTestFakeKeyEvent(display, mc, 0, 0)

        return self._with_display(run)

    def _set_clipboard(self, text):
        if not self.env or not shutil.which("xclip"):
            return False
        try:
            proc = subprocess.Popen(
                ["xclip", "-selection", "clipboard", "-in"],
                env=self.env,
                stdin=subprocess.PIPE,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            proc.communicate(text.encode("utf-8"), timeout=2.0)
            return proc.returncode == 0
        except (OSError, subprocess.SubprocessError):
            return False

    def type_text(self, text, *, sensitive=False):
        if not isinstance(text, str) or not text or len(text) > MAX_TEXT_LENGTH:
            return False
        # Use clipboard paste for multi-char strings, non-ASCII, or passwords so typing is instant and layout-safe.
        if (len(text) > 1 or ord(text[0]) > 126 or sensitive) and self._set_clipboard(text):
            ok = self.press_key("v", modifiers=("Control_L",))
            if sensitive:
                time.sleep(0.08)
                self._set_clipboard("")
            return ok

        def run(display):
            shift_code = self._x11.XKeysymToKeycode(display, KEYSYMS["Shift_L"])
            for ch in text:
                if ch == "\n":
                    code = self._x11.XKeysymToKeycode(display, KEYSYMS["Return"])
                    if code:
                        self._xtst.XTestFakeKeyEvent(display, code, 1, 0)
                        self._xtst.XTestFakeKeyEvent(display, code, 0, 0)
                    continue
                sym = ord(ch) if ord(ch) <= 0xFF else (0x01000000 | ord(ch))
                code = self._x11.XKeysymToKeycode(display, sym)
                if not code:
                    continue
                needs_shift = ch in SHIFTED_ASCII and shift_code
                if needs_shift:
                    self._xtst.XTestFakeKeyEvent(display, shift_code, 1, 0)
                self._xtst.XTestFakeKeyEvent(display, code, 1, 0)
                self._xtst.XTestFakeKeyEvent(display, code, 0, 0)
                if needs_shift:
                    self._xtst.XTestFakeKeyEvent(display, shift_code, 0, 0)

        return self._with_display(run)

    def browser_back(self):
        return self.press_key("Left", modifiers=("Alt_L",))

    def browser_forward(self):
        return self.press_key("Right", modifiers=("Alt_L",))

    def browser_reload(self):
        return self.press_key("r", modifiers=("Control_L",))

    def browser_new_tab(self):
        return self.press_key("t", modifiers=("Control_L",))

    def browser_close_tab(self):
        return self.press_key("w", modifiers=("Control_L",))

    def browser_switch_tab(self, index):
        if not isinstance(index, int) or index < 0:
            return False
        if index < 8:
            return self.press_key(str(index + 1), modifiers=("Control_L",))
        return self.press_key("9", modifiers=("Control_L",))

    def browser_zoom_in(self):
        return self.press_key("plus", modifiers=("Control_L",))

    def browser_zoom_out(self):
        return self.press_key("minus", modifiers=("Control_L",))

    def browser_zoom_reset(self):
        return self.press_key("0", modifiers=("Control_L",))

    def active_window_title(self, window_id):
        if not self.env or not window_id:
            return ""
        try:
            out = subprocess.run(
                ["xprop", "-id", hex(window_id), "_NET_WM_NAME", "WM_NAME"],
                env=self.env,
                capture_output=True,
                text=True,
                timeout=1.0,
            ).stdout
            for pattern in (r'_NET_WM_NAME\(UTF8_STRING\) = "(.*)"', r'WM_NAME\(STRING\) = "(.*)"'):
                match = re.search(pattern, out)
                if match:
                    title = match[1]
                    for suffix in (" - Google Chrome", " - Chromium"):
                        if title.endswith(suffix):
                            title = title[: -len(suffix)]
                    return title.strip()
        except (OSError, subprocess.SubprocessError):
            pass
        return ""


class StealthChromeController:
    """Controls native Chrome tabs, URL, and page metadata via read-only DevTools HTTP + X11."""

    _TARGET_ID_RE = re.compile(r"^[0-9A-Fa-f]{8,64}$")

    def __init__(self, env, browser_window, home=None):
        self.env = dict(env) if env else None
        self.browser = browser_window
        self.home = Path(home) if home else None
        self.x11 = X11InputController(env)
        self._cua = None
        self._cua_checked = True
        self._last_url = ""
        self._last_title = ""
        self._tabs = []

    def _devtools_port(self):
        if self.browser is None:
            return None
        port_file = self.browser.state / "browser-profile" / "DevToolsActivePort"
        try:
            first_line = port_file.read_text("utf-8").splitlines()[0].strip()
            if re.fullmatch(r"[0-9]{1,5}", first_line):
                port = int(first_line)
                if 0 < port <= 65535:
                    return port
        except (OSError, IndexError, ValueError):
            pass
        return None

    def _devtools_get(self, path, *, timeout=0.5):
        port = self._devtools_port()
        if port is None:
            return None
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=timeout) as resp:
                return resp.read()
        except Exception:
            return None

    def _fetch_devtools_tabs(self):
        """Read open page tabs from Chrome's local HTTP /json/list without attaching CDP."""
        raw = self._devtools_get("/json/list")
        if not raw:
            return []
        try:
            items = json.loads(raw.decode("utf-8", errors="replace"))
        except ValueError:
            return []
        if not isinstance(items, list):
            return []
        pages = []
        for item in items:
            if not isinstance(item, dict) or item.get("type") != "page":
                continue
            tid = str(item.get("id") or "")
            if not tid:
                continue
            pages.append({
                "id": tid,
                "title": str(item.get("title") or item.get("url") or "Tab")[:120],
                "url": str(item.get("url") or "")[:MAX_URL_LENGTH],
            })
        return pages

    def _ensure_cua(self):
        return self._cua

    def _cua_env(self):
        if not self.env:
            return None
        env = dict(self.env)
        if self.browser is not None:
            env_file = self.browser.state / "env"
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
        return env

    def _parse_cua_json(self, result):
        if not isinstance(result, dict):
            return None
        for block in result.get("content") or ():
            if isinstance(block, dict) and block.get("type") == "text":
                text = block.get("text") or ""
                with suppress(ValueError):
                    parsed = json.loads(text)
                    if isinstance(parsed, dict):
                        return parsed
        return None

    def query_page_state(self):
        """Read current URL, title, and open tabs without attaching CDP or injecting JS."""
        url = self._last_url
        title = self._last_title
        tabs = list(self._tabs)
        focused_input = None
        can_go_back = True
        can_go_forward = True

        window_title = ""
        if self.browser is not None:
            active = self.browser.active_browser()
            if active is not None:
                window_title = self.x11.active_window_title(active[0])

        cua = self._ensure_cua()
        if cua is not None and self.env:
            try:
                raw = cua.call_tool(
                    "get_browser_state",
                    {"include_screenshot": False, "max_elements": 12},
                    env=self._cua_env(),
                )
                data = self._parse_cua_json(raw)
                if isinstance(data, dict):
                    if isinstance(data.get("url"), str) and data["url"]:
                        url = data["url"]
                    if isinstance(data.get("title"), str) and data["title"]:
                        title = data["title"]
                    if isinstance(data.get("can_go_back"), bool):
                        can_go_back = data["can_go_back"]
                    if isinstance(data.get("can_go_forward"), bool):
                        can_go_forward = data["can_go_forward"]
                    raw_tabs = data.get("tabs")
                    if isinstance(raw_tabs, list):
                        parsed_tabs = []
                        for idx, item in enumerate(raw_tabs[:20]):
                            if not isinstance(item, dict):
                                continue
                            tid = str(item.get("tab_id") or item.get("target_id") or item.get("id") or idx)
                            t_title = str(item.get("title") or item.get("url") or f"Tab {idx + 1}")[:120]
                            t_url = str(item.get("url") or "")[:MAX_URL_LENGTH]
                            active = bool(item.get("active") or item.get("is_active") or (t_url and t_url == url))
                            parsed_tabs.append({
                                "id": tid,
                                "index": idx,
                                "title": t_title,
                                "url": t_url,
                                "active": active,
                            })
                        if parsed_tabs:
                            tabs = parsed_tabs
                    focused = data.get("focused_element") or data.get("active_element")
                    if isinstance(focused, dict):
                        tag = str(focused.get("tag") or focused.get("role") or "").lower()
                        input_type = str(focused.get("type") or focused.get("input_type") or "").lower()
                        if tag in ("input", "textarea", "textbox", "searchbox", "combobox") or focused.get("editable"):
                            focused_input = {
                                "kind": input_type or ("search" if tag == "searchbox" else "text"),
                                "label": str(focused.get("label") or focused.get("placeholder") or "")[:80],
                            }
            except Exception:
                pass
        else:
            pages = self._fetch_devtools_tabs()
            if pages:
                active_idx = 0
                if window_title:
                    for idx, item in enumerate(pages):
                        if item["title"] and item["title"] == window_title:
                            active_idx = idx
                            break
                tabs = [
                    {
                        "id": item["id"],
                        "index": idx,
                        "title": item["title"],
                        "url": item["url"],
                        "active": idx == active_idx,
                    }
                    for idx, item in enumerate(pages[:20])
                ]
                active_page = tabs[active_idx]
                url = active_page["url"]
                title = active_page["title"] or window_title
            elif window_title:
                title = window_title

        if not title and window_title:
            title = window_title

        self._last_url = url
        self._last_title = title
        if not tabs and (url or title):
            tabs = [{
                "id": "active",
                "index": 0,
                "title": title or url or "Browser",
                "url": url,
                "active": True,
            }]
        self._tabs = tabs
        state = {
            "url": url,
            "title": title or "VPS Browser",
            "can_go_back": can_go_back,
            "can_go_forward": can_go_forward,
            "tabs": tabs,
        }
        if focused_input is not None:
            state["focused_input"] = focused_input
        return state

    def navigate(self, raw_url):
        url = sanitize_navigation_url(raw_url)
        if not url:
            return False, None
        self._last_url = url
        cua = self._ensure_cua()
        if cua is not None and self.env:
            try:
                cua.call_tool("browser_navigate", {"url": url}, env=self._cua_env())
                return True, url
            except Exception:
                pass
        # Navigate the active tab natively via Chrome's omnibox shortcut (Ctrl+L -> paste -> Enter).
        self.x11.press_key("l", modifiers=("Control_L",))
        time.sleep(0.06)
        self.x11.type_text(url)
        time.sleep(0.04)
        self.x11.press_key("Return")
        return True, url

    def switch_tab(self, tab_id=None, index=None):
        if isinstance(tab_id, str) and self._TARGET_ID_RE.fullmatch(tab_id):
            if self._devtools_get(f"/json/activate/{tab_id}") is not None:
                return True
        if isinstance(index, int):
            return self.x11.browser_switch_tab(index)
        if tab_id:
            for item in self._tabs:
                if item.get("id") == tab_id:
                    return self.x11.browser_switch_tab(int(item.get("index", 0)))
        return False

    def close_tab(self, tab_id=None, index=None):
        if isinstance(tab_id, str) and self._TARGET_ID_RE.fullmatch(tab_id):
            if self._devtools_get(f"/json/close/{tab_id}") is not None:
                return True
        return self.x11.browser_close_tab()

    def close(self):
        if self._cua is not None:
            with suppress(Exception):
                self._cua.close()
            self._cua = None
        if self.x11 is not None:
            with suppress(Exception):
                self.x11.close()


def _update_plane(plane, data, row_bytes, rows):
    """Copy packed plane rows into a PyAV plane, padding each row to plane.line_size when needed."""
    stride = plane.line_size
    if stride == row_bytes:
        plane.update(data)
        return
    padded = bytearray(stride * rows)
    for row in range(rows):
        src = row * row_bytes
        dst = row * stride
        padded[dst : dst + row_bytes] = data[src : src + row_bytes]
    plane.update(padded)


def _write_yuv420p_frame(frame, raw, width, height):
    """Populate a yuv420p PyAV VideoFrame from tightly packed raw bytes, respecting plane strides."""
    view = memoryview(raw)
    y_len = width * height
    uv_w = width // 2
    uv_h = height // 2
    uv_len = uv_w * uv_h
    _update_plane(frame.planes[0], view[:y_len], width, height)
    _update_plane(frame.planes[1], view[y_len : y_len + uv_len], uv_w, uv_h)
    _update_plane(frame.planes[2], view[y_len + uv_len : y_len + 2 * uv_len], uv_w, uv_h)


def _configure_h264_encoder(max_fps=60):
    """Raise H.264 bitrate + Level 4.1 for crisp text and VideoToolbox compatibility."""
    import av
    from aiortc.codecs import h264 as _h264

    _h264.MIN_BITRATE = max(getattr(_h264, "MIN_BITRATE", 500_000), 2_500_000)
    _h264.DEFAULT_BITRATE = max(getattr(_h264, "DEFAULT_BITRATE", 1_000_000), 4_500_000)
    _h264.MAX_BITRATE = max(getattr(_h264, "MAX_BITRATE", 3_000_000), 8_000_000)
    _h264.MAX_FRAME_RATE = max(getattr(_h264, "MAX_FRAME_RATE", 30), int(max_fps))
    if not getattr(_h264.H264Encoder, "_riptide_level41_patched", False):
        orig_encode_frame = _h264.H264Encoder._encode_frame

        def _encode_frame_level41(enc_self, frame, force_keyframe):
            if enc_self.codec is not None and (
                frame.width != enc_self.codec.width
                or frame.height != enc_self.codec.height
                or abs(enc_self.target_bitrate - enc_self.codec.bit_rate) / max(1, enc_self.codec.bit_rate) > 0.1
            ):
                enc_self.codec = None
            if enc_self.codec is None:
                enc_self.codec = av.CodecContext.create("libx264", "w")
                enc_self.codec.width = frame.width
                enc_self.codec.height = frame.height
                enc_self.codec.bit_rate = enc_self.target_bitrate
                enc_self.codec.pix_fmt = "yuv420p"
                enc_self.codec.framerate = Fraction(_h264.MAX_FRAME_RATE, 1)
                enc_self.codec.time_base = Fraction(1, _h264.MAX_FRAME_RATE)
                enc_self.codec.options = {
                    "level": "41",
                    "preset": "veryfast",
                    "tune": "zerolatency",
                }
                enc_self.codec.profile = "Baseline"
            return orig_encode_frame(enc_self, frame, force_keyframe)

        _h264.H264Encoder._encode_frame = _encode_frame_level41
        _h264.H264Encoder._riptide_level41_patched = True


def _prefer_h264_codec(peer):
    """Prefer H.264 on video transceivers for Apple VideoToolbox hardware decoding."""
    with suppress(Exception):
        from aiortc.rtcrtpsender import RTCRtpSender

        caps = RTCRtpSender.getCapabilities("video")
        if caps and caps.codecs:
            h264_codecs = [c for c in caps.codecs if c.mimeType.lower() == "video/h264"]
            other_codecs = [c for c in caps.codecs if c.mimeType.lower() != "video/h264"]
            if h264_codecs:
                for transceiver in peer.getTransceivers():
                    if transceiver.kind == "video":
                        transceiver.setCodecPreferences(h264_codecs + other_codecs)


class _SerializedInputMixin:
    """Serialize per-session WebRTC DataChannel input payloads through a bounded queue + single worker."""

    def _init_input_queue(self, maxsize=MAX_INPUT_QUEUE):
        self._input_queue_maxsize = max(1, int(maxsize))
        self._input_queue = None
        self._input_worker_task = None

    def _ensure_input_worker(self):
        if self._input_queue is None:
            self._input_queue = asyncio.Queue(maxsize=self._input_queue_maxsize)
        if self._input_worker_task is None or self._input_worker_task.done():
            task = asyncio.create_task(self._run_input_worker())
            self._input_worker_task = task
            self._tasks.add(task)
            task.add_done_callback(self._tasks.discard)

    def _enqueue_input(self, payload):
        if self._closed or self.on_input is None or not isinstance(payload, dict):
            return False
        self._ensure_input_worker()
        try:
            self._input_queue.put_nowait(payload)
            return True
        except asyncio.QueueFull:
            if payload.get("command") == "pointer_move":
                return False
            with suppress(asyncio.QueueEmpty):
                self._input_queue.get_nowait()
            try:
                self._input_queue.put_nowait(payload)
                return True
            except asyncio.QueueFull:
                return False

    async def _run_input_worker(self):
        while not self._closed:
            payload = await self._input_queue.get()
            try:
                if self._closed or self.on_input is None:
                    break
                with suppress(Exception):
                    await self.on_input(payload)
            finally:
                self._input_queue.task_done()


class X11WebRTCSession(_SerializedInputMixin):
    """Streams the VPS X11 viewport to iOS over WebRTC (aiortc) + receives input on RTCDataChannel."""

    def __init__(self, env, width, height, *, fps=DEFAULT_FPS, on_input=None, on_state_change=None,
                 input_queue_maxsize=MAX_INPUT_QUEUE):
        self.env = dict(env)
        self.width = max(320, int(width) - (int(width) % 2))
        self.height = max(320, int(height) - (int(height) % 2))
        self.fps = max(10, min(60, int(fps)))
        self.on_input = on_input
        self.on_state_change = on_state_change
        self.peer = None
        self._ffmpeg = None
        self._closed = False
        self._tasks = set()
        self._init_input_queue(input_queue_maxsize)

    async def start(self, offer_sdp):
        from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription, VideoStreamTrack
        from aiortc.mediastreams import MediaStreamError
        from av import VideoFrame

        _configure_h264_encoder(max_fps=max(30, self.fps))

        width, height, fps = self.width, self.height, self.fps
        frame_bytes = width * height * 3 // 2
        display = self.env["DISPLAY"]

        proc = await asyncio.create_subprocess_exec(
            "ffmpeg",
            "-loglevel", "error",
            "-f", "x11grab",
            "-draw_mouse", "0",
            "-framerate", str(fps),
            "-video_size", f"{width}x{height}",
            "-i", f"{display}+0,0",
            "-pix_fmt", "yuv420p",
            "-f", "rawvideo",
            "-",
            env=self.env,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            start_new_session=True,
        )
        self._ffmpeg = proc
        latest = {"frame": None, "seq": 0}
        first_frame = asyncio.Event()
        changed = asyncio.Event()
        eof = asyncio.Event()

        async def pump_x11():
            try:
                while not self._closed:
                    raw = await proc.stdout.readexactly(frame_bytes)
                    if latest["frame"] != raw:
                        latest["frame"] = raw
                        latest["seq"] += 1
                        changed.set()
                    if not first_frame.is_set():
                        first_frame.set()
            except (asyncio.IncompleteReadError, OSError, ValueError):
                pass
            finally:
                eof.set()
                first_frame.set()
                changed.set()

        pump_task = asyncio.create_task(pump_x11())
        self._tasks.add(pump_task)
        pump_task.add_done_callback(self._tasks.discard)

        session = self
        min_interval = 1.0 / fps
        idle_interval = 0.20

        class X11Track(VideoStreamTrack):
            kind = "video"

            def __init__(self):
                super().__init__()
                self._start = None
                self._last_emit = 0.0
                self._last_seq = -1
                self._blank = bytes([16] * (width * height) + [128] * (width * height // 2))

            async def recv(self):
                if session._closed or eof.is_set():
                    raise MediaStreamError
                loop = asyncio.get_running_loop()
                if self._start is None:
                    with suppress(TimeoutError):
                        await asyncio.wait_for(first_frame.wait(), timeout=1.0)
                    if session._closed or eof.is_set():
                        raise MediaStreamError
                    self._start = loop.time()
                else:
                    elapsed = loop.time() - self._last_emit
                    if latest["seq"] != self._last_seq:
                        if elapsed < min_interval:
                            await asyncio.sleep(min_interval - elapsed)
                    else:
                        wait_for = max(0.01, idle_interval - elapsed)
                        with suppress(TimeoutError):
                            await asyncio.wait_for(changed.wait(), timeout=wait_for)
                        elapsed2 = loop.time() - self._last_emit
                        if elapsed2 < min_interval:
                            await asyncio.sleep(min_interval - elapsed2)
                if session._closed or eof.is_set():
                    raise MediaStreamError
                changed.clear()
                self._last_seq = latest["seq"]
                raw = latest["frame"] or self._blank
                frame = VideoFrame(width=width, height=height, format="yuv420p")
                _write_yuv420p_frame(frame, raw, width, height)
                now_emit = loop.time()
                self._last_emit = now_emit
                frame.pts = max(0, int((now_emit - self._start) * 90000))
                frame.time_base = Fraction(1, 90000)
                return frame

        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.peer = peer

        @peer.on("datachannel")
        def on_datachannel(channel):
            @channel.on("message")
            def on_message(message):
                if session._closed or session.on_input is None:
                    return
                if isinstance(message, (bytes, bytearray)):
                    message = message.decode("utf-8", errors="replace")
                if not isinstance(message, str):
                    return
                with suppress(ValueError):
                    payload = json.loads(message)
                    if isinstance(payload, dict):
                        session._enqueue_input(payload)

        @peer.on("connectionstatechange")
        def on_connection_state():
            if session.on_state_change is not None:
                session.on_state_change(peer.connectionState)

        await peer.setRemoteDescription(RTCSessionDescription(sdp=offer_sdp, type="offer"))
        peer.addTrack(X11Track())
        _prefer_h264_codec(peer)
        answer = await peer.createAnswer()
        await peer.setLocalDescription(answer)
        return peer.localDescription.sdp

    async def close(self):
        self._closed = True
        for task in list(self._tasks):
            task.cancel()
        if self._tasks:
            await asyncio.gather(*self._tasks, return_exceptions=True)
        self._tasks.clear()
        if self.peer is not None:
            with suppress(Exception):
                await self.peer.close()
            self.peer = None
        if self._ffmpeg is not None:
            proc = self._ffmpeg
            self._ffmpeg = None
            with suppress(ProcessLookupError):
                proc.terminate()
            with suppress(Exception):
                await asyncio.wait_for(proc.wait(), timeout=2.0)
            if proc.returncode is None:
                with suppress(ProcessLookupError):
                    proc.kill()
                with suppress(Exception):
                    await proc.wait()


class MobileWebRTCSession(_SerializedInputMixin):
    """Streams MobileChrome CDP screencast frames over UDP WebRTC (H.264 up to 60fps)
    and receives low-latency touch/keyboard input on the `browser-input` DataChannel."""

    def __init__(self, width, height, *, fps=60, on_input=None, on_state_change=None,
                 input_queue_maxsize=MAX_INPUT_QUEUE):
        self.width = max(320, int(width) - (int(width) % 2))
        self.height = max(320, int(height) - (int(height) % 2))
        self.fps = max(15, min(60, int(fps)))
        self.on_input = on_input
        self.on_state_change = on_state_change
        self.peer = None
        self._closed = False
        self._tasks = set()
        self._pending_bytes = None
        self._last_frame = None
        self._frame_event = asyncio.Event()
        self._init_input_queue(input_queue_maxsize)

    def push_frame(self, encoded_bytes):
        """Accept the latest encoded JPEG/WebP/PNG bytes from CDP without queueing backlog."""
        if self._closed or not encoded_bytes:
            return
        self._pending_bytes = encoded_bytes
        self._frame_event.set()

    def resize(self, width, height):
        w = max(320, int(width) - (int(width) % 2))
        h = max(320, int(height) - (int(height) % 2))
        if (w, h) != (self.width, self.height):
            self.width, self.height = w, h
            self._last_frame = None

    def _decode_yuv(self, encoded_bytes):
        import av

        target_w, target_h = self.width, self.height
        target_aspect = target_w / max(1, target_h)
        with av.open(io.BytesIO(encoded_bytes)) as container:
            for raw in container.decode(video=0):
                if raw.width <= 0 or raw.height <= 0:
                    return None
                frame_aspect = raw.width / raw.height
                # Discard malformed transient CDP screencast frames (e.g. 786x335 right
                # after startScreencast) whose aspect deviates wildly from the viewport.
                if not (0.65 <= frame_aspect / target_aspect <= 1.55):
                    return None
                # Lock output dimensions to (self.width, self.height) so libx264 never
                # resets mid-stream or produces mismatched letterboxed frames.
                return raw.reformat(width=target_w, height=target_h, format="yuv420p")
        return None

    async def start(self, offer_sdp):
        from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription, VideoStreamTrack
        from aiortc.mediastreams import MediaStreamError
        from av import VideoFrame

        _configure_h264_encoder(max_fps=60)

        session = self
        min_interval = 1.0 / self.fps
        idle_interval = 0.25  # 4fps keepalive when static to keep VPS CPU near zero

        class CDPTrack(VideoStreamTrack):
            kind = "video"

            def __init__(self):
                super().__init__()
                self._start = None
                self._last_emit = 0.0

            async def recv(self):
                if session._closed:
                    raise MediaStreamError
                loop = asyncio.get_running_loop()
                now = loop.time()
                if self._start is None:
                    self._start = now
                else:
                    elapsed = now - self._last_emit
                    if session._pending_bytes is not None:
                        if elapsed < min_interval:
                            await asyncio.sleep(min_interval - elapsed)
                    else:
                        wait_for = max(0.01, idle_interval - elapsed)
                        with suppress(TimeoutError):
                            await asyncio.wait_for(session._frame_event.wait(), timeout=wait_for)
                        now2 = loop.time()
                        elapsed2 = now2 - self._last_emit
                        if elapsed2 < min_interval:
                            await asyncio.sleep(min_interval - elapsed2)
                if session._closed:
                    raise MediaStreamError

                session._frame_event.clear()
                raw_bytes = session._pending_bytes
                session._pending_bytes = None
                if raw_bytes is not None:
                    with suppress(Exception):
                        decoded = await asyncio.to_thread(session._decode_yuv, raw_bytes)
                        if decoded is not None:
                            session._last_frame = decoded

                frame = session._last_frame
                if frame is None:
                    w, h = session.width, session.height
                    frame = VideoFrame(width=w, height=h, format="yuv420p")
                    blank = bytes([16] * (w * h) + [128] * (w * h // 2))
                    _write_yuv420p_frame(frame, blank, w, h)
                    session._last_frame = frame

                now_emit = loop.time()
                self._last_emit = now_emit
                frame.pts = max(0, int((now_emit - self._start) * 90000))
                frame.time_base = Fraction(1, 90000)
                return frame

        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.peer = peer

        @peer.on("datachannel")
        def on_datachannel(channel):
            @channel.on("message")
            def on_message(message):
                if session._closed or session.on_input is None:
                    return
                if isinstance(message, (bytes, bytearray)):
                    message = message.decode("utf-8", errors="replace")
                if not isinstance(message, str):
                    return
                with suppress(ValueError):
                    payload = json.loads(message)
                    if isinstance(payload, dict):
                        session._enqueue_input(payload)

        @peer.on("connectionstatechange")
        def on_connection_state():
            if session.on_state_change is not None:
                session.on_state_change(peer.connectionState)

        await peer.setRemoteDescription(RTCSessionDescription(sdp=offer_sdp, type="offer"))
        peer.addTrack(CDPTrack())
        _prefer_h264_codec(peer)
        answer = await peer.createAnswer()
        await peer.setLocalDescription(answer)
        return peer.localDescription.sdp

    async def close(self):
        self._closed = True
        self._frame_event.set()
        for task in list(self._tasks):
            task.cancel()
        if self._tasks:
            await asyncio.gather(*self._tasks, return_exceptions=True)
        self._tasks.clear()
        if self.peer is not None:
            with suppress(Exception):
                await self.peer.close()
            self.peer = None


class X11MJPEGStream:
    """Fallback viewport streamer emitting crisp JPEG frames over SSH when WebRTC is unavailable."""

    SOI = b"\xff\xd8"
    EOI = b"\xff\xd9"

    def __init__(self, env, width, height, *, fps=FALLBACK_FPS, on_frame=None):
        self.env = dict(env)
        self.width = max(320, int(width) - (int(width) % 2))
        self.height = max(320, int(height) - (int(height) % 2))
        self.fps = max(5, min(24, int(fps)))
        self.on_frame = on_frame
        self._proc = None
        self._task = None
        self._closed = False

    async def start(self):
        display = self.env["DISPLAY"]
        self._proc = await asyncio.create_subprocess_exec(
            "ffmpeg",
            "-loglevel", "error",
            "-f", "x11grab",
            "-draw_mouse", "0",
            "-framerate", str(self.fps),
            "-video_size", f"{self.width}x{self.height}",
            "-i", f"{display}+0,0",
            "-c:v", "mjpeg",
            "-q:v", "4",
            "-f", "image2pipe",
            "-",
            env=self.env,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            start_new_session=True,
        )
        self._task = asyncio.create_task(self._pump())

    async def _pump(self):
        buf = bytearray()
        try:
            while not self._closed and self._proc and self._proc.stdout:
                chunk = await self._proc.stdout.read(65536)
                if not chunk:
                    break
                buf.extend(chunk)
                # Extract the latest complete JPEG frame, dropping older queued frames to avoid lag.
                last_frame = None
                while True:
                    start = buf.find(self.SOI)
                    if start < 0:
                        buf.clear()
                        break
                    if start > 0:
                        del buf[:start]
                    end = buf.find(self.EOI, 2)
                    if end < 0:
                        break
                    last_frame = bytes(buf[: end + 2])
                    del buf[: end + 2]
                if last_frame and self.on_frame is not None:
                    self.on_frame(base64.b64encode(last_frame).decode("ascii"), self.width, self.height)
        except (asyncio.CancelledError, OSError):
            pass

    async def close(self):
        self._closed = True
        if self._task is not None:
            self._task.cancel()
            with suppress(asyncio.CancelledError):
                await self._task
            self._task = None
        if self._proc is not None:
            proc = self._proc
            self._proc = None
            with suppress(ProcessLookupError):
                proc.terminate()
            with suppress(Exception):
                await asyncio.wait_for(proc.wait(), timeout=2.0)
            if proc.returncode is None:
                with suppress(ProcessLookupError):
                    proc.kill()
                with suppress(Exception):
                    await proc.wait()
