#!/usr/bin/env python3
"""Cleanly and reproducibly delete a named Hermes profile on a Riptide VPS.

Removes the profile's restricted SSH authorized_keys entries, pairing-manifest target,
profile directory under `<hermes-home>/profiles/<profile>`, and Riptide agent profile
state directory, then regenerates `/etc/riptide/acp-daemon.json` via `enable-acp-daemon.py`
and restarts the affected Riptide/Hermes services.
"""

import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import time

DEPLOY = Path(__file__).resolve().parent
DEFAULT_HERMES_HOME = Path("/root/.hermes")
DEFAULT_AUTHORIZED_KEYS = Path("/root/.ssh/authorized_keys")
DEFAULT_AGENT_PROFILES_DIR = Path("/var/lib/riptide-agent-profiles")
DEFAULT_PAIRING_MANIFEST = DEFAULT_HERMES_HOME / "riptide-pairing-manifest.json"
DEFAULT_SIGNET_DROPIN_DIRS = (
    Path("/etc/systemd/system/hermes-gateway.service.d"),
    Path("/etc/systemd/system/riptide-acp-daemon.service.d"),
)

_PROFILE_NAME = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
_COMMAND_OPTION = re.compile(r'command="((?:[^"\\]|\\.)*)"')


def validate_profile_name(name: str) -> str:
    cleaned = name.strip()
    if cleaned in ("", "default", ".", "..") or not _PROFILE_NAME.fullmatch(cleaned):
        raise ValueError(f"Unsafe or unsupported Hermes profile name: {name!r}")
    return cleaned


def _authorized_key_targets_profile(line: str, profile: str, profile_dir: Path) -> bool:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        return False
    match = _COMMAND_OPTION.search(stripped)
    if not match:
        return False
    raw_command = match.group(1).replace(r'\"', '"').replace(r"\\", "\\")
    try:
        argv = shlex.split(raw_command)
    except ValueError:
        return False
    if not any(Path(token).name == "ssh_acp.py" for token in argv):
        return False
    profile_prefix = str(profile_dir).rstrip("/")
    profile_real = os.path.realpath(profile_prefix)
    for idx, token in enumerate(argv):
        if token == profile_prefix or token.startswith(profile_prefix + "/"):
            return True
        if os.path.isabs(token):
            tok_real = os.path.realpath(token)
            if tok_real == profile_real or tok_real.startswith(profile_real + "/"):
                return True
        if token in ("--attention-profile", "-p", "--profile") and idx + 1 < len(argv) and argv[idx + 1] == profile:
            return True
    return False


