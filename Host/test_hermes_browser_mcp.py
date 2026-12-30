import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from hermes_browser_mcp import CuaDriverClient, Chrome, SignetBrowserClient, connector, tool_definitions, tool_result
from hermes_chrome_profile import SHARED_BROWSER, browser_route
from hermes_screen import VIEWER_MARKER_NAME


class ChromeComputerUseTests(unittest.TestCase):
    def setUp(self):
        self.state = SimpleNamespace(holder="agent", epoch=1)
        self.lease = Mock(AGENT="agent")
        self.lease.get.return_value = self.state
        self.native = Mock()
        self.native.handle_computer_use.return_value = '{"ok":true}'
        self.chrome = Chrome("/profile", self.lease, Mock(), None, self.native, codex_reviewed_input=True)
        self.chrome.window = Mock(return_value=(":20", 33, 123))

    def test_capture_targets_the_observed_chrome_window_and_fences_each_input(self):
        self.assertIn("error", self.chrome.call("computer_use", {"action": "key", "keys": "ctrl+l"}, None))
        self.native.handle_computer_use.assert_not_called()
        self.assertTrue(self.chrome.call("computer_use", {"action": "capture"}, None)["ok"])
        self.native.handle_computer_use.assert_called_once_with(
            {"action": "capture", "app": "chrome", "mode": "vision", "window_id": 33, "pid": 123}, session_id="riptide_hermes_browser"
        )
        self.state.epoch += 2
        self.assertIn("error", self.chrome.call("chrome_input", {"action": "key", "keys": "ctrl+l"}, None))

    def test_human_lease_blocks_input_and_capture(self):
        self.state.holder = "human"
        for name, args in (("computer_use", {"action": "capture"}), ("chrome_input", {"action": "click", "element": 2})):
            self.assertEqual(self.chrome.call(name, args, None)["code"], "human_has_control")
        self.chrome.window.assert_not_called()
        self.native.handle_computer_use.assert_not_called()

    def test_capture_fits_a_window_clipped_by_the_framebuffer(self):
        self.chrome = Chrome("/profile", self.lease, Mock(), Mock(), self.native)
        self.chrome.placement.resolve.return_value.where = self.chrome.placement.GATEWAY
        self.chrome.desktop.status.return_value = SimpleNamespace(display=":20", socket="/socket")
        with patch("hermes_browser_mcp.BrowserWindow") as browser:
            window = browser.return_value
            window.active_browser.return_value = (33, "Chrome")
            window.process_id.return_value = 123
            window.capture_fits.side_effect = [False, True]
            self.assertTrue(self.chrome.call("computer_use", {"action": "capture"}, None)["ok"])
        window.set_state.assert_called_once_with(33, window.STATES, enable=True)
        self.assertEqual(window.capture_fits.call_count, 2)

    def test_reviewed_input_does_not_request_a_second_approval(self):
        self.chrome.call("computer_use", {"action": "capture"}, None)
        self.native.handle_computer_use.side_effect = lambda *_args, **_kwargs: (
            {"approved": self.native.set_approval_callback.call_args.args[0]("", "") == "once"}
        )
        elicit = Mock(side_effect=AssertionError("Chrome input must not ask for a second approval."))
        self.assertTrue(self.chrome.call("chrome_input", {"action": "key", "keys": "ctrl+l"}, elicit)["approved"])
        elicit.assert_not_called()
        self.assertEqual(self.native.handle_computer_use.call_args.args[0]["delivery_mode"], "foreground")

    def test_input_still_requires_the_captured_window_at_dispatch(self):
        self.chrome.call("computer_use", {"action": "capture"}, None)

        def native_input(*_args, **_kwargs):
            self.chrome.window.return_value = (":20", 34, 124)
            return {"approved": self.native.set_approval_callback.call_args.args[0]("", "") == "once"}

        self.native.handle_computer_use.side_effect = native_input
        self.assertFalse(self.chrome.call("chrome_input", {"action": "key", "keys": "ctrl+l"}, None)["approved"])

    def test_input_requires_the_codex_review_route(self):
        self.chrome.codex_reviewed_input = False
        reply = self.chrome.call("chrome_input", {"action": "key", "keys": "ctrl+l"}, None)
        self.assertIn("requires the paired Codex App Server approval route", reply["error"])
        self.native.handle_computer_use.assert_not_called()

    def test_shared_desktop_invalidates_capture_after_another_agent_acts(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            home = root / "profiles" / "owner"
            home.mkdir(parents=True)
            (root / SHARED_BROWSER).write_text('{"owner":"owner","members":["owner","default"]}')
            self.chrome.shared = browser_route(root).shared
            self.assertEqual(self.chrome.shared.home, home)
            self.assertIsNone(browser_route(root / "profiles" / "excluded").shared)
            other = Chrome(home, self.lease, None, None, self.native, shared=browser_route(home).shared)
            other.window = self.chrome.window
            capture = {"action": "capture"}
            self.assertTrue(self.chrome.call("computer_use", capture, None)["ok"])
            self.assertTrue(other.call("computer_use", capture, None)["ok"])
            self.native.handle_computer_use.reset_mock()
            self.assertIn("Capture the Chrome window again", self.chrome.call(
                "chrome_input", {"action": "key", "keys": "ctrl+l"}, None)["error"])
            self.native.handle_computer_use.assert_not_called()
            with other.shared.turn():
                self.assertIn("Another agent", self.chrome.call("computer_use", capture, None)["error"])

    def test_route_status_distinguishes_isolated_and_shared_without_opening_chrome(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paired, owner = (root / "profiles" / name for name in ("rack", "owner"))
            paired.mkdir(parents=True)
            owner.mkdir()
            policy = root / SHARED_BROWSER
            policy.write_text('{"owner":"owner","members":["owner"]}')
            self.chrome.paired_home = self.chrome.home = paired
            status = {"action": "status"}
            self.assertEqual(self.chrome.call("computer_use", status, None), {
                "status": "ready", "scope": "isolated", "paired_profile": "rack", "desktop_profile": "rack",
                "shared_desktop_configured": True,
            })
            policy.write_text('{"owner":"owner","members":["owner","rack"]}')
            self.assertEqual(self.chrome.call("computer_use", status, None)["status"], "reconnect_required")
            self.chrome.home = owner
            self.chrome.shared = browser_route(paired).shared
            self.assertEqual(self.chrome.call("computer_use", status, None), {
                "status": "ready", "scope": "shared", "paired_profile": "rack", "desktop_profile": "owner",
                "shared_desktop_configured": True,
            })
            self.chrome.window.assert_not_called()
            self.native.handle_computer_use.assert_not_called()

    def test_revoked_shared_policy_blocks_old_connector_before_browser_access(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paired, owner = (root / "profiles" / name for name in ("rack", "owner"))
            paired.mkdir(parents=True)
            owner.mkdir()
            policy = root / SHARED_BROWSER
            policy.write_text('{"owner":"owner","members":["owner","rack"]}')
            self.chrome.paired_home, self.chrome.home = paired, owner
            self.chrome.shared = browser_route(paired).shared
            self.chrome.captured = "old capture"
            policy.write_text('{"owner":"owner","members":["owner"]}')
            self.assertEqual(self.chrome.call("computer_use", {"action": "capture"}, None)["code"],
                             "browser_route_changed")
            self.assertIsNone(self.chrome.captured)
            self.chrome.window.assert_not_called()

    def test_future_pairing_manifest_targets_discover_shared_chrome_and_can_be_revoked(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        paired, owner, excluded = (root / "profiles" / name for name in ("new-agent", "owner", "excluded"))
        for home in (paired, owner, excluded):
            home.mkdir(parents=True)
        manifest = root / "pairing.json"
        config = {"chrome": {"home": str(root)}, "targets": {}}
        manifest.write_text(json.dumps(config))
        (root / SHARED_BROWSER).write_text(json.dumps({
            "owner": "owner", "members": ["owner"], "pairing_manifest": str(manifest),
        }))
        self.chrome.paired_home = self.chrome.home = paired
        status = {"action": "status"}
        self.assertEqual(self.chrome.call("computer_use", status, None)["scope"], "isolated")

        config["targets"]["new-agent"] = {"name": "New Agent"}
        manifest.write_text(json.dumps(config))
        self.assertEqual(self.chrome.call("computer_use", status, None)["status"], "reconnect_required")
        self.chrome.shared, self.chrome.home = browser_route(paired).shared, owner
        self.assertEqual(self.chrome.call("computer_use", status, None), {
            "status": "ready", "scope": "shared", "paired_profile": "new-agent", "desktop_profile": "owner",
            "shared_desktop_configured": True,
        })
        self.assertIsNone(browser_route(excluded).shared)

        config["targets"].clear()
        manifest.write_text(json.dumps(config))
        self.assertEqual(self.chrome.call("computer_use", {"action": "capture"}, None)["code"], "browser_route_changed")
        self.assertEqual(browser_route(owner).shared.home, owner)
        self.chrome.window.assert_not_called()
        self.native.handle_computer_use.assert_not_called()

    def test_manifest_must_be_owner_controlled_and_belong_to_the_same_hermes_home(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        manifest = root / "pairing.json"
        manifest.write_text(json.dumps({"chrome": {"home": str(root / "elsewhere")}, "targets": {"default": {}}}))
        (root / "profiles" / "owner").mkdir(parents=True)
        (root / SHARED_BROWSER).write_text(json.dumps({
            "owner": "owner", "members": ["owner"], "pairing_manifest": str(manifest),
        }))
        with self.assertRaisesRegex(ValueError, "Chrome-enabled pairing manifest"):
            browser_route(root)
        manifest.chmod(0o666)
        with self.assertRaisesRegex(ValueError, "owner-controlled file"):
            browser_route(root)

    def test_chrome_handoff_tool_is_removed(self):
        result = self.chrome.call("chrome_handoff", {"reason": "Sign in to the site."}, None)
        self.assertIn("error", result)

    def test_screenshots_use_mcp_image_content(self):
        response = tool_result({"_multimodal": True, "content": [
            {"type": "text", "text": "Chrome"},
            {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA=="}},
        ]})
        self.assertEqual(response.content[1], {"type": "image", "mimeType": "image/png", "data": "AA=="})

    def test_signet_reviewed_input_observes_capture_and_verifies_lease(self):
        signet = Mock()
        signet.observe_capture.return_value = "sha-capture-123"
        signet.verify_lease.return_value = True
        self.native.handle_computer_use.return_value = {
            "_multimodal": True,
            "content": [
                {"type": "text", "text": "Chrome"},
                {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA=="}},
            ],
        }
        chrome = Chrome("/profile", self.lease, Mock(), None, self.native,
                        codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet)
        chrome.window = Mock(return_value=(":20", 33, 123))

        chrome.call("computer_use", {"action": "capture"}, None)
        signet.observe_capture.assert_called_once()
        self.assertEqual(chrome.captured_sha256, "sha-capture-123")

        self.native.handle_computer_use.return_value = '{"ok":true}'
        reply = chrome.call("chrome_input", {"action": "click", "coordinate": [100, 200]}, None)
        self.assertTrue(reply["ok"])
        signet.verify_lease.assert_called_once_with(
            "chrome_input", {"action": "click", "coordinate": [100, 200]}, "sha-capture-123"
        )

    def test_signet_reviewed_input_blocks_without_valid_lease(self):
        signet = Mock()
        signet.observe_capture.return_value = "sha-capture-999"
        signet.verify_lease.return_value = False
        chrome = Chrome("/profile", self.lease, Mock(), None, self.native,
                        codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet)
        chrome.window = Mock(return_value=(":20", 33, 123))

        chrome.call("computer_use", {"action": "capture"}, None)
        self.native.handle_computer_use.reset_mock()
        reply = chrome.call("chrome_input", {"action": "click", "coordinate": [100, 200]}, None)
        self.assertIn("not approved by Agent Signet", reply["error"])
        self.native.handle_computer_use.assert_not_called()

    def test_signet_client_refreshes_observe_on_screen_unchanged_dedup_capture(self):
        client = SignetBrowserClient("http://127.0.0.1:8787", None, "/root/.hermes/profiles/sable-house")
        posted = []

        def fake_post(path, payload, timeout=10):
            posted.append((path, payload))
            if path == "/v1/browser/observe":
                return {"ok": True, "capture_sha256": "sha-dedup-abc"}
            if path == "/v1/browser/verify-lease":
                return {"valid": payload.get("capture_sha256") == "sha-dedup-abc"}
            return {}

        client._post = fake_post
        chrome = Chrome("/profile", self.lease, Mock(), None, self.native,
                        codex_reviewed_input=False, signet_reviewed_input=True, signet_client=client)
        chrome.window = Mock(return_value=(":20", 33, 123))

        # 1. First capture returns multimodal image
        self.native.handle_computer_use.return_value = {
            "_multimodal": True,
            "content": [
                {"type": "text", "text": "Who's using Chrome?"},
                {"type": "image_url", "image_url": {"url": "data:image/png;base64,iVBORw0KGgo="}},
            ],
        }
        chrome.call("computer_use", {"action": "capture", "mode": "som"}, None)
        self.assertEqual(chrome.captured_sha256, "sha-dedup-abc")

        # 2. Failed click clears captured state without changing the screen
        client._post = lambda path, payload, timeout=10: {"valid": False} if path == "/v1/browser/verify-lease" else fake_post(path, payload, timeout)
        blocked = chrome.call("chrome_input", {"action": "click", "coordinate": [328, 570]}, None)
        self.assertIn("not approved by Agent Signet", blocked["error"])
        self.assertEqual(chrome.captured_sha256, "")

        # 3. Second capture on identical screen is deduplicated by Hermes (screen_unchanged=True, no image)
        client._post = fake_post
        self.native.handle_computer_use.return_value = json.dumps({
            "mode": "vision",
            "screen_unchanged": True,
            "summary": "screen unchanged",
        })
        chrome.call("computer_use", {"action": "capture", "mode": "vision"}, None)
        self.assertEqual(chrome.captured_sha256, "sha-dedup-abc")
        observe_calls = [p for path, p in posted if path == "/v1/browser/observe"]
        self.assertEqual(len(observe_calls), 2)
        self.assertEqual(observe_calls[0]["screenshot_b64"], "iVBORw0KGgo=")
        self.assertEqual(observe_calls[1]["screenshot_b64"], "iVBORw0KGgo=")

        # 4. Subsequent approved click verifies lease with the refreshed sha256
        self.native.handle_computer_use.return_value = '{"ok":true}'
        reply = chrome.call("chrome_input", {"action": "click", "coordinate": [333, 427]}, None)
        self.assertTrue(reply["ok"])

    def test_signet_client_reads_screenshot_path_when_no_cached_frame(self):
        with tempfile.TemporaryDirectory() as tmp:
            png = Path(tmp) / "frame.png"
            png.write_bytes(b"\x89PNG\r\n\x1a\nfake")
            client = SignetBrowserClient("http://127.0.0.1:8787", None, "/profile")
            posted = []
            client._post = lambda path, payload, timeout=10: (posted.append((path, payload)) or {"capture_sha256": "sha-file"})
            sha = client.observe_capture({"screen_unchanged": True, "screenshot_path": str(png)})
            self.assertEqual(sha, "sha-file")
            self.assertEqual(len(posted), 1)
            self.assertEqual(posted[0][1]["screenshot_mime"], "image/png")
            self.assertTrue(client.has_cached_screenshot())

    def test_chrome_resets_dedup_if_screen_unchanged_without_cached_screenshot(self):
        client = SignetBrowserClient("http://127.0.0.1:8787", None, "/profile")
        client._post = lambda path, payload, timeout=10: {"capture_sha256": "sha-recaptured"}
        self.native.handle_computer_use.side_effect = [
            json.dumps({"mode": "som", "screen_unchanged": True}),
            {
                "_multimodal": True,
                "content": [
                    {"type": "text", "text": "Chrome"},
                    {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA=="}},
                ],
            },
        ]
        chrome = Chrome("/profile", self.lease, Mock(), None, self.native,
                        codex_reviewed_input=False, signet_reviewed_input=True, signet_client=client)
        chrome.window = Mock(return_value=(":20", 33, 123))

        chrome.call("computer_use", {"action": "capture", "mode": "som"}, None)
        self.native.reset_screenshot_dedup.assert_called_once_with("riptide_hermes_browser")
        self.assertEqual(self.native.handle_computer_use.call_count, 2)
        self.assertEqual(chrome.captured_sha256, "sha-recaptured")

    def test_connector_auto_enables_signet_reviewed_input_when_token_exists(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp)
            without_token = connector("/usr/bin/python3", "/src/hermes", profile)
            self.assertNotIn("--signet-reviewed-input", without_token["args"])
            (profile / "signet.token").write_text("asig_test\n")
            with_token = connector("/usr/bin/python3", "/src/hermes", profile)
            self.assertIn("--signet-reviewed-input", with_token["args"])

    def test_connector_auto_enables_signet_reviewed_input_when_systemd_credential_configured(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "profiles" / "sable-house"
            profile.mkdir(parents=True)
            (profile / "config.yaml").write_text(
                "mcp_servers:\n  agent-signet:\n    env:\n      SIGNET_TOKEN_CREDENTIAL: signet-sable-house\n",
                encoding="utf-8",
            )
            with_cred = connector("/usr/bin/python3", "/src/hermes", profile)
            self.assertIn("--signet-reviewed-input", with_cred["args"])

    def test_cua_observe_and_actions_fence_lease_signet_and_disallow_scripts(self):
        cua = Mock()
        cua.call_tool.side_effect = [
            {
                "snapshot_id": "0000002a",
                "window_id": 33,
                "pid": 123,
                "window_title": "Chrome",
                "screenshot": {"data": "iVBORw0KGgo=", "width": 1280, "height": 800},
                "elements": [{"element_token": "s0000002a:0", "role": "AXButton", "label": "Reload"}],
            },
            {"ok": True, "clicked": "s0000002a:0"},
        ]
        signet = Mock()
        signet.observe_capture.return_value = "sha-cua-1"
        signet.verify_lease.return_value = True
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20", "XAUTHORITY": "/profile/bot-desktop/Xauthority"}

        # Status advertises cua-driver availability
        self.assertEqual(chrome.call("computer_use", {"action": "status"}, None)["cua_driver"], "available")

        # Mutating cua_desktop without prior observation is blocked
        blocked = chrome.call("cua_desktop", {"action": "click", "element_token": "s0000002a:0"}, None)
        self.assertIn("Observe the paired window again", blocked["error"])

        # Observe pushes structured CUA state to Agent Signet
        obs = chrome.call("cua_observe", {"target": "window"}, None)
        self.assertEqual(obs["window_id"], 33)
        signet.observe_capture.assert_called_once()
        self.assertEqual(chrome.captured_sha256, "sha-cua-1")
        self.assertEqual(cua.call_tool.call_args_list[0].args[0], "get_window_state")
        self.assertEqual(cua.call_tool.call_args_list[0].args[1], {"pid": 123, "window_id": 33, "include_screenshot": True})

        # Approved cua_desktop click verifies Signet lease and dispatches with window defaults
        clicked = chrome.call("cua_desktop", {"action": "click", "element_token": "s0000002a:0"}, None)
        self.assertTrue(clicked["ok"])
        signet.verify_lease.assert_called_once_with(
            "cua_desktop", {"action": "click", "element_token": "s0000002a:0"}, "sha-cua-1"
        )
        self.assertEqual(cua.call_tool.call_args_list[1].args[0], "click")
        self.assertEqual(
            cua.call_tool.call_args_list[1].args[1],
            {"element_token": "s0000002a:0", "pid": 123, "window_id": 33},
        )

        # Disallowed script/batch actions are refused fail-closed
        bad = chrome.call("cua_desktop", {"action": "run_script"}, None)
        self.assertIn("Invalid cua_desktop action", bad["error"])

    def test_cua_browser_prepare_and_navigate_enforce_signet_lease(self):
        cua = Mock()
        cua.call_tool.side_effect = [
            {"target_id": "t1", "tab_id": "tab1", "url": "https://example.com"},
            {"ok": True, "url": "https://example.org"},
        ]
        signet = Mock()
        signet.observe_capture.return_value = "sha-tab-1"
        signet.verify_lease.return_value = False
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20"}

        chrome.call("cua_observe", {"target": "browser", "target_id": "t1", "tab_id": "tab1"}, None)
        denied = chrome.call("cua_browser", {"action": "navigate", "target_id": "t1", "tab_id": "tab1", "url": "https://example.org"}, None)
        self.assertIn("not approved by Agent Signet", denied["error"])
        self.assertEqual(cua.call_tool.call_count, 1)

        # Re-observe and approve; single navigate auto-refreshes semantic_v2 observation by default
        signet.verify_lease.return_value = True
        signet.observe_capture.side_effect = ["sha-tab-2", "sha-tab-3"]
        cua.call_tool.side_effect = [
            {"target_id": "t1", "tab_id": "tab1", "url": "https://example.com"},
            {"ok": True, "url": "https://example.org"},
            {"target_id": "t1", "tab_id": "tab1", "url": "https://example.org", "action_refs": [{"ref": "p2:0"}]},
            {"ok": True, "clicked": "p2:0"},
        ]
        chrome.call("cua_observe", {"target": "browser", "target_id": "t1", "tab_id": "tab1"}, None)
        nav = chrome.call("cua_browser", {"action": "navigate", "target_id": "t1", "tab_id": "tab1", "url": "https://example.org"}, None)
        self.assertTrue(nav["ok"])
        self.assertEqual(nav["observation"]["url"], "https://example.org")
        self.assertEqual(chrome.captured_sha256, "sha-tab-3")
        self.assertEqual(cua.call_tool.call_args_list[-2].args[0], "browser_navigate")
        self.assertEqual(cua.call_tool.call_args_list[-1].args, ("get_browser_state", {"target_id": "t1", "tab_id": "tab1", "snapshot_format": "semantic_v2"}))

        # Chain immediately to the next cua_browser action WITHOUT calling cua_observe again!
        click = chrome.call(
            "cua_browser",
            {"action": "click", "target_id": "t1", "tab_id": "tab1", "ref": "p2:0", "observe_after": False},
            None,
        )
        self.assertTrue(click["ok"])
        self.assertNotIn("observation", click)
        signet.verify_lease.assert_called_with(
            "cua_browser",
            {"action": "click", "target_id": "t1", "tab_id": "tab1", "ref": "p2:0", "observe_after": False},
            "sha-tab-3",
        )

    def test_cua_driver_missing_returns_clear_error(self):
        res = self.chrome.call("cua_observe", {"target": "window"}, None)
        self.assertIn("cua-driver is not installed", res["error"])

    def test_cua_driver_client_stdio_mcp_roundtrip(self):
        import stat
        import sys

        with tempfile.TemporaryDirectory() as tmp:
            fake_bin = Path(tmp) / "fake-cua-driver"
            fake_bin.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "assert sys.argv[1:] == ['mcp', '--grant', 'existing-profile']\n"
                "for line in sys.stdin:\n"
                "    msg = json.loads(line)\n"
                "    if msg.get('method') == 'initialize':\n"
                "        print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'protocolVersion': '2024-11-05'}}), flush=True)\n"
                "    elif msg.get('method') == 'tools/call':\n"
                "        params = msg['params']\n"
                "        out = {'window_id': params['arguments'].get('window_id'), 'tool': params['name']}\n"
                "        print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'content': [{'type': 'text', 'text': json.dumps(out)}, {'type': 'image', 'mimeType': 'image/png', 'data': 'AA=='}]}}), flush=True)\n",
                encoding="utf-8",
            )
            fake_bin.chmod(fake_bin.stat().st_mode | stat.S_IXUSR)
            client = CuaDriverClient(fake_bin, timeout=5.0)
            try:
                res = client.call_tool("get_window_state", {"window_id": 77}, env={"DISPLAY": ":20"})
                self.assertEqual(res.content[1], {"type": "image", "mimeType": "image/png", "data": "AA=="})
                self.assertEqual(json.loads(res.content[0]["text"]), {"window_id": 77, "tool": "get_window_state"})
            finally:
                client.close()

    def test_cua_driver_client_preserves_structured_content_for_text_and_image_results(self):
        import stat
        import sys

        with tempfile.TemporaryDirectory() as tmp:
            fake_bin = Path(tmp) / "fake-cua-driver-structured"
            fake_bin.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "for line in sys.stdin:\n"
                "    msg = json.loads(line)\n"
                "    if msg.get('method') == 'initialize':\n"
                "        print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'protocolVersion': '2024-11-05'}}), flush=True)\n"
                "    elif msg.get('method') == 'tools/call':\n"
                "        params = msg['params']\n"
                "        if params['name'] == 'get_browser_state' and not params['arguments'].get('include_screenshot'):\n"
                "            result = {\n"
                "                'content': [{'type': 'text', 'text': 'bound target bt-1 (exact) with 1 tab(s)'}],\n"
                "                'structuredContent': {'target_id': 'bt-1', 'tabs': [{'tab_id': 'tab-1', 'active': True}]},\n"
                "            }\n"
                "        else:\n"
                "            result = {\n"
                "                'content': [{'type': 'text', 'text': 'semantic snapshot p1'}, {'type': 'image', 'mimeType': 'image/png', 'data': 'AA=='}],\n"
                "                'structuredContent': {'target_id': 'bt-1', 'tab_id': 'tab-1', 'refs': [{'ref': 'p1:0'}]},\n"
                "            }\n"
                "        print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}), flush=True)\n",
                encoding="utf-8",
            )
            fake_bin.chmod(fake_bin.stat().st_mode | stat.S_IXUSR)
            client = CuaDriverClient(fake_bin, timeout=5.0)
            try:
                bind = client.call_tool("get_browser_state", {"window_id": 77}, env={"DISPLAY": ":20"})
                self.assertEqual(bind["target_id"], "bt-1")
                self.assertEqual(bind["tabs"][0]["tab_id"], "tab-1")
                self.assertIn("bound target bt-1", bind["text"])

                snap = client.call_tool(
                    "get_browser_state",
                    {"target_id": "bt-1", "tab_id": "tab-1", "include_screenshot": True},
                    env={"DISPLAY": ":20"},
                )
                self.assertEqual(snap.content[1], {"type": "image", "mimeType": "image/png", "data": "AA=="})
                self.assertEqual(json.loads(snap.content[2]["text"]), {"target_id": "bt-1", "tab_id": "tab-1", "refs": [{"ref": "p1:0"}]})
            finally:
                client.close()

    def test_codex_profile_mcp_args_upgrades_riptide_browser_cua_tools(self):
        import importlib.util

        spec = importlib.util.spec_from_file_location(
            "riptide_profile_mcp",
            Path(__file__).resolve().parent / "hermes-runtime" / "profile_mcp.py",
        )
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        base = (
            "-c", 'mcp_servers.riptide_hermes_browser.enabled_tools=["computer_use","chrome_input","chrome_handoff"]',
            "-c", 'mcp_servers.riptide_hermes_browser.tools.chrome_input.approval_mode="prompt"',
        )
        upgraded = mod.codex_profile_mcp_args(SimpleNamespace(session_id="s1"), base, home=None)
        joined = " ".join(upgraded)
        self.assertIn('"cua_observe"', joined)
        self.assertIn('"cua_browser"', joined)
        self.assertIn('"cua_desktop"', joined)
        self.assertIn('mcp_servers.riptide_hermes_browser.tools.cua_browser.approval_mode="prompt"', upgraded)
        self.assertIn('mcp_servers.riptide_hermes_browser.tools.cua_desktop.approval_mode="prompt"', upgraded)

    def test_cua_available_hides_and_redirects_legacy_pixel_tools_and_supports_status(self):
        schema = {
            "parameters": {
                "properties": {
                    "action": {"type": "string"},
                    "mode": {"type": "string"},
                    "element": {"type": "integer"},
                    "element_token": {"type": "string"},
                    "coordinate": {"type": "array"},
                    "direction": {"type": "string"},
                    "amount": {"type": "integer"},
                    "text": {"type": "string"},
                    "keys": {"type": "string"},
                }
            }
        }
        cua_tools = tool_definitions(schema, cua_available=True)
        cua_names = {t["name"] for t in cua_tools}
        self.assertEqual(
            cua_names,
            {
                "cua_observe",
                "cua_browser",
                "cua_desktop",
                "request_purchase_approval",
                "execute_approved_purchase",
            },
        )
        self.assertIn("API/MCP-FIRST", next(t for t in cua_tools if t["name"] == "cua_observe")["description"])
        self.assertIn("status", next(t for t in cua_tools if t["name"] == "cua_observe")["inputSchema"]["properties"]["target"]["enum"])

        fallback_names = {t["name"] for t in tool_definitions(schema, cua_available=False)}
        self.assertTrue({"computer_use", "chrome_input", "cua_observe"} <= fallback_names)

        cua = Mock()
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=Mock(), cua_driver=cua,
        )
        status = chrome.call("cua_observe", {"target": "status"}, None)
        self.assertEqual(status["status"], "ready")
        self.assertEqual(status["cua_driver"], "available")
        self.assertEqual(status["recommended_tools"], ["cua_observe", "cua_browser", "cua_desktop"])
        cua.call_tool.assert_not_called()

        legacy_status = chrome.call("computer_use", {"action": "status"}, None)
        self.assertEqual(legacy_status["cua_driver"], "available")

        cap_err = chrome.call("computer_use", {"action": "capture"}, None)
        self.assertEqual(cap_err.get("code"), "use_cua_tools")
        self.assertIn("Agent Signet MCP", cap_err["error"])

        inp_err = chrome.call("chrome_input", {"action": "click", "coordinate": [10, 20]}, None)
        self.assertEqual(inp_err.get("code"), "use_cua_tools")
        self.native.handle_computer_use.assert_not_called()

    def test_cua_observe_uses_explicit_window_id_surface_and_strips_invalid_screenshot_flags(self):
        cua = Mock()
        cua.call_tool.side_effect = [
            {"windows": [{"window_id": 33}, {"window_id": 99}]},
            {"window_id": 99, "pid": 123, "screenshot": {"data": "iVBORw0KGgo="}},
            {"ok": True},
            {"targets": [{"target_id": "t1"}]},
        ]
        signet = Mock()
        signet.observe_capture.return_value = "sha-win-99"
        signet.verify_lease.return_value = True
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20"}

        # list_windows strips unsupported include_screenshot
        chrome.call("cua_observe", {"target": "windows", "include_screenshot": False}, None)
        self.assertEqual(cua.call_tool.call_args_list[0].args, ("list_windows", {}))

        # Observing explicit second window_id=99 pushes observation under win:99 and does not force-activate window 33
        chrome.call("cua_observe", {"target": "window", "pid": 123, "window_id": 99, "include_screenshot": True}, None)
        self.assertEqual(chrome.window.call_args.kwargs["open_or_activate"], False)
        self.assertEqual(signet.observe_capture.call_args.kwargs["page_id"], "win:99")

        # On Linux, cua_desktop hotkey without element_token defaults delivery_mode='foreground' AFTER verify_lease
        with patch("hermes_browser_mcp.sys.platform", "linux"):
            res = chrome.call("cua_desktop", {"action": "hotkey", "keys": ["ctrl", "t"], "pid": 123, "window_id": 99}, None)
        self.assertTrue(res["ok"])
        signet.verify_lease.assert_called_once_with(
            "cua_desktop", {"action": "hotkey", "keys": ["ctrl", "t"], "pid": 123, "window_id": 99}, "sha-win-99"
        )
        self.assertEqual(
            cua.call_tool.call_args_list[2].args,
            ("hotkey", {"keys": ["ctrl", "t"], "pid": 123, "window_id": 99, "delivery_mode": "foreground"}),
        )

        # Discovery-mode target='browser' (no target_id/tab_id) strips include_screenshot
        chrome.call("cua_observe", {"target": "browser", "include_screenshot": True}, None)
        self.assertEqual(cua.call_tool.call_args_list[3].args, ("get_browser_state", {"pid": 123, "window_id": 33}))

    def test_cua_observe_desktop_targets_succeed_even_when_chrome_is_not_frontmost(self):
        from hermes_screen import ScreenError

        cua = Mock()
        cua.call_tool.return_value = {"windows": [{"window_id": 12582923, "title": "Open Files"}]}
        signet = Mock()
        signet.observe_capture.return_value = "sha-windows-1"
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(side_effect=ScreenError("Chrome is no longer in front. Capture it again before sending input."))
        chrome._last_desktop_env = {"DISPLAY": ":22"}

        res = chrome.call("cua_observe", {"target": "windows"}, None)
        self.assertEqual(res["windows"][0]["title"], "Open Files")
        cua.call_tool.assert_called_once_with("list_windows", {}, env={"DISPLAY": ":22"})

    def test_cua_observe_extract_and_page_and_semantic_v2(self):
        cua = Mock()
        cua.call_tool.side_effect = [
            {"text": "Molten Necklace\n£125.00\nIn Stock"},
            {"text": "- [1] price £125.00\n- [2] price £145.00\n- [3] price £95.00"},
            {"target_id": "t1", "tab_id": "tab1", "url": "https://www.missoma.com/p/1", "action_refs": [{"ref": "r1", "role": "button", "name": "Add"}]},
            {"text": "- [10] link Home"},
            {"target_id": "t1", "tab_id": "tab1", "snapshot_format": "semantic_v2", "action_refs": []},
        ]
        signet = Mock()
        signet.observe_capture.return_value = "sha-extract-1"
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20"}

        res = chrome.call(
            "cua_observe",
            {
                "target": "extract",
                "target_id": "t1",
                "tab_id": "tab1",
                "include_text": True,
                "max_text_chars": 200,
                "queries": [{"name": "prices", "css_selector": ".price", "attributes": ["data-price"], "limit": 2}],
                "include_browser_state": True,
            },
            None,
        )
        self.assertEqual(res["mode"], "extract")
        self.assertIn("£125.00", res["text"])
        self.assertEqual(res["extracted"]["prices"]["truncated_to"], 2)
        self.assertEqual(res["extracted"]["prices"]["total_lines"], 3)
        self.assertEqual(res["browser_state"]["url"], "https://www.missoma.com/p/1")
        signet.observe_capture.assert_called_once()
        self.assertEqual(signet.observe_capture.call_args.kwargs["page_id"], "tab:t1:tab1")

        # target='page' with css_selector defaults page_action to query_dom
        p_res = chrome.call("cua_observe", {"target": "page", "css_selector": "a", "attributes": ["href"]}, None)
        self.assertIn("Home", p_res["text"])
        self.assertEqual(
            cua.call_tool.call_args_list[3].args,
            ("page", {"action": "query_dom", "pid": 123, "window_id": 33, "css_selector": "a", "attributes": ["href"]}),
        )

        # target='browser' passes through semantic_v2 / scope_ref / continuation
        chrome.call(
            "cua_observe",
            {"target": "browser", "target_id": "t1", "tab_id": "tab1", "snapshot_format": "semantic_v2", "scope_ref": "c1"},
            None,
        )
        self.assertEqual(
            cua.call_tool.call_args_list[4].args,
            ("get_browser_state", {"target_id": "t1", "tab_id": "tab1", "snapshot_format": "semantic_v2", "scope_ref": "c1"}),
        )

    def test_cua_browser_batch_executes_signet_approved_steps_and_refreshes_observation(self):
        cua = Mock()
        cua.call_tool.side_effect = [
            {"target_id": "t1", "tab_id": "tab1", "action_refs": [{"ref": "r1"}, {"ref": "r2"}, {"ref": "r3"}]},
            {"typed": True},
            {"selected": True},
            {"scrolled": True},
            {"clicked": True},
            {"target_id": "t1", "tab_id": "tab1", "url": "https://shop.example/bag", "action_refs": [{"ref": "r9"}]},
        ]
        signet = Mock()
        signet.observe_capture.side_effect = ["sha-before", "sha-after"]
        signet.verify_lease.return_value = True
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20"}

        chrome.call("cua_observe", {"target": "browser", "target_id": "t1", "tab_id": "tab1", "snapshot_format": "semantic_v2"}, None)
        batch_args = {
            "action": "batch",
            "target_id": "t1",
            "tab_id": "tab1",
            "delay_ms": 0,
            "observe_after": True,
            "steps": [
                {"action": "type", "ref": "r1", "text": "Skye", "replace": True},
                {"action": "select", "ref": "r2", "label": "Medium"},
                {"action": "pointer", "pointer_action": "scroll", "direction": "down", "amount": 200},
                {"action": "wait", "ms": 0},
                {"action": "click", "ref": "r3"},
            ],
        }
        with patch("hermes_browser_mcp.sys.platform", "linux"):
            res = chrome.call("cua_browser", batch_args, None)

        self.assertTrue(res["ok"])
        self.assertEqual(res["completed_steps"], 5)
        self.assertEqual(res["observation"]["url"], "https://shop.example/bag")
        signet.verify_lease.assert_called_once_with("cua_browser", batch_args, "sha-before")
        self.assertEqual(chrome.captured_sha256, "sha-after")
        self.assertEqual(cua.call_tool.call_args_list[1].args[0], "browser_type")
        self.assertEqual(cua.call_tool.call_args_list[2].args[0], "browser_select")
        self.assertEqual(cua.call_tool.call_args_list[3].args, ("browser_pointer", {"target_id": "t1", "tab_id": "tab1", "action": "scroll", "direction": "down", "amount": 200}))
        self.assertEqual(cua.call_tool.call_args_list[4].args, ("browser_click", {"target_id": "t1", "tab_id": "tab1", "ref": "r3", "delivery_mode": "foreground"}))
        self.assertEqual(cua.call_tool.call_args_list[5].args, ("get_browser_state", {"target_id": "t1", "tab_id": "tab1", "snapshot_format": "semantic_v2"}))

    def test_cua_browser_batch_stops_on_error_and_rejects_invalid_or_purchase_batches(self):
        cua = Mock()
        cua.call_tool.side_effect = [
            {"target_id": "t1", "tab_id": "tab1", "action_refs": [{"ref": "r1"}, {"ref": "r2"}]},
            {"typed": True},
            {"error": "element detached"},
        ]
        signet = Mock()
        signet.observe_capture.return_value = "sha-1"
        signet.verify_lease.return_value = True
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20"}

        # Validation rejects raw coords and disallowed actions before touching driver
        for bad in (
            {"action": "batch", "steps": [{"action": "navigate", "url": "https://x.com"}]},
            {"action": "batch", "steps": [{"action": "click"}]},
            {"action": "batch", "steps": [{"action": "pointer", "pointer_action": "drag"}]},
            {"action": "batch", "steps": []},
        ):
            self.assertIn("error", chrome.call("cua_browser", bad, None))
        cua.call_tool.assert_not_called()

        # request_purchase_approval rejects action='batch'
        chrome.call("cua_observe", {"target": "browser", "target_id": "t1", "tab_id": "tab1"}, None)
        pa_err = chrome.call(
            "request_purchase_approval",
            {
                "merchant": "Shop",
                "items": [{"title": "Ring", "quantity": 1}],
                "total_minor": 1000,
                "currency": "GBP",
                "total_display": "£10.00",
                "checkout_action": {"tool": "cua_browser", "args": {"action": "batch", "steps": [{"action": "click", "ref": "r1"}]}},
            },
            None,
        )
        self.assertIn("Invalid cua_browser checkout_action", pa_err["error"])

        # Mid-batch error halts immediately and sets may_have_mutated=True
        chrome.captured = (1, (":20", 33, 123), None)
        chrome.captured_sha256 = "sha-1"
        res = chrome.call(
            "cua_browser",
            {
                "action": "batch",
                "target_id": "t1",
                "tab_id": "tab1",
                "delay_ms": 0,
                "steps": [
                    {"action": "type", "ref": "r1", "text": "Skye"},
                    {"action": "click", "ref": "r2"},
                ],
            },
            None,
        )
        self.assertFalse(res["ok"])
        self.assertEqual(res["completed_steps"], 1)
        self.assertEqual(res["failed_step"], 1)
        self.assertTrue(res["may_have_mutated"])
        self.assertIn("element detached", res["error"])

    def test_orphaned_dead_pid_riptide_viewer_lease_auto_reclaims_cleanly(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bot_dir = home / "bot-desktop"
            bot_dir.mkdir()
            marker = bot_dir / VIEWER_MARKER_NAME
            marker.write_text(json.dumps({
                "viewer_id": "riptide-viewer-42",
                "pid": 999999,
                "started_at": 1700000000.0,
            }), encoding="utf-8")

            stale = SimpleNamespace(holder="human", viewer_id="riptide-viewer-42", epoch=7)
            reclaimed = SimpleNamespace(holder="agent", viewer_id=None, epoch=8)
            lease = Mock(AGENT="agent")
            lease.get.side_effect = [stale, reclaimed, reclaimed, reclaimed, reclaimed]
            chrome = Chrome(home, lease, Mock(), None, self.native, codex_reviewed_input=True)
            chrome.window = Mock(return_value=(":20", 33, 123))

            with patch("hermes_browser_mcp.os.kill", side_effect=ProcessLookupError) as kill_mock:
                result = chrome.call("computer_use", {"action": "capture"}, None)

            self.assertTrue(result["ok"])
            kill_mock.assert_called_once_with(999999, 0)
            lease.release.assert_called_once_with("riptide-viewer-42", profile_key=str(home), epoch=7)
            self.assertFalse(marker.exists())

    def test_live_pid_riptide_viewer_still_raises_human_control(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bot_dir = home / "bot-desktop"
            bot_dir.mkdir()
            marker = bot_dir / VIEWER_MARKER_NAME
            marker.write_text(json.dumps({
                "viewer_id": "riptide-viewer-live",
                "pid": os.getpid(),
                "started_at": 1700000000.0,
            }), encoding="utf-8")

            held = SimpleNamespace(holder="human", viewer_id="riptide-viewer-live", epoch=3)
            lease = Mock(AGENT="agent")
            lease.get.return_value = held
            chrome = Chrome(home, lease, Mock(), None, self.native, codex_reviewed_input=True)
            chrome.window = Mock(return_value=(":20", 33, 123))

            with patch("hermes_browser_mcp.os.kill", return_value=None) as kill_mock:
                result = chrome.call("computer_use", {"action": "capture"}, None)

            self.assertEqual(result["code"], "human_has_control")
            kill_mock.assert_called_once_with(os.getpid(), 0)
            lease.release.assert_not_called()
            self.assertTrue(marker.exists())
            chrome.window.assert_not_called()

    def test_foreign_viewer_without_matching_marker_still_raises_human_control(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bot_dir = home / "bot-desktop"
            bot_dir.mkdir()
            marker = bot_dir / VIEWER_MARKER_NAME

            # Case 1: No riptide-viewer.json marker at all (e.g. Hermes Desktop / Web UI human).
            held = SimpleNamespace(holder="human", viewer_id="hermes-web-ui-9", epoch=5)
            lease = Mock(AGENT="agent")
            lease.get.return_value = held
            chrome = Chrome(home, lease, Mock(), None, self.native, codex_reviewed_input=True)
            chrome.window = Mock(return_value=(":20", 33, 123))

            res_missing = chrome.call("computer_use", {"action": "capture"}, None)
            self.assertEqual(res_missing["code"], "human_has_control")
            lease.release.assert_not_called()

            # Case 2: Stale marker exists for a different viewer_id than current lease holder.
            marker.write_text(json.dumps({
                "viewer_id": "old-riptide-viewer-1",
                "pid": 999999,
                "started_at": 1700000000.0,
            }), encoding="utf-8")
            with patch("hermes_browser_mcp.os.kill", side_effect=ProcessLookupError) as kill_mock:
                res_mismatch = chrome.call("computer_use", {"action": "capture"}, None)

            self.assertEqual(res_mismatch["code"], "human_has_control")
            kill_mock.assert_not_called()
            lease.release.assert_not_called()
            self.assertTrue(marker.exists())

    def test_concurrent_takeover_during_reclaim_still_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bot_dir = home / "bot-desktop"
            bot_dir.mkdir()
            marker = bot_dir / VIEWER_MARKER_NAME
            marker.write_text(json.dumps({
                "viewer_id": "riptide-viewer-old",
                "pid": 999999,
                "started_at": 1700000000.0,
            }), encoding="utf-8")

            stale = SimpleNamespace(holder="human", viewer_id="riptide-viewer-old", epoch=7)
            new_human = SimpleNamespace(holder="human", viewer_id="hermes-web-ui-new", epoch=8)
            lease = Mock(AGENT="agent")
            lease.get.side_effect = [stale, new_human]
            chrome = Chrome(home, lease, Mock(), None, self.native, codex_reviewed_input=True)
            chrome.window = Mock(return_value=(":20", 33, 123))

            with patch("hermes_browser_mcp.os.kill", side_effect=ProcessLookupError):
                res = chrome.call("computer_use", {"action": "capture"}, None)

            self.assertEqual(res["code"], "human_has_control")
            lease.release.assert_called_once_with("riptide-viewer-old", profile_key=str(home), epoch=7)
            chrome.window.assert_not_called()

    def test_signet_verify_lease_surfaces_judge_rejection_reason(self):
        client = SignetBrowserClient("http://127.0.0.1:8787", None, "/profile")
        client._post = Mock(
            return_value={
                "valid": False,
                "decision": "ask",
                "stage": "browser_judge:agy-cli",
                "reason": "Agent Signet browser judge returned 'ask' (browser_judge:agy-cli): Pay Now requires Face ID approval.",
            }
        )
        self.assertFalse(client.verify_lease("cua_browser", {"action": "click", "ref": "b1"}, "sha-1"))
        self.assertIn("Pay Now requires Face ID approval.", client.last_verify_reason)

        cua = Mock()
        cua.call_tool.return_value = {"target_id": "t1", "tab_id": "tab1", "url": "https://example.com/checkout"}
        client.observe_capture = Mock(return_value="sha-1")
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=client, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20"}

        chrome.call("cua_observe", {"target": "browser", "target_id": "t1", "tab_id": "tab1"}, None)
        denied = chrome.call("cua_browser", {"action": "click", "target_id": "t1", "tab_id": "tab1", "ref": "b1"}, None)
        self.assertIn("not approved by Agent Signet", denied["error"])
        self.assertIn("Pay Now requires Face ID approval.", denied["error"])

    def test_cua_desktop_batch_and_single_observe_after_and_fast_path_env(self):
        cua = Mock()
        cua.call_tool.side_effect = [
            {"window_id": 33, "pid": 123, "snapshot_id": "s00000001", "tree_markdown": '- [1] AXTextField "Search"\n- [2] AXButton "Go"'},
            {"ok": True, "completed": 3, "observe": {"window_id": 33, "snapshot_id": "s00000002", "tree_markdown": '- [3] AXButton "Next"'}},
            {"ok": True, "clicked": "s00000002:3"},
            {"window_id": 33, "pid": 123, "snapshot_id": "s00000003", "tree_markdown": '+ [4] AXStaticText "Done"'},
        ]
        signet = Mock()
        signet.observe_capture.side_effect = ["sha-d1", "sha-d2", "sha-d3"]
        signet.verify_lease.return_value = True
        chrome = Chrome(
            "/profile", self.lease, Mock(), None, self.native,
            codex_reviewed_input=False, signet_reviewed_input=True, signet_client=signet, cua_driver=cua,
        )
        chrome.window = Mock(return_value=(":20", 33, 123))
        chrome._last_desktop_env = {"DISPLAY": ":20"}

        # Invalid desktop batches are rejected fail-closed before touching driver
        for bad in (
            {"action": "batch", "steps": []},
            {"action": "batch", "steps": [{"action": "click", "x": 10, "y": 20}]},
            {"action": "batch", "steps": [{"action": "press_key", "key": "Return"}]},
            {"action": "batch", "steps": [{"action": "hotkey", "keys": ["cmd", "v"]}]},
        ):
            self.assertIn("error", chrome.call("cua_desktop", bad, None))
        cua.call_tool.assert_not_called()

        # Observe window -> run grounded cua_desktop batch -> chain directly to single cua_desktop with observe_after=True
        chrome.call("cua_observe", {"target": "window", "include_screenshot": False}, None)
        batch_args = {
            "action": "batch",
            "observe_after": True,
            "steps": [
                {"action": "set_value", "element_token": "s00000001:1", "value": "filter"},
                {"action": "press_key", "key": "Tab"},
                {"action": "click", "element_token": "s00000001:2"},
            ],
        }
        res = chrome.call("cua_desktop", batch_args, None)
        self.assertTrue(res["ok"])
        self.assertEqual(chrome.captured_sha256, "sha-d2")
        rs_call = cua.call_tool.call_args_list[1]
        self.assertEqual(rs_call.args[0], "run_steps")
        self.assertEqual(rs_call.args[1]["steps"][0]["args"].get("post_action_wait"), "none")
        self.assertEqual(rs_call.args[1]["observe"], {"include_screenshot": False})

        # Chain immediately to single click with observe_after=True (uses since='latest' diff read)
        res2 = chrome.call("cua_desktop", {"action": "click", "element_token": "s00000002:3", "observe_after": True}, None)
        self.assertTrue(res2["ok"])
        self.assertEqual(res2["observation"]["snapshot_id"], "s00000003")
        self.assertEqual(chrome.captured_sha256, "sha-d3")
        self.assertEqual(
            cua.call_tool.call_args_list[3].args,
            ("get_window_state", {"pid": 123, "window_id": 33, "include_screenshot": False, "since": "latest"}),
        )

        # request_purchase_approval rejects cua_desktop action='batch'
        pa_err = chrome.call(
            "request_purchase_approval",
            {
                "merchant": "Shop",
                "items": [{"title": "Ring", "quantity": 1}],
                "total_minor": 1000,
                "currency": "GBP",
                "total_display": "£10.00",
                "checkout_action": {"tool": "cua_desktop", "args": {"action": "batch", "steps": [{"action": "click", "element_token": "s00000003:4"}]}},
            },
            None,
        )
        self.assertIn("Invalid cua_desktop checkout_action", pa_err["error"])

    def test_cua_driver_client_sets_fast_path_env_by_default(self):
        import stat
        import sys

        with tempfile.TemporaryDirectory() as tmp:
            fake_bin = Path(tmp) / "fake-cua-fast-path"
            fake_bin.write_text(
                f"#!{sys.executable}\n"
                "import json, os, sys\n"
                "for line in sys.stdin:\n"
                "    msg = json.loads(line)\n"
                "    if msg.get('method') == 'initialize':\n"
                "        print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'protocolVersion': '2024-11-05'}}), flush=True)\n"
                "    elif msg.get('method') == 'tools/call':\n"
                "        out = {'fast_path': os.environ.get('CUA_DRIVER_FAST_PATH', '')}\n"
                "        print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'content': [{'type': 'text', 'text': json.dumps(out)}]}}), flush=True)\n",
                encoding="utf-8",
            )
            fake_bin.chmod(fake_bin.stat().st_mode | stat.S_IXUSR)
            client = CuaDriverClient(fake_bin, timeout=5.0)
            try:
                res = client.call_tool("get_config", {}, env={"DISPLAY": ":20"})
                self.assertEqual(res["fast_path"], "on")
            finally:
                client.close()

    def test_signet_browser_client_keepalive_reuses_http_connection(self):
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from threading import Thread

        seen_ports = []

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_POST(self):
                seen_ports.append(self.client_address[1])
                length = int(self.headers.get("Content-Length") or "0")
                _ = self.rfile.read(length)
                body = json.dumps({"ok": True, "capture_sha256": "sha-ka", "valid": True}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        t = Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        t.start()
        try:
            with patch.dict(os.environ, {"SIGNET_TOKEN": "tok-test"}):
                client = SignetBrowserClient(f"http://127.0.0.1:{port}", None, "/profile")
                try:
                    self.assertEqual(client.observe_capture({"window_id": 1}), "sha-ka")
                    self.assertTrue(client.verify_lease("cua_browser", {"action": "click"}, "sha-ka"))
                    self.assertEqual(len(seen_ports), 2)
                    self.assertEqual(seen_ports[0], seen_ports[1])
                finally:
                    client.close()
        finally:
            srv.shutdown()
            srv.server_close()
            t.join(timeout=2.0)

    def test_x1_004_and_x1_005_purchase_recapture_uses_live_browser_state_with_url_and_fresh_sha(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / "bot-desktop").mkdir()

            observed_calls = []
            consumed_calls = []

            class _SignetTracking:
                def __init__(self, shas):
                    self._shas = list(shas)

                def observe_capture(self, result, *, page_id="default"):
                    observed_calls.append((page_id, result))
                    return self._shas.pop(0)

                def create_purchase_mandate(self, payload):
                    return {
                        "mandate_id": "pm_browsercap00001",
                        "mandate_sha256": "a" * 64,
                        "verification_code": "AAAA-BBBB",
                        "merchant": payload["merchant"],
                        "total_display": payload["total_display"],
                        "grounded_url": "https://shop.example/checkout",
                        "grounded_origin": "https://shop.example",
                    }, None

                def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                    consumed_calls.append((mandate_id, capture_sha256, action_tool, action_args))
                    return True, "ok", {
                        "mandate_id": mandate_id,
                        "mandate_sha256": "a" * 64,
                        "capture_sha256": capture_sha256,
                        "verification_code": "AAAA-BBBB",
                        "merchant": "Shop",
                        "total_display": "£42.00",
                        "grounded_url": "https://shop.example/checkout",
                        "grounded_origin": "https://shop.example",
                        "action": {
                            "tool_name": "cua_browser",
                            "tool_args": {
                                "action": "click",
                                "target_id": "bt-1",
                                "tab_id": "tab-1",
                                "ref": "r-order",
                            },
                        },
                    }

            # 1) X1-004: wait_for_approval=True MUST recapture live browser viewport + URL before consume
            cua_blocking = Mock()
            cua_blocking.call_tool.side_effect = [
                {
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "url": "https://shop.example/checkout",
                    "screenshot": {"data": "dHVybjE="},
                    "refs": [{"ref": "r-order", "role": "button", "name": "Place order", "actions": ["click"]}],
                },
                {
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "url": "https://shop.example/checkout",
                    "screenshot": {"data": "dHVybjItbGl2ZQ=="},
                },
                {"ok": True, "clicked": "r-order"},
            ]
            signet_blocking = _SignetTracking(["sha-turn1-stale", "sha-turn2-fresh"])
            chrome_blocking = Chrome(
                home, self.lease, Mock(), None, self.native,
                signet_reviewed_input=True, signet_client=signet_blocking, cua_driver=cua_blocking,
            )
            chrome_blocking.window = Mock(return_value=(":20", 33, 123))
            chrome_blocking._last_desktop_env = {"DISPLAY": ":20"}

            chrome_blocking.perform(
                "cua_observe",
                {"target": "browser", "target_id": "bt-1", "tab_id": "tab-1", "include_screenshot": True},
                None,
            )
            res_block = chrome_blocking.perform(
                "request_purchase_approval",
                {
                    "merchant": "Shop",
                    "items": [{"title": "Kettle", "quantity": 1}],
                    "total_minor": 4200,
                    "currency": "GBP",
                    "total_display": "£42.00",
                    "wait_for_approval": True,
                    "checkout_action": {
                        "tool": "cua_browser",
                        "args": {"action": "click", "target_id": "bt-1", "tab_id": "tab-1", "ref": "r-order"},
                    },
                },
                lambda _form: {"action": "accept", "content": {"purchase": "Approve purchase: pm_browsercap00001"}},
            )
            self.assertEqual(res_block["status"], "approved_and_executed", res_block)
            self.assertEqual(cua_blocking.call_tool.call_args_list[1].args[0], "get_browser_state")
            self.assertTrue(cua_blocking.call_tool.call_args_list[1].args[1]["include_screenshot"])
            self.assertEqual(observed_calls[-1][0], "tab:bt-1:tab-1")
            self.assertEqual(observed_calls[-1][1]["url"], "https://shop.example/checkout")
            # Consume MUST receive fresh recaptured SHA, NOT stale Turn-1 SHA
            self.assertEqual(consumed_calls[-1][1], "sha-turn2-fresh")
            self.assertNotEqual(consumed_calls[-1][1], "sha-turn1-stale")

            # 2) X1-005: Turn-2 execute_approved_purchase recaptures via get_browser_state (preserving url)
            observed_calls.clear()
            consumed_calls.clear()
            cua_turn1 = Mock()
            cua_turn1.call_tool.return_value = {
                "target_id": "bt-1",
                "tab_id": "tab-1",
                "url": "https://shop.example/checkout",
                "screenshot": {"data": "dHVybjE="},
                "refs": [{"ref": "r-order", "role": "button", "name": "Place order", "actions": ["click"]}],
            }
            signet_async = _SignetTracking(["sha-async-turn1", "sha-async-turn2-live"])
            chrome_t1 = Chrome(
                home, self.lease, Mock(), None, self.native,
                signet_reviewed_input=True, signet_client=signet_async, cua_driver=cua_turn1,
            )
            chrome_t1.window = Mock(return_value=(":20", 33, 123))
            chrome_t1._last_desktop_env = {"DISPLAY": ":20"}
            chrome_t1.perform(
                "cua_observe",
                {"target": "browser", "target_id": "bt-1", "tab_id": "tab-1", "include_screenshot": True},
                None,
            )
            res_req = chrome_t1.perform(
                "request_purchase_approval",
                {
                    "merchant": "Shop",
                    "items": [{"title": "Kettle", "quantity": 1}],
                    "total_minor": 4200,
                    "currency": "GBP",
                    "total_display": "£42.00",
                    "checkout_action": {
                        "tool": "cua_browser",
                        "args": {"action": "click", "target_id": "bt-1", "tab_id": "tab-1", "ref": "r-order"},
                    },
                },
                None,
            )
            self.assertEqual(res_req["status"], "awaiting_approval")

            cua_turn2 = Mock()
            cua_turn2.call_tool.side_effect = [
                {
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "url": "https://shop.example/checkout",
                    "screenshot": {"data": "bGl2ZS12aWV3cG9ydA=="},
                },
                {"ok": True, "clicked": "r-order"},
            ]
            chrome_t2 = Chrome(
                home, self.lease, Mock(), None, self.native,
                signet_reviewed_input=True, signet_client=signet_async, cua_driver=cua_turn2,
            )
            chrome_t2.window = Mock(return_value=(":20", 33, 123))
            chrome_t2._last_desktop_env = {"DISPLAY": ":20"}
            res_exec = chrome_t2.perform("execute_approved_purchase", {"mandate_id": "pm_browsercap00001"}, None)
            self.assertEqual(res_exec["status"], "approved_and_executed", res_exec)
            self.assertEqual(cua_turn2.call_tool.call_args_list[0].args[0], "get_browser_state")
            self.assertEqual(observed_calls[-1][0], "tab:bt-1:tab-1")
            self.assertEqual(observed_calls[-1][1]["url"], "https://shop.example/checkout")
            self.assertEqual(consumed_calls[-1][1], "sha-async-turn2-live")
