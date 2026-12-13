"""Profile-scoped Hermes skill discovery and instruction adaptation for Antigravity CLI."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re

_HIDDEN_DIRS = frozenset({"__pycache__", "node_modules"})
_SKILL_SUBDIRS = frozenset({"scripts", "references", "examples", "resources"})
_FRONTMATTER_NAME_RE = re.compile(r"(?m)^name:\s*['\"]?([A-Za-z0-9._-]+)['\"]?\s*$")
_SKILLS_SECTION_RE = re.compile(r"(?ms)^##[ \t]+Skills\b[^\n]*\n.*?(?=^##[ \t]+|\Z)")
_AVAILABLE_SKILLS_RE = re.compile(r"(?s)<available_skills>.*?</available_skills>")
_SKILL_VIEW_RE = re.compile(r"\bskill_view\s*\([^)]*\)|\bskills_list\s*\([^)]*\)|\b(?:skill_view|skills_list)\b")
_SKILL_BULLET_RE = re.compile(r"(?m)^([ \t]*[-*][ \t]+)([A-Za-z0-9._-]+)(\s*:\s*.*)$")
_XML_SKILL_RE = re.compile(r"(?s)(<skill\b[^>]*>)(.*?)(</skill>)")
_XML_NAME_RE = re.compile(r"<name>\s*([A-Za-z0-9._-]+)\s*</name>")


@dataclass(frozen=True)
class SkillSyncResult:
    skill_dirs: tuple[str, ...] = ()
    manifest_path: Path | None = None
    workspace_manifest_written: bool = False
    add_dirs: tuple[str, ...] = ()
    digest: str = ""


def _read_skill_name(skill_md: Path, fallback: str) -> str:
    try:
        with skill_md.open("r", encoding="utf-8", errors="replace") as handle:
            lines = [handle.readline() for _ in range(40)]
    except OSError:
        return fallback
    if not lines or lines[0].strip() != "---":
        return fallback
    frontmatter_lines = []
    for line in lines[1:]:
        if line.strip() == "---":
            break
        frontmatter_lines.append(line)
    match = _FRONTMATTER_NAME_RE.search("".join(frontmatter_lines))
    return match.group(1) if match else fallback


def discover_profile_skills(profile_home: Path) -> dict[str, Path]:
    """Return {skill_name: resolved SKILL.md path} for all skills under <profile_home>/skills."""
    skills_root = Path(profile_home) / "skills"
    if not skills_root.is_dir():
        return {}
    discovered: dict[str, Path] = {}
    visited: set[tuple[int, int]] = set()
    root_resolved = skills_root.resolve()

    for current, dirnames, filenames in os.walk(skills_root, followlinks=True):
        cur_path = Path(current)
        try:
            st = cur_path.stat()
        except OSError:
            dirnames[:] = []
            continue
        inode_key = (st.st_dev, st.st_ino)
        if inode_key in visited:
            dirnames[:] = []
            continue
        visited.add(inode_key)

        dirnames[:] = sorted(
            d for d in dirnames
            if not d.startswith(".") and d not in _HIDDEN_DIRS
        )
        if "SKILL.md" in filenames and cur_path.resolve() != root_resolved:
            skill_md = (cur_path / "SKILL.md").resolve()
            if skill_md.is_file():
                name = _read_skill_name(skill_md, cur_path.name)
                discovered.setdefault(name, skill_md)
            dirnames[:] = [d for d in dirnames if d not in _SKILL_SUBDIRS]
    return discovered


def discover_profile_skill_dirs(profile_home: Path) -> tuple[str, ...]:
    """Return sorted parent directories containing <skill>/SKILL.md for Antigravity's 1-level scanner."""
    skills_root = Path(profile_home) / "skills"
    if not skills_root.is_dir():
        return ()
    containers: set[str] = set()
    visited: set[tuple[int, int]] = set()
    root_resolved = skills_root.resolve()

    for current, dirnames, filenames in os.walk(skills_root, followlinks=True):
        cur_path = Path(current)
        try:
            st = cur_path.stat()
        except OSError:
            dirnames[:] = []
            continue
        inode_key = (st.st_dev, st.st_ino)
        if inode_key in visited:
            dirnames[:] = []
            continue
        visited.add(inode_key)

        dirnames[:] = sorted(
            d for d in dirnames
            if not d.startswith(".") and d not in _HIDDEN_DIRS
        )
        if "SKILL.md" in filenames and cur_path.resolve() != root_resolved:
            if (cur_path / "SKILL.md").is_file():
                containers.add(str(cur_path.parent.resolve()))
            dirnames[:] = [d for d in dirnames if d not in _SKILL_SUBDIRS]
    return tuple(sorted(containers))


