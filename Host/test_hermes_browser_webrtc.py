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


if __name__ == "__main__":
    unittest.main()
