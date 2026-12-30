import base64
import gzip
import hashlib
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from riptide_demo_media import (
    MEDIA_CHUNK_SIZE,
    default_media_dir,
    read_media_chunk,
    stage_media_bytes,
)
import riptide_ui_mcp
from riptide_ui_mcp import (
    DEFAULT_ACTIONS,
    PRESENT_CRON_MANDATE,
    PRESENT_DEMO,
    PRESENT_JOB_CARD,
    PRESENT_SHOPPING_CARDS,
    PRESENT_UI_CARD,
    SERVER,
    build_card_payload,
    build_cron_mandate_payload,
    build_demo_payload,
    build_shopping_cards_payload,
    connector,
    extract_product_image_from_html,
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


def _extract_demo_json(demo_block):
    prefix = "```demo\n"
    suffix = "\n```"
    assert demo_block.startswith(prefix), demo_block
    assert demo_block.endswith(suffix), demo_block
    body = demo_block[len(prefix):-len(suffix)]
    assert "```" not in body, "Raw triple backticks must not appear inside fenced JSON"
    return json.loads(body)


def _extract_shopping_json(card_block):
    prefix = "```shopping\n"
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
        self.assertEqual(
            [tool["name"] for tool in tools],
            [PRESENT_UI_CARD, PRESENT_DEMO, PRESENT_JOB_CARD, PRESENT_SHOPPING_CARDS, PRESENT_CRON_MANDATE],
        )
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

        # Valid present_cron_mandate call
        self.send(mcp, id=5, method="tools/call", params={
            "name": PRESENT_CRON_MANDATE,
            "arguments": {
                "agent_id": "vps-sable-accountant",
                "job_id": "848fa4709662",
                "name": "Weekly FreeAgent Reconciliation",
                "allowed_tools": [
                    "freeagent/sable:create_bank_transaction_explanation",
                    "freeagent/sable:update_bank_transaction_explanation",
                ],
                "instruction": "Match bank transactions against Gmail/Supabase receipts and update FreeAgent explanations.",
                "max_writes_per_run": 25,
                "schedule": "Mondays at 08:00",
            },
        })
        cm_reply = self.receive(mcp)
        self.assertEqual(cm_reply["id"], 5)
        self.assertFalse(cm_reply["result"]["isError"])
        cm_payload = json.loads(cm_reply["result"]["content"][0]["text"])
        self.assertTrue(cm_payload["mandate_block"].startswith("```signet-cron-mandate\n"))
        self.assertEqual(cm_payload["mandate"]["job_id"], "848fa4709662")

        # Catch-all wildcard rejected
        with self.assertRaises(ValueError):
            build_cron_mandate_payload({
                "job_id": "bad",
                "name": "Bad",
                "allowed_tools": ["*"],
                "instruction": "Do anything",
            })
        self.assertIn("error", json.loads(err_reply["result"]["content"][0]["text"]))

        # Unknown tool returns isError=True
        self.send(mcp, id=5, method="tools/call", params={"name": "nope", "arguments": {}})
        unknown_reply = self.receive(mcp)
        self.assertTrue(unknown_reply["result"]["isError"])

    def test_ssh_acp_optional_enable_ui_cards_connector_and_release_payload(self):
        self.assertIn("riptide_ui_mcp.py", update_ssh_release.PAYLOAD)
        self.assertIn("riptide_demo_media.py", update_ssh_release.PAYLOAD)
        conn = connector(python_executable=sys.executable, host_dir=HOST)
        self.assertEqual(conn, {
            "name": SERVER,
            "command": sys.executable,
            "args": [str(HOST / "riptide_ui_mcp.py")],
            "env": [],
        })

        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        expected_media_dir = default_media_dir(root)
        expected_conn = connector(
            python_executable=sys.executable,
            host_dir=HOST,
            workspace=root,
            media_dir=expected_media_dir,
        )
        agent = ("import json, sys\n"
                 "for line in sys.stdin:\n"
                 "    frame = json.loads(line)\n"
                 "    if frame.get('method') == 'initialize':\n"
                 "        res = {'protocolVersion': 1, 'agentCapabilities': {'loadSession': True}}\n"
                 "    else:\n"
                 "        res = frame['params']\n"
                 "    print(json.dumps({'id': frame['id'], 'result': res}), flush=True)\n")
        wrapper = HOST / "ssh_acp.py"
        acp = self.start(
            [sys.executable, str(wrapper), "--workspace", str(root), "--enable-ui-cards",
             "--", sys.executable, "-c", agent],
            {**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp"},
        )
        init = self.call(acp, 1, "initialize", protocolVersion=1, clientCapabilities={})
        self.assertEqual(init["agentCapabilities"]["_meta"]["riptide.app/demo-media"], 1)
        enabled = self.call(acp, 2, "session/load", cwd=str(root), sessionId="main", mcpServers=[])["mcpServers"]
        self.assertEqual(enabled, [expected_conn])

        # Stage a multi-chunk MP4 asset (> 512 KiB) and stream it over `_riptide/media/read`.
        mp4_payload = b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2" + (b"A" * (MEDIA_CHUNK_SIZE + 4096))
        staged = stage_media_bytes(mp4_payload, kind="video", media_dir=expected_media_dir, filename="clip.mp4")
        chunk1 = self.call(acp, 3, "_riptide/media/read", assetId=staged["asset_id"], offset=0)
        self.assertFalse(chunk1["done"])
        self.assertEqual(chunk1["mimeType"], "video/mp4")
        self.assertEqual(chunk1["size"], len(mp4_payload))
        chunk2 = self.call(acp, 4, "_riptide/media/read", assetId=staged["asset_id"], offset=MEDIA_CHUNK_SIZE)
        self.assertTrue(chunk2["done"])
        reassembled = base64.b64decode(chunk1["data"]) + base64.b64decode(chunk2["data"])
        self.assertEqual(reassembled, mp4_payload)
        self.assertEqual(hashlib.sha256(reassembled).hexdigest(), chunk2["sha256"])

        # Bad UUID is rejected cleanly with JSON-RPC -32602.
        self.send(acp, id=5, method="_riptide/media/read", params={"assetId": "../etc/passwd", "offset": 0})
        err = self.receive(acp)
        self.assertEqual(err["error"]["code"], -32602)

    def test_present_demo_stages_multi_item_html_video_poster_and_svg_and_bundles_siblings(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        media_dir = root / ".staged-media"
        demo_dir = root / "wave-demo"
        demo_dir.mkdir()
        (demo_dir / "style.css").write_text("body { background: #101014; }", encoding="utf-8")
        (demo_dir / "app.js").write_text("console.log('60fps');", encoding="utf-8")
        (demo_dir / "index.html").write_text(
            '<!doctype html><html><head><link rel="stylesheet" href="style.css"></head>'
            '<body><canvas id="c"></canvas><script src="app.js"></script></body></html>',
            encoding="utf-8",
        )
        mp4_bytes = b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2" + b"\x00" * 128
        (demo_dir / "wave.mp4").write_bytes(mp4_bytes)
        png_bytes = b"\x89PNG\r\n\x1a\n" + b"\x00" * 64
        (demo_dir / "poster.png").write_bytes(png_bytes)
        (demo_dir / "emblem.svg").write_text(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><circle cx="50" cy="50" r="40"/></svg>',
            encoding="utf-8",
        )

        result = build_demo_payload(
            {
                "demo_id": "demo_wave_emblem",
                "title": "Wave Emblem Particle Demo",
                "subtitle": "5-layer SVG · 60fps Canvas · 12s H.264",
                "badge": "Live",
                "items": [
                    {"id": "interactive", "label": "Interactive", "kind": "html", "path": "wave-demo/index.html", "height": 340},
                    {"id": "video", "label": "Video", "kind": "video", "path": "wave-demo/wave.mp4",
                     "poster_path": "wave-demo/poster.png", "aspect_ratio": 0.867, "loop": True},
                    {"id": "svg", "label": "SVG", "kind": "svg", "path": "wave-demo/emblem.svg"},
                ],
            },
            workspace=root,
            media_dir=media_dir,
        )
        self.assertEqual(result["demo_id"], "demo_wave_emblem")
        self.assertEqual(len(result["staged_assets"]), 4)
        demo = _extract_demo_json(result["demo_block"])
        self.assertEqual(demo["title"], "Wave Emblem Particle Demo")
        self.assertEqual(len(demo["items"]), 3)

        # Verify relative CSS/JS sibling files were bundled into the staged HTML asset.
        html_chunk = read_media_chunk(media_dir, demo["items"][0]["asset_id"], 0)
        bundled_html = base64.b64decode(html_chunk["data"]).decode("utf-8")
        self.assertIn("<style>\nbody { background: #101014; }\n</style>", bundled_html)
        self.assertIn("<script>\nconsole.log('60fps');\n</script>", bundled_html)

        # Verify staged video bytes match exactly.
        video_chunk = read_media_chunk(media_dir, demo["items"][1]["asset_id"], 0)
        self.assertEqual(base64.b64decode(video_chunk["data"]), mp4_bytes)
        self.assertEqual(video_chunk["mimeType"], "video/mp4")
        self.assertTrue(demo["items"][1]["loop"])
        self.assertIn("poster_asset_id", demo["items"][1])

    def test_present_demo_inline_shorthand_and_security_rejections(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        media_dir = root / ".staged-media"

        # Inline shorthand stays inline when compact and escapes triple backticks.
        inline_res = build_demo_payload(
            {"title": "Compact HTML", "kind": "html", "html": "<div>```code```</div>"},
            workspace=root,
            media_dir=media_dir,
        )
        parsed = _extract_demo_json(inline_res["demo_block"])
        self.assertEqual(parsed["items"][0]["html"], "<div>```code```</div>")

        # Symlink target must be rejected.
        real_html = root / "real.html"
        real_html.write_text("<div>hi</div>", encoding="utf-8")
        link_html = root / "link.html"
        link_html.symlink_to(real_html)
        with self.assertRaises(ValueError):
            build_demo_payload({"title": "Symlink", "kind": "html", "path": str(link_html)},
                               workspace=root, media_dir=media_dir)

        # Bad video magic bytes must be rejected.
        fake_mp4 = root / "fake.mp4"
        fake_mp4.write_bytes(b"NOT A REAL MP4 FILE CONTENT")
        with self.assertRaises(ValueError):
            build_demo_payload({"title": "Fake MP4", "kind": "video", "path": str(fake_mp4)},
                               workspace=root, media_dir=media_dir)

        # Sensitive .env path must be rejected.
        env_file = root / ".env"
        env_file.write_text("SECRET=1", encoding="utf-8")
        with self.assertRaises(ValueError):
            build_demo_payload({"title": "Env", "kind": "html", "path": str(env_file)},
                               workspace=root, media_dir=media_dir)

        # Remote URL rejected for HTML and unsafe schemes rejected for video.
        with self.assertRaises(ValueError):
            build_demo_payload({"title": "Remote HTML", "kind": "html", "url": "https://example.com"},
                               workspace=root, media_dir=media_dir)
        with self.assertRaises(ValueError):
            build_demo_payload({"title": "JS Video", "kind": "video", "url": "javascript:alert(1)"},
                               workspace=root, media_dir=media_dir)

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

    def test_present_shopping_cards_full_payload_schema_parity_and_mcp_roundtrip(self):
        result = build_shopping_cards_payload(
            {
                "title": "Firm hypoallergenic pillows under £50",
                "enrich": False,
                "items": [
                    {
                        "id": "jl-firm-1",
                        "title": "John Lewis Synthetic Firm Support Pillow",
                        "price": "£25.00",
                        "merchant": "John Lewis",
                        "summary": "Hypoallergenic hollowfibre fill with ```firm``` loft for side sleepers.",
                        "url": "https://www.johnlewis.com/john-lewis-firm-pillow/p123",
                        "image_url": "https://johnlewis.scene7.com/is/image/JohnLewis/234567",
                        "badge": "Best pick",
                        "variant": "Standard · Firm",
                        "rating": "4.7 ★ (418)",
                    },
                    {
                        "title": "Dunelm Fogarty Anti-Allergy Firm Pillow",
                        "price": "£18.00",
                        "summary": "Machine washable anti-allergy polyester fill.",
                        "url": "https://www.dunelm.com/product/fogarty-firm-pillow",
                    },
                ],
            }
        )
        self.assertEqual(result["item_count"], 2)
        self.assertEqual(result["instruction"], "Include card_block verbatim in your reply.")
        self.assertEqual(result["unresolved_images"], ["item_2"])
        self.assertNotIn("enrichment", result)

        shelf = _extract_shopping_json(result["card_block"])
        self.assertEqual(shelf["title"], "Firm hypoallergenic pillows under £50")
        self.assertEqual(len(shelf["items"]), 2)
        first, second = shelf["items"]
        self.assertEqual(first["id"], "jl-firm-1")
        self.assertEqual(first["merchant"], "John Lewis")
        self.assertEqual(first["summary"], "Hypoallergenic hollowfibre fill with ```firm``` loft for side sleepers.")
        self.assertEqual(first["image_url"], "https://johnlewis.scene7.com/is/image/JohnLewis/234567")
        self.assertEqual(first["badge"], "Best pick")
        self.assertEqual(first["variant"], "Standard · Firm")
        self.assertEqual(first["rating"], "4.7 ★ (418)")
        self.assertEqual(second["id"], "item_2")
        self.assertEqual(second["merchant"], "dunelm.com")
        self.assertNotIn("image_url", second)

        # Verify MCP stdio dispatch for present_shopping_cards.
        mcp = self.start([sys.executable, "-B", str(HOST / "riptide_ui_mcp.py")])
        self.call(mcp, 1, "initialize", protocolVersion="2025-11-25", capabilities={})
        self.send(mcp, method="notifications/initialized")
        self.send(mcp, id=2, method="tools/call", params={
            "name": PRESENT_SHOPPING_CARDS,
            "arguments": {
                "title": "Coffee",
                "enrich": False,
                "items": [{
                    "title": "AeroPress",
                    "price": "£34.99",
                    "summary": "Compact brewer.",
                    "url": "https://www.amazon.co.uk/dp/B0047BIWSK",
                    "image_url": "https://m.media-amazon.com/images/I/aero.jpg",
                }],
            },
        })
        reply = self.receive(mcp)
        self.assertFalse(reply["result"]["isError"])
        body = json.loads(reply["result"]["content"][0]["text"])
        parsed = _extract_shopping_json(body["card_block"])
        self.assertEqual(parsed["items"][0]["merchant"], "amazon.co.uk")
        self.assertNotIn("unresolved_images", body)

        # Invalid MCP call returns structured error.
        self.send(mcp, id=3, method="tools/call", params={
            "name": PRESENT_SHOPPING_CARDS,
            "arguments": {"items": []},
        })
        err_reply = self.receive(mcp)
        self.assertTrue(err_reply["result"]["isError"])
        self.assertIn("error", json.loads(err_reply["result"]["content"][0]["text"]))

    def test_present_shopping_cards_validation_and_limits(self):
        base_item = {
            "title": "Pillow",
            "price": "£25",
            "summary": "Firm hypoallergenic pillow.",
            "url": "https://www.johnlewis.com/pillow",
        }
        bad_payloads = [
            "not a dict",
            {},
            {"items": []},
            {"items": [dict(base_item, id=f"i{i}") for i in range(21)]},
            {"items": [base_item], "unknown": 1},
            {"items": [base_item], "enrich": "yes"},
            {"items": [base_item], "title": 123},
            {"items": ["not an item"]},
            {"items": [{**base_item, "extra": True}]},
            {"items": [{**base_item, "title": "   "}]},
            {"items": [{**base_item, "price": ""}]},
            {"items": [{**base_item, "summary": ""}]},
            {"items": [{**base_item, "url": "javascript:alert(1)"}]},
            {"items": [{**base_item, "url": "file:///etc/passwd"}]},
            {"items": [{**base_item, "image_url": "http://insecure.example/img.jpg"}]},
            {"items": [{**base_item, "image_url": "javascript:alert(1)"}]},
            {"items": [{**base_item, "id": "bad id!"}]},
            {"items": [{**base_item, "id": "dup"}, {**base_item, "id": "dup"}]},
            {"items": [{**base_item, "badge": 42}]},
        ]
        for payload in bad_payloads:
            with self.assertRaises(ValueError, msg=f"Expected ValueError for {payload!r}"):
                build_shopping_cards_payload(payload)

        # Field truncation mirrors Sources/RiptideCore/ShoppingCards.swift.
        long_res = build_shopping_cards_payload({
            "title": "T" * 200,
            "enrich": False,
            "items": [{
                "title": "A" * 220,
                "price": "£" + ("9" * 60),
                "merchant": "M" * 120,
                "summary": "S" * 350,
                "url": "https://example.com/item",
                "badge": "B" * 80,
                "variant": "V" * 150,
                "rating": "R" * 60,
            }],
        })
        shelf = _extract_shopping_json(long_res["card_block"])
        self.assertEqual(len(shelf["title"]), 120)
        item = shelf["items"][0]
        self.assertEqual(len(item["title"]), 160)
        self.assertEqual(len(item["price"]), 40)
        self.assertEqual(len(item["merchant"]), 80)
        self.assertEqual(len(item["summary"]), 280)
        self.assertEqual(len(item["badge"]), 40)
        self.assertEqual(len(item["variant"]), 100)
        self.assertEqual(len(item["rating"]), 32)

    def test_shopping_html_image_extraction_priority_and_jsonld(self):
        # og:image takes priority and resolves protocol-relative URLs.
        html_og = (
            '<html><head>'
            '<meta property="og:image" content="//cdn.example.com/img/main.jpg">'
            '<meta name="twitter:image" content="https://cdn.example.com/img/tw.jpg">'
            '</head></html>'
        )
        self.assertEqual(
            extract_product_image_from_html(html_og, "https://www.example.com/p/1"),
            "https://cdn.example.com/img/main.jpg",
        )

        # JSON-LD Product.image inside @graph works when og:image is missing or insecure http://.
        html_jsonld = (
            '<html><head>'
            '<meta property="og:image" content="http://insecure.example.com/logo.png">'
            '<script type="application/ld+json">'
            '{"@graph":[{"@type":"Organization","name":"Shop"},'
            '{"@type":["Product"],"image":[{"@type":"ImageObject","url":"/media/pillow.webp"}]}]}'
            '</script>'
            '</head></html>'
        )
        self.assertEqual(
            extract_product_image_from_html(html_jsonld, "https://www.johnlewis.com/p/123"),
            "https://www.johnlewis.com/media/pillow.webp",
        )

        # Falls back to twitter:image when og:image and JSON-LD are absent.
        html_tw = '<html><head><meta name="twitter:image" content="https://cdn.shop.co.uk/pic.png"></head></html>'
        self.assertEqual(
            extract_product_image_from_html(html_tw, "https://shop.co.uk/item"),
            "https://cdn.shop.co.uk/pic.png",
        )

        # Rejects non-https extracted images (iOS parser enforces requireHTTPS=true).
        html_http_only = '<html><head><meta property="og:image" content="http://shop.co.uk/pic.png"></head></html>'
        self.assertIsNone(extract_product_image_from_html(html_http_only, "http://shop.co.uk/item"))

    def test_shopping_ssrf_guardrails_and_redirect_blocking(self):
        for blocked_ip in (
            "127.0.0.1",
            "10.0.0.5",
            "172.16.4.1",
            "192.168.1.20",
            "169.254.169.254",
            "100.64.0.1",
            "0.0.0.0",
            "224.0.0.1",
            "::1",
            "fe80::1",
            "fc00::1",
            "::ffff:127.0.0.1",
            "::ffff:169.254.169.254",
        ):
            self.assertFalse(riptide_ui_mcp._is_public_ip(blocked_ip), f"Should block {blocked_ip}")
        self.assertTrue(riptide_ui_mcp._is_public_ip("93.184.216.34"))
        self.assertTrue(riptide_ui_mcp._is_public_ip("2606:2800:220:1:248:1893:25c8:1946"))

        for blocked_url in (
            "http://localhost/admin",
            "https://foo.localhost/p",
            "http://metadata.google.internal/computeMetadata/v1/",
            "https://printer.local/status",
            "http://127.0.0.1/secret",
            "http://169.254.169.254/latest/meta-data/",
            "https://user:pass@example.com/item",
            "http://93.184.216.34:8787/v1/evaluate",
        ):
            with self.assertRaises(ValueError, msg=f"Should block {blocked_url}"):
                riptide_ui_mcp._resolve_public_target(blocked_url)

        # DNS returning a private IP must be rejected before any socket connects.
        with mock.patch.object(
            socket,
            "getaddrinfo",
            return_value=[(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("10.1.2.3", 443))],
        ):
            with self.assertRaises(ValueError):
                riptide_ui_mcp._resolve_public_target("https://rebind.example.com/product")

        # Redirect from a public host to a loopback IP must abort without connecting to loopback.
        class _FakeResponse:
            def __init__(self, status, headers, body=b""):
                self.status = status
                self._headers = {k.lower(): v for k, v in headers.items()}
                self._body = body
                self._pos = 0

            def getheader(self, name, default=None):
                return self._headers.get(name.lower(), default)

            def read(self, amt=-1):
                if amt is None or amt < 0:
                    chunk = self._body[self._pos:]
                    self._pos = len(self._body)
                    return chunk
                chunk = self._body[self._pos:self._pos + amt]
                self._pos += len(chunk)
                return chunk

        connected_ips = []

        class _FakeHTTPSConn:
            def __init__(self, host, port, *, pinned_ip, timeout, context):
                connected_ips.append((host, pinned_ip))

            def request(self, method, path, headers=None):
                pass

            def getresponse(self):
                return _FakeResponse(302, {"Location": "http://169.254.169.254/latest/meta-data/"})

            def close(self):
                pass

        with (
            mock.patch.object(
                socket,
                "getaddrinfo",
                return_value=[(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 443))],
            ),
            mock.patch.object(riptide_ui_mcp, "_PinnedHTTPSConnection", _FakeHTTPSConn),
        ):
            meta = riptide_ui_mcp._fetch_shopping_metadata("https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc")
        self.assertEqual(connected_ips, [("vertexaisearch.cloud.google.com", "93.184.216.34")])
        self.assertEqual(meta["final_url"], "https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc")
        self.assertIsNone(meta["image_url"])
        self.assertIn("Blocked", meta["error"])

    def test_shopping_enrichment_unwraps_redirects_extracts_gzip_html_and_falls_back_on_403(self):
        class _FakeResponse:
            def __init__(self, status, headers, body=b""):
                self.status = status
                self._headers = {k.lower(): v for k, v in headers.items()}
                self._body = body
                self._pos = 0

            def getheader(self, name, default=None):
                return self._headers.get(name.lower(), default)

            def read(self, amt=-1):
                if amt is None or amt < 0:
                    chunk = self._body[self._pos:]
                    self._pos = len(self._body)
                    return chunk
                chunk = self._body[self._pos:self._pos + amt]
                self._pos += len(chunk)
                return chunk

        gzip_html = gzip.compress(
            b'<html><head><meta property="og:image" content="https://johnlewis.scene7.com/pillow1.jpg"></head></html>'
        )
        responses = {
            "vertexaisearch.cloud.google.com": _FakeResponse(
                302, {"Location": "https://www.johnlewis.com/firm-pillow/p1"},
            ),
            "www.johnlewis.com": _FakeResponse(
                200,
                {"Content-Type": "text/html; charset=utf-8", "Content-Encoding": "gzip"},
                gzip_html,
            ),
            "blocked.retailer.example": _FakeResponse(403, {"Content-Type": "text/html"}, b"Forbidden"),
        }

        class _FakeHTTPSConn:
            def __init__(self, host, port, *, pinned_ip, timeout, context):
                self._host = host

            def request(self, method, path, headers=None):
                pass

            def getresponse(self):
                return responses[self._host]

            def close(self):
                pass

        with (
            mock.patch.object(
                socket,
                "getaddrinfo",
                return_value=[(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 443))],
            ),
            mock.patch.object(riptide_ui_mcp, "_PinnedHTTPSConnection", _FakeHTTPSConn),
        ):
            res = build_shopping_cards_payload({
                "title": "Pillows",
                "items": [
                    {
                        "id": "p1",
                        "title": "Firm Pillow",
                        "price": "£25",
                        "summary": "Firm hypoallergenic pillow.",
                        "url": "https://vertexaisearch.cloud.google.com/grounding-api-redirect/xyz",
                    },
                    {
                        "id": "p2",
                        "title": "Blocked Retailer Pillow",
                        "price": "£30",
                        "summary": "Retailer blocks bots with 403.",
                        "url": "https://blocked.retailer.example/pillow",
                    },
                ],
            })

        shelf = _extract_shopping_json(res["card_block"])
        self.assertEqual(shelf["items"][0]["url"], "https://www.johnlewis.com/firm-pillow/p1")
        self.assertEqual(shelf["items"][0]["merchant"], "johnlewis.com")
        self.assertEqual(shelf["items"][0]["image_url"], "https://johnlewis.scene7.com/pillow1.jpg")
        # Blocked retailer still succeeds gracefully and reports unresolved image.
        self.assertEqual(shelf["items"][1]["url"], "https://blocked.retailer.example/pillow")
        self.assertNotIn("image_url", shelf["items"][1])
        self.assertEqual(res["unresolved_images"], ["p2"])
        self.assertEqual(res["enrichment"]["resolved_urls"], 1)
        self.assertEqual(res["enrichment"]["resolved_images"], 1)
        self.assertEqual(res["enrichment"]["notes"]["p2"], "http_403")

        # Direct product URL with explicit image_url skips network calls completely.
        called = []
        direct = build_shopping_cards_payload(
            {
                "items": [{
                    "title": "Direct Item",
                    "price": "£19",
                    "summary": "Already complete.",
                    "url": "https://www.johnlewis.com/direct",
                    "image_url": "https://johnlewis.scene7.com/direct.jpg",
                }],
            },
            fetcher=lambda *a, **kw: called.append((a, kw)),
        )
        self.assertEqual(called, [])
        self.assertNotIn("enrichment", direct)
        self.assertNotIn("unresolved_images", direct)

    def test_h2_004_present_demo_strict_workspace_confinement_and_case_insensitive_escaping(self):
        from riptide_demo_media import allowed_source_roots, bundle_relative_html_assets, stage_media_file

        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        fake_home = root / "home"
        hermes = fake_home / ".hermes"
        profile_a = hermes / "profiles" / "alpha"
        ws_a = profile_a / "workspace"
        staging_a = profile_a / "demo-staging"
        profile_b = hermes / "profiles" / "beta"
        ws_b = profile_b / "workspace"
        outside_tmp = root / "shared-tmp"
        for d in (ws_a, staging_a, ws_b, outside_tmp):
            d.mkdir(parents=True)

        media_dir = root / "media"
        (ws_a / "ok.html").write_text("<div>ok</div>", encoding="utf-8")
        (staging_a / "staged.html").write_text("<div>staged</div>", encoding="utf-8")
        sibling_secret = profile_b / "signet.token"
        sibling_secret.write_text("asig_sibling_secret", encoding="utf-8")
        root_config = hermes / "config.yaml"
        root_config.write_text("secret: value", encoding="utf-8")
        tmp_secret = outside_tmp / "leak.html"
        tmp_secret.write_text("<div>tmp</div>", encoding="utf-8")

        # 1. Fail closed when workspace is missing
        self.assertEqual(allowed_source_roots(None, home=fake_home), [])
        with self.assertRaises(ValueError):
            stage_media_file(ws_a / "ok.html", kind="html", media_dir=media_dir, workspace=None, home=fake_home)

        # 2. Only active workspace and profile's own demo-staging are admitted
        roots = allowed_source_roots(ws_a, home=fake_home)
        self.assertEqual(roots, [ws_a, staging_a])
        self.assertNotIn(hermes, roots)
        self.assertNotIn(Path("/tmp").resolve(), roots)

        # Valid workspace and profile demo-staging files succeed
        staged_ws = stage_media_file("ok.html", kind="html", media_dir=media_dir, workspace=ws_a, home=fake_home)
        self.assertEqual(staged_ws["mime_type"], "text/html")
        staged_own = stage_media_file(staging_a / "staged.html", kind="html", media_dir=media_dir, workspace=ws_a, home=fake_home)
        self.assertEqual(staged_own["mime_type"], "text/html")

        # Sibling profile, parent ~/.hermes, and /tmp files are rejected
        for forbidden in (sibling_secret, root_config, tmp_secret):
            with self.subTest(forbidden=forbidden):
                with self.assertRaises(ValueError):
                    stage_media_file(forbidden, kind="html", media_dir=media_dir, workspace=ws_a, home=fake_home)

        # Also reject a real file placed in system tempdir outside workspace
        with tempfile.NamedTemporaryFile("w", suffix=".html", delete=False) as tf:
            tf.write("<div>outside</div>")
            sys_tmp_file = Path(tf.name)
        self.addCleanup(sys_tmp_file.unlink, missing_ok=True)
        with self.assertRaises(ValueError):
            stage_media_file(sys_tmp_file, kind="html", media_dir=media_dir, workspace=ws_a, home=fake_home)

        # 3. Case-insensitive </SCRIPT and </STYLE escaping in bundled HTML assets
        bundle_dir = ws_a / "case-demo"
        bundle_dir.mkdir()
        (bundle_dir / "app.js").write_text('const a = "</SCRIPT></ScRiPt></script>";', encoding="utf-8")
        (bundle_dir / "style.css").write_text('/* </STYLE> </StYlE> </style> */ body {}', encoding="utf-8")
        html = (
            '<!doctype html><html><head><link rel="stylesheet" href="style.css"></head>'
            '<body><script src="app.js"></script></body></html>'
        )
        bundled = bundle_relative_html_assets(html, bundle_dir)
        self.assertNotIn("</SCRIPT>", bundled)
        self.assertNotIn("</ScRiPt>", bundled)
        self.assertNotIn("</STYLE>", bundled)
        self.assertNotIn("</StYlE>", bundled)
        self.assertIn(r"<\/SCRIPT>", bundled)
        self.assertIn(r"<\/ScRiPt>", bundled)
        self.assertIn(r"<\/STYLE>", bundled)
        self.assertIn(r"<\/StYlE>", bundled)


if __name__ == "__main__":
    unittest.main()
