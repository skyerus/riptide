import importlib.util
from pathlib import Path
import tempfile
import unittest

HOST = Path(__file__).resolve().parent


def _load_script(name: str):
    path = HOST / "deploy" / name
    spec = importlib.util.spec_from_file_location(name.replace("-", "_").removesuffix(".py"), path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


LEGACY_JOB_CARDS_BLOCK = """<!-- riptide:job-cards:start -->
## Riptide scheduled-job cards

Whenever you create, edit, pause, resume, trigger, or remove a scheduled job / cron job for the user, call `present_job_card` (`riptide_ui`) and include the returned `card_block` verbatim in your reply.

- Pass the real `job_id` returned by the cron tool so Riptide's inline Pause, Run Now, and Jobs controls link directly to the live job.
- For edits (`action: "updated"`), pass `changes` with `field`, `before`, and `after` for every modified field (such as Schedule, Prompt, Delivery, or Status).
- Keep any surrounding text to a single short line—let the card show the schedule, diff, and prompt.
<!-- riptide:job-cards:end -->"""

ACTIVITY_TITLE_BLOCK = """<!-- riptide:activity-title:start -->
## Riptide activity title

Keep the short title up to date.
<!-- riptide:activity-title:end -->"""


class SyncProfileUICardsGuidanceTests(unittest.TestCase):
    def setUp(self):
        self.mod = _load_script("sync-profile-ui-cards-guidance.py")
        self.legacy_mod = _load_script("sync-profile-jobs-guidance.py")

    def test_managed_block_is_more_compact_than_legacy_job_cards_block(self):
        block = self.mod.MANAGED_BLOCK
        self.assertLessEqual(len(block.splitlines()), len(LEGACY_JOB_CARDS_BLOCK.splitlines()))
        self.assertLess(len(block), len(LEGACY_JOB_CARDS_BLOCK))
        for tool_name in ("present_job_card", "present_cron_mandate", "present_shopping_cards", "present_ui_card", "present_demo"):
            self.assertIn(tool_name, block)

    def test_fresh_file_and_idempotency(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "main"
            ws = profile / "workspace"
            ws.mkdir(parents=True)

            path1, changed1 = self.mod.sync_profile_home(profile)
            self.assertEqual(path1, ws / "AGENTS.md")
            self.assertTrue(changed1)
            content = path1.read_text(encoding="utf-8")
            self.assertTrue(content.startswith(self.mod.START_MARKER))
            self.assertTrue(content.endswith(self.mod.END_MARKER + "\n"))

            path2, changed2 = self.mod.sync_profile_home(profile)
            self.assertEqual(path2, path1)
            self.assertFalse(changed2)

    def test_migrates_legacy_job_cards_and_preserves_activity_title_and_user_content(self):
        existing = (
            "# Personal Agent\n\n"
            "Custom user rules stay intact.\n\n"
            f"{ACTIVITY_TITLE_BLOCK}\n\n"
            f"{LEGACY_JOB_CARDS_BLOCK}\n\n"
            "## Footer notes\nKeep me.\n"
        )
        updated = self.mod.upsert_guidance(existing)
        self.assertNotIn("riptide:job-cards:start", updated)
        self.assertNotIn("riptide:job-cards:end", updated)
        self.assertEqual(updated.count(self.mod.START_MARKER), 1)
        self.assertEqual(updated.count(self.mod.END_MARKER), 1)
        self.assertIn("Custom user rules stay intact.", updated)
        self.assertIn(ACTIVITY_TITLE_BLOCK, updated)
        self.assertIn("## Footer notes\nKeep me.", updated)
        self.assertLess(len(updated), len(existing))
        # Idempotent after migration.
        self.assertEqual(self.mod.upsert_guidance(updated), updated)

    def test_deduplicates_when_both_new_and_legacy_blocks_exist(self):
        existing = (
            "# Agent\n\n"
            f"{self.mod.START_MARKER}\nold ui cards\n{self.mod.END_MARKER}\n\n"
            f"{ACTIVITY_TITLE_BLOCK}\n\n"
            f"{LEGACY_JOB_CARDS_BLOCK}\n"
        )
        updated = self.mod.upsert_guidance(existing)
        self.assertEqual(updated.count(self.mod.START_MARKER), 1)
        self.assertNotIn("riptide:job-cards:start", updated)
        self.assertNotIn("old ui cards", updated)
        self.assertIn(ACTIVITY_TITLE_BLOCK, updated)

    def test_check_mode_and_multi_profile_discovery_and_legacy_wrapper(self):
        with tempfile.TemporaryDirectory() as tmp:
            hermes_home = Path(tmp) / ".hermes"
            (hermes_home / "workspace").mkdir(parents=True)
            profile_a = hermes_home / "profiles" / "sable-socials"
            (profile_a / "workspace").mkdir(parents=True)
            profile_b = hermes_home / "profiles" / "rack"
            profile_b.mkdir(parents=True)

            (hermes_home / "workspace" / "AGENTS.md").write_text(
                f"# Default\n\n{LEGACY_JOB_CARDS_BLOCK}\n", encoding="utf-8"
            )
            (profile_a / "workspace" / "AGENTS.md").write_text(
                f"# Sable\n\n{ACTIVITY_TITLE_BLOCK}\n", encoding="utf-8"
            )

            # --check reports exit code 2 without modifying files.
            rc_check = self.mod.main(["--hermes-home", str(hermes_home), "--check"])
            self.assertEqual(rc_check, 2)
            self.assertIn("riptide:job-cards:start", (hermes_home / "workspace" / "AGENTS.md").read_text(encoding="utf-8"))
            self.assertFalse((profile_b / "AGENTS.md").exists())

            # Legacy wrapper delegates cleanly and updates all profiles.
            rc_apply = self.legacy_mod.main(["--hermes-home", str(hermes_home)])
            self.assertEqual(rc_apply, 0)
            for target in (
                hermes_home / "workspace" / "AGENTS.md",
                profile_a / "workspace" / "AGENTS.md",
                profile_b / "AGENTS.md",
            ):
                text = target.read_text(encoding="utf-8")
                self.assertIn(self.mod.START_MARKER, text)
                self.assertNotIn("riptide:job-cards:start", text)
            self.assertIn(ACTIVITY_TITLE_BLOCK, (profile_a / "workspace" / "AGENTS.md").read_text(encoding="utf-8"))

            # Subsequent --check returns 0.
            self.assertEqual(self.mod.main(["--hermes-home", str(hermes_home), "--check"]), 0)


if __name__ == "__main__":
    unittest.main()
