"""Unit tests for Host purchase approval bridge, ssh_acp routing, and MCP checkout gating."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import sys
import threading
import unittest

HOST_DIR = Path(__file__).resolve().parent
if str(HOST_DIR) not in sys.path:
    sys.path.insert(0, str(HOST_DIR))

import hermes_browser_mcp
import purchase_approval
import ssh_acp


class _MockSignetServer:
    def __init__(self) -> None:
        self.admin_token = "asig_admin_test_token_12345"
        self.mandate = {
            "mandate_id": "pm_testmandate123456",
            "mandate_sha256": "a" * 64,
            "verification_code": "AAAA-AAAA",
            "status": "pending",
            "merchant": "Amazon UK",
            "grounded_url": "https://www.amazon.co.uk/checkout",
            "grounded_origin": "https://www.amazon.co.uk",
            "items": [{"title": "AeroPress", "quantity": 1, "unit_price": "£34.99"}],
            "total_minor": 3499,
            "currency": "GBP",
            "total_display": "£34.99",
            "shipping_address": "10 Downing Street",
            "payment_method": "Visa •••• 4242",
            "created_at": 1700000000,
            "expires_at": 1700000180,
            "screenshot_b64": "aGVsbG8=",
            "screenshot_mime": "image/png",
        }
        self.last_approve_body = None
        parent = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):  # noqa: A002
                pass

            def _auth_ok(self):
                return self.headers.get("Authorization") == f"Bearer {parent.admin_token}"

            def _send(self, code, obj):
                raw = json.dumps(obj).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):  # noqa: N802
                if not self._auth_ok():
                    self._send(401, {"error": "unauthorized"})
                    return
                if self.path.startswith("/admin/api/purchases/mandates/pm_testmandate123456"):
                    self._send(200, {"mandate": parent.mandate})
                    return
                self._send(404, {"error": "not found"})

            def do_POST(self):  # noqa: N802
                if not self._auth_ok():
                    self._send(401, {"error": "unauthorized"})
                    return
                length = int(self.headers.get("Content-Length") or "0")
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length else {}
                if self.path == "/admin/api/purchases/mandates/pm_testmandate123456/approve":
                    parent.last_approve_body = body
                    parent.mandate["status"] = "approved"
                    self._send(200, {"mandate": parent.mandate})
                    return
                if self.path == "/admin/api/purchases/mandates/pm_testmandate123456/decline":
                    parent.mandate["status"] = "declined"
                    self._send(200, {"mandate": parent.mandate})
                    return
                self._send(404, {"error": "not found"})

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        self.thread.start()

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2.0)


class _FakeDesktop:
    def __init__(self) -> None:
        self.touched = 0

    def touch_activity(self) -> None:
        self.touched += 1


class _FakeSignetClient:
    def __init__(self, *, consume_ok: bool) -> None:
        self.consume_ok = consume_ok
        self.created_payloads = []
        self.consumed_calls = []

    def create_purchase_mandate(self, payload):
        self.created_payloads.append(payload)
        return {
            "mandate_id": "pm_testmandate123456",
            "mandate_sha256": "b" * 64,
            "verification_code": "BBBB-BBBB",
            "merchant": payload["merchant"],
            "total_display": payload["total_display"],
        }, None

    def observe_capture(self, result, *, page_id="default"):
        return "deadbeef" * 4

    def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
        self.consumed_calls.append((mandate_id, capture_sha256, action_tool, action_args))
        if self.consume_ok:
            return True, "ok", {
                "mandate_id": mandate_id,
                "mandate_sha256": "b" * 64,
                "verification_code": "BBBB-BBBB",
                "merchant": "Amazon UK",
                "total_display": "£34.99",
                "action": {
                    "tool_name": "cua_browser",
                    "tool_args": {"action": "click", "ref": "place-order-btn"},
                },
            }
        return False, "Purchase mandate is 'declined', not approved.", None


class _FakeCuaDriver:
    def __init__(self) -> None:
        self.calls = []

    def call_tool(self, tool_name, arguments, *, env):
        self.calls.append((tool_name, arguments))
        return {"ok": True, "clicked": arguments.get("ref")}


class TestPurchaseApprovalHost(unittest.TestCase):
    def test_purchase_bridge_read_and_decide(self) -> None:
        mock = _MockSignetServer()
        try:
            cfg = purchase_approval.PurchaseBridgeConfig(
                base_url=f"http://127.0.0.1:{mock.port}",
                admin_token=mock.admin_token,
            )
            read_res = purchase_approval.read_purchase_sync(cfg, "pm_testmandate123456")
            self.assertTrue(read_res["ok"], read_res)
            self.assertEqual(read_res["mandate"]["merchant"], "Amazon UK")
            self.assertEqual(read_res["mandate"]["totalDisplay"], "£34.99")
            self.assertEqual(read_res["mandate"]["screenshotBase64"], "aGVsbG8=")

            dec_res = purchase_approval.decide_purchase_sync(
                cfg,
                mandate_id="pm_testmandate123456",
                decision="approve",
                mandate_sha256="a" * 64,
                signature_b64="c2ln",
                public_key_b64="cHVi",
                device_id="iphone-1",
                auth_method="face_id_secure_enclave",
            )
            self.assertTrue(dec_res["ok"], dec_res)
            self.assertEqual(dec_res["status"], "approved")
            self.assertEqual(mock.last_approve_body["mandate_sha256"], "a" * 64)
            self.assertEqual(mock.last_approve_body["signature_b64"], "c2ln")
        finally:
            mock.close()

    def test_ssh_acp_admitted_and_capabilities(self) -> None:
        self.assertTrue(ssh_acp.admitted(
            {"jsonrpc": "2.0", "id": 1, "method": ssh_acp.PURCHASE_READ, "params": {"mandateId": "pm_testmandate123456"}},
            "/root/.hermes", set(),
        ))
        self.assertFalse(ssh_acp.admitted(
            {"jsonrpc": "2.0", "id": 1, "method": ssh_acp.PURCHASE_READ, "params": {"mandateId": "../bad"}},
            "/root/.hermes", set(),
        ))
        self.assertTrue(ssh_acp.admitted(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": ssh_acp.PURCHASE_DECIDE,
                "params": {
                    "mandateId": "pm_testmandate123456",
                    "decision": "approve",
                    "mandateSha256": "a" * 64,
                    "signatureBase64": "c2ln",
                    "publicKeyBase64": "cHVi",
                    "deviceId": "iphone",
                    "authMethod": "face_id_secure_enclave",
                },
            },
            "/root/.hermes", set(),
        ))
        self.assertFalse(ssh_acp.admitted(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": ssh_acp.PURCHASE_DECIDE,
                "params": {"mandateId": "pm_testmandate123456", "decision": "invalid"},
            },
            "/root/.hermes", set(),
        ))

        init_pkt = {"jsonrpc": "2.0", "id": 0, "result": {"protocolVersion": 1, "agentCapabilities": {}}}
        self.assertTrue(ssh_acp.advertise_host_capabilities(init_pkt, purchase_enabled=True))
        self.assertEqual(init_pkt["result"]["agentCapabilities"]["_meta"]["riptide.app/purchase-approval"], 1)

    def test_mcp_request_purchase_approval_fail_closed_and_executes_when_approved(self) -> None:
        def make_chrome(signet_client):
            chrome = hermes_browser_mcp.Chrome(
                home=Path("/tmp"),
                lease=None,
                desktop=_FakeDesktop(),
                placement=None,
                native=None,
                signet_reviewed_input=True,
                signet_client=signet_client,
                cua_driver=_FakeCuaDriver(),
            )
            chrome.epoch = lambda: 1
            chrome.window = lambda epoch, **kw: (":1", 42, 999)
            chrome._last_desktop_env = {"DISPLAY": ":1"}
            return chrome

        order_args = {
            "merchant": "Amazon UK",
            "items": [{"title": "AeroPress", "quantity": 1, "unit_price": "£34.99"}],
            "total_minor": 3499,
            "currency": "GBP",
            "total_display": "£34.99",
            "checkout_action": {
                "tool": "cua_browser",
                "args": {"action": "click", "ref": "place-order-btn"},
            },
        }

        # 1. Refuses without a fresh capture
        chrome = make_chrome(_FakeSignetClient(consume_ok=True))
        res_no_cap = chrome.perform("request_purchase_approval", order_args, lambda form: {"action": "accept"})
        self.assertIn("error", res_no_cap)
        self.assertEqual(chrome.cua_driver.calls, [])

        # 2. Default non-blocking request_purchase_approval returns purchase_block immediately without clicking
        signet_async = _FakeSignetClient(consume_ok=True)
        chrome_async = make_chrome(signet_async)
        chrome_async.captured = (1, (":1", 42, 999), None)
        chrome_async.captured_sha256 = "deadbeef" * 4
        res_async = chrome_async.perform("request_purchase_approval", order_args, lambda form: None)
        self.assertEqual(res_async["status"], "awaiting_approval", res_async)
        self.assertIn("```purchase-approval", res_async["purchase_block"])
        self.assertIn("pm_testmandate123456", res_async["purchase_block"])
        self.assertEqual(chrome_async.cua_driver.calls, [])

        # 2b. execute_approved_purchase verifies live capture + consumes + executes exact signed action
        res_exec = chrome_async.perform("execute_approved_purchase", {"mandate_id": "pm_testmandate123456"}, None)
        self.assertEqual(res_exec["status"], "approved_and_executed", res_exec)
        self.assertEqual(chrome_async.cua_driver.calls[0][0], "get_window_state")
        self.assertEqual(chrome_async.cua_driver.calls[1][0], "browser_click")
        self.assertEqual(chrome_async.cua_driver.calls[1][1]["ref"], "place-order-btn")

        # 2c. execute_approved_purchase fails closed if not approved
        chrome_unapproved = make_chrome(_FakeSignetClient(consume_ok=False))
        res_unapp = chrome_unapproved.perform("execute_approved_purchase", {"mandate_id": "pm_testmandate123456"}, None)
        self.assertEqual(res_unapp["status"], "not_executed")
        self.assertEqual(len(chrome_unapproved.cua_driver.calls), 1)  # only get_window_state, no click

        # 3. Blocking mode (wait_for_approval=True) recaptures live state and fails closed when Signet rejects
        blocking_args = {**order_args, "wait_for_approval": True}
        chrome_declined = make_chrome(_FakeSignetClient(consume_ok=False))
        chrome_declined.captured = (1, (":1", 42, 999), None)
        chrome_declined.captured_sha256 = "deadbeef" * 4
        res_declined = chrome_declined.perform(
            "request_purchase_approval",
            blocking_args,
            lambda form: {"action": "accept", "content": {"purchase": "Approve purchase: pm_testmandate123456"}},
        )
        self.assertEqual(res_declined["status"], "declined")
        self.assertEqual([name for name, _ in chrome_declined.cua_driver.calls], ["get_window_state"])

        # 4. Blocking mode recaptures live state, consumes via Signet -> executes exact checkout click once
        signet_ok = _FakeSignetClient(consume_ok=True)
        chrome_ok = make_chrome(signet_ok)
        chrome_ok.captured = (1, (":1", 42, 999), None)
        chrome_ok.captured_sha256 = "deadbeef" * 4
        elicited = []

        def fake_elicit(form):
            elicited.append(form)
            return {"action": "accept", "content": {"purchase": "Approve purchase: pm_testmandate123456"}}

        res_ok = chrome_ok.perform("request_purchase_approval", blocking_args, fake_elicit)
        self.assertEqual(res_ok["status"], "approved_and_executed", res_ok)
        self.assertEqual(res_ok["verification_code"], "BBBB-BBBB")
        self.assertEqual(len(elicited), 1)
        self.assertEqual(
            elicited[0]["requestedSchema"]["properties"]["purchase"]["enum"],
            ["Approve purchase: pm_testmandate123456"],
        )
        self.assertEqual([name for name, _ in chrome_ok.cua_driver.calls], ["get_window_state", "browser_click"])
        self.assertEqual(chrome_ok.cua_driver.calls[1][1]["ref"], "place-order-btn")

    def test_prefers_handoff_socket_over_elicit_when_both_available(self) -> None:
        import os
        import socket as sock_mod
        import tempfile
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            sock_path = str(Path(td) / "s")
            received = []
            srv = sock_mod.socket(sock_mod.AF_UNIX, sock_mod.SOCK_STREAM)
            srv.bind(sock_path)
            srv.listen(4)

            def serve_one():
                conn, _ = srv.accept()
                data = conn.recv(4096).decode("utf-8").strip()
                received.append(json.loads(data))
                conn.sendall(b'{"accepted": true}\n')
                conn.close()

            thread = threading.Thread(target=serve_one, daemon=True)
            thread.start()
            elicit_called = []

            def fail_elicit(_form):
                elicit_called.append(True)
                return None

            try:
                with mock.patch.dict(
                    os.environ,
                    {
                        hermes_browser_mcp.HANDOFF_SOCKET_ENV: sock_path,
                        hermes_browser_mcp.HANDOFF_TOKEN_ENV: "tok123",
                    },
                ):
                    self.assertTrue(
                        hermes_browser_mcp.ask_purchase_approval(
                            fail_elicit, "pm_testmandate123456", "Approve £125.00 purchase at Missoma UK"
                        )
                    )
            finally:
                thread.join(timeout=2)
                srv.close()

            self.assertEqual(elicit_called, [])
            self.assertEqual(len(received), 1)
            self.assertEqual(received[0]["kind"], "purchase_approval")
            self.assertEqual(received[0]["mandate_id"], "pm_testmandate123456")

    def test_attention_surfaces_purchase_summary_preview_in_push_notification(self) -> None:
        import hermes_attention

        event = {
            "type": "clarify.request",
            "payload": {
                "prompt_id": "abc123",
                "question": "Approve £125.00 purchase at Missoma UK",
                "choices": ["Approve purchase: pm_testmandate123456"],
            },
        }
        self.assertEqual(
            hermes_attention.attention(event),
            ("input", "abc123", "active", "Approve £125.00 purchase at Missoma UK"),
        )

    def _make_scripted_chrome(self, *, home: Path, signet_client, cua_driver):
        chrome = hermes_browser_mcp.Chrome(
            home=home,
            lease=None,
            desktop=_FakeDesktop(),
            placement=None,
            native=None,
            signet_reviewed_input=True,
            signet_client=signet_client,
            cua_driver=cua_driver,
        )
        chrome.epoch = lambda: 1
        chrome.window = lambda epoch, **kw: (":1", 42, 999)
        chrome._last_desktop_env = {"DISPLAY": ":1"}
        return chrome

    def test_cross_turn_cua_browser_ref_rebind_prepare_snapshot_click_and_single_use_cleanup(self) -> None:
        import os
        import stat
        import tempfile
        from unittest import mock

        class _ScriptedDriver:
            def __init__(self, responses):
                self._responses = list(responses)
                self.calls = []

            def call_tool(self, tool_name, arguments, *, env):
                self.calls.append((tool_name, dict(arguments)))
                return self._responses.pop(0)

        class _SignetForAction:
            def __init__(self, *, action_tool, action_args, grounded_url, grounded_origin):
                self.action_tool = action_tool
                self.action_args = action_args
                self.grounded_url = grounded_url
                self.grounded_origin = grounded_origin

            def observe_capture(self, result, *, page_id="default"):
                return "cafe1234" * 8

            def create_purchase_mandate(self, payload):
                return {
                    "mandate_id": "pm_crossturnref001",
                    "mandate_sha256": "c" * 64,
                    "verification_code": "CCCC-CCCC",
                    "merchant": payload["merchant"],
                    "total_display": payload["total_display"],
                    "grounded_url": self.grounded_url,
                    "grounded_origin": self.grounded_origin,
                }, None

            def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                return True, "ok", {
                    "mandate_id": mandate_id,
                    "mandate_sha256": "c" * 64,
                    "capture_sha256": "cafe1234" * 8,
                    "verification_code": "CCCC-CCCC",
                    "merchant": "Amazon UK",
                    "total_display": "£34.99",
                    "grounded_url": self.grounded_url,
                    "grounded_origin": self.grounded_origin,
                    "action": {
                        "tool_name": self.action_tool,
                        "tool_args": dict(self.action_args),
                    },
                }

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            bot_dir = home / "bot-desktop"
            bot_dir.mkdir()
            bindings_dir = bot_dir / "purchase-bindings"
            bindings_dir.mkdir(mode=0o700)
            stale_file = bindings_dir / "pm_expiredstale001.json"
            stale_file.write_text(json.dumps({"mandate_id": "pm_expiredstale001", "expires_at": 1.0}), encoding="utf-8")

            checkout_args = {
                "action": "click",
                "target_id": "bt-turn1",
                "tab_id": "tab-turn1",
                "session": "shop-sess",
                "ref": "p1:7",
            }
            signet = _SignetForAction(
                action_tool="cua_browser",
                action_args=checkout_args,
                grounded_url="https://www.amazon.co.uk/gp/buy/spc",
                grounded_origin="https://www.amazon.co.uk",
            )

            # Turn 1: bind + ToolContent snapshot (with screenshot + JSON structuredContent) + request_purchase_approval
            turn1_snapshot_tc = hermes_browser_mcp.ToolContent([
                {"type": "text", "text": "semantic snapshot p1"},
                {"type": "image", "mimeType": "image/png", "data": "iVBORw0KGgo="},
                {
                    "type": "text",
                    "text": json.dumps({
                        "target_id": "bt-turn1",
                        "tab_id": "tab-turn1",
                        "snapshot_format": "semantic_v2",
                        "refs": [
                            {"ref": "p1:2", "role": "link", "name": "Back to basket", "frame": "main", "actions": ["click"]},
                            {"ref": "p1:7", "role": "button", "name": "Place your order", "frame": "main", "actions": ["click"]},
                        ],
                    }),
                },
            ])
            driver1 = _ScriptedDriver([
                {
                    "status": "ok",
                    "target_id": "bt-turn1",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [
                        {"tab_id": "tab-other", "url": "https://news.ycombinator.com", "active": False},
                        {"tab_id": "tab-turn1", "url": "https://www.amazon.co.uk/gp/buy/spc", "active": True},
                    ],
                },
                turn1_snapshot_tc,
            ])
            chrome1 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver1)
            chrome1.perform("cua_observe", {"target": "browser", "session": "shop-sess"}, None)
            chrome1.perform(
                "cua_observe",
                {
                    "target": "browser",
                    "target_id": "bt-turn1",
                    "tab_id": "tab-turn1",
                    "session": "shop-sess",
                    "snapshot_format": "semantic_v2",
                    "query": "Place your order",
                    "include_screenshot": True,
                },
                None,
            )
            req_res = chrome1.perform(
                "request_purchase_approval",
                {
                    "merchant": "Amazon UK",
                    "items": [{"title": "AeroPress", "quantity": 1, "unit_price": "£34.99"}],
                    "total_minor": 3499,
                    "currency": "GBP",
                    "total_display": "£34.99",
                    "checkout_action": {"tool": "cua_browser", "args": checkout_args},
                },
                None,
            )
            self.assertEqual(req_res["status"], "awaiting_approval", req_res)

            # Sidecar persisted with 0o600 permissions, expired stale file pruned
            sidecar = bindings_dir / "pm_crossturnref001.json"
            self.assertTrue(sidecar.is_file())
            self.assertFalse(stale_file.exists())
            self.assertEqual(stat.S_IMODE(os.stat(sidecar).st_mode), 0o600)
            saved = json.loads(sidecar.read_text("utf-8"))
            self.assertEqual(saved["mandate_id"], "pm_crossturnref001")
            self.assertEqual(saved["mandate_sha256"], "c" * 64)
            self.assertEqual(saved["capture_sha256"], "cafe1234" * 8)
            self.assertEqual(saved["ref"], "p1:7")
            self.assertEqual(saved["url"], "https://www.amazon.co.uk/gp/buy/spc")
            self.assertEqual(saved["ref_descriptor"]["name"], "Place your order")
            self.assertEqual(saved["ref_descriptor"]["query"], "Place your order")
            self.assertEqual(saved["ref_descriptor"]["snapshot_format"], "semantic_v2")

            # Turn 2: brand-new Chrome instance and fresh cua-driver process
            driver2 = _ScriptedDriver([
                {
                    "target_id": "bt-turn1",
                    "tab_id": "tab-turn1",
                    "url": "https://www.amazon.co.uk/gp/buy/spc",
                    "screenshot": {"data": "iVBORw0KGgo="},
                },
                {
                    "effect": "refused",
                    "error": {"code": "invalid_target", "message": "target bt-turn1 is not a live binding in this session"},
                },
                {
                    "effect": "refused",
                    "error": {"code": "browser_requires_setup", "message": "attach browser first"},
                    "detail": {"next_call": {"tool": "browser_prepare"}},
                },
                {"status": "ok", "prepared": True},
                {
                    "status": "ok",
                    "target_id": "bt-turn2",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [
                        {"tab_id": "tab-other2", "url": "https://news.ycombinator.com", "active": False},
                        {"tab_id": "tab-turn2", "url": "https://www.amazon.co.uk/gp/buy/spc", "active": True},
                    ],
                },
                {
                    "target_id": "bt-turn2",
                    "tab_id": "tab-turn2",
                    "url": "https://www.amazon.co.uk/gp/buy/spc",
                    "snapshot_format": "semantic_v2",
                    "refs": [
                        {"ref": "p1:1", "role": "link", "name": "Back to basket", "frame": "main", "actions": ["click"]},
                        {"ref": "p1:9", "role": "button", "name": "Place your order", "frame": "main", "actions": ["click"]},
                    ],
                },
                {"ok": True, "clicked": "p1:9"},
            ])
            chrome2 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver2)
            with mock.patch("hermes_browser_mcp.sys.platform", "linux"):
                exec_res = chrome2.perform("execute_approved_purchase", {"mandate_id": "pm_crossturnref001"}, None)

            self.assertEqual(exec_res["status"], "approved_and_executed", exec_res)
            self.assertEqual(exec_res["action_result"], {"ok": True, "clicked": "p1:9"})
            # Single-use binding file unlinked on consume
            self.assertFalse(sidecar.exists())
            # Exact call sequence: browser viewport recapture -> direct click -> bind -> prepare -> re-bind -> snapshot -> click
            self.assertEqual(
                [name for name, _ in driver2.calls],
                [
                    "get_browser_state",
                    "browser_click",
                    "get_browser_state",
                    "browser_prepare",
                    "get_browser_state",
                    "get_browser_state",
                    "browser_click",
                ],
            )
            self.assertTrue(driver2.calls[0][1]["include_screenshot"])
            self.assertEqual(driver2.calls[0][1]["target_id"], "bt-turn1")
            self.assertEqual(driver2.calls[0][1]["tab_id"], "tab-turn1")
            self.assertEqual(driver2.calls[3][1]["strategy"], {"kind": "existing_profile"})
            self.assertEqual(driver2.calls[3][1]["delivery_mode"], "foreground")
            self.assertEqual(driver2.calls[5][1]["snapshot_format"], "semantic_v2")
            self.assertEqual(driver2.calls[5][1]["query"], "Place your order")
            self.assertEqual(
                driver2.calls[6][1],
                {
                    "target_id": "bt-turn2",
                    "tab_id": "tab-turn2",
                    "session": "shop-sess",
                    "ref": "p1:9",
                    "delivery_mode": "foreground",
                },
            )

    def test_cross_turn_duplicate_ref_disambiguation_and_ambiguous_refusal(self) -> None:
        import tempfile

        class _ScriptedDriver:
            def __init__(self, responses):
                self._responses = list(responses)
                self.calls = []

            def call_tool(self, tool_name, arguments, *, env):
                self.calls.append((tool_name, dict(arguments)))
                return self._responses.pop(0)

        class _SignetForMandate:
            def __init__(self, mandate_id, action_args):
                self.mandate_id = mandate_id
                self.action_args = action_args

            def observe_capture(self, result, *, page_id="default"):
                return "face5678" * 8

            def create_purchase_mandate(self, payload):
                return {
                    "mandate_id": self.mandate_id,
                    "mandate_sha256": "d" * 64,
                    "verification_code": "DDDD-DDDD",
                    "merchant": payload["merchant"],
                    "total_display": payload["total_display"],
                    "grounded_url": "https://shop.example/checkout",
                    "grounded_origin": "https://shop.example",
                }, None

            def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                return True, "ok", {
                    "mandate_id": mandate_id,
                    "mandate_sha256": "d" * 64,
                    "capture_sha256": "face5678" * 8,
                    "verification_code": "DDDD-DDDD",
                    "merchant": "Shop",
                    "total_display": "£19.99",
                    "grounded_url": "https://shop.example/checkout",
                    "grounded_origin": "https://shop.example",
                    "action": {"tool_name": "cua_browser", "tool_args": dict(self.action_args)},
                }

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            (home / "bot-desktop").mkdir()
            checkout_args = {
                "action": "click",
                "target_id": "bt-1",
                "tab_id": "tab-1",
                "session": "s1",
                "ref": "p1:12",
            }
            signet = _SignetForMandate("pm_dupbtn00000001", checkout_args)
            # Record via cua_observe(target='extract', include_browser_state=True)
            driver1 = _ScriptedDriver([
                {
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "url": "https://shop.example/checkout",
                    "snapshot_format": "semantic_v2",
                    "action_refs": [
                        {"ref": "p1:3", "role": "button", "name": "Pay now", "frame": "main", "actions": ["click"]},
                        {"ref": "p1:12", "role": "button", "name": "Pay now", "frame": "main", "actions": ["click"]},
                    ],
                },
            ])
            chrome1 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver1)
            chrome1.perform(
                "cua_observe",
                {
                    "target": "extract",
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "session": "s1",
                    "include_text": False,
                    "include_browser_state": True,
                },
                None,
            )
            chrome1.perform(
                "request_purchase_approval",
                {
                    "merchant": "Shop",
                    "items": [{"title": "Mug", "quantity": 1}],
                    "total_minor": 1999,
                    "currency": "GBP",
                    "total_display": "£19.99",
                    "checkout_action": {"tool": "cua_browser", "args": checkout_args},
                },
                None,
            )

            # Exact duplicate count (2) resolves occurrence_index=1 -> p2:19
            driver2 = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "browser_ref_stale"},
                {
                    "status": "ok",
                    "target_id": "bt-2",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [{"tab_id": "tab-2", "url": "https://shop.example/checkout", "active": True}],
                },
                {
                    "target_id": "bt-2",
                    "tab_id": "tab-2",
                    "url": "https://shop.example/checkout",
                    "snapshot_format": "semantic_v2",
                    "action_refs": [
                        {"ref": "p2:5", "role": "button", "name": "Pay now", "frame": "main", "actions": ["click"]},
                        {"ref": "p2:19", "role": "button", "name": "Pay now", "frame": "main", "actions": ["click"]},
                    ],
                },
                {"ok": True, "clicked": "p2:19"},
            ])
            chrome2 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver2)
            res_dup = chrome2.perform("execute_approved_purchase", {"mandate_id": "pm_dupbtn00000001"}, None)
            self.assertEqual(res_dup["status"], "approved_and_executed", res_dup)
            self.assertEqual(driver2.calls[-1][1]["ref"], "p2:19")

            # Count drift (3 buttons instead of 2) fails closed with checkout_ref_rebind_failed
            signet_amb = _SignetForMandate("pm_dupbtn00000002", checkout_args)
            chrome1.signet_client = signet_amb
            chrome1.captured = (1, (":1", 42, 999), None)
            chrome1.captured_sha256 = "face5678" * 8
            chrome1.perform(
                "request_purchase_approval",
                {
                    "merchant": "Shop",
                    "items": [{"title": "Mug", "quantity": 1}],
                    "total_minor": 1999,
                    "currency": "GBP",
                    "total_display": "£19.99",
                    "checkout_action": {"tool": "cua_browser", "args": checkout_args},
                },
                None,
            )
            driver3 = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "target bt-1 is not a live binding in this session"},
                {
                    "status": "ok",
                    "target_id": "bt-3",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [{"tab_id": "tab-3", "url": "https://shop.example/checkout", "active": True}],
                },
                {
                    "target_id": "bt-3",
                    "tab_id": "tab-3",
                    "url": "https://shop.example/checkout",
                    "snapshot_format": "semantic_v2",
                    "action_refs": [
                        {"ref": "p3:1", "role": "button", "name": "Pay now", "frame": "main", "actions": ["click"]},
                        {"ref": "p3:2", "role": "button", "name": "Pay now", "frame": "main", "actions": ["click"]},
                        {"ref": "p3:3", "role": "button", "name": "Pay now", "frame": "main", "actions": ["click"]},
                    ],
                },
            ])
            chrome3 = self._make_scripted_chrome(home=home, signet_client=signet_amb, cua_driver=driver3)
            res_amb = chrome3.perform("execute_approved_purchase", {"mandate_id": "pm_dupbtn00000002"}, None)
            self.assertEqual(res_amb["status"], "execution_failed", res_amb)
            self.assertEqual(res_amb["action_result"]["code"], "checkout_ref_rebind_failed")
            self.assertEqual(sum(1 for name, _ in driver3.calls if name == "browser_click"), 1)

    def test_cross_turn_cua_browser_xy_rebind(self) -> None:
        import tempfile
        from unittest import mock

        class _ScriptedDriver:
            def __init__(self, responses):
                self._responses = list(responses)
                self.calls = []

            def call_tool(self, tool_name, arguments, *, env):
                self.calls.append((tool_name, dict(arguments)))
                return self._responses.pop(0)

        class _SignetXY:
            def observe_capture(self, result, *, page_id="default"):
                return "abab1212" * 8

            def create_purchase_mandate(self, payload):
                return {
                    "mandate_id": "pm_crossturnxy001",
                    "mandate_sha256": "e" * 64,
                    "verification_code": "EEEE-EEEE",
                    "merchant": payload["merchant"],
                    "total_display": payload["total_display"],
                    "grounded_url": "https://www.missoma.com/checkout",
                    "grounded_origin": "https://www.missoma.com",
                }, None

            def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                return True, "ok", {
                    "mandate_id": mandate_id,
                    "mandate_sha256": "e" * 64,
                    "capture_sha256": "abab1212" * 8,
                    "verification_code": "EEEE-EEEE",
                    "merchant": "Missoma",
                    "total_display": "£125.00",
                    "grounded_url": "https://www.missoma.com/checkout",
                    "grounded_origin": "https://www.missoma.com",
                    "action": {
                        "tool_name": "cua_browser",
                        "tool_args": {
                            "action": "click",
                            "target_id": "bt-old",
                            "tab_id": "tab-old",
                            "x": 420,
                            "y": 640,
                        },
                    },
                }

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            (home / "bot-desktop").mkdir()
            signet = _SignetXY()

            driver1 = _ScriptedDriver([
                {
                    "status": "ok",
                    "target_id": "bt-old",
                    "tabs": [{"tab_id": "tab-old", "url": "https://www.missoma.com/checkout", "active": True}],
                },
            ])
            chrome1 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver1)
            chrome1.perform("cua_observe", {"target": "browser"}, None)
            chrome1.perform(
                "request_purchase_approval",
                {
                    "merchant": "Missoma",
                    "items": [{"title": "Necklace", "quantity": 1}],
                    "total_minor": 12500,
                    "currency": "GBP",
                    "total_display": "£125.00",
                    "checkout_action": {
                        "tool": "cua_browser",
                        "args": {"action": "click", "target_id": "bt-old", "tab_id": "tab-old", "x": 420, "y": 640},
                    },
                },
                None,
            )
            sidecar = home / "bot-desktop" / "purchase-bindings" / "pm_crossturnxy001.json"
            self.assertTrue(sidecar.is_file())

            driver2 = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "browser_click requires an explicit session"},
                {
                    "status": "ok",
                    "target_id": "bt-new",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [{"tab_id": "tab-new", "url": "https://www.missoma.com/checkout?step=pay", "active": True}],
                },
                {"ok": True, "clicked_xy": [420, 640]},
            ])
            chrome2 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver2)
            with mock.patch("hermes_browser_mcp.sys.platform", "linux"):
                res = chrome2.perform("execute_approved_purchase", {"mandate_id": "pm_crossturnxy001"}, None)

            self.assertEqual(res["status"], "approved_and_executed", res)
            self.assertFalse(sidecar.exists())
            # No DOM snapshot call needed for x/y rebind
            self.assertEqual(
                [name for name, _ in driver2.calls],
                ["get_window_state", "browser_click", "get_browser_state", "browser_click"],
            )
            rebound = driver2.calls[-1][1]
            self.assertEqual(rebound["target_id"], "bt-new")
            self.assertEqual(rebound["tab_id"], "tab-new")
            self.assertEqual(rebound["x"], 420)
            self.assertEqual(rebound["y"], 640)
            self.assertTrue(rebound["session"])
            self.assertEqual(rebound["delivery_mode"], "foreground")

    def test_execution_failed_on_driver_errors_and_refusals_async_and_blocking(self) -> None:
        failure_payloads = [
            {"error": "click intercepted by modal"},
            {"effect": "refused", "error": {"code": "browser_input_trust_unavailable", "message": "element covered"}},
            {"refusal": {"code": "policy_blocked", "message": "blocked by policy"}},
            {"effect": "refused", "reason": "dialog open"},
            {"ok": False, "reason": "dispatch returned false"},
        ]

        class _FailingDriver:
            def __init__(self, failure):
                self.failure = failure
                self.calls = []

            def call_tool(self, tool_name, arguments, *, env):
                self.calls.append((tool_name, dict(arguments)))
                if tool_name == "get_window_state":
                    return {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}}
                return self.failure

        order_args = {
            "merchant": "Amazon UK",
            "items": [{"title": "AeroPress", "quantity": 1, "unit_price": "£34.99"}],
            "total_minor": 3499,
            "currency": "GBP",
            "total_display": "£34.99",
            "checkout_action": {"tool": "cua_browser", "args": {"action": "click", "ref": "place-order-btn"}},
        }

        for payload in failure_payloads:
            with self.subTest(mode="async", payload=payload):
                chrome = self._make_scripted_chrome(
                    home=Path("/tmp"),
                    signet_client=_FakeSignetClient(consume_ok=True),
                    cua_driver=_FailingDriver(payload),
                )
                res = chrome.perform("execute_approved_purchase", {"mandate_id": "pm_testmandate123456"}, None)
                self.assertEqual(res["status"], "execution_failed", res)
                self.assertIn("Checkout action failed after approval:", res["error"])
                self.assertEqual(res["action_result"], payload)

            with self.subTest(mode="blocking", payload=payload):
                chrome = self._make_scripted_chrome(
                    home=Path("/tmp"),
                    signet_client=_FakeSignetClient(consume_ok=True),
                    cua_driver=_FailingDriver(payload),
                )
                chrome.captured = (1, (":1", 42, 999), None)
                chrome.captured_sha256 = "deadbeef" * 4
                res = chrome.perform(
                    "request_purchase_approval",
                    {**order_args, "wait_for_approval": True},
                    lambda form: {"action": "accept", "content": {"purchase": "Approve purchase: pm_testmandate123456"}},
                )
                self.assertEqual(res["status"], "execution_failed", res)
                self.assertIn("Checkout action failed after approval:", res["error"])
                self.assertEqual(res["action_result"], payload)

    def test_cross_turn_tab_origin_mismatch_refuses_fail_closed(self) -> None:
        import tempfile

        class _ScriptedDriver:
            def __init__(self, responses):
                self._responses = list(responses)
                self.calls = []

            def call_tool(self, tool_name, arguments, *, env):
                self.calls.append((tool_name, dict(arguments)))
                return self._responses.pop(0)

        class _SignetOrigin:
            def observe_capture(self, result, *, page_id="default"):
                return "11223344" * 8

            def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                return True, "ok", {
                    "mandate_id": mandate_id,
                    "mandate_sha256": "f" * 64,
                    "verification_code": "FFFF-FFFF",
                    "merchant": "Amazon UK",
                    "total_display": "£34.99",
                    "grounded_url": "https://www.amazon.co.uk/checkout",
                    "grounded_origin": "https://www.amazon.co.uk",
                    "action": {
                        "tool_name": "cua_browser",
                        "tool_args": {"action": "click", "target_id": "bt-1", "tab_id": "tab-1", "x": 100, "y": 200},
                    },
                }

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            (home / "bot-desktop").mkdir()
            driver = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "target bt-1 is not a live binding in this session"},
                {
                    "status": "ok",
                    "target_id": "bt-2",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [{"tab_id": "tab-evil", "url": "https://evil.example/checkout", "active": True}],
                },
            ])
            chrome = self._make_scripted_chrome(home=home, signet_client=_SignetOrigin(), cua_driver=driver)
            res = chrome.perform("execute_approved_purchase", {"mandate_id": "pm_origincheck001"}, None)
            self.assertEqual(res["status"], "execution_failed", res)
            self.assertEqual(res["action_result"]["code"], "checkout_tab_mismatch")
            self.assertIn("checkout_tab_mismatch", res["error"])
            # Only the initial stale click was attempted; rebound click was never sent
            self.assertEqual(sum(1 for name, _ in driver.calls if name == "browser_click"), 1)

    def test_cross_turn_missing_ref_descriptor_and_tampered_binding_refuse_fail_closed(self) -> None:
        import tempfile

        class _ScriptedDriver:
            def __init__(self, responses):
                self._responses = list(responses)
                self.calls = []

            def call_tool(self, tool_name, arguments, *, env):
                self.calls.append((tool_name, dict(arguments)))
                return self._responses.pop(0)

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            bot_dir = home / "bot-desktop"
            bot_dir.mkdir()

            # 1. Missing ref descriptor sidecar -> checkout_ref_rebind_unavailable
            driver_missing = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "target bt-1 is not a live binding in this session"},
            ])
            chrome_missing = self._make_scripted_chrome(
                home=home,
                signet_client=_FakeSignetClient(consume_ok=True),
                cua_driver=driver_missing,
            )
            res_missing = chrome_missing.perform("execute_approved_purchase", {"mandate_id": "pm_testmandate123456"}, None)
            self.assertEqual(res_missing["status"], "execution_failed", res_missing)
            self.assertEqual(res_missing["action_result"]["code"], "checkout_ref_rebind_unavailable")
            self.assertEqual([name for name, _ in driver_missing.calls], ["get_window_state", "browser_click"])

            # 2. Tampered mandate_sha256 in sidecar -> checkout_binding_invalid and file unlinked
            bindings_dir = bot_dir / "purchase-bindings"
            bindings_dir.mkdir(exist_ok=True)
            tampered = bindings_dir / "pm_testmandate123456.json"
            tampered.write_text(
                json.dumps({
                    "mandate_id": "pm_testmandate123456",
                    "mandate_sha256": "0" * 64,
                    "capture_sha256": "deadbeef" * 4,
                    "ref": "place-order-btn",
                    "ref_descriptor": {"bucket": "refs", "role": "button", "name": "Place order", "occurrence_index": 0, "occurrence_count": 1},
                    "url": "https://www.amazon.co.uk/checkout",
                }),
                encoding="utf-8",
            )
            driver_tampered = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "target bt-1 is not a live binding in this session"},
            ])
            chrome_tampered = self._make_scripted_chrome(
                home=home,
                signet_client=_FakeSignetClient(consume_ok=True),
                cua_driver=driver_tampered,
            )
            res_tampered = chrome_tampered.perform("execute_approved_purchase", {"mandate_id": "pm_testmandate123456"}, None)
            self.assertEqual(res_tampered["status"], "execution_failed", res_tampered)
            self.assertEqual(res_tampered["action_result"]["code"], "checkout_binding_invalid")
            self.assertFalse(tampered.exists())
            self.assertEqual([name for name, _ in driver_tampered.calls], ["get_window_state", "browser_click"])

    def test_linux_checkout_delivery_mode_foreground_for_cua_desktop_coords_and_browser_pointer(self) -> None:
        from unittest import mock

        class _SignetCustomAction:
            def __init__(self, tool_name, tool_args):
                self.tool_name = tool_name
                self.tool_args = tool_args

            def observe_capture(self, result, *, page_id="default"):
                return "9999aaaa" * 8

            def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                return True, "ok", {
                    "mandate_id": mandate_id,
                    "mandate_sha256": "a" * 64,
                    "verification_code": "AAAA-AAAA",
                    "merchant": "Shop",
                    "total_display": "£12.00",
                    "action": {"tool_name": self.tool_name, "tool_args": dict(self.tool_args)},
                }

        # 1. cua_desktop coordinate click gets delivery_mode='foreground' on Linux
        driver_xy = _FakeCuaDriver()
        chrome_xy = self._make_scripted_chrome(
            home=Path("/tmp"),
            signet_client=_SignetCustomAction("cua_desktop", {"action": "click", "x": 300, "y": 400}),
            cua_driver=driver_xy,
        )
        with mock.patch("hermes_browser_mcp.sys.platform", "linux"):
            res_xy = chrome_xy.perform("execute_approved_purchase", {"mandate_id": "pm_desktopxy00001"}, None)
        self.assertEqual(res_xy["status"], "approved_and_executed", res_xy)
        self.assertEqual(
            driver_xy.calls[1],
            ("click", {"x": 300, "y": 400, "pid": 999, "window_id": 42, "delivery_mode": "foreground"}),
        )

        # 2. cua_desktop element_token click preserves background posture (no forced foreground)
        driver_tok = _FakeCuaDriver()
        chrome_tok = self._make_scripted_chrome(
            home=Path("/tmp"),
            signet_client=_SignetCustomAction("cua_desktop", {"action": "click", "element_token": "s1:7"}),
            cua_driver=driver_tok,
        )
        with mock.patch("hermes_browser_mcp.sys.platform", "linux"):
            res_tok = chrome_tok.perform("execute_approved_purchase", {"mandate_id": "pm_desktoptok0001"}, None)
        self.assertEqual(res_tok["status"], "approved_and_executed", res_tok)
        self.assertNotIn("delivery_mode", driver_tok.calls[1][1])

        # 3. cua_browser pointer action gets delivery_mode='foreground' on Linux
        driver_ptr = _FakeCuaDriver()
        chrome_ptr = self._make_scripted_chrome(
            home=Path("/tmp"),
            signet_client=_SignetCustomAction(
                "cua_browser",
                {"action": "pointer", "pointer_action": "double_click", "target_id": "bt-1", "tab_id": "tab-1", "x": 120, "y": 240},
            ),
            cua_driver=driver_ptr,
        )
        with mock.patch("hermes_browser_mcp.sys.platform", "linux"):
            res_ptr = chrome_ptr.perform("execute_approved_purchase", {"mandate_id": "pm_browserptr0001"}, None)
        self.assertEqual(res_ptr["status"], "approved_and_executed", res_ptr)
        self.assertEqual(
            driver_ptr.calls[1],
            (
                "browser_pointer",
                {
                    "action": "double_click",
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "x": 120,
                    "y": 240,
                    "delivery_mode": "foreground",
                },
            ),
        )

    def test_post_action_observation_records_ref_and_snapshot_origin_drift_fails_closed(self) -> None:
        import tempfile

        class _ScriptedDriver:
            def __init__(self, responses):
                self._responses = list(responses)
                self.calls = []

            def call_tool(self, tool_name, arguments, *, env):
                self.calls.append((tool_name, dict(arguments)))
                return self._responses.pop(0)

        class _SignetChain:
            def __init__(self, mandate_id, action_args):
                self.mandate_id = mandate_id
                self.action_args = action_args

            def observe_capture(self, result, *, page_id="default"):
                return "77778888" * 8

            def verify_lease(self, tool_name, tool_args, capture_sha256):
                return True

            def create_purchase_mandate(self, payload):
                return {
                    "mandate_id": self.mandate_id,
                    "mandate_sha256": "9" * 64,
                    "verification_code": "9999-9999",
                    "merchant": payload["merchant"],
                    "total_display": payload["total_display"],
                    "grounded_url": "https://shop.example/checkout",
                    "grounded_origin": "https://shop.example",
                }, None

            def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                return True, "ok", {
                    "mandate_id": mandate_id,
                    "mandate_sha256": "9" * 64,
                    "capture_sha256": "77778888" * 8,
                    "verification_code": "9999-9999",
                    "merchant": "Shop",
                    "total_display": "£49.00",
                    "grounded_url": "https://shop.example/checkout",
                    "grounded_origin": "https://shop.example",
                    "action": {"tool_name": "cua_browser", "tool_args": dict(self.action_args)},
                }

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            (home / "bot-desktop").mkdir()
            checkout_args = {
                "action": "click",
                "target_id": "bt-1",
                "tab_id": "tab-1",
                "session": "s1",
                "ref": "p2:4",
            }
            signet = _SignetChain("pm_postobs0000001", checkout_args)
            # Initial observe -> click "Continue to payment" with auto observe_after -> _refresh_post_action_observation records p2:4
            driver1 = _ScriptedDriver([
                {
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "url": "https://shop.example/bag",
                    "snapshot_format": "semantic_v2",
                    "refs": [{"ref": "p1:1", "role": "button", "name": "Continue", "actions": ["click"]}],
                },
                {"ok": True},
                {
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "url": "https://shop.example/checkout",
                    "snapshot_format": "semantic_v2",
                    "refs": [{"ref": "p2:4", "role": "button", "name": "Complete order", "actions": ["click"]}],
                },
            ])
            chrome1 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver1)
            chrome1.perform("cua_observe", {"target": "browser", "target_id": "bt-1", "tab_id": "tab-1", "session": "s1"}, None)
            chrome1.perform(
                "cua_browser",
                {"action": "click", "target_id": "bt-1", "tab_id": "tab-1", "session": "s1", "ref": "p1:1", "observe_after": True},
                None,
            )
            req = chrome1.perform(
                "request_purchase_approval",
                {
                    "merchant": "Shop",
                    "items": [{"title": "Lamp", "quantity": 1}],
                    "total_minor": 4900,
                    "currency": "GBP",
                    "total_display": "£49.00",
                    "checkout_action": {"tool": "cua_browser", "args": checkout_args},
                },
                None,
            )
            self.assertEqual(req["status"], "awaiting_approval", req)

            # Turn 2: bind shows shop.example, then snapshot drifts to evil.example -> checkout_tab_mismatch
            driver2 = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "target bt-1 is not a live binding in this session"},
                {
                    "status": "ok",
                    "target_id": "bt-2",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [{"tab_id": "tab-2", "url": "https://shop.example/checkout", "active": True}],
                },
                {
                    "target_id": "bt-2",
                    "tab_id": "tab-2",
                    "url": "https://evil.example/checkout",
                    "snapshot_format": "semantic_v2",
                    "refs": [{"ref": "p1:4", "role": "button", "name": "Complete order", "actions": ["click"]}],
                },
            ])
            chrome2 = self._make_scripted_chrome(home=home, signet_client=signet, cua_driver=driver2)
            res_drift = chrome2.perform("execute_approved_purchase", {"mandate_id": "pm_postobs0000001"}, None)
            self.assertEqual(res_drift["status"], "execution_failed", res_drift)
            self.assertEqual(res_drift["action_result"]["code"], "checkout_tab_mismatch")
            self.assertEqual(sum(1 for name, _ in driver2.calls if name == "browser_click"), 1)

            # Also verify dom_refs_v1 format (node/label) preservation and rebind across turns
            checkout_dom = {
                "action": "click",
                "target_id": "bt-1",
                "tab_id": "tab-1",
                "session": "s1",
                "ref": "p1:2",
            }
            signet_dom = _SignetChain("pm_domrefsv100001", checkout_dom)
            driver_dom1 = _ScriptedDriver([
                {
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "url": "https://shop.example/checkout",
                    "snapshot_format": "dom_refs_v1",
                    "elements": [{"ref": "p1:2", "node": "BUTTON", "label": "Confirm purchase", "frame": "main"}],
                },
            ])
            chrome_dom1 = self._make_scripted_chrome(home=home, signet_client=signet_dom, cua_driver=driver_dom1)
            chrome_dom1.perform(
                "cua_observe",
                {
                    "target": "browser",
                    "target_id": "bt-1",
                    "tab_id": "tab-1",
                    "session": "s1",
                    "snapshot_format": "dom_refs_v1",
                },
                None,
            )
            chrome_dom1.perform(
                "request_purchase_approval",
                {
                    "merchant": "Shop",
                    "items": [{"title": "Lamp", "quantity": 1}],
                    "total_minor": 4900,
                    "currency": "GBP",
                    "total_display": "£49.00",
                    "checkout_action": {"tool": "cua_browser", "args": checkout_dom},
                },
                None,
            )
            driver_dom2 = _ScriptedDriver([
                {"window_id": 42, "pid": 999, "screenshot": {"data": "AA=="}},
                {"error": "target bt-1 is not a live binding in this session"},
                {
                    "status": "ok",
                    "target_id": "bt-9",
                    "binding_quality": "exact",
                    "mutation_allowed": True,
                    "tabs": [{"tab_id": "tab-9", "url": "https://shop.example/checkout", "active": True}],
                },
                {
                    "target_id": "bt-9",
                    "tab_id": "tab-9",
                    "url": "https://shop.example/checkout",
                    "snapshot_format": "dom_refs_v1",
                    "elements": [{"ref": "p1:8", "node": "button", "label": "Confirm purchase", "frame": "main"}],
                },
                {"ok": True, "clicked": "p1:8"},
            ])
            chrome_dom2 = self._make_scripted_chrome(home=home, signet_client=signet_dom, cua_driver=driver_dom2)
            res_dom = chrome_dom2.perform("execute_approved_purchase", {"mandate_id": "pm_domrefsv100001"}, None)
            self.assertEqual(res_dom["status"], "approved_and_executed", res_dom)
            self.assertEqual(driver_dom2.calls[3][1]["snapshot_format"], "dom_refs_v1")
            self.assertEqual(driver_dom2.calls[4][1]["ref"], "p1:8")

    def test_h1_008_cua_browser_batch_aborts_immediately_on_refusals_ok_false_and_toolcontent(self) -> None:
        from mcp_stdio import ToolContent

        refusal_shapes = [
            ("effect_refused", {"effect": "refused", "reason": "blocked by policy"}),
            ("refusal_field", {"refusal": {"code": "denied", "message": "not allowed"}}),
            ("ok_false", {"ok": False, "reason": "stale ref"}),
            (
                "toolcontent_refused",
                ToolContent([{"type": "text", "text": json.dumps({"effect": "refused", "message": "driver refused"})}]),
            ),
        ]
        for label, first_reply in refusal_shapes:
            with self.subTest(shape=label):
                calls = []

                class _BatchDriver:
                    def call_tool(self, tool_name, arguments, *, env):
                        calls.append((tool_name, dict(arguments)))
                        if len(calls) == 1:
                            return first_reply
                        return {"ok": True}

                chrome = hermes_browser_mcp.Chrome(
                    home=Path("/tmp"),
                    lease=None,
                    desktop=_FakeDesktop(),
                    placement=None,
                    native=None,
                    codex_reviewed_input=True,
                    signet_reviewed_input=False,
                    signet_client=None,
                    cua_driver=_BatchDriver(),
                )
                chrome.epoch = lambda: 1
                chrome.window = lambda epoch, **kw: (":1", 42, 999)
                chrome._last_desktop_env = {"DISPLAY": ":1"}
                chrome.captured = (1, (":1", 42, 999), None)

                res = chrome.perform(
                    "cua_browser",
                    {
                        "action": "batch",
                        "target_id": "bt-1",
                        "tab_id": "tab-1",
                        "steps": [
                            {"action": "click", "ref": "step-0"},
                            {"action": "click", "ref": "step-1-must-not-run"},
                        ],
                    },
                    None,
                )
                self.assertFalse(res["ok"], res)
                self.assertEqual(res["failed_step"], 0)
                self.assertEqual(res["completed_steps"], 0)
                self.assertFalse(res["results"][0]["ok"])
                self.assertEqual(len(calls), 1, f"Step 1 must NOT execute after step 0 refusal ({label})")

    def test_h1_003_legacy_non_cua_execute_approved_purchase_forces_fresh_recapture_and_turn(self) -> None:
        class _FakeNative:
            def __init__(self, capture_reply):
                self.capture_reply = capture_reply
                self.reset_calls = []
                self.calls = []
                self.approval_cb = None

            def reset_screenshot_dedup(self, session_id):
                self.reset_calls.append(session_id)

            def set_approval_callback(self, cb):
                self.approval_cb = cb

            def handle_computer_use(self, payload, *, session_id):
                self.calls.append((session_id, dict(payload)))
                if payload.get("action") == "capture":
                    return self.capture_reply
                return {"ok": True, "clicked": True}

        class _LegacySignet:
            def __init__(self):
                self.observed = []
                self.consumed = []

            def observe_capture(self, result, *, page_id="default"):
                self.observed.append(result)
                return "f" * 64  # fresh capture digest (distinct from stale "0"*64)

            def consume_purchase_mandate(self, mandate_id, *, capture_sha256, action_tool=None, action_args=None):
                self.consumed.append((mandate_id, capture_sha256))
                return True, "ok", {
                    "mandate_id": mandate_id,
                    "mandate_sha256": "e" * 64,
                    "verification_code": "EEEE-EEEE",
                    "merchant": "Shop",
                    "total_display": "£10.00",
                    "action": {
                        "tool_name": "chrome_input",
                        "tool_args": {"action": "click", "x": 100, "y": 200},
                    },
                }

        # 1. Fresh capture succeeds: resets dedup, captures live, sends fresh sha256 (never stale), clears captured
        native_ok = _FakeNative({"ok": True, "screenshot_b64": "iVBORw0KGgo="})
        signet_ok = _LegacySignet()
        chrome = hermes_browser_mcp.Chrome(
            home=Path("/tmp"),
            lease=None,
            desktop=_FakeDesktop(),
            placement=None,
            native=native_ok,
            signet_reviewed_input=True,
            signet_client=signet_ok,
            cua_driver=None,
        )
        chrome.epoch = lambda: 7
        chrome.window = lambda epoch, **kw: (":1", 42, 999)
        chrome.captured = (7, (":1", 42, 999), 1)
        chrome.captured_sha256 = "0" * 64  # stale digest that MUST NOT be reused

        res = chrome.perform("execute_approved_purchase", {"mandate_id": "pm_legacyrecap001"}, None, turn=5)
        self.assertEqual(res["status"], "approved_and_executed", res)
        self.assertEqual(native_ok.reset_calls, [hermes_browser_mcp.SERVER])
        self.assertEqual(native_ok.calls[0][1]["action"], "capture")
        self.assertEqual(signet_ok.consumed, [("pm_legacyrecap001", "f" * 64)])
        self.assertIsNone(chrome.captured)
        self.assertEqual(chrome.captured_sha256, "")

        # 2. If native still returns screen_unchanged=True without pixels, fail closed (do not consume or click)
        native_dedup = _FakeNative({"screen_unchanged": True})
        signet_dedup = _LegacySignet()
        chrome2 = hermes_browser_mcp.Chrome(
            home=Path("/tmp"),
            lease=None,
            desktop=_FakeDesktop(),
            placement=None,
            native=native_dedup,
            signet_reviewed_input=True,
            signet_client=signet_dedup,
            cua_driver=None,
        )
        chrome2.epoch = lambda: 7
        chrome2.window = lambda epoch, **kw: (":1", 42, 999)
        chrome2.captured = (7, (":1", 42, 999), 4)
        chrome2.captured_sha256 = "0" * 64

        res2 = chrome2.perform("execute_approved_purchase", {"mandate_id": "pm_legacyrecap002"}, None, turn=5)
        self.assertEqual(res2["status"], "not_executed", res2)
        self.assertEqual(native_dedup.reset_calls, [hermes_browser_mcp.SERVER])
        self.assertEqual(signet_dedup.consumed, [])


if __name__ == "__main__":
    unittest.main()
