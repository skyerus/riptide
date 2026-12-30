#!/usr/bin/env python3
"""Unit tests for Host/hermes_browser_webrtc.py and native browser screen helpers."""

import sys
import types
import unittest
from unittest.mock import patch

from hermes_browser_webrtc import (
    MobileWebRTCSession,
    StealthChromeController,
    X11InputController,
    _write_yuv420p_frame,
    mobile_framebuffer_size,
    sanitize_navigation_url,
)
from hermes_screen import BrowserWindow
from riptide_ui_mcp import build_card_payload


class BrowserWebRTCHelperTests(unittest.TestCase):
    def test_sanitize_navigation_url_handles_urls_domains_and_queries(self):
        self.assertEqual(sanitize_navigation_url("https://github.com/settings"), "https://github.com/settings")
        self.assertEqual(sanitize_navigation_url("github.com/pulls"), "https://github.com/pulls")
        self.assertEqual(sanitize_navigation_url("localhost:3000"), "http://localhost:3000")
        self.assertEqual(
            sanitize_navigation_url("weather in london"),
            "https://www.google.com/search?q=weather+in+london",
        )
        self.assertIsNone(sanitize_navigation_url("   "))
        self.assertIsNone(sanitize_navigation_url("https://evil.com/\nfoo"))

    def test_mobile_framebuffer_size_produces_even_portrait_dimensions(self):
        w, h = mobile_framebuffer_size(393, 740, minimum_width=512)
        self.assertEqual(w % 2, 0)
        self.assertEqual(h % 2, 0)
        self.assertGreaterEqual(w, 512)
        self.assertGreater(h, w)
        self.assertAlmostEqual(h / w, 740 / 393, delta=0.05)

    def test_mobile_framebuffer_size_aligns_non_multiple_minimum_width(self):
        w, h = mobile_framebuffer_size(393, 740, minimum_width=632)
        self.assertEqual(w % 32, 0)
        self.assertEqual(h % 2, 0)
        self.assertGreaterEqual(w, 632)

    def test_write_yuv420p_frame_handles_padded_plane_strides(self):
        class FakePlane:
            def __init__(self, line_size, rows):
                self.line_size = line_size
                self.rows = rows
                self.payload = None

            def update(self, buf):
                data = bytes(buf)
                if len(data) != self.line_size * self.rows:
                    raise ValueError(f"got {len(data)} bytes; need {self.line_size * self.rows} bytes")
                self.payload = data

        class FakeFrame:
            def __init__(self):
                self.planes = [FakePlane(640, 4), FakePlane(320, 2), FakePlane(320, 2)]

        raw = bytes([0xAA] * (632 * 4) + [0xBB] * (316 * 2) + [0xCC] * (316 * 2))
        frame = FakeFrame()
        _write_yuv420p_frame(frame, raw, 632, 4)
        self.assertEqual(frame.planes[0].payload[:632], bytes([0xAA] * 632))
        self.assertEqual(frame.planes[0].payload[632:640], bytes(8))
        self.assertEqual(frame.planes[0].payload[640:640 + 632], bytes([0xAA] * 632))
        self.assertEqual(frame.planes[1].payload[:316], bytes([0xBB] * 316))
        self.assertEqual(frame.planes[1].payload[316:320], bytes(4))
        self.assertEqual(frame.planes[2].payload[:316], bytes([0xCC] * 316))
        self.assertEqual(frame.planes[2].payload[316:320], bytes(4))

    def test_browser_window_enter_and_restore_mobile_fullscreen(self):
        window = BrowserWindow({}, "/tmp/none")
        window.env = {"DISPLAY": ":20", "XAUTHORITY": "/tmp/xauth"}
        with patch.object(window, "active_browser", return_value=(0x2A, 'WM_CLASS = "google-chrome"')), \
             patch.object(window, "set_state", return_value=True) as set_state:
            self.assertTrue(window.enter_mobile_fullscreen())
            set_state.assert_called_once_with(0x2A, ("_NET_WM_STATE_FULLSCREEN",), enable=True)
            self.assertEqual(window.window, 0x2A)
            window.restore()
            self.assertEqual(set_state.call_count, 2)
            self.assertEqual(set_state.call_args.args, (0x2A, ("_NET_WM_STATE_FULLSCREEN",)))
            self.assertEqual(set_state.call_args.kwargs, {"enable": False})
            self.assertIsNone(window.window)

    def test_stealth_controller_parses_cua_browser_state_and_focused_input(self):
        controller = StealthChromeController({"DISPLAY": ":20", "XAUTHORITY": "/tmp/xauth"}, None)

        class FakeCua:
            def call_tool(self, name, args, env=None):
                return {
                    "content": [{
                        "type": "text",
                        "text": (
                            '{"url": "https://accounts.google.com/signin", "title": "Sign in - Google Accounts", '
                            '"can_go_back": true, "can_go_forward": false, '
                            '"tabs": [{"tab_id": "t1", "title": "Sign in", "url": "https://accounts.google.com/signin", "active": true}, '
                            '{"tab_id": "t2", "title": "GitHub", "url": "https://github.com", "active": false}], '
                            '"focused_element": {"tag": "input", "type": "password", "placeholder": "Enter your password"}}'
                        ),
                    }]
                }

        controller._cua = FakeCua()
        controller._cua_checked = True
        state = controller.query_page_state()
        self.assertEqual(state["url"], "https://accounts.google.com/signin")
        self.assertEqual(state["title"], "Sign in - Google Accounts")
        self.assertEqual(len(state["tabs"]), 2)
        self.assertEqual(state["focused_input"]["kind"], "password")
        self.assertEqual(state["focused_input"]["label"], "Enter your password")

    def test_stealth_controller_reads_readonly_devtools_http_tabs_and_navigates_active_tab(self):
        controller = StealthChromeController({"DISPLAY": ":20", "XAUTHORITY": "/tmp/xauth"}, None)
        pages = [
            {"id": "AABBCCDD1122", "title": "Astrid & Miyu", "url": "https://account.astridandmiyu.com/login"},
            {"id": "EEFF00112233", "title": "Sign in with Shop", "url": "https://shop.app/accounts/login"},
        ]
        with patch.object(controller, "_fetch_devtools_tabs", return_value=pages):
            state = controller.query_page_state()
        self.assertEqual(state["url"], "https://account.astridandmiyu.com/login")
        self.assertEqual(state["title"], "Astrid & Miyu")
        self.assertEqual(len(state["tabs"]), 2)
        self.assertTrue(state["tabs"][0]["active"])
        self.assertFalse(state["tabs"][1]["active"])

        with patch.object(controller, "_devtools_get", return_value=b"Target activated") as get:
            self.assertTrue(controller.switch_tab(tab_id="EEFF00112233", index=1))
            get.assert_called_once_with("/json/activate/EEFF00112233")

        with patch.object(controller, "_devtools_get", return_value=b"Target is closing") as get:
            self.assertTrue(controller.close_tab(tab_id="EEFF00112233", index=1))
            get.assert_called_once_with("/json/close/EEFF00112233")

        with patch.object(controller.x11, "press_key") as press_key, \
             patch.object(controller.x11, "type_text") as type_text:
            ok, url = controller.navigate("shop.app/accounts/login")
        self.assertTrue(ok)
        self.assertEqual(url, "https://shop.app/accounts/login")
        press_key.assert_any_call("l", modifiers=("Control_L",))
        type_text.assert_called_once_with("https://shop.app/accounts/login")
        press_key.assert_any_call("Return")

    def test_x11_scroll_accumulates_fractional_deltas_smoothly(self):
        x11 = X11InputController({"DISPLAY": ":20", "XAUTHORITY": "/tmp/xauth"})
        dispatched = []
        with patch.object(x11, "_pixel_coords", return_value=(200, 400)), \
             patch.object(x11, "_with_display", side_effect=lambda fn: dispatched.append(fn) or True):
            # Two small 15px pans sum to 30px (>= 28px step) -> emits on the second event with 2px remainder.
            self.assertTrue(x11.scroll(0.5, 0.5, 0.0, 15.0))
            self.assertEqual(len(dispatched), 0)
            self.assertTrue(x11.scroll(0.5, 0.5, 0.0, 15.0))
            self.assertEqual(len(dispatched), 1)
            self.assertAlmostEqual(x11._scroll_rem_y, 2.0, places=3)

    def test_mobile_webrtc_decode_yuv_rejects_malformed_aspect_and_locks_size(self):
        session = MobileWebRTCSession(786, 1480)
        reformatted = []

        class FakeFrame:
            def __init__(self, width, height):
                self.width = width
                self.height = height

            def reformat(self, *, width, height, format):
                reformatted.append((width, height, format))
                return (width, height, format)

        class FakeContainer:
            def __init__(self, frame):
                self._frame = frame

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def decode(self, video=0):
                return [self._frame]

        fake_av = types.SimpleNamespace()
        # Transient squished frame (786x335 vs 786x1480 viewport) must be discarded.
        fake_av.open = lambda buf: FakeContainer(FakeFrame(786, 335))
        with patch.dict(sys.modules, {"av": fake_av}):
            self.assertIsNone(session._decode_yuv(b"fake"))
        self.assertEqual(reformatted, [])

        # Valid portrait frame is locked to exact (786, 1480) yuv420p dimensions.
        fake_av.open = lambda buf: FakeContainer(FakeFrame(786, 1478))
        with patch.dict(sys.modules, {"av": fake_av}):
            out = session._decode_yuv(b"fake")
        self.assertEqual(out, (786, 1480, "yuv420p"))

    def test_riptide_ui_mcp_builds_browser_action_card(self):
        result = build_card_payload({
            "kind": "browser",
            "title": "Sign in to GitHub",
            "subtitle": "Complete 2FA so Hermes can continue",
            "url": "https://github.com/login",
        })
        self.assertIn("```action-card", result["card_block"])
        self.assertIn('"kind": "browser"', result["card_block"])
        self.assertIn('"url": "https://github.com/login"', result["card_block"])
        self.assertIn('"id": "open_browser"', result["card_block"])

    def test_h1_012_webrtc_input_queue_serializes_events_in_order_and_bounds_backlog(self):
        import asyncio
        from hermes_browser_webrtc import X11WebRTCSession

        async def scenario():
            order = []
            in_flight = 0
            max_in_flight = 0

            async def on_input(payload):
                nonlocal in_flight, max_in_flight
                in_flight += 1
                max_in_flight = max(max_in_flight, in_flight)
                try:
                    # Earlier events sleep LONGER than later events; unserialized create_task would reorder them.
                    await asyncio.sleep(0.02 if payload["seq"] == 0 else 0.002)
                    order.append(payload["seq"])
                finally:
                    in_flight -= 1

            session = X11WebRTCSession({"DISPLAY": ":20"}, 520, 960, on_input=on_input, input_queue_maxsize=4)
            try:
                for idx in range(4):
                    self.assertTrue(session._enqueue_input({"command": "scroll", "seq": idx}))
                # Overflowing bounded queue with a coalescable pointer_move drops the move without blocking
                self.assertFalse(session._enqueue_input({"command": "pointer_move", "seq": 99}))
                await asyncio.wait_for(session._input_queue.join(), timeout=3.0)
                self.assertEqual(order, [0, 1, 2, 3])
                self.assertEqual(max_in_flight, 1)
            finally:
                await session.close()

        asyncio.run(scenario())

    def test_h1_013_x11_controller_caches_geometry_reuses_display_and_avoids_os_environ_race(self):
        import os
        import struct
        import tempfile
        from pathlib import Path
        import hermes_browser_webrtc as webrtc

        def _pack_xauth_record(display_num: str, name: bytes, cookie: bytes) -> bytes:
            def _field(b: bytes) -> bytes:
                return struct.pack(">H", len(b)) + b

            return struct.pack(">H", 256) + _field(b"host") + _field(display_num.encode()) + _field(name) + _field(cookie)

        with tempfile.TemporaryDirectory() as tmp:
            xauth = Path(tmp) / "Xauthority"
            xauth.write_bytes(_pack_xauth_record("20", b"MIT-MAGIC-COOKIE-1", b"\x11" * 16))

            class _FakeX11:
                def __init__(self):
                    self.open_calls = 0
                    self.close_calls = 0
                    self.auth_calls = []
                    self.width_calls = 0

                def XSetAuthorization(self, name, nlen, data, dlen):
                    self.auth_calls.append((name, nlen, data, dlen))

                def XOpenDisplay(self, disp):
                    self.open_calls += 1
                    return 0xCAFE

                def XCloseDisplay(self, disp):
                    self.close_calls += 1

                def XFlush(self, disp):
                    pass

                def XSync(self, disp, discard):
                    pass

                def XDefaultScreen(self, disp):
                    return 0

                def XDisplayWidth(self, disp, screen):
                    self.width_calls += 1
                    return 640

                def XDisplayHeight(self, disp, screen):
                    return 1200

            class _FakeXtst:
                def __init__(self):
                    self.moves = []
                    self.buttons = []

                def XTestFakeMotionEvent(self, disp, screen, x, y, delay):
                    self.moves.append((x, y))

                def XTestFakeButtonEvent(self, disp, btn, is_press, delay):
                    self.buttons.append((btn, is_press))

            fake_x11 = _FakeX11()
            fake_xtst = _FakeXtst()
            ctrl = X11InputController({"DISPLAY": ":20", "XAUTHORITY": str(xauth)}, geometry_ttl=60.0)
            ctrl._loaded = True
            ctrl._x11 = fake_x11
            ctrl._xtst = fake_xtst

            original_env_xauth = os.environ.get("XAUTHORITY")
            with patch.object(webrtc, "root_geometry", side_effect=AssertionError("xwininfo fork must not be called")):
                for i in range(20):
                    self.assertTrue(ctrl.pointer_move(0.5, 0.5))
                    # Process-global os.environ["XAUTHORITY"] must stay untouched
                    self.assertEqual(os.environ.get("XAUTHORITY"), original_env_xauth)

            self.assertEqual(fake_x11.open_calls, 1, "Persistent Display* must be opened once and reused")
            self.assertEqual(fake_x11.close_calls, 0, "Persistent Display* must stay open across events")
            self.assertEqual(fake_x11.width_calls, 1, "Root geometry must be cached across events")
            self.assertEqual(len(fake_x11.auth_calls), 1, "Xauthority cookie passed explicitly via XSetAuthorization")
            self.assertEqual(len(fake_xtst.moves), 20)
            self.assertEqual(fake_xtst.moves[0], (320, 600))

            ctrl.close()
            self.assertEqual(fake_x11.close_calls, 1)


if __name__ == "__main__":
    unittest.main()
