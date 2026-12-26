"""Unit tests for authenticated interactive human-origin handoff and wire-contract parity."""

import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

HOST = Path(__file__).resolve().parent
HERMES_RUNTIME = HOST / "hermes-runtime"
if str(HOST) not in sys.path:
    sys.path.insert(0, str(HOST))

import ssh_acp  # noqa: E402


def _load_runtime_package():
    """Import Host/hermes-runtime as a synthetic package so relative imports work cleanly."""
    pkg_name = "_test_riptide_execution_pkg"
    if pkg_name in sys.modules:
        return sys.modules[pkg_name]
    pkg_spec = importlib.util.spec_from_file_location(
        pkg_name,
        HERMES_RUNTIME / "__init__.py" if (HERMES_RUNTIME / "__init__.py").exists() else None,
        submodule_search_locations=[str(HERMES_RUNTIME)],
    )
    if pkg_spec is None:
        import types
        pkg = types.ModuleType(pkg_name)
        pkg.__path__ = [str(HERMES_RUNTIME)]
        pkg.__package__ = pkg_name
    else:
        pkg = importlib.util.module_from_spec(pkg_spec)
    sys.modules[pkg_name] = pkg
    for mod_name in ("human_origin", "profile_mcp"):
        spec = importlib.util.spec_from_file_location(
            f"{pkg_name}.{mod_name}",
            HERMES_RUNTIME / f"{mod_name}.py",
        )
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[f"{pkg_name}.{mod_name}"] = mod
        spec.loader.exec_module(mod)
        setattr(pkg, mod_name, mod)
    return pkg


_PKG = _load_runtime_package()
human_origin = _PKG.human_origin
profile_mcp = _PKG.profile_mcp


class TestThreadSourceAdapterContract(unittest.TestCase):
    def setUp(self):
        self.now = 100.0
        self.store = human_origin.HumanOriginStore(clock=lambda: self.now)
        self.adapter = human_origin.ThreadSourceAdapter(self.store)

    def _mint_thread_grant(self, *, is_new=True, generation=1):
        return self.store.issue_turn_thread_grant(
            principal="Skye",
            session_id="local-s1",
            admission_id="adm-1",
            generation=generation,
            is_new_interactive_human=is_new,
        )

    def test_valid_new_interactive_single_use_grant(self):
        grant = self._mint_thread_grant()
        req = {
            "mode": "new_interactive",
            "principal": "Skye",
            "session": "local-s1",
            "admission": "adm-1",
            "generation": 1,
        }
        self.assertEqual(self.adapter.attach_thread_source(req, grant), {"threadSource": "user"})
        with self.assertRaises(human_origin.ProvenanceError):
            self.adapter.attach_thread_source(req, grant)

    def test_prefilled_extra_or_non_creation_modes_fail_without_burning_grant(self):
        grant = self._mint_thread_grant()
        base = {
            "mode": "new_interactive",
            "principal": "Skye",
            "session": "local-s1",
            "admission": "adm-1",
            "generation": 1,
        }
        for bad in (
            {**base, "threadSource": "user"},
            {**base, "extra": "x"},
            {**base, "mode": "resume"},
            {**base, "mode": "steer"},
            {**base, "mode": "cron"},
            {**base, "generation": True},
        ):
            with self.assertRaises(human_origin.ProvenanceError):
                self.adapter.attach_thread_source(bad, grant)
        # Grant must still be intact after rejected probes.
        self.assertEqual(self.adapter.attach_thread_source(base, grant), {"threadSource": "user"})

    def test_mismatched_binding_or_non_interactive_rejected(self):
        g_non = self._mint_thread_grant(is_new=False)
        req = {
            "mode": "new_interactive",
            "principal": "Skye",
            "session": "local-s1",
            "admission": "adm-1",
            "generation": 1,
        }
        with self.assertRaises(human_origin.ProvenanceError):
            self.adapter.attach_thread_source(req, g_non)

        g_stale = self._mint_thread_grant(generation=2)
        with self.assertRaises(human_origin.ProvenanceError):
            self.adapter.attach_thread_source(req, g_stale)


