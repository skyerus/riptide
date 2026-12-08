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
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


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

        # 3. Blocking mode (wait_for_approval=True) fail-closed when Signet rejects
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
        self.assertEqual(chrome_declined.cua_driver.calls, [])

        # 4. Blocking mode approved + consumed by Signet -> executes exact checkout click once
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
        self.assertEqual(len(chrome_ok.cua_driver.calls), 1)
        self.assertEqual(chrome_ok.cua_driver.calls[0][0], "browser_click")
        self.assertEqual(chrome_ok.cua_driver.calls[0][1]["ref"], "place-order-btn")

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

            def serve_two():
                for _ in range(2):
                    conn, _ = srv.accept()
                    data = conn.recv(4096).decode("utf-8").strip()
                    received.append(json.loads(data))
                    conn.sendall(b'{"accepted": true}\n')
                    conn.close()

            thread = threading.Thread(target=serve_two, daemon=True)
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
                    self.assertTrue(hermes_browser_mcp.ask_handoff(fail_elicit, "Sign in to Missoma"))
            finally:
                thread.join(timeout=2)
                srv.close()

            self.assertEqual(elicit_called, [])
            self.assertEqual(len(received), 2)
            self.assertEqual(received[0]["kind"], "purchase_approval")
            self.assertEqual(received[0]["mandate_id"], "pm_testmandate123456")
            self.assertEqual(received[1]["reason"], "Sign in to Missoma")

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


if __name__ == "__main__":
    unittest.main()
