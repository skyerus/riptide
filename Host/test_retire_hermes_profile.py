import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


def _load_retire_module():
    path = Path(__file__).resolve().parent / "deploy" / "retire-hermes-profile.py"
    spec = importlib.util.spec_from_file_location("retire_hermes_profile", path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class RetireHermesProfileTests(unittest.TestCase):
    def setUp(self):
        self.mod = _load_retire_module()
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.hermes_home = self.root / ".hermes"
        self.profile_dir = self.hermes_home / "profiles" / "sable-socials"
        (self.profile_dir / "workspace").mkdir(parents=True)
        (self.profile_dir / "state.db").write_text("db", encoding="utf-8")

        self.other_dir = self.hermes_home / "profiles" / "sable-house"
        (self.other_dir / "workspace").mkdir(parents=True)

        self.agent_profiles_dir = self.root / "agent-profiles"
        (self.agent_profiles_dir / "sable-socials").mkdir(parents=True)
        (self.agent_profiles_dir / "sable-socials" / "profile.json").write_text("{}", encoding="utf-8")
        (self.agent_profiles_dir / "sable-house").mkdir(parents=True)

        self.auth_keys = self.root / "authorized_keys"
        self.auth_keys.write_text(
            "\n".join([
                "ssh-ed25519 AAAAuserkey skye@mac",
                f'restrict,command="/usr/bin/python3 -B /opt/Host/ssh_acp.py --workspace {self.profile_dir}/workspace --attention-profile sable-socials -- /usr/bin/hermes -p sable-socials acp" ssh-ed25519 AAAAtarget1',
                f'restrict,command="/usr/bin/python3 -B /opt/Host/ssh_acp.py --workspace {self.profile_dir}/workspace --notification-device 11111111-1111-1111-1111-111111111111" ssh-ed25519 AAAAtarget2',
                f'restrict,command="/usr/bin/python3 -B /opt/Host/ssh_acp.py --workspace {self.other_dir}/workspace --attention-profile sable-house -- /usr/bin/hermes -p sable-house acp" ssh-ed25519 AAAAkeep',
            ]) + "\n",
            encoding="utf-8",
        )

        self.manifest = self.hermes_home / "riptide-pairing-manifest.json"
        self.manifest.write_text(
            json.dumps({
                "targets": {
                    "sable-socials": {"name": "Sable Socials", "workspace": str(self.profile_dir / "workspace"), "mainSessionID": "s1"},
                    "sable-house": {"name": "Sable House", "workspace": str(self.other_dir / "workspace"), "mainSessionID": "s2"},
                }
            }),
            encoding="utf-8",
        )

        self.dropin_dir = self.root / "dropin"
        self.dropin_dir.mkdir()
        self.dropin_file = self.dropin_dir / "signet-creds.conf"
        self.dropin_file.write_text(
            "[Service]\n"
            "LoadCredentialEncrypted=signet-sable-socials:/etc/credstore/signet-sable-socials\n"
            "LoadCredentialEncrypted=signet-sable-house:/etc/credstore/signet-sable-house\n",
            encoding="utf-8",
        )

    def tearDown(self):
        self.tmp.cleanup()

    def test_refuses_default_and_unsafe_profile_names(self):
        for bad in ("", "default", "../etc", "Sable", "a/b"):
            with self.assertRaises(ValueError):
                self.mod.validate_profile_name(bad)

    def test_dry_run_reports_changes_without_mutating_files(self):
        result = self.mod.retire_profile(
            "sable-socials",
            hermes_home=self.hermes_home,
            authorized_keys=self.auth_keys,
            pairing_manifest=self.manifest,
            agent_profiles_dir=self.agent_profiles_dir,
            signet_dropin_dirs=(self.dropin_dir,),
            clean_signet_dropins=True,
            restart_services=False,
            dry_run=True,
        )
        self.assertEqual(result["authorizedKeysRemoved"], 2)
        self.assertEqual(result["manifestTargetsRemoved"], 1)
        self.assertTrue(result["profileDirRemoved"])
        self.assertTrue(result["agentProfileStateRemoved"])
        self.assertEqual(result["signetDropinLinesRemoved"], 1)
        self.assertTrue(self.profile_dir.exists())
        self.assertIn("sable-socials", self.auth_keys.read_text(encoding="utf-8"))

    def test_retire_removes_only_target_profile_and_is_idempotent(self):
        result = self.mod.retire_profile(
            "sable-socials",
            hermes_home=self.hermes_home,
            authorized_keys=self.auth_keys,
            pairing_manifest=self.manifest,
            agent_profiles_dir=self.agent_profiles_dir,
            signet_dropin_dirs=(self.dropin_dir,),
            clean_signet_dropins=True,
            restart_services=False,
            dry_run=False,
        )
        self.assertEqual(result["authorizedKeysRemoved"], 2)
        self.assertEqual(result["manifestTargetsRemoved"], 1)
        self.assertTrue(result["profileDirRemoved"])
        self.assertTrue(result["agentProfileStateRemoved"])
        self.assertEqual(result["signetDropinLinesRemoved"], 1)

        self.assertFalse(self.profile_dir.exists())
        self.assertFalse((self.agent_profiles_dir / "sable-socials").exists())
        self.assertTrue(self.other_dir.exists())
        self.assertTrue((self.agent_profiles_dir / "sable-house").exists())

        updated_keys = self.auth_keys.read_text(encoding="utf-8")
        self.assertNotIn("sable-socials", updated_keys)
        self.assertIn("skye@mac", updated_keys)
        self.assertIn("sable-house", updated_keys)

        updated_manifest = json.loads(self.manifest.read_text(encoding="utf-8"))
        self.assertEqual(list(updated_manifest["targets"].keys()), ["sable-house"])

        updated_dropin = self.dropin_file.read_text(encoding="utf-8")
        self.assertNotIn("signet-sable-socials", updated_dropin)
        self.assertIn("signet-sable-house", updated_dropin)

        # Second run is a clean no-op.
        second = self.mod.retire_profile(
            "sable-socials",
            hermes_home=self.hermes_home,
            authorized_keys=self.auth_keys,
            pairing_manifest=self.manifest,
            agent_profiles_dir=self.agent_profiles_dir,
            signet_dropin_dirs=(self.dropin_dir,),
            clean_signet_dropins=True,
            restart_services=False,
            dry_run=False,
        )
        self.assertEqual(second["authorizedKeysRemoved"], 0)
        self.assertEqual(second["manifestTargetsRemoved"], 0)
        self.assertFalse(second["profileDirRemoved"])
        self.assertFalse(second["agentProfileStateRemoved"])
        self.assertEqual(second["signetDropinLinesRemoved"], 0)


if __name__ == "__main__":
    unittest.main()
