#!/usr/bin/env python3
"""Automated agent guidance, link integrity, schema parity, and hygiene checks.

Zero-dependency Python 3.11+ stdlib script enforcing Riptide's automatable
guidance rules (CHK-01 through CHK-09) across docs, skills, CI, Swift
RiptideCore, App views, and Python Host scripts.

Usage:
    python3 -B scripts/check-agent-guidance.py
    python3 -B scripts/check-agent-guidance.py --strict
    python3 -B scripts/check-agent-guidance.py --root /path/to/checkout --json
"""

from __future__ import annotations

import argparse
import ast
from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import re
import subprocess
import sys

# ---------------------------------------------------------------------------
# Baseline configuration (Step 2 budgets: enforce no further growth today;
# tightened to strict targets after Step 3/4 pruning).
# ---------------------------------------------------------------------------

AGENTS_MD_MAX_BYTES = 2500
AGENTS_MD_MAX_LINES = 35

DEFAULT_HOST_SKILL_MAX_BYTES = 6000
DEFAULT_COMPAT_DOC_MAX_BYTES = 4500
DEFAULT_DOCS_MD_MAX_BYTES = 6000
DEFAULT_SKILL_BUNDLE_MAX_BYTES = 25_000
STRICT_README_MAX_BYTES = 6000

# Tightened after Step 3/4 pruning: Step 2 per-file ceilings prevent any
# further prose growth while keeping the unmodified Step 2 baseline green.
BASELINE_FILE_BYTE_CEILINGS: dict[str, int] = {
    "README.md": 43_000,
    "docs/agent-connectors.md": 8200,
    "Host/compat/hermes-execution-runtime-acp.md": 9000,
    "Host/hermes-browser-handoff/SKILL.md": 7500,
}

# Tightened after Step 3/4 pruning: vendored React Stageshow bundle allowlisted
# only at its Step 2 baseline footprint so no new oversized skill can land.
BASELINE_SKILL_BUNDLE_ALLOWLIST: dict[str, int] = {
    "stageshow": 205_000,
}

# Host-only runtime filenames referenced in operator docs that intentionally do
# not live inside this Git repository.
HOST_RUNTIME_FILENAME_ALLOWLIST: frozenset[str] = frozenset({
    "auth.json",
    "riptide-shared-browser.json",
    "config.yaml",
    "mcp_config.json",
})

# Tightened after Step 3/4 pruning: pre-existing legacy doc drift entries that
# fail under --strict while blocking any NEW broken references on default runs.
BASELINE_LEGACY_BACKTICK_PATHS: frozenset[tuple[str, str]] = frozenset({
    ("README.md", "hermes_mobile.py"),
})
BASELINE_LEGACY_CONNECTOR_ROWS: frozenset[str] = frozenset({
    "Codex",
})
BASELINE_LEGACY_UITEST_REFS: frozenset[tuple[str, str]] = frozenset({
    (
        "docs/stageshow-rehearsal.md",
        "AgentChatsUITests.testChatPickerSearchesAndSwitchesBetweenMainAndSideChat",
    ),
})
BASELINE_LEGACY_HERMES_SHAS: frozenset[tuple[str, str]] = frozenset({
    ("README.md", "8fc0374447313e276f6b9a2764bfc750190c966a"),
    ("Host/compat/acp-steering.md", "8fc0374447313e276f6b9a2764bfc750190c966a"),
    ("Host/compat/hermes-gateway-chat-speed.md", "8fc0374447313e276f6b9a2764bfc750190c966a"),
    ("Host/compat/hermes-gateway-pairing.md", "8fc0374447313e276f6b9a2764bfc750190c966a"),
})

# Tightened after Step 3/4 pruning: pre-existing Hermes 8fc03744 patches still
# kept on disk until legacy compat cleanup; any NEW unreferenced patch fails.
LEGACY_UNREFERENCED_HERMES_PATCHES: frozenset[str] = frozenset({
    "hermes-acp-fast-resume.patch",
    "hermes-acp-progress-resume.patch",
    "hermes-acp-reconnected-steering.patch",
    "hermes-acp-steering.patch",
    "hermes-acp-turn-status.patch",
    "hermes-agent-profile-photo.patch",
    "hermes-codex-assistant-progress.patch",
    "hermes-codex-chrome-input-approval.patch",
    "hermes-codex-computer-use-images.patch",
    "hermes-codex-context-compaction.patch",
    "hermes-codex-image-generation-transcript.patch",
    "hermes-codex-image-view-transcript.patch",
    "hermes-codex-turn-timeout.patch",
    "hermes-gateway-chat-speed.patch",
    "hermes-gateway-pairing.patch",
    "hermes-gateway-retire-safari.patch",
    "hermes-native-chrome.patch",
})

EXCLUDED_NON_GUIDANCE_MD: frozenset[str] = frozenset({
    "Packages/RiptideTerminal/THIRD_PARTY_NOTICES.md",
})

KEBAB_CASE_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
SHA40_RE = re.compile(r"\b[0-9a-f]{40}\b")
URL_RE = re.compile(r"https?://\S+")
FENCED_BLOCK_RE = re.compile(r"```.*?```", re.DOTALL)
MD_LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
HTML_IMG_SRC_RE = re.compile(r"""<img\b[^>]*\bsrc\s*=\s*["']([^"']+)["']""", re.IGNORECASE)
BACKTICK_PATH_RE = re.compile(
    r"`([^`\s]+?\.(?:py|sh|swift|patch|mjs|yml|yaml|service|timer))`"
)
UITEST_REF_RE = re.compile(r"\b([A-Za-z0-9_]+UITests)\.(test[A-Za-z0-9_]+)\b")
CLI_INVOCATION_RE = re.compile(r"(Host/[A-Za-z0-9_./-]+\.py)([^\n`]*)")
CLI_FLAG_RE = re.compile(r"--[a-z][a-z0-9-]*")

# External MCP tools referenced in Host/hermes-browser-handoff/SKILL.md that
# belong to agent-signet rather than Host/*_mcp.py.
EXTERNAL_SIGNET_TOOLS: frozenset[str] = frozenset({
    "signet_search",
    "signet_execute",
    "signet_feedback",
})

# Structured protocol wire prefixes legitimately matched in production code.
ALLOWED_STRUCTURED_PREFIXES: tuple[str, ...] = (
    "[Riptide action: ",
    "[Riptide sender: ",
    "[Riptide photo reference: ",
    "Pair Hermes profile: ",
    "Approve purchase: ",
    "[cron:",
)

# Prohibited raw natural-language chat-phrase intent-routing patterns in
# production Swift/Python code (CHK-08).
PROHIBITED_PHRASE_ROUTING_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    (
        "swift_chat_phrase_contains",
        re.compile(
            r"""(?:prompt|message|userText|userMessage|chatText|draft|inputText)"""
            r"""(?:\.\w+\(\))*\.lowercased\(\)\.(?:contains|hasPrefix)\(\s*"[^"]*(?:"""
            r"""pair |connect agent|approve |reject |delete job|create cron|schedule |"""
            r"""open browser|buy |checkout|purchase |rename |set name|switch runtime"""
            r""")[^"]*"\s*\)""",
            re.IGNORECASE,
        ),
    ),
    (
        "python_chat_phrase_routing",
        re.compile(
            r"""["'][^"']*(?:pair |connect agent|approve |reject |delete job|"""
            r"""create cron|open browser|checkout|purchase |rename |switch runtime)"""
            r"""[^"']*["']\s+in\s+(?:prompt|message|user_text|user_message|chat_text|text)\.lower\(\)""",
            re.IGNORECASE,
        ),
    ),
    (
        "python_prompt_regex_phrase_dispatch",
        re.compile(
            r"""re\.(?:search|match)\(\s*r?["'][^"']*(?:pair\s+agent|connect\s+agent|"""
            r"""create\s+cron|delete\s+job|open\s+browser|approve\s+purchase)"""
            r"""[^"']*["']\s*,\s*(?:prompt|message|user_text|user_message|chat_text)""",
            re.IGNORECASE,
        ),
    ),
)

FORBIDDEN_FILE_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("xcode_pbxproj", re.compile(r"\.pbxproj$", re.IGNORECASE)),
    ("apns_p8_key", re.compile(r"\.p8$", re.IGNORECASE)),
    ("auth_json_secret", re.compile(r"(?:^|/|_)auth\.json$", re.IGNORECASE)),
    ("ssh_private_key", re.compile(r"(?:^|/)(?:id_ed25519|id_rsa|id_ecdsa)(?:\.key)?$")),
    ("pem_private_key", re.compile(r"\.pem$", re.IGNORECASE)),
    ("dotenv_secret", re.compile(r"(?:^|/)\.env(?:\.[^/]+)?$")),
)


@dataclass
class CheckResult:
    check_id: str
    name: str
    passed: bool
    errors: list[str] = field(default_factory=list)
    details: str = ""


