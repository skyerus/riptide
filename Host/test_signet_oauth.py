"""Unit tests for Riptide Host Agent Signet OAuth bridge."""

from __future__ import annotations

import json
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

HOST_DIR = Path(__file__).resolve().parent
if str(HOST_DIR) not in sys.path:
    sys.path.insert(0, str(HOST_DIR))

import purchase_approval
import signet_oauth
import ssh_acp


class TestSignetOAuthHostBridge(unittest.TestCase):
    def test_status_start_complete_bridge_roundtrip(self) -> None:
        calls: list[tuple[str, str, dict | None]] = []

        class FakeSignetHub(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.headers.get("Authorization") != "Bearer test-admin-token":
                    self.send_response(401)
                    self.end_headers()
                    return
                calls.append(("GET", self.path, None))
                body = json.dumps({
                    "ok": True,
                    "providers": [
                        {
                            "id": "github",
                            "name": "GitHub",
                            "description": "Repositories and PRs via MCP.",
                            "default_scopes": "repo read:user",
                            "configured": True,
                            "credential_source": "saved_client",
                            "connected_instances": [],
                        }
                    ],
                    "accounts": [],
                }).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self) -> None:  # noqa: N802
                if self.headers.get("Authorization") != "Bearer test-admin-token":
                    self.send_response(401)
                    self.end_headers()
                    return
                length = int(self.headers.get("Content-Length") or "0")
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                calls.append(("POST", self.path, payload))
                if self.path == "/admin/api/oauth/start":
                    resp = {
                        "ok": True,
                        "authorize_url": "https://github.com/login/oauth/authorize?client_id=cid&state=st_123456789012",
                        "state": "st_123456789012",
                        "redirect_uri": payload["redirect_uri"],
                        "account_id": "github-personal",
                        "integration_id": "github",
                        "instance_id": "personal",
                        "provider_name": "GitHub",
                        "scopes": "repo read:user",
                    }
                elif self.path == "/admin/api/oauth/complete":
                    resp = {
                        "ok": True,
                        "account_id": "github-personal",
                        "integration_id": "github",
                        "instance_id": "personal",
                        "upstream_id": "github/personal",
                        "label": "GitHub (personal)",
                        "scopes": "repo read:user",
                        "granted_agents": ["hermes"],
                    }
                else:
                    self.send_response(404)
                    self.end_headers()
                    return
                body = json.dumps(resp).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                return

        hub = HTTPServer(("127.0.0.1", 0), FakeSignetHub)
        port = hub.server_address[1]
        thread = threading.Thread(target=hub.serve_forever, daemon=True)
        thread.start()
        try:
            cfg = purchase_approval.PurchaseBridgeConfig(
                base_url=f"http://127.0.0.1:{port}",
                admin_token="test-admin-token",
            )
            status_res = signet_oauth.read_signet_status_sync(cfg)
            self.assertTrue(status_res["ok"])
            self.assertTrue(status_res["hubOnline"])
            self.assertEqual(status_res["providers"][0]["id"], "github")
            self.assertTrue(status_res["providers"][0]["configured"])

            start_res = signet_oauth.start_signet_oauth_sync(
                cfg,
                integration_id="github",
                instance_id="personal",
            )
            self.assertTrue(start_res["ok"])
            self.assertEqual(start_res["redirectUri"], "riptide://signet/oauth/callback")
            self.assertEqual(start_res["state"], "st_123456789012")

            comp_res = signet_oauth.complete_signet_oauth_sync(
                cfg,
                state="st_123456789012",
                code="code_abc",
            )
            self.assertTrue(comp_res["ok"])
            self.assertEqual(comp_res["upstreamId"], "github/personal")
            self.assertEqual(comp_res["grantedAgents"], ["hermes"])

            # Fail-closed validation checks
            bad_redir = signet_oauth.start_signet_oauth_sync(
                cfg, integration_id="github", redirect_uri="javascript:alert(1)"
            )
            self.assertFalse(bad_redir["ok"])
            bad_state = signet_oauth.complete_signet_oauth_sync(cfg, state="bad", code="x")
            self.assertFalse(bad_state["ok"])
        finally:
            hub.shutdown()
            hub.server_close()

    def test_advertise_host_capabilities_sets_signet_oauth(self) -> None:
        packet = {"jsonrpc": "2.0", "id": 1, "result": {"protocolVersion": 1, "agentCapabilities": {}}}
        self.assertTrue(ssh_acp.advertise_host_capabilities(packet, purchase_enabled=True, signet_oauth_enabled=True))
        meta = packet["result"]["agentCapabilities"]["_meta"]
        self.assertEqual(meta["riptide.app/purchase-approval"], 1)
        self.assertEqual(meta["riptide.app/signet-oauth"], 1)


if __name__ == "__main__":
    unittest.main()
