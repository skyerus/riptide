import asyncio
from contextlib import asynccontextmanager
import json
import os
from pathlib import Path
import runpy
import shlex
import sqlite3
import subprocess
import sys
import tempfile
import unittest

from attention_relay import AttentionState
from hermes_attention import HermesAttention, HermesAttentionRouter, REPLY_LIFETIME, attention, configure_reply_key
from hermes_reply_feed import HermesReplyFeed, RESULT_PREFIX


class Gateway:
    def __init__(self, cwd="/paired"):
        self.events = asyncio.Queue()
        self.calls = []
        self.cwd = cwd

    async def rpc(self, method, *, session_id, **params):
        self.calls.append((method, session_id, params))
        if method == "session.transcript":
            return {"rows": [
                {"row_id": 20, "role": "assistant", "text": "An older reply."},
                {"row_id": 23, "role": "assistant", "text": "\nThe streamed reply.\nSecond line."},
                {"row_id": 25, "role": "user", "text": "A later prompt."},
            ]}
        return {"cwd": self.cwd, "replay_epoch": "current", "last_sequence": 4}

    async def publish(self, kind, payload, *, seq=5, session="canonical"):
        await self.events.put({"params": {"type": kind, "payload": payload, "session_id": session,
                                         "replay_epoch": "current", "seq": seq}})
        await asyncio.sleep(0)