def _repo_files(root: Path) -> list[str]:
    """Return sorted relative POSIX file paths in repo (via git ls-files or walk)."""
    if (root / ".git").exists():
        res = subprocess.run(
            ["git", "-C", str(root), "ls-files"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        if res.returncode == 0:
            return sorted(line for line in res.stdout.splitlines() if line)
    files: list[str] = []
    skip_dirs = {".git", ".build", "__pycache__", "node_modules", ".swiftpm"}
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if d not in skip_dirs)
        base = Path(dirpath)
        for name in sorted(filenames):
            rel = (base / name).relative_to(root).as_posix()
            files.append(rel)
        # Include symlinks to directories too so symlink hygiene can inspect them.
        for name in list(dirnames):
            candidate = base / name
            if candidate.is_symlink():
                files.append(candidate.relative_to(root).as_posix())
    return sorted(set(files))


def _github_heading_slugs(markdown_text: str) -> set[str]:
    slugs: set[str] = set()
    counts: dict[str, int] = {}
    in_code = False
    for line in markdown_text.splitlines():
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if in_code:
            continue
        match = re.match(r"^#{1,6}\s+(.*)$", line)
        if not match:
            continue
        heading = match.group(1).strip()
        heading = re.sub(r"\s+#+\s*$", "", heading)
        heading = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", heading)
        heading = re.sub(r"`([^`]+)`", r"\1", heading)
        slug = heading.lower()
        slug = re.sub(r"[^\w\s-]", "", slug)
        slug = re.sub(r"\s+", "-", slug).strip("-")
        seen = counts.get(slug, 0)
        counts[slug] = seen + 1
        slugs.add(slug if seen == 0 else f"{slug}-{seen}")
    return slugs


def _parse_yaml_frontmatter(text: str) -> tuple[dict[str, str] | None, str | None]:
    """Parse leading YAML frontmatter delimited by --- ... --- using stdlib only."""
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return None, "missing opening '---' YAML frontmatter delimiter"
    end_idx = None
    for idx in range(1, len(lines)):
        if lines[idx].strip() == "---":
            end_idx = idx
            break
    if end_idx is None:
        return None, "missing closing '---' YAML frontmatter delimiter"
    fields: dict[str, str] = {}
    current_key: str | None = None
    for raw in lines[1:end_idx]:
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        if raw.startswith((" ", "\t")):
            # Indented nested mapping or multiline scalar continuation.
            if current_key is not None and current_key in fields:
                val = raw.strip()
                if val and not val.endswith(":"):
                    fields[current_key] = (fields[current_key] + " " + val).strip()
            continue
        if ":" not in raw:
            return None, f"malformed YAML frontmatter line: {raw!r}"
        key, _, raw_val = raw.partition(":")
        key = key.strip()
        if not key:
            return None, f"empty YAML key on line: {raw!r}"
        val = raw_val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        if val in (">", "|", ">-", "|-"):
            val = ""
        fields[key] = val
        current_key = key
    return fields, None


# ---------------------------------------------------------------------------
# CHK-01: Guidance byte and line budgets
# ---------------------------------------------------------------------------

def check_guidance_budgets(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    files = _repo_files(root)

    agents = root / "AGENTS.md"
    if not agents.is_file():
        errors.append("AGENTS.md is missing.")
    else:
        raw = agents.read_bytes()
        lines = len(raw.splitlines())
        if len(raw) > AGENTS_MD_MAX_BYTES:
            errors.append(
                f"AGENTS.md is {len(raw)} bytes (budget <= {AGENTS_MD_MAX_BYTES})."
            )
        if lines > AGENTS_MD_MAX_LINES:
            errors.append(
                f"AGENTS.md has {lines} lines (budget <= {AGENTS_MD_MAX_LINES})."
            )

    readme = root / "README.md"
    if readme.is_file():
        size = readme.stat().st_size
        limit = STRICT_README_MAX_BYTES if strict else BASELINE_FILE_BYTE_CEILINGS["README.md"]
        if size > limit:
            errors.append(f"README.md is {size} bytes (budget <= {limit}).")

    for rel in files:
        if not rel.endswith(".md") or rel in EXCLUDED_NON_GUIDANCE_MD:
            continue
        path = root / rel
        if not path.is_file() or path.is_symlink():
            continue
        size = path.stat().st_size
        limit: int | None = None
        if re.fullmatch(r"Host/[^/]+/SKILL\.md", rel):
            limit = (
                DEFAULT_HOST_SKILL_MAX_BYTES
                if strict
                else BASELINE_FILE_BYTE_CEILINGS.get(rel, DEFAULT_HOST_SKILL_MAX_BYTES)
            )
        elif re.fullmatch(r"Host/compat/[^/]+\.md", rel):
            limit = (
                DEFAULT_COMPAT_DOC_MAX_BYTES
                if strict
                else BASELINE_FILE_BYTE_CEILINGS.get(rel, DEFAULT_COMPAT_DOC_MAX_BYTES)
            )
        elif re.fullmatch(r"docs/[^/]+\.md", rel):
            limit = (
                DEFAULT_DOCS_MD_MAX_BYTES
                if strict
                else BASELINE_FILE_BYTE_CEILINGS.get(rel, DEFAULT_DOCS_MD_MAX_BYTES)
            )
        if limit is not None and size > limit:
            errors.append(f"{rel} is {size} bytes (budget <= {limit}).")

    # Check .agents/skills/* bundle total markdown budgets.
    skills_root = root / ".agents" / "skills"
    if skills_root.is_dir():
        for bundle in sorted(skills_root.iterdir()):
            if not bundle.is_dir():
                continue
            total_md = sum(
                p.stat().st_size
                for p in bundle.rglob("*.md")
                if p.is_file() and not p.is_symlink()
            )
            if strict:
                limit = DEFAULT_SKILL_BUNDLE_MAX_BYTES
            else:
                limit = BASELINE_SKILL_BUNDLE_ALLOWLIST.get(
                    bundle.name, DEFAULT_SKILL_BUNDLE_MAX_BYTES
                )
            if total_md > limit:
                errors.append(
                    f".agents/skills/{bundle.name} markdown bundle is {total_md} bytes "
                    f"(budget <= {limit})."
                )

    return CheckResult(
        check_id="CHK-01",
        name="guidance_byte_and_line_budgets",
        passed=not errors,
        errors=errors,
        details="Verified AGENTS.md, README.md, docs/*.md, Host/*/SKILL.md, Host/compat/*.md, and .agents/skills/* budgets.",
    )


# ---------------------------------------------------------------------------
# CHK-02: Markdown links, anchors, backtick paths, connector table, symlinks
# ---------------------------------------------------------------------------

def _extract_remote_kind_all_cases(root: Path) -> list[str] | None:
    profile_path = root / "Sources" / "RiptideCore" / "RemoteProfile.swift"
    if not profile_path.is_file():
        return None
    text = profile_path.read_text(encoding="utf-8", errors="replace")
    all_cases_match = re.search(
        r"public\s+static\s+var\s+allCases:\s*\[RemoteKind\]\s*\{\s*\[([^\]]+)\]\s*\}",
        text,
    )
    if not all_cases_match:
        return None
    raw_cases = [c.strip().lstrip(".") for c in all_cases_match.group(1).split(",") if c.strip()]
    name_map: dict[str, str] = {}
    for m in re.finditer(r'case\s+\.([A-Za-z0-9_]+):\s*"([^"]+)"', text):
        name_map[m.group(1)] = m.group(2)
    return [name_map.get(case_name, case_name) for case_name in raw_cases]


def check_links_paths_and_symlinks(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    resolved_root = root.resolve()
    files = _repo_files(root)
    tracked_set = set(files)
    basenames: dict[str, list[str]] = {}
    for rel in files:
        basenames.setdefault(Path(rel).name, []).append(rel)

    # 1. Symlink hygiene across all tracked/guidance paths.
    for rel in files:
        candidate = root / rel
        if candidate.is_symlink():
            target_str = os.readlink(candidate)
            if Path(rel).name in ("AGENTS.md", "SKILL.md", "CLAUDE.md"):
                errors.append(f"Guidance file {rel} must not be a symlink (-> {target_str}).")
                continue
            try:
                resolved = candidate.resolve(strict=True)
            except OSError:
                errors.append(f"Broken symlink in repository: {rel} -> {target_str}")
                continue
            if not resolved.is_relative_to(resolved_root):
                errors.append(f"Symlink escapes repository root: {rel} -> {target_str}")

    # 2. Markdown relative links, <img src>, anchors, and backtick repo paths.
    slug_cache: dict[Path, set[str]] = {}

    def get_slugs(md_path: Path) -> set[str]:
        if md_path not in slug_cache:
            slug_cache[md_path] = _github_heading_slugs(
                md_path.read_text(encoding="utf-8", errors="replace")
            )
        return slug_cache[md_path]

    guidance_md_files = [
        rel
        for rel in files
        if rel.endswith(".md")
        and rel not in EXCLUDED_NON_GUIDANCE_MD
        and not rel.startswith(".agents/skills/")
    ]

    for rel in guidance_md_files:
        md_path = root / rel
        if not md_path.is_file():
            continue
        text = md_path.read_text(encoding="utf-8", errors="replace")
        without_code = FENCED_BLOCK_RE.sub("", text)

        # Markdown [label](target) and <img src="target">
        targets: list[str] = []
        for match in MD_LINK_RE.finditer(without_code):
            raw_target = match.group(1).strip()
            if raw_target.startswith("<") and raw_target.endswith(">"):
                raw_target = raw_target[1:-1].strip()
            raw_target = raw_target.split()[0] if raw_target else ""
            if raw_target:
                targets.append(raw_target)
        for match in HTML_IMG_SRC_RE.finditer(without_code):
            targets.append(match.group(1).strip())

        for raw_target in targets:
            if raw_target.startswith(("http://", "https://", "mailto:", "tel:", "data:")):
                continue
            path_part, _, anchor = raw_target.partition("#")
            target_path = md_path if not path_part else (md_path.parent / path_part).resolve()
            if not target_path.is_relative_to(resolved_root):
                errors.append(f"{rel}: link escapes repository root: {raw_target}")
                continue
            if not target_path.exists():
                errors.append(f"{rel}: broken relative link/image: {raw_target}")
                continue
            if anchor and target_path.suffix.lower() == ".md":
                if anchor.lower() not in get_slugs(target_path):
                    errors.append(
                        f"{rel}: broken markdown anchor #{anchor} in {target_path.relative_to(resolved_root).as_posix()}"
                    )

        # Backtick repo-relative filenames
        for match in BACKTICK_PATH_RE.finditer(without_code):
            token = match.group(1).strip("'\".,:;()")
            if (
                "*" in token
                or "<" in token
                or ">" in token
                or token.startswith(("/", "~", "$", "http://", "https://", "file://"))
            ):
                continue
            if token in HOST_RUNTIME_FILENAME_ALLOWLIST or Path(token).name in HOST_RUNTIME_FILENAME_ALLOWLIST:
                continue
            if not strict and (rel, token) in BASELINE_LEGACY_BACKTICK_PATHS:
                continue
            exists = (
                token in tracked_set
                or token in basenames
                or (root / token).exists()
                or (md_path.parent / token).exists()
            )
            if not exists:
                errors.append(f"{rel}: dead backtick file reference `{token}`")

    # 3. docs/agent-connectors.md connector table parity with RemoteKind.allCases
    connectors_doc = root / "docs" / "agent-connectors.md"
    expected_connectors = _extract_remote_kind_all_cases(root)
    if connectors_doc.is_file() and expected_connectors is not None:
        doc_text = connectors_doc.read_text(encoding="utf-8", errors="replace")
        table_rows: list[str] = []
        in_connector_table = False
        for line in doc_text.splitlines():
            stripped = line.strip()
            if stripped.startswith("| Riptide option |"):
                in_connector_table = True
                continue
            if in_connector_table:
                if not stripped.startswith("|"):
                    break
                if re.fullmatch(r"\|\s*-+.*", stripped):
                    continue
                first_cell = stripped.split("|")[1].strip()
                if first_cell:
                    table_rows.append(first_cell)
        if table_rows:
            expected_set = set(expected_connectors)
            actual_set = set(table_rows)
            missing_rows = sorted(expected_set - actual_set)
            extra_rows = sorted(actual_set - expected_set)
            if not strict:
                extra_rows = [r for r in extra_rows if r not in BASELINE_LEGACY_CONNECTOR_ROWS]
            if missing_rows:
                errors.append(
                    f"docs/agent-connectors.md missing active RemoteKind.allCases rows: {missing_rows}"
                )
            if extra_rows:
                errors.append(
                    f"docs/agent-connectors.md lists retired/unknown connector rows: {extra_rows}"
                )

    return CheckResult(
        check_id="CHK-02",
        name="markdown_link_anchor_and_backtick_path_integrity",
        passed=not errors,
        errors=errors,
        details="Verified symlink hygiene, markdown links/anchors, backtick file references, and connector table parity.",
    )


# ---------------------------------------------------------------------------
# CHK-03: Skill YAML frontmatter, naming/single-source, and MCP tool parity
# ---------------------------------------------------------------------------

def _extract_python_string_constants(path: Path) -> dict[str, str]:
    tree = ast.parse(path.read_text(encoding="utf-8", errors="replace"), filename=str(path))
    constants: dict[str, str] = {}
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                constants[node.targets[0].id] = node.value.value
    return constants


def _extract_mcp_tools_from_file(path: Path) -> set[str]:
    """Extract MCP tool names from TOOLS / PHOTO_TOOL / tool dicts using AST only."""
    text = path.read_text(encoding="utf-8", errors="replace")
    tree = ast.parse(text, filename=str(path))
    constants = _extract_python_string_constants(path)
    tools: set[str] = set()

    def resolve_str(node: ast.AST) -> str | None:
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return node.value
        if isinstance(node, ast.Name) and node.id in constants:
            return constants[node.id]
        return None

    for node in ast.walk(tree):
        if isinstance(node, ast.Dict):
            keys = [k.value if isinstance(k, ast.Constant) and isinstance(k.value, str) else None for k in node.keys]
            if "name" in keys and "inputSchema" in keys:
                name_node = node.values[keys.index("name")]
                resolved = resolve_str(name_node)
                if resolved:
                    tools.add(resolved)
    return tools


def _extract_string_tuple_constant(path: Path, var_name: str) -> list[str] | None:
    tree = ast.parse(path.read_text(encoding="utf-8", errors="replace"), filename=str(path))
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            if node.targets[0].id == var_name and isinstance(node.value, (ast.Tuple, ast.List)):
                items: list[str] = []
                for elt in node.value.elts:
                    if isinstance(elt, ast.Constant) and isinstance(elt.value, str):
                        items.append(elt.value)
                return items
    return None


def _extract_managed_block_string(path: Path) -> str | None:
    text = path.read_text(encoding="utf-8", errors="replace")
    tree = ast.parse(text, filename=str(path))
    constants = _extract_python_string_constants(path)
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            if node.targets[0].id == "MANAGED_BLOCK":
                if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                    return node.value.value
                if isinstance(node.value, ast.JoinedStr):
                    parts: list[str] = []
                    for v in node.value.values:
                        if isinstance(v, ast.Constant) and isinstance(v.value, str):
                            parts.append(v.value)
                        elif isinstance(v, ast.FormattedValue) and isinstance(v.value, ast.Name):
                            parts.append(constants.get(v.value.id, ""))
                    return "".join(parts)
    return None


def check_skills_and_mcp_tool_parity(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    files = _repo_files(root)

    # 1. Validate every SKILL.md YAML frontmatter, kebab-case name, single-source uniqueness.
    seen_skill_names: dict[str, str] = {}
    for rel in files:
        if Path(rel).name != "SKILL.md":
            continue
        skill_path = root / rel
        if not skill_path.is_file():
            continue
        text = skill_path.read_text(encoding="utf-8", errors="replace")
        fm, err = _parse_yaml_frontmatter(text)
        if err is not None or fm is None:
            errors.append(f"{rel}: invalid YAML frontmatter ({err}).")
            continue
        name = fm.get("name", "").strip()
        desc = fm.get("description", "").strip()
        if not name:
            errors.append(f"{rel}: YAML frontmatter missing non-empty `name`.")
        elif not KEBAB_CASE_RE.fullmatch(name):
            errors.append(f"{rel}: skill `name` {name!r} must be kebab-case.")
        else:
            if name in seen_skill_names:
                errors.append(
                    f"Duplicate skill name {name!r} in {rel} and {seen_skill_names[name]}."
                )
            seen_skill_names[name] = rel
        if not desc:
            errors.append(f"{rel}: YAML frontmatter missing non-empty `description`.")

    # 2. Extract MCP server tool catalogs.
    pairing_mcp = root / "Host" / "agent_pairing_mcp.py"
    browser_mcp = root / "Host" / "hermes_browser_mcp.py"
    ui_mcp = root / "Host" / "riptide_ui_mcp.py"
    profile_mcp = root / "Host" / "agent_profile.py"
    updater = root / "Host" / "update_ssh_release.py"

    pairing_tools = _extract_mcp_tools_from_file(pairing_mcp) if pairing_mcp.is_file() else set()
    browser_tools = _extract_mcp_tools_from_file(browser_mcp) if browser_mcp.is_file() else set()
    ui_tools = _extract_mcp_tools_from_file(ui_mcp) if ui_mcp.is_file() else set()
    profile_tools = _extract_mcp_tools_from_file(profile_mcp) if profile_mcp.is_file() else set()

    # 3. Host/hermes-pairing/SKILL.md tool parity
    pairing_skill = root / "Host" / "hermes-pairing" / "SKILL.md"
    if pairing_skill.is_file() and pairing_tools:
        text = pairing_skill.read_text(encoding="utf-8", errors="replace")
        for tool in sorted(pairing_tools):
            if f"`{tool}`" not in text:
                errors.append(
                    f"Host/hermes-pairing/SKILL.md does not mention agent_pairing_mcp tool `{tool}`."
                )
        for token in re.findall(r"`([a-z][a-z0-9_]+)`", text):
            if "_" in token and token not in pairing_tools:
                errors.append(
                    f"Host/hermes-pairing/SKILL.md references unknown tool `{token}` (known: {sorted(pairing_tools)})."
                )

    # 4. Host/hermes-browser-handoff/SKILL.md tool parity
    browser_skill = root / "Host" / "hermes-browser-handoff" / "SKILL.md"
    if browser_skill.is_file() and browser_tools:
        text = browser_skill.read_text(encoding="utf-8", errors="replace")
        allowed_skill_tools = browser_tools | ui_tools | EXTERNAL_SIGNET_TOOLS
        # Match tool call invocations like `tool_name(...)` in backticks.
        called_tools = set(re.findall(r"`([a-z][a-z0-9_]+)\(", text))
        for tool in sorted(called_tools):
            if tool not in allowed_skill_tools:
                errors.append(
                    f"Host/hermes-browser-handoff/SKILL.md calls unknown tool `{tool}(...)`."
                )
        for required_cua in ("cua_observe", "cua_browser", "cua_desktop"):
            if required_cua not in browser_tools:
                errors.append(f"Host/hermes_browser_mcp.py missing required CUA tool `{required_cua}`.")
            if required_cua not in text:
                errors.append(f"Host/hermes-browser-handoff/SKILL.md missing CUA tool `{required_cua}`.")

    # 5. Host/deploy/sync-profile-ui-cards-guidance.py <-> Host/riptide_ui_mcp.py parity
    sync_ui = root / "Host" / "deploy" / "sync-profile-ui-cards-guidance.py"
    if sync_ui.is_file() and ui_tools:
        block = _extract_managed_block_string(sync_ui) or ""
        referenced = {t for t in re.findall(r"`(present_[a-z0-9_]+)`", block)}
        if referenced != ui_tools:
            missing = sorted(ui_tools - referenced)
            extra = sorted(referenced - ui_tools)
            errors.append(
                f"Host/deploy/sync-profile-ui-cards-guidance.py tool drift vs Host/riptide_ui_mcp.py: "
                f"missing={missing}, extra={extra}"
            )

    # 6. Host/deploy/sync-profile-activity-title-guidance.py <-> Host/agent_profile.py parity
    sync_title = root / "Host" / "deploy" / "sync-profile-activity-title-guidance.py"
    if sync_title.is_file() and profile_tools:
        block = _extract_managed_block_string(sync_title) or ""
        referenced = {t for t in re.findall(r"`(set_[a-z0-9_]+)`", block)}
        if not referenced:
            errors.append("Host/deploy/sync-profile-activity-title-guidance.py references no set_* tool.")
        unknown = sorted(referenced - profile_tools)
        if unknown:
            errors.append(
                f"Host/deploy/sync-profile-activity-title-guidance.py references unknown profile tool(s): {unknown}"
            )

    # 7. Host/update_ssh_release.py PAYLOAD/RESOURCES existence + verify() tool checks
    if updater.is_file():
        host_dir = root / "Host"
        for list_name in ("PAYLOAD", "RESOURCES"):
            entries = _extract_string_tuple_constant(updater, list_name)
            if entries is not None:
                for entry in entries:
                    if not (host_dir / entry).is_file():
                        errors.append(
                            f"Host/update_ssh_release.py {list_name} entry missing on disk: Host/{entry}"
                        )
        updater_text = updater.read_text(encoding="utf-8", errors="replace")
        for tool in sorted(ui_tools):
            if f'"{tool}"' not in updater_text:
                errors.append(
                    f"Host/update_ssh_release.py verify() does not check riptide_ui_mcp tool `{tool}`."
                )
        for cua_tool in ("cua_observe", "cua_browser", "cua_desktop"):
            if f'"{cua_tool}"' not in updater_text:
                errors.append(
                    f"Host/update_ssh_release.py verify() does not check browser MCP tool `{cua_tool}`."
                )

    return CheckResult(
        check_id="CHK-03",
        name="skill_yaml_frontmatter_and_tool_parity",
        passed=not errors,
        errors=errors,
        details="Verified SKILL.md YAML frontmatter, single-source skill names, MCP tool parity, and update_ssh_release payload.",
    )


# ---------------------------------------------------------------------------
# CHK-04: UITest symbol references and CLI flags in docs
# ---------------------------------------------------------------------------

def _extract_argparse_flags(script_path: Path) -> set[str]:
    tree = ast.parse(script_path.read_text(encoding="utf-8", errors="replace"), filename=str(script_path))
    flags: set[str] = set()
    for node in ast.walk(tree):
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr == "add_argument"
        ):
            for arg in node.args:
                if isinstance(arg, ast.Constant) and isinstance(arg.value, str) and arg.value.startswith("--"):
                    flags.add(arg.value)
    return flags


def check_uitest_and_cli_flag_integrity(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    files = _repo_files(root)

    # 1. Verify <Suite>UITests.test<Method> in docs/*.md
    for rel in files:
        if not re.fullmatch(r"docs/[^/]+\.md", rel):
            continue
        doc_path = root / rel
        if not doc_path.is_file():
            continue
        text = doc_path.read_text(encoding="utf-8", errors="replace")
        for match in UITEST_REF_RE.finditer(text):
            suite, method = match.groups()
            token = f"{suite}.{method}"
            if not strict and (rel, token) in BASELINE_LEGACY_UITEST_REFS:
                continue
            uitest_file = root / "UITests" / f"{suite}.swift"
            if not uitest_file.is_file():
                errors.append(f"{rel}: references missing UITest suite UITests/{suite}.swift ({token})")
                continue
            suite_text = uitest_file.read_text(encoding="utf-8", errors="replace")
            if f"func {method}(" not in suite_text:
                errors.append(f"{rel}: references missing UITest method `{token}` in UITests/{suite}.swift")

    # 2. Verify Host/**/*.py --flag CLI invocations in guidance docs
    flag_cache: dict[str, set[str]] = {}
    guidance_md = [
        rel
        for rel in files
        if rel.endswith(".md")
        and rel not in EXCLUDED_NON_GUIDANCE_MD
        and not rel.startswith(".agents/skills/")
    ]
    for rel in guidance_md:
        md_path = root / rel
        if not md_path.is_file():
            continue
        text = md_path.read_text(encoding="utf-8", errors="replace")
        for match in CLI_INVOCATION_RE.finditer(text):
            script_rel = match.group(1)
            rest = match.group(2).split(" -- ")[0]
            flags = CLI_FLAG_RE.findall(rest)
            if not flags:
                continue
            script_path = root / script_rel
            if not script_path.is_file():
                errors.append(f"{rel}: CLI command references missing script `{script_rel}`")
                continue
            if script_rel not in flag_cache:
                flag_cache[script_rel] = _extract_argparse_flags(script_path)
            defined = flag_cache[script_rel]
            for flag in flags:
                if flag not in defined:
                    errors.append(
                        f"{rel}: CLI flag `{flag}` is not registered in `{script_rel}` "
                        f"(registered: {sorted(defined)})"
                    )

    return CheckResult(
        check_id="CHK-04",
        name="uitest_symbol_and_cli_flag_doc_integrity",
        passed=not errors,
        errors=errors,
        details="Verified UITest symbol references and Host Python CLI flags documented in markdown.",
    )


# ---------------------------------------------------------------------------
# CHK-05: Hermes compat patches and pinned SHA consistency
# ---------------------------------------------------------------------------

def check_hermes_compat_and_sha_consistency(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    stage_exec = root / "Host" / "deploy" / "stage-hermes-execution-runtime.py"
    stage_voice = root / "Host" / "deploy" / "stage-hermes-voice.py"

    pinned_shas: dict[str, str] = {}
    if stage_exec.is_file():
        consts = _extract_python_string_constants(stage_exec)
        if "PIN" in consts and SHA40_RE.fullmatch(consts["PIN"]):
            pinned_shas["Host/deploy/stage-hermes-execution-runtime.py"] = consts["PIN"]
        else:
            errors.append("Host/deploy/stage-hermes-execution-runtime.py missing 40-char PIN constant.")
    if stage_voice.is_file():
        consts = _extract_python_string_constants(stage_voice)
        if "HERMES_REVISION" in consts and SHA40_RE.fullmatch(consts["HERMES_REVISION"]):
            pinned_shas["Host/deploy/stage-hermes-voice.py"] = consts["HERMES_REVISION"]
        else:
            errors.append("Host/deploy/stage-hermes-voice.py missing 40-char HERMES_REVISION constant.")

    unique_pins = sorted(set(pinned_shas.values()))
    if len(unique_pins) > 1:
        errors.append(f"Pinned Hermes SHAs disagree across deploy scripts: {pinned_shas}")

    active_pin = unique_pins[0] if len(unique_pins) == 1 else None

    # Check Hermes SHA references in docs (ignoring URLs and non-Hermes lines like OpenClaw).
    if active_pin is not None:
        hermes_docs = ["README.md", "Host/compat/acp-steering.md"]
        compat_dir = root / "Host" / "compat"
        if compat_dir.is_dir():
            for p in sorted(compat_dir.glob("hermes-*.md")):
                hermes_docs.append(p.relative_to(root).as_posix())
        for rel in sorted(set(hermes_docs)):
            doc_path = root / rel
            if not doc_path.is_file():
                continue
            for lineno, line in enumerate(
                doc_path.read_text(encoding="utf-8", errors="replace").splitlines(), start=1
            ):
                stripped_urls = URL_RE.sub("", line)
                if "openclaw" in stripped_urls.lower() and "hermes" not in stripped_urls.lower():
                    continue
                for sha in SHA40_RE.findall(stripped_urls):
                    if sha == active_pin:
                        continue
                    if not strict and (rel, sha) in BASELINE_LEGACY_HERMES_SHAS:
                        continue
                    errors.append(
                        f"{rel}:{lineno}: Hermes revision SHA `{sha}` drifts from active deploy pin `{active_pin}`."
                    )

    # Verify every compat patch referenced in stage-hermes-execution-runtime.py exists,
    # and every Host/compat/hermes-*.patch on disk is referenced by Host/deploy/ or explicitly retired.
    compat_dir = root / "Host" / "compat"
    deploy_dir = root / "Host" / "deploy"
    if compat_dir.is_dir() and deploy_dir.is_dir():
        deploy_text = "\n".join(
            p.read_text(encoding="utf-8", errors="replace")
            for p in sorted(deploy_dir.iterdir())
            if p.is_file()
        )
        if stage_exec.is_file():
            exec_text = stage_exec.read_text(encoding="utf-8", errors="replace")
            for patch_name in sorted(set(re.findall(r'"(hermes-[A-Za-z0-9_.-]+\.patch)"', exec_text))):
                if not (compat_dir / patch_name).is_file():
                    errors.append(
                        f"Host/deploy/stage-hermes-execution-runtime.py references missing patch Host/compat/{patch_name}"
                    )
        for patch_path in sorted(compat_dir.glob("hermes-*.patch")):
            name = patch_path.name
            if name in deploy_text:
                continue
            if not strict and name in LEGACY_UNREFERENCED_HERMES_PATCHES:
                continue
            errors.append(
                f"Host/compat/{name} is not referenced by any script in Host/deploy/."
            )

    return CheckResult(
        check_id="CHK-05",
        name="hermes_compat_patch_and_pinned_sha_consistency",
        passed=not errors,
        errors=errors,
        details="Verified pinned Hermes SHAs across deploy scripts/docs and compat patch ledger.",
    )


# ---------------------------------------------------------------------------
# CHK-06: Cross-language Swift <-> Python structured contract parity
# ---------------------------------------------------------------------------

def _extract_swift_int(text: str, pattern: str) -> int | None:
    match = re.search(pattern, text, re.DOTALL)
    if not match:
        return None
    expr = match.group(1).replace("_", "").strip()
    if re.fullmatch(r"\d+(?:\s*\*\s*\d+)*", expr):
        value = 1
        for factor in expr.split("*"):
            value *= int(factor.strip())
        return value
    return None


def _extract_swift_enum_cases(text: str, enum_name: str) -> list[str]:
    match = re.search(
        rf"public\s+enum\s+{re.escape(enum_name)}\b[^{{]*\{{",
        text,
    )
    if not match:
        return []
    # Walk balanced braces so nested enums (like SessionConfigOption.Category) stop at their own closing brace.
    depth = 1
    idx = match.end()
    while idx < len(text) and depth > 0:
        ch = text[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        idx += 1
    body = text[match.end():idx - 1]
    cases: list[str] = []
    for line in body.splitlines():
        stripped = line.strip()
        if not stripped.startswith("case "):
            continue
        if ":" in stripped:
            # Skip switch cases inside computed properties.
            continue
        rest = stripped[5:]
        for item in rest.split(","):
            item = item.strip()
            if not item:
                continue
            raw_match = re.search(r'=\s*"([^"]+)"', item)
            if raw_match:
                cases.append(raw_match.group(1))
            else:
                ident = item.split()[0].split("(")[0].strip()
                if ident:
                    cases.append(ident)
    return cases


def _eval_python_constant(path: Path, name: str):
    tree = ast.parse(path.read_text(encoding="utf-8", errors="replace"), filename=str(path))
    env: dict[str, object] = {}

    def _eval_node(node: ast.AST):
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.Name) and node.id in env:
            return env[node.id]
        if isinstance(node, (ast.Tuple, ast.List, ast.Set)):
            seq = [_eval_node(e) for e in node.elts]
            if isinstance(node, ast.Tuple):
                return tuple(seq)
            if isinstance(node, ast.Set):
                return set(seq)
            return seq
        if isinstance(node, ast.Dict):
            return {_eval_node(k): _eval_node(v) for k, v in zip(node.keys, node.values)}
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Mult):
            return _eval_node(node.left) * _eval_node(node.right)
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Name)
            and node.func.id == "frozenset"
            and len(node.args) == 1
        ):
            return frozenset(_eval_node(node.args[0]))
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and isinstance(node.func.value, ast.Name)
            and node.func.value.id == "re"
            and node.func.attr == "compile"
            and node.args
        ):
            return _eval_node(node.args[0])
        raise ValueError("unsupported")

    for stmt in tree.body:
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            target = stmt.targets[0].id
            try:
                env[target] = _eval_node(stmt.value)
            except ValueError:
                continue
    return env.get(name)


def check_swift_python_contract_parity(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    swift_dir = root / "Sources" / "RiptideCore"
    host_dir = root / "Host"

    def expect_eq(label: str, swift_val, py_val):
        if swift_val != py_val:
            errors.append(f"{label} mismatch: Swift={swift_val!r} != Python={py_val!r}")

    ui_py = host_dir / "riptide_ui_mcp.py"
    demo_media_py = host_dir / "riptide_demo_media.py"
    profile_py = host_dir / "agent_profile.py"
    ssh_acp_py = host_dir / "ssh_acp.py"

    # 1. ActionCard.swift <-> Host/riptide_ui_mcp.py
    action_swift_path = swift_dir / "ActionCard.swift"
    if action_swift_path.is_file() and ui_py.is_file():
        s = action_swift_path.read_text(encoding="utf-8", errors="replace")
        expect_eq("ActionCardKind", _extract_swift_enum_cases(s, "ActionCardKind"), list(_eval_python_constant(ui_py, "KINDS") or ()))
        expect_eq("ActionCardButtonStyle", _extract_swift_enum_cases(s, "ActionCardButtonStyle"), list(_eval_python_constant(ui_py, "ACTION_STYLES") or ()))
        expect_eq("ActionCard.maxMetadataItems", _extract_swift_int(s, r"maxMetadataItems\s*=\s*([\d_]+)"), _eval_python_constant(ui_py, "MAX_META_ITEMS"))
        expect_eq("ActionCard.maxMediaItems", _extract_swift_int(s, r"maxMediaItems\s*=\s*([\d_]+)"), _eval_python_constant(ui_py, "MAX_MEDIA_ITEMS"))
        expect_eq("ActionCard.maxActions", _extract_swift_int(s, r"maxActions\s*=\s*([\d_]+)"), _eval_python_constant(ui_py, "MAX_ACTIONS"))
        expect_eq("ActionCard.titleMaxLength", _extract_swift_int(s, r"cleanSingleLine\(rawTitle,\s*maxLength:\s*(\d+)\)"), _eval_python_constant(ui_py, "MAX_TITLE_LEN"))
        expect_eq("ActionCard.subtitleMaxLength", _extract_swift_int(s, r'let\s+subtitle\s*=\s*\(root\["subtitle"\][^\n]*?maxLength:\s*(\d+)'), _eval_python_constant(ui_py, "MAX_SUBTITLE_LEN"))
        expect_eq("ActionCard.badgeMaxLength", _extract_swift_int(s, r'let\s+badge\s*=\s*\(root\["badge"\][^\n]*?maxLength:\s*(\d+)'), _eval_python_constant(ui_py, "MAX_BADGE_LEN"))
        expect_eq("ActionCard.bodyMaxLength", _extract_swift_int(s, r'let\s+body\s*=\s*\(root\["body"\][^\n]*?maxLength:\s*(\d+)'), _eval_python_constant(ui_py, "MAX_BODY_LEN"))

        # Card/Action ID regex parity
        swift_card_re = re.search(r"func\s+isValidCardID\b.*?wholeMatch\(of:\s*/([^/]+)/\)", s, re.DOTALL)
        py_card_re = _eval_python_constant(ui_py, "CARD_ID_RE")
        if swift_card_re and isinstance(py_card_re, str):
            expect_eq("ActionCard.cardIDRegex", f"^{swift_card_re.group(1)}$", py_card_re)
        swift_action_re = re.search(r"func\s+isValidActionID\b.*?wholeMatch\(of:\s*/([^/]+)/\)", s, re.DOTALL)
        py_action_re = _eval_python_constant(ui_py, "ACTION_ID_RE")
        if swift_action_re and isinstance(py_action_re, str):
            expect_eq("ActionCard.actionIDRegex", f"^{swift_action_re.group(1)}$", py_action_re)

        # Default action IDs per kind
        py_defaults = _eval_python_constant(ui_py, "DEFAULT_ACTIONS") or {}
        if isinstance(py_defaults, dict):
            defaults_block_m = re.search(r"var\s+defaultActions:\s*\[ActionCardAction\]\s*\{(.*?)\n\s*\}", s, re.DOTALL)
            if defaults_block_m:
                block = defaults_block_m.group(1)
                swift_defaults: dict[str, list[tuple[str, str, str]]] = {}
                current_kinds: list[str] = []
                for line in block.splitlines():
                    cm = re.match(r"\s*case\s+([^:]+):", line)
                    if cm:
                        current_kinds = [k.strip().lstrip(".") for k in cm.group(1).split(",")]
                        for k in current_kinds:
                            swift_defaults.setdefault(k, [])
                        continue
                    am = re.search(r'ActionCardAction\(id:\s*"([^"]+)",\s*label:\s*"([^"]+)",\s*style:\s*\.([a-z]+)', line)
                    if am and current_kinds:
                        for k in current_kinds:
                            swift_defaults[k].append((am.group(1), am.group(2), am.group(3)))
                for kind, actions in py_defaults.items():
                    py_tuples = [(a["id"], a["label"], a["style"]) for a in actions]
                    expect_eq(f"ActionCard.defaultActions[{kind}]", swift_defaults.get(kind), py_tuples)

    # 2. ShoppingCards.swift <-> Host/riptide_ui_mcp.py
    shopping_swift_path = swift_dir / "ShoppingCards.swift"
    if shopping_swift_path.is_file() and ui_py.is_file():
        s = shopping_swift_path.read_text(encoding="utf-8", errors="replace")
        expect_eq("Shopping.maxItems", _extract_swift_int(s, r"rawItems\.prefix\((\d+)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_ITEMS"))
        expect_eq("Shopping.shelfTitleMax", _extract_swift_int(s, r"shelfTitle\.map\s*\{\s*String\(\$0\.prefix\((\d+)\)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_TITLE_LEN"))
        expect_eq("Shopping.itemTitleMax", _extract_swift_int(s, r"title:\s*String\(title\.prefix\((\d+)\)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_ITEM_TITLE_LEN"))
        expect_eq("Shopping.priceMax", _extract_swift_int(s, r"price:\s*String\(price\.prefix\((\d+)\)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_PRICE_LEN"))
        expect_eq("Shopping.merchantMax", _extract_swift_int(s, r"merchant:\s*String\(merchant\.prefix\((\d+)\)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_MERCHANT_LEN"))
        expect_eq("Shopping.summaryMax", _extract_swift_int(s, r"summary:\s*String\(summary\.prefix\((\d+)\)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_SUMMARY_LEN"))
        expect_eq("Shopping.badgeMax", _extract_swift_int(s, r"raw\.badge\?.*?prefix\((\d+)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_BADGE_LEN"))
        expect_eq("Shopping.variantMax", _extract_swift_int(s, r"raw\.variant\?.*?prefix\((\d+)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_VARIANT_LEN"))
        expect_eq("Shopping.ratingMax", _extract_swift_int(s, r"raw\.rating\?.*?prefix\((\d+)\)"), _eval_python_constant(ui_py, "MAX_SHOPPING_RATING_LEN"))

    # 3. DemoArtifact.swift <-> Host/riptide_ui_mcp.py & Host/riptide_demo_media.py
    demo_swift_path = swift_dir / "DemoArtifact.swift"
    if demo_swift_path.is_file() and ui_py.is_file() and demo_media_py.is_file():
        s = demo_swift_path.read_text(encoding="utf-8", errors="replace")
        ui_text = ui_py.read_text(encoding="utf-8", errors="replace")
        expect_eq("DemoItemKind", _extract_swift_enum_cases(s, "DemoItemKind"), list(_eval_python_constant(ui_py, "DEMO_ITEM_KINDS") or ()))
        expect_eq("DemoArtifact.maxItems", _extract_swift_int(s, r"maxItems\s*=\s*([\d_]+)"), _eval_python_constant(ui_py, "MAX_DEMO_ITEMS"))
        expect_eq("DemoArtifact.maxAssetByteLimit", _extract_swift_int(s, r"maxAssetByteLimit\s*=\s*([\d_\s*]+)"), _eval_python_constant(demo_media_py, "MAX_VIDEO_BYTES"))
        expect_eq("DemoArtifact.mediaChunkSize", _extract_swift_int(s, r"mediaChunkSize\s*=\s*([\d_\s*]+)"), _eval_python_constant(demo_media_py, "MEDIA_CHUNK_SIZE"))
        swift_h = re.search(r"\((\d+)\.\.\.(\d+)\)\.contains\(value\)", s)
        py_h = re.search(r"\((\d+)\s*<=\s*height\s*<=\s*(\d+)\)", ui_text)
        expect_eq(
            "DemoArtifact.heightRange",
            (int(swift_h.group(1)), int(swift_h.group(2))) if swift_h else None,
            (int(py_h.group(1)), int(py_h.group(2))) if py_h else None,
        )
        swift_r = re.search(r"\((0\.\d+)\.\.\.(\d+\.\d+)\)\.contains\(value\)", s)
        py_r = re.search(r"\((0\.\d+)\s*<=\s*ratio\s*<=\s*(\d+\.\d+)\)", ui_text)
        expect_eq(
            "DemoArtifact.aspectRatioRange",
            (float(swift_r.group(1)), float(swift_r.group(2))) if swift_r else None,
            (float(py_r.group(1)), float(py_r.group(2))) if py_r else None,
        )

    # 4. SignetCronMandates.swift <-> Host/riptide_ui_mcp.py
    mandate_swift_path = swift_dir / "SignetCronMandates.swift"
    if mandate_swift_path.is_file() and ui_py.is_file():
        s = mandate_swift_path.read_text(encoding="utf-8", errors="replace")
        ui_text = ui_py.read_text(encoding="utf-8", errors="replace")
        expect_eq("CronMandate.maxTools", _extract_swift_int(s, r"cleanTools\.count\s*<=\s*(\d+)"), _eval_python_constant(ui_py, "MAX_CRON_MANDATE_TOOLS"))
        expect_eq("CronMandate.maxToolLen", _extract_swift_int(s, r"trimmed\.count\s*<=\s*(\d+)"), _eval_python_constant(ui_py, "MAX_CRON_MANDATE_TOOL_LEN"))
        expect_eq("CronMandate.maxInstructionLen", _extract_swift_int(s, r"rawInstruction\.count\s*<=\s*(\d+)"), _eval_python_constant(ui_py, "MAX_CRON_MANDATE_INSTRUCTION_LEN"))
        swift_mw = re.search(r"\((\d+)\.\.\.(\d+)\)\.contains\(maxWrites\)", s)
        py_mw = re.search(r"raw_max\s*<\s*(\d+)\s+or\s+raw_max\s*>\s*(\d+)", ui_text)
        expect_eq(
            "CronMandate.maxWritesRange",
            (int(swift_mw.group(1)), int(swift_mw.group(2))) if swift_mw else None,
            (int(py_mw.group(1)), int(py_mw.group(2))) if py_mw else None,
        )
        # Verify wildcard rejection parity
        for pattern in ("*", "*:*", "*/*", "*/*:*", "*/", "*:"):
            in_swift = f'"{pattern}"' in s
            in_py = f'"{pattern}"' in ui_text
            if not (in_swift and in_py):
                errors.append(
                    f"CronMandate wildcard pattern {pattern!r} parity failure: swift={in_swift}, python={in_py}"
                )

    # 5. RemotePairingFields.swift & SenderAttribution.swift <-> Host/agent_profile.py & Host/ssh_acp.py
    pairing_fields_path = swift_dir / "RemotePairingFields.swift"
    if pairing_fields_path.is_file() and profile_py.is_file():
        s = pairing_fields_path.read_text(encoding="utf-8", errors="replace")
        p_text = profile_py.read_text(encoding="utf-8", errors="replace")
        swift_dn = _extract_swift_int(s, r"validDisplayName.*?1\.\.\.(\d+)")
        py_dn_m = re.search(r"def display_name.*?0\s*<\s*len\(name\)\s*<=\s*(\d+)", p_text, re.DOTALL)
        expect_eq("AgentProfile.displayNameMax", swift_dn, int(py_dn_m.group(1)) if py_dn_m else None)
        swift_at = _extract_swift_int(s, r"validActivityTitle.*?1\.\.\.(\d+)")
        expect_eq("AgentProfile.activityTitleMax", swift_at, _eval_python_constant(profile_py, "ACTIVITY_TITLE_LIMIT"))

    sender_swift_path = swift_dir / "SenderAttribution.swift"
    if sender_swift_path.is_file() and ssh_acp_py.is_file():
        s = sender_swift_path.read_text(encoding="utf-8", errors="replace")
        swift_key = re.search(r'wireMetadataKey\s*=\s*"([^"]+)"', s)
        swift_prefix = re.search(r'prefix\s*=\s*"([^"]+)"', s)
        swift_max = _extract_swift_int(s, r"maxNameLength\s*=\s*(\d+)")
        expect_eq("SenderAttribution.wireMetadataKey", swift_key.group(1) if swift_key else None, _eval_python_constant(ssh_acp_py, "SENDER_METADATA_KEY"))
        expect_eq("SenderAttribution.prefix", swift_prefix.group(1) if swift_prefix else None, _eval_python_constant(ssh_acp_py, "SENDER_PREFIX"))
        expect_eq("SenderAttribution.maxNameLength", swift_max, _eval_python_constant(ssh_acp_py, "SENDER_MAX_LENGTH"))

    # 6. SessionControls.swift & ACPClient.swift <-> Host/ssh_acp.py
    session_controls_path = swift_dir / "SessionControls.swift"
    acp_client_path = swift_dir / "ACPClient.swift"
    if session_controls_path.is_file() and ssh_acp_py.is_file():
        s = session_controls_path.read_text(encoding="utf-8", errors="replace")
        ssh_text = ssh_acp_py.read_text(encoding="utf-8", errors="replace")
        swift_cats = set(_extract_swift_enum_cases(s, "Category"))
        py_cats = set(_eval_python_constant(ssh_acp_py, "CHAT_SETTING_CATEGORIES") or set())
        other_m = re.search(r'category\s*==\s*"other"\s+and\s+option_id\s+in\s+\{([^}]+)\}', ssh_text)
        if other_m:
            py_cats.update(re.findall(r'"([^"]+)"', other_m.group(1)))
        expect_eq("ACP.configOptionCategories", sorted(swift_cats), sorted(py_cats))

    if acp_client_path.is_file() and ssh_acp_py.is_file():
        swift_core_text = acp_client_path.read_text(encoding="utf-8", errors="replace")
        if sender_swift_path.is_file():
            swift_core_text += "\n" + sender_swift_path.read_text(encoding="utf-8", errors="replace")
        ssh_text = ssh_acp_py.read_text(encoding="utf-8", errors="replace")
        # Extract riptide.app/* capability keys advertised in advertise_host_capabilities
        adv_m = re.search(r"def advertise_host_capabilities\(.*?\n\s*return True", ssh_text, re.DOTALL)
        if adv_m:
            adv_keys = set(re.findall(r'"(riptide\.app/[a-z0-9-]+)"', adv_m.group(0)))
            if "SENDER_METADATA_KEY" in adv_m.group(0):
                sk = _eval_python_constant(ssh_acp_py, "SENDER_METADATA_KEY")
                if isinstance(sk, str):
                    adv_keys.add(sk)
            missing_in_swift = sorted(k for k in adv_keys if f'"{k}"' not in swift_core_text)
            if missing_in_swift:
                errors.append(
                    f"Host/ssh_acp.py advertises riptide.app/* capabilities missing in Sources/RiptideCore/: {missing_in_swift}"
                )

    return CheckResult(
        check_id="CHK-06",
        name="swift_python_structured_contract_parity",
        passed=not errors,
        errors=errors,
        details="Verified 1:1 Swift <-> Python schema/constant/capability parity across ActionCard, ShoppingCards, DemoArtifact, SignetCronMandates, AgentProfile, SenderAttribution, SessionControls, and ACPClient.",
    )


# ---------------------------------------------------------------------------
# CHK-07: Shared ChatComposer and unconditional context ring invariant
# ---------------------------------------------------------------------------

def check_chat_composer_and_context_ring(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    app_dir = root / "App"
    composer_path = app_dir / "ChatComposer.swift"

    if not composer_path.is_file():
        errors.append("App/ChatComposer.swift is missing.")
    else:
        text = composer_path.read_text(encoding="utf-8", errors="replace")
        if 'accessibilityIdentifier("context-usage")' not in text:
            errors.append('App/ChatComposer.swift missing accessibilityIdentifier("context-usage").')
        if 'accessibilityIdentifier("context-unavailable")' not in text:
            errors.append('App/ChatComposer.swift missing accessibilityIdentifier("context-unavailable").')

        # Verify `contextButton` is placed unconditionally inside the MessageComposer options closure.
        mc_idx = text.find("MessageComposer(")
        if mc_idx == -1:
            errors.append("App/ChatComposer.swift no longer renders MessageComposer.")
        else:
            after_mc = text[mc_idx:]
            actions_idx = after_mc.find("} actions:")
            options_region = after_mc[:actions_idx] if actions_idx != -1 else after_mc[:2500]
            # Find the trailing closure opening `{` right before options.
            cb_match = re.search(r"\)\s*\{\s*\n(.*)", options_region, re.DOTALL)
            if not cb_match:
                errors.append("App/ChatComposer.swift missing MessageComposer options closure.")
            else:
                options_lines = cb_match.group(1).splitlines()
                found_unconditional = False
                brace_depth = 0
                for line in options_lines:
                    stripped = line.strip()
                    if stripped.startswith("//"):
                        continue
                    if brace_depth == 0 and stripped == "contextButton":
                        found_unconditional = True
                        break
                    # Track if/switch conditional blocks wrapping options
                    brace_depth += line.count("{") - line.count("}")
                    if brace_depth < 0:
                        break
                if not found_unconditional:
                    errors.append(
                        "App/ChatComposer.swift must render `contextButton` unconditionally at the top level of the MessageComposer options closure."
                    )

    # Verify every chat screen uses ChatComposer(...)
    for screen_name in ("ChatScreen.swift", "CodexChatsScreen.swift", "CodexLiveScreen.swift"):
        screen_path = app_dir / screen_name
        if not screen_path.is_file():
            errors.append(f"Expected chat screen App/{screen_name} is missing.")
            continue
        if "ChatComposer(" not in screen_path.read_text(encoding="utf-8", errors="replace"):
            errors.append(f"App/{screen_name} must instantiate the shared `ChatComposer(...)`.")

    # Verify no other App screen bypasses ChatComposer by instantiating MessageComposer directly.
    if app_dir.is_dir():
        allowed_mc_files = {"ChatComposer.swift", "ComposerDictation.swift"}
        for swift_file in sorted(app_dir.rglob("*.swift")):
            if swift_file.name in allowed_mc_files:
                continue
            content = swift_file.read_text(encoding="utf-8", errors="replace")
            if "MessageComposer(" in content:
                rel = swift_file.relative_to(root).as_posix()
                errors.append(
                    f"{rel} directly instantiates `MessageComposer(` instead of shared `ChatComposer(`."
                )

    return CheckResult(
        check_id="CHK-07",
        name="chat_composer_and_context_ring_invariant",
        passed=not errors,
        errors=errors,
        details="Verified shared ChatComposer usage across chat screens and unconditional context window ring.",
    )


# ---------------------------------------------------------------------------
# CHK-08: No production chat-phrase intent routing
# ---------------------------------------------------------------------------

def check_no_production_phrase_intent_routing(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    scan_paths: list[Path] = []

    for sub in ("App", "Sources/RiptideCore"):
        base = root / sub
        if base.is_dir():
            for p in sorted(base.rglob("*.swift")):
                if "Fixture" in p.name:
                    continue
                scan_paths.append(p)

    host_dir = root / "Host"
    if host_dir.is_dir():
        for p in sorted(host_dir.glob("*.py")):
            if p.name.startswith("test_") or re.fullmatch(r"ux_.*_fixture\.py", p.name):
                continue
            scan_paths.append(p)

    for path in scan_paths:
        rel = path.relative_to(root).as_posix()
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        for lineno, line in enumerate(lines, start=1):
            stripped = line.strip()
            if stripped.startswith(("//", "#", "/*", "*")):
                continue
            if any(prefix in line for prefix in ALLOWED_STRUCTURED_PREFIXES):
                continue
            for pat_name, regex in PROHIBITED_PHRASE_ROUTING_PATTERNS:
                if regex.search(line):
                    errors.append(
                        f"{rel}:{lineno}: potential raw chat-phrase intent routing ({pat_name}): {stripped[:120]}"
                    )

    return CheckResult(
        check_id="CHK-08",
        name="no_production_chat_phrase_intent_routing",
        passed=not errors,
        errors=errors,
        details="Scanned production Swift and Python files for raw chat-phrase workflow triggers.",
    )


# ---------------------------------------------------------------------------
# CHK-09: CI stdlib unittest completeness and secret/forbidden file hygiene
# ---------------------------------------------------------------------------

_STDLIB_PROBE_SCRIPT = r"""
import ast, importlib, json, sys
from pathlib import Path

host = Path('.')
stdlib = sys.stdlib_module_names
host_mods = {p.stem for p in host.glob('*.py')}

importable = {}
for p in sorted(host.glob('*.py')):
    name = p.stem
    try:
        importlib.import_module(name)
        importable[name] = True
    except BaseException as exc:
        importable[name] = f"{type(exc).__name__}: {exc}"

def _has_skip_decorator(node):
    for d in getattr(node, 'decorator_list', ()):
        if isinstance(d, ast.Call) and isinstance(d.func, ast.Attribute) and d.func.attr in ('skipUnless', 'skipIf', 'skip'):
            return True
        if isinstance(d, ast.Attribute) and d.attr == 'skip':
            return True
        if isinstance(d, ast.Call) and isinstance(d.func, ast.Name) and d.func.id in ('skipUnless', 'skipIf', 'skip'):
            return True
    return False

def _guarded_modules_in_func(func_node):
    # Modules imported inside try/except ImportError: self.skipTest(...) or checked via find_spec before skipTest
    guarded = set()
    for stmt in ast.walk(func_node):
        if isinstance(stmt, ast.Try):
            catches_import = any(
                h.type is None
                or (isinstance(h.type, ast.Name) and h.type.id in ('ImportError', 'ModuleNotFoundError'))
                or (isinstance(h.type, ast.Tuple) and any(
                    isinstance(e, ast.Name) and e.id in ('ImportError', 'ModuleNotFoundError') for e in h.type.elts
                ))
                for h in stmt.handlers
            )
            calls_skip = any(
                isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute) and n.func.attr == 'skipTest'
                for h in stmt.handlers for n in ast.walk(h)
            )
            if catches_import and calls_skip:
                for n in ast.walk(ast.Module(body=stmt.body, type_ignores=[])):
                    if isinstance(n, ast.Import):
                        for a in n.names:
                            guarded.add(a.name.split('.')[0])
                    elif isinstance(n, ast.ImportFrom) and n.level == 0 and n.module:
                        guarded.add(n.module.split('.')[0])
        elif isinstance(stmt, ast.If):
            calls_skip = any(
                isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute) and n.func.attr == 'skipTest'
                for n in ast.walk(ast.Module(body=stmt.body, type_ignores=[]))
            )
            if calls_skip:
                for n in ast.walk(stmt.test):
                    if isinstance(n, ast.Constant) and isinstance(n.value, str):
                        guarded.add(n.value.split('.')[0])
    return guarded

results = {}
for p in sorted(host.glob('test_*.py')):
    name = p.stem
    if importable.get(name) is not True:
        results[name] = importable[name]
        continue
    tree = ast.parse(p.read_text(encoding='utf-8', errors='replace'), filename=str(p))
    bad = []

    def visit(node, guarded=False, func_guarded=frozenset()):
        if isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            if _has_skip_decorator(node):
                return
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                func_guarded = func_guarded | _guarded_modules_in_func(node)
        if isinstance(node, ast.Try):
            catches = any(
                h.type is None
                or (isinstance(h.type, ast.Name) and h.type.id in ('ImportError', 'ModuleNotFoundError', 'Exception'))
                or (isinstance(h.type, ast.Tuple) and any(
                    isinstance(e, ast.Name) and e.id in ('ImportError', 'ModuleNotFoundError', 'Exception') for e in h.type.elts
                ))
                for h in node.handlers
            )
            for s in node.body:
                visit(s, guarded or catches, func_guarded)
            for h in node.handlers:
                for s in h.body:
                    visit(s, guarded, func_guarded)
            for s in node.orelse + node.finalbody:
                visit(s, guarded, func_guarded)
            return
        if not guarded:
            mods = []
            if isinstance(node, ast.Import):
                mods = [a.name.split('.')[0] for a in node.names]
            elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
                mods = [node.module.split('.')[0]]
            for m in mods:
                if m in func_guarded or m == 'riptide_execution_test':
                    continue
                if m in host_mods and importable.get(m) is not True:
                    bad.append(f"{m} ({importable[m]})")
                elif m not in stdlib and m not in host_mods:
                    try:
                        importlib.import_module(m)
                    except BaseException as exc:
                        bad.append(f"{m} ({type(exc).__name__})")
        for ch in ast.iter_child_nodes(node):
            visit(ch, guarded, func_guarded)

    visit(tree)
    results[name] = True if not bad else "; ".join(sorted(set(bad)))

print(json.dumps(results))
"""


def _discover_stdlib_host_suites(host_dir: Path) -> tuple[set[str], set[str], str | None]:
    if not host_dir.is_dir():
        return set(), set(), None
    all_suites = {p.stem for p in host_dir.glob("test_*.py")}
    if not all_suites:
        return set(), set(), None
    res = subprocess.run(
        [sys.executable, "-BS", "-c", _STDLIB_PROBE_SCRIPT],
        cwd=str(host_dir),
        env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        capture_output=True,
        text=True,
        timeout=20,
    )
    if res.returncode != 0:
        return set(), all_suites, f"stdlib probe failed: {res.stderr.strip()}"
    data = json.loads(res.stdout)
    stdlib_suites = {k for k, v in data.items() if v is True}
    return stdlib_suites, all_suites, None


def check_ci_completeness_and_secret_hygiene(root: Path, *, strict: bool = False) -> CheckResult:
    errors: list[str] = []
    files = _repo_files(root)

    # 1. Secret and forbidden file patterns across repo files.
    for rel in files:
        if rel.endswith(".env.example"):
            continue
        for rule_name, regex in FORBIDDEN_FILE_PATTERNS:
            if regex.search(rel):
                errors.append(f"Forbidden secret/generated file tracked ({rule_name}): {rel}")

    # 2. CI stdlib unittest completeness & guidance check wiring.
    ci_path = root / ".github" / "workflows" / "ci.yml"
    host_dir = root / "Host"
    if ci_path.is_file():
        ci_text = ci_path.read_text(encoding="utf-8", errors="replace")
        if "scripts/check-agent-guidance.py" not in ci_text:
            errors.append(".github/workflows/ci.yml does not invoke `scripts/check-agent-guidance.py`.")
        stdlib_suites, all_suites, probe_err = _discover_stdlib_host_suites(host_dir)
        if probe_err is not None:
            errors.append(probe_err)
        elif all_suites:
            ci_suites = set(re.findall(r"\b(test_[a-z0-9_]+)\b", ci_text))
            missing = sorted(stdlib_suites - ci_suites)
            stale = sorted(ci_suites - all_suites)
            if missing:
                errors.append(
                    f".github/workflows/ci.yml is missing zero-dependency stdlib Host suites: {missing}"
                )
            if stale:
                errors.append(
                    f".github/workflows/ci.yml lists non-existent Host test suites: {stale}"
                )
    elif host_dir.is_dir() and any(host_dir.glob("test_*.py")):
        errors.append(".github/workflows/ci.yml is missing.")

    return CheckResult(
        check_id="CHK-09",
        name="ci_stdlib_unittest_completeness_and_secret_hygiene",
        passed=not errors,
        errors=errors,
        details="Verified CI stdlib unittest suite completeness, guidance script wiring, and secret file hygiene.",
    )


ALL_CHECKS = (
    check_guidance_budgets,
    check_links_paths_and_symlinks,
    check_skills_and_mcp_tool_parity,
    check_uitest_and_cli_flag_integrity,
    check_hermes_compat_and_sha_consistency,
    check_swift_python_contract_parity,
    check_chat_composer_and_context_ring,
    check_no_production_phrase_intent_routing,
    check_ci_completeness_and_secret_hygiene,
)


def run_all_checks(root: Path, *, strict: bool = False) -> list[CheckResult]:
    return [fn(root, strict=strict) for fn in ALL_CHECKS]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root directory to check.",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Enforce post-pruning strict budgets and zero legacy doc allowances.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="emit_json",
        help="Print structured JSON output.",
    )
    args = parser.parse_args(argv)
    results = run_all_checks(args.root.resolve(), strict=args.strict)
    passed = sum(1 for r in results if r.passed)
    failed = len(results) - passed

    if args.emit_json:
        payload = {
            "passed": passed,
            "failed": failed,
            "total": len(results),
            "strict": args.strict,
            "checks": [
                {
                    "id": r.check_id,
                    "name": r.name,
                    "passed": r.passed,
                    "errors": r.errors,
                    "details": r.details,
                }
                for r in results
            ],
        }
        print(json.dumps(payload, indent=2))
    else:
        for r in results:
            status = "PASS" if r.passed else "FAIL"
            print(f"[{status}] {r.check_id} {r.name}")
            for err in r.errors:
                print(f"  - {err}")
        print(f"\nSummary: {passed}/{len(results)} checks passed (strict={args.strict}).")

    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
