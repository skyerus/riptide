import asyncio
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

MODULES = Path(__file__).parent / "hermes-runtime"
spec = importlib.util.spec_from_loader("riptide_execution_test", loader=None, is_package=True)
package = importlib.util.module_from_spec(spec)
package.__path__ = [str(MODULES)]
sys.modules[package.__name__] = package

from riptide_execution_test import owner
from riptide_execution_test.transport import ACPFailure, ACPProcess, TurnOutput, approval_reply
from riptide_execution_test.turn import _prompt_blocks


# A complete external agent conversation on an independent subprocess: the
# fixture owns its tool action and runs it only after the selected permission.
FIXTURE = """
import json
import sys

def read():
    return json.loads(sys.stdin.readline())
def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)
def answer(request, **result):
    send(id=request["id"], result=result)
def event(update):
    send(method="session/update", params={"sessionId": "agy-session", "update": update})

hello = read()
assert hello["method"] == "initialize"
answer(hello, protocolVersion=1, agentInfo={"name": "Antigravity ACP Server"})
opening = read()
assert opening["method"] == "session/new"
assert opening["params"]["cwd"] == sys.argv[1]
assert opening["params"]["mcpServers"] == [{"name": "workspace-tools"}]
answer(opening, sessionId="agy-session")
prompt = read()
assert prompt["method"] == "session/prompt"
assert prompt["params"]["prompt"] == [
    {"type": "text", "text": "prior Codex reply"}, {"type": "text", "text": "continue"}]
event({"sessionUpdate": "tool_call", "toolCallId": "external", "title": "Write fixture", "status": "pending"})
send(id="perm-1", method="session/request_permission", params={
    "sessionId": "agy-session", "toolCall": {"toolCallId": "external", "title": "Write fixture"},
    "options": [{"optionId": "yes", "kind": "allow_once"}, {"optionId": "no", "kind": "reject_once"}],
})
reply = read()
assert reply["id"] == "perm-1"
choice = reply["result"]["outcome"].get("optionId")
if choice == "yes":
    from pathlib import Path
    Path("approved.txt").write_text("official runtime executes the action")
status = "completed" if choice == "yes" else "failed"
event({"sessionUpdate": "tool_call_update", "toolCallId": "external", "status": status})
event({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": status}})
answer(prompt, stopReason="end_turn")
"""


