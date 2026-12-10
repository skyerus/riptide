"""Verify the Hermes v1 config.get / config.set wire contract compat patch."""

import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class HermesConfigContractTest(unittest.TestCase):
    def test_stage_includes_execution_config_contract_patch_and_validates_payloads(self):
        stage_path = Path(__file__).parent / "deploy" / "stage-hermes-execution-runtime.py"
        stage_spec = importlib.util.spec_from_file_location("stage_hermes_config_contract_test", stage_path)
        stage_mod = importlib.util.module_from_spec(stage_spec)
        stage_spec.loader.exec_module(stage_mod)
        patch = stage_mod.EXECUTION_CONFIG_CONTRACT_PATCH
        self.assertTrue(patch.is_file(), f"Missing compat patch: {patch}")
        self.assertEqual(
            stage_mod._patch_targets(patch),
            ["tui_gateway/contracts/canonical_projections.py"],
        )
        source = stage_path.read_text(encoding="utf-8")
        self.assertLess(
            source.index("STREAMED_REPLY_RESUME_PATCH,\n"),
            source.index("EXECUTION_CONFIG_CONTRACT_PATCH,\n"),
        )

        # Verify patched contract models accept every Riptide config.get / config.set shape
        # and upstream service_tier options while rejecting invalid shapes.
        hermes_root = Path("/root/.hermes/hermes-agent")
        orig_file = hermes_root / "tui_gateway" / "contracts" / "canonical_projections.py"
        if not orig_file.is_file():
            self.skipTest("Hermes checkout not present")
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            rel = Path("tui_gateway/contracts/canonical_projections.py")
            dst = scratch / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            base_text = subprocess.check_output(
                ["git", "-C", str(hermes_root), "show", f"HEAD:{rel.as_posix()}"],
                text=True,
            )
            dst.write_text(base_text, encoding="utf-8")
            subprocess.run(["git", "apply", str(patch)], cwd=scratch, check=True)
            # Also confirm VOICE_PATCH still applies cleanly on top of the config contract patch.
            subprocess.run(
                ["git", "apply", "--include", rel.as_posix(), str(stage_mod.VOICE_PATCH)],
                cwd=scratch,
                check=True,
            )
            check_code = """
import importlib.util
import sys
from pathlib import Path
from pydantic import ValidationError

hermes_root = sys.argv[1]
patched_file = Path(sys.argv[2])
sys.path.insert(0, hermes_root)

from tui_gateway.contracts import registry

spec = importlib.util.spec_from_file_location("tui_gateway.contracts._test_canonical_projections", patched_file)
mod = importlib.util.module_from_spec(spec)
mod.__package__ = "tui_gateway.contracts"
orig_declare = registry._declare
registered = {}
registry._declare = lambda table, entry: registered.__setitem__(entry.name, entry)
try:
    spec.loader.exec_module(mod)
finally:
    registry._declare = orig_declare

get_model = registered["config.get"].result
set_model = registered["config.set"].result
assert get_model is mod.CanonicalConfigGetResult
assert set_model is mod.CanonicalConfigSetResult

# Upstream service_tier options
get_model.model_validate({"value": "normal", "options": ["normal", "fast", "auto", "cold", "ultrafast"]})
# Riptide execution_runtime options (dict[str, str])
get_model.model_validate({
    "key": "execution_runtime",
    "value": "antigravity_acp",
    "options": {"codex_app_server": "Codex", "antigravity_acp": "Google Antigravity"},
})
# Riptide antigravity_session metadata (dict[str, str])
get_model.model_validate({"key": "antigravity_session", "value": "", "options": {}})
get_model.model_validate({
    "key": "antigravity_session",
    "value": "conv-123",
    "options": {
        "workspace": "/tmp",
        "synced_count": "4",
        "synced_digest": "a" * 64,
        "gemini_dir": ".riptide-antigravity",
    },
})
# Riptide antigravity_model / antigravity_thought_level controls (list[dict])
controls = [
    {
        "id": "antigravity_model",
        "name": "Model",
        "category": "model",
        "type": "select",
        "currentValue": "gemini-4-neon",
        "options": [{"value": "gemini-4-neon", "name": "Gemini 4 Neon"}],
    },
    {
        "id": "antigravity_thought_level",
        "name": "Thinking",
        "category": "thought_level",
        "type": "select",
        "currentValue": "high",
        "options": [{"value": "high", "name": "High"}],
    },
]
get_model.model_validate({"options": []})
get_model.model_validate({"options": controls})

# Riptide config.set payloads
set_model.model_validate({
    "key": "execution_runtime",
    "value": "antigravity_acp",
    "options": {"codex_app_server": "Codex", "antigravity_acp": "Google Antigravity"},
})
set_model.model_validate({"options": controls})
set_model.model_validate({"key": "busy", "value": "steer", "scope": "session"})

# Invalid payloads must still fail validation
for bad in ({"options": ["bogus_tier"]}, {"options": 123}):
    try:
        get_model.model_validate(bad)
    except ValidationError:
        pass
    else:
        raise AssertionError(f"Expected ValidationError for {bad!r}")
"""
            py_bin = None
            for candidate in [
                sys.executable,
                *(str(p) for p in sorted(Path("/root/.hermes/installs").glob("*/environments/*/venv/bin/python"), reverse=True)),
            ]:
                if Path(candidate).is_file():
                    probe = subprocess.run(
                        [candidate, "-c", "import pydantic"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                    if probe.returncode == 0:
                        py_bin = candidate
                        break
            if py_bin is None:
                self.skipTest("No Python interpreter with pydantic available")
            subprocess.run([py_bin, "-c", check_code, str(hermes_root), str(dst)], check=True)


if __name__ == "__main__":
    unittest.main()
