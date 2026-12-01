import unittest

from codex_attention import AppServer, enqueue, safe_origin, transitions


class CodexAttentionTests(unittest.IsolatedAsyncioTestCase):
    async def test_latest_reply_prefers_the_final_answer_to_progress_messages(self):
        class FakeAppServer(AppServer):
            async def call(self, method, params):
                return {"data": [self.turn]}

        server = FakeAppServer(None)
        commentary = {"type": "agentMessage", "phase": "commentary", "text": "Checking."}
        partial = {"type": "agentMessage", "phase": "partial_answer", "text": "An interim answer."}
        final = {"type": "agentMessage", "phase": "final_answer", "text": "The final answer.\nMore details."}
        server.turn = {"status": "completed", "items": [commentary, partial, final]}
        self.assertEqual(await server.latest_reply("chat"), final["text"])
        server.turn["items"] = [commentary, partial]
        self.assertEqual(await server.latest_reply("chat"), partial["text"])
        server.turn["items"] = [commentary]
        self.assertIsNone(await server.latest_reply("chat"))
        server.turn = {"status": "interrupted", "items": [final]}
        self.assertIsNone(await server.latest_reply("chat"))

    def test_only_real_attention_transitions_are_published(self):
        prior = {"one": ("approval", 1), "two": ("active", 3), "three": ("active", 3)}
        current = {"one": ("active", 4), "two": ("idle", 4), "three": ("notLoaded", 4),
                   "four": ("idle", 5), "five": ("input", 6)}
        self.assertEqual(list(transitions(prior, current)), [
            ("one", "approval", "resolved", 4), ("two", "reply", "active", 4),
            ("five", "input", "active", 6),
        ])

    def test_credentials_never_go_to_plaintext_remote_or_urls_with_auth(self):
        self.assertEqual(safe_origin("ws://127.0.0.1:5000", socket=True), "ws://127.0.0.1:5000")
        for origin in ("http://remote.example", "https://user:pass@remote.example", "https://local.example/?token=x"):
            with self.assertRaises(ValueError):
                safe_origin(origin)

    def test_offline_outbox_sends_only_the_resolution_for_a_request_already_answered(self):
        pending = {}
        event = {"workspace": "agent", "chat": "main", "reason": "approval", "eventID": "receipt"}
        enqueue(pending, {**event, "state": "active"})
        enqueue(pending, {**event, "state": "resolved"})
        self.assertEqual(list(pending.values()), [{**event, "state": "resolved"}])

    async def test_watch_checks_account_before_listing_or_sending_any_events(self):
        class FakeAppServer(AppServer):
            async def call(self, method, params):
                self.calls.append(method)
                if method == "account/read":
                    return {"account": {"type": "chatgpt"}, "workspaceRouting": {"chatgptAccountId": "different"}}
                self.fail_unexpected = True

        server = FakeAppServer(None)
        server.calls = []
        with self.assertRaises(RuntimeError):
            await server.list_status("expected", scope=("cwd", "/workspace"))
        self.assertEqual(server.calls, ["account/read"])

    async def test_native_project_status_includes_worktrees_and_excludes_other_projects(self):
        class FakeAppServer(AppServer):
            async def call(self, method, params):
                if method == "account/read":
                    return {"account": {"type": "chatgpt"}, "workspaceRouting": {"chatgptAccountId": "account"}}
                self.thread_list = params
                return {"data": [
                    {"id": "worktree", "projectId": "studio", "cwd": "/worktrees/release",
                     "status": {"type": "active", "activeFlags": ["waitingOnApproval"]}, "updatedAt": 4},
                    {"id": "different", "projectId": "research", "cwd": "/worktrees/other"},
                    {"id": "unknown", "cwd": "/worktrees/release"},
                ]}

        server = FakeAppServer(None)
        statuses = await server.list_status("account", scope=("projectId", "studio"))
        self.assertEqual(statuses, {"worktree": ("approval", 4)})
        self.assertEqual(server.thread_list, {
            "projectId": "studio", "currentAccountOnly": True, "limit": 50, "sortKey": "updated_at",
        })
