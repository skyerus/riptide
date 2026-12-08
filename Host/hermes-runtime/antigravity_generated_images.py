"""Stage raster images generated during Antigravity ACP turns for Riptide."""

from __future__ import annotations

import base64
import binascii
import hashlib
import os
from pathlib import Path
import re
import stat
from typing import Callable, Sequence
import urllib.parse
import uuid

try:
    from .antigravity_media_recovery import gemini_dir_from_argv
    from .antigravity_session import valid_conversation_id
except ImportError:
    from antigravity_media_recovery import gemini_dir_from_argv
    from antigravity_session import valid_conversation_id

GENERATED_IMAGE = "app.riptide.generatedImage"
IMAGE_NOTICE = "Image generated on the agent host."
IMAGE_LIMIT = 16 * 1024 * 1024
MAX_STAGED_IMAGES_PER_TURN = 8

_IMAGE_EXTENSIONS = frozenset({".png", ".jpg", ".jpeg", ".webp"})
_MARKDOWN_IMAGE_RE = re.compile(r"!\[[^\]]*\]\(([^)\r\n]+)\)")
_FILE_LINK_RE = re.compile(r"(?<!!)\[[^\]]*\]\((file://[^)\r\n]+)\)", re.IGNORECASE)


def conversation_brain_dir(
    conversation_id: str | None,
    *,
    argv=None,
    home: str | Path | None = None,
) -> Path | None:
    if not valid_conversation_id(conversation_id):
        return None
    gemini_dir = gemini_dir_from_argv(argv)
    base_home = Path(home) if home is not None else Path(os.path.expanduser("~"))
    root = Path(gemini_dir) if Path(gemini_dir).is_absolute() else (base_home / gemini_dir)
    return root / "antigravity-cli" / "brain" / conversation_id


