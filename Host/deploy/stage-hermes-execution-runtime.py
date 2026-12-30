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
PIN = "2e0157dd930767521e3f9ed1a7f61a7b59a0576d"
V1_BASE_PATCH = HOST / "compat" / "hermes-v1-base.patch"
PATCH = HOST / "compat" / "hermes-execution-runtime-acp.patch"
CODEX_MCP_PATCH = HOST / "compat" / "hermes-codex-profile-mcp.patch"
CRON_RUNTIME_PATCH = HOST / "compat" / "hermes-cron-execution-runtime.patch"
TIMESTAMPS_PATCH = HOST / "compat" / "hermes-acp-message-timestamps.patch"
MODEL_STATE_CACHE_PATCH = HOST / "compat" / "hermes-acp-model-state-cache.patch"
TURN_STARTED_AT_PATCH = HOST / "compat" / "hermes-acp-turn-started-at.patch"
TURN_RESUME_REPUBLISH_PATCH = HOST / "compat" / "hermes-acp-turn-resume-republish.patch"
MCP_CONFLICT_BUSY_FALLBACK_PATCH = HOST / "compat" / "hermes-acp-mcp-conflict-busy-fallback.patch"
EXECUTION_STEERING_PATCH = HOST / "compat" / "hermes-acp-execution-steering.patch"
TOOL_PROGRESS_RESUME_PATCH = HOST / "compat" / "hermes-acp-tool-progress-resume.patch"
GENERATED_IMAGES_PATCH = HOST / "compat" / "hermes-codex-generated-images.patch"
STREAMED_REPLY_RESUME_PATCH = HOST / "compat" / "hermes-acp-streamed-reply-resume.patch"
EXECUTION_CONFIG_CONTRACT_PATCH = HOST / "compat" / "hermes-execution-runtime-config-contract.patch"
CRON_COMPLETION_NOTES_PATCH = HOST / "compat" / "hermes-acp-cron-completion-notes.patch"
AGENT_PROFILE_ACTIVITY_TITLE_PATCH = HOST / "compat" / "hermes-agent-profile-activity-title.patch"
STEERING_ATTACHMENTS_PATCH = HOST / "compat" / "hermes-acp-steering-attachments.patch"
HUMAN_ORIGIN_PATCH = HOST / "compat" / "hermes-signet-human-origin.patch"
FAST_RESUME_INTEGRITY_PATCH = HOST / "compat" / "hermes-acp-fast-resume-integrity.patch"
VOICE_PATCH = HOST / "compat" / "hermes-owned-codex-call.patch"
MODULES = HOST / "hermes-runtime"


def git(repo, *args, check=True):
    return subprocess.run(["git", "-C", str(repo), *map(str, args)], check=check,
                          text=True, stdout=subprocess.PIPE, stderr=None if check else subprocess.DEVNULL)


_PATCH_TARGET_RE = re.compile(r"^\+\+\+ b/(.+)$", re.MULTILINE)


def _patch_targets(patch_path):
    return list(dict.fromkeys(_PATCH_TARGET_RE.findall(patch_path.read_text(encoding="utf-8"))))


