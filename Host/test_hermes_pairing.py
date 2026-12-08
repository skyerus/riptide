import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest


class HermesPairingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        self.keys = self.root / "authorized_keys"
        self.keys.write_text("# Existing keys are preserved\n")
        self.key_path = self.root / "device"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(self.key_path)], check=True)
        self.public_key = " ".join(self.key_path.with_suffix(".pub").read_text().split()[:2])
        self.wrapper = Path(__file__).with_name("ssh_acp.py").resolve()
        self.chat_id = "main"
        self.agent = self.root / "hermes"
        self.agent.write_text(f"""#!{sys.executable}
import json, sys
for line in sys.stdin:
    frame = json.loads(line)
    result = {{"protocolVersion": 1, "agentCapabilities": {{"loadSession": True, "sessionCapabilities": {{"list": {{}}}}}}}}
    if frame["method"] == "session/list":
        result = {{"sessions": [{{"sessionId": {self.chat_id!r}, "cwd": {str(self.workspace)!r}}}]}}
    print(json.dumps({{"jsonrpc": "2.0", "id": frame["id"], "result": result}}), flush=True)
""")
        self.agent.chmod(0o700)
        self.routes = self.root / "routes.json"
        self.routes.write_text(json.dumps({"authorizedKeys": str(self.keys), "hermes": str(self.agent),
            "targets": {"accountant": {"name": "Accountant", "workspace": str(self.workspace),
                                       "mainSessionID": self.chat_id}}}))

    def request(self, profile="accountant", key=None, enabled=True, dictation_auth=None, attention=None, talk=None,
                sender=None, profile_state=None, enable_ui_cards=False):
        flags = ["--pairing-config", str(self.routes)] if enabled else []
        if sender is not None:
            flags.extend(["--sender", sender])
        if dictation_auth is not None:
            flags.extend(["--codex-dictation-auth", str(dictation_auth)])
        if profile_state is not None:
            flags.extend(["--agent-profile-state", str(profile_state)])
        if attention is not None:
            flags.extend(["--attention-socket", str(attention), "--attention-profile", "default"])
        if talk is not None:
            flags.extend(["--hermes-talk-config", str(talk)])
        if enable_ui_cards:
            flags.append("--enable-ui-cards")
        result = subprocess.run(
            [sys.executable, str(self.wrapper), "--workspace", str(self.workspace),
             *flags, "--", sys.executable],
            env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-pair-hermes"},
            input=json.dumps({"profile": profile, "publicKey": key or self.public_key}) + "\n",
            capture_output=True, text=True, timeout=12,
        )
        return result, json.loads(result.stdout) if result.stdout else {}

    def test_approved_device_key_is_limited_to_the_selected_hermes_profile(self):
        completed, reply = self.request()
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(reply, {"name": "Accountant", "workspace": str(self.workspace), "mainSessionID": self.chat_id})
        lines = self.keys.read_text().splitlines()
        self.assertEqual(lines[0], "# Existing keys are preserved")
        prefix, key = lines[1].split(" ssh-ed25519 ")
        self.assertTrue(prefix.startswith('restrict,command="'))
        self.assertEqual(shlex.split(prefix[len('restrict,command="'):-1]),
            [sys.executable, str(self.wrapper), "--workspace", str(self.workspace), "--",
             str(self.agent), "-p", "accountant", "acp"])
        self.assertTrue(self.public_key.endswith(key.split()[0]))

    def test_retry_does_not_duplicate_an_authorized_key(self):
        self.assertEqual(self.request()[0].returncode, 0)
        authorized = self.keys.read_text()
        self.assertEqual(self.request()[0].returncode, 0)
        self.assertEqual(self.keys.read_text(), authorized)

    def test_future_pairing_inherits_shared_voice_and_uses_its_own_profile_without_chrome(self):
        profile = self.root / "profiles" / "accountant"
        profile.mkdir(parents=True)
        voice_python = self.root / "voice-python"
        voice_python.write_text(f"#!{sys.executable}\nimport json, sys\n"
                               "print(json.dumps({'home': sys.argv[3], 'workspace': sys.argv[7]}))\n")
        voice_python.chmod(0o700)
        config = self.root / "talk.json"
        config.write_text(json.dumps({"gateway": {"home": str(self.root), "hermes": str(self.agent),
            "python": str(voice_python), "source": str(self.root), "talk": str(self.root), "auth": str(self.root)}}))
        config.chmod(0o600)

        completed, reply = self.request(talk=config)
        self.assertEqual(completed.returncode, 0, reply)
        registered = self.keys.read_text()
        prefix, _ = registered.splitlines()[1].split(" ssh-ed25519 ")
        argv = shlex.split(prefix[len('restrict,command="'):-1])
        self.assertIn(str(config), argv)
        probe = subprocess.run(argv, input='{"operation":"status"}\n', text=True, capture_output=True, timeout=8,
                               env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-hermes-talk"})
        self.assertEqual(probe.returncode, 0, probe.stderr)
        self.assertEqual(json.loads(probe.stdout), {"home": str(profile), "workspace": str(self.workspace)})
        self.assertEqual(self.request(talk=config)[0].returncode, 0)
        self.assertEqual(self.keys.read_text(), registered)

    def test_profile_specific_voice_config_is_not_inherited(self):
        config = self.root / "talk.json"
        config.write_text(json.dumps({"gateway": dict.fromkeys(("home", "source", "python", "talk", "auth"),
                                                               str(self.root))}))
        config.chmod(0o600)
        self.assertEqual(self.request(talk=config)[0].returncode, 0)
        self.assertNotIn("--hermes-talk-config", self.keys.read_text())

    def test_future_approved_pairing_inherits_relay_with_its_own_profile(self):
        socket = self.root / "attention.sock"
        completed, reply = self.request(attention=socket)
        self.assertEqual(completed.returncode, 0, reply)
        prefix, _ = self.keys.read_text().splitlines()[1].split(" ssh-ed25519 ")
        self.assertEqual(shlex.split(prefix[len('restrict,command="'):-1]),
            [sys.executable, str(self.wrapper), "--workspace", str(self.workspace),
             "--attention-socket", str(socket), "--attention-profile", "accountant",
             "--", str(self.agent), "-p", "accountant", "acp"])

    def test_future_approved_pairing_inherits_dictation_and_uses_its_own_chrome_profile(self):
        config = json.loads(self.routes.read_text())
        profile = self.root / "profiles" / "accountant"
        profile.mkdir(parents=True)
        browser_python = self.root / "provisioning-python"
        provisioned = self.root / "provisioned-profile"
        browser_python.write_text(
            f"#!{sys.executable}\nimport sys\nfrom pathlib import Path\n"
            f"Path({str(provisioned)!r}).write_text(sys.argv[3])\n"
        )
        browser_python.chmod(0o700)
        config["chrome"] = {"home": str(self.root), "source": str(self.root), "python": str(browser_python)}
        self.routes.write_text(json.dumps(config))

        auth = self.root / "codex" / "auth.json"
        self.assertEqual(self.request(dictation_auth=auth)[0].returncode, 0)
        self.assertEqual(provisioned.read_text(), str(profile))
        authorized = self.keys.read_text()
        prefix, _ = authorized.splitlines()[1].split(" ssh-ed25519 ")
        child = shlex.split(prefix[len('restrict,command="'):-1])
        self.assertEqual(child,
            [sys.executable, str(self.wrapper), "--workspace", str(self.workspace),
             "--codex-dictation-auth", str(auth),
             "--hermes-screen", str(profile), str(self.agent),
             "--hermes-browser-mcp", str(browser_python), str(self.root),
             "--", str(self.agent), "-p", "accountant", "acp"])
        probe = subprocess.run(child, input="{}\n", text=True, capture_output=True, timeout=8,
                               env={**os.environ, "SSH_ORIGINAL_COMMAND": "riptide-dictation"})
        self.assertEqual(probe.returncode, 0, probe.stderr)
        self.assertEqual(json.loads(probe.stdout), {"error": "invalidAudio"})
        self.assertEqual(self.request(dictation_auth=auth)[0].returncode, 0)
        self.assertEqual(self.keys.read_text(), authorized)

    def test_browser_policy_rejects_a_profile_alias(self):
        config = json.loads(self.routes.read_text())
        (self.root / "profiles").mkdir()
        (self.root / "profiles" / "accountant").symlink_to(self.workspace)
        config["chrome"] = {"home": str(self.root), "source": str(self.root), "python": sys.executable}
        self.routes.write_text(json.dumps(config))
        self.assertIn("error", self.request()[1])
        self.assertNotIn(self.public_key, self.keys.read_text())

    def test_unconfigured_target_does_not_register_a_key(self):
        self.assertIn("error", self.request(profile="not-allowed")[1])
        self.assertNotIn(self.public_key, self.keys.read_text())

    def test_unlisted_main_chat_does_not_register_a_key(self):
        config = json.loads(self.routes.read_text())
        config["targets"]["accountant"]["mainSessionID"] = "unlisted"
        self.routes.write_text(json.dumps(config))
        self.assertIn("error", self.request()[1])
        self.assertNotIn(self.public_key, self.keys.read_text())

    def test_key_is_not_registered_from_a_pairing_without_broker_access(self):
        self.assertNotEqual(self.request(enabled=False)[0].returncode, 0)
        self.assertNotIn(self.public_key, self.keys.read_text())

    def test_pairing_inherits_authenticated_sender_and_cli_enrolls_second_human(self):
        completed, reply = self.request(sender="Skye")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(reply, {
            "name": "Accountant",
            "workspace": str(self.workspace),
            "mainSessionID": self.chat_id,
            "sender": "Skye",
        })
        lines = self.keys.read_text().splitlines()
        prefix, _ = lines[1].split(" ssh-ed25519 ")
        argv = shlex.split(prefix[len('restrict,command="'):-1])
        self.assertEqual(
            argv,
            [sys.executable, str(self.wrapper), "--workspace", str(self.workspace),
             "--sender", "Skye", "--", str(self.agent), "-p", "accountant", "acp"],
        )

        # Enroll a second human (Eric) via the operator CLI onto the same profile without hand-editing authorized_keys.
        eric_key_path = self.root / "eric"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(eric_key_path)], check=True)
        eric_public = " ".join(eric_key_path.with_suffix(".pub").read_text().split()[:2])
        pairing_script = Path(__file__).with_name("hermes_pairing.py").resolve()
        enrolled = subprocess.run(
            [sys.executable, str(pairing_script), "--config", str(self.routes),
             "--wrapper", str(self.wrapper), "--profile", "accountant",
             "--public-key", eric_public, "--sender", "Eric"],
            capture_output=True, text=True, timeout=12,
        )
        self.assertEqual(enrolled.returncode, 0, enrolled.stderr)
        self.assertEqual(json.loads(enrolled.stdout), {
            "name": "Accountant",
            "workspace": str(self.workspace),
            "mainSessionID": self.chat_id,
            "sender": "Eric",
        })
        lines = self.keys.read_text().splitlines()
        self.assertEqual(len(lines), 3)
        eric_prefix, _ = lines[2].split(" ssh-ed25519 ")
        eric_argv = shlex.split(eric_prefix[len('restrict,command="'):-1])
        self.assertEqual(
            eric_argv,
            [sys.executable, str(self.wrapper), "--workspace", str(self.workspace),
             "--sender", "Eric", "--", str(self.agent), "-p", "accountant", "acp"],
        )

    def test_pairing_manifest_target_sender_is_used_when_calling_key_has_no_sender(self):
        config = json.loads(self.routes.read_text())
        config["targets"]["accountant"]["sender"] = "Eric"
        self.routes.write_text(json.dumps(config))
        completed, reply = self.request()
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(reply["sender"], "Eric")
        self.assertIn("--sender Eric --", self.keys.read_text())

    def test_future_pairing_inherits_profile_state_and_ui_cards(self):
        profiles_dir = self.root / "agent-profiles"
        profiles_dir.mkdir(mode=0o700)
        profiles_dir.chmod(0o700)
        parent_state = profiles_dir / "hermes-vps.json"

        completed, reply = self.request(profile_state=parent_state, enable_ui_cards=True)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(reply, {"name": "Accountant", "workspace": str(self.workspace), "mainSessionID": self.chat_id})
        prefix, _ = self.keys.read_text().splitlines()[1].split(" ssh-ed25519 ")
        argv = shlex.split(prefix[len('restrict,command="'):-1])
        self.assertEqual(
            argv,
            [sys.executable, str(self.wrapper), "--workspace", str(self.workspace),
             "--agent-profile-state", str(profiles_dir / "accountant.json"),
             "--enable-ui-cards", "--", str(self.agent), "-p", "accountant", "acp"],
        )

    def test_pairing_rejects_world_accessible_profile_state_dir(self):
        bad_dir = self.root / "shared-profiles"
        bad_dir.mkdir()
        bad_dir.chmod(0o755)
        completed, reply = self.request(profile_state=bad_dir / "hermes-vps.json")
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("error", reply)
        self.assertNotIn(self.public_key, self.keys.read_text())

    def test_cli_pairing_inherits_manifest_profile_state_dir_and_ui_cards(self):
        profiles_dir = self.root / "manifest-profiles"
        profiles_dir.mkdir(mode=0o700)
        profiles_dir.chmod(0o700)
        config = json.loads(self.routes.read_text())
        config["agentProfileStateDir"] = str(profiles_dir)
        config["enableUiCards"] = True
        self.routes.write_text(json.dumps(config))

        pairing_script = Path(__file__).with_name("hermes_pairing.py").resolve()
        enrolled = subprocess.run(
            [sys.executable, str(pairing_script), "--config", str(self.routes),
             "--wrapper", str(self.wrapper), "--profile", "accountant",
             "--public-key", self.public_key],
            capture_output=True, text=True, timeout=12,
        )
        self.assertEqual(enrolled.returncode, 0, enrolled.stderr)
        prefix, _ = self.keys.read_text().splitlines()[1].split(" ssh-ed25519 ")
        argv = shlex.split(prefix[len('restrict,command="'):-1])
        self.assertIn("--agent-profile-state", argv)
        self.assertIn(str(profiles_dir / "accountant.json"), argv)
        self.assertIn("--enable-ui-cards", argv)