class TestHumanOriginStoreAndScope(unittest.TestCase):
    def test_ingress_grant_binding_expiry_and_non_consumption_on_mismatch(self):
        clock = [1000.0]
        store = human_origin.HumanOriginStore(clock=lambda: clock[0])
        digest = human_origin.content_digest("[Riptide sender: Skye]\nHi")
        grant = store.mint_ingress_grant(
            profile_id="/root/.hermes",
            principal="Skye",
            action="prompt",
            session_id="local-s1",
            content_sha256=digest,
            ttl_seconds=30.0,
        )
        # Wrong profile / action / session / digest must not burn grant.
        self.assertIsNone(store.consume_ingress_grant(
            grant, profile_id="/root/.hermes/profiles/rack", action="prompt",
            session_id="local-s1", content_sha256=digest,
        ))
        self.assertIsNone(store.consume_ingress_grant(
            grant, profile_id="/root/.hermes", action="steer",
            session_id="local-s1", content_sha256=digest,
        ))
        self.assertIsNone(store.consume_ingress_grant(
            grant, profile_id="/root/.hermes", action="prompt",
            session_id="local-other", content_sha256=digest,
        ))
        self.assertIsNone(store.consume_ingress_grant(
            grant, profile_id="/root/.hermes", action="prompt",
            session_id="local-s1", content_sha256="0" * 64,
        ))
        # Lineage match succeeds once, then replay returns None.
        self.assertEqual(
            store.consume_ingress_grant(
                grant,
                profile_id="/root/.hermes",
                action="prompt",
                session_id="local-s2",
                accepted_session_ids=("local-s1", "local-s2"),
                content_sha256=digest,
            ),
            "Skye",
        )
        self.assertIsNone(store.consume_ingress_grant(
            grant, profile_id="/root/.hermes", action="prompt",
            session_id="local-s1", content_sha256=digest,
        ))

        expiring = store.mint_ingress_grant(
            profile_id="/root/.hermes", principal="Skye", action="create", ttl_seconds=5.0,
        )
        clock[0] += 6.0
        self.assertIsNone(store.consume_ingress_grant(
            expiring, profile_id="/root/.hermes", action="create",
        ))

    def test_register_control_verb_and_tainting_scope(self):
        runner = SimpleNamespace()
        server = SimpleNamespace(private_handlers={})
        human_origin.register_human_origin_control_verb(runner, server)
        handler = server.private_handlers[human_origin.HUMAN_ORIGIN_CONTROL_VERB]

        with self.assertRaises(PermissionError):
            handler({"profile_id": "/root/.hermes", "principal": "Skye", "action": "create"}, "")
        with self.assertRaises(ValueError):
            handler({"profile_id": "/root/.hermes", "principal": "Skye", "action": "create", "bogus": 1}, "uid:0")

        minted = handler({"profile_id": "/root/.hermes", "principal": "Skye", "action": "create"}, "uid:0")
        self.assertEqual(len(minted["grant"]), 64)

        class _FakeStateMeta:
            def __init__(self):
                self.data = {}

            def get(self, key):
                return self.data.get(key)

            def set(self, key, value):
                self.data[key] = value

        persistence = SimpleNamespace(
            state_meta=_FakeStateMeta(),
            admissions=SimpleNamespace(get=lambda admission_id: SimpleNamespace(payload={"text": "hi"})),
        )
        origin_store = human_origin.get_human_origin_store(runner)
        live = SimpleNamespace(
            source=SimpleNamespace(platform="local"),
            event_stream=SimpleNamespace(execution={"execution_generation": 1, "admission_id": "adm-1"}),
        )
        authority = SimpleNamespace(runner=runner, profile_id="/root/.hermes", sessions={"local-t1": live})
        acp_policy = SimpleNamespace(source="acp")

        human_origin.HumanOriginStore.mark_session_human_created(persistence, "local-t1", "Skye")
        origin_store.bind_admission("local-t1", "adm-1", "Skye")

        fake_persist_mod = SimpleNamespace(authority_persistence=lambda _auth: persistence)
        with patch.dict(sys.modules, {"gateway": SimpleNamespace(session_persistence=fake_persist_mod),
                                      "gateway.session_persistence": fake_persist_mod}):
            with human_origin.verified_turn_origin_scope((authority, "local-t1", 1), acp_policy) as origin1:
                self.assertIsNotNone(origin1)
                self.assertTrue(origin1.is_new_interactive_human)
                self.assertEqual(origin1.attach_new_thread_source(), "user")

            # Unverified ACP turn fails closed AND taints the session.
            live.event_stream.execution = {"execution_generation": 2, "admission_id": "adm-2"}
            with human_origin.verified_turn_origin_scope((authority, "local-t1", 2), acp_policy) as origin2:
                self.assertIsNone(origin2)
                self.assertTrue(human_origin.CURRENT_ACP_STRICT_ORIGIN.get())
                # profile_mcp.hydrate_signet_turn_context must fail closed on unverified strict ACP turns.
                self.assertFalse(profile_mcp.hydrate_signet_turn_context(SimpleNamespace(), [], "hi"))

            # Subsequent verified human turn on now-tainted session cannot mint new interactive threadSource.
            live.event_stream.execution = {"execution_generation": 3, "admission_id": "adm-3"}
            origin_store.bind_admission("local-t1", "adm-3", "Skye")
            with human_origin.verified_turn_origin_scope((authority, "local-t1", 3), acp_policy) as origin3:
                self.assertIsNotNone(origin3)
                self.assertFalse(origin3.is_new_interactive_human)
                self.assertIsNone(origin3.attach_new_thread_source())


