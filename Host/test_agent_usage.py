import asyncio
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import threading
import unittest

import agent_usage
import ssh_acp


def _load_hermes_runtime_transport():
    pkg_dir = Path(__file__).resolve().parent / "hermes-runtime"
    pkg_name = "riptide_hermes_runtime_pkg"
    if pkg_name not in sys.modules:
        pkg_spec = importlib.util.spec_from_file_location(
            pkg_name,
            pkg_dir / "__init__.py",
            submodule_search_locations=[str(pkg_dir)],
        )
        pkg_module = importlib.util.module_from_spec(pkg_spec)
        sys.modules[pkg_name] = pkg_module
    path = pkg_dir / "transport.py"
    spec = importlib.util.spec_from_file_location(f"{pkg_name}.transport", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


class AgentUsageTests(unittest.TestCase):
    def test_parses_t3_http_quota_response_v1(self):
        payload = {
            "version": 1,
            "accounts": [
                {
                    "id": "acct-1",
                    "label": "Antigravity",
                    "windows": [
                        {
                            "id": "gemini-pro-5h",
                            "kind": "session",
                            "label": "Gemini Pro",
                            "usedPercent": 28,
                            "resetsAt": "2026-12-02T14:20:00Z",
                        }
                    ],
                },
                {
                    "id": "acct-2",
                    "label": "Backup",
                    "windows": [
                        {"id": "weekly", "kind": "weekly", "label": "Weekly", "usedPercent": 60}
                    ],
                },
            ],
        }
        snapshot = agent_usage.parse_http_quota_payload(payload, account_id="acct-2")
        self.assertEqual(snapshot["providerName"], "Backup")
        self.assertEqual(len(snapshot["windows"]), 1)
        self.assertEqual(snapshot["windows"][0]["usedPercent"], 60.0)
        self.assertEqual(snapshot["windows"][0]["kind"], "weekly")

    def test_parses_codex_wham_payload(self):
        payload = {
            "plan_type": "plus",
            "rate_limit": {
                "primary_window": {"used_percent": 32, "reset_at": 1800000000, "limit_window_seconds": 18000},
                "secondary_window": {"used_percent": 12, "reset_at": 1800500000, "limit_window_seconds": 604800},
            },
        }
        snapshot = agent_usage.parse_codex_wham_payload(payload)
        self.assertEqual(snapshot["providerName"], "Codex")
        self.assertEqual(snapshot["planLabel"], "ChatGPT Plus")
        self.assertEqual(len(snapshot["windows"]), 2)
        self.assertEqual(snapshot["windows"][0]["id"], "codex:primary")
        self.assertEqual(snapshot["windows"][0]["usedPercent"], 32.0)
        self.assertEqual(snapshot["windows"][0]["windowDurationMins"], 300)
        self.assertEqual(snapshot["windows"][1]["kind"], "weekly")
        self.assertEqual(snapshot["windows"][1]["usedPercent"], 12.0)

    def test_parses_native_agy_usage_json_groups_and_ignores_epoch_resets(self):
        raw = json.dumps({
            "conversation_id": "",
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "description": "Models within this group: Gemini 4 Neon, Gemini 4 Carbon",
                            "buckets": [
                                {
                                    "id": "gemini-weekly",
                                    "name": "Weekly Limit Remaining",
                                    "window": "weekly",
                                    "remaining_fraction": 0.87,
                                    "reset_time": "2026-12-09T10:06:56Z",
                                },
                                {
                                    "id": "gemini-5h",
                                    "name": "Five Hour Limit Remaining",
                                    "window": "5h",
                                    "remaining_fraction": 0.49,
                                    "reset_time": "2026-12-02T15:06:56Z",
                                },
                            ],
                        },
                        {
                            "name": "Claude and GPT models",
                            "description": "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
                            "buckets": [
                                {
                                    "id": "3p-weekly",
                                    "name": "Weekly Limit Remaining",
                                    "window": "weekly",
                                    "remaining_fraction": 1,
                                    "reset_time": "1970-01-01T00:00:00Z",
                                },
                                {
                                    "id": "3p-5h",
                                    "name": "Five Hour Limit Remaining",
                                    "window": "5h",
                                    "remaining_fraction": 1,
                                    "reset_time": "1970-01-01T00:00:00Z",
                                },
                            ],
                        },
                    ]
                },
            },
        })
        snapshot = agent_usage.parse_antigravity_usage_output(raw)
        self.assertEqual(snapshot["providerName"], "Antigravity")
        self.assertEqual([w["id"] for w in snapshot["windows"]], ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"])
        self.assertEqual(snapshot["windows"][0]["group"], "Gemini Models")
        self.assertEqual(snapshot["windows"][0]["kind"], "session")
        self.assertEqual(snapshot["windows"][0]["windowDurationMins"], 300)
        self.assertEqual(snapshot["windows"][0]["usedPercent"], 51.0)
        self.assertEqual(snapshot["windows"][0]["resetsAt"], "2026-12-02T15:06:56Z")
        self.assertEqual(snapshot["windows"][0]["modelIds"], ["Gemini 4 Neon", "Gemini 4 Carbon"])
        self.assertNotIn("resetsAt", snapshot["windows"][2])
        self.assertNotIn("resetsAt", snapshot["windows"][3])

    def test_reads_antigravity_usage_via_native_cli_with_riptide_state_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake_home = Path(tmp) / "home"
            riptide_state = fake_home / ".riptide-antigravity"
            riptide_state.mkdir(parents=True)
            (riptide_state / "marker").write_text("ok", encoding="utf-8")
            fake_agy = Path(tmp) / "agy"
            fake_agy.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" != \"usage\" ] || [ \"$2\" != \"--json\" ]; then exit 2; fi\n"
                "if [ ! -f \"$HOME/.gemini/marker\" ]; then exit 3; fi\n"
                "printf '%s' '{\"command\":{\"name\":\"usage\",\"data\":{\"groups\":[{\"name\":\"Gemini Models\","
                "\"buckets\":[{\"id\":\"gemini-5h\",\"window\":\"5h\",\"remaining_fraction\":0.62,"
                "\"reset_time\":\"2026-12-02T15:00:00Z\"}]}]}}}'\n",
                encoding="utf-8",
            )
            fake_agy.chmod(0o700)
            old_home = agent_usage.os.environ.get("HOME")
            agent_usage.os.environ["HOME"] = str(fake_home)
            try:
                config = agent_usage.UsageConfig(provider="antigravity", command=str(fake_agy))
                snapshot = asyncio.run(agent_usage.read_usage(config, runtime=agent_usage.ANTIGRAVITY_RUNTIME))
            finally:
                if old_home is None:
                    agent_usage.os.environ.pop("HOME", None)
                else:
                    agent_usage.os.environ["HOME"] = old_home
            self.assertEqual(snapshot["providerName"], "Antigravity")
            self.assertEqual(len(snapshot["windows"]), 1)
            self.assertEqual(snapshot["windows"][0]["usedPercent"], 38.0)

    def test_parses_antigravity_model_map_json(self):
        raw = json.dumps({
            "planLabel": "Google AI Ultra",
            "models": {
                "gemini-4-neon": {
                    "displayName": "Gemini 4 Neon",
                    "quotaInfo": {"remainingFraction": 0.72, "resetTime": "2026-12-02T14:00:00Z"},
                    "weeklyQuotaInfo": {"remainingFraction": 0.59, "resetTime": "2026-12-06T12:00:00Z"},
                }
            },
        })
        snapshot = agent_usage.parse_antigravity_usage_output(raw)
        self.assertEqual(snapshot["providerName"], "Antigravity")
        self.assertEqual(snapshot["planLabel"], "Google AI Ultra")
        self.assertEqual(len(snapshot["windows"]), 2)
        self.assertEqual(snapshot["windows"][0]["usedPercent"], 28.0)
        self.assertEqual(snapshot["windows"][0]["modelIds"], ["gemini-4-neon"])
        self.assertEqual(snapshot["windows"][1]["kind"], "weekly")
        self.assertEqual(snapshot["windows"][1]["usedPercent"], 41.0)

    def test_parses_antigravity_text_fallback(self):
        raw = json.dumps({
            "result": "Gemini Pro (5h): 72% left · resets in 2h 15m\nClaude Weekly: 80% used · resets in 3d 4h\n"
        })
        snapshot = agent_usage.parse_antigravity_usage_output(raw)
        self.assertEqual(len(snapshot["windows"]), 2)
        self.assertEqual(snapshot["windows"][0]["usedPercent"], 28.0)
        self.assertEqual(snapshot["windows"][0]["kind"], "session")
        self.assertIn("resetsAt", snapshot["windows"][0])
        self.assertEqual(snapshot["windows"][1]["usedPercent"], 80.0)
        self.assertEqual(snapshot["windows"][1]["kind"], "weekly")

    def test_reads_authenticated_http_quota_source(self):
        expected_token = "test-usage-token-1234567890"
        received_auth = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                received_auth.append(self.headers.get("Authorization"))
                body = json.dumps({
                    "version": 1,
                    "accounts": [{
                        "id": "ag-main",
                        "label": "Antigravity",
                        "windows": [{"id": "pro-5h", "kind": "session", "label": "Gemini Pro", "usedPercent": 35}],
                    }],
                }).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                token_path = Path(tmp) / "token"
                token_path.write_text(expected_token + "\n", encoding="ascii")
                token_path.chmod(0o600)
                config = agent_usage.UsageConfig(
                    provider="http",
                    source_url=f"http://127.0.0.1:{port}/quota",
                    token_file=token_path,
                )
                agent_usage.validate_config(config)
                snapshot = asyncio.run(agent_usage.read_usage(config))
                self.assertEqual(received_auth, [f"Bearer {expected_token}"])
                self.assertEqual(snapshot["providerName"], "Antigravity")
                self.assertEqual(snapshot["windows"][0]["usedPercent"], 35.0)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2.0)

    def test_ssh_acp_admits_usage_read_with_runtime_and_advertises_capability(self):
        packet = {"jsonrpc": "2.0", "id": 7, "method": agent_usage.USAGE_READ,
                  "params": {"sessionId": "s1", "runtime": "antigravity_acp"}}
        self.assertTrue(ssh_acp.admitted(packet, "/workspace", set()))

        init_reply = {"jsonrpc": "2.0", "id": 1, "result": {"protocolVersion": 1, "agentCapabilities": {}}}
        ssh_acp.advertise_host_capabilities(init_reply, usage_enabled=True)
        self.assertEqual(init_reply["result"]["agentCapabilities"]["_meta"]["riptide.app/usage"], 1)

    def test_hermes_runtime_turn_output_forwards_antigravity_auto_compaction(self):
        transport = _load_hermes_runtime_transport()
        events = []
        output = transport.TurnOutput(lambda *_: None, lambda *_: None, lambda *_: None, "turn-1",
                                      compaction=events.append)
        output.update({
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-1",
            "status": "in_progress",
            "_meta": {"startedAtMs": 1000},
        })
        output.update({
            "sessionUpdate": "compaction_summary_chunk",
            "compactionId": "cmp-1",
            "content": {"type": "text", "text": "Summarizing..."},
        })
        output.update({
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-1",
            "status": "completed",
            "_meta": {"startedAtMs": 1000, "completedAtMs": 6000},
        })
        output.update({
            "sessionUpdate": "compaction_update",
            "compactionId": "cmp-2",
            "status": "failed",
            "error": "Token limit",
        })
        self.assertEqual(len(events), 3)
        self.assertEqual(events[0], {"type": "contextCompaction", "id": "cmp-1", "running": True, "startedAtMs": 1000})
        self.assertEqual(events[1], {"type": "contextCompaction", "id": "cmp-1", "running": False,
                                     "startedAtMs": 1000, "completedAtMs": 6000})
        self.assertEqual(events[2], {"type": "contextCompaction", "id": "cmp-2", "running": False,
                                     "status": "failed", "error": "Token limit"})


if __name__ == "__main__":
    unittest.main()
