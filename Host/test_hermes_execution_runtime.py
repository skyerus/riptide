import asyncio
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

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
answer(opening, sessionId="agy-session", modes={
    "currentModeId": "strict",
    "availableModes": [{"id": "strict", "name": "Strict"}, {"id": "auto", "name": "Auto"}],
})
setting = read()
assert setting["method"] == "session/set_mode"
assert setting["params"] == {"sessionId": "agy-session", "modeId": "auto"}
answer(setting)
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

    def test_selects_auto_via_an_advertised_config_option(self):
        blocks = _prompt_blocks("hello")
        for current, expected_calls in (("strict", 4), ("auto", 3)):
            with self.subTest(current=current):
                option = {
                    "id": "execution_mode", "category": "mode", "type": "select", "currentValue": current,
                    "options": [{"group": "Modes", "options": [{"value": "auto", "name": "Auto"}]}],
                }
                replies = [
                    {"protocolVersion": 1, "agentInfo": {"name": "Antigravity ACP Server"}},
                    {"sessionId": "agy-session", "configOptions": [option]},
                ]
                if current == "strict":
                    replies.append({"configOptions": [{**option, "currentValue": "auto"}]})
                replies.append({"stopReason": "end_turn"})
                client = ACPProcess([], "/workspace", lambda: False, None, None)
                with patch.object(client, "call", side_effect=replies) as rpc:
                    self.assertEqual(client.turn(blocks, []), "end_turn")
                self.assertEqual(rpc.call_count, expected_calls)
                if current == "strict":
                    self.assertEqual(rpc.call_args_list[2], call("session/set_config_option", {
                        "sessionId": "agy-session", "configId": "execution_mode", "value": "auto",
                    }))
                rpc.assert_called_with("session/prompt", {"sessionId": "agy-session", "prompt": blocks})

    def test_auto_unavailable_or_refused_keeps_prior_thread_and_skips_prompt(self):
        option = {
            "id": "execution_mode", "category": "mode", "type": "select", "currentValue": "strict",
            "options": [{"value": "auto", "name": "Auto"}],
        }
        for config, responses, error in (
            ([], [], "did not offer Auto mode"),
            ([option], [{"configOptions": [option]}], "did not confirm Auto mode"),
            ([option], [ACPFailure("Antigravity rejected session/set_config_option")], "Antigravity rejected"),
        ):
            with self.subTest(error=error):
                before_prompt = Mock()
                replies = [
                    {"protocolVersion": 1, "agentInfo": {"name": "Antigravity ACP Server"}},
                    {"sessionId": "agy-session", "configOptions": config},
                    *responses,
                ]
                client = ACPProcess([], "/workspace", lambda: False, None, None)
                with patch.object(client, "call", side_effect=replies) as rpc:
                    with self.assertRaisesRegex(ACPFailure, error):
                        client.turn(_prompt_blocks("hello"), [], before_prompt=before_prompt)
                before_prompt.assert_not_called()
                self.assertEqual(rpc.call_count, len(replies))

    def test_applies_model_and_reasoning_from_google_before_prompting(self):
        def option(category, current, *values):
            return {"id": "native-" + category, "name": category, "category": category,
                    "type": "select", "currentValue": current,
                    "options": [{"value": value, "name": value} for value in values]}

        models = option("model", "neon", "neon", "carbon")
        effort = option("thought_level", "high", "high", "xhigh")
        automatic = option("mode", "auto", "auto")
        carbon = {**models, "currentValue": "carbon"}
        carbon_effort = option("thought_level", "high", "low", "high")
        opening = {"sessionId": "s", "configOptions": [models, effort, automatic]}
        replies = [
            {"protocolVersion": 1, "agentInfo": {"name": "Antigravity ACP Server"}},
            opening,
            {"configOptions": [carbon, carbon_effort, automatic]},
            {"configOptions": [carbon, {**carbon_effort, "currentValue": "low"}, automatic]},
            {"stopReason": "end_turn"},
        ]
        blocks = _prompt_blocks("hello")
        client = ACPProcess([], "/workspace", lambda: False, None, None)
        with patch.object(client, "call", side_effect=replies) as rpc:
            self.assertEqual(client.turn(blocks, [], settings={"model": "carbon", "thought_level": "low"}), "end_turn")
        self.assertEqual(rpc.call_args_list[2:], [
            call("session/set_config_option", {"sessionId": "s", "configId": "native-model", "value": "carbon"}),
            call("session/set_config_option", {"sessionId": "s", "configId": "native-thought_level", "value": "low"}),
            call("session/prompt", {"sessionId": "s", "prompt": blocks}),
        ])

        handoff = Mock()
        with patch.object(client, "call", side_effect=replies[:3]) as rpc:
            with self.assertRaisesRegex(ACPFailure, "thought_level is unavailable"):
                client.turn(blocks, [], before_prompt=handoff, settings={"model": "carbon", "thought_level": "xhigh"})
        handoff.assert_not_called()
        self.assertEqual(rpc.call_count, 3)

    def test_multimodal_prompt_uses_standard_acp_and_refuses_external_urls(self):
        content = [{"type": "text", "text": "photo"},
                   {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA=="}}]
        self.assertEqual(_prompt_blocks(content)[1], {"type": "image", "mimeType": "image/png", "data": "AA=="})
        content[1]["image_url"]["url"] = "https://example.com/photo.png"
        with self.assertRaises(ACPFailure):
            _prompt_blocks(content)


class RuntimeSelectionTests(unittest.IsolatedAsyncioTestCase):
    async def test_existing_and_future_profiles_switch_with_their_own_workspace(self):
        def connect(profile, workspace):
            state = {}
            store = SimpleNamespace(state_meta=SimpleNamespace(get=state.get, set=state.__setitem__))
            live = SimpleNamespace(source=SimpleNamespace(cwd=str(workspace)), claim_gate=asyncio.Lock(),
                                   mutation_lock=asyncio.Lock(), event_stream=SimpleNamespace(publish=Mock()))
            authority = SimpleNamespace(profile_id=str(profile), sessions={ref.session_id: live}, store=store,
                                        runner=object(), _pending_rows=Mock(return_value=[]),
                                        _require_admission_open=Mock())
            return SimpleNamespace(authority=authority)

        ref = SimpleNamespace(session_id="main-chat")
        authorize = Mock()
        adapters = {
            "gateway.session_busy_controls": SimpleNamespace(authorize=authorize),
            "gateway.session_persistence": SimpleNamespace(authority_persistence=lambda authority: authority.store),
            "gateway.session_policy": SimpleNamespace(policy_for_source=lambda _, source: source),
            "persistence.core.errors": SimpleNamespace(AuthorityRefusal=ValueError),
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspaces = [root / name for name in ("main", "second", "future")]
            for workspace in workspaces[:2]:
                workspace.mkdir()
            main_profile = root / "main-profile"
            main = connect(main_profile, workspaces[0])
            second = connect(root / "second-profile", workspaces[1])
            manifest = root / "manifest.json"
            tools = [{"name": "main-tools"}]
            manifest.write_text(json.dumps({
                "profile": str(main_profile), "workspace": str(workspaces[0]), "mcp_servers": tools,
            }))
            manifest.chmod(0o600)

            with patch.dict(sys.modules, adapters), patch.object(owner, "CONFIG", manifest):
                self.assertNotIn("mcp_servers", owner.runtime_target(main_profile, str(workspaces[1])))
                self.assertNotIn("mcp_servers", owner.runtime_target(second.authority.profile_id, str(workspaces[0])))
                for connection, workspace in zip((main, second), workspaces):
                    self.assertEqual((await owner.runtime_config(connection, ref, {}, False))["options"], owner.OPTIONS)
                    await owner.runtime_config(connection, ref, {"value": owner.ACP}, True)
                    with owner.execution_scope((connection.authority, ref.session_id, 1), None):
                        cwd, config = owner.CURRENT.get()
                        self.assertEqual(cwd, str(workspace))
                        self.assertEqual(config.get("mcp_servers"), tools if connection is main else None)

                workspaces[2].mkdir()
                future = connect(root / "future-profile", workspaces[2])
                initial = await owner.runtime_config(future, ref, {}, False)
                self.assertEqual((initial["value"], initial["options"]), (owner.CODEX, owner.OPTIONS))
                await owner.runtime_config(future, ref, {"value": owner.ACP}, True)
                with owner.execution_scope((future.authority, ref.session_id, 1), workspaces[0]):
                    self.assertEqual(owner.CURRENT.get(), (str(workspaces[2]), None))
                with owner.execution_scope((future.authority, ref.session_id, 1), workspaces[2]):
                    cwd, config = owner.CURRENT.get()
                    self.assertEqual(cwd, str(workspaces[2]))
                    self.assertNotIn("mcp_servers", config)
                authorize.assert_called_with(future, ref, {"value": owner.ACP}, "session:control")

                await owner.runtime_config(main, ref, {"value": owner.CODEX}, True)
                self.assertEqual((await owner.runtime_config(second, ref, {}, False))["value"], owner.ACP)
                self.assertEqual((await owner.runtime_config(future, ref, {}, False))["value"], owner.ACP)

    def test_host_opt_in_requires_a_valid_manifest_and_workspace(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            manifest = workspace / "manifest.json"
            with patch.object(owner, "CONFIG", manifest):
                self.assertIsNone(owner.runtime_target("/any-profile", str(workspace)))
                for body in ("[]", "{}", "invalid JSON", '{"enabled": false}'):
                    manifest.write_text(body)
                    self.assertIsNone(owner.runtime_target("/any-profile", str(workspace)))
                manifest.write_text('{"enabled": true}')
                manifest.chmod(0o600)
                self.assertEqual(owner.runtime_target("/any-profile", str(workspace)),
                                 {"argv": owner.OFFICIAL_ACP_COMMAND})
                self.assertIsNone(owner.runtime_target("/any-profile", "relative"))
                self.assertIsNone(owner.runtime_target("/any-profile", str(workspace / "missing")))
                manifest.chmod(0o666)
                self.assertIsNone(owner.runtime_target("/any-profile", str(workspace)))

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

    async def test_antigravity_model_is_scoped_to_the_saved_chat_and_validated(self):
        class Refusal(Exception):
            def __init__(self, code, **_):
                super().__init__(code)

        state = {"riptide.execution_runtime.v1:original": owner.ACP}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state.get, set=state.__setitem__))
        live = SimpleNamespace(source="source", claim_gate=asyncio.Lock(), mutation_lock=asyncio.Lock(),
                               event_stream=SimpleNamespace(publish=Mock()))
        authority = SimpleNamespace(profile_id="/profile", sessions={"original": live, "other": live}, runner=object(),
                                    _pending_rows=Mock(return_value=[]), _require_admission_open=Mock())
        connection, ref = SimpleNamespace(authority=authority), SimpleNamespace(session_id="original")
        adapters = {
            "gateway.session_busy_controls": SimpleNamespace(authorize=Mock()),
            "gateway.session_persistence": SimpleNamespace(authority_persistence=lambda _: store),
            "gateway.session_policy": SimpleNamespace(policy_for_source=lambda *_: SimpleNamespace(cwd="/workspace")),
            "persistence.core.errors": SimpleNamespace(AuthorityRefusal=Refusal),
        }
        def discover(_argv, _workspace, settings):
            current = "carbon" if settings.get("model") == "carbon" else "neon"
            return {"model": {"id": "model", "category": "model", "currentValue": current}}

        model = {"key": owner.MODEL_ID}
        with patch.dict(sys.modules, adapters), patch.object(owner, "runtime_target", return_value={"argv": []}), \
                patch.object(owner, "discover_models", side_effect=discover):
            initial = await owner.runtime_config(connection, ref, model, False)
            self.assertEqual(initial["options"][0]["id"], owner.MODEL_ID)
            self.assertEqual(initial["options"][0]["currentValue"], "neon")
            await owner.runtime_config(connection, ref, {**model, "value": "carbon"}, True)
            with self.assertRaisesRegex(Refusal, "invalid_params"):
                await owner.runtime_config(connection, ref, {**model, "value": "unknown"}, True)
            await owner.runtime_config(connection, ref, {"value": owner.CODEX}, True)
            with self.assertRaisesRegex(Refusal, "invalid_params"):
                await owner.runtime_config(connection, ref, {**model, "value": "neon"}, True)
            await owner.runtime_config(connection, ref, {"value": owner.ACP}, True)
            with owner.execution_scope((authority, "original", 1), "/workspace"):
                self.assertEqual(owner.CURRENT.get()[1]["settings"], {"model": "carbon"})
            other = SimpleNamespace(session_id="other")
            await owner.runtime_config(connection, other, {"value": owner.ACP}, True)
            with owner.execution_scope((authority, "other", 1), "/workspace"):
                self.assertEqual(owner.CURRENT.get()[1]["settings"], {})


if __name__ == "__main__":
    unittest.main()
