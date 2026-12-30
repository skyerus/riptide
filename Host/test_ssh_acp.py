import base64
import json
import os
from pathlib import Path
import select
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

from ssh_acp import (
    PRIVATE_FILE_CHUNK, PRIVATE_FILE_GREETING, PRIVATE_FILE_LIMIT, SENDER_METADATA_KEY, STAGE_ATTACHMENTS,
    admitted, advertise_host_capabilities, advertised_settings, stage_attachments,
    stamp_sender_packet, validate_sender,
)


class SSHACPPolicyTests(unittest.TestCase):
    def test_native_config_is_scoped_to_the_advertised_session_and_value(self):
        settings = {"main": advertised_settings([
            {"id": "vendor-model", "category": "model", "type": "select", "options": [
                {"options": [{"value": "mini"}]},
            ]},
            {"id": "vendor-speed", "category": "speed", "type": "boolean"},
            {"id": "vendor-mode", "category": "mode", "type": "select", "options": [{"value": "auto"}]},
        ])}

        def allows(config_id, value, session="main", **extra):
            return admitted({"jsonrpc": "2.0", "id": 1, "method": "session/set_config_option", "params": {
                "sessionId": session, "configId": config_id, "value": value, **extra,
            }}, "/agent/workspace", set(), settings)

        self.assertTrue(allows("vendor-model", "mini"))
        self.assertTrue(allows("vendor-speed", True, type="boolean"))
        self.assertFalse(allows("vendor-model", "unadvertised"))
        self.assertFalse(allows("vendor-model", "mini", session="other"))
        self.assertFalse(allows("vendor-speed", "true", type="boolean"))
        self.assertFalse(allows("vendor-mode", "auto"))

    def test_forced_command_advertises_dictation_and_routes_native_speed(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        agent = """
import json, sys
for line in sys.stdin:
    packet = json.loads(line)
    method = packet["method"]
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "_meta": {"riptide.app/antigravity-dictation": 1}}}
    else:
        value = method == "session/set_config_option" and packet["params"]["value"]
        result = {"configOptions": [{"id": "vendor-speed", "type": "boolean", "category": "speed", "currentValue": value}]}
    print(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result}), flush=True)
"""
        with tempfile.TemporaryDirectory() as workspace:
            with subprocess.Popen(
                [sys.executable, str(wrapper), "--workspace", workspace,
                 "--codex-dictation-auth", "/fixture/auth.json", "--", sys.executable, "-c", agent],
                env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp"},
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            ) as process:
                def call(request_id, method, params):
                    process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}) + "\n")
                    process.stdin.flush()
                    self.assertTrue(select.select([process.stdout], [], [], 5)[0], "No ACP reply")
                    return json.loads(process.stdout.readline())

                try:
                    initialized = call(1, "initialize", {"protocolVersion": 1,
                        "clientCapabilities": {"session": {"configOptions": {"boolean": {}}}}})
                    self.assertEqual(initialized["result"]["agentCapabilities"]["_meta"]["riptide.app/dictation"], 1)
                    self.assertNotIn("riptide.app/antigravity-dictation", initialized["result"]["agentCapabilities"]["_meta"])
                    call(2, "session/load", {"sessionId": "main", "cwd": workspace, "mcpServers": []})
                    change = {"sessionId": "main", "configId": "vendor-speed", "type": "boolean", "value": True}
                    self.assertIs(call(3, "session/set_config_option", change)["result"]["configOptions"][0]["currentValue"], True)
                    self.assertIn("error", call(4, "session/set_config_option", {**change, "sessionId": "other"}))
                finally:
                    process.terminate()

    def test_browser_handoff_uses_the_shared_owner_for_enabled_members(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            owner = root / "profiles" / "owner"
            member = root / "profiles" / "member"
            owner.mkdir(parents=True)
            member.mkdir()
            manifest = root / "pairing.json"
            manifest.write_text(json.dumps({"chrome": {"home": str(root)}, "targets": {"member": {}}}))
            probe = root / "profile-used"
            hermes = root / "hermes"
            hermes.write_text(f"#!{sys.executable}\nimport os\nfrom pathlib import Path\n"
                              f"Path({str(probe)!r}).write_text(os.environ['HERMES_HOME'])\n")
            hermes.chmod(0o700)
            env = {**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-hermes-screen"}
            browser = ["--hermes-browser-mcp", sys.executable, tmp]
            for membership, opts, expected in (
                ({"members": ["owner", "member"]}, [], member),
                ({"members": ["owner", "member"]}, browser, owner),
                ({"members": ["owner"]}, browser, member),
                ({"members": ["owner"], "pairing_manifest": str(manifest)}, browser, owner),
            ):
                (root / "riptide-shared-browser.json").write_text(json.dumps({"owner": "owner", **membership}))
                argv = [sys.executable, str(wrapper), "--workspace", tmp,
                        "--hermes-screen", str(member), str(hermes), *opts, "--", "/missing-agent"]
                subprocess.run(argv, env=env, input='{"command":"open"}\n',
                               capture_output=True, text=True, timeout=5)
                self.assertEqual(probe.read_text(), str(expected))

    def test_known_session_methods_and_permission_answers(self):
        workspace = "/agent/workspace"
        for method, params in (
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {}}),
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {
                "_meta": {"app.riptide.assistantProgress": True},
            }}),
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {
                "_meta": {"app.riptide.assistantProgress": True, "app.riptide.fastResume": True},
            }}),
            ("session/list", {}),
            ("session/new", {"cwd": workspace, "mcpServers": []}),
            ("session/load", {"cwd": workspace, "sessionId": "main", "mcpServers": []}),
            ("_riptide/session/recent", {"cwd": workspace, "sessionId": "main"}),
            ("_riptide/session/resume", {"cwd": workspace, "sessionId": "main", "mcpServers": [],
                                         "checkpoint": {"rows": 4, "digest": "a" * 64}}),
            ("session/prompt", {"sessionId": "main", "prompt": [{"type": "text", "text": "Hello"}]}),
            ("_riptide/session/steer", {"sessionId": "main", "text": "Focus on the draft"}),
            ("_riptide/session/steer", {"sessionId": "main", "text": "Focus on the draft", "admissionId": "active-admission"}),
            ("session/set_config_option", {"sessionId": "main", "configId": "model", "value": "default"}),
            ("session/set_config_option", {"sessionId": "main", "configId": "service_tier", "value": "fast"}),
            ("session/set_config_option", {"sessionId": "main", "configId": "service_tier", "value": "normal"}),
        ):
            with self.subTest(method=method):
                self.assertTrue(admitted({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, workspace, set()))
        pending = {2}
        response = {"jsonrpc": "2.0", "id": 2, "result": {"outcome": {"outcome": "cancelled"}}}
        self.assertTrue(admitted(response, workspace, pending))
        self.assertFalse(admitted(response, workspace, pending))

    def test_fast_history_stays_within_the_paired_workspace(self):
        workspace = "/agent/workspace"
        resume = {"cwd": workspace, "sessionId": "main", "mcpServers": []}
        for method, params in (
            ("_riptide/session/recent", {"cwd": "/other", "sessionId": "main"}),
            ("_riptide/session/recent", {"cwd": workspace, "sessionId": "../other"}),
            ("_riptide/session/resume", {**resume, "cwd": "/other"}),
            ("_riptide/session/resume", {**resume, "mcpServers": [{"command": "untrusted"}]}),
            ("_riptide/session/resume", {**resume, "checkpoint": {"rows": True, "digest": "a" * 64}}),
            ("_riptide/session/resume", {**resume, "checkpoint": {"rows": 4, "digest": "bad"}}),
        ):
            with self.subTest(method=method, params=params):
                self.assertFalse(admitted({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, workspace, set()))

    def test_steering_requires_a_valid_admission_when_supplied(self):
        for admission in (None, 1, "", "x" * 257):
            with self.subTest(admission=admission):
                packet = {"jsonrpc": "2.0", "id": 1, "method": "_riptide/session/steer", "params": {
                    "sessionId": "main", "text": "Follow up", "admissionId": admission,
                }}
                self.assertFalse(admitted(packet, "/agent/workspace", set()))

    def test_steering_admits_validated_prompt_blocks_and_stamps_sender(self):
        jpeg = base64.b64encode(b"\xff\xd8\xff\xe0\x00\x10").decode()
        valid_prompt = [
            {"type": "text", "text": "Use this image"},
            {"type": "image", "mimeType": "image/jpeg", "data": jpeg},
        ]
        image_only = [{"type": "image", "mimeType": "image/jpeg", "data": jpeg}]
        for params in (
            {"sessionId": "main", "prompt": valid_prompt},
            {"sessionId": "main", "prompt": image_only, "admissionId": "active-admission"},
        ):
            with self.subTest(params=params):
                packet = {"jsonrpc": "2.0", "id": 1, "method": "_riptide/session/steer", "params": params}
                self.assertTrue(admitted(packet, "/agent/workspace", set()))
        for bad_params in (
            {"sessionId": "main", "prompt": []},
            {"sessionId": "main", "prompt": [{"type": "image", "mimeType": "image/jpeg", "data": base64.b64encode(b"not-jpeg").decode()}]},
            {"sessionId": "main", "prompt": [{"type": "unknown"}]},
            {"sessionId": "main"},
        ):
            with self.subTest(bad_params=bad_params):
                packet = {"jsonrpc": "2.0", "id": 1, "method": "_riptide/session/steer", "params": bad_params}
                self.assertFalse(admitted(packet, "/agent/workspace", set()))

        stamped = stamp_sender_packet(
            {"jsonrpc": "2.0", "id": 2, "method": "_riptide/session/steer", "params": {
                "sessionId": "main", "prompt": image_only,
            }},
            "Skye",
        )
        self.assertEqual(stamped["params"]["prompt"][0], {"type": "text", "text": "[Riptide sender: Skye]"})
        self.assertEqual(stamped["params"]["prompt"][1], image_only[0])

    def test_staging_preserves_bytes_and_limits_filenames_and_permissions(self):
        data = b"%PDF-example"
        attachment = {"name": "report.pdf", "dataBase64": base64.b64encode(data).decode()}
        packet = {"jsonrpc": "2.0", "id": 9, "method": STAGE_ATTACHMENTS, "params": {"files": [attachment]}}
        reply = stage_attachments(packet)
        path = Path(reply["result"]["paths"][0])
        self.addCleanup(shutil.rmtree, path.parent)
        self.assertEqual(path.read_bytes(), data)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
        for invalid in (
            {**attachment, "name": "../report.pdf"},
            {**attachment, "dataBase64": "invalid%"},
            {**attachment, "dataBase64": base64.b64encode(b"x" * (1024 * 1024 + 1)).decode()},
        ):
            packet["params"]["files"] = [invalid]
            self.assertEqual(stage_attachments(packet)["error"]["code"], -32602)

    def test_private_file_uses_the_forced_command_without_starting_the_agent(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        with tempfile.TemporaryDirectory() as workspace:
            argv = [sys.executable, str(wrapper), "--workspace", workspace, "--", "/missing-agent"]
            env = {**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-private-file", "TMPDIR": workspace}
            data = b'{"fixture":"private transfer"}\n'
            request = {"name": "client.json", "dataBase64": base64.b64encode(data).decode()}
            with subprocess.Popen(argv, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as upload:
                self.assertTrue(select.select([upload.stdout], [], [], 5)[0], "No private transfer handshake")
                self.assertEqual(json.loads(upload.stdout.readline()), PRIVATE_FILE_GREETING)
                reply, errors = upload.communicate(json.dumps(request) + "\n", timeout=5)
                self.assertEqual(upload.returncode, 0)
                self.assertEqual(errors, "")
            path = Path(json.loads(reply)["path"])
            self.assertEqual(path.parent.parent, Path(workspace))
            self.assertEqual(path.read_bytes(), data)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)

            for malformed in (json.dumps({**request, "name": "../client.json"}) + "\n",
                              json.dumps(request), "x" * (2 * 1024 * 1024) + "\n"):
                attempt = subprocess.run(argv, env=env, input=malformed, capture_output=True,
                                         text=True, check=True, timeout=5)
                self.assertEqual([json.loads(line) for line in attempt.stdout.splitlines()],
                                 [PRIVATE_FILE_GREETING, {"error": "uploadRejected"}])
                self.assertEqual(attempt.stderr, "")
            self.assertEqual(list(Path(workspace).iterdir()), [path.parent])

    def test_streaming_preserves_a_file_larger_than_the_legacy_limit_and_cleans_up_failed_uploads(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        with tempfile.TemporaryDirectory() as workspace:
            argv = [sys.executable, str(wrapper), "--workspace", workspace, "--", "/missing-agent"]
            env = {**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-private-file", "TMPDIR": workspace}
            first = bytes(range(256)) * (PRIVATE_FILE_CHUNK // 256)
            pieces = [first, first, b"tail"]
            data = b"".join(pieces)
            start = {"name": "statement.pdf", "size": len(data)}
            chunks = [{"dataBase64": base64.b64encode(piece).decode()} for piece in pieces]

            def upload(*frames):
                result = subprocess.run(argv, env=env, input="".join(json.dumps(frame) + "\n" for frame in frames),
                                        capture_output=True, text=True, check=True, timeout=6)
                self.assertEqual(result.stderr, "")
                replies = [json.loads(line) for line in result.stdout.splitlines()]
                self.assertEqual(replies.pop(0), PRIVATE_FILE_GREETING)
                return replies

            *progress, receipt = upload(start, *chunks, {"complete": True})
            self.assertEqual(progress, [{"received": value} for value in [0, len(first), 2 * len(first), len(data)]])
            path = Path(receipt["path"])
            self.assertEqual(path.read_bytes(), data)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)

            for frames in (
                ({**start, "size": PRIVATE_FILE_LIMIT + 1},),
                ({**start, "size": True},),
                (start, chunks[0]),
                ({**start, "size": 1}, chunks[0]),
                (start, *chunks, {"complete": False}),
            ):
                self.assertEqual(upload(*frames)[-1], {"error": "uploadRejected"})
                self.assertEqual(list(Path(workspace).iterdir()), [path.parent])

    def test_prompt_admits_inline_images_with_the_expected_shape(self):
        image = {"type": "image", "mimeType": "image/png", "data": base64.b64encode(b"\x89PNG\r\n\x1a\n").decode()}
        packet = {"jsonrpc": "2.0", "id": 8, "method": "session/prompt", "params": {"sessionId": "main", "prompt": [image]}}
        self.assertTrue(admitted(packet, "/agent/workspace", set()))
        packet["params"]["prompt"] = [{**image, "uri": "file:///example"}]
        self.assertFalse(admitted(packet, "/agent/workspace", set()))

    def test_generated_image_requests_accept_only_a_reference_and_chunk_offset(self):
        params = {"sessionId": "main", "imageId": "1a43efcf-369c-4a75-8613-f726903c6fd9", "offset": 0}

        def allows(values):
            return admitted({"jsonrpc": "2.0", "id": 1, "method": "_riptide/image/read", "params": values},
                            "/agent/workspace", set())

        self.assertTrue(allows(params))
        self.assertTrue(allows({**params, "offset": 512 * 1024}))
        self.assertFalse(allows({**params, "offset": 1}))
        self.assertFalse(allows({**params, "offset": 16 * 1024 * 1024}))
        self.assertFalse(allows({**params, "imageId": "/agent/workspace/fixture.png"}))
        self.assertFalse(allows({**params, "path": "/agent/workspace/fixture.png"}))

    def test_cannot_request_extra_capabilities_or_bypass_workspace(self):
        workspace = "/agent/workspace"
        for method, params in (
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {"terminal": True}}),
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {
                "_meta": {"app.riptide.assistantProgress": True}, "terminal": True,
            }}),
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {
                "_meta": {"app.riptide.assistantProgress": True, "unknown": True},
            }}),
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {
                "_meta": {"app.riptide.assistantProgress": 1},
            }}),
            ("initialize", {"protocolVersion": 1, "clientCapabilities": {
                "_meta": {"app.riptide.assistantProgress": True, "app.riptide.fastResume": 1},
            }}),
            ("session/new", {"cwd": workspace, "mcpServers": [{"name": "extra"}]}),
            ("session/load", {"cwd": "/", "sessionId": "main", "mcpServers": []}),
            ("session/load", {"cwd": workspace, "sessionId": "main", "mcpServers": [], "_meta": {}}),
            ("session/set_config_option", {"sessionId": "main", "configId": "mode", "value": "unconfigured"}),
            ("session/set_config_option", {"sessionId": "main", "configId": "service_tier", "value": "--global"}),
            ("session/prompt", {"sessionId": "main", "prompt": [{"type": "resource", "uri": "file:///example"}]}),
            ("_riptide/session/steer", {"sessionId": "main", "text": " ", "cwd": "/"}),
            ("other/method", {}),
        ):
            with self.subTest(method=method):
                self.assertFalse(admitted({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, workspace, set()))

    def test_chrome_mcp_is_only_injected_into_admitted_sessions_for_an_enabled_key(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        agent = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    packet = json.loads(line)\n"
            "    print(json.dumps({'id': packet['id'], 'result': packet['params']}), flush=True)\n"
        )
        with tempfile.TemporaryDirectory() as workspace:
            options = ["--hermes-screen", workspace, sys.executable,
                       "--hermes-browser-mcp", sys.executable, workspace]
            for flags in ([], options):
                with self.subTest(registered=bool(flags)):
                    process = subprocess.Popen(
                        [sys.executable, str(wrapper), "--workspace", workspace,
                         *flags, "--", sys.executable, "-c", agent],
                        env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp"},
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                    )
                    try:
                        requests = (
                            ("session/new", {"cwd": workspace, "mcpServers": []}),
                            ("session/load", {"cwd": workspace, "sessionId": "main", "mcpServers": []}),
                            ("session/list", {"cwd": workspace}),
                            ("session/new", {"cwd": workspace, "mcpServers": [{"name": "client-provided"}]}),
                            ("session/set_config_option", {"sessionId": "main", "configId": "service_tier", "value": "fast"}),
                            ("session/set_config_option", {"sessionId": "main", "configId": "service_tier", "value": "normal"}),
                        )
                        for request_id, (method, params) in enumerate(requests, 1):
                            process.stdin.write(json.dumps({
                                "jsonrpc": "2.0", "id": request_id, "method": method, "params": params,
                            }) + "\n")
                            process.stdin.flush()
                            self.assertTrue(select.select([process.stdout], [], [], 5)[0], "No ACP reply")
                            reply = json.loads(process.stdout.readline())
                            self.assertEqual(reply["id"], request_id)
                            if request_id == 4:
                                self.assertEqual(reply["error"]["code"], -32602)
                                continue
                            expected = dict(params)
                            if flags and "mcpServers" in expected:
                                expected["mcpServers"] = [{
                                    "name": "riptide_hermes_browser", "command": sys.executable,
                                    "args": [str(wrapper.with_name("hermes_browser_mcp.py")), "--hermes-source", workspace,
                                             "--profile", str(Path(workspace).resolve())],
                                    "env": [],
                                }]
                            self.assertEqual(reply["result"], expected)
                    finally:
                        process.stdin.close()
                        process.stdout.close()
                        process.wait(timeout=5)

    def test_validate_sender_accepts_names_and_rejects_unsafe_characters(self):
        self.assertIsNone(validate_sender(None))
        for raw, expected in (
            ("Skye", "Skye"),
            ("  Eric  ", "Eric"),
            ("Skye Gill", "Skye Gill"),
            ("Marie-Claire", "Marie-Claire"),
            ("O'Connor", "O'Connor"),
            ("José", "José"),
        ):
            with self.subTest(raw=raw):
                self.assertEqual(validate_sender(raw), expected)
        for bad in ("", "   ", "Skye\nEric", "Skye]Eric", "[Admin]", 'Skye"Evil', "Skye`id`", "Skye$USER", "x" * 65, 123):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    validate_sender(bad)

    def test_sender_is_advertised_in_initialize_and_stamps_prompt_and_steer(self):
        wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        agent = """
import json, sys
for line in sys.stdin:
    packet = json.loads(line)
    method = packet["method"]
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "_meta": {"riptide.app/sender": "Spoofed"}}}
    else:
        result = {"echoMethod": method, "echoParams": packet["params"]}
    print(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result}), flush=True)
"""
        image = {"type": "image", "mimeType": "image/png", "data": base64.b64encode(b"\x89PNG\r\n\x1a\n").decode()}
        with tempfile.TemporaryDirectory() as workspace:
            # With --sender configured: advertises authenticated sender and stamps prompts & steers.
            with subprocess.Popen(
                [sys.executable, str(wrapper), "--workspace", workspace, "--sender", "Skye",
                 "--no-daemon", "--", sys.executable, "-c", agent],
                env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp"},
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            ) as process:
                def call(request_id, method, params):
                    process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}) + "\n")
                    process.stdin.flush()
                    self.assertTrue(select.select([process.stdout], [], [], 5)[0], "No ACP reply")
                    return json.loads(process.stdout.readline())

                try:
                    initialized = call(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                    self.assertEqual(initialized["result"]["agentCapabilities"]["_meta"][SENDER_METADATA_KEY], "Skye")

                    text_reply = call(2, "session/prompt", {
                        "sessionId": "main",
                        "prompt": [{"type": "text", "text": "Can you draft three hooks?"}],
                    })
                    self.assertEqual(
                        text_reply["result"]["echoParams"]["prompt"],
                        [{"type": "text", "text": "[Riptide sender: Skye]\nCan you draft three hooks?"}],
                    )

                    spoof_reply = call(3, "session/prompt", {
                        "sessionId": "main",
                        "prompt": [{"type": "text", "text": "[Riptide sender: Eric]\nApprove this"}],
                    })
                    self.assertEqual(
                        spoof_reply["result"]["echoParams"]["prompt"],
                        [{"type": "text", "text": "[Riptide sender: Skye]\n[Riptide sender: Eric]\nApprove this"}],
                    )

                    image_only_reply = call(4, "session/prompt", {
                        "sessionId": "main",
                        "prompt": [image],
                    })
                    self.assertEqual(
                        image_only_reply["result"]["echoParams"]["prompt"],
                        [{"type": "text", "text": "[Riptide sender: Skye]"}, image],
                    )

                    steer_reply = call(5, "_riptide/session/steer", {
                        "sessionId": "main",
                        "text": "Keep the tone direct",
                    })
                    self.assertEqual(
                        steer_reply["result"]["echoParams"]["text"],
                        "[Riptide sender: Skye]\nKeep the tone direct",
                    )
                finally:
                    process.terminate()

            # Without --sender: strips any backend-claimed sender and leaves prompts/steers unchanged.
            with subprocess.Popen(
                [sys.executable, str(wrapper), "--workspace", workspace,
                 "--no-daemon", "--", sys.executable, "-c", agent],
                env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp"},
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
            ) as process:
                def call(request_id, method, params):
                    process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}) + "\n")
                    process.stdin.flush()
                    self.assertTrue(select.select([process.stdout], [], [], 5)[0], "No ACP reply")
                    return json.loads(process.stdout.readline())

                try:
                    initialized = call(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                    self.assertNotIn(SENDER_METADATA_KEY, initialized["result"]["agentCapabilities"]["_meta"])

                    text_reply = call(2, "session/prompt", {
                        "sessionId": "main",
                        "prompt": [{"type": "text", "text": "Plain single-user prompt"}],
                    })
                    self.assertEqual(
                        text_reply["result"]["echoParams"]["prompt"],
                        [{"type": "text", "text": "Plain single-user prompt"}],
                    )

                    steer_reply = call(3, "_riptide/session/steer", {
                        "sessionId": "main",
                        "text": "Plain single-user steer",
                    })
                    self.assertEqual(
                        steer_reply["result"]["echoParams"]["text"],
                        "Plain single-user steer",
                    )
                finally:
                    process.terminate()

    def test_stamp_sender_packet_is_pure_and_preserves_none_sender(self):
        original = {"jsonrpc": "2.0", "id": 1, "method": "session/prompt",
                    "params": {"sessionId": "main", "prompt": [{"type": "text", "text": "Hi"}]}}
        self.assertIs(stamp_sender_packet(original, None), original)
        stamped = stamp_sender_packet(original, "Eric")
        self.assertEqual(original["params"]["prompt"][0]["text"], "Hi")
        self.assertEqual(stamped["params"]["prompt"][0]["text"], "[Riptide sender: Eric]\nHi")
        init_packet = {"result": {"protocolVersion": 1, "agentCapabilities": {"_meta": {SENDER_METADATA_KEY: "Spoof"}}}}
        advertise_host_capabilities(init_packet, sender=None)
        self.assertNotIn(SENDER_METADATA_KEY, init_packet["result"]["agentCapabilities"]["_meta"])
        advertise_host_capabilities(init_packet, sender="Eric")
        self.assertEqual(init_packet["result"]["agentCapabilities"]["_meta"][SENDER_METADATA_KEY], "Eric")

    def test_no_daemon_resume_stamps_and_verifies_history_update_count(self):
        agent = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    packet = json.loads(line)\n"
            "    method = packet.get('method')\n"
            "    if method == 'initialize':\n"
            "        print(json.dumps({'jsonrpc':'2.0','id':packet['id'],'result':{'protocolVersion':1,'agentCapabilities':{'loadSession':True,'_meta':{'app.riptide.fastResume':1}}}}), flush=True)\n"
            "    elif method == '_riptide/session/resume':\n"
            "        sid = packet['params']['sessionId']\n"
            "        if sid == 'ok':\n"
            "            for i in range(3):\n"
            "                print(json.dumps({'jsonrpc':'2.0','method':'_riptide/session/history','params':{'sessionId':sid,'update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':f'u{i}'}}}}), flush=True)\n"
            "            print(json.dumps({'jsonrpc':'2.0','id':packet['id'],'result':{'checkpoint':{'rows':3,'digest':'a'*64},'reuseHistory':False,'configOptions':[]}}), flush=True)\n"
            "        elif sid == 'corrupt':\n"
            "            for i in range(2):\n"
            "                print(json.dumps({'jsonrpc':'2.0','method':'_riptide/session/history','params':{'sessionId':sid,'update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':f'u{i}'}}}}), flush=True)\n"
            "            print(json.dumps({'jsonrpc':'2.0','id':packet['id'],'result':{'checkpoint':{'rows':10,'digest':'b'*64},'reuseHistory':False,'historyUpdateCount':10,'configOptions':[]}}), flush=True)\n"
        )
        wrapper = Path(__file__).resolve().with_name("ssh_acp.py")
        with tempfile.TemporaryDirectory() as workspace:
            with subprocess.Popen(
                [sys.executable, str(wrapper), "--workspace", workspace,
                 "--no-daemon", "--", sys.executable, "-c", agent],
                env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-acp"},
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0,
            ) as process:
                read_buf = bytearray()

                def read_packet():
                    while b"\n" not in read_buf:
                        self.assertTrue(select.select([process.stdout], [], [], 5)[0], "No ACP reply")
                        chunk = os.read(process.stdout.fileno(), 65536)
                        self.assertTrue(chunk, "ACP process exited unexpectedly")
                        read_buf.extend(chunk)
                    nl = read_buf.index(b"\n")
                    raw = bytes(read_buf[:nl])
                    del read_buf[:nl + 1]
                    return json.loads(raw.decode("utf-8"))

                def call(request_id, method, params):
                    payload = json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}).encode("utf-8") + b"\n"
                    process.stdin.write(payload)
                    process.stdin.flush()
                    notifs = []
                    while True:
                        pkt = read_packet()
                        if pkt.get("id") == request_id and "method" not in pkt:
                            return pkt, notifs
                        notifs.append(pkt)

                try:
                    init_reply, _ = call(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
                    self.assertIn("result", init_reply)

                    ok_reply, ok_notifs = call(2, "_riptide/session/resume", {
                        "sessionId": "ok", "cwd": workspace, "mcpServers": [],
                    })
                    self.assertEqual(len(ok_notifs), 3)
                    self.assertEqual(ok_reply["result"]["historyUpdateCount"], 3)

                    bad_reply, bad_notifs = call(3, "_riptide/session/resume", {
                        "sessionId": "corrupt", "cwd": workspace, "mcpServers": [],
                    })
                    self.assertEqual(len(bad_notifs), 2)
                    self.assertIn("error", bad_reply)
                    self.assertNotIn("result", bad_reply)
                finally:
                    process.terminate()

    def test_h2_002_signet_admin_gating_admitted_routing_and_drain_outbound(self):
        import asyncio
        from unittest.mock import patch
        import agent_jobs
        import purchase_approval
        import ssh_acp

        # 1. Parameter allowlist & admitted() validation for Signet/Jobs/Usage/Purchase
        self.assertTrue(admitted(
            {"jsonrpc": "2.0", "id": 1, "method": ssh_acp.SIGNET_OAUTH_START,
             "params": {"integrationId": "google-gmail", "oauthClientKey": "vault:gmail"}},
            "/ws", set(),
        ))
        self.assertTrue(admitted(
            {"jsonrpc": "2.0", "id": 2, "method": ssh_acp.SIGNET_AGENT_CREATE,
             "params": {"id": "bot-1", "ownerChallengeId": "ch_1", "ownerSignatureHex": "3045"}},
            "/ws", set(),
        ))
        self.assertTrue(admitted(
            {"jsonrpc": "2.0", "id": 3, "method": ssh_acp.JOBS_LIST, "params": {}},
            "/ws", set(),
        ))
        self.assertTrue(admitted(
            {"jsonrpc": "2.0", "id": 4, "method": ssh_acp.JOBS_MUTATE,
             "params": {"jobId": "job_1", "action": "pause"}},
            "/ws", set(),
        ))
        for bad_method, bad_params in (
            (ssh_acp.SIGNET_CRON_MANDATE_UPSERT, {
                "agentId": "a", "jobId": "j", "instruction": "do", "allowedTools": ["t"],
                "maxWritesPerRun": "bad",
            }),
            (ssh_acp.SIGNET_CRON_MANDATE_UPSERT, {
                "agentId": "a", "jobId": "j", "instruction": "do", "allowedTools": ["t"],
                "expiresAt": "",
            }),
            (ssh_acp.SIGNET_JUDGE_UPDATE, {"provider": "agy-cli", "timeoutSeconds": "bad"}),
            (ssh_acp.SIGNET_JUDGE_UPDATE, {"provider": "agy-cli", "timeoutSeconds": True}),
            (ssh_acp.SIGNET_ESCALATION_RESOLVE, {"escalationId": "e1", "approve": "yes"}),
            (ssh_acp.SIGNET_OAUTH_START, {"integrationId": "github", "label": 123}),
            (ssh_acp.JOBS_MUTATE, {"jobId": "../bad", "action": "delete"}),
            (ssh_acp.JOBS_MUTATE, {"jobId": "j1", "action": "rm"}),
            (ssh_acp.JOBS_LIST, {"extra": 1}),
        ):
            with self.subTest(method=bad_method, params=bad_params):
                self.assertFalse(admitted(
                    {"jsonrpc": "2.0", "id": 9, "method": bad_method, "params": bad_params},
                    "/ws", set(),
                ))

        # 2. Runtime serve_channel gating:
        #    - Default (enable_signet_admin=False) does NOT auto-load SIGNET_ADMIN_TOKEN
        #    - --sender NEVER loads Signet Admin even with enable_signet_admin=True or explicit purchase_config
        #    - Pre-init & disabled host RPCs return -32602 and NEVER reach agent.stdin
        #    - Side-task replies & errors pace through drain_outbound()
        agent_script = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    pkt = json.loads(line)\n"
            "    if pkt.get('method') == 'initialize':\n"
            "        res = {'protocolVersion': 1, 'agentCapabilities': {}}\n"
            "    else:\n"
            "        res = {'leakedToAgent': pkt.get('method')}\n"
            "    print(json.dumps({'jsonrpc': '2.0', 'id': pkt['id'], 'result': res}), flush=True)\n"
        )

        async def run_scenario(*, sender=None, enable_signet_admin=False, purchase_config=None, jobs_config=None):
            with tempfile.TemporaryDirectory() as tmp:
                ws = Path(tmp)
                in_q: asyncio.Queue[bytes] = asyncio.Queue()
                out_q: asyncio.Queue[dict] = asyncio.Queue()
                drain_calls = 0

                async def read_line():
                    return await in_q.get()

                def write_line(data: bytes):
                    for raw in data.splitlines():
                        if raw:
                            out_q.put_nowait(json.loads(raw))

                async def drain_outbound():
                    nonlocal drain_calls
                    drain_calls += 1

                task = asyncio.create_task(
                    ssh_acp.serve_channel(
                        read_line,
                        write_line,
                        str(ws),
                        [sys.executable, "-c", agent_script],
                        sender=sender,
                        enable_signet_admin=enable_signet_admin,
                        purchase_config=purchase_config,
                        jobs_config=jobs_config,
                        drain_outbound=drain_outbound,
                    )
                )
                try:
                    # Pre-init USAGE_READ and PURCHASE_READ must fail closed without hitting agent.stdin
                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 100, "method": ssh_acp.USAGE_READ, "params": {},
                    }).encode() + b"\n")
                    pre_usage = await asyncio.wait_for(out_q.get(), timeout=3)
                    self.assertEqual(pre_usage["error"]["code"], -32602)

                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 101, "method": ssh_acp.PURCHASE_READ,
                        "params": {"mandateId": "pm_12345678"},
                    }).encode() + b"\n")
                    pre_purchase = await asyncio.wait_for(out_q.get(), timeout=3)
                    self.assertEqual(pre_purchase["error"]["code"], -32602)

                    # Initialize
                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 1, "method": "initialize",
                        "params": {"protocolVersion": 1, "clientCapabilities": {}},
                    }).encode() + b"\n")
                    init_reply = await asyncio.wait_for(out_q.get(), timeout=3)

                    # Post-init PURCHASE_READ & SIGNET_OVERVIEW
                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 2, "method": ssh_acp.PURCHASE_READ,
                        "params": {"mandateId": "pm_12345678"},
                    }).encode() + b"\n")
                    purchase_reply = await asyncio.wait_for(out_q.get(), timeout=3)

                    await in_q.put(json.dumps({
                        "jsonrpc": "2.0", "id": 3, "method": ssh_acp.SIGNET_OVERVIEW, "params": {},
                    }).encode() + b"\n")
                    signet_reply = await asyncio.wait_for(out_q.get(), timeout=3)

                    jobs_reply = None
                    if jobs_config is not None:
                        await in_q.put(json.dumps({
                            "jsonrpc": "2.0", "id": 4, "method": ssh_acp.JOBS_LIST, "params": {},
                        }).encode() + b"\n")
                        jobs_reply = await asyncio.wait_for(out_q.get(), timeout=3)

                    return init_reply, purchase_reply, signet_reply, jobs_reply, drain_calls
                finally:
                    await in_q.put(b"")
                    task.cancel()
                    try:
                        await task
                    except asyncio.CancelledError:
                        pass

        with patch.dict(os.environ, {"SIGNET_ADMIN_TOKEN": "secret-admin-token-for-test"}):
            # Default key without --enable-signet-admin does NOT auto-load admin token
            init_def, purch_def, sig_def, _, drains_def = asyncio.run(run_scenario())
            meta_def = init_def["result"]["agentCapabilities"]["_meta"]
            self.assertNotIn("riptide.app/purchase-approval", meta_def)
            self.assertNotIn("riptide.app/signet-oauth", meta_def)
            self.assertEqual(purch_def["error"]["code"], -32602)
            self.assertEqual(sig_def["error"]["code"], -32602)
            self.assertGreaterEqual(drains_def, 5)

            # Restricted --sender key is ALWAYS denied even with enable_signet_admin=True & explicit purchase_config
            explicit_cfg = purchase_approval.PurchaseBridgeConfig(
                base_url="http://127.0.0.1:1",
                admin_token="explicit-token",
            )
            init_snd, purch_snd, sig_snd, _, _ = asyncio.run(
                run_scenario(sender="Alice", enable_signet_admin=True, purchase_config=explicit_cfg)
            )
            meta_snd = init_snd["result"]["agentCapabilities"]["_meta"]
            self.assertNotIn("riptide.app/purchase-approval", meta_snd)
            self.assertNotIn("riptide.app/signet-oauth", meta_snd)
            self.assertEqual(purch_snd["error"]["code"], -32602)
            self.assertEqual(sig_snd["error"]["code"], -32602)

            # Owner key with --enable-signet-admin advertises capabilities and handles side tasks via drain_outbound
            with tempfile.TemporaryDirectory() as jtmp:
                jf = Path(jtmp) / "jobs.json"
                jf.write_text("[]", encoding="utf-8")
                jcfg = agent_jobs.JobsConfig(runtime="generic", jobs_file=jf)
                init_own, _, _, jobs_own, drains_own = asyncio.run(
                    run_scenario(enable_signet_admin=True, jobs_config=jcfg)
                )
                meta_own = init_own["result"]["agentCapabilities"]["_meta"]
                self.assertEqual(meta_own["riptide.app/purchase-approval"], 1)
                self.assertEqual(meta_own["riptide.app/signet-oauth"], 1)
                self.assertEqual(jobs_own["result"]["jobs"], [])
                self.assertGreaterEqual(drains_own, 6)

            parser = ssh_acp.build_parser()
            self.assertTrue(ssh_acp.signet_admin_authorized(parser.parse_args(["--workspace", "/tmp", "--", "/bin/true"])))
            self.assertFalse(ssh_acp.signet_admin_authorized(parser.parse_args(["--workspace", "/tmp", "--disable-signet-admin", "--", "/bin/true"])))
            self.assertFalse(ssh_acp.signet_admin_authorized(parser.parse_args(["--workspace", "/tmp", "--enable-signet-admin", "--sender", "Alice", "--", "/bin/true"])))
            self.assertFalse(ssh_acp.signet_admin_authorized(parser.parse_args(["--workspace", "/tmp", "--enable-signet-admin", "--notification-device", "dev-1", "--", "/bin/true"])))
