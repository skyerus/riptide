import base64
import json
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path

from attention_relay import APNs, CALL_MUTE_SECONDS, AttentionEvent, AttentionState, Relay


DEVICE = "01234567-89ab-4cde-8123-456789abcdef"
OTHER_DEVICE = "01234567-89ab-4cde-8123-456789abcdee"
CALL = "01234567-89ab-4cde-8123-456789abcded"
CLIENT = "c" * 40
PUBLISHER = "p" * 40


class AttentionRelayTests(unittest.TestCase):
    def setUp(self):
        self.now = 1000
        self.sent = []
        self.state = AttentionState(clock=lambda: self.now, send=self.deliver)
        self.state.register({
            "id": DEVICE, "token": "ab" * 32, "environment": "development",
            "policy": {"delivery": "whenAway", "approvals": True, "replies": False},
        })

    def deliver(self, device, event):
        self.sent.append((device["id"], event.chat, event.reason))
        return "sent"

    def event(self, reason="approval", **overrides):
        return {"workspace": "agent", "chat": "main", "eventID": "attempt1", "reason": reason, **overrides}

    def presence(self, active, workspace="agent"):
        self.state.report_presence({"workspace": workspace, "active": active})

    def test_delays_while_active_then_sends_once_when_away(self):
        self.presence(True)
        self.state.publish(self.event())
        self.state.flush()
        self.assertEqual(self.sent, [])
        self.presence(False)
        self.now += 12
        self.state.flush()
        self.state.publish(self.event())
        self.state.flush()
        self.assertEqual(self.sent, [(DEVICE, "main", "approval")])

    def test_stale_presence_and_reply_preferences(self):
        self.presence(True)
        self.state.publish(self.event("reply"))
        self.state.publish(self.event())
        self.now += 46
        self.state.flush()
        self.assertEqual(self.sent, [(DEVICE, "main", "approval")])

    def test_an_approval_resolved_at_the_desktop_is_not_pushed_later(self):
        self.presence(True)
        self.state.publish(self.event())
        self.state.publish(self.event(state="resolved"))
        self.now += 46
        self.state.flush()
        self.assertEqual(self.sent, [])
        self.assertEqual(self.state.entries(), [])

    def test_delayed_resolution_cannot_hide_a_newer_approval_in_the_same_chat(self):
        self.presence(True)
        self.state.publish(self.event(eventID="first"))
        self.state.publish(self.event(eventID="replacement"))
        self.state.publish(self.event(eventID="first", state="resolved"))
        self.assertEqual([row["eventID"] for row in self.state.entries()], ["replacement"])
        self.presence(False)
        self.now += 12
        self.state.flush()
        self.assertEqual(self.sent, [(DEVICE, "main", "approval")])

    def test_reply_delivery_queues_each_final_message_in_the_same_chat(self):
        self.state.devices[DEVICE]["policy"]["replies"] = True
        first = self.event("reply", eventID="first")
        self.state.publish(first)
        self.state.publish(self.event("reply", eventID="second"))
        self.state.publish(first)
        self.state.flush()
        self.assertEqual(self.sent, [(DEVICE, "main", "reply"), (DEVICE, "main", "reply")])

    def test_active_call_drops_only_that_chat_reply_on_that_device(self):
        self.state.devices[DEVICE]["policy"]["replies"] = True
        self.state.register({**self.state.devices[DEVICE], "id": OTHER_DEVICE})
        mute = {"id": DEVICE, "call": CALL, "workspace": "agent", "chat": "main", "active": True}
        self.state.publish(self.event("reply", eventID="queued"))
        self.state.update_call_reply_mute(mute)
        self.state.publish(self.event("reply", eventID="during"))
        self.state.publish(self.event("reply", chat="side"))
        self.state.publish(self.event("reply", workspace="other"))
        self.state.publish(self.event("approval"))
        self.state.update_call_reply_mute({**mute, "active": False})
        self.state.publish(self.event("reply", eventID="after"))
        while self.state.pending:
            self.state.flush()
        self.assertEqual(
            [entry[1:] for entry in self.sent if entry[0] == DEVICE],
            [("side", "reply"), ("main", "reply"), ("main", "approval"), ("main", "reply")],
        )
        self.assertEqual(len([entry for entry in self.sent if entry[0] == OTHER_DEVICE]), 6)
        self.assertIn("after", {entry["eventID"] for entry in self.state.entries()})

    def test_call_mute_survives_registration_and_restart_then_expires_if_phone_disappears(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "devices.json"
            self.state.device_file = path
            registration = self.state.devices[DEVICE]
            registration["policy"]["replies"] = True
            mute = {"id": DEVICE, "call": CALL, "workspace": "agent", "chat": "main", "active": True}
            self.state.update_call_reply_mute(mute)
            self.state.register({**registration, "callReplyMute": None})
            restored = AttentionState(clock=lambda: self.now, send=self.deliver, device_file=path)
            restored.update_call_reply_mute({**mute, "call": OTHER_DEVICE, "active": False})
            restored.publish(self.event("reply", eventID="during"))
            restored.flush()
            self.assertEqual(self.sent, [])
            self.assertIn("during", {entry["eventID"] for entry in restored.entries()})
            self.now += CALL_MUTE_SECONDS - 1
            restored.update_call_reply_mute(mute)
            self.now += 1
            restored.publish(self.event("reply", eventID="renewed"))
            restored.flush()
            self.assertEqual(self.sent, [])
            self.now += CALL_MUTE_SECONDS
            restored.publish(self.event("reply", eventID="after"))
            restored.flush()
            self.assertEqual(self.sent, [(DEVICE, "main", "reply")])

    def test_short_focus_change_does_not_alert_until_desktop_is_actually_away(self):
        self.presence(True)
        self.state.publish(self.event())
        self.now += 5
        self.presence(False)
        self.state.flush()
        self.assertEqual(self.sent, [])
        self.now += 4
        self.presence(True)
        self.state.flush()
        self.assertEqual(self.sent, [])
        self.now += 8
        self.presence(False)
        self.now += 8
        self.state.flush()
        self.assertEqual(self.sent, [(DEVICE, "main", "approval")])

    def test_active_work_desktop_does_not_mute_another_workspace(self):
        self.presence(True, "work-codex")
        self.presence(False, "home-codex")
        self.state.publish(self.event(workspace="work-codex", chat="at-work"))
        self.state.publish(self.event(workspace="home-codex", chat="at-home"))
        self.state.publish(self.event(workspace="hermes", chat="on-server"))
        self.state.flush()
        self.assertEqual(self.sent, [(DEVICE, "at-home", "approval"), (DEVICE, "on-server", "approval")])
        self.presence(False, "work-codex")
        self.now += 12
        self.state.flush()
        self.assertEqual(self.sent[-1], (DEVICE, "at-work", "approval"))

    def test_resolution_received_before_an_activation_prevents_a_stale_alert(self):
        self.state.publish(self.event(state="resolved"))
        self.state.publish(self.event())
        self.state.flush()
        self.assertEqual(self.sent, [])
        self.assertEqual(self.state.entries(), [])

    def test_registration_is_private_and_can_be_revoked(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "devices.json"
            self.state.device_file = path
            self.state.persist()
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            restored = AttentionState(clock=lambda: self.now, send=self.deliver, device_file=path)
            restored.remove(DEVICE)
            self.assertEqual(json.loads(path.read_text()), {})

    def test_read_and_publish_credentials_cannot_impersonate_each_other(self):
        with Relay(0, self.state, CLIENT, PUBLISHER) as server:
            thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
            thread.start()
            base = f"http://127.0.0.1:{server.server_port}"
            try:
                def send(path, bearer, body=None):
                    headers = {"Authorization": f"Bearer {bearer}"}
                    data = None if body is None else json.dumps(body).encode()
                    with urllib.request.urlopen(urllib.request.Request(base + path, data, headers), timeout=3) as response:
                        return json.load(response)
                with self.assertRaises(urllib.error.HTTPError) as denied:
                    send("/v1/presence", CLIENT, {"active": True})
                self.assertEqual(denied.exception.code, 401)
                self.assertTrue(send("/v1/presence", PUBLISHER, {"active": True, "workspace": "work-codex"})["ok"])
                self.assertTrue(send("/v1/presence", CLIENT)["active"])
                self.assertTrue(send("/v1/presence?workspace=work-codex", CLIENT)["active"])
                self.assertIsNone(send("/v1/presence?workspace=hermes", CLIENT))
                with self.assertRaises(urllib.error.HTTPError) as malformed:
                    send("/v1/presence?workspace=one&workspace=two", CLIENT)
                self.assertEqual(malformed.exception.code, 400)
                with self.assertRaises(urllib.error.HTTPError) as denied:
                    send("/v1/presence", PUBLISHER)
                self.assertEqual(denied.exception.code, 401)
                mute = {"id": DEVICE, "call": CALL, "workspace": "agent", "chat": "main", "active": True}
                with self.assertRaises(urllib.error.HTTPError) as denied:
                    send("/v1/call-reply-mute", PUBLISHER, mute)
                self.assertEqual(denied.exception.code, 401)
                self.assertTrue(send("/v1/call-reply-mute", CLIENT, mute)["ok"])
                self.assertEqual(self.state.devices[DEVICE]["callReplyMute"]["call"], CALL)
            finally:
                server.shutdown()
                thread.join(timeout=2.0)

    def test_apns_signs_the_request_and_only_previews_reply_events(self):
        try:
            import httpx
            from cryptography.hazmat.primitives import hashes, serialization
            from cryptography.hazmat.primitives.asymmetric import ec
            from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
        except ImportError:
            self.skipTest("Install the optional attention requirements to exercise APNs signing.")
        key = ec.generate_private_key(ec.SECP256R1())
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "example.p8"
            path.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                               serialization.NoEncryption()))
            path.chmod(0o600)
            sender = APNs(team="EXAMPLE001", key_id="EXAMPLE002", topic="app.riptide.client", key_file=path)
        sender.client.close()

        preloading = False

        def inspect(request):
            self.assertEqual(request.url.host, "api.sandbox.push.apple.com")
            self.assertEqual(request.headers["apns-topic"], "app.riptide.client")
            self.assertEqual(request.headers["apns-push-type"], "alert")
            self.assertEqual(request.headers["apns-priority"], "10")
            self.assertGreaterEqual(int(request.headers["apns-expiration"]), int(__import__("time").time()) + 80000)
            self.assertEqual(len(request.headers["apns-collapse-id"]), 64)
            headers, claims, encoded = request.headers["authorization"].removeprefix("Bearer ").split(".")
            raw = base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4))
            signature = encode_dss_signature(int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big"))
            key.public_key().verify(signature, f"{headers}.{claims}".encode(), ec.ECDSA(hashes.SHA256()))
            payload = json.loads(request.content)
            expected_payload = {
                "aps": {"alert": {"title": "Riptide", "body": expected}, "sound": "default"},
                "workspace": "agent", "chat": "main",
            }
            if preloading:
                expected_payload["aps"]["mutable-content"] = 1
                expected_payload["replyEventID"] = event.event_id
            self.assertEqual(payload, expected_payload)
            return httpx.Response(200)

        with httpx.Client(transport=httpx.MockTransport(inspect)) as client:
            sender.client = client
            for reason, preview, expected in (
                ("approval", "A private command", "Approval needed"),
                ("input", "A private question", "Waiting for your input"),
                ("reply", None, "Reply ready"),
                ("reply", " \r\n\t ", "Reply ready"),
                ("reply", "\n  Your update is ready.  \r\nThe rest of the reply.", "Your update is ready."),
                ("reply", "### 1. Cron Signet permissions — **No mandates needed for my crons**\nDetails", "1. Cron Signet permissions — No mandates needed for my crons"),
                ("reply", "🙂" * 200 + "\nNext line.", "🙂" * 179 + "…"),
            ):
                with self.subTest(reason=reason, expected=expected):
                    body = self.event(reason) if preview is None else self.event(reason, preview=preview)
                    self.assertEqual(sender.send(self.state.devices[DEVICE], AttentionEvent.parse(body)), "sent")
            device = {**self.state.devices[DEVICE], "replyPreload": True}
            expected = "The report is ready."
            event = AttentionEvent.parse(self.event("reply", preview=expected) | {"replyRow": 23})
            preloading = True
            self.assertEqual(sender.send(device, event), "sent")

    def test_live_activity_registration_and_payload_fitting(self):
        from attention_relay import build_live_activity_aggregate, fit_live_activity_payload

        live_token = "ab" * 32
        self.state.register({
            "id": DEVICE,
            "token": "ab" * 32,
            "environment": "development",
            "policy": {"delivery": "always", "approvals": True, "replies": True, "liveActivities": True},
            "liveActivityToken": live_token,
        })
        self.assertEqual(self.state.devices[DEVICE]["liveActivityToken"], live_token)

        delivered = []
        self.state.send_live_activity = lambda device, event_kind, aggregate: (
            delivered.append((device["liveActivityToken"], event_kind, aggregate)) or "sent"
        )
        self.state.push_live_activity("agent", [
            {"chat": "c1", "projectTitle": "Hermes", "threadTitle": "Run build", "phase": "running", "updatedAt": self.now},
            {"chat": "c2", "projectTitle": "Hermes", "threadTitle": "Approve deploy", "phase": "waiting_for_approval", "updatedAt": self.now},
        ])
        self.assertEqual(len(delivered), 1)
        token, kind, aggregate = delivered[0]
        self.assertEqual(token, live_token)
        self.assertEqual(kind, "update")
        self.assertEqual(aggregate["activeCount"], 2)
        self.assertEqual(aggregate["activities"][0]["phase"], "waiting_for_approval")
        self.assertEqual(aggregate["activities"][0]["status"], "Approval")

        # Terminal transition sends end and clears the consumed activity push token.
        self.state.push_live_activity("agent", [
            {"chat": "c1", "projectTitle": "Hermes", "threadTitle": "Run build", "phase": "completed", "updatedAt": self.now},
        ])
        self.assertEqual(delivered[-1][1], "end")
        self.assertEqual(delivered[-1][2]["activeCount"], 0)
        self.assertIsNone(self.state.devices[DEVICE]["liveActivityToken"])

        # Oversized payloads fit within APNs' 4 KB Live Activity limit.
        huge = build_live_activity_aggregate("agent", [
            {"chat": f"chat-{i}", "projectTitle": "P" * 200, "threadTitle": "🚀" * 200, "phase": "running", "updatedAt": self.now}
            for i in range(5)
        ], self.now)
        fitted = fit_live_activity_payload("update", huge, self.now)
        encoded = json.dumps(fitted, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        self.assertLessEqual(len(encoded), 4096)
        self.assertEqual(fitted["aps"]["event"], "update")
        self.assertEqual(fitted["aps"]["content-state"]["name"], "AgentActivity")

    def test_reply_preview_renders_markdown_cards_and_cron_headers_to_plain_text(self):
        from attention_relay import reply_preview

        cases = [
            (
                "### 1. Cron Signet permissions — **No mandates needed for my crons**\n\nMore details.",
                "1. Cron Signet permissions — No mandates needed for my crons",
            ),
            (
                "### Heading with closing hashes ###",
                "Heading with closing hashes",
            ),
            (
                "Updated *Host* and _RiptideCore_ with ***all checks*** and ~~old code~~",
                "Updated Host and RiptideCore with all checks and old code",
            ),
            (
                "Keep `signet_cron_mandate`, `**literal**`, snake_case_name, Array<String>, and 2 * 3 = 6 intact",
                "Keep signet_cron_mandate, **literal**, snake_case_name, Array<String>, and 2 * 3 = 6 intact",
            ),
            (
                'See [**Swift Docs**](https://en.wikipedia.org/wiki/Swift_(programming_language) "Swift") and ![Badge](https://example.com/a.png)',
                "See Swift Docs and Badge",
            ),
            (
                "[![Build](https://img.example/b.svg)](https://example.com) <https://riptide.app> <mailto:ops@riptide.app>",
                "Build https://riptide.app ops@riptide.app",
            ),
            (
                r"1\. Escaped \*stars\* &amp; <strong>HTML</strong><br/>tags",
                "1. Escaped *stars* & HTML tags",
            ),
            (
                "<!-- hidden\ncomment -->\n---\n![](https://example.com/hero.png)\n> - [x] **Deploy finished**\nSecond line",
                "✓ Deploy finished",
            ),
            (
                "| Check | Result |\n| --- | :---: |\n| Build | Pass |",
                "Check · Result",
            ),
            (
                "| --- | --- |\n| Build | **Pass** |",
                "Build · Pass",
            ),
            (
                '```shopping\n{"title": "Desk Lamps", "items": []}\n```\n\nHere are the **top picks** for your desk.',
                "Here are the top picks for your desk.",
            ),
            (
                '```shopping\n{"title": "Desk Lamps", "items": []}\n```',
                "Desk Lamps",
            ),
            (
                "```bash\n# keep bash comment intact\ngit status\n```",
                "# keep bash comment intact",
            ),
            (
                '[cronjob "Morning Brief" output]\n# Cron Job: Morning Brief\n**Job ID:** job-123\n---\n### **3 items** ready for review\nMore details.',
                "Morning Brief: 3 items ready for review",
            ),
            (
                "### 1. Cron Signet permissions — **No mandates needed for my…",
                "1. Cron Signet permissions — No mandates needed for my…",
            ),
            (
                "![](https://example.com/photo.png)",
                "Sent an image",
            ),
            (
                '```action-card\n{\n  "card_id": "card_1",\n  "badge": "£7,146.67",\n\nNothing has been sent yet.\n\n```action-card\n{"card_id": "card_1", "title": "Review Invoice 006"}\n```',
                "Nothing has been sent yet.",
            ),
            (
                '```action-card\n{\n  "card_id": "card_1",\n```action-card\n{"card_id": "card_1", "title": "Review Invoice 006"}\n```',
                "Review Invoice 006",
            ),
        ]
        for raw, expected in cases:
            with self.subTest(raw=raw):
                self.assertEqual(reply_preview(raw), expected)

    def test_transient_apns_failures_retry_across_extended_window(self):
        attempts = []

        def flaky_send(_device, event):
            attempts.append(event.event_id)
            return "retry" if len(attempts) <= 5 else "sent"

        self.state.send = flaky_send
        self.state.devices[DEVICE]["policy"]["delivery"] = "always"
        self.state.devices[DEVICE]["policy"]["replies"] = True
        self.state.publish(self.event("reply", eventID="flaky-1", preview="Done"))
        for _ in range(6):
            self.state.flush()
            self.now += 100
        self.assertEqual(len(attempts), 6)
        self.assertEqual(self.state.pending, {})

    def test_h1_004_blocking_apns_send_does_not_hold_state_lock_or_stall_http(self):
        in_send = threading.Event()
        release_send = threading.Event()
        delivered = []

        def blocking_send(device, event):
            in_send.set()
            release_send.wait(timeout=5.0)
            delivered.append((device["id"], event.event_id))
            return "sent"

        self.state.send = blocking_send
        self.state.devices[DEVICE]["policy"]["delivery"] = "always"
        self.state.devices[DEVICE]["policy"]["replies"] = True
        self.state.publish(self.event("reply", eventID="slow-apns", preview="Ready"))

        with Relay(0, self.state, CLIENT, PUBLISHER) as server:
            thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
            thread.start()
            base = f"http://127.0.0.1:{server.server_port}"
            try:
                self.assertTrue(in_send.wait(timeout=2.0), "Background flush did not enter blocking APNs send")
                # While APNs HTTP/2 call is blocked, HTTP handlers must acquire state_lock immediately.
                req = urllib.request.Request(
                    base + "/v1/presence",
                    data=json.dumps({"workspace": "agent", "active": True}).encode(),
                    headers={"Authorization": f"Bearer {PUBLISHER}"},
                )
                with urllib.request.urlopen(req, timeout=1.0) as resp:
                    self.assertEqual(json.load(resp), {"ok": True})
                get_req = urllib.request.Request(
                    base + "/v1/presence?workspace=agent",
                    headers={"Authorization": f"Bearer {CLIENT}"},
                )
                with urllib.request.urlopen(get_req, timeout=1.0) as resp:
                    self.assertTrue(json.load(resp)["active"])
            finally:
                release_send.set()
                server.shutdown()
                thread.join(timeout=2.0)

        self.assertEqual(delivered, [(DEVICE, "slow-apns")])
        self.assertEqual(self.state.pending, {})
