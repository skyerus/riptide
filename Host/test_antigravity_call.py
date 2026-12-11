import asyncio
from contextlib import closing
import json
import math
import os
from pathlib import Path
import pwd
import socket
import sqlite3
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from antigravity_call import (
    ACCOUNT, AGENT, PREVIEW_AGENT, START_VOICE, TOOL, TOOL_SERVER, VOICES, CallMedia, GoogleCall,
    PtyVoiceMonitor, check_no_plugins, read_session_state_fast, write_agent, write_preview_agent,
)
from antigravity_call_media import (
    SILENCE_FRAME, SPEAKER_FRAME_BYTES, SPEAKER_MAX_BUFFERED_FRAMES,
    SpeakerFrameBuffer, answer_uses_opus, append_media_diag, ensure_opus_fec_sdp,
    pcm_peak, pump_speaker, scale_pcm, strip_mdns_candidates, summarize_sdp,
)
from antigravity_dictation import DictationTerminal
from antigravity_handoff import (
    SESSION_CONFIG_ID, SessionBinding, fingerprint, parse_session_binding, plan_handoff, stage_call_home,
)
from hermes_ssh_talk import TalkError


class GatewayFixture:
    def __init__(self):
        self.requests = []
        self.runtime = "antigravity_acp"
        self.completed = asyncio.Event()
        self.admitted = asyncio.Event()
        self.events = asyncio.Queue()

    async def rpc(self, method, **params):
        self.requests.append((method, params))
        if method == "config.get":
            return {"value": self.runtime, "options": {"antigravity_acp": "Google Antigravity"}}
        self.assert_target(params["session_id"])
        common = {"ref": {"session_id": "existing-hermes-chat"}, "admission_id": "saved-voice-admission"}
        if method == "prompt.submit":
            self.admitted.set()
            return common
        if method == "prompt.receipt":
            await self.completed.wait()
            return {**common, "status": "terminal", "result": {"final_response": "Hermes completed the check."}}
        raise AssertionError(f"Unexpected call {method}")

    @staticmethod
    def assert_target(session):
        if session != "existing-hermes-chat":
            raise AssertionError("The call left its bound chat")


class GoogleCallTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.call = GoogleCall(Path("/profile"), Path("/workspace"), None)
        self.client = self.call.client = GatewayFixture()
        self.call.target = "existing-hermes-chat"

    def test_empty_global_manifest_allows_calls_without_enabling_global_tools(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / ".gemini" / "config" / "mcp_config.json"
            config.parent.mkdir(parents=True)
            account = SimpleNamespace(pw_dir=temp, pw_uid=os.getuid())
            with patch("antigravity_call.available", return_value=True), patch("antigravity_call.pwd.getpwnam", return_value=account):
                for payload in (b"", b'{"mcpServers":{}}'):
                    with self.subTest(payload=payload):
                        config.write_bytes(payload)
                        self.call.subscription()
                for payload in (b" ", b'{"mcpServers":{"unrelated":{}}}'):
                    with self.subTest(payload=payload):
                        config.write_bytes(payload)
                        with self.assertRaisesRegex(TalkError, "disabled"):
                            self.call.subscription()

    async def test_uses_same_chat_and_leaves_permission_decisions_to_hermes(self):
        self.call.work = asyncio.create_task(self.call.submit("spoken-1", "Check the release."))
        self.call.drain = asyncio.create_task(self.call.drain_gateway())
        try:
            await asyncio.wait_for(self.client.admitted.wait(), 1)
            await self.client.events.put({"params": {"type": "approval.request", "session_id": self.call.target}})
            await asyncio.sleep(0)
            self.assertFalse(self.call.work.done())
            self.assertTrue(any(event.get("pending") for event in self.call.activity))
            self.client.completed.set()
            self.assertEqual(await asyncio.wait_for(self.call.work, 1), "Hermes completed the check.")
            submitted = next(params for method, params in self.client.requests if method == "prompt.submit")
            self.assertEqual(submitted["text"], "Check the release.")
            self.assertEqual(submitted["surface"], "voice-live")
            self.assertEqual([event["role"] for event in self.call.activity if event["type"] == "transcript"],
                             ["user", "assistant"])
            self.assertEqual({method for method, _ in self.client.requests}, {"config.get", "prompt.submit", "prompt.receipt"})
        finally:
            await self.call.close()

    async def test_switching_away_refuses_the_spoken_request(self):
        self.client.runtime = "codex_app_server"
        with self.assertRaisesRegex(TalkError, "wrongChat"):
            await self.call.submit("speech-2", "Use this workspace.")
        self.assertEqual([method for method, _ in self.client.requests], ["config.get"])

    async def test_only_the_bound_chat_is_exposed_to_the_google_voice_agent(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            write_agent(path, "/usr/bin/python3", "/riptide/antigravity_call.py", path / "chat.sock",
                        extra_context="Earlier context line")
            definition = (path / ".agents" / "agents" / f"{AGENT}.md").read_text()
            self.assertIn('commandExecutionPolicy: "off"', definition)
            self.assertIn("tools: [send_message]", definition)
            self.assertIn("Earlier context line", definition)
            rule = (path / ".agents" / "rules" / f"{AGENT}.md").read_text()
            self.assertIn("trigger: always_on", rule)
            self.assertIn(TOOL, rule)
            self.assertIn("Earlier context line", rule)
            servers = json.loads((path / ".agents" / "mcp_config.json").read_text())["mcpServers"]
            self.assertEqual(list(servers), [TOOL_SERVER])
            self.assertEqual(servers[TOOL_SERVER]["args"][-2:], ["mcp", str(path / "chat.sock")])
            self.assertEqual(servers[TOOL_SERVER]["enabledTools"], [TOOL])
            self.assertEqual(servers[TOOL_SERVER]["tools"], {TOOL: {"eager": True}})

    def test_cli_settings_allow_bound_chat_tool_and_deny_local_tools(self):
        with tempfile.TemporaryDirectory() as temp:
            terminal = DictationTerminal(Path(temp), os.getuid(), os.getgid())
            settings = json.loads(GoogleCall.build_cli_settings(terminal))
            self.assertNotIn("toolPermission", settings)
            self.assertFalse(settings["allowNonWorkspaceAccess"])
            self.assertEqual(settings["permissions"]["allow"], [f"mcp({TOOL_SERVER}/{TOOL})"])
            self.assertIn("command(*)", settings["permissions"]["deny"])
            self.assertIn("read_file(*)", settings["permissions"]["deny"])
            self.assertIn("write_file(*)", settings["permissions"]["deny"])
            resumed = GoogleCall.build_cli_command("{}", conversation_id="conv-123")
            self.assertIn("--conversation conv-123", resumed)
            self.assertIn(f"--agent {AGENT}", resumed)
            fresh = GoogleCall.build_cli_command("{}")
            self.assertNotIn("--conversation", fresh)

    def test_handoff_plan_prefers_native_resume_and_handles_deltas_or_cold_start(self):
        turns = [("user", "Our project is ORION-9."), ("assistant", "Noted ORION-9.")]
        count, digest = fingerprint(turns)
        binding = parse_session_binding({
            "key": SESSION_CONFIG_ID,
            "value": "conv-abc-123",
            "options": {
                "workspace": "/workspace",
                "synced_count": str(count),
                "synced_digest": digest,
                "gemini_dir": ".riptide-antigravity",
            },
        })
        self.assertEqual(binding, SessionBinding("conv-abc-123", "/workspace", count, digest, ".riptide-antigravity"))
        messages = [
            {"row_id": 1, "role": "user", "content": "Our project is ORION-9."},
            {"row_id": 2, "role": "assistant", "content": "Noted ORION-9."},
        ]
        exact = plan_handoff(binding, "/workspace", messages)
        self.assertEqual(exact.conversation_id, "conv-abc-123")
        self.assertIsNone(exact.extra_context)

        # Intervening Codex turns after synced Antigravity conversation keep native resume + delta.
        with_delta = plan_handoff(binding, "/workspace", messages + [
            {"row_id": 3, "role": "user", "content": "Switch to Codex briefly."},
            {"row_id": 4, "role": "assistant", "content": "Codex handled step 2."},
        ])
        self.assertEqual(with_delta.conversation_id, "conv-abc-123")
        self.assertIn("Codex handled step 2.", with_delta.extra_context)
        self.assertNotIn("ORION-9", with_delta.extra_context)

        # Cold start (no Antigravity binding yet) seeds bounded recent turns.
        cold = plan_handoff(None, "/workspace", messages)
        self.assertIsNone(cold.conversation_id)
        self.assertIn("ORION-9", cold.extra_context)

        # Adjacent same-role turns and [screenshot] markers coalesce identically to antigravity_session.
        coalesced_turns = [("user", "First line\nSecond line"), ("assistant", "Got it.")]
        c_count, c_digest = fingerprint(coalesced_turns)
        c_binding = SessionBinding("conv-coalesced", "/workspace", c_count, c_digest, ".riptide-antigravity")
        c_messages = [
            {"row_id": 1, "role": "user", "content": "First line\n[screenshot detail=high]"},
            {"row_id": 2, "role": "user", "content": "Second line"},
            {"row_id": 3, "role": "assistant", "content": "Got it."},
        ]
        coalesced_plan = plan_handoff(c_binding, "/workspace", c_messages)
        self.assertEqual(coalesced_plan.conversation_id, "conv-coalesced")
        self.assertIsNone(coalesced_plan.extra_context)

        # Path traversal IDs are rejected.
        self.assertIsNone(parse_session_binding({
            "value": "../escape", "options": {"workspace": "/workspace", "synced_count": "0", "synced_digest": digest},
        }))

    def test_stage_call_home_snapshots_only_the_target_conversation_and_voice_auth(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            call_dir = root / "call"
            voice_home = root / "voice_home"
            acp_home = root / "acp_home"
            call_dir.mkdir()

            # Voice home auth + unrelated artifacts that must not leak.
            v_cli = voice_home / ".gemini" / "antigravity-cli"
            (v_cli / "cache").mkdir(parents=True)
            (v_cli / "conversations").mkdir()
            (v_cli / "plugins").mkdir()
            (voice_home / ".gemini" / "config").mkdir(parents=True)
            (voice_home / ".gemini" / "config" / "config.json").write_text('{"voice": true}')
            (v_cli / "installation_id").write_text("voice-install-id")
            (v_cli / "jetski_state.pbtxt").write_text("auth: ok")
            (v_cli / "cache" / "onboarding.json").write_text('{"onboardingComplete": true}')
            (v_cli / "cache" / "last_conversations.json").write_text('{"old": "leak"}')
            (v_cli / "conversations" / "unrelated-voice.db").write_text("do not copy")
            (v_cli / "plugins" / "extra.json").write_text("do not copy")

            # ACP home has two conversations; only target should be snapshotted.
            a_cli = acp_home / ".riptide-antigravity" / "antigravity-cli"
            (a_cli / "conversations").mkdir(parents=True)
            (a_cli / "annotations").mkdir()
            (a_cli / "brain" / "target-conv").mkdir(parents=True)
            (a_cli / "brain" / "other-conv").mkdir(parents=True)
            with closing(sqlite3.connect(a_cli / "conversations" / "target-conv.db")) as db:
                db.execute("CREATE TABLE steps (id INTEGER PRIMARY KEY, body TEXT)")
                db.execute("INSERT INTO steps VALUES (1, 'ORION-9')")
                db.commit()
            with closing(sqlite3.connect(a_cli / "conversations" / "other-conv.db")) as db:
                db.execute("CREATE TABLE steps (id INTEGER PRIMARY KEY, body TEXT)")
                db.execute("INSERT INTO steps VALUES (1, 'SECRET-OTHER')")
                db.commit()
            (a_cli / "annotations" / "target-conv.pbtxt").write_text('title: "ORION-9"')
            (a_cli / "brain" / "target-conv" / "notes.md").write_text("artifact")
            (a_cli / "brain" / "other-conv" / "secret.md").write_text("secret")

            staged = stage_call_home(
                call_dir, voice_home, acp_home, "target-conv", ".riptide-antigravity",
                os.getuid(), os.getgid(),
            )
            self.assertEqual(staged, call_dir / "home")
            s_cli = staged / ".gemini" / "antigravity-cli"
            self.assertEqual((s_cli / "installation_id").read_text(), "voice-install-id")
            self.assertEqual((staged / ".gemini" / "config" / "config.json").read_text(), '{"voice": true}')
            self.assertFalse((s_cli / "cache" / "last_conversations.json").exists())
            self.assertFalse((s_cli / "plugins").exists())
            self.assertEqual(sorted(p.name for p in (s_cli / "conversations").iterdir()), ["target-conv.db"])
            with closing(sqlite3.connect(s_cli / "conversations" / "target-conv.db")) as db:
                self.assertEqual(db.execute("SELECT body FROM steps").fetchall(), [("ORION-9",)])
            self.assertEqual((s_cli / "annotations" / "target-conv.pbtxt").read_text(), 'title: "ORION-9"')
            self.assertEqual((s_cli / "brain" / "target-conv" / "notes.md").read_text(), "artifact")
            self.assertFalse((s_cli / "brain" / "other-conv").exists())

            # Missing DB returns None cleanly.
            self.assertIsNone(stage_call_home(
                root / "missing-call", voice_home, acp_home, "does-not-exist", ".riptide-antigravity",
                os.getuid(), os.getgid(),
            ))

    @unittest.skipUnless(hasattr(socket, "SO_PEERCRED"), "requires Linux Unix socket credentials")
    async def test_cli_mcp_request_cannot_select_a_different_chat(self):
        self.call.session = SimpleNamespace(connected=True)
        self.call.account = SimpleNamespace(pw_uid=os.getuid())
        self.client.completed.set()
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "relay.sock"
            async with await asyncio.start_unix_server(self.call.receive, path):
                script = Path(__file__).with_name("antigravity_call.py")
                child = await asyncio.create_subprocess_exec(sys.executable, "-IB", str(script), "mcp", str(path),
                                                             stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
                requests = (
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
                        "name": TOOL, "arguments": {"text": "Route to my chat.", "sessionId": "other"}}},
                    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
                        "name": TOOL, "arguments": {"text": "Use the open chat."}}},
                )
                data = "".join(json.dumps(item) + "\n" for item in requests).encode()
                result, _ = await asyncio.wait_for(child.communicate(data), 4)
                catalog, rejected, accepted = [json.loads(line)["result"] for line in result.splitlines()]
                self.assertEqual([tool["name"] for tool in catalog["tools"]], [TOOL])
                self.assertTrue(rejected["isError"])
                self.assertEqual(accepted["content"][0]["text"], "Hermes completed the check.")
                self.assertEqual([method for method, _ in self.client.requests].count("prompt.submit"), 1)

    def test_voices_catalog_and_cli_settings_pass_selected_voice(self):
        self.assertEqual(self.call.voices(), VOICES)
        self.assertIn("Fola", VOICES)
        self.assertIn("Arlo", VOICES)
        self.assertTrue(self.call.supports_preview())
        with tempfile.TemporaryDirectory() as temp:
            terminal = DictationTerminal(Path(temp), os.getuid(), os.getgid())
            settings = json.loads(GoogleCall.build_cli_settings(terminal, voice="Arlo"))
            self.assertEqual(settings["voice"], {"voice": "Arlo"})
            self.assertEqual(settings["permissions"]["allow"], [f"mcp({TOOL_SERVER}/{TOOL})"])
            preview_settings = json.loads(GoogleCall.build_cli_settings(terminal, voice="Fola", allow_chat_tool=False))
            self.assertEqual(preview_settings["voice"], {"voice": "Fola"})
            self.assertNotIn("allow", preview_settings["permissions"])

    def test_preview_agent_is_tool_free(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            write_preview_agent(path, "Arlo")
            definition = (path / ".agents" / "agents" / f"{PREVIEW_AGENT}.md").read_text()
            self.assertIn("tools: []", definition)
            self.assertIn("inheritMcp: false", definition)
            self.assertIn("Arlo", definition)
            self.assertFalse((path / ".agents" / "mcp_config.json").exists())

    async def test_rejects_unknown_antigravity_voice_on_start_and_preview(self):
        fresh = GoogleCall(Path("/profile"), Path("/workspace"), None)
        with self.assertRaisesRegex(TalkError, "invalidRequest"):
            await fresh.start("chat-1", "v=0 offer", "NotARealVoice")
        with self.assertRaisesRegex(TalkError, "invalidRequest"):
            await fresh.preview("NotARealVoice", "v=0 offer")

    async def test_speaker_buffer_drains_pre_connect_silence_so_live_speech_is_not_delayed(self):
        reader = asyncio.StreamReader()
        # Simulate 5 seconds (250 x 20ms frames) of pre-connect silence followed by 2 speech frames.
        for _ in range(250):
            reader.feed_data(SILENCE_FRAME)
        speech_a = b"\x01\x10" * (SPEAKER_FRAME_BYTES // 2)
        speech_b = b"\x02\x20" * (SPEAKER_FRAME_BYTES // 2)
        reader.feed_data(speech_a + speech_b)
        reader.feed_eof()

        buffer = SpeakerFrameBuffer()
        await pump_speaker(reader, buffer)

        # At most SPEAKER_MAX_BUFFERED_FRAMES remain, and speech arrives within that bound.
        drained = []
        while (frame := buffer.pop_or_silence()) is not None:
            drained.append(frame)
        self.assertLessEqual(len(drained), SPEAKER_MAX_BUFFERED_FRAMES)
        self.assertEqual(drained[-2:], [speech_a, speech_b])
        self.assertEqual(buffer.dropped, 252 - SPEAKER_MAX_BUFFERED_FRAMES)

    async def test_live_speaker_buffer_backpressures_and_flushes_on_barge_in(self):
        buffer = SpeakerFrameBuffer(max_frames=3, live_max_frames=3, preroll_frames=2)
        for _ in range(10):
            buffer.push(SILENCE_FRAME)
        buffer.set_live(True)
        # Leading pre-connect silence is trimmed to at most 2 frames on live transition.
        while len(buffer._frames) > 0:
            buffer.pop_or_silence()
        # Reset to idle so pre-roll priming starts cleanly on a new utterance.
        self.assertEqual(buffer.pop_or_silence(), SILENCE_FRAME)
        buffer.begin_utterance()
        speech_frames = [struct.pack("<h", 2000 + i) * (SPEAKER_FRAME_BYTES // 2) for i in range(6)]
        # With 1 frame queued during priming, pre-roll emits silence until preroll_frames (2) are ready.
        await buffer.put(speech_frames[0])
        self.assertEqual(buffer.pop_or_silence(), SILENCE_FRAME)
        pushed = [0]

        async def producer():
            for idx, frame in enumerate(speech_frames[1:], start=1):
                await buffer.put(frame)
                pushed.append(idx)

        task = asyncio.create_task(producer())
        await asyncio.sleep(0.02)
        # Bounded backpressure stops the producer at live_max_frames without dropping speech.
        self.assertEqual(len(pushed), 3)
        self.assertEqual(buffer.voiced_dropped, 0)

        drained = []
        for _ in range(len(speech_frames)):
            drained.append(buffer.pop_or_silence())
            await asyncio.sleep(0)
        await asyncio.wait_for(task, 1)
        self.assertEqual(drained, speech_frames)
        self.assertEqual(buffer.voiced_dropped, 0)

        # Short 1-frame utterances flush immediately once graceful EOF is marked.
        self.assertEqual(buffer.pop_or_silence(), SILENCE_FRAME)
        buffer.begin_utterance()
        await buffer.put(speech_frames[0])
        buffer.end_utterance()
        self.assertEqual(buffer.pop_or_silence(), speech_frames[0])

        # Barge-in clear immediately drops stale queued speech and unblocks any waiting producer.
        buffer.begin_utterance()
        for frame in speech_frames[:3]:
            await buffer.put(frame)
        buffer.clear()
        self.assertEqual(buffer.pop_or_silence(), SILENCE_FRAME)
        self.assertEqual(pcm_peak(scale_pcm(struct.pack("<2h", 1000, -2000), 0.5)), 1000)
        self.assertEqual(pcm_peak(scale_pcm(struct.pack("<2h", 1000, -2000), 0.0)), 0)

    def test_sdp_helpers_strip_mdns_and_enable_opus_fec(self):
        offer = (
            "v=0\r\n"
            "m=audio 40000 UDP/TLS/RTP/SAVPF 111 0\r\n"
            "a=rtpmap:111 opus/48000/2\r\n"
            "a=candidate:1 1 udp 2122260223 abcdef.local 50000 typ host\r\n"
            "a=candidate:2 1 udp 2122260222 203.0.113.5 50001 typ host\r\n"
        )
        cleaned = strip_mdns_candidates(offer)
        self.assertNotIn("abcdef.local", cleaned)
        self.assertIn("203.0.113.5", cleaned)

        fec_sdp = ensure_opus_fec_sdp(cleaned)
        self.assertIn("a=fmtp:111 minptime=10;useinbandfec=1", fec_sdp)
        self.assertTrue(answer_uses_opus(fec_sdp))
        self.assertFalse(answer_uses_opus("v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 0\r\na=rtpmap:0 PCMU/8000\r\n"))

    def test_check_no_plugins_allows_empty_and_rejects_installed_plugins(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            home = root / "home"
            work = root / "work"
            home.mkdir()
            work.mkdir()
            check_no_plugins(home, work)
            plugins_dir = home / ".gemini" / "antigravity-cli" / "plugins"
            plugins_dir.mkdir(parents=True)
            check_no_plugins(home, work)
            (plugins_dir / "third-party").mkdir()
            with self.assertRaisesRegex(TalkError, "disabled"):
                check_no_plugins(home, work)

    async def test_poll_events_wakes_immediately_when_ready_emits(self):
        self.call.session = SimpleNamespace(connected=True)
        self.call._startup_done.clear()

        async def emit_soon():
            await asyncio.sleep(0.03)
            self.call.emit("ready")
            self.call._startup_done.set()

        emitter = asyncio.create_task(emit_soon())
        reply = await asyncio.wait_for(self.call.poll_events(0), 1.0)
        await emitter
        self.assertEqual(reply["cursor"], 1)
        self.assertEqual([e["type"] for e in reply["events"]], ["ready"])

    def test_pty_voice_monitor_tracks_prompt_listening_and_self_heals_mute(self):
        monitor = PtyVoiceMonitor(unmute_cooldown=0.6)
        sent = []

        # CSI sequences with '>' (such as Kitty keyboard protocol \x1b[>4m) must NOT falsely trigger prompt_ready.
        monitor.feed(b"\x1b[>4m\x1b[>4;2m\x1b[>5u\nWelcome to the Antigravity CLI.\nSigning in...", now=0.8, send_keys=sent.append)
        self.assertFalse(monitor.prompt_ready.is_set())
        self.assertFalse(monitor.voice_started.is_set())
        self.assertFalse(monitor.listening.is_set())
        self.assertEqual(sent, [])

        # Terminal queries still receive instant replies.
        monitor.feed(b"\x1b[?2026$p\x1b[?u", now=0.85, send_keys=sent.append)
        self.assertIn(b"\x1b[?2026;2$y", sent)
        self.assertIn(b"\x1b[?0u", sent)
        sent.clear()

        # Real prompt banner sets prompt_ready.
        monitor.feed(b"Auto is now the default agent mode\r\n> \r\n", now=2.1, send_keys=sent.append)
        self.assertTrue(monitor.prompt_ready.is_set())
        self.assertFalse(monitor.voice_started.is_set())

        # Voice start and listening state transitions.
        monitor.feed(b"> /voice\r\nStarted voice chat \xc2\xb7 9:49AM\r\n", now=2.2, send_keys=sent.append)
        self.assertTrue(monitor.voice_started.is_set())
        self.assertFalse(monitor.listening.is_set())

        monitor.feed(b"listening \xc2\xb7 f6 mute \xc2\xb7 f7 hang up", now=4.1, send_keys=sent.append)
        self.assertTrue(monitor.listening.is_set())
        self.assertEqual(sent, [])

        # If agy ever shows muted, monitor sends one debounced F6 to unmute.
        monitor.feed(b"muted \xc2\xb7 f6 unmute \xc2\xb7 f7 hang up", now=5.0, send_keys=sent.append)
        monitor.feed(b"muted \xc2\xb7 f6 unmute \xc2\xb7 f7 hang up", now=5.2, send_keys=sent.append)
        self.assertEqual(sent, [START_VOICE])
        self.assertEqual(monitor.muted_count, 1)

    def test_read_session_state_fast_reads_messages_and_antigravity_binding(self):
        with tempfile.TemporaryDirectory() as temp:
            profile = Path(temp)
            db_path = profile / "state.db"
            turns = [("user", "Check build"), ("assistant", "Build is green")]
            count, digest = fingerprint(turns)
            with closing(sqlite3.connect(db_path)) as db:
                db.execute("CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, active INTEGER, compacted INTEGER)")
                db.execute("CREATE TABLE state_meta (key TEXT PRIMARY KEY, value TEXT)")
                db.execute("INSERT INTO messages VALUES (1, 'sess-1', 'user', 'Check build', 1, 0)")
                db.execute("INSERT INTO messages VALUES (2, 'sess-1', 'assistant', 'Build is green', 1, 0)")
                db.execute("INSERT INTO messages VALUES (3, 'sess-1', 'user', 'Compacted', 1, 1)")
                db.execute("INSERT INTO state_meta VALUES (?, ?)", (
                    "riptide.antigravity_session.v1:sess-1",
                    json.dumps({
                        "conversation_id": "conv-xyz",
                        "workspace": "/workspace",
                        "synced_count": count,
                        "synced_digest": digest,
                    }),
                ))
                db.commit()
            messages, binding = read_session_state_fast(profile, "sess-1")
            self.assertEqual(len(messages), 2)
            self.assertEqual([m["content"] for m in messages], ["Check build", "Build is green"])
            self.assertEqual(binding, SessionBinding("conv-xyz", "/workspace", count, digest, ".riptide-antigravity"))

    def test_summarize_sdp_and_media_diag_avoid_ips_and_bound_log_size(self):
        sample_sdp = (
            "v=0\r\n"
            "m=audio 40000 UDP/TLS/RTP/SAVPF 111 0\r\n"
            "a=rtpmap:111 opus/48000/2\r\n"
            "a=fmtp:111 minptime=10;useinbandfec=1\r\n"
            "a=candidate:1 1 udp 2130706431 192.168.1.42 40000 typ host\r\n"
            "a=candidate:2 1 udp 1694498815 203.0.113.5 40001 typ srflx\r\n"
            "m=application 40000 UDP/DTLS/SCTP webrtc-datachannel\r\n"
            "a=rtpmap:99 ignored/90000\r\n"
        )
        summary = summarize_sdp(sample_sdp)
        self.assertEqual(summary["audio_codecs"], ["rtpmap:111 opus/48000/2", "fmtp:111 minptime=10;useinbandfec=1"])
        self.assertEqual(summary["candidates"], {"host": 1, "srflx": 1})
        self.assertNotIn("192.168.1.42", json.dumps(summary))
        self.assertEqual(pcm_peak(struct.pack("<4h", 0, -1200, 450, 300)), 1200)

        with tempfile.TemporaryDirectory() as temp:
            log_dir = Path(temp) / "diag"
            log_dir.mkdir(mode=0o700)
            log_path = log_dir / "call-media.log"
            append_media_diag("test_event", log_path=log_path, mic_frames=12)
            lines = log_path.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(lines), 1)
            entry = json.loads(lines[0])
            self.assertEqual(entry["event"], "test_event")
            self.assertEqual(entry["mic_frames"], 12)
            # Missing directory is skipped silently.
            append_media_diag("ignored", log_path=Path(temp) / "missing" / "call.log")

    async def test_wait_for_voice_input_retries_start_key_until_microphone_attaches(self):
        media = CallMedia(Path("/tmp"), os.getuid(), os.getgid())
        cli = SimpleNamespace(returncode=None)
        retries = 0

        async def fake_retry():
            nonlocal retries
            retries += 1
            if retries >= 2:
                media._mic_connected.set()

        await media.wait_for_voice_input(cli, retry=fake_retry, retry_interval=0.05)

        self.assertEqual(retries, 2)

    async def test_cli_output_disables_agy_auto_update(self):
        captured = {}

        class FakeProc:
            returncode = 0
            pid = 999999

            async def communicate(self):
                return b"[]", b""

        async def fake_exec(*args, **kwargs):
            captured["env"] = kwargs.get("env")
            return FakeProc()

        with patch("antigravity_call.asyncio.create_subprocess_exec", side_effect=fake_exec):
            out = await GoogleCall.cli_output(Path("/tmp"), "plugin", "list", "--json")

        self.assertEqual(out, b"[]")
        self.assertEqual(captured["env"].get("AGY_CLI_DISABLE_AUTO_UPDATE"), "true")


@unittest.skipUnless(os.environ.get("RIPTIDE_TEST_GOOGLE_MEDIA") == "1", "runs in the isolated Linux audio fixture")
class GoogleCallMediaTests(unittest.IsolatedAsyncioTestCase):
    async def test_webrtc_audio_reaches_the_cli_devices_in_both_directions(self):
        from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription

        class PhoneMicrophone(AudioStreamTrack):
            async def recv(self):
                frame = await super().recv()
                frame.planes[0].update(b"".join(struct.pack("<h", round(5000 * math.sin(index * 0.17)))
                                                for index in range(frame.samples)))
                return frame

        def volume(data):
            return max((abs(item[0]) for item in struct.iter_unpack("<h", data)), default=0)

        account = pwd.getpwnam(ACCOUNT)
        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        received = asyncio.Queue()
        peer.on("track", received.put_nowait)
        peer.addTrack(PhoneMicrophone())
        await peer.setLocalDescription(await peer.createOffer())
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            os.chown(path, -1, account.pw_gid)
            path.chmod(0o750)
            media = CallMedia(path, account.pw_uid, account.pw_gid)
            try:
                answer = await media.start(peer.localDescription.sdp)
                await peer.setRemoteDescription(RTCSessionDescription(type="answer", sdp=answer))
                async with asyncio.timeout(7):
                    while peer.connectionState != "connected" or not media.connected:
                        await asyncio.sleep(0.05)
                recorder = await media.process(
                    str(path / "bin" / "parec"), "--rate=16000", "--channels=1", "--format=s16le", "--latency-msec=40",
                    stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                )
                try:
                    await media.wait_for_voice_input(recorder)
                except OSError as error:
                    if recorder.returncode is not None:
                        self.fail((await recorder.stderr.read()).decode("utf-8", "replace"))
                    raise error
                for _ in range(40):
                    if volume(await asyncio.wait_for(recorder.stdout.readexactly(1600), 2)) > 500:
                        break
                else:
                    self.fail("The virtual CLI microphone received only silence")
                speaker = await asyncio.wait_for(received.get(), 3)
                # Verify two consecutive paplay turns both reach the phone cleanly without dropping speech.
                tone = b"".join(struct.pack("<h", round(5500 * math.sin(index * 0.23))) for index in range(12000))
                for _turn in range(2):
                    playback = await media.process(
                        str(path / "bin" / "paplay"), "--raw", "--rate=24000", "--channels=1", "--format=s16le",
                        "--latency-msec=60", stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL,
                    )
                    playback.stdin.write(tone)
                    await playback.stdin.drain()
                    playback.stdin.close()
                    for _ in range(120):
                        frame = await asyncio.wait_for(speaker.recv(), 2)
                        valid = bytes(frame.planes[0])[:frame.samples * frame.layout.nb_channels * 2]
                        if volume(valid) > 500:
                            break
                    else:
                        self.fail("The phone received only silence from the virtual CLI speaker")
                    await asyncio.wait_for(playback.wait(), 3)
                self.assertEqual(media._speaker_buffer.voiced_dropped, 0)
            finally:
                await peer.close()
                await media.close()

    async def test_speaker_audio_stays_low_latency_after_startup_delay(self):
        from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription

        def volume(data):
            return max((abs(item[0]) for item in struct.iter_unpack("<h", data)), default=0)

        account = pwd.getpwnam(ACCOUNT)
        peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        received = asyncio.Queue()
        peer.on("track", received.put_nowait)
        peer.addTrack(AudioStreamTrack())
        await peer.setLocalDescription(await peer.createOffer())
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            os.chown(path, -1, account.pw_gid)
            path.chmod(0o750)
            media = CallMedia(path, account.pw_uid, account.pw_gid)
            try:
                answer = await media.start(peer.localDescription.sdp)
                # Simulate CLI boot + voice startup occurring before the SDP answer reaches the phone.
                await asyncio.sleep(3.0)
                await peer.setRemoteDescription(RTCSessionDescription(type="answer", sdp=answer))
                async with asyncio.timeout(7):
                    while peer.connectionState != "connected" or not media.connected:
                        await asyncio.sleep(0.05)
                speaker = await asyncio.wait_for(received.get(), 3)
                # Drain any initial frames already queued on the receiver before injecting the tone.
                for _ in range(15):
                    await asyncio.wait_for(speaker.recv(), 2)
                playback = await media.process(
                    str(path / "bin" / "paplay"), "--raw", "--rate=24000", "--channels=1", "--format=s16le",
                    "--latency-msec=60", stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL,
                )
                playback.stdin.write(b"".join(struct.pack("<h", round(5500 * math.sin(index * 0.23)))
                                               for index in range(12000)))
                await playback.stdin.drain()
                playback.stdin.close()
                for _ in range(35):  # 700 ms ceiling; would fail with multi-second pre-connect backlog.
                    frame = await asyncio.wait_for(speaker.recv(), 2)
                    valid = bytes(frame.planes[0])[:frame.samples * frame.layout.nb_channels * 2]
                    if volume(valid) > 500:
                        break
                else:
                    self.fail("Speaker audio was delayed past 700 ms after a 3-second startup wait")
                await asyncio.wait_for(playback.wait(), 3)
            finally:
                await peer.close()
                await media.close()
