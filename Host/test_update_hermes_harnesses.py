"""Unit tests for the Riptide Hermes execution harness updater and dynamic agy resolution."""

from __future__ import annotations

import hashlib
import http.server
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tarfile
import tempfile
import threading
import unittest
from unittest import mock

HOST = Path(__file__).resolve().parent
UPDATER_PATH = HOST / "deploy" / "update-hermes-harnesses.py"
MODULES = HOST / "hermes-runtime"


def _load_updater():
    spec = importlib.util.spec_from_file_location("update_hermes_harnesses_test", UPDATER_PATH)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _load_owner():
    pkg_name = "riptide_execution_updater_test"
    if pkg_name not in sys.modules:
        spec = importlib.util.spec_from_loader(pkg_name, loader=None, is_package=True)
        package = importlib.util.module_from_spec(spec)
        package.__path__ = [str(MODULES)]
        sys.modules[pkg_name] = package
    return importlib.import_module(f"{pkg_name}.owner")


def _make_fake_cli_tar_gz(version: str) -> tuple[bytes, str]:
    script = f"#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"{version}\"; exit 0; fi\nexit 1\n".encode("utf-8")
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        info = tarfile.TarInfo(name="antigravity")
        info.size = len(script)
        info.mode = 0o755
        tf.addfile(info, io.BytesIO(script))
    data = buf.getvalue()
    return data, hashlib.sha512(data).hexdigest()


