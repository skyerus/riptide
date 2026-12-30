"""Unit and negative regression tests for scripts/check-agent-guidance.py.

Verifies both:
1. All automated guidance and cross-language invariant checks (CHK-01..CHK-09)
   pass cleanly on the real repository checkout.
2. Every individual check actually catches real violations using isolated
   `tempfile.TemporaryDirectory` fixtures.
"""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

HOST = Path(__file__).resolve().parent
REPO_ROOT = HOST.parent
CHECKER_PATH = REPO_ROOT / "scripts" / "check-agent-guidance.py"


def _load_checker():
    spec = importlib.util.spec_from_file_location("check_agent_guidance", CHECKER_PATH)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def _write(root: Path, rel: str, content: str) -> Path:
    target = root / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    return target


class AgentGuidanceChecksTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.checker = _load_checker()

    # ------------------------------------------------------------------
    # Positive checks on the real repository checkout
    # ------------------------------------------------------------------

    def test_real_repo_passes_all_checks_via_api_and_cli(self):
        # Single full-repo scan in strict mode (strict is a superset of non-strict across CHK-01..CHK-09).
        results = self.checker.run_all_checks(REPO_ROOT, strict=True)
        self.assertEqual(len(results), 9)
        for r in results:
            self.assertTrue(
                r.passed,
                f"{r.check_id} ({r.name}, strict=True) failed: {r.errors}",
            )

        # Verify CLI entrypoint, --root, --strict, and --json contract without duplicating full-repo scans.
        with tempfile.TemporaryDirectory() as tmp:
            mini = Path(tmp)
            _write(mini, "AGENTS.md", "# Minimal Repo\n")
            _write(
                mini,
                "App/ChatComposer.swift",
                (
                    "struct ChatComposer {\n"
                    "  var body: some View {\n"
                    "    MessageComposer(draft: $draft) {\n"
                    "      contextButton\n"
                    "    } actions: { _ in }\n"
                    "  }\n"
                    '  let a = accessibilityIdentifier("context-usage")\n'
                    '  let b = accessibilityIdentifier("context-unavailable")\n'
                    "}\n"
                ),
            )
            _write(mini, "App/ChatScreen.swift", "struct ChatScreen { let c = ChatComposer() }\n")
            _write(mini, "App/CodexChatsScreen.swift", "struct CodexChatsScreen { let c = ChatComposer() }\n")
            _write(mini, "App/CodexLiveScreen.swift", "struct CodexLiveScreen { let c = ChatComposer() }\n")
            for cli_args in (["--root", str(mini), "--json"], ["--root", str(mini), "--strict", "--json"]):
                proc = subprocess.run(
                    [sys.executable, "-BS", str(CHECKER_PATH), *cli_args],
                    cwd=str(REPO_ROOT),
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                payload = json.loads(proc.stdout)
                self.assertEqual(payload["failed"], 0)
                self.assertEqual(payload["passed"], payload["total"])
                self.assertEqual(payload["total"], 9)

    def test_dynamic_sync_profile_ui_cards_matches_riptide_ui_mcp_tools(self):
        import riptide_ui_mcp

        spec = importlib.util.spec_from_file_location(
            "sync_profile_ui_cards_guidance_mod",
            HOST / "deploy" / "sync-profile-ui-cards-guidance.py",
        )
        sync_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(sync_mod)

        actual_tools = {tool["name"] for tool in riptide_ui_mcp.TOOLS}
        self.assertTrue(actual_tools)
        for tool_name in actual_tools:
            self.assertIn(f"`{tool_name}`", sync_mod.MANAGED_BLOCK)

    # ------------------------------------------------------------------
    # CHK-01 negative tests: byte & line budgets
    # ------------------------------------------------------------------

    def test_chk01_catches_oversized_agents_md_and_oversized_skill_bundle(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "AGENTS.md", "# Rules\n" + ("word " * 500) + "\n")
            _write(root, "README.md", "# Readme\n" + ("x" * 5600) + "\n")
            _write(root, "docs/oversized.md", "# Docs\n" + ("d" * 5100) + "\n")
            _write(root, "Host/compat/oversized.md", "# Compat\n" + ("c" * 3600) + "\n")
            _write(root, "Host/custom-skill/SKILL.md", "---\nname: custom\ndescription: x\n---\n" + ("a" * 4100))
            _write(root, ".agents/skills/bloated/SKILL.md", "---\nname: bloated\ndescription: x\n---\n" + ("b" * 26_000))

            res = self.checker.check_guidance_budgets(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("AGENTS.md", joined)
            self.assertIn("README.md", joined)
            self.assertIn("docs/oversized.md", joined)
            self.assertIn("Host/compat/oversized.md", joined)
            self.assertIn("Host/custom-skill/SKILL.md", joined)
            self.assertIn(".agents/skills/bloated", joined)

    def test_chk01_catches_too_many_lines_in_agents_md(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "AGENTS.md", "\n".join(f"- line {i}" for i in range(35)) + "\n")
            res = self.checker.check_guidance_budgets(root, strict=False)
            self.assertFalse(res.passed)
            self.assertTrue(any("lines" in e for e in res.errors))

    # ------------------------------------------------------------------
    # CHK-02 negative tests: links, anchors, backtick paths, symlinks, connectors
    # ------------------------------------------------------------------

    def test_chk02_catches_broken_links_anchors_backticks_and_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "README.md", "# Title\n\n## Real Section\n")
            _write(
                root,
                "docs/guide.md",
                (
                    "# Guide\n"
                    "See [missing file](nope.md).\n"
                    "See [bad anchor](../README.md#missing-anchor).\n"
                    "Run `Host/does_not_exist.py`.\n"
                    "Local path /Users/alice/dev/repo/file.txt.\n"
                    '<img src="screenshots/missing.png">\n'
                ),
            )
            # Broken symlink + symlinked SKILL.md
            os.symlink("/nonexistent/target/file", root / "docs" / "broken-link.md")
            _write(root, "Host/real.md", "hi\n")
            (root / "Host" / "sym-skill").mkdir(parents=True)
            os.symlink(root / "Host" / "real.md", root / "Host" / "sym-skill" / "SKILL.md")

            res = self.checker.check_links_paths_and_symlinks(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("nope.md", joined)
            self.assertIn("missing-anchor", joined)
            self.assertIn("Host/does_not_exist.py", joined)
            self.assertIn("hardcoded personal path", joined)
            self.assertIn("screenshots/missing.png", joined)
            self.assertIn("Broken symlink", joined)
            self.assertIn("must not be a symlink", joined)

    def test_chk02_catches_retired_or_missing_connector_rows(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Sources/RiptideCore/RemoteProfile.swift",
                (
                    'public enum RemoteKind {\n'
                    '    public var name: String {\n'
                    '        switch self {\n'
                    '        case .hermes: "Hermes"\n'
                    '        case .acp: "ACP-compatible agent"\n'
                    '        }\n'
                    '    }\n'
                    '    public static var allCases: [RemoteKind] { [.hermes, .acp] }\n'
                    '}\n'
                ),
            )
            _write(
                root,
                "docs/agent-connectors.md",
                (
                    "| Riptide option | Host interface |\n"
                    "| --- | --- |\n"
                    "| Hermes | `hermes acp` |\n"
                    "| GhostBot | `ghost acp` |\n"
                ),
            )
            res = self.checker.check_links_paths_and_symlinks(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("ACP-compatible agent", joined)
            self.assertIn("GhostBot", joined)

    # ------------------------------------------------------------------
    # CHK-03 negative tests: YAML frontmatter, duplicate names, tool drift
    # ------------------------------------------------------------------

    def test_chk03_catches_bad_frontmatter_duplicate_names_and_tool_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "Host/bad-skill/SKILL.md", "# Missing frontmatter\n")
            _write(root, "Host/camel/SKILL.md", "---\nname: NotKebab\ndescription: ok\n---\n")
            _write(root, "Host/dup1/SKILL.md", "---\nname: same-skill\ndescription: one\n---\n")
            _write(root, "Host/dup2/SKILL.md", "---\nname: same-skill\ndescription: two\n---\n")
            _write(
                root,
                "Host/riptide_ui_mcp.py",
                'TOOLS = [{"name": "present_ui_card", "inputSchema": {}}, {"name": "present_demo", "inputSchema": {}}]\n',
            )
            _write(
                root,
                "Host/deploy/sync-profile-ui-cards-guidance.py",
                'MANAGED_BLOCK = "Use `present_ui_card` and `present_phantom_card`."\n',
            )
            _write(
                root,
                "Host/update_ssh_release.py",
                'PAYLOAD = ("missing_module.py",)\nRESOURCES = ("missing/SKILL.md",)\n',
            )

            res = self.checker.check_skills_and_mcp_tool_parity(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("missing opening '---'", joined)
            self.assertIn("must be kebab-case", joined)
            self.assertIn("Duplicate skill name 'same-skill'", joined)
            self.assertIn("tool drift", joined)
            self.assertIn("missing_module.py", joined)
            self.assertIn("missing/SKILL.md", joined)

    # ------------------------------------------------------------------
    # CHK-04 negative tests: UITest symbol & CLI flag doc drift
    # ------------------------------------------------------------------

    def test_chk04_catches_missing_uitest_method_and_invalid_cli_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "UITests/WorkspaceUXUITests.swift",
                "final class WorkspaceUXUITests { func testExistingFlow() {} }\n",
            )
            _write(
                root,
                "Host/sample_tool.py",
                (
                    "import argparse\n"
                    "p = argparse.ArgumentParser()\n"
                    "p.add_argument('--workspace', required=True)\n"
                ),
            )
            _write(
                root,
                "docs/rehearsal.md",
                (
                    "Run `WorkspaceUXUITests.testDeletedFlow`.\n"
                    "Invoke `python3 Host/sample_tool.py --workspace /tmp --nonexistent-flag`.\n"
                ),
            )
            res = self.checker.check_uitest_and_cli_flag_integrity(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("WorkspaceUXUITests.testDeletedFlow", joined)
            self.assertIn("--nonexistent-flag", joined)

    # ------------------------------------------------------------------
    # CHK-05 negative tests: Hermes pinned SHA drift & orphan patch
    # ------------------------------------------------------------------

    def test_chk05_catches_deploy_sha_mismatch_doc_drift_and_orphan_patch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pin_a = "a" * 40
            pin_b = "b" * 40
            _write(
                root,
                "Host/deploy/stage-hermes-execution-runtime.py",
                f'PIN = "{pin_a}"\nPATCH = "hermes-missing.patch"\n',
            )
            _write(
                root,
                "Host/deploy/stage-hermes-voice.py",
                f'HERMES_REVISION = "{pin_b}"\n',
            )
            _write(root, "Host/compat/hermes-orphan-new.patch", "diff --git a/x b/x\n")

            res = self.checker.check_hermes_compat_and_sha_consistency(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("Pinned Hermes SHAs disagree", joined)
            self.assertIn("hermes-missing.patch", joined)
            self.assertIn("hermes-orphan-new.patch", joined)

            # Also verify drifted doc SHA when deploy scripts agree
            _write(root, "Host/deploy/stage-hermes-voice.py", f'HERMES_REVISION = "{pin_a}"\n')
            _write(root, "Host/compat/hermes-guide.md", f"Targets Hermes revision `{pin_b}`.\n")
            res2 = self.checker.check_hermes_compat_and_sha_consistency(root, strict=False)
            self.assertFalse(res2.passed)
            self.assertTrue(any(pin_b in e for e in res2.errors))

    # ------------------------------------------------------------------
    # CHK-06 negative tests: Swift <-> Python constant parity drift
    # ------------------------------------------------------------------

    def test_chk06_catches_swift_python_limit_and_capability_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Copy the real contract files, then deliberately introduce mismatches.
            for rel in (
                "Sources/RiptideCore/ActionCard.swift",
                "Sources/RiptideCore/ShoppingCards.swift",
                "Sources/RiptideCore/DemoArtifact.swift",
                "Sources/RiptideCore/SignetCronMandates.swift",
                "Sources/RiptideCore/RemotePairingFields.swift",
                "Sources/RiptideCore/SenderAttribution.swift",
                "Sources/RiptideCore/SessionControls.swift",
                "Sources/RiptideCore/ACPClient.swift",
                "Host/riptide_ui_mcp.py",
                "Host/riptide_demo_media.py",
                "Host/agent_profile.py",
                "Host/ssh_acp.py",
            ):
                dst = root / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(REPO_ROOT / rel, dst)

            # Mutate ShoppingCards max items + ActionCard maxActions + ssh_acp capability key
            ui_path = root / "Host" / "riptide_ui_mcp.py"
            ui_text = ui_path.read_text(encoding="utf-8")
            ui_text = ui_text.replace("MAX_SHOPPING_ITEMS = 20", "MAX_SHOPPING_ITEMS = 99")
            ui_text = ui_text.replace("MAX_ACTIONS = 6", "MAX_ACTIONS = 9")
            ui_path.write_text(ui_text, encoding="utf-8")

            ssh_path = root / "Host" / "ssh_acp.py"
            ssh_text = ssh_path.read_text(encoding="utf-8")
            ssh_text = ssh_text.replace(
                '("riptide.app/demo-media", demo_media_enabled)',
                '("riptide.app/demo-media", demo_media_enabled), ("riptide.app/unrecognized-cap", True)',
            )
            ssh_path.write_text(ssh_text, encoding="utf-8")

            res = self.checker.check_swift_python_contract_parity(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("Shopping.maxItems", joined)
            self.assertIn("ActionCard.maxActions", joined)
            self.assertIn("riptide.app/unrecognized-cap", joined)

    # ------------------------------------------------------------------
    # CHK-07 negative tests: ChatComposer & context ring invariant
    # ------------------------------------------------------------------

    def test_chk07_catches_conditional_context_button_and_direct_message_composer(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "App/ChatComposer.swift",
                (
                    "struct ChatComposer {\n"
                    "  var body: some View {\n"
                    "    MessageComposer(draft: $draft) {\n"
                    "      if showContextRing {\n"
                    "        contextButton\n"
                    "      }\n"
                    "    } actions: { _ in }\n"
                    "  }\n"
                    '  let a = accessibilityIdentifier("context-usage")\n'
                    "}\n"
                ),
            )
            _write(root, "App/ChatScreen.swift", "struct ChatScreen { var body: some View { Text(\"no composer\") } }\n")
            _write(root, "App/CodexChatsScreen.swift", "struct CodexChatsScreen { var b = ChatComposer() }\n")
            _write(root, "App/CodexLiveScreen.swift", "struct CodexLiveScreen { var b = ChatComposer() }\n")
            _write(root, "App/BespokeChatScreen.swift", "struct BespokeChatScreen { var b = MessageComposer() }\n")

            res = self.checker.check_chat_composer_and_context_ring(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("context-unavailable", joined)
            self.assertIn("unconditionally", joined)
            self.assertIn("App/ChatScreen.swift", joined)
            self.assertIn("App/BespokeChatScreen.swift", joined)

    # ------------------------------------------------------------------
    # CHK-08 negative tests: raw chat-phrase intent routing
    # ------------------------------------------------------------------

    def test_chk08_catches_phrase_matching_in_production_and_ignores_fixtures(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Sources/RiptideCore/ChatRouter.swift",
                'if userMessage.lowercased().contains("pair agent") { startPairing() }\n',
            )
            _write(
                root,
                "Host/router.py",
                'if "create cron" in user_text.lower(): spawn_cron()\n',
            )
            # Fixture files should be ignored.
            _write(
                root,
                "Sources/RiptideCore/FixtureTransport.swift",
                'if userMessage.lowercased().contains("pair agent") { demo() }\n',
            )
            res = self.checker.check_no_production_phrase_intent_routing(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("Sources/RiptideCore/ChatRouter.swift", joined)
            self.assertIn("Host/router.py", joined)
            self.assertNotIn("FixtureTransport.swift", joined)

    # ------------------------------------------------------------------
    # CHK-09 negative tests: CI stdlib suite omission & secret files
    # ------------------------------------------------------------------

    def test_chk09_catches_missing_ci_stdlib_suite_and_tracked_secrets(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                "Host/test_alpha.py",
                "import unittest\nclass T(unittest.TestCase):\n  def test_ok(self): pass\n",
            )
            _write(
                root,
                "Host/test_beta.py",
                "import unittest\nclass T(unittest.TestCase):\n  def test_ok(self): pass\n",
            )
            _write(
                root,
                ".github/workflows/ci.yml",
                "jobs:\n  test:\n    steps:\n      - run: python3 -m unittest test_alpha test_ghost\n",
            )
            _write(root, "Host/apns_key.p8", "PRIVATE KEY")
            _write(root, "Host/codex_auth.json", "{}")
            _write(root, "Riptide.xcodeproj/project.pbxproj", "// generated")

            res = self.checker.check_ci_completeness_and_secret_hygiene(root, strict=False)
            self.assertFalse(res.passed)
            joined = "\n".join(res.errors)
            self.assertIn("scripts/check-agent-guidance.py", joined)
            self.assertIn("test_beta", joined)
            self.assertIn("test_ghost", joined)
            self.assertIn("apns_key.p8", joined)
            self.assertIn("codex_auth.json", joined)
            self.assertIn("project.pbxproj", joined)

            # Strict mode also requires --strict in .github/workflows/ci.yml
            _write(
                root,
                ".github/workflows/ci.yml",
                (
                    "jobs:\n  test:\n    steps:\n"
                    "      - run: python3 -B scripts/check-agent-guidance.py\n"
                    "      - run: python3 -m unittest test_alpha test_beta\n"
                ),
            )
            res_strict = self.checker.check_ci_completeness_and_secret_hygiene(root, strict=True)
            self.assertFalse(res_strict.passed)
            self.assertTrue(
                any("scripts/check-agent-guidance.py --strict" in e for e in res_strict.errors)
            )


if __name__ == "__main__":
    unittest.main()