def _write_atomic(path: Path, content: str, *, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


def filter_authorized_keys(text: str, profile: str, profile_dir: Path) -> tuple[str, int]:
    kept = []
    removed = 0
    for line in text.splitlines(keepends=True):
        if _authorized_key_targets_profile(line, profile, profile_dir):
            removed += 1
        else:
            kept.append(line)
    return "".join(kept), removed


def remove_from_pairing_manifest(manifest_path: Path, profile: str, profile_dir: Path, *, dry_run: bool) -> int:
    if not manifest_path.is_file():
        return 0
    raw = json.loads(manifest_path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict) or not isinstance(raw.get("targets"), dict):
        return 0
    targets = raw["targets"]
    profile_prefix = str(profile_dir).rstrip("/")
    profile_real = os.path.realpath(profile_prefix)
    to_remove = []
    for key, val in targets.items():
        if key == profile:
            to_remove.append(key)
            continue
        if isinstance(val, dict):
            ws = val.get("workspace")
            if isinstance(ws, str) and (
                ws == profile_prefix
                or ws.startswith(profile_prefix + "/")
                or os.path.realpath(ws) == profile_real
                or os.path.realpath(ws).startswith(profile_real + "/")
            ):
                to_remove.append(key)
    if not to_remove:
        return 0
    if not dry_run:
        for key in to_remove:
            targets.pop(key, None)
        mode = manifest_path.stat().st_mode & 0o777
        _write_atomic(manifest_path, json.dumps(raw, indent=2) + "\n", mode=mode)
    return len(to_remove)


def clean_signet_dropin_file(path: Path, profile: str, *, dry_run: bool) -> int:
    if not path.is_file():
        return 0
    marker = f"signet-{profile}:"
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    kept = [line for line in lines if marker not in line]
    removed = len(lines) - len(kept)
    if removed and not dry_run:
        mode = path.stat().st_mode & 0o777
        _write_atomic(path, "".join(kept), mode=mode)
    return removed


def retire_profile(
    profile: str,
    *,
    hermes_home: Path = DEFAULT_HERMES_HOME,
    authorized_keys: Path = DEFAULT_AUTHORIZED_KEYS,
    pairing_manifest: Path = DEFAULT_PAIRING_MANIFEST,
    agent_profiles_dir: Path = DEFAULT_AGENT_PROFILES_DIR,
    signet_dropin_dirs: tuple[Path, ...] = DEFAULT_SIGNET_DROPIN_DIRS,
    clean_signet_dropins: bool = False,
    release_dir: Path | None = None,
    restart_services: bool = True,
    dry_run: bool = False,
) -> dict:
    profile = validate_profile_name(profile)
    profile_dir = hermes_home / "profiles" / profile
    state_dir = agent_profiles_dir / profile
    stamp = str(int(time.time()))

    summary = {
        "profile": profile,
        "dryRun": dry_run,
        "authorizedKeysRemoved": 0,
        "manifestTargetsRemoved": 0,
        "profileDirRemoved": False,
        "agentProfileStateRemoved": False,
        "signetDropinLinesRemoved": 0,
    }

    if authorized_keys.is_file():
        original = authorized_keys.read_text(encoding="utf-8")
        updated, removed = filter_authorized_keys(original, profile, profile_dir)
        summary["authorizedKeysRemoved"] = removed
        if removed and not dry_run:
            backup = authorized_keys.with_name(f"{authorized_keys.name}.bak.retire-{profile}.{stamp}")
            _write_atomic(backup, original, mode=0o600)
            _write_atomic(authorized_keys, updated, mode=0o600)

    summary["manifestTargetsRemoved"] = remove_from_pairing_manifest(
        pairing_manifest, profile, profile_dir, dry_run=dry_run
    )

    if state_dir.exists():
        summary["agentProfileStateRemoved"] = True
        if not dry_run:
            shutil.rmtree(state_dir)

    if profile_dir.exists():
        summary["profileDirRemoved"] = True
        if not dry_run:
            shutil.rmtree(profile_dir)

    if clean_signet_dropins:
        removed_dropins = 0
        for dropin_dir in signet_dropin_dirs:
            conf = dropin_dir / "signet-creds.conf"
            removed_dropins += clean_signet_dropin_file(conf, profile, dry_run=dry_run)
        summary["signetDropinLinesRemoved"] = removed_dropins

    if not dry_run:
        if release_dir is not None:
            enable_script = release_dir.resolve(strict=True) / "Host" / "deploy" / "enable-acp-daemon.py"
            subprocess.run(
                [
                    sys.executable,
                    str(enable_script),
                    "--release-dir",
                    str(release_dir.resolve(strict=True)),
                    "--authorized-keys",
                    str(authorized_keys),
                    "--pairing-manifest",
                    str(pairing_manifest),
                ],
                check=True,
            )
        if restart_services:
            if summary["signetDropinLinesRemoved"] > 0:
                subprocess.run(["systemctl", "daemon-reload"], check=True)
            for unit in ("riptide-agent-bridge.service", "hermes-gateway.service"):
                subprocess.run(["systemctl", "restart", unit], check=True)
            if release_dir is None:
                subprocess.run(["systemctl", "restart", "riptide-acp-daemon.service"], check=True)

    return summary


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", help="Hermes profile slug to delete (e.g. sable-socials).")
    parser.add_argument("--hermes-home", type=Path, default=DEFAULT_HERMES_HOME)
    parser.add_argument("--authorized-keys", type=Path, default=DEFAULT_AUTHORIZED_KEYS)
    parser.add_argument("--pairing-manifest", type=Path, default=DEFAULT_PAIRING_MANIFEST)
    parser.add_argument("--agent-profiles-dir", type=Path, default=DEFAULT_AGENT_PROFILES_DIR)
    parser.add_argument("--release-dir", type=Path, default=None,
                        help="Versioned Riptide release dir to re-run enable-acp-daemon.py and regenerate acp-daemon.json.")
    parser.add_argument("--clean-signet-dropins", action="store_true",
                        help="Remove signet-<profile> lines from systemd signet-creds.conf drop-ins.")
    parser.add_argument("--no-restart", action="store_true",
                        help="Skip restarting systemd services after deleting profile state.")
    parser.add_argument("--dry-run", action="store_true",
                        help="Report what would be removed without modifying any files or services.")
    args = parser.parse_args()

    result = retire_profile(
        args.profile,
        hermes_home=args.hermes_home,
        authorized_keys=args.authorized_keys,
        pairing_manifest=args.pairing_manifest,
        agent_profiles_dir=args.agent_profiles_dir,
        clean_signet_dropins=args.clean_signet_dropins,
        release_dir=args.release_dir,
        restart_services=not args.no_restart,
        dry_run=args.dry_run,
    )
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