class HermesExecutionRuntimeTests(unittest.TestCase):
    def test_full_acp_turn_uses_existing_approvals_and_projects_results(self):
        for choice, status in (("once", "completed"), ("deny", "failed"), (None, "failed")):
            with self.subTest(choice=choice), tempfile.TemporaryDirectory() as workspace:
                streamed = []
                tools = []
                approved = []
                output = TurnOutput(streamed.append, lambda *args: tools.append(args),
                                    lambda *args: tools.append(args), "hermes-turn")

                def approval(tool):
                    approved.append(tool["title"])
                    return choice

                with ACPProcess([sys.executable, "-c", FIXTURE, workspace], workspace, lambda: False,
                                output.update, approval, timeout=3) as client:
                    stopped = client.turn(_prompt_blocks("prior Codex reply") + _prompt_blocks("continue"),
                                          [{"name": "workspace-tools"}])
                self.assertEqual(stopped, "end_turn")
                self.assertEqual(approved, ["Write fixture"])
                self.assertEqual(streamed, [status])
                self.assertEqual(Path(workspace, "approved.txt").exists(), choice == "once")
                rows = list(output.rows())
                self.assertEqual(rows[0]["role"], "assistant")
                self.assertEqual(rows[0]["tool_calls"][0]["id"], rows[1]["tool_call_id"])
                self.assertEqual(json.loads(rows[1]["content"]), {"status": status})
                self.assertEqual(tools[0][0], tools[1][0])

    def test_cancel_does_not_grant_or_create_persistent_permission(self):
        options = [{"kind": "allow_always", "optionId": "always"}, {"optionId": "bad"}]
        for choice in ("once", "always", "session", "deny", None):
            with self.subTest(choice=choice):
                self.assertEqual(approval_reply(options, choice), {"outcome": {"outcome": "cancelled"}})

    def test_connection_has_no_alternative_api_route(self):
        fixture = 'import sys, json; r=json.loads(sys.stdin.readline()); print(json.dumps({"jsonrpc":"2.0", "id":r["id"], "error":{"code":-32000}}))'
        before_prompt = Mock()
        with tempfile.TemporaryDirectory() as workspace:
            with ACPProcess([sys.executable, "-c", fixture], workspace, lambda: False, None, None,
                            timeout=3) as client:
                with self.assertRaisesRegex(ACPFailure, "Google sign-in is required"):
                    client.turn(_prompt_blocks("hello"), [], before_prompt=before_prompt)
        before_prompt.assert_not_called()

    def test_multimodal_prompt_uses_standard_acp_and_refuses_external_urls(self):
        content = [{"type": "text", "text": "photo"},
                   {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA=="}}]
        self.assertEqual(_prompt_blocks(content)[1], {"type": "image", "mimeType": "image/png", "data": "AA=="})
        content[1]["image_url"]["url"] = "https://example.com/photo.png"
        with self.assertRaises(ACPFailure):
            _prompt_blocks(content)


class RuntimeSelectionTests(unittest.IsolatedAsyncioTestCase):
    async def test_switches_existing_session_and_leaves_other_sessions_alone(self):
        class Refusal(Exception):
            pass

        state = {"riptide.execution_runtime.v1:other": owner.CODEX}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state.get, set=state.__setitem__))
        transcript = ["Original Codex reply"]
        live = SimpleNamespace(source="hermes-source", claim_gate=asyncio.Lock(), mutation_lock=asyncio.Lock(),
                               event_stream=SimpleNamespace(publish=Mock()))
        authority = SimpleNamespace(profile_id="/profile", sessions={"original": live}, runner=object(),
                                    _pending_rows=Mock(return_value=[]), _require_admission_open=Mock())
        connection, ref = SimpleNamespace(authority=authority), SimpleNamespace(session_id="original")
        policy = SimpleNamespace(cwd="/unchanged/workspace")
        adapters = {
            "gateway.session_busy_controls": SimpleNamespace(authorize=Mock()),
            "gateway.session_persistence": SimpleNamespace(authority_persistence=lambda _: store),
            "gateway.session_policy": SimpleNamespace(policy_for_source=lambda *_: policy),
            "persistence.core.errors": SimpleNamespace(AuthorityRefusal=Refusal),
        }
        with patch.dict(sys.modules, adapters), patch.object(owner, "runtime_target", return_value={"argv": []}):
            self.assertEqual((await owner.runtime_config(connection, ref, {}, False))["value"], owner.CODEX)
            authority._pending_rows.return_value = [{"status": "started"}]
            with self.assertRaisesRegex(Refusal, "session_busy"):
                await owner.runtime_config(connection, ref, {"value": owner.ACP}, True)
            self.assertNotIn("riptide.execution_runtime.v1:original", state)
            authority._pending_rows.return_value = []
            await owner.runtime_config(connection, ref, {"value": owner.ACP}, True)
            with owner.execution_scope((authority, "original", 1), policy.cwd):
                self.assertEqual(owner.CURRENT.get()[0], "/unchanged/workspace")
                transcript.append("Antigravity reply")
            await owner.runtime_config(connection, ref, {"value": owner.CODEX}, True)
            with owner.execution_scope((authority, "original", 2), policy.cwd):
                self.assertIsNone(owner.CURRENT.get())
                transcript.append("Codex after returning")
        self.assertEqual(list(authority.sessions), ["original"])
        self.assertEqual(transcript, ["Original Codex reply", "Antigravity reply", "Codex after returning"])
        self.assertEqual(state["riptide.execution_runtime.v1:other"], owner.CODEX)
        self.assertEqual(live.event_stream.publish.call_count, 2)


if __name__ == "__main__":
    unittest.main()