def is_raster_image(data: bytes) -> bool:
    return (
        data.startswith((b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR", b"\xff\xd8\xff"))
        or (len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP")
    )


def _parse_markdown_target(raw_target: str) -> str | None:
    target = raw_target.strip()
    if not target:
        return None
    if target.startswith("<"):
        end = target.find(">")
        if end <= 1:
            return None
        target = target[1:end].strip()
    else:
        # Strip optional Markdown link title: path "title" or path 'title'
        for sep in (' "', " '"):
            idx = target.find(sep)
            if idx != -1:
                target = target[:idx].strip()
                break
    if not target:
        return None
    lower = target.lower()
    if lower.startswith(("http://", "https://", "data:", "mailto:")):
        return None
    if lower.startswith("file://"):
        parsed = urllib.parse.urlparse(target)
        if parsed.netloc not in ("", "localhost"):
            return None
        return urllib.parse.unquote(parsed.path)
    return target


def extract_markdown_image_paths(text: str | None) -> list[str]:
    if not isinstance(text, str) or "![" not in text:
        return []
    paths: list[str] = []
    for match in _MARKDOWN_IMAGE_RE.finditer(text):
        parsed = _parse_markdown_target(match.group(1))
        if parsed:
            paths.append(parsed)
    return paths


def extract_file_uri_image_paths(text: str | None) -> list[str]:
    if not isinstance(text, str) or "file://" not in text.lower():
        return []
    paths: list[str] = []
    for match in _FILE_LINK_RE.finditer(text):
        parsed = _parse_markdown_target(match.group(1))
        if parsed and Path(parsed).suffix.lower() in _IMAGE_EXTENSIONS:
            paths.append(parsed)
    return paths


def snapshot_brain_images(brain_dir: Path | None) -> dict[str, tuple[int, int]]:
    if brain_dir is None or not brain_dir.is_dir():
        return {}
    snap: dict[str, tuple[int, int]] = {}
    try:
        with os.scandir(brain_dir) as entries:
            for entry in entries:
                if entry.name.startswith("."):
                    continue
                if Path(entry.name).suffix.lower() not in _IMAGE_EXTENSIONS:
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if stat.S_ISREG(info.st_mode):
                    snap[entry.name] = (info.st_mtime_ns, info.st_size)
    except OSError:
        return {}
    return snap


def _new_brain_image_paths(
    brain_dir: Path | None,
    before_snapshot: dict[str, tuple[int, int]] | None,
) -> list[Path]:
    if brain_dir is None or not brain_dir.is_dir():
        return []
    prior = before_snapshot or {}
    current = snapshot_brain_images(brain_dir)
    changed = [
        (meta[0], name)
        for name, meta in current.items()
        if prior.get(name) != meta
    ]
    changed.sort()
    return [brain_dir / name for _, name in changed]


def _allowed_roots(
    workspace: str | Path | None,
    brain_dir: Path | None,
    profile_home: str | Path | None,
) -> tuple[list[Path], Path | None]:
    roots: list[Path] = []
    resolved_brain: Path | None = None
    if brain_dir is not None:
        try:
            if brain_dir.is_dir():
                resolved_brain = brain_dir.resolve()
                roots.append(resolved_brain)
        except OSError:
            pass
    for candidate in (workspace, (Path(profile_home) / "workspace") if profile_home else None):
        if not candidate:
            continue
        try:
            path = Path(candidate)
            if path.is_dir():
                resolved = path.resolve()
                if resolved not in roots:
                    roots.append(resolved)
        except OSError:
            continue
    return roots, resolved_brain


def _is_within_allowed_roots(resolved: Path, roots: list[Path], brain_root: Path | None) -> bool:
    for root in roots:
        if not resolved.is_relative_to(root):
            continue
        if brain_root is not None and root == brain_root:
            rel = resolved.relative_to(brain_root)
            if any(part.startswith(".") for part in rel.parts):
                return False
        return True
    return False


def _read_confined_image(
    raw_path: str | Path,
    *,
    workspace: str | Path | None,
    roots: list[Path],
    brain_root: Path | None,
) -> bytes | None:
    if not roots:
        return None
    candidate = Path(raw_path)
    if not candidate.is_absolute():
        if not workspace:
            return None
        candidate = Path(workspace) / candidate
    try:
        # Reject symlinks directly on the leaf before resolving parent directories.
        leaf_stat = os.lstat(candidate)
        if not stat.S_ISREG(leaf_stat.st_mode):
            return None
        resolved = candidate.resolve(strict=True)
    except OSError:
        return None
    if not _is_within_allowed_roots(resolved, roots, brain_root):
        return None
    try:
        fd = os.open(resolved, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except OSError:
        return None
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size <= 0 or info.st_size > IMAGE_LIMIT:
            os.close(fd)
            return None
        with os.fdopen(fd, "rb") as handle:
            data = handle.read(IMAGE_LIMIT + 1)
    except OSError:
        return None
    if not data or len(data) > IMAGE_LIMIT or not is_raster_image(data):
        return None
    return data


def _write_local_stage(home: Path, data: bytes) -> str | None:
    directory = home / "riptide-generated-images"
    try:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        ref = str(uuid.uuid4())
        path = directory / ref
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
        except OSError:
            path.unlink(missing_ok=True)
            raise
        return ref
    except OSError:
        return None


def stage_image_bytes(
    data: bytes,
    *,
    profile_home: str | Path | None = None,
    stager: Callable[[bytes], str | None] | None = None,
) -> str | None:
    if not isinstance(data, (bytes, bytearray)):
        return None
    raw = bytes(data)
    if not raw or len(raw) > IMAGE_LIMIT or not is_raster_image(raw):
        return None
    if stager is not None:
        return stager(raw)
    try:
        from agent.riptide_generated_image import stage_image  # type: ignore[import-not-found]

        encoded = base64.b64encode(raw).decode("ascii")
        return stage_image({"result": encoded}, None)
    except ImportError:
        pass
    except Exception:
        return None
    if profile_home:
        return _write_local_stage(Path(profile_home), raw)
    return None


def _decode_inline_image(encoded: str) -> bytes | None:
    if not isinstance(encoded, str) or not encoded:
        return None
    if len(encoded) > (IMAGE_LIMIT + 2) // 3 * 4:
        return None
    try:
        data = base64.b64decode(encoded, validate=True)
    except (ValueError, binascii.Error):
        return None
    if not data or len(data) > IMAGE_LIMIT or not is_raster_image(data):
        return None
    return data


def collect_and_stage_turn_images(
    *,
    text: str | None,
    inline_images: Sequence[str] = (),
    workspace: str | Path | None = None,
    brain_dir: Path | None = None,
    before_brain_snapshot: dict[str, tuple[int, int]] | None = None,
    profile_home: str | Path | None = None,
    stager: Callable[[bytes], str | None] | None = None,
) -> list[str]:
    """Discover and stage generated images from an Antigravity ACP turn."""
    staged: list[str] = []
    seen_digests: set[str] = set()

    def _try_stage(data: bytes | None) -> None:
        if data is None or len(staged) >= MAX_STAGED_IMAGES_PER_TURN:
            return
        digest = hashlib.sha256(data).hexdigest()
        if digest in seen_digests:
            return
        ref = stage_image_bytes(data, profile_home=profile_home, stager=stager)
        if ref:
            seen_digests.add(digest)
            staged.append(ref)

    for encoded in inline_images or ():
        _try_stage(_decode_inline_image(encoded))

    roots, brain_root = _allowed_roots(workspace, brain_dir, profile_home)

    for raw_path in extract_markdown_image_paths(text):
        data = _read_confined_image(raw_path, workspace=workspace, roots=roots, brain_root=brain_root)
        _try_stage(data)

    # Fall back to new brain-directory images only when the assistant did not explicitly
    # embed images in its reply (avoids surfacing discarded intermediate drafts).
    if not staged:
        for path in _new_brain_image_paths(brain_dir, before_brain_snapshot):
            data = _read_confined_image(path, workspace=workspace, roots=roots, brain_root=brain_root)
            _try_stage(data)

    if not staged:
        for raw_path in extract_file_uri_image_paths(text):
            data = _read_confined_image(raw_path, workspace=workspace, roots=roots, brain_root=brain_root)
            _try_stage(data)

    return staged
