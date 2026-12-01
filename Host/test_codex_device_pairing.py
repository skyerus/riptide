import json
import secrets
import sqlite3
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from threading import Barrier

from codex_device_pairing import DeviceStore, QR_PREFIX, SSH_QR_PREFIX, credential_hash


ENDPOINT = "wss://mac.example.test:8443/codex"


class DeviceStoreTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.path = Path(temporary.name) / "devices.sqlite3"
        self.store = DeviceStore(self.path)

    def invite(self):
        return json.loads(self.store.issue(ENDPOINT).removeprefix(QR_PREFIX))["invitation"]

    def test_store_permissions_and_atomic_file_creation(self):
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        self.path.chmod(0o644)
        with self.assertRaises(ValueError):
            DeviceStore(self.path)
        self.path.chmod(0o600)
        alias = self.path.with_name("alias")
        alias.symlink_to(self.path)
        with self.assertRaises(OSError):
            DeviceStore(alias)
        self.path.parent.chmod(0o755)
        with self.assertRaises(ValueError):
            DeviceStore(self.path)

    def test_issues_only_private_websocket_endpoints_on_the_exact_bridge_route(self):
        for endpoint in [
            "http://mac.example.test/codex",
            "wss://mac.example.test/codex/",
            "wss://mac.example.test:/codex",
            "wss://mac.example.test:0/codex",
            "wss://mac.example.test/codex?",
            "wss://mac.example.test/codex#",
            "wss://other@mac.example.test/codex",
            "wss://mac.example.test/codex\n",
        ]:
            with self.subTest(endpoint=endpoint), self.assertRaises(ValueError):
                self.store.issue(endpoint)
        code = self.store.issue(ENDPOINT, "My Mac")
        self.assertTrue(code.startswith(QR_PREFIX))
        fields = json.loads(code.removeprefix(QR_PREFIX))
        self.assertEqual(fields["endpoint"], ENDPOINT)
        self.assertEqual(fields["name"], "My Mac")

    def test_store_and_list_contain_no_plaintext_credentials(self):
        invitation = self.invite()
        credential = secrets.token_urlsafe(32)
        self.assertTrue(self.store.redeem(credential_hash(invitation), credential_hash(credential), "iPhone"))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("SELECT invitation_hash FROM invitations").fetchone(), (credential_hash(invitation),))
            self.assertEqual(db.execute("SELECT credential_hash FROM devices").fetchone(), (credential_hash(credential),))
        for secret in (invitation, credential):
            self.assertNotIn(secret.encode("ascii"), self.path.read_bytes())
            self.assertNotIn(secret, json.dumps(self.store.list_devices()))
        self.assertEqual(set(self.store.list_devices()[0]), {"id", "name", "paired_at", "revoked_at"})

    def test_issues_ssh_invitations_only_with_a_pinned_host_key(self):
        endpoint = "ssh://codex@relay.example.test:2222"
        pin = "SHA256:" + "A" * 43
        fields = json.loads(self.store.issue(endpoint, ssh_host_fingerprint=pin).removeprefix(SSH_QR_PREFIX))
        self.assertEqual(fields["endpoint"], endpoint)
        self.assertEqual(fields["sshHostFingerprint"], pin)
        self.assertTrue(self.store.accepts_invitation(credential_hash(fields["invitation"])))
        for address, fingerprint in [(endpoint, "unknown"), (endpoint + "/command", pin), (ENDPOINT, pin),
                                     (endpoint + "?password=secret", pin), ("ssh://relay.example.test", pin)]:
            with self.subTest(address=address), self.assertRaises(ValueError):
                self.store.issue(address, ssh_host_fingerprint=fingerprint)

    def test_concurrent_redemption_can_only_bind_one_device(self):
        invitation_hash = credential_hash(self.invite())
        credentials = [credential_hash(secrets.token_urlsafe(32)) for _ in range(8)]
        barrier = Barrier(len(credentials))

        def redeem(entry):
            index, digest = entry
            barrier.wait(timeout=2)
            return self.store.redeem(invitation_hash, digest, f"iPhone {index}")

        with ThreadPoolExecutor(max_workers=len(credentials)) as pool:
            results = list(pool.map(redeem, enumerate(credentials)))
        self.assertEqual(results.count(True), 1)
        self.assertEqual([self.store.active(digest) for digest in credentials], results)
        self.assertEqual(len(self.store.list_devices()), 1)

    def test_revoked_or_active_credential_cannot_be_reused_under_another_invitation(self):
        digest = credential_hash(secrets.token_urlsafe(32))
        self.assertTrue(self.store.redeem(credential_hash(self.invite()), digest, "iPhone"))
        second = credential_hash(self.invite())
        self.assertFalse(self.store.redeem(second, digest, "iPhone 2"))
        self.store.revoke(self.store.list_devices()[0]["id"])
        self.assertFalse(self.store.redeem(second, digest, "iPhone 2"))
