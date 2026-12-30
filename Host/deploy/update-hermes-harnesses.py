#!/usr/bin/env python3
"""Update execution harnesses (Google Antigravity CLI and OpenAI Codex CLI) on a Riptide Hermes VPS.

All Hermes profiles on the host share the same Antigravity (`current/agy`) and Codex
(`/root/.local/bin/codex`) binaries, so one verified update keeps every agent current
without touching per-profile state, sessions, or credentials.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request

ANTIGRAVITY_MANIFEST_URL = (
    "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json"
)
ANTIGRAVITY_ROOT = Path("/usr/local/libexec/riptide/antigravity")
ANTIGRAVITY_MIRROR_BINS = (
    Path("/usr/local/bin/agy"),
    Path("/var/lib/riptide-antigravity/.local/bin/agy"),
)
APPARMOR_DEST = Path("/etc/apparmor.d/riptide-antigravity-root")
DEFAULT_CODEX_BIN = Path("/root/.local/bin/codex")
CODEX_MIRROR_BINS = (Path("/usr/local/bin/codex"),)
INSTALL_DIR = Path("/usr/local/libexec/riptide/harness-updater")
SYSTEMD_DIR = Path("/etc/systemd/system")

_SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:-[A-Za-z0-9._-]+)?$")
_SHA512_RE = re.compile(r"^[0-9a-fA-F]{128}$")
_ALLOWED_DOWNLOAD_HOSTS = frozenset({
    "storage.googleapis.com",
    "antigravity-cli-auto-updater-974169037036.us-central1.run.app",
})


def _version_sort_key(version: str) -> tuple[int, int, int, int, tuple[tuple[int, int | str], ...]]:
    """Return a SemVer-aware sort key where stable releases sort above prereleases."""
    main, sep, pre = version.strip().partition("-")
    nums = [int(part) for part in re.findall(r"\d+", main)]
    while len(nums) < 3:
        nums.append(0)
    major, minor, patch = nums[0], nums[1], nums[2]
    if not sep or not pre:
        return (major, minor, patch, 1, ())
    pre_tokens: list[tuple[int, int | str]] = []
    for token in re.split(r"[._-]+", pre):
        if not token:
            continue
        if token.isdigit():
            pre_tokens.append((0, int(token)))
        else:
            pre_tokens.append((1, token.lower()))
    return (major, minor, patch, 0, tuple(pre_tokens))


class _AllowlistedHTTPSRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Allow HTTP 3xx redirects ONLY to HTTPS URLs on allowlisted Antigravity download hosts."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        target = urllib.parse.urljoin(req.full_url, newurl)
        parsed = urllib.parse.urlparse(target)
        if (
            parsed.scheme != "https"
            or parsed.hostname not in _ALLOWED_DOWNLOAD_HOSTS
            or parsed.username is not None
            or parsed.password is not None
        ):
            raise ValueError(f"Disallowed redirect target: {target!r}")
        return super().redirect_request(req, fp, code, msg, headers, target)


def _validate_request_url(url: str, *, allow_loopback: bool = False) -> str:
    parsed = urllib.parse.urlparse(url)
    if parsed.username is not None or parsed.password is not None:
        raise ValueError(f"Disallowed URL credentials: {url!r}")
    if parsed.scheme == "https" and parsed.hostname in _ALLOWED_DOWNLOAD_HOSTS:
        return url
    if allow_loopback and parsed.scheme == "http" and parsed.hostname in {"127.0.0.1", "::1", "localhost"}:
        return url
    raise ValueError(f"Disallowed Antigravity download URL: {url!r}")


def _build_safe_opener() -> urllib.request.OpenerDirector:
    return urllib.request.build_opener(_AllowlistedHTTPSRedirectHandler())


def read_cli_version(binary: Path, *, env_extra: dict[str, str] | None = None, timeout: float = 15.0) -> str | None:
    if not binary.exists():
        return None
    env = {**os.environ, **(env_extra or {})}
    try:
        res = subprocess.run(
            [str(binary), "--version"],
            capture_output=True, text=True, timeout=timeout, env=env, check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if res.returncode != 0:
        return None
    text = (res.stdout or res.stderr or "").strip()
    if not text:
        return None
    return text.splitlines()[0].strip()


def parse_antigravity_manifest(raw: bytes | str) -> dict[str, str]:
    data = json.loads(raw.decode("utf-8") if isinstance(raw, bytes) else raw)
    if not isinstance(data, dict):
        raise ValueError("Antigravity manifest must be a JSON object.")
    version = str(data.get("version") or "").strip()
    url = str(data.get("url") or "").strip()
    sha512 = str(data.get("sha512") or "").strip().lower()
    if not _SEMVER_RE.match(version):
        raise ValueError(f"Invalid Antigravity version in manifest: {version!r}")
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.hostname not in _ALLOWED_DOWNLOAD_HOSTS:
        raise ValueError(f"Disallowed Antigravity download URL: {url!r}")
    if not _SHA512_RE.match(sha512):
        raise ValueError("Invalid SHA-512 digest in Antigravity manifest.")
    return {"version": version, "url": url, "sha512": sha512}


def fetch_antigravity_manifest(manifest_url: str = ANTIGRAVITY_MANIFEST_URL, timeout: float = 15.0) -> dict[str, str]:
    _validate_request_url(manifest_url, allow_loopback=True)
    req = urllib.request.Request(manifest_url, headers={"User-Agent": "riptide-harness-updater/1"})
    opener = _build_safe_opener()
    with opener.open(req, timeout=timeout) as resp:
        return parse_antigravity_manifest(resp.read())


def _download_and_verify(url: str, expected_sha512: str, dest: Path, timeout: float = 180.0) -> None:
    _validate_request_url(url, allow_loopback=True)
    req = urllib.request.Request(url, headers={"User-Agent": "riptide-harness-updater/1"})
    digest = hashlib.sha512()
    opener = _build_safe_opener()
    fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with opener.open(req, timeout=timeout) as resp, os.fdopen(fd, "wb") as out:
        os.fchmod(out.fileno(), 0o600)
        while chunk := resp.read(1024 * 1024):
            digest.update(chunk)
            out.write(chunk)
    actual = digest.hexdigest().lower()
    if actual != expected_sha512.lower():
        raise ValueError(f"SHA-512 mismatch for {url}: expected {expected_sha512}, got {actual}")


def _extract_antigravity_binary(archive_path: Path, dest_binary: Path) -> None:
    fd = os.open(dest_binary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o700)
    if archive_path.name.endswith(".tar.gz"):
        try:
            with tarfile.open(archive_path, "r:gz") as tf:
                member = None
                for cand in tf.getmembers():
                    if cand.isfile() and Path(cand.name).name == "antigravity":
                        member = cand
                        break
                if member is None:
                    raise ValueError("Archive does not contain 'antigravity' binary.")
                src = tf.extractfile(member)
                if src is None:
                    raise ValueError("Could not read 'antigravity' binary from archive.")
                with src, os.fdopen(fd, "wb") as out:
                    fd = -1
                    os.fchmod(out.fileno(), 0o700)
                    shutil.copyfileobj(src, out)
        finally:
            if fd != -1:
                os.close(fd)
    else:
        with archive_path.open("rb") as src, os.fdopen(fd, "wb") as out:
            os.fchmod(out.fileno(), 0o700)
            shutil.copyfileobj(src, out)
    os.chmod(dest_binary, 0o700)
    if dest_binary.stat().st_size == 0:
        raise ValueError("Extracted Antigravity binary is empty.")


def _atomic_copy(src: Path, dst: Path, *, mode: int, uid: int | None = None, gid: int | None = None) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(f".{dst.name}.tmp.{os.getpid()}.{os.urandom(4).hex()}")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with src.open("rb") as reader, os.fdopen(fd, "wb") as writer:
            shutil.copyfileobj(reader, writer)
            writer.flush()
            os.fchmod(writer.fileno(), mode)
            if uid is not None and gid is not None:
                os.fchown(writer.fileno(), uid, gid)
        os.replace(tmp, dst)
    finally:
        if tmp.exists():
            tmp.unlink(missing_ok=True)


def _atomic_symlink(target: str, link_path: Path) -> None:
    tmp = link_path.with_name(f".{link_path.name}.tmp.{os.getpid()}")
    try:
        if tmp.exists() or tmp.is_symlink():
            tmp.unlink()
        tmp.symlink_to(target)
        os.replace(tmp, link_path)
    finally:
        if tmp.is_symlink() or tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass


def _sync_apparmor(policy_source: Path, policy_dest: Path = APPARMOR_DEST) -> bool:
    if not policy_source.is_file():
        return False
    parser = shutil.which("apparmor_parser") or (
        "/usr/sbin/apparmor_parser" if Path("/usr/sbin/apparmor_parser").is_file() else None
    )
    if not parser:
        return False
    subprocess.run([parser, "--skip-kernel-load", "--skip-read-cache", str(policy_source)], check=True)
    new_bytes = policy_source.read_bytes()
    changed = not policy_dest.is_file() or policy_dest.read_bytes() != new_bytes
    if changed:
        _atomic_copy(policy_source, policy_dest, mode=0o644)
    subprocess.run([parser, "--replace", "--skip-read-cache", str(policy_dest)], check=True)
    return changed


def prune_old_antigravity_versions(root: Path, keep: int, active_version: str) -> list[str]:
    if keep < 1 or not root.is_dir():
        return []
    versions = [
        entry.name for entry in root.iterdir()
        if entry.is_dir() and not entry.is_symlink() and _SEMVER_RE.match(entry.name)
    ]
    versions.sort(key=_version_sort_key, reverse=True)
    keep_set = set(versions[:keep])
    keep_set.add(active_version)
    removed: list[str] = []
    for ver in versions:
        if ver in keep_set:
            continue
        shutil.rmtree(root / ver, ignore_errors=True)
        removed.append(ver)
    return removed


def update_antigravity(
    *,
    root: Path = ANTIGRAVITY_ROOT,
    mirror_bins: tuple[Path, ...] = ANTIGRAVITY_MIRROR_BINS,
    manifest_url: str = ANTIGRAVITY_MANIFEST_URL,
    policy_source: Path | None = None,
    policy_dest: Path = APPARMOR_DEST,
    keep: int = 2,
    check_only: bool = False,
) -> dict[str, object]:
    current_link = root / "current"
    current_bin = current_link / "agy"
    if not current_bin.is_file():
        # Detect legacy single pinned directory (e.g. 1.5.22)
        legacy_dirs = sorted(
            (d for d in root.iterdir() if d.is_dir() and not d.is_symlink() and (d / "agy").is_file() and _SEMVER_RE.match(d.name)),
            key=lambda p: _version_sort_key(p.name),
            reverse=True,
        ) if root.is_dir() else []
        if legacy_dirs:
            current_bin = legacy_dirs[0] / "agy"

    installed = read_cli_version(current_bin, env_extra={"AGY_CLI_DISABLE_AUTO_UPDATE": "true"})
    manifest = fetch_antigravity_manifest(manifest_url)
    latest = manifest["version"]

    # Check if mirrors are behind even when main version already matches
    stale_mirrors = []
    for mirror in mirror_bins:
        if mirror.exists():
            mver = read_cli_version(mirror, env_extra={"AGY_CLI_DISABLE_AUTO_UPDATE": "true"})
            if mver != latest:
                stale_mirrors.append({"path": str(mirror), "version": mver})

    needs_release = installed != latest or not (root / latest / "agy").is_file()
    needs_symlink = not current_link.is_symlink() or os.readlink(current_link) != latest
    if check_only:
        return {
            "harness": "antigravity",
            "installed": installed,
            "latest": latest,
            "update_available": needs_release or needs_symlink or bool(stale_mirrors),
            "stale_mirrors": stale_mirrors,
            "changed": False,
        }

    release_bin = root / latest / "agy"
    root.mkdir(parents=True, exist_ok=True)
    staging_parent = root / ".staging"
    staging_parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(staging_parent, 0o700)
    with tempfile.TemporaryDirectory(prefix="riptide-agy-update-", dir=staging_parent) as tmp:
        scratch = Path(tmp)
        os.chmod(scratch, 0o700)
        if needs_release:
            archive_name = "agy.tar.gz" if manifest["url"].endswith(".tar.gz") else "agy"
            payload = scratch / archive_name
            extracted = scratch / "agy.bin"
            _download_and_verify(manifest["url"], manifest["sha512"], payload)
            _extract_antigravity_binary(payload, extracted)
            probed = read_cli_version(extracted, env_extra={"AGY_CLI_DISABLE_AUTO_UPDATE": "true"})
            if probed != latest:
                raise ValueError(f"Smoke test failed: expected agy --version {latest!r}, got {probed!r}")
            release_dir = root / latest
            release_dir.mkdir(parents=True, exist_ok=True)
            os.chmod(release_dir, 0o755)
            _atomic_copy(extracted, release_bin, mode=0o700)

        apparmor_updated = False
        if policy_source is not None:
            apparmor_updated = _sync_apparmor(policy_source, policy_dest=policy_dest)

        if needs_symlink:
            _atomic_symlink(latest, current_link)

        mirrors_updated: list[str] = []
        for mirror in mirror_bins:
            if not mirror.exists():
                continue
            mver = read_cli_version(mirror, env_extra={"AGY_CLI_DISABLE_AUTO_UPDATE": "true"})
            if mver == latest:
                continue
            st = mirror.stat()
            _atomic_copy(release_bin, mirror, mode=st.st_mode & 0o777, uid=st.st_uid, gid=st.st_gid)
            mirrors_updated.append(str(mirror))

    pruned = prune_old_antigravity_versions(root, keep=keep, active_version=latest)
    verified = read_cli_version(root / "current" / "agy", env_extra={"AGY_CLI_DISABLE_AUTO_UPDATE": "true"})
    return {
        "harness": "antigravity",
        "previous": installed,
        "installed": verified,
        "latest": latest,
        "changed": needs_release or needs_symlink or bool(mirrors_updated) or apparmor_updated,
        "apparmor_updated": apparmor_updated,
        "mirrors_updated": mirrors_updated,
        "pruned": pruned,
    }


def update_codex(
    *,
    codex_bin: Path = DEFAULT_CODEX_BIN,
    mirror_bins: tuple[Path, ...] = CODEX_MIRROR_BINS,
    check_only: bool = False,
) -> dict[str, object]:
    resolved = codex_bin if codex_bin.exists() else Path(shutil.which("codex") or str(codex_bin))
    if not resolved.exists():
        return {"harness": "codex", "installed": None, "changed": False, "skipped": "binary_not_found"}
    before = read_cli_version(resolved)
    resolved_real = resolved.resolve()
    if check_only:
        stale_mirrors = []
        for mirror in mirror_bins:
            if not mirror.exists() or mirror.resolve() == resolved_real:
                continue
            mver = read_cli_version(mirror)
            if mver != before:
                stale_mirrors.append({"path": str(mirror), "version": mver})
        return {
            "harness": "codex",
            "installed": before,
            "stale_mirrors": stale_mirrors,
            "changed": False,
            "check_only": True,
        }
    res = subprocess.run([str(resolved), "update"], capture_output=True, text=True, timeout=180, check=False)
    after = read_cli_version(resolved)
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()[:400]
        raise RuntimeError(f"codex update exited {res.returncode}: {detail}")
    updated_real = resolved.resolve()
    mirrors_updated: list[str] = []
    for mirror in mirror_bins:
        if not mirror.exists() or mirror.resolve() == updated_real:
            continue
        mver = read_cli_version(mirror)
        if mver == after:
            continue
        st = mirror.stat()
        _atomic_copy(updated_real, mirror, mode=st.st_mode & 0o777, uid=st.st_uid, gid=st.st_gid)
        mirrors_updated.append(str(mirror))
    return {
        "harness": "codex",
        "previous": before,
        "installed": after,
        "changed": bool(after and after != before) or bool(mirrors_updated),
        "mirrors_updated": mirrors_updated,
        "output": (res.stdout or res.stderr or "").strip()[:400],
    }


def install_systemd_timer(deploy_dir: Path, *, install_dir: Path = INSTALL_DIR, systemd_dir: Path = SYSTEMD_DIR) -> dict[str, object]:
    install_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(install_dir, 0o755)
    script_dest = install_dir / "update-hermes-harnesses.py"
    policy_dest = install_dir / "riptide-antigravity-root.apparmor"
    _atomic_copy(deploy_dir / "update-hermes-harnesses.py", script_dest, mode=0o755)
    _atomic_copy(deploy_dir / "riptide-antigravity-root.apparmor", policy_dest, mode=0o644)
    _atomic_copy(deploy_dir / "riptide-harness-update.service", systemd_dir / "riptide-harness-update.service", mode=0o644)
    _atomic_copy(deploy_dir / "riptide-harness-update.timer", systemd_dir / "riptide-harness-update.timer", mode=0o644)
    subprocess.run(["systemctl", "daemon-reload"], check=True)
    subprocess.run(["systemctl", "enable", "--now", "riptide-harness-update.timer"], check=True)
    return {
        "installed_script": str(script_dest),
        "installed_policy": str(policy_dest),
        "timer_enabled": True,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Check current/latest versions without modifying binaries.")
    parser.add_argument("--only", choices=("antigravity", "codex"), help="Update only one harness.")
    parser.add_argument("--keep", type=int, default=2, help="Number of versioned Antigravity releases to retain.")
    parser.add_argument("--codex-bin", type=Path, default=DEFAULT_CODEX_BIN)
    parser.add_argument("--install-timer", action="store_true", help="Install and enable the daily systemd timer.")
    parser.add_argument("--json", action="store_true", help="Emit JSON summary.")
    args = parser.parse_args(argv)

    deploy_dir = Path(__file__).resolve().parent
    policy_source = deploy_dir / "riptide-antigravity-root.apparmor"
    summary: dict[str, object] = {}

    if args.install_timer:
        summary["timer"] = install_systemd_timer(deploy_dir)

    results = []
    if args.only in (None, "antigravity"):
        results.append(
            update_antigravity(
                policy_source=policy_source if policy_source.is_file() else None,
                keep=args.keep,
                check_only=args.check,
            )
        )
    if args.only in (None, "codex"):
        results.append(update_codex(codex_bin=args.codex_bin, check_only=args.check))

    summary["harnesses"] = results
    if args.json:
        print(json.dumps(summary, indent=2))
    else:
        for item in results:
            name = item["harness"]
            prev = item.get("previous")
            curr = item.get("installed")
            if args.check:
                extra = f" (latest: {item.get('latest')})" if item.get("latest") else ""
                print(f"{name}: installed={curr}{extra}")
            elif item.get("changed"):
                print(f"{name}: updated {prev} -> {curr}")
            else:
                print(f"{name}: already up to date ({curr})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
