#!/usr/bin/env python3
"""Backwards-compatible wrapper delegating to sync-profile-ui-cards-guidance.py."""

import importlib.util
from pathlib import Path


def _load_canonical():
    target = Path(__file__).resolve().with_name("sync-profile-ui-cards-guidance.py")
    spec = importlib.util.spec_from_file_location("sync_profile_ui_cards_guidance", target)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load {target}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_MOD = _load_canonical()

START_MARKER = _MOD.START_MARKER
END_MARKER = _MOD.END_MARKER
LEGACY_START_MARKER = _MOD.LEGACY_START_MARKER
LEGACY_END_MARKER = _MOD.LEGACY_END_MARKER
MANAGED_BLOCK = _MOD.MANAGED_BLOCK
upsert_guidance = _MOD.upsert_guidance
discover_profile_homes = _MOD.discover_profile_homes
target_agents_file = _MOD.target_agents_file
sync_profile_home = _MOD.sync_profile_home
main = _MOD.main


if __name__ == "__main__":
    raise SystemExit(main())
