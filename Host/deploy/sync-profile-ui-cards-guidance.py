#!/usr/bin/env python3
"""Ensure Hermes profile AGENTS.md files include consolidated Riptide UI card guidance."""

import argparse
from pathlib import Path
import re
import sys

START_MARKER = "<!-- riptide:ui-cards:start -->"
END_MARKER = "<!-- riptide:ui-cards:end -->"
LEGACY_START_MARKER = "<!-- riptide:job-cards:start -->"
LEGACY_END_MARKER = "<!-- riptide:job-cards:end -->"

MANAGED_BLOCK = f"""{START_MARKER}
## Riptide UI cards (`riptide_ui`)
Use native cards instead of plain text; include the returned block verbatim (keep surrounding text brief; see tool schemas and the `shopping` skill for Face ID checkout):
- Scheduled/cron job changes -> `present_job_card` (pass real `job_id`, plus `changes` on edits)
- Cron Signet mandates -> `present_cron_mandate` (check `signet.cron_mandates()` first)
- Product recommendations/comparisons -> `present_shopping_cards` (use cards, not bullet lists)
- Approvals, choices, browser handoff, or HTML/SVG/video demos -> `present_ui_card` / `present_demo`
{END_MARKER}"""

_BLOCK_RE = re.compile(
    re.escape(START_MARKER) + r".*?" + re.escape(END_MARKER),
    re.DOTALL,
)
_LEGACY_BLOCK_RE = re.compile(
    re.escape(LEGACY_START_MARKER) + r".*?" + re.escape(LEGACY_END_MARKER),
    re.DOTALL,
)


def _strip_block(text: str, pattern: re.Pattern[str]) -> str:
    """Remove all occurrences of `pattern` while collapsing surrounding blank lines cleanly."""
    cleaned = pattern.sub("", text)
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned)
    return cleaned.strip("\n")


def upsert_guidance(existing: str) -> str:
    """Insert or update the managed Riptide UI cards block, migrating any legacy job-cards block."""
    if _BLOCK_RE.search(existing):
        first_seen = False

        def _replace_once(_match: re.Match[str]) -> str:
            nonlocal first_seen
            if not first_seen:
                first_seen = True
                return MANAGED_BLOCK
            return ""

        updated = _BLOCK_RE.sub(_replace_once, existing)
        if _LEGACY_BLOCK_RE.search(updated):
            updated = _strip_block(updated, _LEGACY_BLOCK_RE)
        else:
            updated = re.sub(r"\n{3,}", "\n\n", updated).strip("\n")
        return updated + "\n" if updated else MANAGED_BLOCK + "\n"

    if _LEGACY_BLOCK_RE.search(existing):
        first_seen = False

        def _migrate_once(_match: re.Match[str]) -> str:
            nonlocal first_seen
            if not first_seen:
                first_seen = True
                return MANAGED_BLOCK
            return ""

        updated = _LEGACY_BLOCK_RE.sub(_migrate_once, existing)
        updated = re.sub(r"\n{3,}", "\n\n", updated).strip("\n")
        return updated + "\n" if updated else MANAGED_BLOCK + "\n"

    stripped = existing.rstrip()
    if not stripped:
        return MANAGED_BLOCK + "\n"
    return stripped + "\n\n" + MANAGED_BLOCK + "\n"


def discover_profile_homes(hermes_home: Path) -> list[Path]:
    """Return the default Hermes home plus any subdirectories under profiles/."""
    homes: list[Path] = []
    if hermes_home.is_dir():
        homes.append(hermes_home)
    profiles_dir = hermes_home / "profiles"
    if profiles_dir.is_dir():
        for entry in sorted(profiles_dir.iterdir()):
            if entry.is_dir() and not entry.is_symlink():
                homes.append(entry)
    return homes


def target_agents_file(profile_home: Path) -> Path:
    """Resolve the AGENTS.md path read in a profile's workspace cwd."""
    workspace = profile_home / "workspace"
    if workspace.is_dir():
        return workspace / "AGENTS.md"
    return profile_home / "AGENTS.md"


def sync_profile_home(profile_home: Path, *, check_only: bool = False) -> tuple[Path, bool]:
    """Sync AGENTS.md in one profile home (or its workspace/ cwd). Returns (path, changed)."""
    target = target_agents_file(profile_home)
    existing = target.read_text(encoding="utf-8") if target.exists() else ""
    updated = upsert_guidance(existing)
    changed = updated != existing
    if changed and not check_only:
        target.write_text(updated, encoding="utf-8")
    return target, changed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--hermes-home",
        type=Path,
        default=Path.home() / ".hermes",
        help="Root Hermes home directory (syncs default home + profiles/*).",
    )
    parser.add_argument(
        "--profile-home",
        type=Path,
        action="append",
        dest="profile_homes",
        help="Explicit profile home directory to sync (may be passed multiple times).",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Report which AGENTS.md files would change without modifying them.",
    )
    args = parser.parse_args(argv)
    homes = args.profile_homes if args.profile_homes else discover_profile_homes(args.hermes_home)
    if not homes:
        print("No Hermes profile directories found.", file=sys.stderr)
        return 1
    changed_count = 0
    for home in homes:
        path, changed = sync_profile_home(home, check_only=args.check)
        if changed:
            changed_count += 1
            verb = "Would update" if args.check else "Updated"
            print(f"{verb}: {path}")
        else:
            print(f"Up to date: {path}")
    return 2 if (args.check and changed_count > 0) else 0


if __name__ == "__main__":
    raise SystemExit(main())