def _is_within(path: Path, root: Path) -> bool:
    try:
        resolved = path.resolve()
        root_resolved = root.resolve()
    except OSError:
        return False
    return resolved == root_resolved or resolved.is_relative_to(root_resolved)


def _sync_skills_manifest(manifest_path: Path, skill_dirs: tuple[str, ...], skills_root: Path | None) -> bool:
    """Upsert profile skill container paths in an Antigravity `.agents/skills.json` file."""
    existing_data: dict = {}
    if manifest_path.exists():
        try:
            loaded = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return False
        if not isinstance(loaded, dict):
            return False
        existing_data = loaded
    elif not skill_dirs:
        return False

    existing_entries = existing_data.get("entries")
    if existing_entries is not None and not isinstance(existing_entries, list):
        return False

    preserved_entries: list[dict] = []
    preserved_paths: set[str] = set()
    for entry in existing_entries or []:
        if not isinstance(entry, dict):
            preserved_entries.append(entry)
            continue
        raw_path = entry.get("path")
        if isinstance(raw_path, str) and raw_path.strip():
            candidate = Path(raw_path).expanduser()
            if not candidate.is_absolute():
                candidate = manifest_path.parent.parent / candidate
            if skills_root is not None and _is_within(candidate, skills_root):
                # Managed Hermes skill directory — replaced by the freshly discovered list below.
                continue
            preserved_paths.add(str(candidate.resolve()))
        preserved_entries.append(entry)

    merged_entries = list(preserved_entries)
    for directory in skill_dirs:
        if directory not in preserved_paths:
            merged_entries.append({"path": directory})

    updated_data = dict(existing_data)
    updated_data["entries"] = merged_entries

    serialized = json.dumps(updated_data, indent=2) + "\n"
    existing_raw = None
    if manifest_path.exists():
        try:
            existing_raw = manifest_path.read_text(encoding="utf-8")
        except OSError:
            existing_raw = None
    if existing_raw != serialized:
        manifest_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = manifest_path.with_name(f".{manifest_path.name}.tmp.{os.getpid()}")
        try:
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(serialized)
            os.replace(tmp, manifest_path)
        except OSError:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass
            return False
    return bool(skill_dirs)


def sync_antigravity_skills(profile_home: Path, workspace: Path | None = None) -> SkillSyncResult:
    """Register <profile_home>/skills/**/SKILL.md natively for Antigravity CLI without touching external repos."""
    home = Path(profile_home).resolve()
    if not home.is_dir():
        return SkillSyncResult()
    skills_root_raw = home / "skills"
    skills_root = skills_root_raw.resolve() if skills_root_raw.is_dir() else None
    skill_dirs = discover_profile_skill_dirs(home) if skills_root is not None else ()

    if workspace is None:
        ws_candidate = home / "workspace"
        target_ws = ws_candidate.resolve() if ws_candidate.is_dir() else home
        ws_in_home = True
    else:
        target_ws = Path(workspace).resolve()
        ws_in_home = _is_within(target_ws, home)

    # Never place `.agents/skills.json` directly inside a parent Hermes home that contains
    # `profiles/*`, so child profiles walking up the directory tree cannot inherit root skills.
    safe_workspace_manifest = ws_in_home and not (target_ws / "profiles").is_dir()

    if safe_workspace_manifest:
        manifest_path = target_ws / ".agents" / "skills.json"
        registered = _sync_skills_manifest(manifest_path, skill_dirs, skills_root)
        add_dirs: tuple[str, ...] = ()
        if registered and skills_root is not None and not _is_within(skills_root, target_ws):
            add_dirs = (str(skills_root),)
        digest = (
            hashlib.sha256(json.dumps([list(skill_dirs), list(add_dirs)]).encode("utf-8")).hexdigest()[:16]
            if registered
            else ""
        )
        return SkillSyncResult(
            skill_dirs=skill_dirs,
            manifest_path=manifest_path if registered else None,
            workspace_manifest_written=registered,
            add_dirs=add_dirs,
            digest=digest,
        )

    # External workspace (e.g. a user git repository): never mutate its .agents/skills.json.
    # Stage a profile-owned overlay directory and expose it via `--add-dir`.
    if not skill_dirs or skills_root is None:
        return SkillSyncResult()
    overlay_dir = home / ".riptide-antigravity-skills"
    manifest_path = overlay_dir / ".agents" / "skills.json"
    registered = _sync_skills_manifest(manifest_path, skill_dirs, skills_root)
    if not registered:
        return SkillSyncResult()
    add_dirs = (str(overlay_dir.resolve()), str(skills_root))
    digest = hashlib.sha256(json.dumps([list(skill_dirs), list(add_dirs)]).encode("utf-8")).hexdigest()[:16]
    return SkillSyncResult(
        skill_dirs=skill_dirs,
        manifest_path=manifest_path,
        workspace_manifest_written=False,
        add_dirs=add_dirs,
        digest=digest,
    )


