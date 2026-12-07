#!/usr/bin/env python3
"""Stage or apply the versioned Hermes execution runtime adapter."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

HOST = Path(__file__).resolve().parents[1]
PIN = "8fc0374447313e276f6b9a2764bfc750190c966a"
PATCH = HOST / "compat" / "hermes-execution-runtime-acp.patch"
CODEX_MCP_PATCH = HOST / "compat" / "hermes-codex-profile-mcp.patch"
CRON_RUNTIME_PATCH = HOST / "compat" / "hermes-cron-execution-runtime.patch"
TIMESTAMPS_PATCH = HOST / "compat" / "hermes-acp-message-timestamps.patch"
MODEL_STATE_CACHE_PATCH = HOST / "compat" / "hermes-acp-model-state-cache.patch"
TURN_STARTED_AT_PATCH = HOST / "compat" / "hermes-acp-turn-started-at.patch"
TURN_RESUME_REPUBLISH_PATCH = HOST / "compat" / "hermes-acp-turn-resume-republish.patch"
MCP_CONFLICT_BUSY_FALLBACK_PATCH = HOST / "compat" / "hermes-acp-mcp-conflict-busy-fallback.patch"
VOICE_PATCH = HOST / "compat" / "hermes-owned-codex-call.patch"
MODULES = HOST / "hermes-runtime"


def git(repo, *args, check=True):
    return subprocess.run(["git", "-C", str(repo), *map(str, args)], check=check,
                          text=True, stdout=subprocess.PIPE, stderr=None if check else subprocess.DEVNULL)


_PATCH_TARGET_RE = re.compile(r"^\+\+\+ b/(.+)$", re.MULTILINE)


def _patch_targets(patch_path):
    return list(dict.fromkeys(_PATCH_TARGET_RE.findall(patch_path.read_text(encoding="utf-8"))))


def _resolve_pending_patches(source, staged_patches):
    """Determine which staged patches still need to be applied, handling stacked edits cleanly."""
    # Fast path: if every patch either reverses cleanly or applies cleanly without ambiguity.
    pending = []
    ambiguous = []
    for patch in staged_patches:
        if git(source, "apply", "--reverse", "--check", patch, check=False).returncode == 0:
            continue
        if git(source, "apply", "--check", patch, check=False).returncode == 0:
            pending.append(patch)
        else:
            ambiguous.append(patch)
    if not ambiguous:
        return pending

    # Stacked-patch verification: only replay files touched by ambiguous patches (where a later
    # patch modified lines touched by an earlier patch, so single-patch `--reverse --check` fails).
    ambiguous_files = {rel for patch in ambiguous for rel in _patch_targets(patch)}
    by_file = {}
    for patch in staged_patches:
        for rel in _patch_targets(patch):
            if rel in ambiguous_files:
                by_file.setdefault(rel, []).append(patch)

    resolved_applied = set(p for p in staged_patches if p not in pending and p not in ambiguous)
    resolved_needed = set(pending)
    with tempfile.TemporaryDirectory(prefix="riptide-patch-verify-") as tmp:
        scratch = Path(tmp)
        for rel, file_patches in by_file.items():
            current = (source / rel).read_bytes() if (source / rel).exists() else None
            base_proc = git(source, "show", f"{PIN}:{rel}", check=False)
            scratch_file = scratch / rel
            scratch_file.parent.mkdir(parents=True, exist_ok=True)
            if base_proc.returncode == 0:
                scratch_file.write_bytes(base_proc.stdout.encode("utf-8"))
            elif scratch_file.exists():
                scratch_file.unlink()
            matched_idx = 0 if (scratch_file.exists() and scratch_file.read_bytes() == current) else None
            for idx, patch in enumerate(file_patches, start=1):
                res = subprocess.run(
                    ["git", "apply", "--include", rel, str(patch)],
                    cwd=scratch, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                if res.returncode != 0:
                    raise ValueError(f"Compat patch {patch.name} failed to apply to {rel}: {res.stderr.strip()}")
                if scratch_file.exists() and scratch_file.read_bytes() == current:
                    matched_idx = idx
            if matched_idx is None:
                raise ValueError(f"Hermes checkout file {rel} does not match any known patch state.")
            for p in file_patches[:matched_idx]:
                if p in ambiguous:
                    resolved_applied.add(p)
            for p in file_patches[matched_idx:]:
                if p in ambiguous:
                    resolved_needed.add(p)

    unresolved = [p for p in ambiguous if p not in resolved_applied and p not in resolved_needed]
    if unresolved or (resolved_applied & resolved_needed):
        raise ValueError(f"Inconsistent Hermes patch state for {[p.name for p in unresolved or (resolved_applied & resolved_needed)]}.")
    return [patch for patch in staged_patches if patch in resolved_needed]


def install(source, releases, owned_codex_voice=False):
    revision = git(HOST, "rev-parse", "HEAD").stdout.strip()
    if git(source, "rev-parse", "HEAD").stdout.strip() != PIN:
        raise ValueError("The Hermes source is not the pinned compatible revision.")
    release = releases / revision
    module = release / "riptide_execution"
    module.mkdir(parents=True, exist_ok=True)
    payload = {path.name: path.read_bytes() for path in MODULES.glob("*.py")}
    payload["__init__.py"] = b""
    for name, data in payload.items():
        compile(data, name, "exec")
        out = module / name
        if out.exists() and out.read_bytes() != data:
            raise ValueError("The staged release has different module contents.")
        out.write_bytes(data)
    base_patches = (
        PATCH,
        CODEX_MCP_PATCH,
        CRON_RUNTIME_PATCH,
        TIMESTAMPS_PATCH,
        MODEL_STATE_CACHE_PATCH,
        TURN_STARTED_AT_PATCH,
        TURN_RESUME_REPUBLISH_PATCH,
        MCP_CONFLICT_BUSY_FALLBACK_PATCH,
    )
    patches = (*base_patches, VOICE_PATCH) if owned_codex_voice else base_patches
    staged_patches = []
    for patch in patches:
        staged_patch = release / patch.name
        if staged_patch.exists() and staged_patch.read_bytes() != patch.read_bytes():
            raise ValueError("The staged release has a different compatibility patch.")
        shutil.copyfile(patch, staged_patch)
        staged_patches.append(staged_patch)
    pending = _resolve_pending_patches(source, staged_patches)
    if len(pending) == 1:
        git(source, "apply", "--check", pending[0])
    target = source / "agent" / module.name
    if target.is_symlink() and target.resolve() != module:
        existing = target.resolve()
        if existing.is_relative_to(releases) and existing.name == module.name:
            staged_link = target.with_name(f".{module.name}.tmp.{os.getpid()}")
            staged_link.symlink_to(module, target_is_directory=True)
            os.replace(staged_link, target)
        else:
            raise ValueError("A different Hermes execution module is already connected.")
    if not target.exists():
        target.symlink_to(module, target_is_directory=True)
    if not target.is_symlink() or target.resolve() != module:
        raise ValueError("An unrecognized local execution module already exists.")
    for staged_patch in pending:
        git(source, "apply", staged_patch)
    print("Patched Hermes checkout:", source, flush=True)
    print("Versioned execution adapter:", release, flush=True)


def write_config(target, scope=None, mcp_config=None):
    if not target.is_absolute() or any(not path.is_absolute() for path in scope or ()):
        raise ValueError("Use absolute configuration, profile and workspace paths.")
    if target.exists():
        raise ValueError("The execution runtime configuration already exists.")
    target.parent.mkdir(parents=True, exist_ok=True)
    value = {"enabled": True}
    if scope:
        profile, workspace = scope
        value.update(profile=str(profile.resolve(strict=True)), workspace=str(workspace.resolve(strict=True)))
    if mcp_config:
        servers = json.loads(mcp_config.read_text())
        if not isinstance(servers, list) or any(
            not isinstance(server, dict) or set(server) != {"name", "command", "args", "env"}
            or not isinstance(server["name"], str) or not isinstance(server["command"], str)
            or not Path(server["command"]).is_absolute() or not isinstance(server["args"], list)
            or not isinstance(server["env"], list) for server in servers
        ):
            raise ValueError("MCP configuration must be a list of ACP stdio server descriptors with absolute commands.")
        value["mcp_servers"] = servers
    data = json.dumps(value) + "\n"
    with os.fdopen(os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as output:
        output.write(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hermes-source", type=Path, required=True)
    parser.add_argument("--releases", type=Path, required=True)
    enable = parser.add_mutually_exclusive_group()
    enable.add_argument("--enable-all", action="store_true", help="Enable Antigravity across the Hermes host.")
    enable.add_argument("--enable", nargs=2, metavar=("HERMES_PROFILE_HOME", "WORKSPACE"), type=Path,
                        help="Enable Antigravity across the host and scope optional MCP servers.")
    parser.add_argument("--mcp-config", type=Path, help="ACP stdio server descriptors for the specified workspace")
    parser.add_argument("--owned-codex-voice", action="store_true", help="Install the native Codex call gateway method.")
    args = parser.parse_args()
    if args.mcp_config and not args.enable:
        parser.error("--mcp-config requires --enable")
    try:
        install(args.hermes_source.resolve(strict=True), args.releases.resolve(), args.owned_codex_voice)
        if args.enable_all or args.enable:
            write_config(Path("/etc/riptide/hermes-execution-runtime.json"), args.enable, args.mcp_config)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Hermes runtime setup failed. {exc}\n")


if __name__ == "__main__":
    main()
