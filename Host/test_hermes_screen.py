import asyncio
from hashlib import sha256
import json
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch

from hermes_screen import BrowserWindow, Display, VIEWER_MARKER_NAME, serve


class BrowserWindowTests(unittest.TestCase):
    def setUp(self):
        home = self.enterContext(tempfile.TemporaryDirectory())
        self.state = Path(home) / "bot-desktop"
        self.state.mkdir()
        (self.state / "Xauthority").touch()
        self.browser = BrowserWindow({
            "placement": "gateway", "display": ":99", "socket": str(self.state / "rfb.sock"),
        }, home)

    def test_cold_takeover_uses_the_profile_browser_launcher(self):
        panel = self.state / "xdg" / "xfce4" / "panel"
        launcher = panel / "launcher-22" / "hermes.desktop"
        launcher.parent.mkdir(parents=True)
        launcher.touch()
        (panel / ".hermes-browser-launcher").write_text("22\n")
        (self.state / "env").write_text("DISPLAY=:1\nDBUS_SESSION_BUS_ADDRESS=unix:path=/fixture/dbus\n")

        self.browser.properties = Mock(return_value="")
        with patch("hermes_screen.subprocess.run") as run:
            self.browser.open_or_activate()

        self.assertEqual(run.call_args.args[0], ["gio", "launch", str(launcher)])
        self.assertEqual(run.call_args.kwargs["env"]["DISPLAY"], ":99")
        self.assertEqual(run.call_args.kwargs["env"]["XAUTHORITY"], str(self.state / "Xauthority"))
        self.assertEqual(run.call_args.kwargs["env"]["DBUS_SESSION_BUS_ADDRESS"], "unix:path=/fixture/dbus")

    def test_takeover_brings_forward_an_existing_browser(self):
        self.browser.properties = Mock(side_effect=[
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x1",
            'WM_CLASS(STRING) = "terminal", "Xfce4-terminal"',
            "_NET_CLIENT_LIST_STACKING(WINDOW): window id # 0x2, 0x1",
            'WM_CLASS(STRING) = "terminal", "Xfce4-terminal"',
            'WM_CLASS(STRING) = "chrome", "Chrome-for-Testing"',
        ])
        self.browser.send_window_message = Mock()

        self.browser.open_or_activate()

        self.browser.send_window_message.assert_called_once_with(2, "_NET_ACTIVE_WINDOW", 2)

    def test_chrome_mapped_after_launch_is_activated_before_measuring(self):
        self.browser.properties = Mock(side_effect=[
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x0, 0x0",
            "_NET_CLIENT_LIST_STACKING(WINDOW): window id # 0x2",
            'WM_CLASS(STRING) = "chrome", "Google-chrome"',
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x2",
            'WM_CLASS(STRING) = "chrome", "Google-chrome"\nminimum size: 500 by 350',
        ])
        self.browser.send_window_message = Mock(return_value=True)

        self.assertIsNone(self.browser.minimum_width(activate=True))
        self.browser.send_window_message.assert_called_once_with(2, "_NET_ACTIVE_WINDOW", 2)
        self.assertEqual(self.browser.minimum_width(activate=True), 512)

    def test_active_browser_recognizes_google_chrome_stable_file_dialog(self):
        self.browser.properties = Mock(side_effect=[
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0xc0000b",
            'WM_CLASS(STRING) = "google-chrome-stable", "Google-chrome-stable"\n'
            'WM_TRANSIENT_FOR(WINDOW): window id # 0xe0000b\n'
            '_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_DIALOG',
        ])
        active = self.browser.active_browser()
        self.assertIsNotNone(active)
        self.assertEqual(active[0], 0xC0000B)
        self.assertTrue(BrowserWindow.is_dialog(active[1]))

    def test_active_browser_recognizes_transient_portal_dialog_owned_by_chrome(self):
        self.browser.properties = Mock(side_effect=[
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0xc00099",
            'WM_CLASS(STRING) = "xdg-desktop-portal-gtk", "Xdg-desktop-portal-gtk"\n'
            'WM_TRANSIENT_FOR(WINDOW): window id # 0xe0000b\n'
            '_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_DIALOG',
            'WM_CLASS(STRING) = "google-chrome", "Google-chrome"',
        ])
        active = self.browser.active_browser()
        self.assertIsNotNone(active)
        self.assertEqual(active[0], 0xC00099)

    def test_maximize_skips_chrome_dialog_windows(self):
        self.browser.properties = Mock(side_effect=[
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0xc0000b",
            'WM_CLASS(STRING) = "google-chrome-stable", "Google-chrome-stable"\n'
            '_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_DIALOG',
        ])
        self.browser.set_state = Mock()
        self.browser.maximize()
        self.browser.set_state.assert_not_called()


