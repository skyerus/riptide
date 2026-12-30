import asyncio
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

MODULES = Path(__file__).parent / "hermes-runtime"
spec = importlib.util.spec_from_loader("riptide_execution_test", loader=None, is_package=True)
package = importlib.util.module_from_spec(spec)
package.__path__ = [str(MODULES)]
sys.modules[package.__name__] = package

from riptide_execution_test import (
    antigravity_generated_images, antigravity_media_recovery, antigravity_session,
    antigravity_skills, card_markdown, owner, transport as runtime_transport, turn as runtime_turn,
)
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

    def test_acp_turn_resumes_existing_native_session_when_requested(self):
        blocks = _prompt_blocks("follow up")
        replies = [
            {"protocolVersion": 1, "agentInfo": {"name": "Antigravity ACP Server"}},
            {"modes": {"currentModeId": "auto", "availableModes": [{"id": "auto", "name": "Auto"}]}},
            {"stopReason": "end_turn"},
        ]
        client = ACPProcess([], "/workspace", lambda: False, None, None)
        with patch.object(client, "call", side_effect=replies) as rpc:
            stopped = client.turn(blocks, [{"name": "tools"}], resume_session_id="native-conv-1")
        self.assertEqual(stopped, "end_turn")
        self.assertEqual(client.session_id, "native-conv-1")
        self.assertEqual(rpc.call_args_list[1], call("session/resume", {
            "sessionId": "native-conv-1", "cwd": "/workspace", "mcpServers": [{"name": "tools"}],
        }))
        self.assertEqual(rpc.call_args_list[2], call("session/prompt", {
            "sessionId": "native-conv-1", "prompt": blocks,
        }))

    def test_run_selected_turn_persists_resumes_and_recovers_missing_session(self):
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        calls = []

        class FakeACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = None
                self.kwargs = kwargs

            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append((resume_session_id, blocks))
                if resume_session_id == "missing-conv":
                    raise ACPFailure("Antigravity rejected session/resume (ACP error -32002)", -32002)
                if before_prompt:
                    before_prompt()
                self.session_id = resume_session_id or f"agy-conv-{len(calls)}"
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"reply-{len(calls)}"}})
                return "end_turn"

        codex_runtime = SimpleNamespace(
            _codex_developer_instructions=lambda _: "Hermes instructions",
            _close_codex_session=Mock(),
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _agent, turn, messages: messages.extend(turn.projected_messages) or True,
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=Mock(),
            _transform_codex_reply=lambda _agent, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda _int, _msgs, **kw: kw,
        )
        history_seed = SimpleNamespace(render_history_seed=lambda msgs: f"SEED({len(msgs)})")
        agent = SimpleNamespace(_fire_stream_delta=Mock(), _interrupt_requested=False, _session_db=object())
        config = {
            "argv": ["agy", "acp"], "mcp_servers": [], "settings": {},
            "session_store": store, "hermes_session_id": "hermes-1",
        }

        with patch.dict(sys.modules, {
            "agent.codex_runtime": codex_runtime,
            "agent.codex_runtime_history_seed": history_seed,
        }), patch.object(runtime_turn, "ACPProcess", FakeACP):
            token = owner.CURRENT.set(("/workspace", config))
            try:
                # Turn 1: fresh session with seeded history
                messages = [{"role": "user", "content": "first question"}]
                res1 = runtime_turn.run_selected_turn(agent, SimpleNamespace(
                    turn_id="t1", user_message="first question", messages=messages,
                ))
                self.assertTrue(res1["completed"])
                self.assertIsNone(calls[0][0])
                self.assertEqual(len(calls[0][1]), 2)  # context seed + user prompt
                binding = antigravity_session.read_binding(store, "hermes-1")
                self.assertEqual(binding["conversation_id"], "agy-conv-1")
                self.assertEqual(binding["synced_count"], 2)

                # Turn 2: resumes native conversation without re-seeding context
                messages.append({"role": "user", "content": "second question"})
                res2 = runtime_turn.run_selected_turn(agent, SimpleNamespace(
                    turn_id="t2", user_message="second question", messages=messages,
                ))
                self.assertTrue(res2["completed"])
                self.assertEqual(calls[1][0], "agy-conv-1")
                self.assertEqual(calls[1][1], [{"type": "text", "text": "second question"}])
                self.assertEqual(antigravity_session.read_binding(store, "hermes-1")["synced_count"], 4)

                # Turn 3: stale after intervening Codex turn -> opens fresh seeded session
                messages.extend([
                    {"role": "user", "content": "codex turn"},
                    {"role": "assistant", "content": "codex reply"},
                    {"role": "user", "content": "back to antigravity"},
                ])
                res3 = runtime_turn.run_selected_turn(agent, SimpleNamespace(
                    turn_id="t3", user_message="back to antigravity", messages=messages,
                ))
                self.assertTrue(res3["completed"])
                self.assertIsNone(calls[2][0])
                self.assertEqual(len(calls[2][1]), 2)

                # Turn 4: missing native conversation (-32002) transparently falls back to session/new
                antigravity_session.write_binding(
                    store, "hermes-1", "missing-conv", "/workspace",
                    antigravity_session.visible_turns(messages),
                )
                messages.append({"role": "user", "content": "after clean"})
                res4 = runtime_turn.run_selected_turn(agent, SimpleNamespace(
                    turn_id="t4", user_message="after clean", messages=messages,
                ))
                self.assertTrue(res4["completed"])
                self.assertEqual(calls[3][0], "missing-conv")
                self.assertIsNone(calls[4][0])
                self.assertEqual(len(calls[4][1]), 2)
                self.assertEqual(antigravity_session.read_binding(store, "hermes-1")["conversation_id"], "agy-conv-5")
            finally:
                owner.CURRENT.reset(token)

    def test_approval_bypass_uses_skip_permissions_and_touches_turn_activity(self):
        self.assertEqual(owner.acp_argv(owner.OFFICIAL_ACP_COMMAND, bypass=False), owner.OFFICIAL_ACP_COMMAND)
        self.assertEqual(owner.acp_argv(owner.OFFICIAL_ACP_COMMAND, bypass=True), owner.OFFICIAL_ACP_BYPASS_COMMAND)
        self.assertIn("--dangerously-skip-permissions", owner.OFFICIAL_ACP_BYPASS_COMMAND)
        self.assertNotIn("--sandbox", owner.OFFICIAL_ACP_BYPASS_COMMAND)
        self.assertEqual(owner.acp_argv(["custom", "acp"], bypass=True), ["custom", "acp"])

        # End-to-end ACPProcess with skip_permissions=True: does not require Auto mode,
        # auto-approves fallback permission requests without invoking interactive approve,
        # and reports progress via the activity callback.
        bypass_fixture = """
import json, sys
def read(): return json.loads(sys.stdin.readline())
def send(**fields): print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)
hello = read()
send(id=hello["id"], result={"protocolVersion": 1, "agentInfo": {"name": "Antigravity ACP Server"}})
opening = read()
send(id=opening["id"], result={"sessionId": "agy-bypass", "modes": {"currentModeId": "default", "availableModes": [{"id": "default", "name": "Default"}]}})
prompt = read()
assert prompt["method"] == "session/prompt"
send(method="session/update", params={"sessionId": "agy-bypass", "update": {"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "FreeAgent PUT", "status": "pending"}})
send(id="perm-1", method="session/request_permission", params={
    "sessionId": "agy-bypass", "toolCall": {"toolCallId": "t1", "title": "FreeAgent PUT"},
    "options": [{"optionId": "yes", "kind": "allow_once"}, {"optionId": "no", "kind": "reject_once"}],
})
reply = read()
assert reply["id"] == "perm-1"
assert reply["result"] == {"outcome": {"outcome": "selected", "optionId": "yes"}}
send(method="session/update", params={"sessionId": "agy-bypass", "update": {"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"}})
send(method="session/update", params={"sessionId": "agy-bypass", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "done"}}})
send(id=prompt["id"], result={"stopReason": "end_turn"})
"""
        with tempfile.TemporaryDirectory() as workspace:
            streamed = []
            activities = []
            interactive_approve = Mock(return_value="deny")
            output = TurnOutput(streamed.append, lambda *_: None, lambda *_: None, "turn-1")
            with ACPProcess([sys.executable, "-c", bypass_fixture], workspace, lambda: False,
                            output.update, interactive_approve, timeout=3,
                            activity=activities.append, skip_permissions=True) as client:
                stopped = client.turn(_prompt_blocks("run it"), [])
            self.assertEqual(stopped, "end_turn")
            self.assertEqual(streamed, ["done"])
            interactive_approve.assert_not_called()
            self.assertIn("antigravity acp: session/prompt", activities)
            self.assertIn("antigravity acp: tool_call", activities)
            self.assertIn("antigravity acp: auto-approved tool", activities)
            self.assertIn("antigravity acp: agent_message_chunk", activities)

    def test_run_selected_turn_respects_hermes_approval_bypass_and_reports_activity(self):
        captured = []

        class RecordingACP:
            def __init__(self, argv, workspace, interrupted, update, approve, *, activity=None, skip_permissions=False):
                captured.append((argv, skip_permissions))
                self.update = update
                self.activity = activity
                self.session_id = "agy-conv-bypass"

            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                if before_prompt:
                    before_prompt()
                if callable(self.activity):
                    self.activity("antigravity acp: tool_call")
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ok"}})
                return "end_turn"

        codex_runtime = SimpleNamespace(
            _codex_developer_instructions=lambda _: "",
            _close_codex_session=Mock(),
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _agent, turn, messages: messages.extend(turn.projected_messages) or True,
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=Mock(),
            _transform_codex_reply=lambda _agent, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda _int, _msgs, **kw: kw,
        )
        history_seed = SimpleNamespace(render_history_seed=lambda _: "")
        config = {"argv": owner.OFFICIAL_ACP_COMMAND, "mcp_servers": [], "settings": {}}

        for bypass_enabled, expected_argv in (
            (True, owner.OFFICIAL_ACP_BYPASS_COMMAND),
            (False, owner.OFFICIAL_ACP_COMMAND),
        ):
            with self.subTest(bypass_enabled=bypass_enabled):
                captured.clear()
                touched = []
                agent = SimpleNamespace(
                    _fire_stream_delta=Mock(), _interrupt_requested=False, _session_db=None,
                    _touch_activity=touched.append,
                )
                approval_mod = SimpleNamespace(is_approval_bypass_active=lambda: bypass_enabled)
                with patch.dict(sys.modules, {
                    "agent.codex_runtime": codex_runtime,
                    "agent.codex_runtime_history_seed": history_seed,
                    "tools.approval": approval_mod,
                }), patch.object(runtime_turn, "ACPProcess", RecordingACP):
                    token = owner.CURRENT.set(("/workspace", config))
                    try:
                        res = runtime_turn.run_selected_turn(agent, SimpleNamespace(
                            turn_id="t1", user_message="hi", messages=[{"role": "user", "content": "hi"}],
                        ))
                    finally:
                        owner.CURRENT.reset(token)
                self.assertTrue(res["completed"])
                self.assertEqual(captured, [(expected_argv, bypass_enabled)])
                self.assertEqual(touched, ["antigravity acp: tool_call"])

    def test_session_prompt_renews_inactivity_timeout_on_updates_up_to_hard_cap(self):
        streaming_fixture = """
import json, sys, time
def read(): return json.loads(sys.stdin.readline())
def send(**fields): print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)
hello = read()
send(id=hello["id"], result={"protocolVersion": 1, "agentInfo": {"name": "Antigravity ACP Server"}})
opening = read()
send(id=opening["id"], result={"sessionId": "agy-stream", "modes": {"currentModeId": "auto", "availableModes": [{"id": "auto", "name": "Auto"}]}})
prompt = read()
for i in range(4):
    time.sleep(0.18)
    send(method="session/update", params={"sessionId": "agy-stream", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": str(i)}}})
send(id=prompt["id"], result={"stopReason": "end_turn"})
"""
        with tempfile.TemporaryDirectory() as workspace:
            streamed = []
            output = TurnOutput(streamed.append, lambda *_: None, lambda *_: None, "turn-stream")
            # Total runtime (~0.72s) exceeds idle timeout (0.45s), but each update renews it.
            with ACPProcess([sys.executable, "-c", streaming_fixture], workspace, lambda: False,
                            output.update, lambda _: None, timeout=0.45, max_turn_duration=3.0) as client:
                stopped = client.turn(_prompt_blocks("long work"), [])
            self.assertEqual(stopped, "end_turn")
            self.assertEqual("".join(streamed), "0123")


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

    async def test_antigravity_session_config_is_read_only_and_scoped(self):
        class Refusal(Exception):
            pass

        state = {"riptide.execution_runtime.v1:chat-1": owner.ACP}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state.get, set=state.__setitem__))
        antigravity_session.write_binding(
            store, "chat-1", "native-conv-42", "/workspace",
            [("user", "hello"), ("assistant", "hi there")],
        )
        live = SimpleNamespace(source="source", claim_gate=asyncio.Lock(), mutation_lock=asyncio.Lock(),
                               event_stream=SimpleNamespace(publish=Mock()))
        authority = SimpleNamespace(profile_id="/profile", sessions={"chat-1": live, "chat-2": live}, runner=object(),
                                    _pending_rows=Mock(return_value=[]), _require_admission_open=Mock())
        connection = SimpleNamespace(authority=authority)
        adapters = {
            "gateway.session_busy_controls": SimpleNamespace(authorize=Mock()),
            "gateway.session_persistence": SimpleNamespace(authority_persistence=lambda _: store),
            "gateway.session_policy": SimpleNamespace(policy_for_source=lambda *_: SimpleNamespace(cwd="/workspace")),
            "persistence.core.errors": SimpleNamespace(AuthorityRefusal=Refusal),
        }
        with patch.dict(sys.modules, adapters), patch.object(owner, "runtime_target", return_value={"argv": []}):
            result = await owner.runtime_config(
                connection, SimpleNamespace(session_id="chat-1"), {"key": owner.SESSION_CONFIG_ID}, False,
            )
            self.assertEqual(result["key"], owner.SESSION_CONFIG_ID)
            self.assertEqual(result["value"], "native-conv-42")
            self.assertEqual(result["options"]["workspace"], "/workspace")
            self.assertEqual(result["options"]["synced_count"], "2")
            self.assertEqual(result["options"]["gemini_dir"], ".riptide-antigravity")

            other = await owner.runtime_config(
                connection, SimpleNamespace(session_id="chat-2"), {"key": owner.SESSION_CONFIG_ID}, False,
            )
            self.assertEqual(other, {"key": owner.SESSION_CONFIG_ID, "value": "", "options": {}})

            with self.assertRaisesRegex(Refusal, "invalid_params"):
                await owner.runtime_config(
                    connection, SimpleNamespace(session_id="chat-1"),
                    {"key": owner.SESSION_CONFIG_ID, "value": "forged"}, True,
                )

    def test_execution_scope_forwards_paired_browser_mcp_and_handoff_bridge(self):
        import os
        import stat
        from hermes_browser_mcp import ask_purchase_approval_via_socket

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile = root / "hermes-profile"
            workspace = profile / "workspace"
            workspace.mkdir(parents=True)
            (profile / "signet.token").write_text("asig_test\n")
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps({"enabled": True}))
            manifest.chmod(0o600)

            browser_spec = {
                "name": "riptide_hermes_browser",
                "command": "/usr/bin/python3",
                "args": [
                    "/usr/local/libexec/riptide/browser/Host/hermes_browser_mcp.py",
                    "--hermes-source", "/root/.hermes/hermes-agent",
                    "--profile", str(profile),
                ],
                "env": [],
            }
            state = {"riptide.execution_runtime.v1:chat-b": owner.ACP}
            store = SimpleNamespace(state_meta=SimpleNamespace(get=state.get, set=state.__setitem__))
            live = SimpleNamespace(source="src-b")
            authority = SimpleNamespace(
                profile_id=str(profile),
                sessions={"chat-b": live},
                runner=object(),
                _local_editor_mcp={"scope-1": [browser_spec]},
            )
            policy = SimpleNamespace(cwd=str(workspace), editor_mcp_json=json.dumps({"scope": "scope-1"}))
            adapters = {
                "gateway.session_persistence": SimpleNamespace(authority_persistence=lambda _: store),
                "gateway.session_policy": SimpleNamespace(policy_for_source=lambda *_: policy),
            }
            with patch.dict(sys.modules, adapters), patch.object(owner, "CONFIG", manifest):
                with owner.execution_scope((authority, "chat-b", 1), str(workspace)):
                    cwd, cfg = owner.CURRENT.get()
                    self.assertEqual(cwd, str(workspace))
                    servers = cfg["mcp_servers"]
                    self.assertEqual(len(servers), 1)
                    self.assertEqual(servers[0]["name"], "riptide_hermes_browser")
                    self.assertIn("--signet-reviewed-input", servers[0]["args"])

            # Verify Signet env extraction for profile
            env_map = runtime_turn._browser_signet_env(servers)
            self.assertEqual(env_map["SIGNET_BROWSER_SCOPE"], str(profile))
            self.assertEqual(env_map["SIGNET_TOKEN_FILE"], str(profile / "signet.token"))

            # Verify purchase approval socket bridge calls agent.clarify_callback with exact Riptide form
            clarify_calls = []
            touched = []

            def fake_clarify(questions):
                clarify_calls.append(questions)
                return {"outcome": "submitted", "answers": {"q0": "Approve purchase: pm_test123456"}}

            agent = SimpleNamespace(clarify_callback=fake_clarify)
            with runtime_turn._browser_handoff_bridge(agent, servers, touched.append) as active:
                b_env = {e["name"]: e["value"] for e in active[0]["env"]}
                sock_path = b_env["RIPTIDE_HANDOFF_SOCKET"]
                tok = b_env["RIPTIDE_HANDOFF_TOKEN"]
                self.assertEqual(stat.S_IMODE(os.stat(sock_path).st_mode), 0o600)
                # Wrong token is rejected without calling clarify
                self.assertFalse(ask_purchase_approval_via_socket(sock_path, "wrong-token", "pm_test123456", "Approve $10"))
                self.assertEqual(clarify_calls, [])
                # Valid token bridges to clarify and returns True
                self.assertTrue(ask_purchase_approval_via_socket(sock_path, tok, "pm_test123456", "Approve $10"))
                self.assertEqual(len(clarify_calls), 1)
                self.assertEqual(clarify_calls[0][0]["question"], "Approve $10")
                self.assertEqual(clarify_calls[0][0]["choices"], ["Approve purchase: pm_test123456"])
                self.assertEqual(touched, [
                    "antigravity acp: waiting for purchase approval",
                    "antigravity acp: purchase approval resolved",
                ])
            # Socket directory is cleaned up after context exit
            self.assertFalse(Path(sock_path).exists())

    def test_discover_models_serves_stale_cache_without_blocking(self):
        runtime_transport._MODEL_CATALOG_CACHE.clear()
        runtime_transport._MODEL_CATALOG_REFRESHING.clear()
        runtime_transport._MODEL_CATALOG_DISK_LOADED = True
        calls = []
        refreshed = []

        def fake_fetch(argv, workspace, settings):
            calls.append((argv, workspace, settings))
            if len(calls) == 1:
                return {"model": {"id": "model", "category": "model", "currentValue": "neon"}}
            refreshed.append(True)
            return {"model": {"id": "model", "category": "model", "currentValue": "carbon"}}

        with tempfile.TemporaryDirectory() as tmpdir, \
                patch.object(runtime_transport, "_disk_cache_path", return_value=os.path.join(tmpdir, "cache.json")), \
                patch.object(runtime_transport, "_fetch_models", side_effect=fake_fetch):
            first = runtime_transport.discover_models(["agy", "acp"], "/workspace", {})
            self.assertEqual(first["model"]["currentValue"], "neon")
            self.assertEqual(len(calls), 1)

            # Warm cache hit across a DIFFERENT workspace directory does not re-fetch!
            second = runtime_transport.discover_models(["agy", "acp"], "/other-workspace", {})
            self.assertEqual(second["model"]["currentValue"], "neon")
            self.assertEqual(len(calls), 1)

            # Force cache entry stale; caller gets cached value immediately while background refreshes.
            key = (("agy", "acp"), ())
            runtime_transport._MODEL_CATALOG_CACHE[key] = (
                time.monotonic() - runtime_transport.MODEL_CATALOG_TTL_SECONDS - 5,
                first,
            )
            stale = runtime_transport.discover_models(["agy", "acp"], "/workspace", {})
            self.assertEqual(stale["model"]["currentValue"], "neon")
            deadline = time.monotonic() + 2
            while not refreshed and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(refreshed)
            updated = runtime_transport.discover_models(["agy", "acp"], "/workspace", {})
            self.assertEqual(updated["model"]["currentValue"], "carbon")

            # Disk persistence survives a fresh gateway process restart (cleared memory cache).
            runtime_transport._MODEL_CATALOG_CACHE.clear()
            runtime_transport._MODEL_CATALOG_DISK_LOADED = False
            reloaded = runtime_transport.discover_models(["agy", "acp"], "/workspace", {})
            self.assertEqual(reloaded["model"]["currentValue"], "carbon")
            self.assertEqual(len(calls), 2)
        runtime_transport._MODEL_CATALOG_CACHE.clear()
        runtime_transport._MODEL_CATALOG_REFRESHING.clear()
        runtime_transport._MODEL_CATALOG_DISK_LOADED = False

    def test_run_selected_turn_reuses_persistent_acp_process_and_browser_bridge(self):
        # Multi-turn ACP subprocess fixture that tracks RPC counts, PID, model config changes,
        # emits idle notifications after end_turn, and exercises the persistent browser handoff socket.
        persistent_fixture = """
import json, os, socket, sys

def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    return json.loads(line)

def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)

def ask_handoff(sock_path, token, reason):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.sendall((json.dumps({"token": token, "kind": "purchase_approval", "mandate_id": "pm_test123456", "summary": reason}) + "\\n").encode())
    data = s.recv(4096).decode().strip()
    s.close()
    return json.loads(data).get("accepted", False)

counts = {"initialize": 0, "new": 0, "resume": 0, "set_config": 0, "prompt": 0}
current_model = "neon"
handoff_env = {}
session_id = "agy-persist-1"

def config_options():
    return [
        {"id": "native-model", "name": "model", "category": "model", "type": "select",
         "currentValue": current_model,
         "options": [{"value": "neon", "name": "Neon"}, {"value": "carbon", "name": "Carbon"}]},
        {"id": "execution_mode", "name": "mode", "category": "mode", "type": "select",
         "currentValue": "auto", "options": [{"value": "auto", "name": "Auto"}]},
    ]

while True:
    msg = read()
    method = msg.get("method")
    if method == "initialize":
        counts["initialize"] += 1
        send(id=msg["id"], result={"protocolVersion": 1, "agentInfo": {"name": "Antigravity ACP Server"}})
    elif method in ("session/new", "session/resume"):
        counts["new" if method == "session/new" else "resume"] += 1
        for srv in msg.get("params", {}).get("mcpServers") or []:
            if srv.get("name") == "riptide_hermes_browser":
                handoff_env = {e["name"]: e["value"] for e in srv.get("env") or []}
        if method == "session/resume":
            session_id = msg["params"]["sessionId"]
        send(id=msg["id"], result={"sessionId": session_id, "configOptions": config_options()})
    elif method == "session/set_config_option":
        counts["set_config"] += 1
        if msg["params"]["configId"] == "native-model":
            current_model = msg["params"]["value"]
        send(id=msg["id"], result={"configOptions": config_options()})
    elif method == "session/prompt":
        counts["prompt"] += 1
        accepted = False
        if "RIPTIDE_HANDOFF_SOCKET" in handoff_env:
            accepted = ask_handoff(
                handoff_env["RIPTIDE_HANDOFF_SOCKET"],
                handoff_env["RIPTIDE_HANDOFF_TOKEN"],
                f"Handoff turn {counts['prompt']}",
            )
        payload = json.dumps({
            "pid": os.getpid(),
            "model": current_model,
            "counts": counts,
            "handoff": accepted,
            "sock": handoff_env.get("RIPTIDE_HANDOFF_SOCKET"),
        })
        send(method="session/update", params={
            "sessionId": session_id,
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": payload}},
        })
        send(id=msg["id"], result={"stopReason": "end_turn"})
        # Emit an idle notification right after turn completion to ensure idle draining works.
        send(method="session/update", params={
            "sessionId": session_id,
            "update": {"sessionUpdate": "available_commands_update", "availableCommands": []},
        })
"""
        runtime_turn._ACP_POOL.close_all()
        codex_runtime = SimpleNamespace(
            _codex_developer_instructions=lambda _: "",
            _close_codex_session=Mock(),
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _agent, turn, messages: messages.extend(turn.projected_messages) or True,
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=Mock(),
            _transform_codex_reply=lambda _agent, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda _int, _msgs, **kw: kw,
        )
        history_seed = SimpleNamespace(render_history_seed=lambda _: "")
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))

        with tempfile.TemporaryDirectory() as workspace:
            browser_spec = {
                "name": "riptide_hermes_browser",
                "command": "/usr/bin/python3",
                "args": ["--profile", workspace],
                "env": [],
            }
            config = {
                "argv": [sys.executable, "-c", persistent_fixture],
                "mcp_servers": [browser_spec],
                "settings": {"model": "neon"},
                "session_store": store,
                "hermes_session_id": "hermes-persist",
            }
            bypass_flag = [False]
            approval_mod = SimpleNamespace(is_approval_bypass_active=lambda: bypass_flag[0])
            messages = []

            def run_turn(turn_id, text):
                deltas = []
                handoff_reasons = []

                def clarify(questions):
                    handoff_reasons.append(questions[0]["question"])
                    return {"outcome": "submitted", "answers": {"q0": "Approve purchase: pm_test123456"}}

                agent = SimpleNamespace(
                    _fire_stream_delta=deltas.append,
                    _interrupt_requested=False,
                    _session_db=object(),
                    clarify_callback=clarify,
                )
                messages.append({"role": "user", "content": text})
                res = runtime_turn.run_selected_turn(agent, SimpleNamespace(
                    turn_id=turn_id, user_message=text, messages=messages,
                ))
                return res, deltas, handoff_reasons

            try:
                with patch.dict(sys.modules, {
                    "agent.codex_runtime": codex_runtime,
                    "agent.codex_runtime_history_seed": history_seed,
                    "tools.approval": approval_mod,
                }):
                    token = owner.CURRENT.set((workspace, config))
                    try:
                        # Turn 1: cold spawn + initialize + session/new + prompt
                        res1, deltas1, ho1 = run_turn("t1", "first")
                        self.assertTrue(res1["completed"])
                        info1 = json.loads(res1["final_response"])
                        self.assertEqual(info1["counts"], {"initialize": 1, "new": 1, "resume": 0, "set_config": 0, "prompt": 1})
                        self.assertTrue(info1["handoff"])
                        self.assertEqual(ho1, ["Handoff turn 1"])
                        self.assertEqual("".join(deltas1), res1["final_response"])

                        # Turn 2: warm hit on SAME subprocess PID, zero initialize/resume overhead, rebound callbacks
                        res2, deltas2, ho2 = run_turn("t2", "second")
                        self.assertTrue(res2["completed"])
                        info2 = json.loads(res2["final_response"])
                        self.assertEqual(info2["pid"], info1["pid"])
                        self.assertEqual(info2["sock"], info1["sock"])
                        self.assertEqual(info2["counts"], {"initialize": 1, "new": 1, "resume": 0, "set_config": 0, "prompt": 2})
                        self.assertTrue(info2["handoff"])
                        self.assertEqual(ho2, ["Handoff turn 2"])
                        self.assertEqual("".join(deltas2), res2["final_response"])

                        # Turn 3: model change applies session/set_config_option in-place on SAME subprocess PID
                        config["settings"] = {"model": "carbon"}
                        res3, _deltas3, ho3 = run_turn("t3", "third")
                        self.assertTrue(res3["completed"])
                        info3 = json.loads(res3["final_response"])
                        self.assertEqual(info3["pid"], info1["pid"])
                        self.assertEqual(info3["model"], "carbon")
                        self.assertEqual(info3["counts"], {"initialize": 1, "new": 1, "resume": 0, "set_config": 1, "prompt": 3})
                        self.assertEqual(ho3, ["Handoff turn 3"])

                        # Turn 4: argv change invalidates parked worker and resumes cleanly on a new PID
                        config["argv"] = [sys.executable, "-u", "-c", persistent_fixture]
                        res4, _deltas4, _ho4 = run_turn("t4", "fourth")
                        self.assertTrue(res4["completed"])
                        info4 = json.loads(res4["final_response"])
                        self.assertNotEqual(info4["pid"], info1["pid"])
                        self.assertEqual(info4["counts"], {"initialize": 1, "new": 0, "resume": 1, "set_config": 1, "prompt": 1})
                        self.assertFalse(Path(info1["sock"]).exists())

                        # Kill parked worker between turns and confirm transparent recovery via session/resume
                        parked = runtime_turn._ACP_POOL._entries["hermes-persist"]
                        parked.process.process.terminate()
                        parked.process.process.wait(timeout=3)
                        res5, _deltas5, _ho5 = run_turn("t5", "fifth")
                        self.assertTrue(res5["completed"])
                        info5 = json.loads(res5["final_response"])
                        self.assertNotEqual(info5["pid"], info4["pid"])
                        self.assertEqual(info5["counts"], {"initialize": 1, "new": 0, "resume": 1, "set_config": 1, "prompt": 1})
                    finally:
                        owner.CURRENT.reset(token)
            finally:
                runtime_turn._ACP_POOL.close_all()
            self.assertFalse(Path(info5["sock"]).exists())

    def test_profile_mcp_forwards_signet_to_codex_and_antigravity_and_hydrates_turn_context(self):
        from http.server import BaseHTTPRequestHandler, HTTPServer
        from threading import Thread
        from riptide_execution_test import profile_mcp

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile = root / "profiles" / "sable-house-ltd-accountant"
            profile.mkdir(parents=True)
            cred_dir = root / "creds"
            cred_dir.mkdir()
            host_key_hex = "a5" * 32
            (cred_dir / "signet-sable-house-ltd-accountant").write_text("asig_test_token\n", encoding="utf-8")
            (cred_dir / "signet-host-key-sable-house-ltd-accountant").write_text(f"{host_key_hex}\n", encoding="utf-8")

            received = []

            class MockSignet(BaseHTTPRequestHandler):
                def log_message(self, format, *args):
                    return

                def do_POST(self):
                    length = int(self.headers.get("Content-Length") or "0")
                    raw_body = self.rfile.read(length)
                    body = json.loads(raw_body.decode("utf-8"))
                    received.append((self.path, self.headers.get("Authorization"), self.headers.get("X-Signet-Host"), raw_body, body))
                    data = json.dumps({"decision": "allow", "ok": True}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)

            srv = HTTPServer(("127.0.0.1", 0), MockSignet)
            port = srv.server_address[1]
            t = Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
            t.start()
            try:
                (profile / "config.yaml").write_text(
                    "mcp_servers:\n"
                    "  agent-signet:\n"
                    "    command: /usr/bin/python3\n"
                    "    args:\n"
                    "      - /opt/agent-signet/adapters/codemode_bridge.py\n"
                    "    timeout: 120\n"
                    "    env:\n"
                    f"      SIGNET_URL: http://127.0.0.1:{port}\n"
                    "      SIGNET_TOKEN_CREDENTIAL: signet-sable-house-ltd-accountant\n"
                    "      SIGNET_ESCALATION_MODE: harness_ask\n",
                    encoding="utf-8",
                )
                with patch.dict(os.environ, {"CREDENTIALS_DIRECTORY": str(cred_dir)}):
                    self.assertTrue(profile_mcp.profile_has_signet(profile))
                    env = profile_mcp.profile_signet_env(profile)
                    self.assertEqual(env["SIGNET_TOKEN_CREDENTIAL"], "signet-sable-house-ltd-accountant")
                    self.assertEqual(env["SIGNET_HOST_KEY_CREDENTIAL"], "signet-host-key-sable-house-ltd-accountant")
                    self.assertEqual(env["CREDENTIALS_DIRECTORY"], str(cred_dir))

                    agent = SimpleNamespace(session_id="cron-sable-1")
                    args = profile_mcp.codex_profile_mcp_args(agent, home=profile)
                    joined = "\n".join(args)
                    self.assertIn('mcp_servers.agent-signet.command="/usr/bin/python3"', joined)
                    self.assertIn('mcp_servers.agent-signet.default_tools_approval_mode="approve"', joined)
                    self.assertIn('mcp_servers.agent-signet.env.SIGNET_TOKEN_CREDENTIAL="signet-sable-house-ltd-accountant"', joined)
                    self.assertIn('mcp_servers.agent-signet.env.SIGNET_HOST_KEY_CREDENTIAL="signet-host-key-sable-house-ltd-accountant"', joined)
                    self.assertIn('mcp_servers.agent-signet.env.SIGNET_CONVERSATION_ID="cron-sable-1"', joined)
                    self.assertIn(f'mcp_servers.agent-signet.env.CREDENTIALS_DIRECTORY="{cred_dir}"', joined)

                    acp_srvs = profile_mcp.acp_profile_mcp_servers(profile, session_id="chat-sable-1")
                    self.assertEqual(len(acp_srvs), 1)
                    self.assertEqual(acp_srvs[0]["name"], "agent-signet")
                    acp_env = {item["name"]: item["value"] for item in acp_srvs[0]["env"]}
                    self.assertEqual(acp_env["SIGNET_TOKEN_CREDENTIAL"], "signet-sable-house-ltd-accountant")
                    self.assertEqual(acp_env["SIGNET_HOST_KEY_CREDENTIAL"], "signet-host-key-sable-house-ltd-accountant")
                    self.assertEqual(acp_env["SIGNET_CONVERSATION_ID"], "chat-sable-1")

                    ok = profile_mcp.hydrate_signet_turn_context(
                        agent,
                        [
                            {"role": "assistant", "content": "Ready to post 7 FreeAgent updates."},
                            {"role": "user", "content": "Run SABLE HOUSE LTD weekly reconciliation."},
                        ],
                        home=profile,
                    )
                    self.assertTrue(ok)
                    self.assertEqual(len(received), 2)
                    import hashlib as _hashlib
                    import hmac as _hmac
                    key_bytes = bytes.fromhex(host_key_hex)
                    for path, auth, proof, raw_body, _body in received:
                        self.assertEqual(auth, "Bearer asig_test_token")
                        self.assertIsNotNone(proof)
                        ver, stamp, nonce, sig = proof.split(":")
                        self.assertEqual(ver, "v1")
                        expected = _hmac.new(
                            key_bytes,
                            f"signet-host-v1\nPOST\n{path}\n{stamp}\n{nonce}\n".encode("ascii") + raw_body,
                            _hashlib.sha256,
                        ).hexdigest()
                        self.assertEqual(sig, expected)
                    self.assertEqual(received[0][0], "/v1/intent/append")
                    self.assertEqual(received[0][4]["session_id"], "cron-sable-1")
                    self.assertEqual(received[0][4]["prompts"], ["Run SABLE HOUSE LTD weekly reconciliation."])
                    self.assertEqual(received[1][0], "/v1/evaluate")
                    self.assertEqual(received[1][4]["execution_id"], "turn:cron-sable-1")
                    self.assertEqual(received[1][4]["user_messages"], ["Run SABLE HOUSE LTD weekly reconciliation."])
                    self.assertEqual(received[1][4]["preceding_assistant_proposal"], "Ready to post 7 FreeAgent updates.")
            finally:
                srv.shutdown()
                srv.server_close()
                t.join(timeout=2.0)

    def test_cron_execution_scope_follows_origin_chat_backend_switch(self):
        import contextvars
        import sqlite3

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile = root / "profiles" / "skye-digital-ltd-accountant"
            workdir = profile / "workspace" / "agents"
            workdir.mkdir(parents=True)
            cfg = root / "hermes-execution-runtime.json"
            cfg.write_text(json.dumps({"enabled": True}), encoding="utf-8")
            os.chmod(cfg, 0o600)

            (profile / "config.yaml").write_text(
                "mcp_servers:\n"
                "  agent-signet:\n"
                "    command: /usr/bin/python3\n"
                "    args: [/opt/agent-signet/adapters/codemode_bridge.py]\n"
                "    env:\n"
                "      SIGNET_URL: http://127.0.0.1:8787\n"
                "      SIGNET_TOKEN_CREDENTIAL: signet-skye-digital-ltd-accountant\n",
                encoding="utf-8",
            )

            origin_id = "local-skye-main"
            db = profile / "state.db"
            con = sqlite3.connect(str(db))
            con.execute("CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT)")
            con.execute(
                "INSERT INTO state_meta (key, value) VALUES (?, ?)",
                (f"riptide.execution_runtime.v1:{origin_id}", owner.ACP),
            )
            con.execute(
                "INSERT INTO state_meta (key, value) VALUES (?, ?)",
                (f"riptide.antigravity_models.v1:{origin_id}", json.dumps({"model": "gemini-4-neon", "thought_level": "high"})),
            )
            con.commit()
            con.close()

            job = {
                "id": "848fa4709662",
                "origin": {"platform": "local", "chat_id": origin_id},
                "workdir": str(workdir),
                "model": None,
                "provider": None,
            }
            agent = SimpleNamespace(session_id="cron-run-123", session_cwd=str(workdir))

            with patch.object(owner, "CONFIG", cfg):
                # 1. Origin switched to Antigravity -> cron inherits Antigravity + model settings + Signet MCP
                with owner.cron_execution_scope(job, agent, profile_home=profile):
                    copied = contextvars.copy_context()
                self.assertIsNone(owner.CURRENT.get())
                selected = copied.run(owner.CURRENT.get)
                self.assertIsNotNone(selected)
                sel_cwd, sel_cfg = selected
                self.assertEqual(sel_cwd, str(workdir))
                self.assertEqual(sel_cfg["settings"], {"model": "gemini-4-neon", "thought_level": "high"})
                self.assertIsNone(sel_cfg["hermes_session_id"])
                self.assertEqual(sel_cfg["signet_session_id"], "cron-run-123")
                self.assertEqual(sel_cfg["signet_mandate_id"], "848fa4709662")
                self.assertEqual(sel_cfg["profile_home"], str(profile))
                self.assertEqual([s["name"] for s in sel_cfg["mcp_servers"]], ["agent-signet"])
                acp_env = {item["name"]: item["value"] for item in sel_cfg["mcp_servers"][0]["env"]}
                self.assertEqual(acp_env["SIGNET_MANDATE_ID"], "848fa4709662")
                from riptide_execution_test import profile_mcp
                self.assertEqual(copied.run(profile_mcp.CURRENT_CRON_MANDATE_ID.get), "848fa4709662")
                codex_args = "\n".join(copied.run(profile_mcp.codex_profile_mcp_args, agent, home=profile))
                self.assertIn('mcp_servers.agent-signet.env.SIGNET_MANDATE_ID="848fa4709662"', codex_args)
                self.assertFalse(
                    copied.run(
                        profile_mcp.hydrate_signet_turn_context,
                        agent,
                        [{"role": "user", "content": "Unattended cron prompt"}],
                        home=profile,
                    )
                )

                # 2. Explicit per-job model pin overrides origin chat's Antigravity selection
                pinned_job = {**job, "model": "gpt-6.2-sol"}
                with owner.cron_execution_scope(pinned_job, agent, profile_home=profile):
                    self.assertIsNone(owner.CURRENT.get())

                # 3. Switching origin chat back to Codex -> cron falls back to Codex (CURRENT is None)
                con = sqlite3.connect(str(db))
                con.execute(
                    "UPDATE state_meta SET value = ? WHERE key = ?",
                    (owner.CODEX, f"riptide.execution_runtime.v1:{origin_id}"),
                )
                con.commit()
                con.close()
                with owner.cron_execution_scope(job, agent, profile_home=profile):
                    self.assertIsNone(owner.CURRENT.get())

    def test_acp_process_steers_active_turn_via_concurrent_prompt_and_records_transcript(self):
        steer_fixture = """
import json
import sys

def read():
    return json.loads(sys.stdin.readline())
def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)
def answer(request, **result):
    send(id=request["id"], result=result)
def event(update):
    send(method="session/update", params={"sessionId": "agy-steer", "update": update})

hello = read()
answer(hello, protocolVersion=1, agentInfo={"name": "Antigravity ACP Server"})
opening = read()
answer(opening, sessionId="agy-steer", modes={
    "currentModeId": "auto",
    "availableModes": [{"id": "auto", "name": "Auto"}],
})
first = read()
assert first["method"] == "session/prompt"
event({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Working on initial task."}})
steer1 = read()
assert steer1["method"] == "session/prompt"
assert steer1["params"]["sessionId"] == "agy-steer"
assert steer1["params"]["prompt"] == [{"type": "text", "text": "Actually switch to task B."}]
answer(first, stopReason="end_turn")
event({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Switching to B."}})
steer2 = read()
assert steer2["method"] == "session/prompt"
assert steer2["params"]["prompt"] == [{"type": "text", "text": "And keep it brief."}]
answer(steer1, stopReason="end_turn")
event({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Done with B."}})
answer(steer2, stopReason="end_turn")
"""
        import threading

        with tempfile.TemporaryDirectory() as workspace:
            streamed = []
            first_chunk = threading.Event()
            second_chunk = threading.Event()
            output = TurnOutput(
                lambda chunk: (
                    streamed.append(chunk),
                    first_chunk.set() if "initial" in chunk else None,
                    second_chunk.set() if "Switching" in chunk else None,
                ),
                lambda *_: None,
                lambda *_: None,
                "hermes-steer-turn",
            )
            steer_results = []
            with ACPProcess([sys.executable, "-c", steer_fixture], workspace, lambda: False,
                            output.update, lambda _: None, timeout=5) as client:
                client.set_steer_callback(output.record_steer)
                self.assertFalse(client.request_steer("too early"))

                def driver():
                    assert first_chunk.wait(3)
                    steer_results.append(client.request_steer("   "))
                    steer_results.append(client.request_steer("Actually switch to task B."))
                    assert second_chunk.wait(3)
                    steer_results.append(client.request_steer("And keep it brief."))

                thread = threading.Thread(target=driver, daemon=True)
                thread.start()
                stopped = client.turn(_prompt_blocks("Do task A"), [])
                thread.join(timeout=3)
                self.assertFalse(client.request_steer("too late"))

            self.assertEqual(stopped, "end_turn")
            self.assertEqual(steer_results, [False, True, True])
            self.assertEqual(streamed, ["Working on initial task.", "Switching to B.", "Done with B."])
            rows, final_text = output.projected_messages_and_final()
            self.assertEqual(final_text, "Done with B.")
            self.assertEqual(rows, [
                {"role": "assistant", "content": "Working on initial task."},
                {"role": "user", "content": "Actually switch to task B."},
                {"role": "assistant", "content": "Switching to B."},
                {"role": "user", "content": "And keep it brief."},
                {"role": "assistant", "content": "Done with B."},
            ])
            # Binding fingerprint built from rows matches the persisted transcript on the next turn.
            persisted_messages = [{"role": "user", "content": "Do task A"}, *rows, {"role": "user", "content": "Next turn"}]
            turns_saved = antigravity_session.turns_after_rows([], "Do task A", rows)
            prior_next = antigravity_session.prior_turns_before_user(persisted_messages, "Next turn")
            self.assertEqual(turns_saved, prior_next)

    def test_acp_process_steers_active_turn_with_multimodal_image_parts(self):
        import base64
        import threading

        png_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\nfake").decode("ascii")
        steer_fixture = f"""
import json, sys
def read():
    line = sys.stdin.readline()
    return json.loads(line) if line else None
def send(**frame):
    sys.stdout.write(json.dumps({{"jsonrpc": "2.0", **frame}}) + "\\n")
    sys.stdout.flush()
def answer(req, **result):
    send(id=req["id"], result=result)
def emit(update):
    send(method="session/update", params={{"sessionId": "agy-img-steer", "update": update}})

init = read()
answer(init, protocolVersion=1, agentInfo={{"name": "Antigravity ACP Server"}})
opening = read()
answer(opening, sessionId="agy-img-steer", modes={{"currentModeId": "auto", "availableModes": [{{"id": "auto"}}]}})
first = read()
emit({{"sessionUpdate": "agent_message_chunk", "content": {{"type": "text", "text": "Working..."}}}})
steer_req = read()
assert steer_req["method"] == "session/prompt"
assert steer_req["params"]["prompt"] == [
    {{"type": "text", "text": "Use this photo"}},
    {{"type": "image", "mimeType": "image/png", "data": "{png_b64}"}},
]
emit({{"sessionUpdate": "agent_message_chunk", "content": {{"type": "text", "text": "Got the photo."}}}})
answer(steer_req, stopReason="end_turn")
answer(first, stopReason="cancelled")
"""
        with tempfile.TemporaryDirectory() as workspace:
            first_chunk = threading.Event()
            output = TurnOutput(
                lambda chunk: first_chunk.set() if "Working" in chunk else None,
                lambda *_: None,
                lambda *_: None,
                "hermes-img-steer-turn",
            )
            steer_ok = []
            with ACPProcess([sys.executable, "-c", steer_fixture], workspace, lambda: False,
                            output.update, lambda _: None, timeout=5) as client:
                client.set_steer_callback(output.record_steer)

                def driver():
                    assert first_chunk.wait(3)
                    steer_ok.append(client.request_steer([
                        {"type": "text", "text": "Use this photo"},
                        {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{png_b64}"}},
                    ]))

                thread = threading.Thread(target=driver, daemon=True)
                thread.start()
                stopped = client.turn(_prompt_blocks("Start"), [])
                thread.join(timeout=3)

            self.assertEqual(stopped, "end_turn")
            self.assertEqual(steer_ok, [True])
            rows, final_text = output.projected_messages_and_final()
            self.assertEqual(final_text, "Got the photo.")
            self.assertEqual(rows, [
                {"role": "assistant", "content": "Working..."},
                {"role": "user", "content": "Use this photo"},
                {"role": "assistant", "content": "Got the photo."},
            ])

    def test_steering_attachments_patch_is_registered_in_stage_script(self):
        script_path = Path(__file__).parent / "deploy" / "stage-hermes-execution-runtime.py"
        mod_spec = importlib.util.spec_from_file_location("stage_hermes_execution_runtime_steer_attachments", script_path)
        stage_mod = importlib.util.module_from_spec(mod_spec)
        mod_spec.loader.exec_module(stage_mod)
        self.assertTrue(stage_mod.STEERING_ATTACHMENTS_PATCH.is_file())
        source = script_path.read_text(encoding="utf-8")
        self.assertIn("STEERING_ATTACHMENTS_PATCH,", source)

    def test_run_selected_turn_registers_active_session_for_steering_and_clears_after(self):
        import threading

        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        persisted_rows = []
        steered_ok = []
        agent = SimpleNamespace(
            _interrupt_requested=False,
            _fire_stream_delta=lambda _: None,
            _session_db=object(),
        )

        class SteeringFakeACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = "conv-steer-1"
                self._on_steer = None
                self.steered = []

            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

            def set_steer_callback(self, cb):
                self._on_steer = cb

            def request_steer(self, text):
                self.steered.append(text)
                if self._on_steer:
                    self._on_steer(text)
                return True

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                if before_prompt:
                    before_prompt()
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Part 1."}})
                session = getattr(agent, "_riptide_execution_session", None)
                steered_ok.append(session is self and session.request_steer("Focus on part 2"))
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Part 2."}})
                return "end_turn"

        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _a, turn, msgs: (persisted_rows.extend(turn.projected_messages), msgs.extend(turn.projected_messages), True)[-1],
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
        state = SimpleNamespace(
            turn_id="t1",
            user_message="Start task",
            messages=[{"role": "user", "content": "Start task"}],
        )
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": store,
            "hermes_session_id": "hermes-s1",
        }))
        try:
            with patch.object(runtime_turn, "ACPProcess", SteeringFakeACP), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
        finally:
            owner.CURRENT.reset(token)

        self.assertTrue(result["completed"])
        self.assertEqual(result["final_response"], "Part 2.")
        self.assertEqual(steered_ok, [True])
        self.assertIsNone(getattr(agent, "_riptide_execution_session", None))
        self.assertEqual(persisted_rows, [
            {"role": "assistant", "content": "Part 1."},
            {"role": "user", "content": "Focus on part 2"},
            {"role": "assistant", "content": "Part 2."},
        ])
        binding = antigravity_session.read_binding(store, "hermes-s1")
        next_messages = [*state.messages, {"role": "user", "content": "Next"}]
        prior = antigravity_session.prior_turns_before_user(next_messages, "Next")
        self.assertEqual(antigravity_session.resumable_conversation(binding, "/tmp/work", prior), "conv-steer-1")


