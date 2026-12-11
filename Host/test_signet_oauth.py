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
                            "available_clients": [
                                {
                                    "id": "vault:google-workspace-sable-house",
                                    "label": "Sable House Workspace (sable-house)",
                                    "source": "vault_account",
                                    "client_id_preview": "2222222222…googleuser.com",
                                    "instance_hint": "sable-house",
                                }
                            ],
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
            self.assertEqual(
                status_res["providers"][0]["availableClients"][0]["id"],
                "vault:google-workspace-sable-house",
            )
            self.assertEqual(
                status_res["providers"][0]["availableClients"][0]["instanceHint"],
                "sable-house",
            )

            start_res = signet_oauth.start_signet_oauth_sync(
                cfg,
                integration_id="github",
                instance_id="personal",
                oauth_client_key="vault:google-workspace-sable-house",
            )
            self.assertTrue(start_res["ok"])
            self.assertEqual(start_res["redirectUri"], "riptide://signet/oauth/callback")
            self.assertEqual(start_res["state"], "st_123456789012")
            start_payload = next(p for m, path, p in calls if path == "/admin/api/oauth/start")
            self.assertEqual(start_payload["oauth_client_key"], "vault:google-workspace-sable-house")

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

    def test_full_control_plane_rpc_dispatch(self) -> None:
        import asyncio

        class FullFakeHub(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/admin/api/mobile/overview":
                    resp = {
                        "ok": True,
                        "health": {"status": "ok", "integrations": 2, "accounts": 1, "upstreams": 1, "agents": 1, "pending_escalations": 0},
                        "catalog": [{"id": "elevenlabs", "name": "ElevenLabs", "description": "TTS", "category": "media", "supports_oauth": False, "supports_token": True, "token_label": "API Key", "auth_type": "api_key", "connected_instances": []}],
                        "providers": [],
                        "accounts": [],
                        "upstreams": [],
                        "agents": [{"id": "hermes", "name": "Hermes", "grants": [], "escalation_mode": "conversational_deny", "enforce_lease": True, "revoked": False}],
                        "judge": {"judge": {"provider": "agy-cli", "model": "gemini-4-hydrogen-low"}, "available_providers": [{"id": "agy-cli", "name": "Antigravity CLI", "available": True}]},
                        "escalations": [],
                        "audit": [],
                    }
                    body = json.dumps(resp).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length") or "0")
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                if self.path == "/admin/api/oauth/clients":
                    resp = {"ok": True, "client": {"integration_id": payload["integration_id"], "client_id": payload["client_id"], "has_client_secret": bool(payload.get("client_secret"))}}
                elif self.path == "/admin/api/connections":
                    resp = {"ok": True, "account_id": "elevenlabs-studio", "integration_id": "elevenlabs", "instance_id": "studio", "upstream_id": "elevenlabs/studio", "label": "ElevenLabs", "auth_type": "api_key", "granted_agents": ["hermes"]}
                elif self.path == "/admin/api/connections/disconnect":
                    resp = {"ok": True, "upstream_id": payload["upstream_id"], "deleted_upstream": True, "deleted_account": True}
                elif self.path == "/admin/api/agents/hermes/grants":
                    resp = {"agent": {"id": "hermes", "name": "Hermes", "grants": payload["grants"]}}
                elif self.path == "/admin/api/judge":
                    resp = {"judge": {"provider": payload["provider"], "model": payload["model"]}}
                elif self.path == "/admin/api/judge/test":
                    resp = {"latency_ms": 42, "verdict": {"decision": "allow", "confidence": 0.98, "plain_english_reason": "Aligned", "provider": "agy-cli", "model": "gemini-4-hydrogen-low"}}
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

        hub = HTTPServer(("127.0.0.1", 0), FullFakeHub)
        port = hub.server_address[1]
        threading.Thread(target=hub.serve_forever, daemon=True).start()
        try:
            cfg = purchase_approval.PurchaseBridgeConfig(base_url=f"http://127.0.0.1:{port}", admin_token="tok")

            async def run_all() -> None:
                ov = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_OVERVIEW, {}, cfg)
                self.assertTrue(ov["ok"])
                self.assertEqual(ov["catalog"][0]["id"], "elevenlabs")

                saved = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_OAUTH_CLIENT_SAVE, {"integrationId": "github", "clientId": "cid_1", "clientSecret": "sec_1"}, cfg)
                self.assertTrue(saved["ok"])
                self.assertTrue(saved["hasClientSecret"])

                conn = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_CONNECT, {"integrationId": "elevenlabs", "instanceId": "studio", "token": "sk_test"}, cfg)
                self.assertTrue(conn["ok"])
                self.assertEqual(conn["upstreamId"], "elevenlabs/studio")

                grants = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_AGENT_GRANTS, {"agentId": "hermes", "grants": [{"integration": "elevenlabs", "instance": "studio"}]}, cfg)
                self.assertTrue(grants["ok"])
                self.assertEqual(len(grants["agent"]["grants"]), 1)

                judge = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_JUDGE_UPDATE, {"provider": "agy-cli", "model": "gemini-4-hydrogen-low"}, cfg)
                self.assertTrue(judge["ok"])

                jtest = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_JUDGE_TEST, {}, cfg)
                self.assertTrue(jtest["ok"])
                self.assertEqual(jtest["decision"], "allow")

                disc = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_DISCONNECT, {"upstreamId": "elevenlabs/studio"}, cfg)
                self.assertTrue(disc["ok"])

            asyncio.run(run_all())
        finally:
            hub.shutdown()
            hub.server_close()

    def test_resolve_default_redirect_uri_from_ws_mux_config_and_caddy_block(self) -> None:
        import importlib.util
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "acp-daemon.json"
            cfg_path.write_text(json.dumps({"wsMuxUrl": "wss://riptide.sablehouse.studio/mux"}), encoding="utf-8")
            self.assertEqual(
                signet_oauth.resolve_default_redirect_uri(cfg_path),
                "https://riptide.sablehouse.studio/signet/oauth/callback",
            )
            self.assertEqual(
                signet_oauth.resolve_default_redirect_uri(Path(tmp) / "missing.json"),
                "riptide://signet/oauth/callback",
            )

        spec = importlib.util.spec_from_file_location("enable_acp_daemon", HOST_DIR / "deploy" / "enable-acp-daemon.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        block = mod.render_caddy_ws_block("riptide.sablehouse.studio", 8789)
        self.assertIn("handle /signet/oauth/callback", block)
        self.assertIn("redir riptide://signet/oauth/callback?{query} 302", block)

    def test_format_instance_forwards_granted_scopes(self) -> None:
        formatted = signet_oauth._format_instance({
            "upstream_id": "google-workspace/personal",
            "integration_id": "google-workspace",
            "instance_id": "personal",
            "account_id": "google-workspace-personal",
            "label": "Skye Workspace",
            "transport": "stdio",
            "auth_type": "oauth2",
            "scopes": [
                "https://www.googleapis.com/auth/drive",
                "https://www.googleapis.com/auth/calendar",
            ],
        })
        self.assertEqual(
            formatted["scopes"],
            [
                "https://www.googleapis.com/auth/drive",
                "https://www.googleapis.com/auth/calendar",
            ],
        )
        self.assertEqual(formatted["oauthClientKey"], "")
        self.assertEqual(formatted["clientIdPreview"], "")

    def test_format_instance_forwards_oauth_client_metadata(self) -> None:
        formatted = signet_oauth._format_instance({
            "upstream_id": "google-gmail/joinrack",
            "integration_id": "google-gmail",
            "instance_id": "joinrack",
            "account_id": "gmail-joinrack",
            "label": "Rack Gmail (joinrack)",
            "transport": "stdio",
            "auth_type": "oauth2",
            "scopes": ["https://www.googleapis.com/auth/gmail.modify"],
            "oauth_client_key": "vault:gmail-joinrack",
            "client_id_preview": "8515126104…rcontent.com",
        })
        self.assertEqual(formatted["oauthClientKey"], "vault:gmail-joinrack")
        self.assertEqual(formatted["clientIdPreview"], "8515126104…rcontent.com")


if __name__ == "__main__":
    unittest.main()