class TestSSHAcpHumanOriginIngress(unittest.TestCase):
    def test_admitted_rejects_client_supplied_meta_spoofing(self):
        for packet in (
            {
                "jsonrpc": "2.0", "id": 1, "method": "session/new",
                "params": {"cwd": "/tmp", "_meta": {ssh_acp.HUMAN_ORIGIN_GRANT_KEY: "a" * 64}},
            },
            {
                "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
                "params": {
                    "sessionId": "local-s1",
                    "prompt": [{"type": "text", "text": "hi"}],
                    "_meta": {ssh_acp.HUMAN_ORIGIN_GRANT_KEY: "a" * 64},
                },
            },
            {
                "jsonrpc": "2.0", "id": 3, "method": "_riptide/session/steer",
                "params": {
                    "sessionId": "local-s1",
                    "text": "steer",
                    "_meta": {ssh_acp.HUMAN_ORIGIN_GRANT_KEY: "a" * 64},
                },
            },
        ):
            self.assertFalse(ssh_acp.admitted(packet, "/tmp", set()))

    def test_multimodal_digest_parity_between_ssh_acp_and_human_origin(self):
        png_bytes = b"\x89PNG\r\n\x1a\nfake-image-payload"
        b64 = base64.b64encode(png_bytes).decode("ascii")
        pkt = {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "session/prompt",
            "params": {
                "sessionId": "local-s1",
                "prompt": [
                    {"type": "text", "text": "[Riptide sender: Skye]\nLook at this"},
                    {"type": "image", "mimeType": "image/png", "data": b64},
                ],
            },
        }
        ssh_digest = ssh_acp._packet_content_digest(pkt)
        with tempfile.TemporaryDirectory() as tmp:
            img_path = Path(tmp) / "img.png"
            img_path.write_bytes(png_bytes)
            gw_digest = human_origin.attachments_content_digest(
                "[Riptide sender: Skye]\nLook at this",
                [{"path": str(img_path), "mime": "image/png"}],
            )
        self.assertEqual(ssh_digest, gw_digest)
        self.assertEqual(len(ssh_digest), 64)

        steer_pkt = {
            "jsonrpc": "2.0", "id": 2, "method": "_riptide/session/steer",
            "params": {"sessionId": "local-s1", "text": "[Riptide sender: Skye]\nStop"},
        }
        self.assertEqual(
            ssh_acp._packet_content_digest(steer_pkt),
            human_origin.content_digest("[Riptide sender: Skye]\nStop"),
        )

    def test_mint_human_origin_grant_via_private_unix_socket_and_rejects_world_readable(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            home = Path(tmp)
            sock_path = home / "gateway.sock"
            expected_grant = hashlib.sha256(b"test-grant").hexdigest()
            received = []

            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            os.chmod(sock_path, 0o600)
            srv.listen(2)
            srv.settimeout(2.0)

            def _serve_one():
                try:
                    conn, _ = srv.accept()
                    with conn:
                        data = conn.recv(4096).decode("utf-8").splitlines()[0]
                        received.append(json.loads(data))
                        conn.sendall((json.dumps({"ok": True, "result": {"grant": expected_grant}}) + "\n").encode())
                except OSError:
                    pass

            thread = threading.Thread(target=_serve_one, daemon=True)
            thread.start()
            try:
                grant = ssh_acp.mint_human_origin_grant(
                    str(home), "Skye", "create", hermes_screen_home=str(home), timeout=2.0,
                )
            finally:
                thread.join(timeout=2.0)
                srv.close()

            self.assertEqual(grant, expected_grant)
            self.assertEqual(len(received), 1)
            self.assertEqual(received[0]["verb"], ssh_acp.HUMAN_ORIGIN_CONTROL_VERB)
            self.assertEqual(received[0]["params"]["principal"], "Skye")
            self.assertEqual(received[0]["params"]["action"], "create")

            # Group/world-accessible socket must be skipped fail-closed.
            os.chmod(sock_path, 0o644)
            self.assertIsNone(
                ssh_acp.mint_human_origin_grant(str(home), "Skye", "create", hermes_screen_home=str(home), timeout=0.5)
            )

    def test_attach_human_origin_grant_does_not_mutate_original_packet(self):
        orig = {"jsonrpc": "2.0", "id": 1, "method": "session/new", "params": {"cwd": "/tmp"}}
        grant = "b" * 64
        attached = ssh_acp.attach_human_origin_grant(orig, grant)
        self.assertNotIn("_meta", orig["params"])
        self.assertEqual(attached["params"]["_meta"][ssh_acp.HUMAN_ORIGIN_GRANT_KEY], grant)


class TestStageAndCompatPatchContract(unittest.TestCase):
    def test_stage_script_and_compat_patch_include_human_origin_and_canonical_contracts(self):
        stage_path = HOST / "deploy" / "stage-hermes-execution-runtime.py"
        spec = importlib.util.spec_from_file_location("stage_exec_test", stage_path)
        assert spec is not None and spec.loader is not None
        stage_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(stage_mod)

        self.assertTrue(stage_mod.HUMAN_ORIGIN_PATCH.is_file())
        stage_src = stage_path.read_text(encoding="utf-8")
        self.assertIn("HUMAN_ORIGIN_PATCH,", stage_src)

        patch_text = stage_mod.HUMAN_ORIGIN_PATCH.read_text(encoding="utf-8")
        for expected in (
            "a/acp_adapter/gateway_server.py",
            "a/agent/codex_runtime.py",
            "a/agent/transports/codex_app_server_session.py",
            "a/gateway/run_bootstrap.py",
            "a/gateway/session_busy_controls.py",
            "a/gateway/session_controls.py",
            "a/tui_gateway/contracts/canonical_sessions.py",
            "register_human_origin_control_verb",
            "+    human_origin_grant: str | None = None",
            "+    attachments: list[CanonicalAttachment] | None = None",
        ):
            self.assertIn(expected, patch_text)
        # CanonicalCreateParams, CanonicalSubmitParams, and CanonicalCorrectionParams must all declare human_origin_grant.
        self.assertGreaterEqual(patch_text.count("+    human_origin_grant: str | None = None"), 3)


if __name__ == "__main__":
    unittest.main()