class TestHarnessUpdater(unittest.TestCase):
    def setUp(self) -> None:
        self.updater = _load_updater()

    def test_parse_manifest_rejects_bad_host_version_and_digest(self) -> None:
        good_sha = "a" * 128
        parsed = self.updater.parse_antigravity_manifest(json.dumps({
            "version": "1.5.26",
            "url": "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.26/cli.tar.gz",
            "sha512": good_sha,
        }))
        self.assertEqual(parsed["version"], "1.5.26")

        with self.assertRaises(ValueError):
            self.updater.parse_antigravity_manifest(json.dumps({
                "version": "../evil",
                "url": "https://storage.googleapis.com/antigravity-public/x.tar.gz",
                "sha512": good_sha,
            }))
        with self.assertRaises(ValueError):
            self.updater.parse_antigravity_manifest(json.dumps({
                "version": "1.5.26",
                "url": "https://evil.example.com/cli.tar.gz",
                "sha512": good_sha,
            }))
        with self.assertRaises(ValueError):
            self.updater.parse_antigravity_manifest(json.dumps({
                "version": "1.5.26",
                "url": "https://storage.googleapis.com/antigravity-public/cli.tar.gz",
                "sha512": "short",
            }))

    def test_antigravity_update_verifies_sha512_flips_symlink_syncs_mirrors_and_prunes(self) -> None:
        tar_bytes, sha512 = _make_fake_cli_tar_gz("1.5.26")
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "antigravity"
            for old in ("1.5.20", "1.5.22"):
                d = root / old
                d.mkdir(parents=True)
                b = d / "agy"
                b.write_text(f"#!/bin/sh\necho {old}\n", encoding="utf-8")
                os.chmod(b, 0o700)
            (root / "current").symlink_to("1.5.22")

            mirror = base / "bin" / "agy"
            mirror.parent.mkdir(parents=True)
            mirror.write_text("#!/bin/sh\necho 1.5.22\n", encoding="utf-8")
            os.chmod(mirror, 0o755)

            manifest = {
                "version": "1.5.26",
                "url": "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.26/cli.tar.gz",
                "sha512": sha512,
            }

            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):  # noqa: N802
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(tar_bytes)

                def log_message(self, *_args):
                    pass

            srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            thread = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
            thread.start()
            local_url = f"http://127.0.0.1:{srv.server_address[1]}/cli.tar.gz"
            try:
                manifest_local = {**manifest, "url": local_url}
                with mock.patch.object(self.updater, "fetch_antigravity_manifest", return_value=manifest_local):
                    # Dry-run check leaves disk untouched
                    check = self.updater.update_antigravity(
                        root=root, mirror_bins=(mirror,), keep=2, check_only=True,
                    )
                    self.assertTrue(check["update_available"])
                    self.assertEqual(check["installed"], "1.5.22")
                    self.assertEqual(os.readlink(root / "current"), "1.5.22")

                    # Real update installs 1.5.26, flips symlink, updates mirror, prunes 1.5.20
                    res = self.updater.update_antigravity(
                        root=root, mirror_bins=(mirror,), keep=2, check_only=False,
                    )
                    self.assertTrue(res["changed"])
                    self.assertEqual(res["installed"], "1.5.26")
                    self.assertEqual(os.readlink(root / "current"), "1.5.26")
                    self.assertEqual(self.updater.read_cli_version(mirror), "1.5.26")
                    self.assertEqual(res["pruned"], ["1.5.20"])
                    self.assertTrue((root / "1.5.22" / "agy").is_file())
                    self.assertFalse((root / "1.5.20").exists())

                # Bad checksum fails closed and does not move symlink
                bad_manifest = {"version": "1.5.27", "url": local_url, "sha512": "0" * 128}
                with mock.patch.object(self.updater, "fetch_antigravity_manifest", return_value=bad_manifest):
                    with self.assertRaises(ValueError):
                        self.updater.update_antigravity(root=root, mirror_bins=(mirror,), keep=2, check_only=False)
                self.assertEqual(os.readlink(root / "current"), "1.5.26")
            finally:
                srv.shutdown()
                srv.server_close()
                thread.join(timeout=2.0)

    def test_update_codex_runs_update_and_reports_version_change(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "ver"
            state.write_text("codex-cli 0.172.0\n", encoding="utf-8")
            codex = Path(tmp) / "codex"
            codex.write_text(
                f"#!/bin/sh\n"
                f"if [ \"$1\" = \"--version\" ]; then cat \"{state}\"; exit 0; fi\n"
                f"if [ \"$1\" = \"update\" ]; then echo \"codex-cli 0.173.0\" > \"{state}\"; echo \"Updated\"; exit 0; fi\n"
                f"exit 2\n",
                encoding="utf-8",
            )
            os.chmod(codex, 0o755)
            mirror = Path(tmp) / "mirror-codex"
            mirror.write_text("#!/bin/sh\necho codex-cli 0.171.0\n", encoding="utf-8")
            os.chmod(mirror, 0o755)

            check = self.updater.update_codex(codex_bin=codex, mirror_bins=(mirror,), check_only=True)
            self.assertEqual(check["installed"], "codex-cli 0.172.0")
            self.assertEqual(check["stale_mirrors"], [{"path": str(mirror), "version": "codex-cli 0.171.0"}])
            self.assertFalse(check["changed"])

            res = self.updater.update_codex(codex_bin=codex, mirror_bins=(mirror,), check_only=False)
            self.assertTrue(res["changed"])
            self.assertEqual(res["previous"], "codex-cli 0.172.0")
            self.assertEqual(res["installed"], "codex-cli 0.173.0")
            self.assertEqual(res["mirrors_updated"], [str(mirror)])
            self.assertEqual(self.updater.read_cli_version(mirror), "codex-cli 0.173.0")

    def test_owner_prefers_current_symlink_and_falls_back_to_1_5_22(self) -> None:
        owner = _load_owner()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cur = root / "current" / "agy"
            fb = root / "1.5.22" / "agy"
            fb.parent.mkdir(parents=True)
            fb.write_text("old", encoding="utf-8")
            with mock.patch.object(owner, "ANTIGRAVITY_CURRENT_BIN", cur), \
                 mock.patch.object(owner, "ANTIGRAVITY_FALLBACK_BIN", fb):
                self.assertEqual(owner.resolve_antigravity_bin(), str(fb))
                cur.parent.mkdir(parents=True)
                cur.write_text("new", encoding="utf-8")
                self.assertEqual(owner.resolve_antigravity_bin(), str(cur))
                cmd = owner._official_acp_command(str(cur), bypass=False)
                self.assertEqual(owner.acp_argv(cmd, bypass=True), owner._official_acp_command(str(cur), bypass=True))

    def test_agent_usage_prefers_current_agy_path(self) -> None:
        sys.path.insert(0, str(HOST))
        try:
            import agent_usage
        finally:
            sys.path.remove(str(HOST))
        self.assertEqual(
            agent_usage.OFFICIAL_AGY_PATHS[0],
            "/usr/local/libexec/riptide/antigravity/current/agy",
        )


if __name__ == "__main__":
    unittest.main()
