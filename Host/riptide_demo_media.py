"""Private, bounded staged media storage for native Riptide inline demos.

Used by:
- `Host/riptide_ui_mcp.py` (`present_demo`) to validate and stage local HTML, SVG,
  MP4/MOV/WebM video, and poster image files into an owner-only per-workspace directory.
- `Host/ssh_acp.py` (`_riptide/media/read`) to stream staged assets to Riptide iOS
  in bounded 512 KiB base64 chunks addressed strictly by random UUID.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import uuid

DEMO_MEDIA_CAPABILITY = "riptide.app/demo-media"
READ_MEDIA_METHOD = "_riptide/media/read"

MEDIA_CHUNK_SIZE = 512 * 1024
MAX_HTML_BYTES = 4 * 1024 * 1024
MAX_SVG_BYTES = 2 * 1024 * 1024
MAX_VIDEO_BYTES = 32 * 1024 * 1024
MAX_IMAGE_BYTES = 8 * 1024 * 1024
MAX_STORE_BYTES = 512 * 1024 * 1024
MAX_BUNDLED_ASSET_BYTES = 2 * 1024 * 1024

SIZE_LIMITS = {
    "html": MAX_HTML_BYTES,
    "svg": MAX_SVG_BYTES,
    "video": MAX_VIDEO_BYTES,
    "image": MAX_IMAGE_BYTES,
}

ASSET_ID_RE = re.compile(r"^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$")

_FORBIDDEN_PATH_PARTS = frozenset({".ssh", ".gnupg", ".aws", ".kube", ".git"})

_INLINE_ASSET_MIMES = {
    ".svg": "image/svg+xml",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
    ".gif": "image/gif",
    ".woff2": "font/woff2",
}

_STYLESHEET_TAG_RE = re.compile(
    r"""<link\b(?=[^>]*\brel\s*=\s*["']?stylesheet["']?)(?=[^>]*\bhref\s*=\s*(["'])([^"']+)\1)[^>]*>""",
    re.IGNORECASE,
)
_SCRIPT_SRC_RE = re.compile(
    r"""<script\b([^>]*?)\bsrc\s*=\s*(["'])([^"']+)\2([^>]*)>\s*</script>""",
    re.IGNORECASE,
)
_IMG_SRC_RE = re.compile(
    r"""(<img\b[^>]*?\bsrc\s*=\s*)(["'])([^"']+)\2""",
    re.IGNORECASE,
)
_CLOSING_STYLE_RE = re.compile(r"</(style)", re.IGNORECASE)
_CLOSING_SCRIPT_RE = re.compile(r"</(script)", re.IGNORECASE)


def valid_asset_id(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    cleaned = value.strip().lower()
    return cleaned if ASSET_ID_RE.fullmatch(cleaned) else None


def default_media_dir(workspace: str | Path | None = None, *, home: str | Path | None = None) -> Path:
    """Return a deterministic owner-only staging directory for a workspace."""
    if workspace is None and os.environ.get("CODEX_HOME"):
        codex_home = Path(os.environ["CODEX_HOME"]).expanduser()
        if codex_home.is_absolute():
            return codex_home / "riptide-demos"
    xdg_state = os.environ.get("XDG_STATE_HOME")
    if xdg_state and Path(xdg_state).is_absolute():
        state_root = Path(xdg_state)
    else:
        base_home = Path(home) if home is not None else Path.home()
        state_root = base_home / ".local" / "state"
    root = state_root / "riptide" / "demo-media"
    if workspace:
        try:
            key = str(Path(workspace).resolve())
        except OSError:
            key = str(workspace)
        digest = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
        return root / digest
    return root / "default"


def _ensure_private_dir(directory: Path) -> Path:
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        os.chmod(directory, 0o700)
    except OSError:
        pass
    return directory


def allowed_source_roots(workspace: str | Path | None = None, *, home: str | Path | None = None) -> list[Path]:
    """Return resolved roots from which `present_demo` may stage local demo files.

    Strictly confined to the active `--workspace` plus that profile's own `demo-staging`
    subdirectory (failing closed when `--workspace` is absent). Never admits sibling
    `~/.hermes/*` profiles or shared `/tmp`.
    """
    if not workspace:
        return []
    ws_path = Path(workspace).expanduser()
    try:
        if not ws_path.is_dir():
            return []
        ws_resolved = ws_path.resolve()
    except OSError:
        return []

    roots: list[Path] = [ws_resolved]
    # Profile layout: <hermes_home>/profiles/<slug>/workspace -> allow sibling <slug>/demo-staging ONLY.
    profile_staging: Path | None = None
    if ws_resolved.name == "workspace" and ws_resolved.parent.is_dir():
        profile_staging = ws_resolved.parent / "demo-staging"
    else:
        profile_staging = ws_resolved / "demo-staging"
    if profile_staging is not None:
        try:
            if not profile_staging.is_symlink() and profile_staging.is_dir():
                staging_resolved = profile_staging.resolve()
                expected_parent = ws_resolved.parent if ws_resolved.name == "workspace" else ws_resolved
                if staging_resolved.is_relative_to(expected_parent) and staging_resolved not in roots:
                    roots.append(staging_resolved)
        except OSError:
            pass
    return roots


def _has_forbidden_component(path: Path) -> bool:
    for part in path.parts:
        if part in _FORBIDDEN_PATH_PARTS:
            return True
    name = path.name.lower()
    if name == ".env" or name.startswith(".env."):
        return True
    return False


def _read_regular_file(path: Path, limit: int) -> bytes:
    try:
        leaf_stat = os.lstat(path)
    except OSError as exc:
        raise ValueError(f"Demo file not found or unreadable: {path}") from exc
    if not stat.S_ISREG(leaf_stat.st_mode):
        raise ValueError("Demo path must be a regular file (symlinks and directories are not allowed).")
    resolved = path.resolve(strict=True)
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(resolved, flags)
    except OSError as exc:
        raise ValueError(f"Could not open demo file: {path}") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            os.close(fd)
            raise ValueError("Demo path must be a regular file.")
        if info.st_size <= 0:
            os.close(fd)
            raise ValueError("Demo file is empty.")
        if info.st_size > limit:
            os.close(fd)
            raise ValueError(f"Demo file exceeds the {limit // (1024 * 1024)} MiB limit.")
        with os.fdopen(fd, "rb") as handle:
            data = handle.read(limit + 1)
    except ValueError:
        raise
    except OSError as exc:
        raise ValueError(f"Failed reading demo file: {path}") from exc
    if not data or len(data) > limit:
        raise ValueError(f"Demo file exceeds the {limit // (1024 * 1024)} MiB limit.")
    return data


def _resolve_confined_path(raw_path: str | Path, *, workspace: str | Path | None = None,
                           home: str | Path | None = None) -> Path:
    if not isinstance(raw_path, (str, Path)):
        raise ValueError("`path` must be a file path string.")
    text = str(raw_path).strip()
    if not text or "\x00" in text:
        raise ValueError("`path` must be a non-empty file path.")
    candidate = Path(text).expanduser()
    if not candidate.is_absolute():
        if not workspace:
            raise ValueError("Relative demo paths require a configured workspace.")
        candidate = Path(workspace) / candidate
    if _has_forbidden_component(candidate):
        raise ValueError("Demo path points to a restricted location.")
    try:
        leaf_stat = os.lstat(candidate)
    except OSError as exc:
        raise ValueError(f"Demo file does not exist: {text}") from exc
    if not stat.S_ISREG(leaf_stat.st_mode):
        raise ValueError("Demo path must point to a regular file (symlinks are not permitted).")
    resolved = candidate.resolve(strict=True)
    if _has_forbidden_component(resolved):
        raise ValueError("Demo path resolves to a restricted location.")
    if not workspace:
        raise ValueError("Demo file staging requires a configured workspace.")
    roots = allowed_source_roots(workspace, home=home)
    if not roots or not any(resolved.is_relative_to(root) for root in roots):
        raise ValueError(
            "Demo file must live inside the active workspace or profile demo-staging directory."
        )
    return resolved


def detect_media_mime(kind: str, data: bytes, filename: str = "") -> str:
    """Validate content magic bytes / UTF-8 structure and return canonical MIME type."""
    ext = Path(filename).suffix.lower() if filename else ""
    if kind == "video":
        if len(data) >= 12 and data[4:8] == b"ftyp":
            brand = data[8:12]
            if ext == ".mov" or brand == b"qt  ":
                return "video/quicktime"
            return "video/mp4"
        if data.startswith(b"\x1a\x45\xdf\xa3"):
            return "video/webm"
        raise ValueError("Unsupported video format; expected an MP4, M4V, MOV, or WebM file.")
    if kind == "image":
        if data.startswith(b"\x89PNG\r\n\x1a\n"):
            return "image/png"
        if data.startswith(b"\xff\xd8\xff"):
            return "image/jpeg"
        if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
            return "image/webp"
        raise ValueError("Unsupported poster image format; expected PNG, JPEG, or WebP.")
    if kind == "svg":
        if b"\x00" in data:
            raise ValueError("SVG content must be valid UTF-8 text.")
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ValueError("SVG content must be valid UTF-8 text.") from exc
        if "<svg" not in text.lower():
            raise ValueError("SVG content must contain an <svg> element.")
        return "image/svg+xml"
    if kind == "html":
        if b"\x00" in data:
            raise ValueError("HTML content must be valid UTF-8 text.")
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ValueError("HTML content must be valid UTF-8 text.") from exc
        if not text.strip():
            raise ValueError("HTML content is empty.")
        return "text/html"
    raise ValueError(f"Unsupported demo media kind: {kind!r}.")


def _safe_relative_sibling(base_dir: Path, raw_ref: str) -> Path | None:
    ref = raw_ref.strip()
    if not ref or ref.startswith(("/", "#", "http://", "https://", "//", "data:", "blob:", "mailto:", "javascript:")):
        return None
    clean_ref = ref.split("?", 1)[0].split("#", 1)[0]
    if not clean_ref or ".." in Path(clean_ref).parts:
        return None
    candidate = base_dir / clean_ref
    try:
        leaf = os.lstat(candidate)
        if not stat.S_ISREG(leaf.st_mode):
            return None
        resolved = candidate.resolve(strict=True)
    except OSError:
        return None
    if not resolved.is_relative_to(base_dir) or _has_forbidden_component(resolved):
        return None
    return resolved


def bundle_relative_html_assets(html_text: str, base_dir: Path, *, max_bytes: int = MAX_HTML_BYTES) -> str:
    """Safely inline local sibling CSS, JS, and images referenced by relative paths."""
    resolved_base = base_dir.resolve()
    budget = [max_bytes - len(html_text.encode("utf-8"))]
    if budget[0] <= 0:
        return html_text

    def _read_sibling(path: Path, limit: int) -> bytes | None:
        cap = min(limit, MAX_BUNDLED_ASSET_BYTES)
        if cap <= 0:
            return None
        try:
            return _read_regular_file(path, cap)
        except ValueError:
            return None

    def replace_css(match: re.Match[str]) -> str:
        sibling = _safe_relative_sibling(resolved_base, match.group(2))
        if sibling is None or sibling.suffix.lower() != ".css":
            return match.group(0)
        raw = _read_sibling(sibling, budget[0])
        if raw is None or b"\x00" in raw:
            return match.group(0)
        try:
            css = _CLOSING_STYLE_RE.sub(lambda m: f"<\\/{m.group(1)}", raw.decode("utf-8"))
        except UnicodeDecodeError:
            return match.group(0)
        budget[0] -= len(raw)
        return f"<style>\n{css}\n</style>"

    def replace_js(match: re.Match[str]) -> str:
        before_attrs, _, ref, after_attrs = match.groups()
        sibling = _safe_relative_sibling(resolved_base, ref)
        if sibling is None or sibling.suffix.lower() not in (".js", ".mjs"):
            return match.group(0)
        raw = _read_sibling(sibling, budget[0])
        if raw is None or b"\x00" in raw:
            return match.group(0)
        try:
            js = _CLOSING_SCRIPT_RE.sub(lambda m: f"<\\/{m.group(1)}", raw.decode("utf-8"))
        except UnicodeDecodeError:
            return match.group(0)
        budget[0] -= len(raw)
        attrs = f"{before_attrs} {after_attrs}".strip()
        open_tag = f"<script {attrs}>" if attrs else "<script>"
        return f"{open_tag}\n{js}\n</script>"

    def replace_img(match: re.Match[str]) -> str:
        prefix, quote, ref = match.groups()
        sibling = _safe_relative_sibling(resolved_base, ref)
        if sibling is None:
            return match.group(0)
        mime = _INLINE_ASSET_MIMES.get(sibling.suffix.lower())
        if mime is None:
            return match.group(0)
        raw = _read_sibling(sibling, (budget[0] * 3) // 4)
        if raw is None:
            return match.group(0)
        encoded = base64.b64encode(raw).decode("ascii")
        budget[0] -= len(encoded)
        return f"{prefix}{quote}data:{mime};base64,{encoded}{quote}"

    bundled = _STYLESHEET_TAG_RE.sub(replace_css, html_text)
    bundled = _SCRIPT_SRC_RE.sub(replace_js, bundled)
    bundled = _IMG_SRC_RE.sub(replace_img, bundled)
    if len(bundled.encode("utf-8")) > max_bytes:
        return html_text
    return bundled


def _prune_store(directory: Path, *, max_bytes: int = MAX_STORE_BYTES) -> None:
    entries: list[tuple[int, int, Path]] = []
    total = 0
    try:
        with os.scandir(directory) as it:
            for entry in it:
                if not entry.name.endswith(".bin"):
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if not stat.S_ISREG(info.st_mode):
                    continue
                total += info.st_size
                entries.append((info.st_mtime_ns, info.st_size, Path(entry.path)))
    except OSError:
        return
    if total <= max_bytes:
        return
    entries.sort()
    for _, size, bin_path in entries:
        if total <= max_bytes:
            break
        try:
            bin_path.unlink(missing_ok=True)
            bin_path.with_suffix(".json").unlink(missing_ok=True)
            total -= size
        except OSError:
            continue


def stage_media_bytes(data: bytes, *, kind: str, media_dir: str | Path, filename: str = "") -> dict:
    """Validate and atomically store raw media bytes under a fresh UUID."""
    if kind not in SIZE_LIMITS:
        raise ValueError(f"Unsupported demo media kind: {kind!r}.")
    limit = SIZE_LIMITS[kind]
    raw = bytes(data)
    if not raw:
        raise ValueError("Demo media content is empty.")
    if len(raw) > limit:
        raise ValueError(f"Demo {kind} exceeds the {limit // (1024 * 1024)} MiB limit.")
    mime_type = detect_media_mime(kind, raw, filename=filename)
    digest = hashlib.sha256(raw).hexdigest()
    asset_id = str(uuid.uuid4())

    directory = _ensure_private_dir(Path(media_dir))
    bin_path = directory / f"{asset_id}.bin"
    meta_path = directory / f"{asset_id}.json"
    meta = {
        "assetId": asset_id,
        "kind": kind,
        "mimeType": mime_type,
        "size": len(raw),
        "sha256": digest,
    }
    try:
        fd = os.open(bin_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(raw)
        meta_fd = os.open(meta_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(meta_fd, "w", encoding="utf-8") as handle:
            json.dump(meta, handle, separators=(",", ":"))
    except OSError as exc:
        bin_path.unlink(missing_ok=True)
        meta_path.unlink(missing_ok=True)
        raise ValueError("Could not stage demo media on the host.") from exc

    _prune_store(directory)
    return {
        "asset_id": asset_id,
        "mime_type": mime_type,
        "byte_size": len(raw),
        "sha256": digest,
    }


def stage_media_file(raw_path: str | Path, *, kind: str, media_dir: str | Path,
                     workspace: str | Path | None = None, home: str | Path | None = None) -> dict:
    """Validate, optionally bundle relative HTML assets, and stage a local file."""
    if kind not in SIZE_LIMITS:
        raise ValueError(f"Unsupported demo media kind: {kind!r}.")
    resolved = _resolve_confined_path(raw_path, workspace=workspace, home=home)
    raw = _read_regular_file(resolved, SIZE_LIMITS[kind])
    if kind == "html":
        detect_media_mime("html", raw, filename=resolved.name)
        bundled = bundle_relative_html_assets(raw.decode("utf-8"), resolved.parent, max_bytes=MAX_HTML_BYTES)
        raw = bundled.encode("utf-8")
    return stage_media_bytes(raw, kind=kind, media_dir=media_dir, filename=resolved.name)


def read_media_chunk(media_dir: str | Path, asset_id: str, offset: int) -> dict:
    """Read one bounded 512 KiB chunk of a staged demo asset."""
    ref = valid_asset_id(asset_id)
    if ref is None:
        raise ValueError("Invalid asset ID.")
    if type(offset) is not int or offset < 0 or offset >= MAX_VIDEO_BYTES or offset % MEDIA_CHUNK_SIZE != 0:
        raise ValueError("Invalid media read offset.")
    directory = Path(media_dir)
    bin_path = directory / f"{ref}.bin"
    meta_path = directory / f"{ref}.json"

    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        meta_fd = os.open(meta_path, flags)
        with os.fdopen(meta_fd, "r", encoding="utf-8") as handle:
            meta = json.load(handle)
    except (OSError, ValueError) as exc:
        raise ValueError("Demo asset metadata unavailable.") from exc
    if not isinstance(meta, dict):
        raise ValueError("Corrupt demo asset metadata.")
    mime_type = meta.get("mimeType")
    sha256 = meta.get("sha256")
    if not isinstance(mime_type, str) or not isinstance(sha256, str):
        raise ValueError("Corrupt demo asset metadata.")

    try:
        fd = os.open(bin_path, flags)
    except OSError as exc:
        raise ValueError("Demo asset not found.") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size <= 0 or info.st_size > MAX_VIDEO_BYTES:
            os.close(fd)
            raise ValueError("Demo asset is invalid or exceeds size limit.")
        if offset >= info.st_size:
            os.close(fd)
            raise ValueError("Offset past end of demo asset.")
        with os.fdopen(fd, "rb") as handle:
            handle.seek(offset)
            chunk = handle.read(MEDIA_CHUNK_SIZE)
    except ValueError:
        raise
    except OSError as exc:
        raise ValueError("Failed reading demo asset.") from exc

    if not chunk:
        raise ValueError("Empty demo media chunk.")
    done = offset + len(chunk) >= info.st_size
    return {
        "data": base64.b64encode(chunk).decode("ascii"),
        "mimeType": mime_type,
        "size": info.st_size,
        "sha256": sha256,
        "done": done,
    }
