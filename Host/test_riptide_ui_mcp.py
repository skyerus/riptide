import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest

from riptide_ui_mcp import (
    DEFAULT_ACTIONS,
    PRESENT_UI_CARD,
    SERVER,
    build_card_payload,
    connector,
    sanitize_web_url,
)
import update_ssh_release

HOST = Path(__file__).resolve().parent


def _extract_card_json(card_block):
    prefix = "```action-card\n"
    suffix = "\n```"
    assert card_block.startswith(prefix), card_block
    assert card_block.endswith(suffix), card_block
    body = card_block[len(prefix):-len(suffix)]
    assert "```" not in body, "Raw triple backticks must not appear inside fenced JSON"
    return json.loads(body)


class RiptideUIMCPTests(unittest.TestCase):
    def start(self, command, env=None):
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=env)
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait, 5)
        self.addCleanup(process.stdin.close)
        return process

    def send(self, process, **packet):
        process.stdin.write((json.dumps({"jsonrpc": "2.0", **packet}) + "\n").encode())
        process.stdin.flush()

    def receive(self, process):
        self.assertTrue(select.select([process.stdout], [], [], 5)[0], "Timed out waiting for a protocol frame")
        return json.loads(process.stdout.readline())

    def call(self, process, request_id, method, **params):
        self.send(process, id=request_id, method=method, params=params)
        return self.receive(process)["result"]

    def test_default_action_inference_across_all_kinds(self):
        # Default kind is approval
        result = build_card_payload({"title": "Deploy v2.4 to production"})
        self.assertRegex(result["card_id"], r"^card_[0-9a-f]{12}$")
        self.assertEqual(result["instruction"], "Include card_block verbatim in your reply.")
        card = _extract_card_json(result["card_block"])
        self.assertEqual(card["card_id"], result["card_id"])
        self.assertEqual(card["kind"], "approval")
        self.assertEqual(card["actions"], list(DEFAULT_ACTIONS["approval"]))

        # Review defaults
        review = _extract_card_json(build_card_payload({"kind": "review", "title": "Release notes"})["card_block"])
        self.assertEqual(review["actions"], list(DEFAULT_ACTIONS["review"]))

        # Input defaults
        inp = _extract_card_json(build_card_payload({"kind": "input", "title": "Add release note"})["card_block"])
        self.assertEqual(inp["actions"], list(DEFAULT_ACTIONS["input"]))

        # Choice and info default to no actions when omitted
        for kind in ("choice", "info"):
            parsed = _extract_card_json(build_card_payload({"kind": kind, "title": f"Sample {kind}"})["card_block"])
            self.assertEqual(parsed["kind"], kind)
            self.assertNotIn("actions", parsed)

    def test_full_payload_preserves_custom_actions_metadata_and_editable_text(self):
        result = build_card_payload({
            "card_id": "card_release_01",
            "kind": "approval",
            "title": "Publish weekly changelog",
            "subtitle": "Scheduled · Tomorrow 09:00 UTC",
            "badge": "GitHub",
            "body": "Includes **3 fixes** and new webhook signing.",
            "metadata": [
                {"label": "Repo", "value": "acme/core"},
                {"label": "Branch", "value": "main"},
            ],
            "media": [
                {
                    "label": "Preview release",
                    "url": "https://github.com/acme/core/releases/tag/v2.4.0",
                    "image_url": "https://images.example.com/release-v24.png",
                }
            ],
            "editable_text": {
                "label": "Release summary",
                "value": "v2.4.0 adds signed webhooks and faster sync.",
                "placeholder": "Edit summary...",
            },
            "actions": [
                {"id": "publish", "label": "Publish now", "style": "primary"},
                {
                    "id": "edit",
                    "label": "Edit",
                    "style": "secondary",
                    "collects_input": True,
                    "input_placeholder": "Revise copy...",
                },
                {"id": "skip", "label": "Skip", "style": "destructive"},
            ],
        })
        self.assertEqual(result["card_id"], "card_release_01")
        card = _extract_card_json(result["card_block"])
        self.assertEqual(card["badge"], "GitHub")
        self.assertEqual(card["subtitle"], "Scheduled · Tomorrow 09:00 UTC")
        self.assertEqual(len(card["metadata"]), 2)
        self.assertEqual(len(card["media"]), 1)
        self.assertEqual(card["editable_text"]["value"], "v2.4.0 adds signed webhooks and faster sync.")
        self.assertEqual([a["id"] for a in card["actions"]], ["publish", "edit", "skip"])
        self.assertTrue(card["actions"][1]["collects_input"])

    def test_url_sanitization_drops_unsafe_schemes_and_empty_media_items(self):
        self.assertEqual(sanitize_web_url("https://example.com/a?b=1"), "https://example.com/a?b=1")
        self.assertEqual(sanitize_web_url("http://example.com/path"), "http://example.com/path")
        for bad in (
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<script>",
            "ftp://example.com/file",
            "https://example.com/has space",
            "https://",
            "",
            None,
        ):
            self.assertIsNone(sanitize_web_url(bad), f"Expected {bad!r} to be dropped")

        result = build_card_payload({
            "title": "Link check",
            "media": [
                {"label": "Bad only", "url": "javascript:alert(1)", "image_url": "file:///tmp/x.png"},
                {"label": "Mixed", "url": "https://example.com/post", "image_url": "data:image/png;base64,AAA"},
                {"label": "Valid both", "url": "http://example.org/doc", "image_url": "https://cdn.example.org/1.png"},
            ],
        })
        card = _extract_card_json(result["card_block"])
        self.assertEqual(card["media"], [
            {"label": "Mixed", "url": "https://example.com/post"},
            {"label": "Valid both", "url": "http://example.org/doc", "image_url": "https://cdn.example.org/1.png"},
        ])

    def test_triple_backticks_in_body_do_not_break_markdown_fence(self):
        result = build_card_payload({
            "title": "Code snippet review",
            "body": "Run this:\n```bash\necho hi\n```",
            "editable_text": {"value": "```json\n{}\n```"},
        })
        card = _extract_card_json(result["card_block"])
        self.assertEqual(card["body"], "Run this:\n```bash\necho hi\n```")
        self.assertEqual(card["editable_text"]["value"], "```json\n{}\n```")

    def test_malformed_inputs_raise_clean_validation_errors(self):
        bad_payloads = [
            "not a dict",
            {},
            {"title": "   "},
            {"title": "Ok", "extra_field": 123},
            {"title": "Ok", "kind": "social_post"},
            {"title": "Ok", "card_id": "bad card id!"},
            {"title": "Ok", "card_id": "[injected]"},
            {"title": "Ok", "metadata": [{"label": str(i), "value": "v"} for i in range(7)]},
            {"title": "Ok", "metadata": [{"label": "", "value": "v"}]},
            {"title": "Ok", "media": "https://example.com"},
            {"title": "Ok", "editable_text": {"label": "Missing value"}},
            {"title": "Ok", "actions": [{"id": f"a{i}", "label": f"A{i}", "style": "secondary"} for i in range(7)]},
            {"title": "Ok", "actions": [{"id": "dup", "label": "One"}, {"id": "dup", "label": "Two"}]},
            {"title": "Ok", "actions": [{"id": "bad id", "label": "Bad"}]},
            {"title": "Ok", "actions": [{"id": "ok", "label": "Ok", "style": "danger"}]},
            {"title": "Ok", "actions": [{"id": "ok", "label": "Ok", "collects_input": "yes"}]},
        ]
        for payload in bad_payloads:
            with self.assertRaises(ValueError, msg=f"Expected ValueError for {payload!r}"):
                build_card_payload(payload)

    def test_mcp_stdio_tools_list_and_tools_call(self):
        mcp = self.start([sys.executable, "-B", str(HOST / "riptide_ui_mcp.py")])
        init = self.call(mcp, 1, "initialize", protocolVersion="2025-11-25", capabilities={})
        self.assertEqual(init["serverInfo"]["name"], SERVER)
        self.send(mcp, method="notifications/initialized")

        tools = self.call(mcp, 2, "tools/list")["tools"]
        self.assertEqual([tool["name"] for tool in tools], [PRESENT_UI_CARD])
        schema = tools[0]["inputSchema"]
        self.assertEqual(schema["required"], ["title"])
        self.assertIn("actions", schema["properties"])

        # Valid call
        self.send(mcp, id=3, method="tools/call", params={
            "name": PRESENT_UI_CARD,
            "arguments": {"title": "Approve deploy", "card_id": "deploy_42", "badge": "Prod"},
        })
        reply = self.receive(mcp)
        self.assertEqual(reply["id"], 3)
        self.assertFalse(reply["result"]["isError"])
        payload = json.loads(reply["result"]["content"][0]["text"])
        self.assertEqual(payload["card_id"], "deploy_42")
        self.assertEqual(_extract_card_json(payload["card_block"])["badge"], "Prod")

        # Invalid call returns isError=True
        self.send(mcp, id=4, method="tools/call", params={
            "name": PRESENT_UI_CARD,
            "arguments": {"title": ""},
        })
        err_reply = self.receive(mcp)
        self.assertEqual(err_reply["id"], 4)
        self.assertTrue(err_reply["result"]["isError"])
        self.assertIn("error", json.loads(err_reply["result"]["content"][0]["text"]))

        # Unknown tool returns isError=True
        self.send(mcp, id=5, method="tools/call", params={"name": "nope", "arguments": {}})
        unknown_reply = self.receive(mcp)
        self.assertTrue(unknown_reply["result"]["isError"])

    def test_ssh_acp_optional_enable_ui_cards_connector_and_release_payload(self):
        self.assertIn("riptide_ui_mcp.py", update_ssh_release.PAYLOAD)
        conn = connector(python_executable=sys.executable, host_dir=HOST)
        self.assertEqual(conn, {
            "name": SERVER,
            "command": sys.executable,
            "args": [str(HOST / "riptide_ui_mcp.py")],
            "env": [],
        })

        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        agent = ("import json, sys\n"
                 "for line in sys.stdin:\n"
                 "    frame = json.loads(line)\n"
                 "    print(json.dumps({'id': frame['id'], 'result': frame['params']}), flush=True)\n")
        wrapper = HOST / "ssh_acp.py"
        acp = self.start(
            [sys.executable, str(wrapper), "--workspace", str(root), "--enable-ui-cards",
             "--", sys.executable, "-c", agent],
            {**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp"},
        )
        enabled = self.call(acp, 2, "session/load", cwd=str(root), sessionId="main", mcpServers=[])["mcpServers"]
        self.assertEqual(enabled, [conn])

    def test_release_verify_accepts_enable_ui_cards(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        argv = [
            sys.executable,
            str(HOST / "ssh_acp.py"),
            "--workspace",
            str(root),
            "--enable-ui-cards",
            "--",
            sys.executable,
            "-c",
            "pass",
        ]
        update_ssh_release.verify(argv)


if __name__ == "__main__":
    unittest.main()
