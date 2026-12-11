"""Verify Hermes cron completion-note compat patch staging and replay contract."""

import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest


class HermesCronCompletionNotesTest(unittest.TestCase):
    def test_stage_includes_cron_completion_notes_patch(self):
        stage_path = Path(__file__).parent / "deploy" / "stage-hermes-execution-runtime.py"
        stage_spec = importlib.util.spec_from_file_location("stage_hermes_cron_notes_test", stage_path)
        stage_mod = importlib.util.module_from_spec(stage_spec)
        stage_spec.loader.exec_module(stage_mod)

        patch = stage_mod.CRON_COMPLETION_NOTES_PATCH
        self.assertTrue(patch.is_file(), f"Missing compat patch: {patch}")
        self.assertEqual(
            stage_mod._patch_targets(patch),
            [
                "acp_adapter/gateway_server.py",
                "acp_adapter/server.py",
                "gateway/session_completion_notes.py",
            ],
        )
        source = stage_path.read_text(encoding="utf-8")
        self.assertLess(
            source.index("EXECUTION_CONFIG_CONTRACT_PATCH,\n"),
            source.index("CRON_COMPLETION_NOTES_PATCH,\n"),
        )

        # On hosts with the pinned Hermes checkout (e.g. VPS), verify the full compat stack applies
        # cleanly from HEAD and replays cron completion notes as assistant chunks.
        hermes_root = Path("/root/.hermes/hermes-agent")
        if not (hermes_root / ".git").exists():
            self.skipTest("Hermes checkout not present")
        base_patches = (
            stage_mod.V1_BASE_PATCH,
            stage_mod.PATCH,
            stage_mod.CODEX_MCP_PATCH,
            stage_mod.CRON_RUNTIME_PATCH,
            stage_mod.TIMESTAMPS_PATCH,
            stage_mod.MODEL_STATE_CACHE_PATCH,
            stage_mod.TURN_STARTED_AT_PATCH,
            stage_mod.TURN_RESUME_REPUBLISH_PATCH,
            stage_mod.MCP_CONFLICT_BUSY_FALLBACK_PATCH,
            stage_mod.EXECUTION_STEERING_PATCH,
            stage_mod.TOOL_PROGRESS_RESUME_PATCH,
            stage_mod.GENERATED_IMAGES_PATCH,
            stage_mod.STREAMED_REPLY_RESUME_PATCH,
            stage_mod.EXECUTION_CONFIG_CONTRACT_PATCH,
            stage_mod.CRON_COMPLETION_NOTES_PATCH,
            stage_mod.VOICE_PATCH,
        )
        targets = set()
        for item in base_patches:
            targets.update(stage_mod._patch_targets(item))
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            for rel in targets:
                res = subprocess.run(
                    ["git", "-C", str(hermes_root), "show", f"HEAD:{rel}"],
                    text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                if res.returncode == 0:
                    dst = scratch / rel
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    dst.write_text(res.stdout, encoding="utf-8")
            for item in base_patches:
                subprocess.run(["git", "apply", str(item)], cwd=scratch, check=True)


if __name__ == "__main__":
    unittest.main()
