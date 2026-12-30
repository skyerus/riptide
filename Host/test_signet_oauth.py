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
        thread = threading.Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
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
            thread.join(timeout=2.0)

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
        thread = threading.Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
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
            thread.join(timeout=2.0)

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

    def test_cron_mandates_and_owner_key_rpcs_with_428_challenge(self) -> None:
        import asyncio
        import tempfile

        received: list[tuple[str, str, dict | None]] = []

        class CronFakeHub(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                received.append(("GET", self.path, None))
                if self.path == "/admin/api/mobile/overview":
                    resp = {
                        "ok": True,
                        "health": {"status": "ok"},
                        "catalog": [],
                        "providers": [],
                        "accounts": [],
                        "upstreams": [],
                        "agents": [],
                        "judge": {"judge": {}, "available_providers": []},
                        "escalations": [],
                        "audit": [],
                        "cron_mandates": [
                            {
                                "id": "cm_1",
                                "agent_id": "vps-main",
                                "job_id": "job_1",
                                "name": "Daily Brief",
                                "instruction": "Summarize inbox.",
                                "allowed_tools": ["google-gmail/personal:create_draft"],
                                "max_writes_per_run": 10,
                                "enabled": True,
                                "sealed": True,
                                "seal_valid": True,
                                "seal_status": "valid",
                                "seal_key_id": "ok_1",
                                "expired": False,
                            }
                        ],
                        "owner_keys": {
                            "owner_policy_lock_active": True,
                            "passkey_credential_ids": ["cred_1"],
                            "keys": [
                                {
                                    "id": "ok_1",
                                    "label": "Riptide iPhone Face ID",
                                    "pubkey_hex": "04" + "ab" * 64,
                                    "key_type": "ios_secure_enclave",
                                    "active": True,
                                }
                            ],
                        },
                    }
                    self._reply(200, resp)
                    return
                if self.path == "/admin/api/owner-keys/enroll-request/okr_1":
                    self._reply(200, {"ok": True, "request_id": "okr_1", "status": "approved", "enrolled": True})
                    return
                self._reply(404, {"ok": False})

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length") or "0")
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                received.append(("POST", self.path, payload))
                if self.path == "/admin/api/agents/vps-main/cron-mandates":
                    if not payload.get("owner_signature_hex"):
                        self._reply(428, {
                            "decision": "owner_touchid_required",
                            "reason": "Seal cron mandate with Face ID",
                            "passkey_credential_ids": ["cred_1"],
                            "challenge": {
                                "challenge_id": "ch_1",
                                "action": "upsert_cron_mandate",
                                "target_id": "vps-main:job_1",
                                "nonce": "nonce_1",
                                "reason": "Seal cron mandate",
                                "expires_at": 1999999999,
                                "payload_to_sign": "signet:v1:ch_1",
                            },
                        })
                        return
                    self._reply(200, {
                        "ok": True,
                        "mandate": {
                            "id": "cm_1",
                            "agent_id": "vps-main",
                            "job_id": payload["job_id"],
                            "name": payload["name"],
                            "instruction": payload["instruction"],
                            "allowed_tools": payload["allowed_tools"],
                            "max_writes_per_run": payload["max_writes_per_run"],
                            "enabled": True,
                            "sealed": True,
                            "seal_valid": True,
                            "seal_status": "valid",
                            "seal_key_id": "ok_1",
                            "expired": False,
                        },
                    })
                    return
                if self.path == "/admin/api/cron-mandates/cm_1/delete":
                    self._reply(200, {"ok": True, "deleted": True})
                    return
                if self.path == "/admin/api/owner-keys/enroll-request":
                    self._reply(200, {
                        "ok": True,
                        "enrolled": False,
                        "request_id": "okr_1",
                        "approve_url": f"{payload.get('public_base_url', '')}/ssh-approve/owner-key/okr_1?t=tok",
                        "expires_in_seconds": 300,
                    })
                    return
                self._reply(404, {"ok": False})

            def _reply(self, code: int, data: dict) -> None:
                body = json.dumps(data).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                return

        hub = HTTPServer(("127.0.0.1", 0), CronFakeHub)
        port = hub.server_address[1]
        thread = threading.Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        try:
            cfg = purchase_approval.PurchaseBridgeConfig(base_url=f"http://127.0.0.1:{port}", admin_token="tok")

            async def run_all() -> None:
                ov = await signet_oauth.handle_signet_rpc(signet_oauth.SIGNET_OVERVIEW, {}, cfg)
                self.assertTrue(ov["ok"])
                self.assertEqual(len(ov["cronMandates"]), 1)
                self.assertEqual(ov["cronMandates"][0]["sealStatus"], "valid")
                self.assertTrue(ov["ownerKeys"]["ownerPolicyLockActive"])
                self.assertEqual(ov["ownerKeys"]["keys"][0]["id"], "ok_1")

                # First call returns 428 challenge
                res428 = await signet_oauth.handle_signet_rpc(
                    signet_oauth.SIGNET_CRON_MANDATE_UPSERT,
                    {
                        "agentId": "vps-main",
                        "jobId": "job_1",
                        "name": "Daily Brief",
                        "instruction": "Summarize inbox.",
                        "allowedTools": ["google-gmail/personal:create_draft"],
                        "maxWritesPerRun": 10,
                    },
                    cfg,
                )
                self.assertFalse(res428["ok"])
                self.assertTrue(res428["ownerAuthRequired"])
                self.assertEqual(res428["challenge"]["challengeId"], "ch_1")

                # Signed retry succeeds
                sealed = await signet_oauth.handle_signet_rpc(
                    signet_oauth.SIGNET_CRON_MANDATE_UPSERT,
                    {
                        "agentId": "vps-main",
                        "jobId": "job_1",
                        "name": "Daily Brief",
                        "instruction": "Summarize inbox.",
                        "allowedTools": ["google-gmail/personal:create_draft"],
                        "maxWritesPerRun": 10,
                        "ownerChallengeId": "ch_1",
                        "ownerSignatureHex": "3045022100",
                    },
                    cfg,
                )
                self.assertTrue(sealed["ok"])
                self.assertTrue(sealed["mandate"]["sealValid"])

                deleted = await signet_oauth.handle_signet_rpc(
                    signet_oauth.SIGNET_CRON_MANDATE_DELETE,
                    {"mandateId": "cm_1", "ownerChallengeId": "ch_2", "ownerSignatureHex": "3045"},
                    cfg,
                )
                self.assertTrue(deleted["ok"])
                self.assertTrue(deleted["deleted"])

                enroll = await signet_oauth.handle_signet_rpc(
                    signet_oauth.SIGNET_OWNER_KEY_ENROLL,
                    {"pubkeyHex": "04" + "cd" * 64, "label": "iPhone", "publicBaseUrl": "https://connect.example.com"},
                    cfg,
                )
                self.assertTrue(enroll["ok"])
                self.assertEqual(enroll["requestId"], "okr_1")
                self.assertEqual(enroll["approveUrl"], "https://connect.example.com/ssh-approve/owner-key/okr_1?t=tok")

                st = await signet_oauth.handle_signet_rpc(
                    signet_oauth.SIGNET_OWNER_KEY_STATUS,
                    {"requestId": "okr_1"},
                    cfg,
                )
                self.assertTrue(st["ok"])
                self.assertTrue(st["enrolled"])

            asyncio.run(run_all())

            # Verify public URL discovery from Caddyfile without hardcoded personal domains.
            with tempfile.TemporaryDirectory() as tmp:
                caddy = Path(tmp) / "Caddyfile"
                caddy.write_text("# BEGIN SIGNET SSH APPROVE\nconnect.example.org {\n}\n", encoding="utf-8")
                self.assertEqual(
                    signet_oauth._resolve_public_signet_url(
                        daemon_config_path=Path(tmp) / "missing.json",
                        caddyfile_path=caddy,
                    ),
                    "https://connect.example.org",
                )
        finally:
            hub.shutdown()
            hub.server_close()
            thread.join(timeout=2.0)

    def test_update_agent_grants_preserves_rbac_rules_and_hidden_peer_grants(self) -> None:
        posted_payloads: list[dict] = []
        fail_agents_get = {"enabled": False}
        stored_grants = [
            {
                "integration": "supabase",
                "instance": "sable-house",
                "deny": ["execute_sql"],
                "hard_confirm": ["storage_delete_object"],
                "allow": ["list_tables"],
                "plain_english": "Read-only SQL and bounded storage deletes.",
                "judged_storage_delete_prefixes": ["media/tmp/"],
            },
            {
                "integration": "github",
                "instance": "personal",
            },
            {
                "integration": "peer",
                "instance": "codex-vps",
                "allow": ["ask_peer"],
            },
            {
                "upstream": "peer/mac-helper",
                "deny": ["run_shell"],
            },
        ]

        class RBACFakeHub(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.headers.get("Authorization") != "Bearer tok":
                    self._reply(401, {"error": "unauthorized"})
                    return
                if self.path == "/admin/api/agents":
                    if fail_agents_get["enabled"]:
                        self._reply(500, {"error": "database unavailable"})
                        return
                    self._reply(200, {
                        "agents": [
                            {
                                "id": "hermes",
                                "name": "Hermes",
                                "grants": list(stored_grants),
                            }
                        ]
                    })
                    return
                self._reply(404, {"error": "not found"})

            def do_POST(self) -> None:  # noqa: N802
                if self.headers.get("Authorization") != "Bearer tok":
                    self._reply(401, {"error": "unauthorized"})
                    return
                length = int(self.headers.get("Content-Length") or "0")
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                if self.path == "/admin/api/agents/hermes/grants":
                    posted_payloads.append(payload)
                    stored_grants[:] = payload["grants"]
                    self._reply(200, {"agent": {"id": "hermes", "name": "Hermes", "grants": payload["grants"]}})
                    return
                self._reply(404, {"error": "not found"})

            def _reply(self, code: int, data: dict) -> None:
                body = json.dumps(data).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                return

        hub = HTTPServer(("127.0.0.1", 0), RBACFakeHub)
        port = hub.server_address[1]
        thread = threading.Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        try:
            cfg = purchase_approval.PurchaseBridgeConfig(base_url=f"http://127.0.0.1:{port}", admin_token="tok")

            # Mobile UI sends stripped {integration, instance} grants removing github/personal and adding slack/work,
            # while omitting hidden peer/* grants.
            res = signet_oauth.update_signet_agent_grants_sync(
                cfg,
                agent_id="hermes",
                grants=[
                    {"integration": "supabase", "instance": "sable-house"},
                    {"integration": "slack", "instance": "work"},
                ],
            )
            self.assertTrue(res["ok"])
            self.assertEqual(len(posted_payloads), 1)
            sent = posted_payloads[0]["grants"]

            supa = next(g for g in sent if g.get("integration") == "supabase" and g.get("instance") == "sable-house")
            self.assertEqual(supa["deny"], ["execute_sql"])
            self.assertEqual(supa["hard_confirm"], ["storage_delete_object"])
            self.assertEqual(supa["allow"], ["list_tables"])
            self.assertEqual(supa["plain_english"], "Read-only SQL and bounded storage deletes.")
            self.assertEqual(supa["judged_storage_delete_prefixes"], ["media/tmp/"])

            self.assertTrue(any(g.get("integration") == "slack" and g.get("instance") == "work" for g in sent))
            self.assertFalse(any(g.get("integration") == "github" for g in sent))

            # Both hidden peer/* grant styles must be preserved verbatim.
            peer_codex = next(g for g in sent if g.get("integration") == "peer" and g.get("instance") == "codex-vps")
            self.assertEqual(peer_codex["allow"], ["ask_peer"])
            peer_mac = next(g for g in sent if g.get("upstream") == "peer/mac-helper")
            self.assertEqual(peer_mac["deny"], ["run_shell"])

            # Fail closed if existing grants cannot be inspected: must NOT blindly overwrite via POST.
            fail_agents_get["enabled"] = True
            err_res = signet_oauth.update_signet_agent_grants_sync(
                cfg,
                agent_id="hermes",
                grants=[{"integration": "slack", "instance": "work"}],
            )
            self.assertFalse(err_res["ok"])
            self.assertEqual(len(posted_payloads), 1)
        finally:
            hub.shutdown()
            hub.server_close()
            thread.join(timeout=2.0)

    def test_s4_006_create_signet_agent_handles_428_challenge_and_forwards_owner_auth(self) -> None:
        import asyncio

        received_payloads: list[dict] = []

        class AgentCreateFakeHub(BaseHTTPRequestHandler):
            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length") or "0")
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                received_payloads.append(payload)
                if self.path == "/admin/api/agents":
                    if not payload.get("owner_signature_hex"):
                        self._reply(428, {
                            "ok": False,
                            "decision": "owner_touchid_required",
                            "reason": "Create agent requires Owner Face ID",
                            "passkey_credential_ids": ["cred_1"],
                            "challenge": {
                                "challenge_id": "ch_create_1",
                                "action": "upsert_agent",
                                "target_id": payload["id"],
                                "nonce": "nonce_create",
                                "reason": "Create agent",
                                "expires_at": 1999999999,
                                "payload_to_sign": "signet:v1:ch_create_1",
                            },
                        })
                        return
                    self._reply(200, {
                        "agent": {
                            "id": payload["id"],
                            "name": payload["name"],
                            "description": payload.get("description", ""),
                            "grants": payload.get("grants", []),
                            "escalation_mode": payload.get("escalation_mode", "conversational_deny"),
                            "enforce_lease": True,
                            "revoked": False,
                        },
                        "token": "asig_agent_created_tok",
                    })
                    return
                self._reply(404, {"error": "not found"})

            def _reply(self, code: int, data: dict) -> None:
                body = json.dumps(data).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                return

        hub = HTTPServer(("127.0.0.1", 0), AgentCreateFakeHub)
        port = hub.server_address[1]
        thread = threading.Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        try:
            cfg = purchase_approval.PurchaseBridgeConfig(base_url=f"http://127.0.0.1:{port}", admin_token="tok")

            async def run_flow() -> None:
                res428 = await signet_oauth.handle_signet_rpc(
                    signet_oauth.SIGNET_AGENT_CREATE,
                    {"id": "new-bot", "name": "New Bot", "grants": [{"integration": "github", "instance": "personal"}]},
                    cfg,
                )
                self.assertFalse(res428["ok"])
                self.assertTrue(res428["ownerAuthRequired"])
                self.assertEqual(res428["challenge"]["challengeId"], "ch_create_1")
                self.assertEqual(res428["challenge"]["action"], "upsert_agent")

                created = await signet_oauth.handle_signet_rpc(
                    signet_oauth.SIGNET_AGENT_CREATE,
                    {
                        "id": "new-bot",
                        "name": "New Bot",
                        "grants": [{"integration": "github", "instance": "personal"}],
                        "ownerChallengeId": "ch_create_1",
                        "ownerSignatureHex": "3045022100deadbeef",
                    },
                    cfg,
                )
                self.assertTrue(created["ok"])
                self.assertEqual(created["agent"]["id"], "new-bot")
                self.assertEqual(created["token"], "asig_agent_created_tok")

            asyncio.run(run_flow())
            self.assertEqual(received_payloads[1]["owner_challenge_id"], "ch_create_1")
            self.assertEqual(received_payloads[1]["owner_signature_hex"], "3045022100deadbeef")
        finally:
            hub.shutdown()
            hub.server_close()
            thread.join(timeout=2.0)

    def test_h2_002_s4_004_strict_url_and_redirect_validation(self) -> None:
        import os
        import tempfile
        from unittest import mock

        # Prefix-matching bypasses MUST be rejected; exact loopback/https/riptide allowed.
        for bad_redir in (
            "http://localhost.evil.example/cb",
            "http://127.0.0.1.evil.example/cb",
            "http://localhost@evil.example/cb",
            "http://evil.example/cb",
            "javascript:alert(1)",
            "https:///missing-host",
            "https://user:pass@example.com/cb",
            "https://example.com/cb\nnewline",
        ):
            self.assertFalse(signet_oauth._is_valid_redirect_uri(bad_redir), bad_redir)

        for good_redir in (
            "http://localhost:8787/cb",
            "http://127.0.0.1:8787/cb",
            "http://[::1]:8787/cb",
            "https://connect.example.com/signet/oauth/callback",
            "riptide://signet/oauth/callback",
        ):
            self.assertTrue(signet_oauth._is_valid_redirect_uri(good_redir), good_redir)

        with tempfile.TemporaryDirectory() as tmp:
            missing_cfg = Path(tmp) / "missing.json"
            with mock.patch.dict(os.environ, {"SIGNET_OAUTH_REDIRECT_URI": "http://localhost.evil.example/cb"}):
                self.assertEqual(
                    signet_oauth.resolve_default_redirect_uri(missing_cfg),
                    signet_oauth.SIGNET_REDIRECT_URI,
                )

        # Signet hub returning unsafe authorize_url or relative approve_url MUST fail closed.
        responses = {
            "authorize_url": "http://github.com/login/oauth/authorize",
            "approve_url": "/ssh-approve/owner-key/okr_1?t=tok",
            "enrolled": False,
        }

        class BadUrlHub(BaseHTTPRequestHandler):
            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length") or "0")
                _ = self.rfile.read(length)
                if self.path == "/admin/api/oauth/start":
                    resp = {"ok": True, "authorize_url": responses["authorize_url"], "state": "st_123456789012"}
                elif self.path == "/admin/api/owner-keys/enroll-request":
                    resp = {
                        "ok": True,
                        "enrolled": responses["enrolled"],
                        "request_id": "okr_1",
                        "approve_url": responses["approve_url"],
                        "expires_in_seconds": 300,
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

        hub = HTTPServer(("127.0.0.1", 0), BadUrlHub)
        port = hub.server_address[1]
        thread = threading.Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        try:
            cfg = purchase_approval.PurchaseBridgeConfig(base_url=f"http://127.0.0.1:{port}", admin_token="tok")

            # Prefix bypass redirectUri rejected before reaching Signet
            bad_req = signet_oauth.start_signet_oauth_sync(
                cfg, integration_id="github", redirect_uri="http://localhost.evil.example/cb"
            )
            self.assertFalse(bad_req["ok"])

            # Non-HTTPS authorize_url from Signet rejected
            bad_auth = signet_oauth.start_signet_oauth_sync(cfg, integration_id="github")
            self.assertFalse(bad_auth["ok"])

            # Empty-host https:///path rejected
            responses["authorize_url"] = "https:///login"
            self.assertFalse(signet_oauth.start_signet_oauth_sync(cfg, integration_id="github")["ok"])

            # Relative approve_url from Signet rejected (prevents ASWebAuthenticationSession crash)
            bad_enroll = signet_oauth.enroll_signet_owner_key_sync(cfg, pubkey_hex="04" + "ab" * 64)
            self.assertFalse(bad_enroll["ok"])

            # Plaintext http:// approve_url rejected
            responses["approve_url"] = "http://connect.example.com/ssh-approve/owner-key/okr_1"
            self.assertFalse(signet_oauth.enroll_signet_owner_key_sync(cfg, pubkey_hex="04" + "ab" * 64)["ok"])

            # Auto-enrolled (enrolled=True, empty approve_url) succeeds cleanly
            responses["enrolled"] = True
            responses["approve_url"] = ""
            ok_enrolled = signet_oauth.enroll_signet_owner_key_sync(cfg, pubkey_hex="04" + "ab" * 64)
            self.assertTrue(ok_enrolled["ok"])
            self.assertTrue(ok_enrolled["enrolled"])
        finally:
            hub.shutdown()
            hub.server_close()
            thread.join(timeout=2.0)


if __name__ == "__main__":
    unittest.main()