class DisplayTests(unittest.IsolatedAsyncioTestCase):
    async def test_takeover_prepares_a_browser_only_with_the_owning_lease(self):
        display = Display(None, None, "/fixture")
        display.viewer = "phone"
        display.browser = Mock(env={"DISPLAY": ":99"})
        display.prepare_browser = AsyncMock(return_value=512)

        for owner in ("other-phone", "phone"):
            with self.subTest(owner=owner), patch("hermes_screen.report") as report:
                display.call = AsyncMock(return_value={"lease": {
                    "holder": "human", "viewer_hash": sha256(owner.encode()).hexdigest()[:12],
                }})
                reader = asyncio.StreamReader()
                reader.feed_data(b'{"command":"acquire"}\n')
                reader.feed_eof()

                await display.input(reader)

                owns_lease = owner == "phone"
                report.assert_called_once_with("control", held=owns_lease, in_use=True,
                                               minimum_browser_width=512 if owns_lease else None)
        display.prepare_browser.assert_awaited_once()

    async def test_close_and_release_release_lease_before_slow_cleanup_and_restore_window(self):
        for command in ("close", "release"):
            with self.subTest(command=command), tempfile.TemporaryDirectory() as tmp:
                events = []
                display = Display(None, None, tmp)
                display.viewer = "phone-1"
                display._owns_lease = True
                display._write_viewer_marker()
                display.browser = Mock(env={"DISPLAY": ":99"}, window=0x1234)
                display.browser.restore = Mock(side_effect=lambda: events.append("restore_browser"))
                display.browser.minimum_width = Mock(return_value=512)
                display._original_size = (1280, 800)

                async def fake_stop_streams():
                    events.append("stop_streams_start")
                    await asyncio.sleep(0.05)
                    events.append("stop_streams_end")

                async def fake_call(method, **params):
                    events.append(f"rpc:{method}")
                    if method == "display.lease.release":
                        return {"lease": {"holder": "agent", "epoch": 2}}
                    if method == "display.status":
                        raise AssertionError("restore_browser must not re-check display.status post-release")
                    return {}

                display._stop_streams = fake_stop_streams
                display.call = AsyncMock(side_effect=fake_call)

                reader = asyncio.StreamReader()
                reader.feed_data(f'{{"command":"{command}"}}\n'.encode())
                reader.feed_eof()

                with patch("hermes_screen.report") as report, \
                     patch("hermes_screen.xrandr_resize", side_effect=lambda *_a: events.append("xrandr_resize")):
                    await display.input(reader)

                # Lease release must occur BEFORE slow stream teardown, browser restore, and xrandr resize.
                self.assertEqual(events[0], "rpc:display.lease.release")
                self.assertEqual(
                    events,
                    ["rpc:display.lease.release", "stop_streams_start", "stop_streams_end", "restore_browser", "xrandr_resize"],
                )
                self.assertTrue(display._released)
                marker = Path(tmp) / "bot-desktop" / VIEWER_MARKER_NAME
                self.assertFalse(marker.exists())
                report.assert_called_once()
                self.assertEqual(report.call_args.args, ("released",))
                self.assertEqual(report.call_args.kwargs["in_use"], False)

    async def test_viewer_marker_written_0600_on_acquire_and_cleaned_only_if_matching(self):
        with tempfile.TemporaryDirectory() as tmp:
            display = Display(None, None, tmp)
            display.viewer = "viewer-abc"
            display.browser = Mock(env=None, window=None)
            owner_hash = sha256(b"viewer-abc").hexdigest()[:12]

            display.call = AsyncMock(side_effect=[
                {"lease": {"holder": "human", "viewer_hash": owner_hash}},
                {"lease": {"holder": "agent"}},
            ])
            reader = asyncio.StreamReader()
            reader.feed_data(b'{"command":"acquire"}\n')
            reader.feed_eof()
            with patch("hermes_screen.report"):
                await display.input(reader)

            marker = Path(tmp) / "bot-desktop" / VIEWER_MARKER_NAME
            self.assertTrue(marker.is_file())
            mode = stat.S_IMODE(marker.stat().st_mode)
            self.assertEqual(mode, 0o600)
            payload = json.loads(marker.read_text("utf-8"))
            self.assertEqual(payload["viewer_id"], "viewer-abc")
            self.assertEqual(payload["pid"], os.getpid())
            self.assertIsInstance(payload["started_at"], float)

            # Release removes our matching marker.
            reader2 = asyncio.StreamReader()
            reader2.feed_data(b'{"command":"release"}\n')
            reader2.feed_eof()
            with patch("hermes_screen.report"):
                await display.input(reader2)
            self.assertFalse(marker.exists())

            # If a newer viewer overwrote the marker, our cleanup must NOT delete it.
            marker.write_text(json.dumps({"viewer_id": "viewer-newer", "pid": os.getpid() + 1, "started_at": 1.0}))
            display._released = False
            display._owns_lease = True
            display.call = AsyncMock(return_value={"lease": {"holder": "human", "viewer_hash": "other"}})
            await display.release_lease()
            self.assertTrue(marker.is_file())
            self.assertEqual(json.loads(marker.read_text("utf-8"))["viewer_id"], "viewer-newer")

    async def test_native_open_writes_viewer_marker_with_0600(self):
        with tempfile.TemporaryDirectory() as tmp:
            display = Display(None, None, tmp)
            viewer_id = "native-viewer-1"
            owner_hash = sha256(viewer_id.encode()).hexdigest()[:12]

            async def fake_call(method, **params):
                if method == "display.status":
                    return {"running": True, "lease": {"holder": "agent"}}
                if method == "display.observe":
                    return {"viewer_id": viewer_id, "placement": "terminal", "lease": {"holder": "agent"}}
                if method == "display.lease.acquire":
                    return {"lease": {"holder": "human", "viewer_hash": owner_hash}}
                return {}

            display.call = AsyncMock(side_effect=fake_call)
            with patch("hermes_screen.report"):
                await display.open(native_mode=True)

            marker = Path(tmp) / "bot-desktop" / VIEWER_MARKER_NAME
            self.assertTrue(marker.is_file())
            self.assertEqual(stat.S_IMODE(marker.stat().st_mode), 0o600)
            payload = json.loads(marker.read_text("utf-8"))
            self.assertEqual(payload["viewer_id"], viewer_id)
            self.assertEqual(payload["pid"], os.getpid())

    async def test_serve_finally_releases_lease_before_slow_cleanup_on_abrupt_eof(self):
        from urllib.parse import urlsplit

        with tempfile.TemporaryDirectory() as tmp:
            events = []
            viewer_id = "eof-viewer-1"
            owner_hash = sha256(viewer_id.encode()).hexdigest()[:12]
            marker = Path(tmp) / "bot-desktop" / VIEWER_MARKER_NAME

            class FakeGateway:
                subprotocol = "hermes.v1"

                def __init__(self):
                    self.replies = asyncio.Queue()

                async def __aenter__(self):
                    return self

                async def __aexit__(self, *_exc):
                    return False

                async def send(self, raw):
                    msg = json.loads(raw)
                    method = msg["method"]
                    req_id = msg["id"]
                    events.append(f"rpc:{method}")
                    if method == "display.status":
                        res = {"running": True, "lease": {"holder": "agent"}}
                    elif method == "display.observe":
                        res = {"viewer_id": viewer_id, "placement": "terminal", "lease": {"holder": "agent"}}
                    elif method == "display.lease.acquire":
                        res = {"lease": {"holder": "human", "viewer_hash": owner_hash}}
                    elif method == "display.lease.release":
                        res = {"lease": {"holder": "agent"}}
                    else:
                        res = {}
                    await self.replies.put(json.dumps({"jsonrpc": "2.0", "id": req_id, "result": res}))

                async def recv(self):
                    return await self.replies.get()

            async def slow_cleanup(self, *, owned_before_release=None):
                events.append(f"cleanup_native:{owned_before_release}")
                await asyncio.sleep(0.05)

            read_fd, write_fd = os.pipe()
            os.write(write_fd, b'{"command":"open","mode":"native"}\n')
            os.close(write_fd)
            stdin_file = os.fdopen(read_fd, "rb")
            try:
                fake_sys = Mock(stdin=Mock(buffer=stdin_file))
                with patch("hermes_screen.sys", fake_sys), \
                     patch("hermes_screen.attach", AsyncMock(return_value=(urlsplit("ws://127.0.0.1:9999/api/ws"), ["hermes.v1"]))), \
                     patch("hermes_screen.websockets.connect", return_value=FakeGateway()), \
                     patch("hermes_screen.report"), \
                     patch.object(Display, "cleanup_native", slow_cleanup):
                    await serve("hermes", tmp)
            finally:
                stdin_file.close()

            self.assertIn("rpc:display.lease.release", events)
            self.assertIn("cleanup_native:True", events)
            self.assertLess(
                events.index("rpc:display.lease.release"),
                events.index("cleanup_native:True"),
            )
            self.assertFalse(marker.exists())

    async def test_open_mobile_retries_when_devtools_port_appears_after_cold_launch(self):
        from hermes_screen import MobileChrome

        with tempfile.TemporaryDirectory() as tmp:
            display = Display(None, None, tmp)
            display.viewer = "phone-cold"
            display._owns_lease = True
            display.browser = Mock(
                state=Path(tmp) / "bot-desktop",
                is_dialog=Mock(return_value=False),
                active_browser=Mock(return_value=(0x10, '_NET_WM_PID(CARDINAL) = 4242\n')),
            )
            display.check_mobile_lease = AsyncMock()
            attempts = []

            async def flaky_open(self_mc, profile, pid, viewport):
                attempts.append(pid)
                if len(attempts) < 3:
                    raise FileNotFoundError("DevToolsActivePort not written yet")
                return {"url": "https://example.com", "title": "Example", "tabs": []}

            with patch.object(MobileChrome, "open", flaky_open), \
                 patch.object(MobileChrome, "close", AsyncMock()), \
                 patch.object(MobileChrome, "flush_frame", Mock()), \
                 patch("hermes_screen.report") as report:
                ok = await display.open_mobile({"width": 393, "height": 740}, delta=True)

            self.assertTrue(ok)
            self.assertEqual(len(attempts), 3)
            opened_calls = [c for c in report.call_args_list if c.args and c.args[0] == "opened"]
            self.assertEqual(len(opened_calls), 1)
            self.assertEqual(opened_calls[0].kwargs["mode"], "touch_v1")
