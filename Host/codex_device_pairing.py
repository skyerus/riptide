#!/usr/bin/env python3
"""Manage Riptide device invitations and credentials on the bridge host."""

import argparse
import base64
import binascii
import hashlib
import json
import os
import re
import secrets
import sqlite3
import stat
import time
import unicodedata
from contextlib import closing
from pathlib import Path
from urllib.parse import urlsplit


ROUTE = "/codex"
PAIR_ROUTE = "/codex/pair"
QR_PREFIX = "riptide-codex-pairing/2:"
SSH_QR_PREFIX = "riptide-codex-pairing/3:"
MAX_INVITATION_TTL = 900
DB_TIMEOUT = 0.25

# A canonical no-padding Base64URL encoding of exactly 32 bytes has 43
# characters and two zero pad bits in its final character.
OPAQUE_TOKEN = re.compile(r"[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]")

SCHEMA = """
CREATE TABLE IF NOT EXISTS devices (
    id TEXT PRIMARY KEY,
    credential_hash BLOB NOT NULL UNIQUE,
    name TEXT NOT NULL,
    paired_at INTEGER NOT NULL,
    revoked_at INTEGER
);
CREATE TABLE IF NOT EXISTS invitations (
    invitation_hash BLOB PRIMARY KEY,
    expires_at REAL NOT NULL,
    device_id TEXT REFERENCES devices(id)
);
CREATE INDEX IF NOT EXISTS invitations_expiry ON invitations(expires_at);
"""


def credential_hash(credential):
    if isinstance(credential, str) and OPAQUE_TOKEN.fullmatch(credential):
        return hashlib.sha256(credential.encode("ascii")).digest()
    return None


def display_name(name):
    if not isinstance(name, str) or any(
        unicodedata.category(char) in {"Cc", "Cs", "Zl", "Zp"} for char in name
    ):
        raise ValueError("Use a display name of 1–80 characters without control characters.")
    name = name.strip()
    if not 1 <= len(name) <= 80:
        raise ValueError("Use a display name of 1–80 characters.")
    return name


def checked_endpoint(endpoint):
    if (len(endpoint.encode("utf-8")) > 2048 or not endpoint.startswith("wss://")
            or any(char.isspace() or char in "\\?#" or ord(char) < 32 or ord(char) == 127
                   for char in endpoint)):
        raise ValueError("Use a private wss:// endpoint ending in /codex.")
    parts = urlsplit(endpoint)
    if (not parts.hostname or parts.username is not None or "%" in parts.netloc
            or parts.netloc.endswith(":") or parts.port == 0 or parts.path != ROUTE):
        raise ValueError("Use a private wss:// endpoint ending in /codex.")
    return endpoint


def checked_ssh_endpoint(endpoint, fingerprint):
    if (len(endpoint.encode("utf-8")) > 2048 or not endpoint.startswith("ssh://")
            or any(char.isspace() or char in "\\?#" or ord(char) < 32 or ord(char) == 127
                   for char in endpoint)):
        raise ValueError("Use an SSH address in the form ssh://user@host.")
    parts = urlsplit(endpoint)
    if (not parts.hostname or re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}", parts.username or "") is None
            or parts.password is not None or "%" in parts.netloc or parts.netloc.endswith(":")
            or parts.port == 0 or parts.path):
        raise ValueError("Use an SSH address in the form ssh://user@host.")
    try:
        pin = base64.b64decode(fingerprint.removeprefix("SHA256:") + "=", validate=True)
    except (ValueError, binascii.Error):
        pin = b""
    if len(pin) != 32 or fingerprint != "SHA256:" + base64.b64encode(pin).decode("ascii").rstrip("="):
        raise ValueError("Use the SSH server’s OpenSSH SHA256 host fingerprint.")
    return endpoint