class HermesAttentionTests(unittest.IsolatedAsyncioTestCase):
    def test_reply_key_replaces_only_its_restricted_route(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        keys = root / "authorized_keys"
        retained = b"# keep other authorized keys\n"
        keys.write_bytes(retained)
        identity = root / "key"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(identity)], check=True)
        key = " ".join((root / "key.pub").read_text().split()[:2])
        scope = {"profile": "accountant", "workspace": str(root)}
        device = "00000000-0000-0000-0000-000000000005"
        for _ in range(2):
            configure_reply_key(keys, root / "attention.sock", scope, device, key)
        self.assertEqual(keys.read_bytes().count(key.encode()), 1)
        self.assertIn(b'restrict,command="', keys.read_bytes())
        self.assertIn(b"--notification-device", keys.read_bytes())
        self.assertNotIn(b"--pairing-config", keys.read_bytes())
        configure_reply_key(keys, root / "attention.sock", scope, device, None)
        self.assertEqual(keys.read_bytes(), retained)

    async def test_only_the_registered_reply_device_can_fetch_the_exact_full_message(self):
        gateway = Gateway()
        full_text = "The release is ready.\n" + "Details below. " * 900
        rpc = gateway.rpc

        async def long_reply(method, **params):
            result = await rpc(method, **params)
            if method == "session.transcript":
                result["rows"][1]["text"] = full_text
            return result

        gateway.rpc = long_reply
        now = 1234

        @asynccontextmanager
        async def connect():
            yield gateway

        state = AttentionState(send=lambda *_: "sent", clock=lambda: now)
        relay = HermesAttention(state, connect, lambda _: "canonical", "/paired")
        device = "00000000-0000-0000-0000-000000000005"
        registration = {"id": device, "workspace": device, "environment": "production", "token": "a" * 64,
                        "policy": {"delivery": "always", "approvals": True, "replies": True}, "replyPreload": True}
        state.register(registration)
        await relay.publish("editor", {"session_id": "canonical", "type": "message.complete", "payload": {
            "status": "complete", "admission_id": "notice", "persisted_turn": {"final_assistant_row_id": 23},
        }}, gateway)
        request = {"operation": "reply", "device": device, "chat": "editor", "eventID": "notice"}
        self.assertEqual(await relay.request(request), {"text": full_text})
        self.assertFalse(await relay.request({**request, "eventID": "older"}))
        self.assertFalse(await relay.request({**request, "chat": "different"}))
        self.assertFalse(await relay.request({**request, "device": "00000000-0000-0000-0000-000000000006"}))
        gateway.cwd = "/moved"
        self.assertFalse(await relay.request(request))
        gateway.cwd = "/paired"
        now += REPLY_LIFETIME + 1
        self.assertFalse(await relay.request(request))
        now -= REPLY_LIFETIME + 1
        state.register({**registration, "token": None})
        self.assertFalse(await relay.request(request))

    async def test_watch_survives_its_caller_and_routes_only_current_events(self):
        gateway = Gateway()

        @asynccontextmanager
        async def connect():
            yield gateway

        sent = []
        state = AttentionState(send=lambda device, event: sent.append((device["workspace"], event)) or "sent")
        relay = HermesAttention(state, connect, lambda _: "canonical", "/paired")
        self.assertFalse(await relay.request({"operation": "watch", "chat": "editor"}))
        policy = {"delivery": "always", "approvals": True, "replies": True}
        self.assertTrue(await relay.request({"operation": "register", "body": {
            "id": "00000000-0000-0000-0000-000000000001", "workspace": "phone-workspace", "token": "a" * 64,
            "environment": "production", "policy": policy,
        }}))
        watch = {"operation": "watch", "chat": "editor"}
        self.assertTrue(await relay.request(watch))
        self.assertTrue(await relay.request(watch))
        self.assertEqual(gateway.calls, [("session.info", "canonical", {}),
                                         ("session.resume", "canonical", {"omit_messages": True})])
        await gateway.publish("message.complete", {"status": "complete", "admission_id": "old"}, seq=4)
        await gateway.publish("message.complete", {"status": "complete", "admission_id": "other"}, session="other")
        await gateway.publish("approval.request", {"prompt_id": "request-1", "command": "private"}, seq=6)
        await gateway.publish("approval.settled", {"prompt_id": "request-1"}, seq=7)
        await gateway.publish("message.complete", {"status": "error", "admission_id": "failed"}, seq=8)
        await gateway.publish("message.complete", {
            "status": "complete", "admission_id": "reply-1", "text": "\nThe report is ready.\nThe rest of the reply.",
        }, seq=9)
        await gateway.publish("clarify.request", {"prompt_id": "input-2", "question": "private"}, seq=10)
        state.flush()
        await gateway.publish("message.complete", {
            "status": "complete", "admission_id": "blank", "text": " \n\t",
        }, seq=11)
        await gateway.publish("message.complete", {
            "status": "complete", "admission_id": "replayed", "text": "A replayed reply",
        }, seq=9)
        await gateway.publish("message.complete", {
            "status": "complete", "admission_id": "missing-row", "persisted_turn": {"final_assistant_row_id": 22},
        }, seq=12)
        state.flush()
        await gateway.publish("message.complete", {
            "status": "complete", "admission_id": "streamed", "persisted_turn": {"final_assistant_row_id": 23},
        }, seq=13)
        state.publish({"workspace": "unpaired", "chat": "editor", "reason": "input", "eventID": "other"})
        state.flush()
        self.assertEqual(gateway.calls[2:], [
            ("session.transcript", "canonical", {"order": "latest", "limit": 20, "inline_images": False}),
        ] * 2)
        self.assertEqual([(workspace, item.chat, item.reason, item.event_id) for workspace, item in sent],
                         [("phone-workspace", "editor", "reply", "reply-1"),
                          ("phone-workspace", "editor", "input", "input-2"),
                          ("phone-workspace", "editor", "reply", "streamed")])
        self.assertEqual([item.preview for _, item in sent], ["The report is ready.", None, "The streamed reply."])
        self.assertTrue(all("preview" not in row for row in state.entries()))
        _, task = relay.watches["editor"]
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)

    async def test_other_directory_never_subscribes(self):
        gateway = Gateway()

        @asynccontextmanager
        async def connect():
            yield gateway

        state = AttentionState(send=lambda *_: "sent")
        state.devices["test"] = {"workspace": "test"}
        relay = HermesAttention(state, connect, lambda chat: chat, "/different")
        self.assertFalse(await relay.request({"operation": "watch", "chat": "editor"}))
        self.assertEqual(gateway.calls, [("session.info", "editor", {})])

    def test_input_notifications_match_the_same_pending_request(self):
        payload = {"prompt_id": "input-1"}
        self.assertEqual(attention({"type": "clarify.request", "payload": payload}), ("input", "input-1", "active", None))
        self.assertEqual(attention({"type": "clarify.settled", "payload": payload}), ("input", "input-1", "resolved", None))

    async def test_router_isolates_registered_devices_and_cursors_by_profile_and_workspace(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        state = root / "state"
        state.mkdir()
        first_home, second_home = (root / "profiles" / name for name in ("first", "second"))
        first_home.mkdir(parents=True)
        second_home.mkdir()
        shared_workspace = str(root)
        other_workspace = str(state)
        gateways = {home: Gateway(shared_workspace) for home in (root, first_home, second_home)}

        @asynccontextmanager
        async def connect(home):
            yield gateways[home]

        sent = []
        def send(device, event):
            sent.append((device["workspace"], event.preview))
            return "sent"

        def scoped(profile, workspace, **request):
            return {**request, "scope": {"profile": profile, "workspace": workspace}}

        def registration(index):
            return {"operation": "register", "body": {
                "id": f"00000000-0000-0000-0000-{index:012}",
                "workspace": f"phone-{index}", "token": "a" * 64, "environment": "production",
                "policy": {"delivery": "always", "approvals": True, "replies": True},
            }}

        def make_router():
            return HermesAttentionRouter(state, root, shared_workspace, connect, lambda home, chat: chat, send)

        router = make_router()
        self.assertTrue(await router.request(registration(1)))
        self.assertTrue(await router.request(scoped("first", shared_workspace, **registration(2))))
        self.assertTrue(await router.request(scoped("second", shared_workspace, **registration(3))))
        self.assertTrue(await router.request(scoped("second", other_workspace, **registration(4))))
        with self.assertRaises(ValueError):
            await router.request(scoped("../first", shared_workspace, operation="health"))
        self.assertTrue((state / "devices.json").exists())

        router = make_router()  # All registrations survive a relay restart.
        watch = {"operation": "watch", "chat": "canonical"}
        self.assertTrue(await router.request(watch))
        self.assertTrue(await router.request(scoped("first", shared_workspace, **watch)))
        self.assertTrue(await router.request(scoped("second", shared_workspace, **watch)))
        self.assertFalse(await router.request(scoped("second", other_workspace, **watch)))
        for home, gateway in gateways.items():
            await gateway.publish("message.complete", {"status": "complete", "admission_id": "same-id",
                                                       "text": home.name})
        for relay in router.relays.values():
            await relay.flush()
        self.assertEqual(sent, [("phone-1", root.name), ("phone-2", "first"), ("phone-3", "second")])
        tasks = [task for relay in router.relays.values() for _, task in relay.watches.values()]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)

    async def test_saved_replies_alert_without_an_app_watch_and_survive_restarting_the_relay(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        state_path = root / "relay"
        state_path.mkdir()
        home = root / "profiles" / "accountant"
        home.mkdir(parents=True)
        other = root / "other"
        other.mkdir()
        scope = {"profile": "accountant", "workspace": str(root)}
        socket = state_path / "attention.sock"
        keys = root / "authorized_keys"
        command = shlex.join(["/usr/bin/python3", "/release/ssh_acp.py", "--workspace", str(root),
                             "--attention-socket", str(socket), "--attention-profile", "accountant", "--",
                             "/opt/hermes", "-p", "accountant", "acp"])
        pairing = f'restrict,command="{command}" ssh-ed25519 AAAfixture phone\n'
        keys.write_text(pairing)
        sent = []

        def send(device, event):
            sent.append((device["workspace"], event.chat, event.event_id, event.preview))
            return "sent"

        def make_router():
            return HermesAttentionRouter(state_path, root, str(root), None,
                                         lambda _, session: "main" if session == "bot" else session,
                                         send, reply_feed=HermesReplyFeed)

        db = sqlite3.connect(home / "state.db")
        self.addCleanup(db.close)
        db.executescript("""
            CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, source TEXT, model_config TEXT);
            CREATE TABLE session_admissions (seq INTEGER PRIMARY KEY AUTOINCREMENT, admission_id TEXT UNIQUE,
                target_session_id TEXT, status TEXT, outcome TEXT, payload_json TEXT);
            CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT);
        """)
        db.executemany("INSERT INTO sessions VALUES (?, ?, ?, ?)", [
            ("bot", str(root), "local", None),
            ("side", None, "acp", json.dumps({"cwd": str(root)})),
            ("other-workspace", str(other), "local", None),
            ("external-chat", str(root), "discord", None),
        ])

        def admit(event_id, chat="bot", payload=None):
            db.execute("INSERT INTO session_admissions VALUES (NULL, ?, ?, 'started', NULL, ?)",
                       (event_id, chat, json.dumps(payload or {})))
            db.commit()

        def settle(event_id, text, outcome="completed"):
            db.execute("UPDATE session_admissions SET status='terminal', outcome=? WHERE admission_id=?",
                       (outcome, event_id))
            db.execute("INSERT INTO state_meta VALUES (?, ?)",
                       (RESULT_PREFIX + event_id, json.dumps({"result": {"final_response": text}})))
            db.commit()

        admit("historical")
        settle("historical", "Already in the transcript.")
        admit("slow")
        router = make_router()
        device = "00000000-0000-0000-0000-000000000005"
        registration = {"id": device, "workspace": device, "environment": "production", "token": "a" * 64,
                        "policy": {"delivery": "always", "approvals": True, "replies": True}}
        self.assertTrue(await router.request({"operation": "register", "scope": scope, "body": registration}))
        await router.scan_replies(keys, socket)

        admit("cron")
        settle("cron", "The scheduled check finished.\nFull private response.")
        admit("another")
        settle("another", "Another result in the same chat.")
        admit("failed")
        settle("failed", "An error", "failed")
        admit("empty")
        settle("empty", "  ")
        admit("diagnostic", payload={"local_automation_v1": {"notification_category": "diagnostic"}})
        settle("diagnostic", "Muted background diagnostics")
        admit("wrong-directory", chat="other-workspace")
        settle("wrong-directory", "Private to the other workspace.")
        admit("wrong-channel", chat="external-chat")
        settle("wrong-channel", "Private to another channel.")

        async def deliver(router):
            await router.scan_replies(keys, socket)
            for relay in router.relays.values():
                await relay.flush()
            await router.scan_replies(keys, socket)

        await router.scan_replies(keys, socket)
        router = make_router()  # A restart after queuing but before delivery must catch up.
        await deliver(router)
        self.assertEqual(sent, [(device, "main", "cron", "The scheduled check finished."),
                                (device, "main", "another", "Another result in the same chat.")])

        router = make_router()  # Device and cursor reload without any registration or watch request.
        settle("slow", "The earlier admission finally settled.")
        admit("side-reply", chat="side")
        settle("side-reply", "Side chat reply.")
        await deliver(router)
        self.assertEqual(sent[2:], [(device, "main", "slow", "The earlier admission finally settled."),
                                    (device, "side", "side-reply", "Side chat reply.")])

        keys.write_text("")
        admit("revoked")
        settle("revoked", "This pairing no longer has access.")
        await deliver(router)
        self.assertEqual(len(sent), 4)

    async def test_ssh_registration_and_new_turn_use_the_same_host_selected_scope(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory(dir="/tmp")))
        socket = root / "relay.sock"
        scope = {"profile": "fixture", "workspace": str(root)}
        requests = []

        async def record(reader, writer):
            requests.append(json.loads(await reader.readline()))
            writer.write(b'{"ok":true}\n')
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        agent = ("import json, sys\nfor line in sys.stdin:\n"
                 "    print(json.dumps({'id': json.loads(line)['id'], 'result': {}}), flush=True)")
        wrapper = Path(__file__).with_name("ssh_acp.py")
        keys = root / ".ssh" / "authorized_keys"
        keys.parent.mkdir()
        keys.touch()
        identity = root / "reply-key"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(identity)], check=True)
        public_key = " ".join(identity.with_suffix(".pub").read_text().split()[:2])
        server = await asyncio.start_unix_server(record, path=socket)
        async with server:
            async def launch(route):
                return await asyncio.create_subprocess_exec(
                    sys.executable, str(wrapper), "--workspace", str(root), "--attention-socket", str(socket),
                    "--attention-profile", "fixture", "--", sys.executable, "-c", agent,
                    env={**os.environ, "SSH_ORIGINAL_COMMAND": route, "HOME": str(root)},
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                )

            registration = {"operation": "register", "body": {}}
            ssh = await launch("riptide-attention")
            response, _ = await asyncio.wait_for(ssh.communicate(json.dumps(registration).encode() + b"\n"), 5)
            self.assertEqual(json.loads(response), {"ok": True})
            ssh = await launch("riptide-attention")
            forged = {**registration, "scope": {**scope, "profile": "another"}}
            response, _ = await asyncio.wait_for(ssh.communicate(json.dumps(forged).encode() + b"\n"), 5)
            self.assertEqual(json.loads(response), {"ok": False})

            device = "00000000-0000-0000-0000-000000000005"
            body = {"id": device, "workspace": device, "token": "a" * 64, "environment": "development",
                    "policy": {"delivery": "always", "replies": True, "approvals": True}}
            preload = {"operation": "register", "body": {**body, "supportsReplyPreload": True,
                                                         "replyPreloadKey": public_key}}
            ssh = await launch("riptide-attention")
            response, _ = await asyncio.wait_for(ssh.communicate(json.dumps(preload).encode() + b"\n"), 5)
            self.assertEqual(json.loads(response), {"ok": True})
            self.assertIn(public_key, keys.read_text())

            call_mute = {"operation": "call-reply-mute", "body": {
                "id": device, "workspace": device, "chat": "test", "active": True,
                "call": "00000000-0000-0000-0000-000000000006",
            }}
            ssh = await launch("riptide-attention")
            response, _ = await asyncio.wait_for(ssh.communicate(json.dumps(call_mute).encode() + b"\n"), 5)
            self.assertEqual(json.loads(response), {"ok": True})
            self.assertIn(public_key, keys.read_text())

            ssh = await launch("riptide-acp")
            try:
                for index, (method, params) in enumerate((
                    ("session/load", {"sessionId": "test", "cwd": str(root), "mcpServers": []}),
                    ("session/prompt", {"sessionId": "test", "prompt": [{"type": "text", "text": "Fixture"}]}),
                )):
                    request = {"jsonrpc": "2.0", "id": index, "method": method, "params": params}
                    ssh.stdin.write(json.dumps(request).encode() + b"\n")
                    await ssh.stdin.drain()
                    result = json.loads(await asyncio.wait_for(ssh.stdout.readline(), 5))
                    self.assertEqual(result["id"], index)
            finally:
                ssh.stdin.close()
                await asyncio.wait_for(ssh.wait(), 5)
        self.assertEqual(requests, [{**registration, "scope": scope},
                                    {"operation": "register", "scope": scope, "body": {**body, "replyPreload": True}},
                                    {**call_mute, "scope": scope},
                                    {"operation": "watch", "scope": scope, "chat": "test"}])

    def test_rollout_rewrites_only_restricted_hermes_keys_and_can_be_repeated(self):
        deployment = Path(__file__).parent / "deploy" / "enable-hermes-attention.py"
        key_edits = runpy.run_path(str(deployment))["key_edits"]
        hermes = Path("/opt/bin/hermes")
        wrapper = Path("/opt/release/Host/ssh_acp.py")
        socket = Path("/run/push.sock")
        prefix = ["/usr/bin/python3", "/older/Host/ssh_acp.py", "--workspace", "/work space"]

        def key(index, command):
            return f'restrict,command="{shlex.join(command)}" ssh-ed25519 AAA{index} agent-{index}\n'

        default = key(1, [*prefix, "--attention-socket", str(socket), "--", str(hermes), "acp"])
        named = key(2, [*prefix, "--", str(hermes), "--profile", "accountant", "acp"])
        unrelated = key(3, [*prefix, "--", "/opt/bin/other-acp"])
        updated, count, scopes = key_edits(default + named + unrelated, hermes, wrapper, socket)
        self.assertEqual(count, 2)
        self.assertEqual(scopes, {("default", "/work space"), ("accountant", "/work space")})
        self.assertEqual(updated.count(str(wrapper)), 2)
        self.assertIn("--attention-profile accountant --", updated)
        self.assertTrue(updated.endswith(unrelated))
        self.assertEqual(key_edits(updated, hermes, wrapper, socket)[0], updated)

    async def test_cron_completion_notes_deliver_push_and_reply_preload(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory(dir="/tmp")))
        home = root / "profile"
        home.mkdir()
        workspace = root / "workspace"
        workspace.mkdir()
        (root / "state").mkdir()
        db = sqlite3.connect(home / "state.db")
        self.addCleanup(db.close)
        db.executescript("""
            CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT, cwd TEXT, model_config TEXT);
            CREATE TABLE session_admissions (
                seq INTEGER PRIMARY KEY AUTOINCREMENT, admission_id TEXT, target_session_id TEXT,
                status TEXT, outcome TEXT, payload_json TEXT);
            CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE messages (
                id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT,
                display_kind TEXT, display_metadata TEXT);
        """)
        db.execute("INSERT INTO sessions VALUES ('bot', 'local', ?, '{}')", (str(workspace),))
        db.commit()

        feed = HermesReplyFeed(home, str(workspace), root / "state", lambda sid: "main" if sid == "bot" else sid)
        cp, initial = feed.read()
        self.assertEqual(initial, [])
        feed.save(cp)

        cron_identity = json.dumps(["cron", "agent:sable-socials:local:dm:bot", "hash1"])
        delegation_identity = json.dumps(["async_delegation", "agent:sable-socials:local:dm:bot", "hash2"])

        def insert_note(aid, identity, text, category=None, row_id=None):
            auto = {"identity": identity}
            if category:
                auto["notification_category"] = category
            db.execute(
                "INSERT INTO session_admissions VALUES (NULL, ?, 'bot', 'terminal', 'completed', ?)",
                (aid, json.dumps({"local_automation_v1": auto, "text": text})),
            )
            db.execute(
                "INSERT INTO state_meta VALUES (?, ?)",
                (RESULT_PREFIX + aid, json.dumps({"result": {"final_response": "", "messages": []}})),
            )
            if row_id is not None:
                meta = {"completion_note": [identity], "completion_admission": aid}
                db.execute(
                    "INSERT INTO messages (id, session_id, role, content, display_kind, display_metadata) VALUES (?, 'bot', 'user', ?, 'internal_notification', ?)",
                    (row_id, text, json.dumps(meta)),
                )
            db.commit()

        insert_note("adm-cron-ok", cron_identity, "3 new X drafts ready for review.\nMore details.", row_id=1749)
        insert_note("adm-cron-diag", cron_identity, "Diagnostic only", category="diagnostic", row_id=1750)
        insert_note("adm-delegation", delegation_identity, "Background delegation note", row_id=1751)

        cp2, replies = feed.read()
        self.assertIsNotNone(cp2)
        self.assertEqual(replies, [("main", "adm-cron-ok", "3 new X drafts ready for review.", 1749)])

        # Live cron.note attention event parsing
        self.assertEqual(
            attention({
                "type": "cron.note",
                "payload": {"admission_id": "adm-cron-ok", "text": "3 new X drafts ready.\nSecond line", "row_id": 1749},
            }),
            ("reply", "adm-cron-ok", "active", "3 new X drafts ready."),
        )
        self.assertIsNone(
            attention({
                "type": "cron.note",
                "payload": {"admission_id": "adm-cron-diag", "text": "Diagnostic", "notification_category": "diagnostic"},
            })
        )

        # stored_reply accepts cron completion notes and rejects ordinary user or non-cron rows
        class FakeGateway:
            async def rpc(self, method, **params):
                self.last = (method, params)
                return {
                    "rows": [
                        {"row_id": 1748, "role": "user", "text": "Plain user message"},
                        {
                            "row_id": 1749,
                            "role": "user",
                            "text": "3 new X drafts ready for review.\nMore details.",
                            "display_kind": "internal_notification",
                            "display_metadata": {"completion_note": [cron_identity], "completion_admission": "adm-cron-ok"},
                        },
                        {
                            "row_id": 1751,
                            "role": "user",
                            "text": "Background delegation note",
                            "display_kind": "internal_notification",
                            "display_metadata": {"completion_note": [delegation_identity]},
                        },
                    ]
                }

        gw = FakeGateway()
        self.assertEqual(
            await HermesAttention.stored_reply(gw, "bot", 1749),
            "3 new X drafts ready for review.\nMore details.",
        )
        self.assertIsNone(await HermesAttention.stored_reply(gw, "bot", 1748))
        self.assertIsNone(await HermesAttention.stored_reply(gw, "bot", 1751))

    async def test_reply_feed_handles_trailing_slash_image_only_delayed_result_and_live_activity_completion(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory(dir="/tmp")))
        home = root / "profile"
        home.mkdir()
        workspace = root / "workspace"
        workspace.mkdir()
        state_dir = root / "state"
        state_dir.mkdir()
        db = sqlite3.connect(home / "state.db")
        self.addCleanup(db.close)
        db.executescript("""
            CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, source TEXT, model_config TEXT);
            CREATE TABLE session_admissions (seq INTEGER PRIMARY KEY AUTOINCREMENT, admission_id TEXT UNIQUE,
                target_session_id TEXT, status TEXT, outcome TEXT, payload_json TEXT);
            CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT,
                display_kind TEXT, display_metadata TEXT);
        """)
        db.execute("INSERT INTO sessions VALUES (?, ?, 'local', NULL)", ("bot", str(workspace) + "/"))
        db.commit()

        feed = HermesReplyFeed(home, str(workspace), state_dir, lambda s: "main" if s == "bot" else s)
        cp, replies = feed.read()
        self.assertEqual(replies, [])
        feed.save(cp)

        # 1. Image-only completed reply with trailing-slash cwd
        db.execute("INSERT INTO session_admissions VALUES (NULL, 'adm-img', 'bot', 'terminal', 'completed', '{}')")
        db.execute("INSERT INTO state_meta VALUES (?, ?)", (
            RESULT_PREFIX + "adm-img",
            json.dumps({"result": {"final_response": "![](https://example.com/a.png)"}}),
        ))
        # 2. Terminal admission whose state_meta row arrives one scan later
        db.execute("INSERT INTO session_admissions VALUES (NULL, 'adm-late', 'bot', 'terminal', 'completed', '{}')")
        db.commit()

        cp2, replies2 = feed.read()
        self.assertEqual(replies2, [("main", "adm-img", "Sent an image", None)])
        # adm-late was deferred in waiting rather than permanently skipped
        self.assertEqual(len(cp2["waiting"]), 1)
        feed.save(cp2)

        db.execute("INSERT INTO state_meta VALUES (?, ?)", (
            RESULT_PREFIX + "adm-late",
            json.dumps({"result": {"final_response": "Delayed result arrived."}}),
        ))
        db.commit()

        sent = []
        live_sent = []
        state = AttentionState(
            send=lambda device, event: sent.append((event.chat, event.event_id, event.preview)) or "sent",
            send_live_activity=lambda device, kind, agg: live_sent.append((kind, agg["activeCount"])) or "sent",
        )
        device = "00000000-0000-0000-0000-000000000005"
        state.register({
            "id": device, "workspace": device, "environment": "production", "token": "a" * 64,
            "policy": {"delivery": "always", "approvals": True, "replies": True, "liveActivities": True},
            "liveActivityToken": "b" * 64,
        })
        relay = HermesAttention(state, None, lambda s: "main" if s == "bot" else s, str(workspace), feed)
        # Simulate an orphaned "running" Live Activity row after watch() disconnected.
        relay.live_rows["main"] = {"chat": "main", "projectTitle": "Hermes", "threadTitle": "Main Chat", "phase": "running", "updatedAt": 1.0}
        await relay.poll_replies()
        await relay.flush()
        self.assertEqual(sent, [("main", "adm-late", "Delayed result arrived.")])
        self.assertEqual(relay.live_rows["main"]["phase"], "completed")
        self.assertEqual(live_sent, [("end", 0)])

    async def test_h1_006_watch_exits_on_message_complete_and_evicts_completed_watches_at_capacity(self):
        from hermes_attention import MAX_WATCHES

        # 1) With complete_grace=0, watch() exits cleanly immediately after message.complete
        closed_gateways = []
        gateways = {}

        @asynccontextmanager
        async def connect():
            gw = Gateway()
            gateways[len(gateways)] = gw
            try:
                yield gw
            finally:
                closed_gateways.append(gw)

        sent = []
        state = AttentionState(send=lambda device, event: sent.append(event.event_id) or "sent")
        state.register({
            "id": "00000000-0000-0000-0000-000000000001",
            "workspace": "phone-workspace",
            "token": "a" * 64,
            "environment": "production",
            "policy": {"delivery": "always", "approvals": True, "replies": True},
        })
        relay = HermesAttention(state, connect, lambda chat: chat, "/paired", complete_grace=0.0)
        self.assertTrue(await relay.request({"operation": "watch", "chat": "chat-1"}))
        _, task = relay.watches["chat-1"]
        await gateways[0].publish(
            "message.complete",
            {"status": "complete", "admission_id": "done-1", "text": "Finished."},
            seq=5,
            session="chat-1",
        )
        await asyncio.wait_for(task, timeout=2.0)
        self.assertNotIn("chat-1", relay.watches)
        self.assertEqual(len(closed_gateways), 1)
        await relay.flush()
        self.assertEqual(sent, ["done-1"])

        # 2) Under default grace period, messaging > MAX_WATCHES chats evicts idle completed watches
        gateways_by_idx = []

        @asynccontextmanager
        async def connect_many():
            gw = Gateway()
            gateways_by_idx.append(gw)
            yield gw

        relay_many = HermesAttention(state, connect_many, lambda chat: chat, "/paired", complete_grace=60.0)
        try:
            for idx in range(MAX_WATCHES):
                cid = f"chat-{idx}"
                self.assertTrue(await relay_many.request({"operation": "watch", "chat": cid}))
                await gateways_by_idx[-1].publish(
                    "message.complete",
                    {"status": "complete", "admission_id": f"done-{idx}", "text": f"Reply {idx}"},
                    seq=5,
                    session=cid,
                )
            # Wait briefly for all completion handlers to mark watches completed
            await asyncio.sleep(0.02)
            # 33rd chat MUST succeed by evicting the oldest completed watch instead of returning False
            self.assertTrue(await relay_many.request({"operation": "watch", "chat": "chat-overflow"}))
            self.assertIn("chat-overflow", relay_many.watches)
            self.assertNotIn("chat-0", relay_many.watches)
        finally:
            tasks = [t for _, t in list(relay_many.watches.values())]
            for t in tasks:
                t.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    async def test_h1_004_hermes_attention_flush_releases_state_lock_during_apns_io(self):
        import threading

        in_send = threading.Event()
        release_send = threading.Event()

        def slow_send(_device, _event):
            in_send.set()
            release_send.wait(timeout=5.0)
            return "sent"

        state = AttentionState(send=slow_send)
        device_id = "00000000-0000-0000-0000-000000000001"
        body = {
            "id": device_id,
            "workspace": device_id,
            "token": "a" * 64,
            "environment": "production",
            "policy": {"delivery": "always", "approvals": True, "replies": True},
        }
        state.register(body)
        state.publish({"workspace": device_id, "chat": "main", "eventID": "ev-1", "reason": "reply", "state": "active", "preview": "Hi"})
        relay = HermesAttention(state, None, lambda chat: chat, "/paired")

        flush_task = asyncio.create_task(relay.flush())
        await asyncio.to_thread(in_send.wait, 2.0)
        self.assertTrue(in_send.is_set())
        try:
            # Must acquire state_lock and return immediately while APNs I/O is blocked
            registered = await asyncio.wait_for(
                relay.request({"operation": "register", "body": body}),
                timeout=1.0,
            )
            self.assertTrue(registered)
        finally:
            release_send.set()
        await asyncio.wait_for(flush_task, timeout=2.0)
        self.assertEqual(state.pending, {})