def _annotate_available_skills(block: str, skills_map: dict[str, Path]) -> str:
    if not skills_map:
        return block

    def _annotate_xml(match: re.Match[str]) -> str:
        open_tag, body, close_tag = match.groups()
        if "<path>" in body or "SKILL.md" in body:
            return match.group(0)
        name_match = _XML_NAME_RE.search(body)
        if not name_match:
            return match.group(0)
        skill_path = skills_map.get(name_match.group(1))
        if not skill_path:
            return match.group(0)
        return f"{open_tag}{body}<path>{skill_path}</path>{close_tag}"

    updated = _XML_SKILL_RE.sub(_annotate_xml, block)

    def _annotate_bullet(match: re.Match[str]) -> str:
        prefix, name, rest = match.groups()
        if "SKILL.md" in rest:
            return match.group(0)
        skill_path = skills_map.get(name)
        if not skill_path:
            return match.group(0)
        return f"{prefix}{name}{rest} ({skill_path})"

    return _SKILL_BULLET_RE.sub(_annotate_bullet, updated)


def adapt_hermes_instructions_for_antigravity(
    instructions: str,
    *,
    profile_home: Path | None = None,
    native_skills_registered: bool = False,
) -> str:
    """Adapt Hermes developer instructions for Antigravity CLI without duplicating or breaking skill loading.

    - When Antigravity natively discovers the profile's skills via `.agents/skills.json`, strip
      Hermes's redundant `<available_skills>` section and broken `skill_view(...)` references.
    - Otherwise, replace broken `skill_view(...)` instructions with direct `SKILL.md` file-reading
      guidance and attach resolved `SKILL.md` paths (never dumping skill bodies).
    """
    if not isinstance(instructions, str) or not instructions:
        return instructions or ""
    has_skill_refs = ("<available_skills>" in instructions) or bool(_SKILL_VIEW_RE.search(instructions))
    if not has_skill_refs:
        return instructions

    if native_skills_registered:
        def _strip_section(match: re.Match[str]) -> str:
            text = match.group(0)
            if "<available_skills>" in text or _SKILL_VIEW_RE.search(text):
                return ""
            return text

        cleaned = _SKILLS_SECTION_RE.sub(_strip_section, instructions)
        cleaned = _AVAILABLE_SKILLS_RE.sub("", cleaned)
        # Drop any standalone paragraph solely telling the model to call skill_view / skills_list.
        kept_paragraphs = []
        for para in re.split(r"\n{2,}", cleaned):
            stripped = para.strip()
            if not stripped:
                continue
            if _SKILL_VIEW_RE.search(stripped):
                rewritten = _SKILL_VIEW_RE.sub("read the skill's `SKILL.md` file", stripped)
                kept_paragraphs.append(rewritten)
            else:
                kept_paragraphs.append(para.strip("\n"))
        return "\n\n".join(kept_paragraphs).strip()

    skills_map = discover_profile_skills(Path(profile_home)) if profile_home else {}
    adapted = _AVAILABLE_SKILLS_RE.sub(
        lambda m: _annotate_available_skills(m.group(0), skills_map),
        instructions,
    )
    adapted = _SKILL_VIEW_RE.sub("read the matching `SKILL.md` file directly", adapted)
    return re.sub(r"\n{3,}", "\n\n", adapted).strip()