class DeviceStore:
    def __init__(self, path):
        if not path.is_absolute() or not path.name:
            raise ValueError("Use an absolute path for the Codex device store.")
        parent = path.parent.resolve(strict=True)
        info = parent.lstat()
        if info.st_uid != os.geteuid() or not stat.S_ISDIR(info.st_mode) or info.st_mode & 0o077:
            raise ValueError("Put the device store in a mode-0700 directory owned by the bridge user.")
        for directory in parent.parents:
            info = directory.lstat()
            if (info.st_uid not in (0, os.geteuid())
                    or (info.st_mode & 0o022 and not info.st_mode & stat.S_ISVTX)):
                raise ValueError("Device store directories must be controlled by the owner or root.")
        self.path = parent / path.name
        with os.fdopen(os.open(self.path, os.O_CREAT | os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600), "rb") as file:
            info = os.fstat(file.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
                raise ValueError("Use a regular mode-0600 device store owned by the bridge user.")
        with closing(self._connect()) as db:
            db.executescript(SCHEMA)

    def _connect(self):
        # URI mode=rw prevents silently replacing a store removed while the bridge runs.
        return sqlite3.connect(self.path.as_uri() + "?mode=rw", uri=True, timeout=DB_TIMEOUT)

    def issue(self, endpoint, name=None, ttl=300, ssh_host_fingerprint=None):
        if ssh_host_fingerprint is None:
            prefix = QR_PREFIX
            fields = {"endpoint": checked_endpoint(endpoint)}
        else:
            prefix = SSH_QR_PREFIX
            fields = {"endpoint": checked_ssh_endpoint(endpoint, ssh_host_fingerprint),
                      "sshHostFingerprint": ssh_host_fingerprint}
        if name is not None:
            fields["name"] = display_name(name)
        if not 1 <= ttl <= MAX_INVITATION_TTL:
            raise ValueError(f"Choose an invitation lifetime between 1 and {MAX_INVITATION_TTL} seconds.")
        invitation = secrets.token_urlsafe(32)
        digest = credential_hash(invitation)
        with closing(self._connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = time.time()
            db.execute("DELETE FROM invitations WHERE expires_at <= ?", (now,))
            db.execute("INSERT INTO invitations VALUES (?, ?, NULL)", (digest, now + ttl))
        fields["invitation"] = invitation
        return prefix + json.dumps(fields, separators=(",", ":"))

    def accepts_invitation(self, invitation_hash):
        with closing(self._connect()) as db:
            return db.execute(
                """SELECT 1 FROM invitations AS i LEFT JOIN devices AS d ON d.id = i.device_id
                   WHERE i.invitation_hash = ? AND i.expires_at > ?
                   AND (i.device_id IS NULL OR (d.id IS NOT NULL AND d.revoked_at IS NULL))""",
                (invitation_hash, time.time()),
            ).fetchone() is not None

    def redeem(self, invitation_hash, device_hash, name):
        with closing(self._connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = time.time()
            invitation = db.execute(
                """SELECT i.device_id, d.credential_hash, d.revoked_at
                   FROM invitations AS i LEFT JOIN devices AS d ON d.id = i.device_id
                   WHERE i.invitation_hash = ? AND i.expires_at > ?""",
                (invitation_hash, now),
            ).fetchone()
            if invitation is None:
                return False
            device_id, recorded_hash, revoked_at = invitation
            if device_id is not None:
                return revoked_at is None and recorded_hash == device_hash
            if db.execute(
                """SELECT 1 FROM devices WHERE credential_hash = ?
                   UNION ALL SELECT 1 FROM invitations WHERE invitation_hash = ?""",
                (device_hash, device_hash),
            ).fetchone():
                return False
            device_id = secrets.token_hex(16)
            db.execute("INSERT INTO devices VALUES (?, ?, ?, ?, NULL)",
                       (device_id, device_hash, name, int(now)))
            db.execute("UPDATE invitations SET device_id = ? WHERE invitation_hash = ?",
                       (device_id, invitation_hash))
            return True

    def active(self, device_hash):
        with closing(self._connect()) as db:
            return db.execute(
                "SELECT 1 FROM devices WHERE credential_hash = ? AND revoked_at IS NULL",
                (device_hash,),
            ).fetchone() is not None

    def list_devices(self):
        with closing(self._connect()) as db:
            db.row_factory = sqlite3.Row
            return [dict(row) for row in db.execute(
                "SELECT id, name, paired_at, revoked_at FROM devices ORDER BY paired_at, id"
            )]

    def revoke(self, device_id):
        with closing(self._connect()) as db, db:
            return db.execute(
                "UPDATE devices SET revoked_at = COALESCE(revoked_at, ?) WHERE id = ?",
                (int(time.time()), device_id),
            ).rowcount == 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device-store", required=True, type=Path)
    commands = parser.add_subparsers(dest="command", required=True)
    issue = commands.add_parser("issue", help="Print a single-use invitation payload for Riptide.")
    issue.add_argument("endpoint", help="The client-facing wss:// or ssh:// endpoint.")
    issue.add_argument("--ssh-host-fingerprint", help="The verified OpenSSH SHA256 host fingerprint for an SSH endpoint.")
    issue.add_argument("--name", help="The optional host label in Riptide.")
    issue.add_argument("--ttl", type=int, default=300, help="Invitation lifetime in seconds (default: 300).")
    commands.add_parser("list", help="List paired devices and revocation status.")
    revoke = commands.add_parser("revoke", help="Revoke a paired device using its ID from list.")
    revoke.add_argument("device_id")
    args = parser.parse_args()
    try:
        store = DeviceStore(args.device_store)
        if args.command == "issue":
            print(store.issue(args.endpoint, args.name, args.ttl, args.ssh_host_fingerprint))
        elif args.command == "list":
            print(json.dumps(store.list_devices(), indent=2))
        elif not store.revoke(args.device_id):
            parser.exit(1, "No device with that ID.\n")
    except (OSError, ValueError, sqlite3.Error) as error:
        parser.exit(1, f"Codex device store: {error}\n")


if __name__ == "__main__":
    main()
