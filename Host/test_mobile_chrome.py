"""Regression tests for the phone's shared Chrome session."""

import asyncio
import base64
import contextlib
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import AsyncMock, Mock, patch

from hermes_screen import BrowserWindow, Display, ScreenError
from mobile_chrome import ChromeError, FrameDeltaEncoder, Image, MobileChrome, debug_endpoint, viewport_size


class MobileChromeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.profile = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.port = self.profile / "DevToolsActivePort"
        self.emit = Mock()
        self.chrome = MobileChrome(self.emit)
        self.chrome.target = "tab"
        self.chrome.viewport = (390, 700)

    def test_profile_cannot_redirect_chrome_connection(self):
        self.port.write_text("8123\n/devtools/browser/0a-1b")
        self.assertEqual(debug_endpoint(self.profile), "ws://127.0.0.1:8123/devtools/browser/0a-1b")
        for invalid in ("8123\n@other-host:9000", "99999\n/devtools/browser/01", "80\n/devtools/page/0"):
            self.port.write_text(invalid)
            with self.assertRaises(ChromeError):
                debug_endpoint(self.profile)

    async def test_touch_tracks_two_fingers_and_never_targets_a_stale_tab(self):
        self.chrome.page = AsyncMock()
        points = [{"id": 0, "x": 0.2, "y": 0.6}, {"id": 1, "x": 0.8, "y": 0.2}]
        touch = dict(command="touch", phase="touchStart", tab_id="tab", points=points)
        await self.chrome.handle(dict(touch, tab_id="other"))
        await self.chrome.handle(dict(touch, phase="touchMove"))
        await self.chrome.handle(dict(touch, points=[dict(points[0], x=-1)]))
        self.chrome.page.assert_not_awaited()
        await self.chrome.handle(touch)
        method, params = self.chrome.page.await_args.args
        self.assertEqual(method, "Input.dispatchTouchEvent")
        self.assertEqual(params["touchPoints"], [
            {"id": 0, "x": 78, "y": 420, "radiusX": 10, "radiusY": 10, "force": 1.0},
            {"id": 1, "x": 312, "y": 140, "radiusX": 10, "radiusY": 10, "force": 1.0},
        ])
        await self.chrome.handle(dict(touch, phase="touchCancel", points=[], elapsed=0.1))
        self.assertFalse(self.chrome.touching)
        self.assertAlmostEqual(self.chrome.page.await_args.args[1]["timestamp"] - params["timestamp"], 0.1, places=5)

    async def test_only_the_same_focused_input_receives_typing(self):
        self.chrome.focus = AsyncMock(return_value={"kind": "password", "token": "second"})
        self.chrome.page = AsyncMock()
        command = dict(command="type_text", sensitive=True, text="fixture", focus_token="first")
        await self.chrome.handle(command)
        await self.chrome.handle(dict(command, command="press_key", key="BackSpace"))
        await self.chrome.handle(dict(command, command="Runtime.evaluate"))
        self.chrome.page.assert_not_awaited()
        await self.chrome.handle(dict(command, focus_token="second"))
        self.chrome.page.assert_awaited_once_with("Input.insertText", {"text": "fixture"})
        self.chrome.focus.return_value = {"kind": "email", "token": "second"}
        await self.chrome.handle(dict(command, focus_token="second"))
        self.assertEqual(self.chrome.page.await_count, 1)

    async def test_only_explicit_answers_resolve_the_current_site_dialog(self):
        self.chrome.dialog = "current"
        self.chrome.page = AsyncMock()
        await self.chrome.handle(dict(command="dialog_reply", dialog_id="old", accept=True))
        await self.chrome.handle(dict(command="dialog_reply", dialog_id="current", accept="false"))
        await self.chrome.handle(dict(command="type_text", text="fixture"))
        self.chrome.page.assert_not_awaited()
        await self.chrome.handle(dict(command="dialog_reply", dialog_id="current", accept=False))
        self.chrome.page.assert_awaited_once_with("Page.handleJavaScriptDialog", {"accept": False})

    async def test_frame_ack_discards_stale_paints_instead_of_replaying_a_backlog(self):
        self.chrome.streaming = True
        for n in range(20):
            self.chrome.latest = f"paint-{n}"
            self.chrome.flush_frame()
        self.assertEqual(self.emit.call_count, 3)
        await self.chrome.handle(dict(command="frame_ack", frame_id=1))
        self.emit.assert_called_with("viewport_frame", data="paint-19", frame_id=4, tab_id="tab")
        await self.chrome.handle(dict(command="frame_ack", frame_id=1))
        self.assertEqual(self.emit.call_count, 4)

    async def test_stable_id_close_never_closes_the_wrong_or_only_tab(self):
        self.chrome.tabs = {"tab": {}, "other": {}}
        self.chrome._targets = AsyncMock()
        self.chrome.call = AsyncMock()
        await self.chrome.handle(dict(command="close_tab", tab_id="gone", index=0))
        self.chrome.call.assert_not_awaited()
        await self.chrome.handle(dict(command="close_tab", tab_id="other", index=0))
        self.chrome.call.assert_awaited_once_with("Target.closeTarget", {"targetId": "other"})
        del self.chrome.tabs["other"]
        await self.chrome.handle(dict(command="close_tab", tab_id="tab"))
        self.assertEqual(self.chrome.call.await_count, 1)

    async def test_touch_capability_uses_paired_window_without_replaying_card_or_resizing_desktop(self):
        display = Display(None, None, self.profile)
        display.viewer = "phone"
        display._owns_lease = True
        display.browser = Mock(state=self.profile / "bot-desktop", env={"DISPLAY": ":20"})
        display.browser.active_browser.return_value = (42, "Chrome")
        display.browser.is_dialog.return_value = False
        display.browser.process_id.return_value = 123
        display.call = AsyncMock()
        display.owns = Mock(return_value=True)
        vp = {"width": 393, "height": 720}
        with patch("hermes_screen.MobileChrome") as cls, patch("hermes_screen.report") as emit:
            cls.return_value.open = AsyncMock(return_value={"title": "Same tab"})
            self.assertTrue(await display.open_mobile(vp))
            cls.return_value.open.assert_awaited_once_with(self.profile / "bot-desktop/browser-profile", 123, vp)
            emit.assert_called_once_with("opened", mode="touch_v1", held=True, in_use=True, page={"title": "Same tab"})
            self.assertIsNone(display._original_size)
            cls.return_value.flush_frame.assert_called_once()
            cls.return_value.close = AsyncMock()
            await display.cleanup_native()
            self.assertIsNone(display.mobile)
            cls.return_value.close.assert_awaited_once()

    async def test_unavailable_mobile_attachment_keeps_the_existing_desktop_route(self):
        display = Display(None, None, self.profile)
        display.browser = Mock(state=self.profile / "bot-desktop")
        display.browser.active_browser.return_value = (42, "Chrome")
        display.browser.is_dialog.return_value = False
        display.browser.process_id.return_value = 123
        self.assertFalse(await display.open_mobile({"width": 390, "height": 700}))
        self.assertIsNone(display.mobile)

    async def test_lease_loss_stops_input_before_it_reaches_chrome(self):
        display = Display(None, None, self.profile)
        display.mobile = AsyncMock()
        display._owns_lease = True
        display.viewer = "phone"
        display.last_lease_check = time.monotonic()
        display.call = AsyncMock(return_value={"lease": {"holder": "agent"}})
        reader = asyncio.StreamReader()
        reader.feed_data(b'{"command":"type_text","text":"fixture"}\n')
        reader.feed_eof()
        with self.assertRaises(ScreenError):
            await display.input(reader)
        display.mobile.handle.assert_not_awaited()

    async def test_late_frames_and_focus_changes_are_silent_during_handback(self):
        display = Display(None, None, self.profile)
        display.viewer = "phone"
        display._owns_lease = True
        display.mobile = self.chrome
        self.chrome.streaming = True

        async def release(method, **params):
            self.chrome.latest = "late frame"
            self.chrome.flush_frame()
            self.chrome.emit("page_state", page={})
            return {"lease": {"holder": "agent"}}

        display.call = release
        await display.release_lease()
        self.emit.assert_not_called()

    async def test_viewport_tracks_keyboard_and_orientation(self):
        self.assertEqual(viewport_size({"width": 844, "height": 217}), (844, 217))
        self.chrome.page = AsyncMock()
        self.chrome.focus = AsyncMock(return_value=None)
        await self.chrome.handle(dict(command="resize", viewport={"width": 390, "height": 346}))
        method, params = self.chrome.page.await_args.args
        self.assertEqual(method, "Emulation.setDeviceMetricsOverride")
        self.assertEqual(params["height"], 346)
        self.assertTrue(params["mobile"])

    async def test_touch_move_stream_does_not_block_on_per_sample_gateway_lease_rpcs(self):
        display = Display(None, None, self.profile)
        display.mobile = AsyncMock()
        display._owns_lease = True
        display.viewer = "phone"
        display.call = AsyncMock(return_value={"lease": {"holder": "human"}})
        display.owns = Mock(return_value=True)
        reader = asyncio.StreamReader()
        reader.feed_data(b'{"command":"touch","tab_id":"tab","phase":"touchStart","points":[{"id":0,"x":0.5,"y":0.7}]}\n')
        for i in range(1, 30):
            reader.feed_data(
                f'{{"command":"touch","tab_id":"tab","phase":"touchMove","points":[{{"id":0,"x":0.5,"y":{0.7 - i * 0.01:.3f}}}]}}\n'.encode()
            )
        reader.feed_data(b'{"command":"touch","tab_id":"tab","phase":"touchEnd","points":[]}\n')
        reader.feed_eof()
        await display.input(reader)
        # Check both ends of a short gesture, without blocking each move.
        self.assertEqual(display.call.await_count, 2)
        self.assertEqual(display.mobile.handle.await_count, 31)

    async def test_delayed_focus_event_cannot_authorize_input_to_another_field(self):
        self.chrome._observer_installed = True
        self.chrome._cached_focus = {"token": "old", "kind": "email"}
        self.chrome.focus = AsyncMock(return_value={"token": "new", "kind": "email"})
        self.chrome.page = AsyncMock()
        await self.chrome.handle(dict(command="type_text", text="test", focus_token="old"))
        self.chrome.page.assert_not_awaited()

    async def test_host_cache_matches_the_six_most_recently_drawn_iphone_tabs(self):
        self.chrome.streaming = True
        for tid in "abcdefag":
            self.chrome.target = tid
            self.chrome._encoder()
            self.chrome.latest = {"data": "frame"}
            self.chrome.flush_frame()
            await self.chrome.handle(dict(command="frame_ack", frame_id=self.chrome.frame_id))
        self.assertEqual(list(self.chrome._client_cached_tabs), list("cdefag"))
        self.assertNotIn("b", self.chrome._encoders)

    def test_no_webp_support_uses_original_stream(self):
        with patch("mobile_chrome.Image", None):
            chrome = MobileChrome(self.emit, delta=True)
            self.assertFalse(chrome.delta)

    def test_pid_extracted_directly_from_browser_details_without_extra_xprop(self):
        details = 'WM_CLASS(STRING) = "google-chrome", "Google-chrome"\n_NET_WM_PID(CARDINAL) = 4242\n'
        self.assertEqual(BrowserWindow.pid_from_details(details), 4242)
        self.assertIsNone(BrowserWindow.pid_from_details('WM_CLASS(STRING) = "chrome"'))

    async def test_press_key_repeat_count_batches_multiple_deletions(self):
        self.chrome.focus = AsyncMock(return_value={"kind": "text", "token": "tok"})
        self.chrome.page = AsyncMock()
        await self.chrome.handle(dict(command="press_key", key="BackSpace", count=4, focus_token="tok"))
        self.assertEqual(self.chrome.page.await_count, 8)  # 4 keyDown + 4 keyUp

    @unittest.skipUnless(Image is not None, "Pillow required for delta encoder tests")
    def test_delta_encoder_detects_scroll_sticky_header_and_skips_caret_sharpen(self):
        import io
        from PIL import ImageDraw

        def to_png_b64(img):
            buf = io.BytesIO()
            img.save(buf, format="PNG")
            return base64.b64encode(buf.getvalue()).decode("ascii")

        w, h = 200, 320
        base = Image.new("RGB", (w, h), (250, 249, 246))
        draw = ImageDraw.Draw(base)
        # Sticky header [0..40)
        draw.rectangle((0, 0, w, 40), fill=(30, 50, 70))
        # Scrollable distinct horizontal bars [40..320)
        for y in range(44, h, 16):
            draw.rectangle((20, y, w - 20, y + 6), fill=((y * 3) % 200, (y * 7) % 200, (y * 11) % 200))

        enc = FrameDeltaEncoder()
        # Initial keyframe
        kf = enc.encode_screencast(to_png_b64(base))
        self.assertIn("data", kf)
        # Identical frame -> None (0 bytes!)
        self.assertIsNone(enc.encode_screencast(to_png_b64(base)))

        # Tiny 2x20 caret blink -> tiny single patch, needs_sharpen() stays False!
        enc.unsharp_bbox = None
        enc.unsharp_area = 0
        blink = base.copy()
        ImageDraw.Draw(blink).rectangle((50, 60, 52, 80), fill=(0, 0, 0))
        caret_frame = enc.encode_screencast(to_png_b64(blink))
        self.assertIsNotNone(caret_frame)
        self.assertIn("patches", caret_frame)
        self.assertEqual(len(caret_frame["patches"]), 1)
        self.assertFalse(enc.needs_sharpen())

        # Scroll content up by 24px while keeping sticky header [0..40) pinned!
        scrolled = blink.copy()
        scrolled.paste(blink.crop((0, 64, w, h)), (0, 40))
        ImageDraw.Draw(scrolled).rectangle((0, h - 24, w, h), fill=(220, 120, 40))
        scroll_frame = enc.encode_screencast(to_png_b64(scrolled))
        self.assertEqual(scroll_frame.get("scroll_dy"), 24)
        self.assertEqual(scroll_frame.get("scroll_top"), 40)
        self.assertIn("patches", scroll_frame)
        # Patch covers only the bottom newly exposed strip, not the whole viewport.
        total_patch_px = sum(p["w"] * p["h"] for p in scroll_frame["patches"])
        self.assertLess(total_patch_px, w * 40)

    @unittest.skipUnless(os.environ.get("RIPTIDE_TEST_CHROME"), "Set RIPTIDE_TEST_CHROME to a Chrome for Testing executable")
    async def test_real_chrome_restores_the_same_tab_after_detach(self):
        fixture = self.profile / "index.html"
        fixture.write_text('<meta name=viewport content="width=device-width,initial-scale=1">'
                           '<body style="margin:0;height:2500px"><input style="width:300px;height:60px">'
                           '<input type=password style="width:300px;height:60px">')
        proc = await asyncio.create_subprocess_exec(
            os.environ["RIPTIDE_TEST_CHROME"], "--headless", "--no-first-run", "--no-default-browser-check",
            f"--user-data-dir={self.profile}", "--remote-debugging-port=0", fixture.as_uri(),
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        chrome = self.chrome

        async def evaluate(script):
            result = await chrome.page("Runtime.evaluate", {"expression": script, "returnByValue": True})
            return result["result"]["value"]

        async def touch(phase, *points):
            await chrome.handle(dict(command="touch", tab_id=chrome.target, phase=phase,
                                     points=[dict(id=i, x=x, y=y) for i, (x, y) in enumerate(points)]))
            await asyncio.sleep(0.03)

        async def attach(pid):
            async with asyncio.timeout(12):
                while not self.port.is_file():
                    await asyncio.sleep(0.1)
            return await chrome.open(self.profile, pid, {"width": 390, "height": 700})

        try:
            with self.assertRaises(ChromeError):
                await attach(proc.pid + 1)
            await chrome.close()
            chrome = MobileChrome(self.emit)
            await attach(proc.pid)
            target = chrome.target
            self.assertEqual(await evaluate("[innerWidth,innerHeight,navigator.maxTouchPoints]"), [390, 700, 5])
            await touch("touchStart", (0.35, 0.04))
            await touch("touchEnd")
            field = await chrome.focus()
            await chrome.handle(dict(command="type_text", text="Tide🌊", focus_token=field["token"]))
            await chrome.handle(dict(command="press_key", key="Tab", focus_token=field["token"]))
            password = await chrome.focus()
            self.assertEqual(password["kind"], "password")
            await chrome.handle(dict(command="type_text", text="fixture", sensitive=True, focus_token=password["token"]))
            self.assertNotIn("fixture", str(await chrome.page_state()))
            await evaluate("document.activeElement.type = 'text'")
            revealed = await chrome.focus()
            self.assertNotEqual(revealed["token"], password["token"])
            await chrome.handle(dict(command="blur", focus_token=revealed["token"]))
            await touch("touchStart", (0.4, 0.5), (0.6, 0.5))
            for d in (0.12, 0.16, 0.21, 0.26, 0.32):
                await touch("touchMove", (0.5 - d, 0.5), (0.5 + d, 0.5))
            await touch("touchEnd")
            self.assertGreater(await evaluate("visualViewport.scale"), 1.1)
            await chrome.close()
            chrome = MobileChrome(self.emit)
            await attach(proc.pid)
            self.assertEqual(chrome.target, target)
            self.assertEqual(await evaluate("document.querySelector('input').value"), "Tide🌊")
            self.assertTrue(base64.b64decode(chrome.latest).startswith(b"\xff\xd8"))
        finally:
            await chrome.close()
            with contextlib.suppress(ProcessLookupError):
                proc.terminate()
            await proc.wait()
            await asyncio.sleep(0.15)

    @unittest.skipUnless(os.environ.get("RIPTIDE_TEST_CHROME"), "Set RIPTIDE_TEST_CHROME to a Chrome for Testing executable")
    @unittest.skipUnless(Image is not None, "Pillow with WebP required")
    async def test_real_chrome_delta_mode_preserves_isolation_and_caches_tabs(self):
        fixture = self.profile / "delta.html"
        fixture.write_text(
            '<meta name=viewport content="width=device-width,initial-scale=1">'
            '<title>Initial Title</title>'
            '<body style="margin:0;height:2400px;background:#faf9f6">'
            '<input id=q style="width:300px;height:50px">'
            '<script>document.getElementById("q").oninput=e=>{document.title="Typed "+e.target.value.length};</script>'
        )
        proc = await asyncio.create_subprocess_exec(
            os.environ["RIPTIDE_TEST_CHROME"], "--headless", "--no-first-run", "--no-default-browser-check",
            f"--user-data-dir={self.profile}", "--remote-debugging-port=0", fixture.as_uri(),
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        emitted = []
        chrome = MobileChrome(lambda ev, **f: emitted.append((ev, f)), delta=True)
        try:
            async with asyncio.timeout(12):
                while not self.port.is_file():
                    await asyncio.sleep(0.05)
            await chrome.open(self.profile, proc.pid, {"width": 390, "height": 700})
            chrome.streaming = True
            chrome.flush_frame()
            # Main world must never see the isolated-world focus binding!
            leak = (await chrome.page("Runtime.evaluate", {
                "expression": "typeof window.__riptideFocus", "returnByValue": True,
            }))["result"]["value"]
            self.assertEqual(leak, "undefined")
            # Initial frame in delta mode is WebP (RIFF....WEBP)
            first_frame = next(f for ev, f in emitted if ev == "viewport_frame")
            self.assertTrue(base64.b64decode(first_frame["data"]).startswith(b"RIFF"))
            await chrome.handle(dict(command="frame_ack", frame_id=first_frame["frame_id"]))
            # Open a new tab and switch back -> warm cached tab emits cached=True!
            orig_tab = chrome.target
            await chrome.handle(dict(command="new_tab"))
            self.assertNotEqual(chrome.target, orig_tab)
            for ev, f in list(emitted):
                if ev == "viewport_frame":
                    await chrome.handle(dict(command="frame_ack", frame_id=f["frame_id"]))
            emitted.clear()
            await chrome.handle(dict(command="switch_tab", tab_id=orig_tab))
            cached_frames = [f for ev, f in emitted if ev == "viewport_frame" and f.get("cached")]
            self.assertEqual(len(cached_frames), 1)
            self.assertEqual(cached_frames[0]["tab_id"], orig_tab)

            # Once the original canvas has fallen out of the phone's cache,
            # a tab switch needs a complete frame even if the page is static.
            for _ in range(7):
                for fid in list(chrome.in_flight):
                    await chrome.handle(dict(command="frame_ack", frame_id=fid))
                await chrome.handle(dict(command="new_tab"))
                self.assertLessEqual(len(chrome._sessions), 6)
            self.assertNotIn(orig_tab, chrome._client_cached_tabs)
            for fid in list(chrome.in_flight):
                await chrome.handle(dict(command="frame_ack", frame_id=fid))
            emitted.clear()
            await chrome.handle(dict(command="switch_tab", tab_id=orig_tab))
            restored = next(f for ev, f in emitted if ev == "viewport_frame" and f["tab_id"] == orig_tab)
            self.assertIn("data", restored)
            self.assertEqual((await chrome.page_state())["title"], "Initial Title")
        finally:
            await chrome.close()
            with contextlib.suppress(ProcessLookupError):
                proc.terminate()
            await proc.wait()
            await asyncio.sleep(0.15)

    async def test_attach_and_detach_webrtc_switches_screencast_to_jpeg_sink(self):
        emitted = []
        sink_frames = []
        chrome = MobileChrome(lambda ev, **f: emitted.append((ev, f)), delta=True)
        chrome.session = "sess-1"
        chrome.target = "tab-1"
        chrome.viewport = (393, 740)
        chrome.streaming = True
        chrome._observer_installed = True
        calls = []

        async def fake_page(method, params=None):
            calls.append((method, params or {}))
            if method == "Page.captureScreenshot":
                return {"data": base64.b64encode(b"FAKEJPEG").decode("ascii")}
            return {}

        chrome.page = fake_page
        await chrome.attach_webrtc(sink_frames.append)
        self.assertTrue(chrome.webrtc_active)
        self.assertEqual(sink_frames, [b"FAKEJPEG"])
        start_call = [p for m, p in calls if m == "Page.startScreencast"][-1]
        self.assertEqual(start_call["format"], "jpeg")
        self.assertEqual(start_call["maxWidth"] % 2, 0)
        self.assertEqual(start_call["maxHeight"] % 2, 0)

        calls.clear()
        await chrome.detach_webrtc()
        self.assertFalse(chrome.webrtc_active)
        self.assertIsNone(chrome.webrtc_sink)
        restarted = [p for m, p in calls if m == "Page.startScreencast"][-1]
        self.assertEqual(restarted["format"], "png" if Image is not None else "jpeg")

    async def test_webrtc_navigation_and_resize_rearms_screencast_and_emits_crisp_still(self):
        emitted = []
        sink_frames = []
        resizes = []
        chrome = MobileChrome(lambda ev, **f: emitted.append((ev, f)), delta=True)
        chrome.session = "sess-1"
        chrome.target = "tab-1"
        chrome.viewport = (393, 740)
        chrome.streaming = True
        chrome._observer_installed = True
        calls = []

        async def fake_page(method, params=None):
            calls.append((method, params or {}))
            if method == "Page.captureScreenshot":
                fmt = (params or {}).get("format", "webp")
                payload = b"FAKEWEBP" if fmt == "webp" else b"FAKEJPEG"
                return {"data": base64.b64encode(payload).decode("ascii")}
            return {}

        chrome.page = fake_page
        await chrome.attach_webrtc(sink_frames.append, on_resize=lambda w, h: resizes.append((w, h)))
        self.assertEqual(sink_frames, [b"FAKEJPEG"])

        # Resize in WebRTC mode updates MobileWebRTCSession dimensions, re-arms screencast,
        # and emits a crisp 2x WebP still over SSH so iOS swaps cleanly without stacking.
        calls.clear()
        emitted.clear()
        sink_frames.clear()
        await chrome.handle({"command": "resize", "viewport": {"width": 414, "height": 760}})
        self.assertEqual(resizes, [(828, 1520)])
        self.assertEqual(sink_frames, [b"FAKEWEBP"])
        still_events = [f for ev, f in emitted if ev == "viewport_frame"]
        self.assertEqual(len(still_events), 1)
        self.assertEqual(base64.b64decode(still_events[0]["data"]), b"FAKEWEBP")
        self.assertIn("Page.stopScreencast", [m for m, _ in calls])
        self.assertIn("Page.startScreencast", [m for m, _ in calls])

        # Navigating (e.g. chrome://newtab -> google.com/search?q=gmail) schedules a
        # screencast re-arm + crisp 2x WebP still so cross-process swaps never freeze.
        calls.clear()
        emitted.clear()
        sink_frames.clear()
        chrome._webrtc_motion_sent = True
        await chrome.handle({"command": "navigate", "url": "gmail"})
        nav_call = [p for m, p in calls if m == "Page.navigate"][-1]
        self.assertEqual(nav_call["url"], "https://www.google.com/search?q=gmail")
        self.assertIsNotNone(chrome._nav_refresh_task)
        await chrome._nav_refresh_task
        self.assertFalse(chrome._webrtc_motion_sent)
        self.assertEqual(sink_frames, [b"FAKEWEBP"])
        self.assertEqual(len([f for ev, f in emitted if ev == "viewport_frame"]), 1)
        self.assertIn("Page.stopScreencast", [m for m, _ in calls])
        self.assertIn("Page.startScreencast", [m for m, _ in calls])

    async def test_delta_mode_uses_1x_screencast_and_rearms_after_stalled_navigation(self):
        emitted = []
        chrome = MobileChrome(lambda ev, **f: emitted.append((ev, f)), delta=True)
        chrome.session = "sess-1"
        chrome.target = "tab-1"
        chrome.viewport = (393, 740)
        chrome.streaming = True
        chrome._observer_installed = True
        calls = []

        async def fake_page(method, params=None):
            calls.append((method, params or {}))
            if method == "Page.captureScreenshot":
                return {"data": base64.b64encode(b"FAKEWEBP2X").decode("ascii")}
            return {}

        chrome.page = fake_page
        params = chrome._screencast_params()
        if Image is not None:
            self.assertEqual(params["format"], "png")
            self.assertEqual(params["maxWidth"], 393)
            self.assertEqual(params["maxHeight"], 740)

        await chrome.handle({"command": "navigate", "url": "gmail"})
        self.assertIsNotNone(chrome._nav_refresh_task)
        await chrome._nav_refresh_task
        self.assertIn("Page.stopScreencast", [m for m, _ in calls])
        self.assertIn("Page.startScreencast", [m for m, _ in calls])
        stills = [f for ev, f in emitted if ev == "viewport_frame"]
        self.assertEqual(len(stills), 1)
        self.assertEqual(base64.b64decode(stills[0]["data"]), b"FAKEWEBP2X")

    async def test_touch_maps_normalized_points_to_css_visual_viewport_for_scaled_pages(self):
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        chrome.session = "sess-1"
        chrome.target = "tab-1"
        chrome.viewport = (393, 740)
        chrome._observer_installed = True
        calls = []

        async def fake_page(method, params=None):
            calls.append((method, params or {}))
            if method == "Page.getLayoutMetrics":
                # Desktop-width page (like Google Search) scaled out to 0.401 on a 393x740 phone.
                return {"cssVisualViewport": {"clientWidth": 980.0, "clientHeight": 1845.0, "scale": 0.401}}
            return {}

        chrome.page = fake_page
        sent = []

        async def fake_send(method, params, session=None):
            sent.append((method, params))

        chrome._send = fake_send

        await chrome.handle({
            "command": "touch", "tab_id": "tab-1", "phase": "touchStart",
            "points": [{"id": 0, "x": 0.5, "y": 0.4}], "elapsed": 0.0,
        })
        await chrome.handle({
            "command": "touch", "tab_id": "tab-1", "phase": "touchMove",
            "points": [{"id": 0, "x": 0.5, "y": 0.3}], "elapsed": 0.02,
        })
        await chrome.handle({
            "command": "touch", "tab_id": "tab-1", "phase": "touchEnd",
            "points": [], "elapsed": 0.06,
        })

        # Page.getLayoutMetrics queried once at touchStart (not during touchMove).
        self.assertEqual([m for m, _ in calls], [
            "Page.getLayoutMetrics",
            "Input.dispatchTouchEvent",
            "Input.dispatchTouchEvent",
        ])
        start_pts = calls[1][1]["touchPoints"]
        self.assertEqual(start_pts, [{"id": 0, "x": 490.0, "y": 738.0, "radiusX": 10, "radiusY": 10, "force": 1.0}])
        move_pts = sent[0][1]["touchPoints"]
        self.assertEqual(move_pts, [{"id": 0, "x": 490.0, "y": 553.5, "radiusX": 10, "radiusY": 10, "force": 1.0}])
        self.assertIsNone(chrome._touch_size)

    async def test_mobile_user_agent_override_uses_chrome_major_and_mobile_metadata(self):
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        chrome._chrome_major = "158"
        params = chrome._mobile_user_agent_params()
        self.assertIn("Chrome/158.0.0.0 Mobile Safari/537.36", params["userAgent"])
        self.assertEqual(params["userAgentMetadata"]["platform"], "Android")
        self.assertTrue(params["userAgentMetadata"]["mobile"])
        self.assertEqual(params["userAgentMetadata"]["brands"][0]["version"], "158")

    async def test_zoom_and_resize_update_device_metrics_and_reseed_still(self):
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        chrome.session = "sess-1"
        chrome.target = "tab-1"
        chrome.viewport = (440, 757)
        chrome.streaming = True
        chrome._observer_installed = True
        calls = []

        async def fake_page(method, params=None):
            calls.append((method, params or {}))
            return {}

        stills = []

        async def fake_still(*, sharpen=False):
            stills.append(sharpen)

        chrome.page = fake_page
        chrome._still = fake_still

        # Zoom out widens virtual CSS viewport (works even on user-scalable=no pages)
        await chrome.handle({"command": "zoom", "direction": "out"})
        metrics_out = next(p for m, p in calls if m == "Emulation.setDeviceMetricsOverride")
        self.assertGreater(metrics_out["width"], 440)
        self.assertGreater(metrics_out["height"], 757)
        self.assertIn("Page.stopScreencast", [m for m, _ in calls])
        self.assertIn("Page.startScreencast", [m for m, _ in calls])
        self.assertEqual(stills, [False])

        calls.clear()
        stills.clear()
        await chrome.handle({"command": "zoom", "direction": "reset"})
        metrics_reset = next(p for m, p in calls if m == "Emulation.setDeviceMetricsOverride")
        self.assertEqual((metrics_reset["width"], metrics_reset["height"]), (440, 757))
        self.assertEqual(stills, [False])

        # Resize in delta mode also re-seeds a crisp 2x still and restarts screencast
        calls.clear()
        stills.clear()
        await chrome.handle({"command": "resize", "viewport": {"width": 393, "height": 740}})
        metrics_resize = next(p for m, p in calls if m == "Emulation.setDeviceMetricsOverride")
        self.assertEqual((metrics_resize["width"], metrics_resize["height"]), (393, 740))
        self.assertEqual(stills, [False])

    async def test_frame_navigation_events_emit_immediate_navigating_progress(self):
        emitted = []
        chrome = MobileChrome(lambda ev, **f: emitted.append((ev, f)), delta=True)
        chrome.session = "sess-1"
        chrome.target = "tab-1"
        chrome._main_frame_id = "main-frame"

        messages = [
            json.dumps({"sessionId": "sess-1", "method": "Page.frameRequestedNavigation",
                        "params": {"frameId": "main-frame", "url": "https://mail.google.com/mail/"}}),
            json.dumps({"sessionId": "sess-1", "method": "Page.frameStartedLoading",
                        "params": {"frameId": "main-frame"}}),
            # Subframe load must not flash top-level navigating state
            json.dumps({"sessionId": "sess-1", "method": "Page.frameStartedLoading",
                        "params": {"frameId": "ad-iframe"}}),
            # Non-http(s) requested URL should not leak into omnibox url field
            json.dumps({"sessionId": "sess-1", "method": "Page.frameRequestedNavigation",
                        "params": {"frameId": "main-frame", "url": "javascript:void(0)"}}),
        ]

        class FakeSocket:
            def __aiter__(self):
                self._it = iter(messages)
                return self

            async def __anext__(self):
                try:
                    return next(self._it)
                except StopIteration:
                    raise StopAsyncIteration

        chrome.socket = FakeSocket()
        await chrome._read()
        nav_events = [f for ev, f in emitted if ev == "navigating"]
        self.assertEqual(nav_events, [
            {"url": "https://mail.google.com/mail/"},
            {"url": ""},
            {"url": ""},
        ])

    async def test_auto_attached_popup_configures_mobile_emulation_before_resuming_and_switches_target(self):
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        chrome.session = "sess-main"
        chrome.target = "tab-main"
        chrome.viewport = (393, 740)
        chrome.tabs = {"tab-main": {"targetId": "tab-main", "type": "page", "url": "https://account.example/login", "title": "Login"}}
        chrome._sessions = {"tab-main": {"session": "sess-main", "viewport": (393, 740), "world": 1, "observer": True, "main_frame": "f1"}}
        calls = []

        async def fake_call(method, params=None, *, session=None):
            calls.append((method, session, params or {}))
            if method == "Page.getFrameTree":
                return {"frameTree": {"frame": {"id": "popup-frame"}}}
            if method == "Page.createIsolatedWorld":
                return {"executionContextId": 9}
            if method == "Page.captureScreenshot":
                return {"data": base64.b64encode(b"WEBP").decode("ascii")}
            return {}

        chrome.call = fake_call

        # Hold chrome.lock (simulating an in-flight touchEnd triggering window.open)
        # to prove mobile emulation + Runtime.runIfWaitingForDebugger run BEFORE waiting for self.lock!
        resumed_while_locked = asyncio.Event()
        orig_call = chrome.call

        async def tracking_call(method, params=None, *, session=None):
            res = await orig_call(method, params, session=session)
            if method == "Runtime.runIfWaitingForDebugger" and session == "sess-popup":
                resumed_while_locked.set()
            return res

        chrome.call = tracking_call
        popup_info = {
            "targetId": "tab-popup", "type": "page", "url": "https://shop.app/auth",
            "title": "Shop", "openerId": "tab-main",
        }
        async with chrome.lock:
            task = asyncio.create_task(chrome._handle_auto_attached("tab-popup", "sess-popup", popup_info))
            await asyncio.wait_for(resumed_while_locked.wait(), timeout=2.0)
        await task

        self.assertEqual(chrome.target, "tab-popup")
        self.assertEqual(chrome.session, "sess-popup")
        self.assertEqual(chrome._popup_openers.get("tab-popup"), "tab-main")
        popup_methods = [m for m, s, _ in calls if s == "sess-popup"]
        resume_idx = popup_methods.index("Runtime.runIfWaitingForDebugger")
        for required in (
            "Emulation.setTouchEmulationEnabled",
            "Emulation.setUserAgentOverride",
            "Emulation.setDeviceMetricsOverride",
            "Page.addScriptToEvaluateOnNewDocument",
        ):
            self.assertIn(required, popup_methods[:resume_idx])
        self.assertIn(("Target.activateTarget", None, {"targetId": "tab-popup"}), calls)

        # Non-opener waiting targets (e.g. unrelated new_tab) are immediately resumed and detached.
        calls.clear()
        await chrome._handle_auto_attached("tab-other", "sess-other", {
            "targetId": "tab-other", "type": "page", "url": "about:blank", "title": "",
        })
        self.assertEqual(chrome.target, "tab-popup")
        self.assertIn(("Runtime.runIfWaitingForDebugger", "sess-other", {}), calls)
        self.assertIn(("Target.detachFromTarget", None, {"sessionId": "sess-other"}), calls)

    async def test_popup_fallback_follows_target_created_and_returns_to_opener_on_close(self):
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        chrome.session = "sess-main"
        chrome.target = "tab-main"
        chrome.viewport = (393, 740)
        chrome._discovering_targets = True
        chrome._observer_installed = True
        chrome._auto_attach_enabled = False
        chrome.tabs = {"tab-main": {"targetId": "tab-main", "type": "page", "url": "https://account.example/login", "title": "Login"}}
        chrome._sessions = {"tab-main": {"session": "sess-main", "viewport": (393, 740), "world": 1, "observer": True, "main_frame": "f1"}}

        # Simulate Target.targetCreated for a window.open popup when auto-attach is unavailable.
        messages = [
            json.dumps({
                "method": "Target.targetCreated",
                "params": {"targetInfo": {
                    "targetId": "tab-popup", "type": "page", "url": "https://shop.app/pay",
                    "title": "Shop", "openerId": "tab-main",
                }},
            }),
        ]

        class FakeSocket:
            def __init__(self, msgs):
                self._it = iter(msgs)
            def __aiter__(self):
                return self
            async def __anext__(self):
                try:
                    return next(self._it)
                except StopIteration:
                    raise StopAsyncIteration

        chrome.socket = FakeSocket(messages)
        await chrome._read()
        self.assertEqual(chrome._pending_popup, "tab-popup")

        selected = []

        async def fake_call(method, params=None, *, session=None):
            if method == "Target.getTargets":
                return {"targetInfos": list(chrome.tabs.values())}
            if method == "Target.attachToTarget":
                return {"sessionId": f"sess-{params['targetId']}"}
            if method == "Page.getNavigationHistory":
                return {"currentIndex": 0, "entries": [{"id": 1}]}
            return {}

        async def fake_select(target, session, **_kw):
            selected.append((target, session))
            chrome.target = target
            chrome.session = session
            chrome._observer_installed = True
            chrome._history_dirty = False

        chrome.call = fake_call
        chrome._select = fake_select

        state = await chrome.page_state()
        self.assertEqual(chrome.target, "tab-popup")
        self.assertEqual(state["url"], "https://shop.app/pay")
        self.assertEqual(selected[-1], ("tab-popup", "sess-tab-popup"))

        # Now close the popup -> Target.targetDestroyed remembers the opener and returns to it.
        chrome.socket = FakeSocket([
            json.dumps({"method": "Target.targetDestroyed", "params": {"targetId": "tab-popup"}}),
        ])
        await chrome._read()
        self.assertEqual(chrome._preferred_target, "tab-main")
        state2 = await chrome.page_state()
        self.assertEqual(chrome.target, "tab-main")
        self.assertEqual(state2["url"], "https://account.example/login")

    async def test_follow_active_disambiguates_multiple_visible_windows_without_focus(self):
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        chrome.viewport = (393, 740)
        chrome.tabs = {
            "tab-main": {"targetId": "tab-main", "type": "page", "url": "https://account.example/login", "title": "Login"},
            "tab-popup": {"targetId": "tab-popup", "type": "page", "url": "https://shop.app/auth", "title": "Shop", "openerId": "tab-main"},
        }
        activated = []
        selected = []

        async def fake_call(method, params=None, *, session=None):
            if method == "Target.attachToTarget":
                return {"sessionId": f"sess-{params['targetId']}"}
            if method == "Runtime.evaluate":
                # Both windows visible (!document.hidden), neither has JS focus.
                return {"result": {"value": 1}}
            if method == "Target.activateTarget":
                activated.append(params["targetId"])
            return {}

        async def fake_select(target, session, **_kw):
            selected.append((target, session))
            chrome.target = target
            chrome.session = session

        chrome.call = fake_call
        chrome._select = fake_select

        # With two visible windows and no focus, prefer the live popup window instead of crashing.
        await chrome._follow_active()
        self.assertEqual(selected[-1][0], "tab-popup")
        self.assertEqual(activated[-1], "tab-popup")

        # When _preferred_target is set (e.g. returning to opener), prefer it cleanly.
        chrome._preferred_target = "tab-main"
        await chrome._follow_active()
        self.assertEqual(selected[-1][0], "tab-main")
        self.assertEqual(activated[-1], "tab-main")

    async def test_touch_start_failure_resets_touching_state_for_next_tap(self):
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        chrome.session = "sess-1"
        chrome.target = "tab-1"
        chrome.viewport = (393, 740)
        chrome._observer_installed = True
        layout_calls = 0
        fail_next = True

        async def fake_page(method, params=None):
            nonlocal layout_calls, fail_next
            if method == "Page.getLayoutMetrics":
                layout_calls += 1
                return {"cssVisualViewport": {"clientWidth": 393.0, "clientHeight": 740.0, "scale": 1.0}}
            if method == "Input.dispatchTouchEvent" and fail_next:
                fail_next = False
                raise TimeoutError("simulated stall")
            return {}

        chrome.page = fake_page
        with self.assertRaises(TimeoutError):
            await chrome.handle({
                "command": "touch", "tab_id": "tab-1", "phase": "touchStart",
                "points": [{"id": 0, "x": 0.5, "y": 0.5}], "elapsed": 0.0,
            })
        self.assertFalse(chrome.touching)
        self.assertIsNone(chrome._touch_size)

        # Subsequent tap must cleanly re-query layout metrics and succeed.
        await chrome.handle({
            "command": "touch", "tab_id": "tab-1", "phase": "touchStart",
            "points": [{"id": 0, "x": 0.5, "y": 0.5}], "elapsed": 0.0,
        })
        await chrome.handle({
            "command": "touch", "tab_id": "tab-1", "phase": "touchEnd",
            "points": [], "elapsed": 0.04,
        })
        self.assertEqual(layout_calls, 2)
        self.assertFalse(chrome.touching)

    @unittest.skipUnless(os.environ.get("RIPTIDE_TEST_CHROME"), "Set RIPTIDE_TEST_CHROME to a Chrome for Testing executable")
    async def test_real_chrome_auto_follows_popup_in_mobile_touch_mode_and_returns_to_opener(self):
        import http.server
        import socketserver
        import threading

        pages = {
            "/": (
                '<meta name=viewport content="width=device-width,initial-scale=1">'
                '<title>Main Opener</title>'
                '<body style="margin:0"><button id=go style="width:240px;height:60px" '
                'onclick="window.open(\'/popup\',\'auth\',\'width=420,height=600\')">Open</button>'
            ),
            "/popup": (
                '<meta name=viewport content="width=device-width,initial-scale=1">'
                '<title>Auth Popup</title>'
                '<body style="margin:0"><script>'
                'window.__caps={mtp:navigator.maxTouchPoints,touch:("ontouchstart" in window),mobile:/Mobile/.test(navigator.userAgent)};'
                '</script><button id=close style="width:200px;height:60px" onclick="window.close()">Done</button>'
            ),
        }

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = pages.get(self.path, "404").encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, fmt, *args):
                pass

        srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        srv_thread = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        srv_thread.start()
        proc = await asyncio.create_subprocess_exec(
            os.environ["RIPTIDE_TEST_CHROME"], "--headless", "--no-first-run", "--no-default-browser-check",
            f"--user-data-dir={self.profile}", "--remote-debugging-port=0", f"http://127.0.0.1:{port}/",
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        chrome = MobileChrome(lambda *a, **k: None, delta=True)
        obs_task = None
        try:
            async with asyncio.timeout(12):
                while not self.port.is_file():
                    await asyncio.sleep(0.05)
            await chrome.open(self.profile, proc.pid, {"width": 393, "height": 740})
            chrome.streaming = True
            chrome.flush_frame()
            obs_task = asyncio.create_task(chrome.observe())
            opener_tid = chrome.target

            # Tap the button that calls window.open(...)
            await chrome.handle({"command": "touch", "tab_id": opener_tid, "phase": "touchStart",
                                 "points": [{"id": 0, "x": 0.25, "y": 0.04}], "elapsed": 0.0})
            await asyncio.sleep(0.04)
            await chrome.handle({"command": "touch", "tab_id": opener_tid, "phase": "touchEnd",
                                 "points": [], "elapsed": 0.04})

            async with asyncio.timeout(6):
                while chrome.target == opener_tid:
                    await asyncio.sleep(0.05)
            popup_tid = chrome.target
            self.assertNotEqual(popup_tid, opener_tid)
            await asyncio.sleep(0.25)

            caps = (await chrome.page("Runtime.evaluate", {
                "expression": "window.__caps", "returnByValue": True,
            }))["result"]["value"]
            self.assertEqual(caps, {"mtp": 5, "touch": True, "mobile": True})

            # Close the popup -> MobileChrome automatically returns to the opener tab.
            await chrome.handle({"command": "touch", "tab_id": popup_tid, "phase": "touchStart",
                                 "points": [{"id": 0, "x": 0.25, "y": 0.04}], "elapsed": 0.0})
            await asyncio.sleep(0.04)
            await chrome.handle({"command": "touch", "tab_id": popup_tid, "phase": "touchEnd",
                                 "points": [], "elapsed": 0.04})

            async with asyncio.timeout(6):
                while chrome.target != opener_tid:
                    await asyncio.sleep(0.05)
            self.assertEqual(chrome.target, opener_tid)
            self.assertFalse(obs_task.done())
        finally:
            if obs_task:
                obs_task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await obs_task
            await chrome.close()
            with contextlib.suppress(ProcessLookupError):
                proc.terminate()
            await proc.wait()
            srv.shutdown()
            srv.server_close()
            srv_thread.join(timeout=2.0)
            await asyncio.sleep(0.15)