def _resolve_pending_patches(source, staged_patches):
    """Determine which staged patches still need to be applied, handling stacked edits cleanly.

    Copies only the files touched by `staged_patches` into a temporary directory and peels off
    already-applied patches in reverse order (`git apply --reverse`) until no more peel cleanly.
    Any remaining patches are then verified to apply cleanly in forward order onto `source`.
    """
    targets = set()
    for patch in staged_patches:
        targets.update(_patch_targets(patch))

    applied = set()
    with tempfile.TemporaryDirectory(prefix="riptide-patch-verify-") as tmp:
        scratch = Path(tmp)
        for rel in targets:
            src_file = source / rel
            if src_file.exists():
                dst_file = scratch / rel
                dst_file.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src_file, dst_file)
        progress = True
        while progress:
            progress = False
            for patch in reversed(staged_patches):
                if patch in applied:
                    continue
                res = subprocess.run(
                    ["git", "apply", "--reverse", str(patch)],
                    cwd=scratch, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                if res.returncode == 0:
                    applied.add(patch)
                    progress = True

    pending = [patch for patch in staged_patches if patch not in applied]
    if pending:
        with tempfile.TemporaryDirectory(prefix="riptide-patch-check-") as tmp:
            scratch = Path(tmp)
            for rel in targets:
                src_file = source / rel
                if src_file.exists():
                    dst_file = scratch / rel
                    dst_file.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(src_file, dst_file)
            for patch in pending:
                res = subprocess.run(
                    ["git", "apply", str(patch)],
                    cwd=scratch, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                if res.returncode != 0:
                    raise ValueError(f"Compat patch {patch.name} does not apply cleanly: {res.stderr.strip()}")
    return pending


def prune_legacy_global_signet_mcp(gemini_dir=None):
    """Remove legacy global agent-signet entry from ~/.riptide-antigravity/config/mcp_config.json.

    Per-profile Agent Signet MCP servers are forwarded with each profile's own credential and
    conversation ID via ACP mcpServers; leaving a global agent-signet entry spawns a duplicate
    codemode_bridge.py per Antigravity worker and risks leaking the default profile's token.
    """
    root = Path(gemini_dir) if gemini_dir is not None else (Path.home() / ".riptide-antigravity")
    cfg_path = root / "config" / "mcp_config.json"
    if not cfg_path.is_file():
        return False
    try:
        data = json.loads(cfg_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    if not isinstance(data, dict):
        return False
    servers = data.get("mcpServers")
    if not isinstance(servers, dict):
        return False
    removed = False
    for name in list(servers):
        spec = servers.get(name)
        if not isinstance(spec, dict):
            continue
        args = spec.get("args")
        is_codemode = isinstance(args, list) and any(
            isinstance(a, str) and Path(a).name == "codemode_bridge.py" for a in args
        )
        if name in ("agent-signet", "agent_signet") and is_codemode:
            del servers[name]
            removed = True
    if not removed:
        return False
    payload = json.dumps(data, indent=2) + "\n"
    tmp = cfg_path.with_name(f".{cfg_path.name}.tmp.{os.getpid()}")
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as output:
        output.write(payload)
    os.replace(tmp, cfg_path)
    return True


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
        V1_BASE_PATCH,
        PATCH,
        CODEX_MCP_PATCH,
        CRON_RUNTIME_PATCH,
        TIMESTAMPS_PATCH,
        MODEL_STATE_CACHE_PATCH,
        TURN_STARTED_AT_PATCH,
        TURN_RESUME_REPUBLISH_PATCH,
        MCP_CONFLICT_BUSY_FALLBACK_PATCH,
        EXECUTION_STEERING_PATCH,
        TOOL_PROGRESS_RESUME_PATCH,
        GENERATED_IMAGES_PATCH,
        STREAMED_REPLY_RESUME_PATCH,
        EXECUTION_CONFIG_CONTRACT_PATCH,
        CRON_COMPLETION_NOTES_PATCH,
        AGENT_PROFILE_ACTIVITY_TITLE_PATCH,
        STEERING_ATTACHMENTS_PATCH,
        HUMAN_ORIGIN_PATCH,
        FAST_RESUME_INTEGRITY_PATCH,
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


def write_config(target, scope=None, mcp_config=None, *, default_runtime=None,
                 default_model=None, default_thought_level=None, update=False):
    if not target.is_absolute() or any(not path.is_absolute() for path in scope or ()):
        raise ValueError("Use absolute configuration, profile and workspace paths.")
    if target.exists() and not update:
        raise ValueError("The execution runtime configuration already exists.")
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists() and update:
        existing = json.loads(target.read_text(encoding="utf-8"))
        if not isinstance(existing, dict):
            raise ValueError("Existing execution runtime configuration is not a JSON object.")
        value = dict(existing)
        value["enabled"] = True
    else:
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
    if default_runtime is not None:
        if default_runtime not in ("codex_app_server", "antigravity_acp"):
            raise ValueError("Invalid --default-runtime.")
        value["default_runtime"] = default_runtime
    if default_model is not None or default_thought_level is not None:
        settings = dict(value.get("default_model_settings") or {}) if isinstance(value.get("default_model_settings"), dict) else {}
        if default_model is not None:
            settings["model"] = default_model
        if default_thought_level is not None:
            settings["thought_level"] = default_thought_level
        value["default_model_settings"] = settings
    data = json.dumps(value, indent=2) + "\n"
    if update and target.exists():
        tmp = target.with_name(f".{target.name}.tmp.{os.getpid()}")
        with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as output:
            output.write(data)
        os.replace(tmp, target)
    else:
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
    parser.add_argument("--default-runtime", choices=("codex_app_server", "antigravity_acp"),
                        help="Default execution runtime for new chats and cron jobs without an explicit override.")
    parser.add_argument("--default-model", help="Default Antigravity model ID (e.g. gemini-4-neon).")
    parser.add_argument("--default-thought-level", help="Default Antigravity thinking level (e.g. high).")
    parser.add_argument("--update-config", action="store_true",
                        help="Update existing /etc/riptide/hermes-execution-runtime.json in place.")
    parser.add_argument("--owned-codex-voice", action="store_true", help="Install the native Codex call gateway method.")
    args = parser.parse_args()
    if args.mcp_config and not args.enable:
        parser.error("--mcp-config requires --enable")
    try:
        install(args.hermes_source.resolve(strict=True), args.releases.resolve(), args.owned_codex_voice)
        if prune_legacy_global_signet_mcp():
            print("Pruned legacy global agent-signet MCP entry from ~/.riptide-antigravity/config/mcp_config.json",
                  flush=True)
        if args.enable_all or args.enable or args.update_config or args.default_runtime or args.default_model or args.default_thought_level:
            write_config(
                Path("/etc/riptide/hermes-execution-runtime.json"),
                args.enable,
                args.mcp_config,
                default_runtime=args.default_runtime,
                default_model=args.default_model,
                default_thought_level=args.default_thought_level,
                update=args.update_config or not (args.enable_all or args.enable),
            )
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Hermes runtime setup failed. {exc}\n")


if __name__ == "__main__":
    main()