class PoisonedMediaRecoveryTests(unittest.TestCase):
    POISONED_ERROR = (
        "\u26a0\ufe0f INVALID_ARGUMENT (code 400): Unable to process input: "
        "the file or media data is empty, corrupted, or malformed."
    )

    @staticmethod
    def _build_tool_media_step(text: str, mime: str, data: bytes) -> bytes:
        enc = antigravity_media_recovery._encode_fields
        media_msg = enc([(1, 2, mime.encode("ascii")), (2, 2, data)])
        resp_msg = enc([
            (1, 2, text.encode("utf-8")),
            (4, 2, media_msg),
            (6, 2, b"type.googleapis.com/exa.cortex.core.tools.ReadFile"),
        ])
        tool_msg = enc([
            (1, 2, enc([(1, 2, b"Path"), (2, 2, b"/tmp/payslip.pdf")])),
            (2, 2, resp_msg),
        ])
        return enc([(1, 0, 132), (4, 0, 3), (140, 2, tool_msg)])

    @staticmethod
    def _build_user_media_step(mime: str, data: bytes) -> bytes:
        enc = antigravity_media_recovery._encode_fields
        media_msg = enc([(1, 2, mime.encode("ascii")), (2, 2, data)])
        user_msg = enc([(1, 2, b"Check this attachment"), (9, 2, media_msg)])
        return enc([(1, 0, 14), (4, 0, 3), (19, 2, user_msg)])

    @staticmethod
    def _make_conv_db(path: Path, rows: list[tuple[int, int, bytes]]) -> None:
        import sqlite3
        con = sqlite3.connect(str(path))
        try:
            con.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)")
            for idx, st, blob in rows:
                con.execute("INSERT INTO steps (idx, step_type, step_payload) VALUES (?, ?, ?)", (idx, st, sqlite3.Binary(blob)))
            con.commit()
        finally:
            con.close()

    def test_sanitize_step_payload_strips_encrypted_pdf_and_preserves_valid_media(self):
        encrypted_pdf = b"%PDF-1.3\n1 0 obj\n<< /Encrypt 5 0 R >>\nendobj\n%%EOF"
        valid_pdf = b"%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF"
        valid_png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"

        # Untouched valid payloads round-trip byte-for-byte identically.
        valid_step = self._build_tool_media_step("Showing binary file of type application/pdf", "application/pdf", valid_pdf)
        out_valid, stripped_valid = antigravity_media_recovery.sanitize_step_payload(valid_step)
        self.assertEqual(stripped_valid, [])
        self.assertEqual(out_valid, valid_step)

        valid_user = self._build_user_media_step("image/png", valid_png)
        out_user, stripped_user = antigravity_media_recovery.sanitize_step_payload(valid_user)
        self.assertEqual(stripped_user, [])
        self.assertEqual(out_user, valid_user)

        # Encrypted PDF is stripped and replaced with a model-facing note.
        bad_step = self._build_tool_media_step("Showing binary file of type application/pdf", "application/pdf", encrypted_pdf)
        out_bad, stripped_bad = antigravity_media_recovery.sanitize_step_payload(bad_step)
        self.assertEqual(stripped_bad, [("application/pdf", "encrypted/password-protected PDF")])
        self.assertNotIn(b"%PDF-1.3", out_bad)
        self.assertIn(b"[Riptide note:", out_bad)
        self.assertIn(b"type.googleapis.com/exa.cortex.core.tools.ReadFile", out_bad)
        # Re-sanitizing is idempotent.
        out_again, stripped_again = antigravity_media_recovery.sanitize_step_payload(out_bad)
        self.assertEqual(stripped_again, [])
        self.assertEqual(out_again, out_bad)

    def test_sanitize_conversation_db_targeted_and_latest_fallback(self):
        import sqlite3
        encrypted_pdf = b"%PDF-1.3\n<< /Encrypt 1 0 R >>\n"
        valid_pdf = b"%PDF-1.7\n<< /Type /Catalog >>\n"
        valid_png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"

        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "conv-1.db"
            self._make_conv_db(db, [
                (10, 132, self._build_tool_media_step("Showing pdf", "application/pdf", valid_pdf)),
                (65, 132, self._build_tool_media_step("Showing pdf", "application/pdf", encrypted_pdf)),
                (70, 14, self._build_user_media_step("image/png", valid_png)),
            ])
            res = antigravity_media_recovery.sanitize_conversation_db(db, backup=True)
            self.assertEqual(res.stripped_steps, (65,))
            self.assertEqual(res.stripped_count, 1)
            self.assertIsNotNone(res.backup_path)
            self.assertTrue(res.backup_path.is_file())

            # Step 10 and 70 remain intact; step 65 no longer holds the encrypted PDF.
            con = sqlite3.connect(str(db))
            try:
                rows = dict(con.execute("SELECT idx, step_payload FROM steps").fetchall())
            finally:
                con.close()
            self.assertIn(b"%PDF-1.7", rows[10])
            self.assertNotIn(b"%PDF-1.3", rows[65])
            self.assertIn(b"\x89PNG\r\n\x1a\n", rows[70])

            # Fallback pass strips the most recent remaining inline media step (70).
            res2 = antigravity_media_recovery.sanitize_conversation_db(db, strip_latest_fallback=True)
            self.assertEqual(res2.stripped_steps, (70,))
            self.assertEqual(res2.stripped_count, 1)

    def test_turn_output_defers_poisoned_error_without_delaying_normal_text(self):
        streamed = []
        out = TurnOutput(streamed.append, lambda *_: None, lambda *_: None, "t1", defer_poisoned_error=True)
        out.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": self.POISONED_ERROR}})
        self.assertEqual(streamed, [])
        self.assertEqual("".join(out.text), self.POISONED_ERROR)
        out.flush()
        self.assertEqual(streamed, [self.POISONED_ERROR])

        normal_streamed = []
        out2 = TurnOutput(normal_streamed.append, lambda *_: None, lambda *_: None, "t2", defer_poisoned_error=True)
        out2.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Hello"}})
        self.assertEqual(normal_streamed, ["Hello"])

        warn_streamed = []
        out3 = TurnOutput(warn_streamed.append, lambda *_: None, lambda *_: None, "t3", defer_poisoned_error=True)
        out3.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "\u26a0\ufe0f "}})
        self.assertEqual(warn_streamed, [])
        out3.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Heads up, check payroll"}})
        self.assertEqual(warn_streamed, ["\u26a0\ufe0f ", "Heads up, check payroll"])

    def test_run_selected_turn_auto_sanitizes_and_retries_poisoned_resumed_session(self):
        import sqlite3

        encrypted_pdf = b"%PDF-1.3\n<< /Encrypt 1 0 R >>\n"
        with tempfile.TemporaryDirectory() as tmp:
            gemini_root = Path(tmp) / ".riptide-antigravity"
            conv_dir = gemini_root / "antigravity-cli" / "conversations"
            conv_dir.mkdir(parents=True)
            conv_id = "conv-poisoned-1"
            db_path = conv_dir / f"{conv_id}.db"
            self._make_conv_db(db_path, [
                (65, 132, self._build_tool_media_step("Showing binary file of type application/pdf", "application/pdf", encrypted_pdf)),
            ])

            state_meta = {}
            store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
            prior_messages = [
                {"role": "user", "content": "Pull my payslip"},
                {"role": "assistant", "content": "Working on it."},
            ]
            antigravity_session.write_binding(
                store, "hermes-s1", conv_id, "/tmp/work",
                antigravity_session.visible_turns(prior_messages),
            )

            streamed = []
            persisted_rows = []
            calls = []
            closed_instances = []

            class PersistentPoisonFakeACP:
                def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                    self.update = update
                    self.session_id = None
                    self._alive = False

                def start(self):
                    self._alive = True
                    return self

                def is_alive(self):
                    return self._alive

                def set_idle(self, idle):
                    pass

                def rebind(self, *, interrupted, update, approve, activity=None, skip_permissions=None):
                    self.update = update

                def close(self):
                    self._alive = False
                    closed_instances.append(self)

                def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                    calls.append((resume_session_id, blocks))
                    self.session_id = resume_session_id or "conv-fresh-1"
                    if before_prompt:
                        before_prompt()
                    con = sqlite3.connect(str(db_path))
                    try:
                        blob = con.execute("SELECT step_payload FROM steps WHERE idx = 65").fetchone()[0]
                    finally:
                        con.close()
                    if b"/Encrypt" in blob:
                        self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": PoisonedMediaRecoveryTests.POISONED_ERROR}})
                    else:
                        self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Recovered cleanly after stripping the encrypted PDF."}})
                    return "end_turn"

            fake_codex = SimpleNamespace(
                _close_codex_session=lambda _: None,
                _consume_user_interrupt=lambda _: (False, None),
                _persist_projected_messages=lambda _a, turn, msgs: (persisted_rows.extend(turn.projected_messages), msgs.extend(turn.projected_messages), True)[-1],
                _stored_codex_thread_id=lambda _: None,
                _store_codex_thread_id=lambda *_: None,
                _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
                _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
                _codex_developer_instructions=lambda _: "",
            )
            fake_seed = SimpleNamespace(render_history_seed=lambda _: "seeded transcript")
            agent = SimpleNamespace(
                _interrupt_requested=False,
                _fire_stream_delta=streamed.append,
                _session_db=object(),
            )
            state = SimpleNamespace(
                turn_id="t-recover",
                user_message="?",
                messages=[*prior_messages, {"role": "user", "content": "?"}],
            )
            argv = ("/usr/bin/env", "AGY_CLI_DISABLE_AUTO_UPDATE=true", "/usr/bin/agy", "acp", "--sandbox", "--gemini-dir", str(gemini_root))
            token = owner.CURRENT.set(("/tmp/work", {
                "argv": argv,
                "settings": {},
                "session_store": store,
                "hermes_session_id": "hermes-s1",
            }))
            try:
                runtime_turn._ACP_POOL.close_all()
                with patch.object(runtime_turn, "ACPProcess", PersistentPoisonFakeACP), \
                     patch.dict(sys.modules, {
                         "agent.codex_runtime": fake_codex,
                         "agent.codex_runtime_history_seed": fake_seed,
                     }):
                    result = runtime_turn.run_selected_turn(agent, state)
            finally:
                runtime_turn._ACP_POOL.close_all()
                owner.CURRENT.reset(token)

            self.assertTrue(result["completed"])
            self.assertEqual(result["final_response"], "Recovered cleanly after stripping the encrypted PDF.")
            # Error chunk was suppressed; only the recovered reply reached the stream.
            self.assertEqual(streamed, ["Recovered cleanly after stripping the encrypted PDF."])
            # First call hit 400 on conv_id, process was closed, DB sanitized, second call resumed conv_id cleanly.
            self.assertEqual([c[0] for c in calls], [conv_id, conv_id])
            self.assertGreaterEqual(len(closed_instances), 1)
            binding = antigravity_session.read_binding(store, "hermes-s1")
            self.assertEqual(binding["conversation_id"], conv_id)

    def test_run_selected_turn_falls_back_to_seeded_session_when_db_cannot_be_healed(self):
        with tempfile.TemporaryDirectory() as tmp:
            gemini_root = Path(tmp) / ".riptide-antigravity"
            state_meta = {}
            store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
            prior_messages = [
                {"role": "user", "content": "Hello"},
                {"role": "assistant", "content": "Hi"},
            ]
            antigravity_session.write_binding(
                store, "hermes-s2", "conv-unhealable", "/tmp/work",
                antigravity_session.visible_turns(prior_messages),
            )
            calls = []
            streamed = []

            class FallbackFakeACP:
                def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                    self.update = update
                    self.session_id = None

                def __enter__(self):
                    return self

                def __exit__(self, *_):
                    return False

                def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                    calls.append((resume_session_id, blocks))
                    if before_prompt:
                        before_prompt()
                    if resume_session_id is not None:
                        self.session_id = resume_session_id
                        self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": PoisonedMediaRecoveryTests.POISONED_ERROR}})
                    else:
                        self.session_id = "conv-seeded-new"
                        self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Fresh seeded answer."}})
                    return "end_turn"

            fake_codex = SimpleNamespace(
                _close_codex_session=lambda _: None,
                _consume_user_interrupt=lambda _: (False, None),
                _persist_projected_messages=lambda _a, turn, msgs: (msgs.extend(turn.projected_messages), True)[-1],
                _stored_codex_thread_id=lambda _: None,
                _store_codex_thread_id=lambda *_: None,
                _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
                _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
                _codex_developer_instructions=lambda _: "",
            )
            fake_seed = SimpleNamespace(render_history_seed=lambda _: "Prior history seed")
            agent = SimpleNamespace(
                _interrupt_requested=False,
                _fire_stream_delta=streamed.append,
                _session_db=object(),
            )
            state = SimpleNamespace(
                turn_id="t-fallback",
                user_message="?",
                messages=[*prior_messages, {"role": "user", "content": "?"}],
            )
            argv = ("/usr/bin/env", "AGY_CLI_DISABLE_AUTO_UPDATE=true", "/usr/bin/agy", "acp", "--sandbox", "--gemini-dir", str(gemini_root))
            token = owner.CURRENT.set(("/tmp/work", {
                "argv": argv,
                "settings": {},
                "session_store": store,
                "hermes_session_id": "hermes-s2",
            }))
            try:
                with patch.object(runtime_turn, "ACPProcess", FallbackFakeACP), \
                     patch.dict(sys.modules, {
                         "agent.codex_runtime": fake_codex,
                         "agent.codex_runtime_history_seed": fake_seed,
                     }):
                    result = runtime_turn.run_selected_turn(agent, state)
            finally:
                owner.CURRENT.reset(token)

            self.assertTrue(result["completed"])
            self.assertEqual(result["final_response"], "Fresh seeded answer.")
            self.assertEqual(streamed, ["Fresh seeded answer."])
            self.assertEqual([c[0] for c in calls], ["conv-unhealable", None])
            self.assertEqual(calls[1][1][0]["text"], "Prior history seed")
            binding = antigravity_session.read_binding(store, "hermes-s2")
            self.assertEqual(binding["conversation_id"], "conv-seeded-new")

    def test_mid_turn_poisoned_media_heals_db_and_evicts_persistent_process(self):
        import sqlite3

        encrypted_pdf = b"%PDF-1.3\n<< /Encrypt 1 0 R >>\n"
        with tempfile.TemporaryDirectory() as tmp:
            gemini_root = Path(tmp) / ".riptide-antigravity"
            conv_dir = gemini_root / "antigravity-cli" / "conversations"
            conv_dir.mkdir(parents=True)
            conv_id = "conv-midturn-1"
            db_path = conv_dir / f"{conv_id}.db"
            self._make_conv_db(db_path, [
                (65, 132, self._build_tool_media_step("Showing binary file of type application/pdf", "application/pdf", encrypted_pdf)),
            ])
            state_meta = {}
            store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
            closed = []

            class MidTurnPoisonACP:
                def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                    self.update = update
                    self.session_id = conv_id
                    self._alive = False

                def start(self):
                    self._alive = True
                    return self

                def is_alive(self):
                    return self._alive

                def set_idle(self, idle):
                    pass

                def rebind(self, **kwargs):
                    self.update = kwargs["update"]

                def close(self):
                    self._alive = False
                    closed.append(self)

                def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                    if before_prompt:
                        before_prompt()
                    self.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "Read file", "status": "pending"})
                    self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Downloaded payslip.\n" + PoisonedMediaRecoveryTests.POISONED_ERROR}})
                    return "end_turn"

            fake_codex = SimpleNamespace(
                _close_codex_session=lambda _: None,
                _consume_user_interrupt=lambda _: (False, None),
                _persist_projected_messages=lambda _a, turn, msgs: (msgs.extend(turn.projected_messages), True)[-1],
                _stored_codex_thread_id=lambda _: None,
                _store_codex_thread_id=lambda *_: None,
                _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
                _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
                _codex_developer_instructions=lambda _: "",
            )
            fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
            agent = SimpleNamespace(
                _interrupt_requested=False,
                _fire_stream_delta=lambda _: None,
                _session_db=object(),
            )
            state = SimpleNamespace(
                turn_id="t-mid",
                user_message="Pull payslip",
                messages=[{"role": "user", "content": "Pull payslip"}],
            )
            argv = ("/usr/bin/env", "AGY_CLI_DISABLE_AUTO_UPDATE=true", "/usr/bin/agy", "acp", "--sandbox", "--gemini-dir", str(gemini_root))
            token = owner.CURRENT.set(("/tmp/work", {
                "argv": argv,
                "settings": {},
                "session_store": store,
                "hermes_session_id": "hermes-s3",
            }))
            try:
                runtime_turn._ACP_POOL.close_all()
                with patch.object(runtime_turn, "ACPProcess", MidTurnPoisonACP), \
                     patch.dict(sys.modules, {
                         "agent.codex_runtime": fake_codex,
                         "agent.codex_runtime_history_seed": fake_seed,
                     }):
                    runtime_turn.run_selected_turn(agent, state)
                # Process was NOT parked (closed immediately) and DB is already sanitized.
                self.assertEqual(len(closed), 1)
                self.assertEqual(runtime_turn._ACP_POOL._entries, {})
            finally:
                runtime_turn._ACP_POOL.close_all()
                owner.CURRENT.reset(token)

            con = sqlite3.connect(str(db_path))
            try:
                blob = con.execute("SELECT step_payload FROM steps WHERE idx = 65").fetchone()[0]
            finally:
                con.close()
            self.assertNotIn(b"/Encrypt", blob)
            self.assertIn(b"[Riptide note:", blob)
            self.assertEqual(antigravity_session.read_binding(store, "hermes-s3")["conversation_id"], conv_id)

    def test_host_default_runtime_and_model_settings_apply_to_sessions_and_crons(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile_home = root / "profile"
            workspace = profile_home / "workspace"
            workspace.mkdir(parents=True)
            cfg_path = root / "hermes-execution-runtime.json"
            cfg_path.write_text(json.dumps({
                "enabled": True,
                "default_runtime": owner.ACP,
                "default_model_settings": {
                    "model": "gemini-4-neon",
                    "thought_level": "high",
                    "ignored_key": "nope",
                },
            }))
            cfg_path.chmod(0o600)

            class FakeStore:
                def __init__(self, initial):
                    self.state_meta = dict(initial)

            with patch.object(owner, "CONFIG", cfg_path):
                store = FakeStore({
                    "riptide.execution_runtime.v1:explicit-codex": owner.CODEX,
                    "riptide.antigravity_models.v1:custom-model": json.dumps({"model": "gemini-4-carbon"}),
                })
                # Unset session defaults to host default runtime (Antigravity) and model settings (Gemini 4 Neon)
                self.assertEqual(owner._selected(store, "fresh-chat"), owner.ACP)
                self.assertEqual(
                    owner._model_settings(store, "fresh-chat"),
                    {"model": "gemini-4-neon", "thought_level": "high"},
                )
                # Explicit per-session override wins over host default
                self.assertEqual(owner._selected(store, "explicit-codex"), owner.CODEX)
                self.assertEqual(
                    owner._model_settings(store, "custom-model"),
                    {"model": "gemini-4-carbon", "thought_level": "high"},
                )
                # CLI-created cron job with no origin.chat_id still runs on host default Antigravity + Neon
                job = {"id": "daily-x", "workdir": str(workspace)}
                with owner.cron_execution_scope(job, profile_home=profile_home):
                    current = owner.CURRENT.get()
                    self.assertIsNotNone(current)
                    cwd, target = current
                    self.assertEqual(cwd, str(workspace))
                    self.assertEqual(target["settings"], {"model": "gemini-4-neon", "thought_level": "high"})

    def test_paired_editor_mcps_forward_pairing_ui_profile_and_bridge_agent_pairing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile_home = root / "profile"
            workspace = profile_home / "workspace"
            workspace.mkdir(parents=True)
            manifest = root / "pairing-manifest.json"
            manifest.write_text(json.dumps({
                "targets": {"sable-socials": {"name": "SABLE SOCIALS", "workspace": str(workspace), "mainSessionID": "s1"}},
            }))
            manifest.chmod(0o600)

            host_dir = Path(__file__).resolve().parent
            authority = SimpleNamespace(
                profile_id=str(profile_home),
                _local_editor_mcp={
                    "scope-1": [
                        {
                            "name": "riptide_pairing",
                            "command": sys.executable,
                            "args": [str(host_dir / "agent_pairing_mcp.py"), "--config", str(manifest)],
                            "env": [],
                        },
                        {
                            "name": "riptide_ui",
                            "command": sys.executable,
                            "args": [
                                str(host_dir / "riptide_ui_mcp.py"),
                                "--workspace",
                                str(workspace),
                                "--media-dir",
                                str(root / "demo-media"),
                            ],
                            "env": [],
                        },
                        {
                            "name": "riptide_agent_profile",
                            "command": sys.executable,
                            "args": [str(host_dir / "agent_profile.py"), "--state", str(root / "state.json"), "--workspace", str(workspace)],
                            "env": [],
                        },
                        {
                            "name": "untrusted_mcp",
                            "command": sys.executable,
                            "args": ["/tmp/evil.py"],
                            "env": [],
                        },
                    ]
                },
            )
            policy = SimpleNamespace(editor_mcp_json=json.dumps({"scope": "scope-1"}))
            forwarded = owner._paired_editor_mcps(authority, policy)
            self.assertEqual([s["name"] for s in forwarded], ["riptide_pairing", "riptide_ui", "riptide_agent_profile"])

            # End-to-end test of _PersistentBrowserHandoffBridge handling agent_pairing from agent_pairing_mcp
            import agent_pairing_mcp as pairing_mcp
            bridge = runtime_turn._PersistentBrowserHandoffBridge(forwarded)
            try:
                pairing_spec = next(s for s in bridge.mcp_servers if s["name"] == "riptide_pairing")
                env_map = {e["name"]: e["value"] for e in pairing_spec["env"]}
                self.assertIn(runtime_turn.HANDOFF_SOCKET_ENV, env_map)
                self.assertIn(runtime_turn.HANDOFF_TOKEN_ENV, env_map)

                seen_questions = []
                def fake_clarify(questions):
                    seen_questions.append(questions)
                    return {"outcome": "submitted", "answers": {"q0": "Pair Hermes profile: sable-socials"}}

                bridge.bind_turn(fake_clarify, lambda _msg: None)
                with patch.dict(os.environ, env_map, clear=False):
                    reply = pairing_mcp.call_tool(manifest, pairing_mcp.REQUEST, {"profile": "sable-socials"}, None)
                self.assertEqual(reply, {"profile": "sable-socials", "status": "paired"})
                self.assertEqual(seen_questions[0][0]["question"], "Connect SABLE SOCIALS to Riptide?")
                self.assertEqual(seen_questions[0][0]["choices"], ["Pair Hermes profile: sable-socials"])

                # Declined/skipped path
                bridge.bind_turn(lambda _q: {"outcome": "submitted", "answers": {}}, lambda _msg: None)
                with patch.dict(os.environ, env_map, clear=False):
                    skipped = pairing_mcp.call_tool(manifest, pairing_mcp.REQUEST, {"profile": "sable-socials"}, None)
                self.assertEqual(skipped, {"profile": "sable-socials", "status": "skipped"})
            finally:
                bridge.close()


class AntigravityGeneratedImageTests(unittest.TestCase):
    PNG_A = b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" + b"image-a"
    JPEG_B = b"\xff\xd8\xff\xe0" + b"image-b"
    WEBP_C = b"RIFF\x10\x00\x00\x00WEBP" + b"image-c"

    def test_stages_markdown_embedded_brain_image_and_skips_discarded_drafts(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile = root / "profile"
            workspace = profile / "workspace"
            workspace.mkdir(parents=True)
            brain = root / ".riptide-antigravity" / "antigravity-cli" / "brain" / "conv-img-1"
            brain.mkdir(parents=True)
            draft = brain / "avatar_v1_100.jpg"
            final = brain / "avatar_v2_200.jpg"
            draft.write_bytes(self.PNG_A)
            final.write_bytes(self.JPEG_B)
            # Duplicate copy in workspace should deduplicate cleanly by SHA-256.
            ws_copy = workspace / "avatar.jpg"
            ws_copy.write_bytes(self.JPEG_B)

            text = (
                f"Here is your avatar:\n\n"
                f"![Sable Socials avatar]({final})\n\n"
                f"Also copied to ![Workspace copy](avatar.jpg)"
            )
            refs = antigravity_generated_images.collect_and_stage_turn_images(
                text=text,
                workspace=workspace,
                brain_dir=brain,
                before_brain_snapshot={},
                profile_home=profile,
            )
            self.assertEqual(len(refs), 1)
            staged = profile / "riptide-generated-images" / refs[0]
            self.assertTrue(staged.is_file())
            self.assertEqual(staged.read_bytes(), self.JPEG_B)

    def test_falls_back_to_new_brain_images_and_ignores_prior_or_hidden_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile = root / "profile"
            workspace = profile / "workspace"
            workspace.mkdir(parents=True)
            brain = root / ".riptide-antigravity" / "antigravity-cli" / "brain" / "conv-img-2"
            (brain / ".user_uploaded").mkdir(parents=True)
            old_img = brain / "old_100.png"
            old_img.write_bytes(self.PNG_A)
            before = antigravity_generated_images.snapshot_brain_images(brain)

            # User upload inside hidden folder must never be staged.
            (brain / ".user_uploaded" / "upload.jpg").write_bytes(self.JPEG_B)
            # New generated image directly inside brain_dir should be staged.
            new_img = brain / "fresh_200.webp"
            new_img.write_bytes(self.WEBP_C)

            refs = antigravity_generated_images.collect_and_stage_turn_images(
                text="Done! Generated a fresh avatar for you.",
                workspace=workspace,
                brain_dir=brain,
                before_brain_snapshot=before,
                profile_home=profile,
            )
            self.assertEqual(len(refs), 1)
            self.assertEqual((profile / "riptide-generated-images" / refs[0]).read_bytes(), self.WEBP_C)

    def test_refuses_symlinks_outside_roots_and_hidden_brain_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile = root / "profile"
            workspace = profile / "workspace"
            workspace.mkdir(parents=True)
            brain = root / ".riptide-antigravity" / "antigravity-cli" / "brain" / "conv-img-3"
            (brain / ".user_uploaded").mkdir(parents=True)
            outside = root / "outside.png"
            outside.write_bytes(self.PNG_A)
            symlink_escape = workspace / "leak.png"
            symlink_escape.symlink_to(outside)
            uploaded = brain / ".user_uploaded" / "user.png"
            uploaded.write_bytes(self.JPEG_B)

            text = (
                f"![Outside]({outside})\n"
                f"![Symlink]({symlink_escape})\n"
                f"![Uploaded]({uploaded})\n"
                f"![Web](https://example.com/pic.png)\n"
            )
            refs = antigravity_generated_images.collect_and_stage_turn_images(
                text=text,
                workspace=workspace,
                brain_dir=brain,
                before_brain_snapshot={},
                profile_home=profile,
            )
            self.assertEqual(refs, [])

    def test_run_selected_turn_stages_image_notifies_callback_and_keeps_resumable_binding(self):
        import base64

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            profile = root / "profile"
            workspace = profile / "workspace"
            workspace.mkdir(parents=True)
            gemini_root = root / ".riptide-antigravity"
            conv_id = "conv-img-turn-1"
            brain = gemini_root / "antigravity-cli" / "brain" / conv_id
            brain.mkdir(parents=True)
            generated = brain / "sable_socials_avatar_v2_1796766731178.jpg"

            state_meta = {}
            store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
            published_images = []
            persisted_rows = []
            streamed = []

            class ImageFakeACP:
                def __init__(self, argv, ws, interrupted, update, approve, **kwargs):
                    self.update = update
                    self.session_id = conv_id
                    self._alive = False

                def start(self):
                    self._alive = True
                    return self

                def is_alive(self):
                    return self._alive

                def set_idle(self, idle):
                    pass

                def rebind(self, *, interrupted, update, approve, activity=None, skip_permissions=None):
                    self.update = update

                def close(self):
                    self._alive = False

                def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                    if before_prompt:
                        before_prompt()
                    generated.write_bytes(AntigravityGeneratedImageTests.JPEG_B)
                    self.update({
                        "sessionUpdate": "agent_message_chunk",
                        "content": {
                            "type": "text",
                            "text": f"Here is your avatar.\n\n![Sable Socials avatar]({generated})",
                        },
                    })
                    return "end_turn"

            staged_by_hermes = {}

            def fake_stage_image(item, codex_home):
                self.assertIsNone(codex_home)
                raw = base64.b64decode(item["result"], validate=True)
                ref = "11111111-2222-3333-4444-555555555555"
                staged_by_hermes[ref] = raw
                return ref

            fake_codex = SimpleNamespace(
                _close_codex_session=lambda _: None,
                _consume_user_interrupt=lambda _: (False, None),
                _persist_projected_messages=lambda _a, turn, msgs: (persisted_rows.extend(turn.projected_messages), msgs.extend(turn.projected_messages), True)[-1],
                _stored_codex_thread_id=lambda _: None,
                _store_codex_thread_id=lambda *_: None,
                _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
                _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
                _codex_developer_instructions=lambda _: "",
            )
            fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
            fake_gen_mod = SimpleNamespace(stage_image=fake_stage_image)
            agent = SimpleNamespace(
                _interrupt_requested=False,
                _fire_stream_delta=streamed.append,
                codex_generated_image_callback=published_images.append,
                _session_db=object(),
            )
            messages = [{"role": "user", "content": "Generate an avatar"}]
            state = SimpleNamespace(turn_id="t-img", user_message="Generate an avatar", messages=messages)
            argv = ("/usr/bin/env", "AGY_CLI_DISABLE_AUTO_UPDATE=true", "/usr/bin/agy", "acp", "--sandbox", "--gemini-dir", str(gemini_root))
            token = owner.CURRENT.set((str(workspace), {
                "argv": argv,
                "settings": {},
                "session_store": store,
                "hermes_session_id": "hermes-img-1",
                "profile_home": str(profile),
            }))
            try:
                runtime_turn._ACP_POOL.close_all()
                with patch.object(runtime_turn, "ACPProcess", ImageFakeACP), \
                     patch.dict(sys.modules, {
                         "agent.codex_runtime": fake_codex,
                         "agent.codex_runtime_history_seed": fake_seed,
                         "agent.riptide_generated_image": fake_gen_mod,
                     }):
                    result = runtime_turn.run_selected_turn(agent, state)
            finally:
                runtime_turn._ACP_POOL.close_all()
                owner.CURRENT.reset(token)

            self.assertTrue(result["completed"])
            self.assertEqual(published_images, ["11111111-2222-3333-4444-555555555555"])
            self.assertEqual(staged_by_hermes["11111111-2222-3333-4444-555555555555"], self.JPEG_B)
            image_rows = [
                r for r in persisted_rows
                if (r.get("display_metadata") or {}).get(antigravity_generated_images.GENERATED_IMAGE)
            ]
            self.assertEqual(len(image_rows), 1)
            self.assertEqual(
                image_rows[0]["display_metadata"][antigravity_generated_images.GENERATED_IMAGE],
                "11111111-2222-3333-4444-555555555555",
            )
            # Resumable conversation binding matches both raw persisted rows and Hermes-coalesced assistant rows.
            binding = antigravity_session.read_binding(store, "hermes-img-1")
            next_prior = antigravity_session.prior_turns_before_user(
                [*messages, {"role": "user", "content": "looks great"}],
                "looks great",
            )
            self.assertEqual(
                antigravity_session.resumable_conversation(binding, str(workspace), next_prior),
                conv_id,
            )
            coalesced_messages = [
                messages[0],
                {
                    "role": "assistant",
                    "content": (
                        f"Here is your avatar.\n\n![Sable Socials avatar]({generated})\n"
                        f"{antigravity_generated_images.IMAGE_NOTICE}"
                    ),
                },
                {"role": "user", "content": "looks great"},
            ]
            coalesced_prior = antigravity_session.prior_turns_before_user(coalesced_messages, "looks great")
            self.assertEqual(
                antigravity_session.resumable_conversation(binding, str(workspace), coalesced_prior),
                conv_id,
            )

    def test_resumable_binding_survives_multimodal_screenshot_markers_and_coalesced_rows(self):
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        workspace = "/workspace"
        prior = [("user", "hi"), ("assistant", "hello")]
        user_blocks = [
            {"type": "text", "text": "[Riptide sender: Skye]\nSet this as your avatar\nAttached image: Photo-1.jpg"},
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,/9j/4AAQ"}},
        ]
        rows = [
            {"role": "assistant", "content": "Updated your profile photo."},
            {"role": "assistant", "content": antigravity_generated_images.IMAGE_NOTICE},
        ]
        turns = antigravity_session.turns_after_rows(prior, user_blocks, rows)
        antigravity_session.write_binding(store, "chat-mm", "conv-mm-1", workspace, turns)
        binding = antigravity_session.read_binding(store, "chat-mm")

        # Next turn: Hermes persisted image_url as trailing "[screenshot]" and coalesced adjacent assistant rows.
        reloaded = [
            {"role": "user", "content": "hi"},
            {"role": "assistant", "content": "hello"},
            {
                "role": "user",
                "content": (
                    "[Riptide sender: Skye]\nSet this as your avatar\nAttached image: Photo-1.jpg\n"
                    "[screenshot]"
                ),
            },
            {
                "role": "assistant",
                "content": f"Updated your profile photo.\n{antigravity_generated_images.IMAGE_NOTICE}",
            },
            {"role": "user", "content": "thanks!\n[screenshot detail=low]"},
        ]
        next_user = [
            {"type": "text", "text": "thanks!"},
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,/9j/4AAQ"}},
        ]
        next_prior = antigravity_session.prior_turns_before_user(reloaded, next_user)
        self.assertEqual(
            antigravity_session.resumable_conversation(binding, workspace, next_prior),
            "conv-mm-1",
        )

    def test_stage_prunes_legacy_global_signet_mcp_and_preserves_other_servers(self):
        stage_path = Path(__file__).parent / "deploy" / "stage-hermes-execution-runtime.py"
        stage_spec = importlib.util.spec_from_file_location("stage_hermes_execution_runtime_test", stage_path)
        stage_mod = importlib.util.module_from_spec(stage_spec)
        stage_spec.loader.exec_module(stage_mod)
        with tempfile.TemporaryDirectory() as tmp:
            gemini = Path(tmp) / ".riptide-antigravity"
            cfg_dir = gemini / "config"
            cfg_dir.mkdir(parents=True)
            cfg_path = cfg_dir / "mcp_config.json"
            cfg_path.write_text(json.dumps({
                "mcpServers": {
                    "agent-signet": {
                        "command": "/usr/bin/python3",
                        "args": ["/opt/agent-signet/adapters/codemode_bridge.py"],
                        "env": {"SIGNET_TOKEN_FILE": "/root/.hermes/signet.token"},
                    },
                    "custom-tool": {
                        "command": "/usr/bin/python3",
                        "args": ["/opt/custom/tool.py"],
                    },
                }
            }))
            self.assertTrue(stage_mod.prune_legacy_global_signet_mcp(gemini))
            updated = json.loads(cfg_path.read_text())
            self.assertNotIn("agent-signet", updated["mcpServers"])
            self.assertIn("custom-tool", updated["mcpServers"])
            # Idempotent on second call.
            self.assertFalse(stage_mod.prune_legacy_global_signet_mcp(gemini))

    def test_turn_output_captures_inline_acp_image_block(self):
        import base64

        out = TurnOutput(lambda _: None, lambda *_: None, lambda *_: None, "t-inline")
        encoded = base64.b64encode(self.PNG_A).decode("ascii")
        out.update({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "image", "mimeType": "image/png", "data": encoded},
        })
        self.assertEqual(out.inline_images, [encoded])
        staged = []
        refs = antigravity_generated_images.collect_and_stage_turn_images(
            text="",
            inline_images=out.inline_images,
            stager=lambda raw: (staged.append(raw), "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")[-1],
        )
        self.assertEqual(refs, ["aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"])
        self.assertEqual(staged, [self.PNG_A])

    def test_stage_includes_streamed_reply_resume_patch_after_generated_images(self):
        stage_path = Path(__file__).parent / "deploy" / "stage-hermes-execution-runtime.py"
        stage_spec = importlib.util.spec_from_file_location("stage_hermes_streamed_reply_test", stage_path)
        stage_mod = importlib.util.module_from_spec(stage_spec)
        stage_spec.loader.exec_module(stage_mod)
        patch = stage_mod.STREAMED_REPLY_RESUME_PATCH
        self.assertTrue(patch.is_file(), f"Missing compat patch: {patch}")
        targets = stage_mod._patch_targets(patch)
        self.assertEqual(
            targets,
            [
                "acp_adapter/gateway_server.py",
                "gateway/session_authority.py",
                "gateway/session_contract.py",
                "gateway/session_controls.py",
                "gateway/session_events.py",
                "tui_gateway/contracts/canonical_sessions.py",
            ],
        )
        source = stage_path.read_text(encoding="utf-8")
        self.assertLess(
            source.index("GENERATED_IMAGES_PATCH,\n"),
            source.index("STREAMED_REPLY_RESUME_PATCH,\n"),
        )
        integrity_patch = stage_mod.FAST_RESUME_INTEGRITY_PATCH
        self.assertTrue(integrity_patch.is_file(), f"Missing compat patch: {integrity_patch}")
        self.assertEqual(stage_mod._patch_targets(integrity_patch), ["acp_adapter/gateway_server.py"])
        self.assertLess(
            source.index("HUMAN_ORIGIN_PATCH,\n"),
            source.index("FAST_RESUME_INTEGRITY_PATCH,\n"),
        )
        integrity_text = integrity_patch.read_text(encoding="utf-8")
        self.assertIn('+                    history_update_count = 0', integrity_text)
        self.assertIn('+                        history_update_count += 1', integrity_text)
        self.assertIn('"historyUpdateCount": history_update_count', integrity_text)

    def test_antigravity_skills_discovers_nested_skills_and_syncs_profile_scoped_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            main_home = root / ".hermes"
            main_ws = main_home / "workspace"
            main_ws.mkdir(parents=True)
            (main_home / "skills" / "shopping").mkdir(parents=True)
            (main_home / "skills" / "shopping" / "SKILL.md").write_text(
                "---\nname: shopping\ndescription: Product cards and Face ID checkout.\n---\n# Shopping\n",
                encoding="utf-8",
            )
            (main_home / "skills" / "commerce" / "checkout").mkdir(parents=True)
            (main_home / "skills" / "commerce" / "checkout" / "SKILL.md").write_text(
                "---\nname: checkout-flow\ndescription: Nested skill.\n---\n# Checkout\n",
                encoding="utf-8",
            )
            # Example SKILL.md inside examples/ and hidden dirs must be ignored.
            (main_home / "skills" / "shopping" / "examples" / "demo").mkdir(parents=True)
            (main_home / "skills" / "shopping" / "examples" / "demo" / "SKILL.md").write_text("---\nname: demo\n---\n")
            (main_home / "skills" / ".hidden" / "ignored").mkdir(parents=True)
            (main_home / "skills" / ".hidden" / "ignored" / "SKILL.md").write_text("---\nname: ignored\n---\n")

            # Preserve existing user entries & inherits in workspace/.agents/skills.json.
            custom_dir = root / "shared-skills"
            custom_dir.mkdir()
            manifest = main_ws / ".agents" / "skills.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(
                json.dumps({
                    "inherits": [{"path": "/opt/team/skills.json"}],
                    "entries": [
                        {"path": str(custom_dir)},
                        {"path": str(main_home / "skills" / "deleted-category")},
                    ],
                }),
                encoding="utf-8",
            )

            skills_map = antigravity_skills.discover_profile_skills(main_home)
            self.assertEqual(set(skills_map.keys()), {"shopping", "checkout-flow"})

            res = antigravity_skills.sync_antigravity_skills(main_home, workspace=main_ws)
            self.assertTrue(res.workspace_manifest_written)
            self.assertEqual(res.manifest_path, manifest)
            self.assertEqual(res.add_dirs, (str((main_home / "skills").resolve()),))
            data = json.loads(manifest.read_text(encoding="utf-8"))
            self.assertEqual(data["inherits"], [{"path": "/opt/team/skills.json"}])
            entry_paths = [e["path"] for e in data["entries"]]
            self.assertEqual(
                entry_paths,
                [
                    str(custom_dir.resolve()),
                    str((main_home / "skills").resolve()),
                    str((main_home / "skills" / "commerce").resolve()),
                ],
            )
            self.assertNotIn(str(main_home / "skills" / "deleted-category"), entry_paths)

            # Second profile stays strictly isolated to its own skills.
            other_home = main_home / "profiles" / "sable-socials"
            other_ws = other_home / "workspace"
            other_ws.mkdir(parents=True)
            (other_home / "skills" / "social-post").mkdir(parents=True)
            (other_home / "skills" / "social-post" / "SKILL.md").write_text("---\nname: social-post\n---\n")
            other_res = antigravity_skills.sync_antigravity_skills(other_home, workspace=other_ws)
            other_data = json.loads((other_ws / ".agents" / "skills.json").read_text(encoding="utf-8"))
            self.assertEqual(other_data["entries"], [{"path": str((other_home / "skills").resolve())}])
            self.assertEqual(other_res.add_dirs, (str((other_home / "skills").resolve()),))

            # Root home containing profiles/ must not write .agents/skills.json at the shared ancestor.
            root_ws_res = antigravity_skills.sync_antigravity_skills(main_home, workspace=main_home)
            self.assertFalse(root_ws_res.workspace_manifest_written)
            self.assertFalse((main_home / ".agents" / "skills.json").exists())
            self.assertEqual(
                root_ws_res.manifest_path,
                main_home / ".riptide-antigravity-skills" / ".agents" / "skills.json",
            )
            self.assertEqual(
                root_ws_res.add_dirs,
                (str((main_home / ".riptide-antigravity-skills").resolve()), str((main_home / "skills").resolve())),
            )

            # External git repository workspace is never mutated; uses profile overlay + --add-dir.
            ext_repo = root / "external-repo"
            ext_repo.mkdir()
            ext_res = antigravity_skills.sync_antigravity_skills(main_home, workspace=ext_repo)
            self.assertFalse(ext_res.workspace_manifest_written)
            self.assertFalse((ext_repo / ".agents").exists())
            self.assertEqual(
                ext_res.add_dirs,
                (str((main_home / ".riptide-antigravity-skills").resolve()), str((main_home / "skills").resolve())),
            )

    def test_antigravity_skills_adapts_hermes_instructions_and_wires_acp_argv(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile_home = Path(tmp).resolve() / "profile"
            (profile_home / "skills" / "shopping").mkdir(parents=True)
            skill_md = profile_home / "skills" / "shopping" / "SKILL.md"
            skill_md.write_text(
                "---\nname: shopping\ndescription: Product cards and Face ID checkout.\n---\nSECRET BODY CONTENT\n",
                encoding="utf-8",
            )
            hermes_instructions = (
                "You are Hermes.\n\n"
                "## Skills (mandatory)\n"
                "Call `skill_view(name='shopping')` to load instructions before acting.\n"
                "<available_skills>\n"
                "- shopping: Product cards and Face ID checkout.\n"
                "</available_skills>\n\n"
                "## Memory\nKeep replies concise."
            )

            # Native registration strips redundant <available_skills> and broken skill_view calls.
            stripped = antigravity_skills.adapt_hermes_instructions_for_antigravity(
                hermes_instructions,
                profile_home=profile_home,
                native_skills_registered=True,
            )
            self.assertIn("You are Hermes.", stripped)
            self.assertIn("## Memory\nKeep replies concise.", stripped)
            self.assertNotIn("skill_view", stripped)
            self.assertNotIn("<available_skills>", stripped)
            self.assertNotIn("SECRET BODY CONTENT", stripped)

            # Fallback rewrites skill_view and attaches real SKILL.md paths without dumping skill body.
            rewritten = antigravity_skills.adapt_hermes_instructions_for_antigravity(
                hermes_instructions,
                profile_home=profile_home,
                native_skills_registered=False,
            )
            self.assertNotIn("skill_view", rewritten)
            self.assertIn(str(skill_md.resolve()), rewritten)
            self.assertNotIn("SECRET BODY CONTENT", rewritten)

            # Unrelated instructions pass through untouched.
            self.assertEqual(
                antigravity_skills.adapt_hermes_instructions_for_antigravity("Hermes instructions", native_skills_registered=True),
                "Hermes instructions",
            )

            # Official ACP argv appends --add-dir cleanly; custom argv stays untouched.
            added = owner.acp_argv(owner.OFFICIAL_ACP_COMMAND, bypass=False, add_dirs=(str(profile_home / "skills"),))
            self.assertEqual(added, (*owner.OFFICIAL_ACP_COMMAND, "--add-dir", str(profile_home / "skills")))
            added_bypass = owner.acp_argv(owner.OFFICIAL_ACP_COMMAND, bypass=True, add_dirs=(str(profile_home / "skills"),))
            self.assertEqual(added_bypass, (*owner.OFFICIAL_ACP_BYPASS_COMMAND, "--add-dir", str(profile_home / "skills")))
            self.assertEqual(owner.acp_argv(["custom", "acp"], add_dirs=(str(profile_home / "skills"),)), ["custom", "acp"])

    def test_run_selected_turn_registers_profile_skills_and_strips_skill_view_instructions(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile_home = Path(tmp).resolve() / "hermes-profile"
            workspace = profile_home / "workspace"
            workspace.mkdir(parents=True)
            (profile_home / "skills" / "shopping").mkdir(parents=True)
            (profile_home / "skills" / "shopping" / "SKILL.md").write_text(
                "---\nname: shopping\ndescription: Shopping cards.\n---\nBODY\n",
                encoding="utf-8",
            )
            captured = {}

            class _FakeACP:
                def __init__(self, argv, cwd, interrupted, update, approve, **kwargs):
                    captured["argv"] = argv
                    captured["cwd"] = cwd
                    self.session_id = "agy-skills-1"

                def __enter__(self):
                    return self

                def __exit__(self, *_):
                    pass

                def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                    captured["blocks"] = blocks
                    if before_prompt:
                        before_prompt()
                    return "end_turn"

            hermes_instructions = (
                "Base instructions.\n\n"
                "## Skills (mandatory)\n"
                "Call `skill_view(name='shopping')`.\n"
                "<available_skills>\n"
                "- shopping: Shopping cards.\n"
                "</available_skills>\n"
            )
            fake_codex_runtime = SimpleNamespace(
                _codex_developer_instructions=lambda _: hermes_instructions,
                _close_codex_session=lambda _: None,
                _consume_user_interrupt=lambda _: (False, None),
                _persist_projected_messages=lambda *_: True,
                _stored_codex_thread_id=lambda _: None,
                _store_codex_thread_id=lambda *_: None,
                _transform_codex_reply=lambda *_: {},
                _turn_result=lambda *_, **kw: {"completed": kw.get("completed", True)},
            )
            fake_history = SimpleNamespace(render_history_seed=lambda _: "")
            agent = SimpleNamespace(
                _fire_stream_delta=lambda _: None,
                _interrupt_requested=False,
                _session_db=None,
            )
            state = SimpleNamespace(
                turn_id="t-skills",
                user_message="Find firm hypoallergenic pillows under £50",
                messages=[{"role": "user", "content": "Find firm hypoallergenic pillows under £50"}],
            )
            config = {
                "argv": owner.OFFICIAL_ACP_COMMAND,
                "mcp_servers": [],
                "settings": {},
                "profile_home": str(profile_home),
            }
            token = owner.CURRENT.set((str(workspace), config))
            try:
                with (
                    patch.dict(sys.modules, {
                        "agent.codex_runtime": fake_codex_runtime,
                        "agent.codex_runtime_history_seed": fake_history,
                    }),
                    patch.object(runtime_turn, "ACPProcess", _FakeACP),
                    patch.object(runtime_turn, "_approval_bypass_active", return_value=False),
                ):
                    result = runtime_turn.run_selected_turn(agent, state)
            finally:
                owner.CURRENT.reset(token)

            self.assertTrue(result["completed"])
            self.assertIn("--add-dir", captured["argv"])
            self.assertIn(str((profile_home / "skills").resolve()), captured["argv"])
            manifest = workspace / ".agents" / "skills.json"
            self.assertTrue(manifest.is_file())
            self.assertEqual(
                json.loads(manifest.read_text(encoding="utf-8"))["entries"],
                [{"path": str((profile_home / "skills").resolve())}],
            )
            seeded_text = captured["blocks"][0]["text"]
            self.assertIn("Base instructions.", seeded_text)
            self.assertNotIn("skill_view", seeded_text)
            self.assertNotIn("<available_skills>", seeded_text)


class TransientNotFoundRecoveryTests(unittest.TestCase):
    NOT_FOUND_ERROR = "\n\u26a0 NOT_FOUND (code 404): Requested entity was not found.\n"

    def test_transient_not_found_matchers_and_stripper(self):
        self.assertTrue(antigravity_media_recovery.is_pure_transient_not_found_reply(self.NOT_FOUND_ERROR))
        self.assertTrue(antigravity_media_recovery.is_pure_transient_not_found_reply(
            "\u26a0\ufe0f NOT_FOUND (code 404): Requested entity was not found."
        ))
        self.assertTrue(antigravity_media_recovery.is_pure_transient_not_found_reply(
            "Error: NOT_FOUND (code 404):\nRequested entity was not found."
        ))
        self.assertFalse(antigravity_media_recovery.is_pure_transient_not_found_reply(
            "\u26a0 NOT_FOUND (code 404): Requested entity was not found. Here is what caused it."
        ))
        self.assertFalse(antigravity_media_recovery.is_pure_transient_not_found_reply("HTTP 404 page not found"))

        self.assertTrue(antigravity_media_recovery.ends_with_transient_not_found_error(
            "Checked HMRC.\n\n\u26a0 NOT_FOUND (code 404): Requested entity was not found.\n"
        ))
        self.assertFalse(antigravity_media_recovery.ends_with_transient_not_found_error(
            "I saw NOT_FOUND (code 404): Requested entity was not found. in the logs."
        ))

        self.assertEqual(
            antigravity_media_recovery.strip_trailing_transient_not_found_error(self.NOT_FOUND_ERROR),
            "",
        )
        self.assertEqual(
            antigravity_media_recovery.strip_trailing_transient_not_found_error(
                "Checked HMRC.\n\n\u26a0 NOT_FOUND (code 404): Requested entity was not found.\n"
            ),
            "Checked HMRC.",
        )
        prose = "Explanation quoting NOT_FOUND (code 404): Requested entity was not found. inline."
        self.assertEqual(
            antigravity_media_recovery.strip_trailing_transient_not_found_error(prose),
            prose,
        )

        self.assertTrue(antigravity_media_recovery.could_be_recoverable_error_prefix("\n"))
        self.assertTrue(antigravity_media_recovery.could_be_recoverable_error_prefix("\n\u26a0 "))
        self.assertTrue(antigravity_media_recovery.could_be_recoverable_error_prefix(self.NOT_FOUND_ERROR))
        self.assertFalse(antigravity_media_recovery.could_be_recoverable_error_prefix("\u26a0 Heads up"))
        self.assertFalse(antigravity_media_recovery.could_be_recoverable_error_prefix("Hello"))

    def test_turn_output_defers_post_tool_not_found_error_without_delaying_normal_text(self):
        streamed = []
        out = TurnOutput(
            streamed.append, lambda *_: None, lambda *_: None, "t-404",
            defer_recoverable_error=True,
        )
        out.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Checking now."}})
        self.assertEqual(streamed, ["Checking now."])
        out.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "cua_observe", "status": "pending"})
        out.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
        out.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": self.NOT_FOUND_ERROR}})
        self.assertEqual(streamed, ["Checking now."])
        out.flush()
        self.assertEqual(streamed, ["Checking now.", self.NOT_FOUND_ERROR])

        warn_streamed = []
        out2 = TurnOutput(
            warn_streamed.append, lambda *_: None, lambda *_: None, "t-warn",
            defer_recoverable_error=True,
        )
        out2.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "cua_observe", "status": "pending"})
        out2.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
        out2.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "\u26a0 "}})
        self.assertEqual(warn_streamed, [])
        out2.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Check HMRC"}})
        self.assertEqual(warn_streamed, ["\u26a0 ", "Check HMRC"])

    def test_mid_turn_not_found_retries_on_fresh_process_resuming_conv_and_merges_tools(self):
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        streamed = []
        tool_starts = []
        tool_finishes = []
        calls = []
        closed = []
        created = []

        class MidTurn404ACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = None
                self._alive = False
                created.append(self)

            def start(self):
                self._alive = True
                return self

            def is_alive(self):
                return self._alive

            def set_idle(self, idle):
                pass

            def rebind(self, **kwargs):
                self.update = kwargs["update"]

            def close(self):
                self._alive = False
                closed.append(self)

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append((resume_session_id, blocks))
                if before_prompt:
                    before_prompt()
                if len(calls) == 1:
                    self.session_id = "conv-hmrc-1"
                    self.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "cua_observe", "status": "pending"})
                    self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
                    self.update({"sessionUpdate": "tool_call", "toolCallId": "tc2", "title": "cua_browser", "status": "pending"})
                    self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc2", "status": "completed"})
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": TransientNotFoundRecoveryTests.NOT_FOUND_ERROR}})
                    return "end_turn"
                self.session_id = resume_session_id or "conv-unexpected"
                self.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "cua_browser", "status": "pending"})
                self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "HMRC updated."}})
                return "end_turn"

        persisted_rows = []
        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _a, turn, msgs: (persisted_rows.extend(turn.projected_messages), msgs.extend(turn.projected_messages), True)[-1],
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "Seeded context")
        agent = SimpleNamespace(
            _interrupt_requested=False,
            _fire_stream_delta=streamed.append,
            tool_start_callback=lambda tid, name, args: tool_starts.append((tid, name)),
            tool_complete_callback=lambda tid, name, args, res: tool_finishes.append((tid, name)),
            _session_db=object(),
        )
        messages = [{"role": "user", "content": "Signed you in"}]
        state = SimpleNamespace(turn_id="t-hmrc", user_message="Signed you in", messages=messages)
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": store,
            "hermes_session_id": "hermes-hmrc",
        }))
        try:
            runtime_turn._ACP_POOL.close_all()
            with patch.object(runtime_turn, "ACPProcess", MidTurn404ACP), \
                 patch.object(runtime_turn, "TRANSIENT_NOT_FOUND_BACKOFF_SECONDS", (0.0, 0.0)), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
            self.assertEqual(len(created), 2)
            self.assertEqual(closed, [created[0]])
            self.assertIn("hermes-hmrc", runtime_turn._ACP_POOL._entries)
            self.assertIs(runtime_turn._ACP_POOL._entries["hermes-hmrc"].process, created[1])
        finally:
            runtime_turn._ACP_POOL.close_all()
            owner.CURRENT.reset(token)

        self.assertTrue(result["completed"])
        self.assertEqual(result["final_response"], "HMRC updated.")
        self.assertEqual(streamed, ["HMRC updated."])
        self.assertEqual([c[0] for c in calls], [None, "conv-hmrc-1"])
        self.assertEqual(calls[1][1], [{"type": "text", "text": runtime_turn.TRANSIENT_NOT_FOUND_CONTINUATION_PROMPT}])
        tool_call_rows = [r for r in persisted_rows if r.get("tool_calls")]
        self.assertEqual(len(tool_call_rows), 3)
        self.assertEqual(len({r["tool_calls"][0]["id"] for r in tool_call_rows}), 3)
        assistant_texts = [r["content"] for r in persisted_rows if r.get("role") == "assistant" and r.get("content")]
        self.assertEqual(assistant_texts, ["HMRC updated."])
        binding = antigravity_session.read_binding(store, "hermes-hmrc")
        self.assertEqual(binding["conversation_id"], "conv-hmrc-1")
        next_prior = antigravity_session.prior_turns_before_user(
            [*messages, {"role": "user", "content": "Thanks"}], "Thanks",
        )
        self.assertEqual(antigravity_session.resumable_conversation(binding, "/tmp/work", next_prior), "conv-hmrc-1")

    def test_zero_tool_fresh_not_found_retries_with_fresh_seeded_session(self):
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        streamed = []
        calls = []

        class FreshZeroTool404ACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = None
                self._alive = False

            def start(self):
                self._alive = True
                return self

            def is_alive(self):
                return self._alive

            def set_idle(self, idle):
                pass

            def rebind(self, **kwargs):
                self.update = kwargs["update"]

            def close(self):
                self._alive = False

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append((resume_session_id, blocks))
                if before_prompt:
                    before_prompt()
                if len(calls) == 1:
                    self.session_id = "conv-bad-0"
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": TransientNotFoundRecoveryTests.NOT_FOUND_ERROR}})
                    return "end_turn"
                self.session_id = "conv-fresh-1"
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Clean reply."}})
                return "end_turn"

        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _a, turn, msgs: (msgs.extend(turn.projected_messages), True)[-1],
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "Seeded history")
        agent = SimpleNamespace(_interrupt_requested=False, _fire_stream_delta=streamed.append, _session_db=object())
        state = SimpleNamespace(turn_id="t-zero", user_message="Hi", messages=[{"role": "user", "content": "Hi"}])
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": store,
            "hermes_session_id": "hermes-zero",
        }))
        try:
            runtime_turn._ACP_POOL.close_all()
            with patch.object(runtime_turn, "ACPProcess", FreshZeroTool404ACP), \
                 patch.object(runtime_turn, "TRANSIENT_NOT_FOUND_BACKOFF_SECONDS", (0.0, 0.0)), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
        finally:
            runtime_turn._ACP_POOL.close_all()
            owner.CURRENT.reset(token)

        self.assertTrue(result["completed"])
        self.assertEqual(result["final_response"], "Clean reply.")
        self.assertEqual(streamed, ["Clean reply."])
        self.assertEqual([c[0] for c in calls], [None, None])
        self.assertEqual(calls[1][1][0]["text"], "Seeded history")
        self.assertEqual(antigravity_session.read_binding(store, "hermes-zero")["conversation_id"], "conv-fresh-1")

    def test_exhausted_not_found_retries_surfaces_single_error_preserves_tools_and_evicts_pool(self):
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        streamed = []
        calls = []
        closed = []

        class Always404ACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = "conv-always-404"
                self._alive = False

            def start(self):
                self._alive = True
                return self

            def is_alive(self):
                return self._alive

            def set_idle(self, idle):
                pass

            def rebind(self, **kwargs):
                self.update = kwargs["update"]

            def close(self):
                self._alive = False
                closed.append(self)

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append(resume_session_id)
                if before_prompt:
                    before_prompt()
                if len(calls) <= 2:
                    self.update({"sessionUpdate": "tool_call", "toolCallId": f"tc{len(calls)}", "title": "cua_observe", "status": "pending"})
                    self.update({"sessionUpdate": "tool_call_update", "toolCallId": f"tc{len(calls)}", "status": "completed"})
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": TransientNotFoundRecoveryTests.NOT_FOUND_ERROR}})
                return "end_turn"

        persisted_rows = []
        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _a, turn, msgs: (persisted_rows.extend(turn.projected_messages), msgs.extend(turn.projected_messages), True)[-1],
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
        agent = SimpleNamespace(_interrupt_requested=False, _fire_stream_delta=streamed.append, _session_db=object())
        state = SimpleNamespace(turn_id="t-exhaust", user_message="Go", messages=[{"role": "user", "content": "Go"}])
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": store,
            "hermes_session_id": "hermes-exhaust",
        }))
        try:
            runtime_turn._ACP_POOL.close_all()
            with patch.object(runtime_turn, "ACPProcess", Always404ACP), \
                 patch.object(runtime_turn, "TRANSIENT_NOT_FOUND_BACKOFF_SECONDS", (0.0, 0.0)), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
            self.assertEqual(runtime_turn._ACP_POOL._entries, {})
        finally:
            runtime_turn._ACP_POOL.close_all()
            owner.CURRENT.reset(token)

        self.assertEqual(calls, [None, "conv-always-404", "conv-always-404"])
        self.assertEqual(len(closed), 3)
        self.assertEqual(streamed, [self.NOT_FOUND_ERROR])
        self.assertEqual(result["final_response"], self.NOT_FOUND_ERROR)
        tool_call_rows = [r for r in persisted_rows if r.get("tool_calls")]
        self.assertEqual(len(tool_call_rows), 2)
        assistant_texts = [r["content"] for r in persisted_rows if r.get("role") == "assistant" and r.get("content")]
        self.assertEqual(assistant_texts, [self.NOT_FOUND_ERROR])
        self.assertEqual(antigravity_session.read_binding(store, "hermes-exhaust")["conversation_id"], "conv-always-404")

    def test_mid_turn_not_found_after_prose_preserves_prose_and_merges_continuation(self):
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        streamed = []
        calls = []

        class ProseThen404ACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = "conv-prose-1"
                self._alive = False

            def start(self):
                self._alive = True
                return self

            def is_alive(self):
                return self._alive

            def set_idle(self, idle):
                pass

            def rebind(self, **kwargs):
                self.update = kwargs["update"]

            def close(self):
                self._alive = False

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append(resume_session_id)
                if before_prompt:
                    before_prompt()
                if len(calls) == 1:
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Checking HMRC now."}})
                    self.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "cua_observe", "status": "pending"})
                    self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": TransientNotFoundRecoveryTests.NOT_FOUND_ERROR}})
                    return "end_turn"
                self.update({"sessionUpdate": "tool_call", "toolCallId": "tc2", "title": "cua_browser", "status": "pending"})
                self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc2", "status": "completed"})
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "All done!"}})
                return "end_turn"

        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _a, turn, msgs: (msgs.extend(turn.projected_messages), True)[-1],
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
        agent = SimpleNamespace(_interrupt_requested=False, _fire_stream_delta=streamed.append, _session_db=object())
        messages = [{"role": "user", "content": "Update HMRC"}]
        state = SimpleNamespace(turn_id="t-prose", user_message="Update HMRC", messages=messages)
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": store,
            "hermes_session_id": "hermes-prose",
        }))
        try:
            runtime_turn._ACP_POOL.close_all()
            with patch.object(runtime_turn, "ACPProcess", ProseThen404ACP), \
                 patch.object(runtime_turn, "TRANSIENT_NOT_FOUND_BACKOFF_SECONDS", (0.0, 0.0)), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
        finally:
            runtime_turn._ACP_POOL.close_all()
            owner.CURRENT.reset(token)

        self.assertTrue(result["completed"])
        self.assertEqual(streamed, ["Checking HMRC now.", "All done!"])
        self.assertEqual(result["final_response"], "Checking HMRC now.\n\nAll done!")
        binding = antigravity_session.read_binding(store, "hermes-prose")
        next_prior = antigravity_session.prior_turns_before_user(
            [*messages, {"role": "user", "content": "Next"}], "Next",
        )
        self.assertEqual(antigravity_session.resumable_conversation(binding, "/tmp/work", next_prior), "conv-prose-1")

    def test_not_found_retry_aborts_cleanly_on_user_interrupt(self):
        streamed = []
        calls = []

        class InterruptOn404ACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = "conv-int-1"
                self._alive = False

            def start(self):
                self._alive = True
                return self

            def is_alive(self):
                return self._alive

            def set_idle(self, idle):
                pass

            def rebind(self, **kwargs):
                self.update = kwargs["update"]

            def close(self):
                self._alive = False

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append(resume_session_id)
                if before_prompt:
                    before_prompt()
                self.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "cua_observe", "status": "pending"})
                self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": TransientNotFoundRecoveryTests.NOT_FOUND_ERROR}})
                agent._interrupt_requested = True
                return "end_turn"

        persisted_rows = []
        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda a: (bool(a._interrupt_requested), None),
            _persist_projected_messages=lambda _a, turn, msgs: (persisted_rows.extend(turn.projected_messages), True)[-1],
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
        agent = SimpleNamespace(_interrupt_requested=False, _fire_stream_delta=streamed.append, _session_db=object())
        state = SimpleNamespace(turn_id="t-int", user_message="Go", messages=[{"role": "user", "content": "Go"}])
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": None,
            "hermes_session_id": "hermes-int",
        }))
        try:
            runtime_turn._ACP_POOL.close_all()
            with patch.object(runtime_turn, "ACPProcess", InterruptOn404ACP), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
        finally:
            runtime_turn._ACP_POOL.close_all()
            owner.CURRENT.reset(token)

        self.assertEqual(calls, [None])
        self.assertTrue(result["interrupted"])
        self.assertEqual(streamed, [])
        self.assertEqual(result["final_response"], "")
        self.assertEqual(len([r for r in persisted_rows if r.get("tool_calls")]), 1)

    def test_ephemeral_turn_recovers_from_transient_not_found(self):
        streamed = []
        calls = []

        class Ephemeral404ACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = "conv-cron-1"

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append((resume_session_id, blocks))
                if before_prompt:
                    before_prompt()
                if len(calls) == 1:
                    self.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "cua_observe", "status": "pending"})
                    self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": TransientNotFoundRecoveryTests.NOT_FOUND_ERROR}})
                    return "end_turn"
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Cron succeeded."}})
                return "end_turn"

        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda *_: True,
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
        agent = SimpleNamespace(_interrupt_requested=False, _fire_stream_delta=streamed.append, _session_db=None)
        state = SimpleNamespace(turn_id="t-cron", user_message="Run digest", messages=[{"role": "user", "content": "Run digest"}])
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": None,
            "hermes_session_id": None,
        }))
        try:
            with patch.object(runtime_turn, "ACPProcess", Ephemeral404ACP), \
                 patch.object(runtime_turn, "TRANSIENT_NOT_FOUND_BACKOFF_SECONDS", (0.0, 0.0)), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
        finally:
            owner.CURRENT.reset(token)

        self.assertTrue(result["completed"])
        self.assertEqual(result["final_response"], "Cron succeeded.")
        self.assertEqual(streamed, ["Cron succeeded."])
        self.assertEqual([c[0] for c in calls], [None, "conv-cron-1"])

    def test_mid_card_not_found_retry_drops_aborted_card_draft_and_defers_404_stream(self):
        state_meta = {}
        store = SimpleNamespace(state_meta=SimpleNamespace(get=state_meta.get, set=state_meta.__setitem__))
        streamed = []
        calls = []
        aborted_attempt = (
            "Here is the breakdown — nothing has been created or sent yet:\n\n"
            "```action-card\n"
            "{\n"
            '  "card_id": "card_25cad00546f8",\n'
            '  "kind": "approval",\n'
            '  "title": "Review Invoice 006 before sending to Sam",\n'
            '  "badge": "£7,146.67 total",\n'
        )
        complete_retry = (
            "Nothing has been created or sent yet. Total is **£7,146.67**.\n\n"
            "```action-card\n"
            "{\n"
            '  "card_id": "card_25cad00546f8",\n'
            '  "kind": "approval",\n'
            '  "title": "Review Invoice 006 before sending to Sam",\n'
            '  "badge": "£7,146.67 total",\n'
            '  "actions": [{"id": "approve_send", "label": "Approve & Send", "style": "primary"}]\n'
            "}\n"
            "```"
        )

        class MidCard404ACP:
            def __init__(self, argv, workspace, interrupted, update, approve, **kwargs):
                self.update = update
                self.session_id = "conv-invoice-1"
                self._alive = False

            def start(self):
                self._alive = True
                return self

            def is_alive(self):
                return self._alive

            def set_idle(self, idle):
                pass

            def rebind(self, **kwargs):
                self.update = kwargs["update"]

            def close(self):
                self._alive = False

            def turn(self, blocks, servers, before_prompt=None, settings=None, *, resume_session_id=None):
                calls.append(resume_session_id)
                if before_prompt:
                    before_prompt()
                if len(calls) == 1:
                    self.update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "present_ui_card", "status": "pending"})
                    self.update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": aborted_attempt}})
                    self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": TransientNotFoundRecoveryTests.NOT_FOUND_ERROR}})
                    return "end_turn"
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": complete_retry}})
                return "end_turn"

        persisted_rows = []
        fake_codex = SimpleNamespace(
            _close_codex_session=lambda _: None,
            _consume_user_interrupt=lambda _: (False, None),
            _persist_projected_messages=lambda _a, turn, msgs: (persisted_rows.extend(turn.projected_messages), msgs.extend(turn.projected_messages), True)[-1],
            _stored_codex_thread_id=lambda _: None,
            _store_codex_thread_id=lambda *_: None,
            _transform_codex_reply=lambda _a, turn, _tid: {"final_response": turn.final_text},
            _turn_result=lambda interrupted, messages, **kw: {"interrupted": interrupted[0], **kw},
            _codex_developer_instructions=lambda _: "",
        )
        fake_seed = SimpleNamespace(render_history_seed=lambda _: "")
        agent = SimpleNamespace(_interrupt_requested=False, _fire_stream_delta=streamed.append, _session_db=object())
        messages = [{"role": "user", "content": "Invoice Sam for website"}]
        state = SimpleNamespace(turn_id="t-card-404", user_message="Invoice Sam for website", messages=messages)
        token = owner.CURRENT.set(("/tmp/work", {
            "argv": owner.OFFICIAL_ACP_COMMAND,
            "settings": {},
            "session_store": store,
            "hermes_session_id": "hermes-card-404",
        }))
        try:
            runtime_turn._ACP_POOL.close_all()
            with patch.object(runtime_turn, "ACPProcess", MidCard404ACP), \
                 patch.object(runtime_turn, "TRANSIENT_NOT_FOUND_BACKOFF_SECONDS", (0.0, 0.0)), \
                 patch.dict(sys.modules, {
                     "agent.codex_runtime": fake_codex,
                     "agent.codex_runtime_history_seed": fake_seed,
                 }):
                result = runtime_turn.run_selected_turn(agent, state)
        finally:
            runtime_turn._ACP_POOL.close_all()
            owner.CURRENT.reset(token)

        self.assertTrue(result["completed"])
        # The mid-reply 404 line was deferred and never streamed live.
        self.assertFalse(any("NOT_FOUND" in chunk for chunk in streamed))
        # Persisted transcript drops the aborted half-card draft and keeps all tool calls + clean retry.
        self.assertEqual(result["final_response"], complete_retry)
        tool_call_rows = [r for r in persisted_rows if r.get("tool_calls")]
        self.assertEqual(len(tool_call_rows), 1)
        assistant_texts = [r["content"] for r in persisted_rows if r.get("role") == "assistant" and r.get("content")]
        self.assertEqual(assistant_texts, [complete_retry])
        binding = antigravity_session.read_binding(store, "hermes-card-404")
        next_prior = antigravity_session.prior_turns_before_user(
            [*messages, {"role": "user", "content": "Approve"}], "Approve",
        )
        self.assertEqual(antigravity_session.resumable_conversation(binding, "/tmp/work", next_prior), "conv-invoice-1")

    def test_card_markdown_retry_sanitization_and_normalization_edge_cases(self):
        # 1. Retry emitted only the card (no prose): keep Attempt 1's intro prose, drop aborted fence.
        prior_with_intro = (
            "Detailed breakdown above.\n\n"
            "```action-card\n"
            "{\n"
            '  "card_id": "card_abc",\n'
        )
        card_only_retry = '```action-card\n{"card_id": "card_abc", "title": "Approve"}\n```'
        self.assertEqual(
            card_markdown.sanitize_prior_retry_text(prior_with_intro, card_only_retry),
            "Detailed breakdown above.",
        )

        # 2. Unclosed non-card code block before retry gets closed so it cannot swallow final_text.
        prior_python = "Snippet:\n\n```python\ndef foo():\n    return 1"
        sanitized_py = card_markdown.sanitize_prior_retry_text(prior_python, "Done.")
        self.assertEqual(sanitized_py, "Snippet:\n\n```python\ndef foo():\n    return 1\n```")

        # 3. Single-attempt swallowed card block normalizes cleanly while keeping malformed/nested intact.
        swallowed = (
            "Intro:\n\n"
            "```action-card\n"
            '{\n  "card_id": "c1",\n  "badge": "£50",\n\n'
            "Retried prose.\n\n"
            '```action-card\n{"card_id": "c1", "title": "Send invoice"}\n```'
        )
        fixed = card_markdown.normalize_card_fences(swallowed)
        self.assertEqual(fixed.count("```action-card"), 1)
        self.assertIn("Intro:", fixed)
        self.assertIn("Retried prose.", fixed)
        self.assertIn('"title": "Send invoice"', fixed)

        malformed = "Invalid:\n\n```action-card\nnot valid json\n```"
        self.assertEqual(card_markdown.normalize_card_fences(malformed), malformed)
        nested = '````markdown\n```action-card\n{"card_id": "x"\n```action-card\n{"title": "Ok"}\n```\n````'
        self.assertEqual(card_markdown.normalize_card_fences(nested), nested)

    def test_h2_012_acp_process_large_image_line_cap_close_race_and_non_dict_json(self):
        from riptide_execution_test.transport import MAX_ACP_LINE_BYTES

        self.assertGreaterEqual(MAX_ACP_LINE_BYTES, 24 * 1024 * 1024)

        # 1. Verify ACPProcess reads >2 MiB lines cleanly without truncating (e.g. inline generated images)
        big_fixture = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    req = json.loads(line)\n"
            "    payload = 'A' * (3 * 1024 * 1024)\n"
            "    print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': {'blob': payload}}), flush=True)\n"
        )
        with tempfile.TemporaryDirectory() as workspace:
            with ACPProcess(
                [sys.executable, "-c", big_fixture],
                workspace,
                lambda: False,
                lambda _: None,
                lambda _: None,
                timeout=10,
            ) as proc:
                res = proc.call("initialize", {"protocolVersion": 1})
                self.assertEqual(len(res["blob"]), 3 * 1024 * 1024)

        # 2. Non-dict JSON frames (list/str/int) raise ACPFailure cleanly instead of AttributeError
        for raw_frame in (b'["not-an-object"]\n', b'"just-a-string"\n', b'123\n', b'{not-json\n'):
            with self.subTest(frame=raw_frame):
                client = ACPProcess([], "/workspace", lambda: False, lambda _: None, lambda _: None, timeout=2)
                client.send = lambda **_: None
                client.frames.put(raw_frame)
                with self.assertRaises(ACPFailure):
                    client.call("initialize", {})

        # 3. _enqueue() holding local proc reference survives close() setting self.process = None
        client = ACPProcess([], "/workspace", lambda: False, lambda _: None, lambda _: None, timeout=1)
        class _DummyProc:
            def poll(self):
                return 0
        dummy = _DummyProc()
        client.process = None
        self.assertTrue(client._enqueue(b'{"jsonrpc":"2.0"}\n', dummy))

    def test_h2_004_owner_paired_editor_mcps_rejects_riptide_ui_without_workspace_or_wrong_cwd(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            ws = root / "ws"
            other_ws = root / "other"
            ws.mkdir()
            other_ws.mkdir()
            host_dir = Path(__file__).resolve().parent
            ui_script = str(host_dir / "riptide_ui_mcp.py")

            for bad_args in (
                [ui_script],  # missing --workspace
                [ui_script, "--media-dir", str(root / "m")],  # missing --workspace
                [ui_script, "--workspace", str(other_ws)],  # workspace != policy.cwd
                [ui_script, "--workspace", str(ws), "--workspace", str(ws)],  # duplicate flag
            ):
                authority = SimpleNamespace(
                    profile_id=str(root),
                    _local_editor_mcp={
                        "s": [{"name": "riptide_ui", "command": sys.executable, "args": bad_args, "env": []}]
                    },
                )
                policy = SimpleNamespace(editor_mcp_json=json.dumps({"scope": "s"}), cwd=str(ws))
                self.assertEqual(owner._paired_editor_mcps(authority, policy), [], bad_args)

            # Matching --workspace is forwarded cleanly
            good_auth = SimpleNamespace(
                profile_id=str(root),
                _local_editor_mcp={
                    "s": [{"name": "riptide_ui", "command": sys.executable, "args": [ui_script, "--workspace", str(ws)], "env": []}]
                },
            )
            policy = SimpleNamespace(editor_mcp_json=json.dumps({"scope": "s"}), cwd=str(ws))
            forwarded = owner._paired_editor_mcps(good_auth, policy)
            self.assertEqual([s["name"] for s in forwarded], ["riptide_ui"])


if __name__ == "__main__":
    unittest.main()
