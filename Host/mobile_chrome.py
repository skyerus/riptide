"""Phone-sized view of the leased Chrome tab. Only fixed browser actions cross SSH."""

import asyncio
import base64
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import contextlib
import io
import json
import re
import secrets
import time
from urllib.parse import urlsplit

import websockets
import websockets.exceptions

try:
    from PIL import Image, ImageChops, features
    if not features.check("webp") or not hasattr(Image, "Resampling"):
        Image = ImageChops = None
except ImportError:
    Image = ImageChops = None

from hermes_browser_webrtc import sanitize_navigation_url


class ChromeError(Exception):
    pass


class DialogPending(ChromeError):
    """The website paused the current command for an explicit user decision."""


def debug_endpoint(profile):
    port, path = (profile / "DevToolsActivePort").read_text().splitlines()
    if not (re.fullmatch(r"[0-9]{1,5}", port) and 0 < int(port) <= 65535
            and re.fullmatch(r"/devtools/browser/[0-9a-fA-F-]+", path)):
        raise ChromeError("Invalid Chrome endpoint")
    return f"ws://127.0.0.1:{port}{path}"


def viewport_size(viewport):
    width, height = viewport.get("width"), viewport.get("height")
    if type(width) is not int or type(height) is not int:
        raise ChromeError("Invalid viewport")
    return max(240, min(width, 1200)), max(160, min(height, 1400))


# Run only in an isolated world. Never read the contents of an input or expose a
# script bridge to the website. A focus change invalidates queued keyboard input.
FOCUS = """(() => {
    let field = document.activeElement;
    while (field) {
        const next = field.shadowRoot?.activeElement ||
            (field.tagName === 'IFRAME' && field.contentDocument?.activeElement);
        if (!next) break;
        field = next;
    }
    const kind = field?.isContentEditable ? 'textarea' : field?.type;
    if (field !== globalThis.lastField || kind !== globalThis.lastKind) {
        globalThis.lastField = field;
        globalThis.lastKind = kind;
        globalThis.focusID = Math.random().toString(36).slice(2);
    }
    if (!field || field.disabled || field.readOnly) return null;
    if (!['text','search','email','tel','url','password','number','textarea'].includes(kind)) return null;
    return {kind, token: globalThis.focusID, label: (field.placeholder || '').slice(0, 60)};
})()"""

# Event-driven isolated-world observer for focus, visibility, and title changes.
# Uses Runtime.addBinding scoped strictly to the RiptideKeyboard isolated world
# so zero properties or bridges are ever visible to the webpage's main world.
FOCUS_OBSERVER = """(() => {
    if (globalThis.__riptideInstalled) return;
    globalThis.__riptideInstalled = true;
    const kinds = new Set(['text','search','email','tel','url','password','number','textarea']);
    let fieldObs = null;
    let observedField = null;
    let lastPayload = '';
    const readFocus = () => {
        let field = document.activeElement;
        while (field) {
            const next = field.shadowRoot?.activeElement ||
                (field.tagName === 'IFRAME' && field.contentDocument?.activeElement);
            if (!next) break;
            field = next;
        }
        const kind = field?.isContentEditable ? 'textarea' : field?.type;
        if (field !== globalThis.lastField || kind !== globalThis.lastKind) {
            globalThis.lastField = field;
            globalThis.lastKind = kind;
            globalThis.focusID = Math.random().toString(36).slice(2);
        }
        if (field !== observedField) {
            if (fieldObs) { fieldObs.disconnect(); fieldObs = null; }
            observedField = field;
            if (field && field.nodeType === 1) {
                fieldObs = new MutationObserver(emit);
                fieldObs.observe(field, {attributes: true, attributeFilter: ['type', 'disabled', 'readonly']});
            }
        }
        if (!field || field.disabled || field.readOnly) return null;
        if (!kinds.has(kind)) return null;
        return {kind, token: globalThis.focusID, label: (field.placeholder || '').slice(0, 60)};
    };
    const emit = () => {
        if (typeof globalThis.__riptideFocus !== 'function') return;
        const payload = JSON.stringify({
            focused: readFocus(),
            hidden: Boolean(document.hidden),
            title: (document.title || '').slice(0, 256),
        });
        if (payload !== lastPayload) {
            lastPayload = payload;
            globalThis.__riptideFocus(payload);
        }
    };
    let titleObs = null;
    const watchTitle = () => {
        const el = document.querySelector('title');
        if (!el) return;
        if (titleObs) titleObs.disconnect();
        titleObs = new MutationObserver(emit);
        titleObs.observe(el, {childList: true, characterData: true, subtree: true});
    };
    const attach = () => {
        watchTitle();
        if (document.head) {
            new MutationObserver(() => { watchTitle(); emit(); }).observe(document.head, {childList: true});
        }
        emit();
    };
    window.addEventListener('focusin', emit, true);
    window.addEventListener('focusout', () => setTimeout(emit, 0), true);
    document.addEventListener('visibilitychange', emit, true);
    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', attach, {once: true});
    } else {
        attach();
    }
})()"""

KEYS = {
    "BackSpace": ("Backspace", 8), "Return": ("Enter", 13),
    "Tab": ("Tab", 9), "Escape": ("Escape", 27),
    "Left": ("ArrowLeft", 37), "Right": ("ArrowRight", 39),
}


def _align_rect(x0, y0, x1, y1, width, height):
    return (
        max(0, (x0 // 4) * 4),
        max(0, (y0 // 4) * 4),
        min(width, ((x1 + 3) // 4) * 4),
        min(height, ((y1 + 3) // 4) * 4),
    )


_SCROLL_DIFF_LUT = [0 if i <= 16 else 255 for i in range(256)]


def _detect_scroll_band_fuzzy(prev_img, curr_img, width, height):
    """Fast 8px-strip SAD vertical scroll detector for fractional/sub-pixel touch scrolls."""
    if height < 64 or width < 32:
        return 0, 0, 0
    # Crop out overlay scrollbar on the right edge (last 20px) and downsample to 8xH grayscale.
    inner_w = max(16, width - 24)
    p_strip = prev_img.crop((8, 0, inner_w, height)).convert("L").resize((8, height), Image.Resampling.BILINEAR).tobytes()
    c_strip = curr_img.crop((8, 0, inner_w, height)).convert("L").resize((8, height), Image.Resampling.BILINEAR).tobytes()
    top = height // 5
    bot = (height * 4) // 5
    sample_rows = [top + ((bot - top) * i) // 16 for i in range(16)]
    max_s = min(320, height // 2)

    def score(dy):
        total = 0
        count = 0
        for y in sample_rows:
            py = y + dy
            if 0 <= py < height:
                ci = y * 8
                pi = py * 8
                for k in range(8):
                    d = c_strip[ci + k] - p_strip[pi + k]
                    total += d if d >= 0 else -d
                count += 8
        return total / count if count else 999.0

    s0 = score(0)
    if s0 < 2.0:
        return 0, 0, 0
    best_dy, best_s = 0, s0
    for dy in range(-max_s, max_s + 1, 4):
        if dy == 0:
            continue
        s = score(dy)
        if s < best_s:
            best_s, best_dy = s, dy
    if best_dy != 0:
        for dy in range(max(-max_s, best_dy - 3), min(max_s, best_dy + 4)):
            s = score(dy)
            if s < best_s:
                best_s, best_dy = s, dy
    if best_dy != 0 and best_s < 8.0 and best_s < s0 * 0.4:
        return best_dy, 0, height
    return 0, 0, 0


def _detect_scroll_band(prev_bytes, curr_bytes, width, height, hint_dy=0):
    """O(H) exact row-hash scroll detector on lossless RGB frames. Returns (dy, y_top, y_bot)."""
    stride = width * 3
    x0 = (width // 12) * 3
    x1 = (width - width // 12) * 3
    span = x1 - x0
    if span < 48 or height < 32:
        return 0, 0, 0
    span_px = span // 3
    mid = span // 2

    best_dy = 0
    # Fast path: during continuous scrolling, velocity stays near hint_dy (±6 px).
    # Pick the candidate with the highest exact row matches (requiring >= 80% agreement).
    if hint_dy != 0:
        sample_rows = []
        step = max(4, (height * 3) // 80)
        for y in range(height // 6, (height * 5) // 6, step):
            off = y * stride
            row = curr_bytes[off + x0 : off + x1]
            px = row[:3]
            if row[mid : mid + 3] == px and row[-3:] == px and row == px * span_px:
                continue
            if row == prev_bytes[off + x0 : off + x1]:
                continue
            sample_rows.append((y, row))
            if len(sample_rows) >= 14:
                break
        if len(sample_rows) >= 6:
            best_hits = 0
            min_hits = max(5, (len(sample_rows) * 4) // 5)
            for delta in (0, 1, -1, 2, -2, 3, -3, 4, -4, 5, -5, 6, -6):
                cand = hint_dy + delta
                if cand == 0 or abs(cand) >= height - 16:
                    continue
                hits = 0
                for y, row in sample_rows:
                    py = y + cand
                    if 0 <= py < height and row == prev_bytes[py * stride + x0 : py * stride + x1]:
                        hits += 1
                if hits > best_hits:
                    best_hits = hits
                    if hits >= min_hits:
                        best_dy = cand
                        if hits == len(sample_rows):
                            break

    if best_dy == 0:
        # Index every row in the middle 75% so both even and odd shifts match while keeping dict small.
        y_start = height // 8
        y_end = height - y_start
        prev_map = {}
        for y in range(y_start, y_end):
            off = y * stride
            row = prev_bytes[off + x0 : off + x1]
            px = row[:3]
            if row[mid : mid + 3] == px and row[-3:] == px and row == px * span_px:
                continue
            prev_map.setdefault(row, []).append(y)
        if not prev_map:
            return 0, 0, 0

        votes = Counter()
        for y in range(y_start, y_end, 4):
            off = y * stride
            row = curr_bytes[off + x0 : off + x1]
            ys = prev_map.get(row)
            if not ys or y in ys:
                continue
            for py in ys:
                dy = py - y
                if dy != 0 and abs(dy) < height - 16:
                    votes[dy] += 1
        if not votes:
            return 0, 0, 0
        best_dy, count = votes.most_common(1)[0]
        if count < 4:
            return 0, 0, 0

    # Skip stationary top/bottom rows (sticky headers, sticky footers, static margins).
    # Rows identical between prev and curr never need to move.
    top = 0
    bot = height
    while top < height - 16:
        off = top * stride
        if curr_bytes[off + x0 : off + x1] == prev_bytes[off + x0 : off + x1]:
            top += 1
        else:
            break
    while bot > top + 16:
        off = (bot - 1) * stride
        if curr_bytes[off + x0 : off + x1] == prev_bytes[off + x0 : off + x1]:
            bot -= 1
        else:
            break
    return best_dy, top, bot


def _find_dirty_rects(diff_img):
    """Decompose an exact RGB diff image into minimal non-overlapping pixel rectangles."""
    width, height = diff_img.size
    lmask = diff_img.convert("L")
    gb = lmask.getbbox()
    if gb is None:
        return []
    gx0, gy0, gx1, gy1 = gb
    if (gx1 - gx0) * (gy1 - gy0) <= width * height * 0.08:
        return [_align_rect(gx0, gy0, gx1, gy1, width, height)]

    strips = []
    strip_h = 20
    y = gy0
    while y < gy1:
        y2 = min(gy1, y + strip_h)
        sb = lmask.crop((gx0, y, gx1, y2)).getbbox()
        if sb is not None:
            sx0, sy0, sx1, sy1 = gx0 + sb[0], y + sb[1], gx0 + sb[2], y + sb[3]
            if sx1 - sx0 > width * 0.35:
                r_split = max(sx0, width - 24)
                if r_split > sx0 + 16 and sx1 > r_split:
                    left = lmask.crop((sx0, sy0, r_split, sy1)).getbbox()
                    right = lmask.crop((r_split, sy0, sx1, sy1)).getbbox()
                    if left and right and (r_split + right[0]) - (sx0 + left[2]) > 24:
                        strips.append([sx0 + left[0], sy0 + left[1], sx0 + left[2], sy0 + left[3]])
                        strips.append([r_split + right[0], sy0 + right[1], r_split + right[2], sy0 + right[3]])
                        y = y2
                        continue
            strips.append([sx0, sy0, sx1, sy1])
        y = y2

    merged = []
    for rect in strips:
        placed = False
        for existing in merged:
            if rect[1] <= existing[3] + 12 and not (rect[2] < existing[0] - 16 or rect[0] > existing[2] + 16):
                ux0, uy0 = min(existing[0], rect[0]), min(existing[1], rect[1])
                ux1, uy1 = max(existing[2], rect[2]), max(existing[3], rect[3])
                u_area = (ux1 - ux0) * (uy1 - uy0)
                s_area = ((existing[2] - existing[0]) * (existing[3] - existing[1])
                          + (rect[2] - rect[0]) * (rect[3] - rect[1]))
                if u_area <= s_area * 1.3 + 2048:
                    existing[0], existing[1], existing[2], existing[3] = ux0, uy0, ux1, uy1
                    placed = True
                    break
        if not placed:
            merged.append(rect)

    return [_align_rect(r[0], r[1], r[2], r[3], width, height) for r in merged]


def _encode_webp_b64(img, quality=76):
    buf = io.BytesIO()
    img.save(buf, format="WEBP", quality=quality, method=0)
    return base64.b64encode(buf.getvalue()).decode("ascii")


def _union_bbox(a, b):
    if a is None:
        return b
    if b is None:
        return a
    return (min(a[0], b[0]), min(a[1], b[1]), max(a[2], b[2]), max(a[3], b[3]))


class FrameDeltaEncoder:
    """Encodes lossless Chrome screencast frames as Scroll-CopyRect + WebP dirty patches."""

    def __init__(self):
        self.prev_img = None
        self.prev_bytes = None
        self.prev_raw_b64 = None
        self.still_1x_ref = None
        self.unsharp_bbox = None
        self.unsharp_area = 0
        self.src_size = None
        self.last_dy = 0

    def reset(self):
        self.prev_img = None
        self.prev_bytes = None
        self.prev_raw_b64 = None
        self.still_1x_ref = None
        self.unsharp_bbox = None
        self.unsharp_area = 0
        self.src_size = None
        self.last_dy = 0

    def seed_still(self, still_b64):
        """Record a crisp 2x still as the current client canvas without forcing a 1x overwrite."""
        self.unsharp_bbox = None
        self.unsharp_area = 0
        self.still_1x_ref = None
        if Image is None:
            return
        with contextlib.suppress(Exception):
            img = Image.open(io.BytesIO(base64.b64decode(still_b64))).convert("RGB")
            self.still_1x_ref = img

    def encode_screencast(self, b64_data):
        """Return a dict of viewport_frame fields, or None if visually unchanged."""
        if b64_data == self.prev_raw_b64:
            return None
        if Image is None:
            self.prev_raw_b64 = b64_data
            return {"data": b64_data}

        curr_img = Image.open(io.BytesIO(base64.b64decode(b64_data))).convert("RGB")
        curr_bytes = curr_img.tobytes()
        width, height = curr_img.size
        self.prev_raw_b64 = b64_data
        self.src_size = (width, height)

        # First screencast paint after a 2x still: silently adopt it as our 1x diff
        # baseline if it matches the still, preserving the crisp 2x canvas on iOS.
        if self.prev_img is None and self.still_1x_ref is not None:
            ref_1x = self.still_1x_ref
            self.still_1x_ref = None
            hw, hh = max(1, width // 2), max(1, height // 2)
            ref_half = ref_1x.resize((hw, hh), Image.Resampling.BOX)
            curr_half = curr_img.resize((hw, hh), Image.Resampling.BOX)
            hist = ImageChops.difference(ref_half, curr_half).convert("L").histogram()
            if sum(hist[28:]) < hw * hh * 0.02:
                self.prev_img = curr_img
                self.prev_bytes = curr_bytes
                return None

        if self.prev_img is None or self.prev_img.size != (width, height):
            self.prev_img = curr_img
            self.prev_bytes = curr_bytes
            self.unsharp_bbox = (0, 0, width, height)
            self.unsharp_area = width * height
            return {"data": _encode_webp_b64(curr_img, quality=68), "width": width, "height": height}

        if curr_bytes == self.prev_bytes:
            return None

        diff0 = ImageChops.difference(self.prev_img, curr_img)
        gb = diff0.getbbox()
        if gb is None:
            return None

        dy, y_top, y_bot = 0, 0, height
        diff = diff0
        shifted = None
        if (gb[2] - gb[0]) * (gb[3] - gb[1]) > width * height * 0.14:
            dy, y_top, y_bot = _detect_scroll_band(self.prev_bytes, curr_bytes, width, height, hint_dy=self.last_dy)
            if dy == 0:
                dy, y_top, y_bot = _detect_scroll_band_fuzzy(self.prev_img, curr_img, width, height)
            if dy != 0:
                bh = y_bot - y_top
                if abs(dy) < bh:
                    shifted = self.prev_img.copy()
                    if dy > 0:
                        shifted.paste(self.prev_img.crop((0, y_top + dy, width, y_bot)), (0, y_top))
                    else:
                        shifted.paste(self.prev_img.crop((0, y_top, width, y_bot + dy)), (0, y_top - dy))
                else:
                    dy = 0
                    shifted = None

        self.last_dy = dy
        if dy != 0 and shifted is not None:
            # A fractional touch scroll (e.g. 11.5px) shifts anti-aliased glyph edges
            # vertically by <= 0.5px. A 1D vertical 3-row min/max envelope using C
            # ImageChops.lighter/darker (~0.3ms) is invariant to vertical sub-pixel
            # anti-aliasing at any contrast while catching real sticky/new content.
            sh_l = shifted.convert("L")
            cu_l = curr_img.convert("L")
            sh_up = ImageChops.offset(sh_l, 0, -1)
            sh_dn = ImageChops.offset(sh_l, 0, 1)
            env_max = ImageChops.lighter(sh_l, ImageChops.lighter(sh_up, sh_dn))
            env_min = ImageChops.darker(sh_l, ImageChops.darker(sh_up, sh_dn))
            hi = ImageChops.subtract(cu_l, env_max)
            lo = ImageChops.subtract(env_min, cu_l)
            real_diff = ImageChops.lighter(hi, lo).point(_SCROLL_DIFF_LUT)
            rects = _find_dirty_rects(real_diff)
            # Ensure the newly exposed scroll strip is covered without sending duplicate overlapping patches.
            if dy > 0:
                strip = _align_rect(0, max(y_top, y_bot - dy - 2), width, y_bot, width, height)
            else:
                strip = _align_rect(0, y_top, width, min(y_bot, y_top - dy + 2), width, height)
            covered = any(
                r[0] <= strip[0] and r[1] <= strip[1] and r[2] >= strip[2] and r[3] >= strip[3]
                for r in rects
            )
            if not covered:
                merged = False
                for i, r in enumerate(rects):
                    if not (r[3] < strip[1] or r[1] > strip[3] or r[2] < strip[0] or r[0] > strip[2]):
                        rects[i] = (min(r[0], strip[0]), min(r[1], strip[1]), max(r[2], strip[2]), max(r[3], strip[3]))
                        merged = True
                        break
                if not merged:
                    rects.append(strip)
        else:
            rects = _find_dirty_rects(diff)
        self.prev_img = curr_img
        self.prev_bytes = curr_bytes

        if not rects and dy == 0:
            return None

        # Track ACTUAL dirty pixel area (not bloated bounding union of disjoint tiny rects
        # like a caret + scrollbar) so _sharpen skips caret blinks and scrollbar fades.
        if dy != 0 and self.unsharp_bbox is not None:
            ux0, uy0, ux1, uy1 = self.unsharp_bbox
            uy0 = max(0, min(height, uy0 - dy))
            uy1 = max(0, min(height, uy1 - dy))
            if uy1 > uy0:
                self.unsharp_bbox = (ux0, uy0, ux1, uy1)
            else:
                self.unsharp_bbox = None
                self.unsharp_area = 0
        for r in rects:
            area = (r[2] - r[0]) * (r[3] - r[1])
            # Ignore tiny overlay scrollbar/caret slivers (< 1% screen) for sharpen tracking.
            if area >= width * height * 0.01:
                self.unsharp_bbox = _union_bbox(self.unsharp_bbox, r)
                ub = self.unsharp_bbox
                bbox_area = (ub[2] - ub[0]) * (ub[3] - ub[1])
                self.unsharp_area = min(bbox_area, self.unsharp_area + area)

        dirty_area = sum((x1 - x0) * (y1 - y0) for x0, y0, x1, y1 in rects)
        if dirty_area > width * height * 0.65:
            return {"data": _encode_webp_b64(curr_img, quality=66), "width": width, "height": height}

        patches = [
            {"x": x0, "y": y0, "w": x1 - x0, "h": y1 - y0,
             "data": _encode_webp_b64(curr_img.crop((x0, y0, x1, y1)), quality=68)}
            for x0, y0, x1, y1 in rects
        ]
        payload = {"src_w": width, "src_h": height, "patches": patches}
        if dy != 0:
            payload["scroll_dy"] = dy
            if y_top > 0 or y_bot < height:
                payload["scroll_top"] = y_top
                payload["scroll_bottom"] = y_bot
        return payload

    def needs_sharpen(self):
        if self.unsharp_bbox is None or self.src_size is None:
            return False
        w, h = self.src_size
        return self.unsharp_area >= w * h * 0.025

    def encode_sharpen_still(self, still_b64):
        """Crop only the unsharp 2x region when smaller than 65% of the viewport."""
        unsharp = self.unsharp_bbox
        src_size = self.src_size
        self.unsharp_bbox = None
        self.unsharp_area = 0
        if Image is None or unsharp is None or src_size is None:
            return {"data": still_b64}
        sw, sh = src_size
        ux0, uy0, ux1, uy1 = unsharp
        if (ux1 - ux0) * (uy1 - uy0) >= sw * sh * 0.65:
            return {"data": still_b64}
        try:
            still_img = Image.open(io.BytesIO(base64.b64decode(still_b64))).convert("RGB")
            cw, ch = still_img.size
            sx, sy = cw / max(1, sw), ch / max(1, sh)
            cx0, cy0, cx1, cy1 = _align_rect(
                int(ux0 * sx), int(uy0 * sy), int((ux1 + 1) * sx), int((uy1 + 1) * sy), cw, ch,
            )
            if cx1 <= cx0 or cy1 <= cy0:
                return None
            return {
                "src_w": cw,
                "src_h": ch,
                "patches": [{
                    "x": cx0, "y": cy0, "w": cx1 - cx0, "h": cy1 - cy0,
                    "data": _encode_webp_b64(still_img.crop((cx0, cy0, cx1, cy1)), quality=84),
                }],
            }
        except Exception:
            return {"data": still_b64}


class MobileChrome:
    FRAME_MIN_INTERVAL = 1.0 / 60.0
    MAX_CACHED_TABS = 6  # RemoteBrowserFrameCompositor's per-connection limit

    def __init__(self, emit, *, delta=False):
        self.emit = emit
        self.delta = bool(delta and Image is not None)
        self.socket = self.reader = None
        self.sequence = 0
        self.pending = {}
        self._pending_sessions = {}
        self.session = self.target = self.world = None
        self.tabs = {}
        self.context = None
        self.viewport = None
        self._zoom_factor = 1.0
        self._main_frame_id = None
        self.touching = False
        self.touch_start = 0
        self._touch_size = None
        self.last_state = None
        self.lock = asyncio.Lock()
        self.changed = asyncio.Event()
        self.streaming = False
        self.frame_id = 0
        self.in_flight = set()
        self.latest = None
        self._pending_sc = None
        self._pace_task = None
        self._last_emit_time = 0.0
        self.last_frame = 0
        self.refinement = None
        self.capturing = False
        self.dialog = None
        # Event-driven CDP state caches (avoid polling every 550ms).
        self._discovering_targets = False
        self._sessions = {}  # target_id -> warm session metadata
        self._encoders = {}  # target_id -> FrameDeltaEncoder
        self._client_cached_tabs = {}
        self._observer_installed = False
        self._cached_focus = None
        self._doc_hidden = False
        self._cached_title = None
        self._history = (False, False)
        self._history_dirty = True
        self.webrtc_sink = None
        self.webrtc_resize = None
        self.webrtc_active = False
        self._webrtc_motion_sent = False
        self._nav_refresh_task = None
        self._chrome_major = "131"
        self._encode_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="riptide-chrome-enc")
        self._encode_task = None
        self._known_sessions = set()
        self._popup_openers = {}
        self._pending_popup = None
        self._preferred_target = None
        self._auto_attach_enabled = False
        self._initializing_auto_attach = False
        self._bg_tasks = set()

    def _spawn_bg(self, coro):
        task = asyncio.create_task(coro)
        self._bg_tasks.add(task)
        task.add_done_callback(self._bg_tasks.discard)
        return task

    def _mobile_user_agent_params(self):
        major = self._chrome_major or "131"
        return {
            "userAgent": (
                f"Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 "
                f"(KHTML, like Gecko) Chrome/{major}.0.0.0 Mobile Safari/537.36"
            ),
            "platform": "Linux armv8l",
            "userAgentMetadata": {
                "brands": [
                    {"brand": "Chromium", "version": major},
                    {"brand": "Google Chrome", "version": major},
                ],
                "fullVersion": f"{major}.0.0.0",
                "platform": "Android",
                "platformVersion": "14.0.0",
                "architecture": "",
                "model": "Pixel 8",
                "mobile": True,
            },
        }

    def _encoder(self, target_id=None):
        tid = target_id or self.target
        enc = self._encoders.get(tid)
        if enc is None:
            enc = FrameDeltaEncoder()
            self._encoders[tid] = enc
        return enc

    async def open(self, profile, pid, viewport):
        endpoint = await asyncio.to_thread(debug_endpoint, profile)
        self.socket = await websockets.connect(endpoint, open_timeout=1, close_timeout=0.5,
                                               compression=None, max_size=8 * 1024 * 1024)
        self.reader = asyncio.create_task(self._read())
        info, discover, version = await asyncio.gather(
            self.call("SystemInfo.getProcessInfo"),
            self.call("Target.setDiscoverTargets", {"discover": True}),
            self.call("Browser.getVersion"),
            return_exceptions=True,
        )
        if isinstance(info, BaseException):
            raise info
        if isinstance(discover, BaseException):
            raise discover
        if isinstance(version, dict):
            match = re.search(r"Chrome/(\d+)", str(version.get("product") or ""))
            if match:
                self._chrome_major = match.group(1)
        self._discovering_targets = True
        if not pid or not any(p["type"] == "browser" and p["id"] == pid for p in info["processInfo"]):
            raise ChromeError("Chrome did not match the paired window")
        self.viewport = viewport_size(viewport)
        await self._targets()
        # An action card can be stale or contain a one-time redirect. Attaching
        # must never reload a form, navigate the active tab or replay its URL.
        await self._follow_active()
        await self._enable_popup_auto_attach()
        return await self.page_state()

    async def _enable_popup_auto_attach(self):
        # Intercept newly opened window.open() popups (Shop Pay, OAuth, 3DS) before
        # their first script or iframe runs so they load in mobile touch mode instead
        # of desktop mouse-only mode and immediately replace the opener spinner.
        self._initializing_auto_attach = True
        try:
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.call("Target.setAutoAttach", {
                    "autoAttach": True,
                    "waitForDebuggerOnStart": True,
                    "flatten": True,
                    "filter": [{"type": "page", "exclude": False}, {"type": "other", "exclude": True}],
                })
                self._auto_attach_enabled = True
        finally:
            self._initializing_auto_attach = False

    async def close(self):
        self.streaming = False
        bg = list(self._bg_tasks)
        for task in (self.refinement, self._pace_task, self._nav_refresh_task, self._encode_task, self.reader, *bg):
            if task:
                task.cancel()
        tasks = [t for t in (self.refinement, self._pace_task, self._nav_refresh_task, self._encode_task, self.reader, *bg) if t]
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        self._bg_tasks.clear()
        self._encode_pool.shutdown(wait=False, cancel_futures=True)
        if self.socket:
            # Chrome drops session-scoped emulation when the debugger disconnects.
            await self.socket.close()

    async def _send(self, method, params, session=None):
        self.sequence += 1
        request = {"id": self.sequence, "method": method, "params": params}
        if session:
            request["sessionId"] = session
        await self.socket.send(json.dumps(request, separators=(",", ":")))

    async def call(self, method, params=None, *, session=None):
        if self.reader.done():
            raise ChromeError("Chrome disconnected")
        number = self.sequence + 1
        future = self.pending[number] = asyncio.get_running_loop().create_future()
        if session:
            self._pending_sessions[number] = session
        try:
            await self._send(method, params or {}, session)
            async with asyncio.timeout(2):
                return await future
        finally:
            self.pending.pop(number, None)
            self._pending_sessions.pop(number, None)

    def _abort_session_pending(self, session_id):
        if not session_id:
            return
        for num, sid in list(self._pending_sessions.items()):
            if sid == session_id:
                fut = self.pending.get(num)
                if fut and not fut.done():
                    fut.set_exception(ChromeError("Target closed"))

    def _accept_target(self, info):
        return (
            info.get("type") == "page"
            and not info.get("subtype")
            and (not self.context or info.get("browserContextId") == self.context)
            and not info.get("url", "").startswith(("devtools:", "chrome-extension:"))
        )

    async def _read(self):
        try:
            async for raw in self.socket:
                message = json.loads(raw)
                reply = self.pending.get(message.get("id"))
                if reply and not reply.done():
                    if "error" in message:
                        reply.set_exception(ChromeError("Chrome rejected a page action"))
                    else:
                        reply.set_result(message["result"])
                    continue
                method = message.get("method")
                params = message.get("params", {})
                # Browser-level target discovery events keep self.tabs current with zero polling.
                if method in ("Target.targetCreated", "Target.targetInfoChanged"):
                    info = params.get("targetInfo") or {}
                    tid = info.get("targetId")
                    if tid:
                        if self._accept_target(info):
                            prev = self.tabs.get(tid)
                            self.tabs[tid] = info
                            opener = info.get("openerId")
                            if opener and tid != opener:
                                self._popup_openers[tid] = opener
                            if (method == "Target.targetCreated" and prev is None
                                    and not self._auto_attach_enabled
                                    and opener and opener == self.target and tid != self.target):
                                self._pending_popup = tid
                            if (prev is None or prev.get("url") != info.get("url")
                                    or prev.get("title") != info.get("title")):
                                if tid == self.target and info.get("title"):
                                    self._cached_title = info["title"]
                                self.changed.set()
                        else:
                            self.tabs.pop(tid, None)
                            self._popup_openers.pop(tid, None)
                    continue
                if method == "Target.attachedToTarget":
                    sid = params.get("sessionId")
                    info = params.get("targetInfo") or {}
                    tid = info.get("targetId")
                    waiting = bool(params.get("waitingForDebugger"))
                    if sid:
                        if waiting:
                            self._spawn_bg(self._handle_auto_attached(tid, sid, info))
                        elif self._initializing_auto_attach and sid not in self._known_sessions:
                            self._spawn_bg(self._detach_quietly(sid))
                    continue
                if method == "Target.detachedFromTarget":
                    sid = params.get("sessionId")
                    if sid:
                        self._known_sessions.discard(sid)
                        self._abort_session_pending(sid)
                    continue
                if method == "Target.targetDestroyed":
                    tid = params.get("targetId")
                    if tid:
                        opener = self._resolve_live_opener(tid)
                        self.tabs.pop(tid, None)
                        stale = self._sessions.pop(tid, None)
                        if stale:
                            self._known_sessions.discard(stale.get("session"))
                            self._abort_session_pending(stale.get("session"))
                        self._encoders.pop(tid, None)
                        if self._pending_popup == tid:
                            self._pending_popup = None
                        if tid == self.target:
                            self._abort_session_pending(self.session)
                            if opener:
                                self._preferred_target = opener
                        self.changed.set()
                    continue
                if not self.session or message.get("sessionId") != self.session:
                    # Redirects can complete in background tabs. The previous
                    # document's canvas, input token and isolated world are stale.
                    if method == "Page.frameNavigated" and not params.get("frame", {}).get("parentId"):
                        for tid, warm in self._sessions.items():
                            if warm["session"] == message.get("sessionId"):
                                warm.update(world=None, observer=False, navigated=True)
                                self._encoders.pop(tid, None)
                                break
                    continue
                if method == "Page.screencastFrame":
                    await self._send("Page.screencastFrameAck", {"sessionId": params["sessionId"]}, self.session)
                    data = params.get("data", "")
                    if not self.capturing and 0 < len(data) < 2_500_000:
                        if self.webrtc_active and self.webrtc_sink is not None:
                            with contextlib.suppress(ValueError):
                                self.webrtc_sink(base64.b64decode(data))
                            self.last_frame = time.monotonic()
                            if not self._webrtc_motion_sent:
                                self._webrtc_motion_sent = True
                                self.emit("stream_mode", mode="webrtc_motion")
                            if self.refinement is None or self.refinement.done():
                                self.refinement = asyncio.create_task(self._sharpen())
                            continue
                        if self.delta:
                            enc = self._encoder()
                            if data == enc.prev_raw_b64:
                                # A newer paint can undo an unsent change while
                                # the phone is still acknowledging older frames.
                                self._pending_sc = None
                                continue
                            self._pending_sc = data
                            self.last_frame = time.monotonic()
                            self.flush_frame()
                            if (self.refinement is None or self.refinement.done()) and enc.needs_sharpen():
                                self.refinement = asyncio.create_task(self._sharpen())
                        elif len(data) < 2_000_000:
                            self.latest = data
                            self.last_frame = time.monotonic()
                            self.flush_frame()
                            if self.refinement is None or self.refinement.done():
                                self.refinement = asyncio.create_task(self._sharpen())
                elif (method == "Runtime.bindingCalled" and params.get("name") == "__riptideFocus"
                      and self.world is not None and params.get("executionContextId") == self.world):
                    with contextlib.suppress(ValueError, TypeError):
                        obs = json.loads(params.get("payload", "{}"))
                        if isinstance(obs, dict):
                            self._cached_focus = obs.get("focused")
                            self._doc_hidden = bool(obs.get("hidden"))
                            title = obs.get("title")
                            if isinstance(title, str) and title:
                                self._cached_title = title
                                if self.target in self.tabs:
                                    self.tabs[self.target] = {**self.tabs[self.target], "title": title}
                            self.changed.set()
                elif method == "Page.javascriptDialogOpening":
                    self.dialog = secrets.token_hex(12)
                    # The command that caused the dialog can block until it is
                    # answered. Let the SSH reader receive that answer now.
                    for future in self.pending.values():
                        if not future.done():
                            future.set_exception(DialogPending())
                    self.emit("page_dialog", dialog={
                        "id": self.dialog, "kind": params["type"],
                        "host": urlsplit(params["url"]).hostname or "",
                        "message": params.get("message", "")[:2048],
                        "initial": params.get("defaultPrompt", "")[:1024],
                    })
                elif method == "Page.javascriptDialogClosed":
                    self.dialog = None
                    self.emit("dialog_closed")
                    self.changed.set()
                elif method == "Page.frameRequestedNavigation":
                    frame_id = params.get("frameId")
                    if not self._main_frame_id or frame_id == self._main_frame_id:
                        req_url = params.get("url")
                        safe_url = req_url[:8192] if isinstance(req_url, str) and urlsplit(req_url).scheme.lower() in ("http", "https") else ""
                        self.emit("navigating", url=safe_url)
                elif method == "Page.frameStartedLoading":
                    frame_id = params.get("frameId")
                    if self._main_frame_id and frame_id == self._main_frame_id:
                        self.emit("navigating", url="")
                elif method in ("Page.frameNavigated", "Page.navigatedWithinDocument",
                                "Page.frameStoppedLoading", "Page.screencastVisibilityChanged"):
                    if method == "Page.frameNavigated" and not params.get("frame", {}).get("parentId"):
                        frame_id = params.get("frame", {}).get("id")
                        if frame_id:
                            self._main_frame_id = frame_id
                        self.world = None
                        self._observer_installed = False
                        self._cached_focus = None
                        self._cached_title = None
                        self._history_dirty = True
                        if self.target in self._sessions:
                            self._sessions[self.target]["world"] = None
                            self._sessions[self.target]["observer"] = False
                        self._schedule_navigation_refresh()
                    elif method == "Page.frameStoppedLoading":
                        self._schedule_navigation_refresh()
                    elif method == "Page.navigatedWithinDocument":
                        self._history_dirty = True
                    self.changed.set()
        finally:
            for future in self.pending.values():
                if not future.done():
                    future.set_exception(ChromeError("Chrome disconnected"))
            self.changed.set()

    def _schedule_navigation_refresh(self):
        if not self.session:
            return
        if self._nav_refresh_task and not self._nav_refresh_task.done():
            self._nav_refresh_task.cancel()
        self._nav_refresh_task = asyncio.create_task(self._refresh_after_navigation())

    async def _refresh_after_navigation(self):
        # Cross-process navigations (e.g. chrome://newtab -> https://google.com) can pause
        # Chrome's CDP screencast. If no fresh screencast paint arrived, re-arm it and push a crisp 2x still.
        started = time.monotonic()
        await asyncio.sleep(0.18)
        if not self.session or not self.streaming:
            return
        if not self.webrtc_active and self.last_frame >= started + 0.04:
            return
        with contextlib.suppress(ChromeError, TimeoutError, websockets.exceptions.WebSocketException):
            async with self.lock:
                if not self.session or not self.streaming:
                    return
                with contextlib.suppress(ChromeError, TimeoutError):
                    await self.page("Page.stopScreencast")
                with contextlib.suppress(ChromeError, TimeoutError):
                    await self.page("Page.startScreencast", self._screencast_params())
                await self._still(sharpen=False)

    async def _sharpen(self):
        # Screencast paints are 1x for low latency during motion. Once scrolling/motion
        # settles, emit one crisp 2x WebP still/patch so reading text is razor-sharp.
        while True:
            paint = self.last_frame
            await asyncio.sleep(0.20)
            if paint == self.last_frame and not self.touching:
                break
        if not self.webrtc_active and self.delta and not self._encoder().needs_sharpen():
            return
        with contextlib.suppress(ChromeError, TimeoutError, websockets.exceptions.WebSocketException):
            await self._still(sharpen=True)

    async def _still(self, *, sharpen=False):
        session = self.session
        target = self.target
        self.capturing = True
        try:
            if self.webrtc_active and self.webrtc_sink is not None:
                # Keep both the 2x Retina idle still (over SSH) and the WebRTC H.264
                # reference frame synchronized so reading is razor-sharp and scroll start is instant.
                still_webp = await self.page("Page.captureScreenshot", {
                    "format": "webp", "quality": 86, "fromSurface": True, "captureBeyondViewport": False,
                })
                webp_data = still_webp.get("data", "")
                if session == self.session and webp_data and len(webp_data) < 2_000_000:
                    raw_webp = base64.b64decode(webp_data)
                    self.webrtc_sink(raw_webp)
                    self._webrtc_motion_sent = False
                    self.latest = {"data": webp_data}
                    self.flush_frame(immediate=True)
            elif self.delta:
                still = await self.page("Page.captureScreenshot", {
                    "format": "webp", "quality": 82, "fromSurface": True, "captureBeyondViewport": False,
                })
                data = still["data"]
                if session == self.session and len(data) < 2_000_000:
                    enc = self._encoder(target)
                    loop = asyncio.get_running_loop()
                    if sharpen:
                        payload = await loop.run_in_executor(self._encode_pool, enc.encode_sharpen_still, data)
                        if payload and session == self.session:
                            self.latest = payload
                            self.flush_frame(immediate=True)
                    else:
                        await loop.run_in_executor(self._encode_pool, enc.seed_still, data)
                        if session == self.session:
                            self.latest = {"data": data}
                            self.flush_frame(immediate=True)
            else:
                still = await self.page("Page.captureScreenshot", {
                    "format": "jpeg", "quality": 95, "fromSurface": True, "captureBeyondViewport": False,
                })
                if session == self.session and len(still["data"]) < 2_000_000:
                    self.latest = still["data"]
                    self.flush_frame(immediate=True)
        finally:
            self.capturing = False

    def _schedule_paced_flush(self, delay):
        if self._pace_task and not self._pace_task.done():
            return

        async def later():
            await asyncio.sleep(delay)
            self.flush_frame(immediate=True)

        self._pace_task = asyncio.create_task(later())

    def _remember_frame(self):
        # Mirror the phone's LRU in wire order. Closed tabs still occupy a
        # slot on the phone until another frame displaces them.
        self._client_cached_tabs.pop(self.target, None)
        self._client_cached_tabs[self.target] = None
        if len(self._client_cached_tabs) > self.MAX_CACHED_TABS:
            evicted = next(iter(self._client_cached_tabs))
            del self._client_cached_tabs[evicted]
            self._encoders.pop(evicted, None)

    def flush_frame(self, *, immediate=False):
        # Cap outstanding frames independently of input. Under congestion, keep
        # only the latest raw paint and encode deltas only when emitting so the
        # client canvas and encoder reference stay strictly synchronized.
        if not self.streaming or len(self.in_flight) >= 3:
            return
        if self.latest is not None:
            payload = self.latest
            self.latest = None
            self.frame_id += 1
            self.in_flight.add(self.frame_id)
            self._last_emit_time = time.monotonic()
            if isinstance(payload, dict):
                self._remember_frame()
                self.emit("viewport_frame", frame_id=self.frame_id, tab_id=self.target, **payload)
            else:
                self.emit("viewport_frame", data=payload, frame_id=self.frame_id, tab_id=self.target)
            return
        if self.delta and self._pending_sc is not None:
            now = time.monotonic()
            elapsed = now - self._last_emit_time
            if not immediate and elapsed < self.FRAME_MIN_INTERVAL:
                self._schedule_paced_flush(self.FRAME_MIN_INTERVAL - elapsed)
                return
            if self._encode_task is not None and not self._encode_task.done():
                return
            raw_sc = self._pending_sc
            self._pending_sc = None
            target = self.target
            session = self.session
            enc = self._encoder(target)
            try:
                loop = asyncio.get_running_loop()
            except RuntimeError:
                loop = None
            if loop is not None:
                async def encode_and_emit():
                    payload = await loop.run_in_executor(self._encode_pool, enc.encode_screencast, raw_sc)
                    if payload is None or not self.streaming or self.session != session or self.target != target:
                        if self._pending_sc is not None:
                            self.flush_frame(immediate=True)
                        return
                    self.frame_id += 1
                    self.in_flight.add(self.frame_id)
                    self._last_emit_time = time.monotonic()
                    self._remember_frame()
                    self.emit("viewport_frame", frame_id=self.frame_id, tab_id=target, **payload)
                    if (self.refinement is None or self.refinement.done()) and enc.needs_sharpen():
                        self.refinement = asyncio.create_task(self._sharpen())
                    if self._pending_sc is not None and len(self.in_flight) < 3:
                        self.flush_frame()

                self._encode_task = loop.create_task(encode_and_emit())
            else:
                payload = enc.encode_screencast(raw_sc)
                if payload is None:
                    return
                self.frame_id += 1
                self.in_flight.add(self.frame_id)
                self._last_emit_time = now
                self._remember_frame()
                self.emit("viewport_frame", frame_id=self.frame_id, tab_id=target, **payload)

    def _resolve_live_opener(self, tid):
        seen = {tid}
        cur = self._popup_openers.pop(tid, None)
        while cur and cur not in seen:
            seen.add(cur)
            if cur in self.tabs:
                return cur
            cur = self._popup_openers.pop(cur, None)
        return None

    async def _detach_quietly(self, session_id):
        if not session_id:
            return
        self._known_sessions.discard(session_id)
        with contextlib.suppress(ChromeError, TimeoutError, websockets.exceptions.WebSocketException, OSError):
            await self.call("Target.detachFromTarget", {"sessionId": session_id})

    async def _handle_auto_attached(self, tid, sid, info):
        resumed = False
        adopted = False
        try:
            opener = info.get("openerId")
            if (tid and self._accept_target(info) and opener
                    and opener == self.target and tid != self.target):
                self.tabs[tid] = info
                self._popup_openers[tid] = opener
                # Configure mobile emulation and resume BEFORE acquiring self.lock:
                # window.open() inside an in-flight touchEnd/click holds self.lock
                # while Chrome blocks that dispatch until Runtime.runIfWaitingForDebugger.
                eff_vp = self._effective_viewport()
                w, h = eff_vp
                self._known_sessions.add(sid)
                await asyncio.gather(
                    self.call("Page.enable", {}, session=sid),
                    self.call("Runtime.enable", {}, session=sid),
                    self.call("Runtime.addBinding", {"name": "__riptideFocus", "executionContextName": "RiptideKeyboard"}, session=sid),
                    self.call("Page.addScriptToEvaluateOnNewDocument", {
                        "source": FOCUS_OBSERVER, "worldName": "RiptideKeyboard",
                    }, session=sid),
                    self.call("Emulation.setTouchEmulationEnabled", {"enabled": True, "maxTouchPoints": 5}, session=sid),
                    self.call("Emulation.setUserAgentOverride", self._mobile_user_agent_params(), session=sid),
                    self.call("Emulation.setDeviceMetricsOverride", {
                        "width": w, "height": h, "mobile": True, "deviceScaleFactor": 2,
                        "screenWidth": w, "screenHeight": h,
                    }, session=sid),
                )
                await self.call("Runtime.runIfWaitingForDebugger", {}, session=sid)
                resumed = True
                async with self.lock:
                    if self.target == opener and tid in self.tabs:
                        adopted = True
                        self._pending_popup = None
                        with contextlib.suppress(ChromeError, TimeoutError):
                            await self.call("Target.activateTarget", {"targetId": tid})
                        await self._select(tid, sid, preconfigured_viewport=eff_vp)
        except (ChromeError, TimeoutError, KeyError, websockets.exceptions.WebSocketException, OSError):
            if adopted and self.session != sid:
                self._known_sessions.discard(sid)
                adopted = False
        finally:
            if not resumed:
                with contextlib.suppress(ChromeError, TimeoutError, websockets.exceptions.WebSocketException, OSError):
                    await self.call("Runtime.runIfWaitingForDebugger", {}, session=sid)
            if not adopted:
                await self._detach_quietly(sid)

    async def _targets(self):
        result = await self.call("Target.getTargets")
        self.tabs = {t["targetId"]: t for t in result["targetInfos"] if self._accept_target(t)}
        for tid, info in self.tabs.items():
            opener = info.get("openerId")
            if opener and opener != tid:
                self._popup_openers[tid] = opener

    async def _attach(self, target):
        session = (await self.call("Target.attachToTarget", {"targetId": target, "flatten": True}))["sessionId"]
        self._known_sessions.add(session)
        return session

    async def _follow_active(self):
        # Chrome's target list isn't tab order. Probe tabs concurrently to find
        # the focused or solely visible tab in ~2 RTTs even with dozens of tabs.
        if not self.tabs:
            raise ChromeError("No unambiguous active Chrome tab")
        if len(self.tabs) == 1:
            only = next(iter(self.tabs))
            self._preferred_target = None
            warm = self._sessions.get(only)
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.call("Target.activateTarget", {"targetId": only})
            await self._select(only, warm["session"] if warm else await self._attach(only))
            return

        async def probe(target):
            warm = self._sessions.get(target)
            session = warm["session"] if warm else None
            attached_new = False
            try:
                if session is None:
                    session = await self._attach(target)
                    attached_new = True
                status = await self.call("Runtime.evaluate", {
                    "expression": "document.hidden ? 0 : (document.hasFocus() ? 2 : 1)",
                    "returnByValue": True,
                }, session=session)
                return target, session, attached_new, status["result"].get("value")
            except ChromeError:
                return target, session, attached_new, None

        # Fast path: check preferred target (e.g. opener after popup closes) or first tab.
        targets = list(self.tabs)
        preferred = self._preferred_target if self._preferred_target in self.tabs else None
        self._preferred_target = None
        if preferred and targets[0] != preferred:
            targets.remove(preferred)
            targets.insert(0, preferred)
        first = await probe(targets[0])
        if first[3] == 2:
            await self._select(first[0], first[1])
            return
        rest = await asyncio.gather(*(probe(t) for t in targets[1:]))
        results = [first, *rest]
        chosen = None
        visible = []
        for item in results:
            if item[3] == 2 and chosen is None:
                chosen = item
            elif item[3] == 1:
                visible.append(item)
        if chosen is None:
            if len(visible) == 1:
                chosen = visible[0]
            elif len(visible) > 1:
                # Multiple Chrome windows are visible (e.g. main window + popup) while
                # neither page document has JS focus. Prefer the closing popup's opener,
                # otherwise the most recently created live popup, else current/latest visible.
                by_id = {item[0]: item for item in visible}
                if preferred and preferred in by_id:
                    chosen = by_id[preferred]
                else:
                    popups = [
                        item for item in visible
                        if (self.tabs.get(item[0]) or {}).get("openerId") in self.tabs
                    ]
                    if popups:
                        chosen = popups[-1]
                    elif self.target in by_id:
                        chosen = by_id[self.target]
                    else:
                        chosen = visible[-1]
            elif preferred and any(item[0] == preferred and item[1] for item in results):
                chosen = next(item for item in results if item[0] == preferred)
            else:
                # Detach any temporary sessions we opened.
                await asyncio.gather(*(
                    self._detach_quietly(s)
                    for _, s, new, _ in results if new and s
                ), return_exceptions=True)
                raise ChromeError("No unambiguous active Chrome tab")

        chosen_target, chosen_session = chosen[0], chosen[1]
        # Detach all non-chosen freshly attached sessions in parallel.
        detaches = [
            self._detach_quietly(s)
            for t, s, new, _ in results if new and s and t != chosen_target
        ]
        if detaches:
            await asyncio.gather(*detaches, return_exceptions=True)
        if chosen[3] != 2:
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.call("Target.activateTarget", {"targetId": chosen_target})
        await self._select(chosen_target, chosen_session)

    async def _install_observer(self):
        if self.world is None:
            frame = (await self.page("Page.getFrameTree"))["frameTree"]["frame"]["id"]
            self._main_frame_id = frame
            self.world = (await self.page("Page.createIsolatedWorld", {
                "frameId": frame, "worldName": "RiptideKeyboard",
            }))["executionContextId"]
        await self.page("Runtime.evaluate", {"expression": FOCUS_OBSERVER, "contextId": self.world})
        self._observer_installed = True
        if self.target in self._sessions:
            self._sessions[self.target]["world"] = self.world
            self._sessions[self.target]["observer"] = True
            if self._main_frame_id:
                self._sessions[self.target]["main_frame"] = self._main_frame_id

    def _screencast_params(self):
        w, h = self.viewport
        if self.webrtc_active:
            max_w = min(1200, w * 2)
            max_h = min(1600, h * 2)
            return {
                "format": "jpeg",
                "quality": 88,
                "everyNthFrame": 1,
                "maxWidth": max_w - (max_w % 2),
                "maxHeight": max_h - (max_h % 2),
            }
        if self.delta and Image is not None:
            # 1x lossless PNG over localhost cuts Chrome PNG + Pillow diff/WebP encode
            # latency ~4x during scrolling while preserving bit-exact Scroll-CopyRect;
            # _sharpen() patches the 2x Retina canvas 200ms after motion settles.
            return {"format": "png", "everyNthFrame": 1, "maxWidth": max(240, min(600, w)), "maxHeight": max(160, min(900, h))}
        return {"format": "jpeg", "quality": 82, "everyNthFrame": 1, "maxWidth": 1200, "maxHeight": 1400}

    async def attach_webrtc(self, sink, *, on_resize=None):
        """Route live CDP screencast frames directly to WebRTC (H.264) while keeping crisp 2x idle stills."""
        async with self.lock:
            self.webrtc_sink = sink
            self.webrtc_resize = on_resize
            self.webrtc_active = True
            self._webrtc_motion_sent = False
            self._pending_sc = None
            self.latest = None
            if self.refinement:
                self.refinement.cancel()
                self.refinement = None
            if not self.session:
                return
            with contextlib.suppress(ChromeError, TimeoutError):
                still = await self.page("Page.captureScreenshot", {
                    "format": "jpeg", "quality": 90, "fromSurface": True, "captureBeyondViewport": False,
                })
                if still.get("data"):
                    sink(base64.b64decode(still["data"]))
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.page("Page.stopScreencast")
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.page("Page.startScreencast", self._screencast_params())

    async def detach_webrtc(self):
        """Resume SSH delta-WebP streaming cleanly if WebRTC closes or falls back."""
        async with self.lock:
            was_active = self.webrtc_active
            self.webrtc_sink = None
            self.webrtc_resize = None
            self.webrtc_active = False
            self._webrtc_motion_sent = False
            if not was_active or not self.session:
                return
            self._encoder().reset()
            self._pending_sc = None
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.page("Page.stopScreencast")
            with contextlib.suppress(ChromeError, TimeoutError):
                await self._still()
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.page("Page.startScreencast", self._screencast_params())

    async def _select(self, target, session, *, preconfigured_viewport=None):
        self._touch_size = None
        old_session = self.session
        old_target = self.target
        if not old_session and not self.context:
            self.context = self.tabs[target].get("browserContextId")
            self.tabs = {t: info for t, info in self.tabs.items() if self._accept_target(info)}
        if self.refinement:
            self.refinement.cancel()
            await asyncio.gather(self.refinement, return_exceptions=True)
            self.refinement = None
        if self._pace_task:
            self._pace_task.cancel()
            await asyncio.gather(self._pace_task, return_exceptions=True)
            self._pace_task = None
        if old_session:
            # Keep the previous tab warm while the user holds the lease; always stop
            # any active screencast (including when re-selecting the same tab) so
            # Page.startScreencast never rejects with "Screencast is already active".
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.call("Page.stopScreencast", {}, session=old_session)

        warm = self._sessions.pop(target, None)
        is_warm = warm is not None and warm.get("session") == session
        if is_warm:
            self._sessions[target] = warm
        elif len(self._sessions) >= self.MAX_CACHED_TABS:
            evicted = next(iter(self._sessions))
            stale = self._sessions.pop(evicted)
            self._encoders.pop(evicted, None)
            await self._detach_quietly(stale["session"])
        self._known_sessions.add(session)
        self.session = session
        self.target = target
        self.world = warm.get("world") if is_warm else None
        self._main_frame_id = warm.get("main_frame") if is_warm else None
        self._observer_installed = bool(warm.get("observer")) if is_warm else False
        self.touching = False
        self._touch_size = None
        self.latest = None
        self._pending_sc = None
        self._doc_hidden = False
        self._cached_focus = None
        self._cached_title = self.tabs.get(target, {}).get("title")
        self._history_dirty = True

        eff_vp = self._effective_viewport()
        if not is_warm:
            self._sessions[target] = {"session": session, "viewport": eff_vp, "world": None, "observer": False, "main_frame": None}
            if preconfigured_viewport is not None:
                if preconfigured_viewport != eff_vp:
                    await self._resize()
                with contextlib.suppress(ChromeError, TimeoutError):
                    await self._install_observer()
                with contextlib.suppress(ChromeError, TimeoutError):
                    await self._still()
                with contextlib.suppress(ChromeError, TimeoutError):
                    await self.page("Page.startScreencast", self._screencast_params())
                self._schedule_navigation_refresh()
            else:
                # Pipeline all one-time session setup commands concurrently (1 RTT instead of 6).
                w, h = eff_vp
                await asyncio.gather(
                    self.page("Page.enable"),
                    self.page("Runtime.enable"),
                    self.page("Runtime.addBinding", {"name": "__riptideFocus", "executionContextName": "RiptideKeyboard"}),
                    self.page("Page.addScriptToEvaluateOnNewDocument", {
                        "source": FOCUS_OBSERVER, "worldName": "RiptideKeyboard",
                    }),
                    self.page("Emulation.setTouchEmulationEnabled", {"enabled": True, "maxTouchPoints": 5}),
                    self.page("Emulation.setUserAgentOverride", self._mobile_user_agent_params()),
                    self.page("Emulation.setDeviceMetricsOverride", {
                        "width": w, "height": h, "mobile": True, "deviceScaleFactor": 2,
                        "screenWidth": w, "screenHeight": h,
                    }),
                )
                await self._install_observer()
                # Seed newly selected tab with a crisp still before subscribing to screencast.
                await self._still()
                await self.page("Page.startScreencast", self._screencast_params())
        else:
            needs_resize = warm.get("viewport") != eff_vp
            ops = [self.page("Page.startScreencast", self._screencast_params())]
            if needs_resize:
                warm["viewport"] = eff_vp
                ops.append(self._resize())
                self._encoder(target).reset()
                self._pending_sc = None
            await asyncio.gather(*ops)
            if not self._observer_installed:
                await self._install_observer()
            await self.focus()
            navigated = warm.pop("navigated", False)
            if not self.webrtc_active and self.delta and target in self._client_cached_tabs and not needs_resize and not navigated:
                # Display the previous canvas while the next paint arrives.
                self.latest = {"cached": True}
                self.flush_frame(immediate=True)
            else:
                await self._still()
        self.changed.set()

    async def page(self, method, params=None):
        return await self.call(method, params, session=self.session)

    def _effective_viewport(self):
        w, h = self.viewport
        if abs(self._zoom_factor - 1.0) < 0.001:
            return w, h
        return (
            max(240, min(1400, int(round(w / self._zoom_factor)))),
            max(160, min(2600, int(round(h / self._zoom_factor)))),
        )

    async def _resize(self):
        width, height = self._effective_viewport()
        await self.page("Emulation.setDeviceMetricsOverride", {
            "width": width, "height": height, "mobile": True, "deviceScaleFactor": 2,
            "screenWidth": width, "screenHeight": height,
        })

    async def _apply_viewport_change(self):
        self._touch_size = None
        eff_vp = self._effective_viewport()
        self._encoder().reset()
        self._pending_sc = None
        self.latest = None
        if self.target in self._sessions:
            self._sessions[self.target]["viewport"] = eff_vp
        await self._resize()
        if self.webrtc_active and self.webrtc_sink is not None:
            if self.webrtc_resize is not None:
                w, h = self.viewport
                self.webrtc_resize(min(1200, w * 2), min(1600, h * 2))
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.page("Page.stopScreencast")
                await self._still(sharpen=False)
                await self.page("Page.startScreencast", self._screencast_params())
        elif self.streaming:
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.page("Page.stopScreencast")
                await self._still(sharpen=False)
                await self.page("Page.startScreencast", self._screencast_params())

    async def focus(self):
        if self.world is None:
            frame = (await self.page("Page.getFrameTree"))["frameTree"]["frame"]["id"]
            self.world = (await self.page("Page.createIsolatedWorld", {
                "frameId": frame, "worldName": "RiptideKeyboard",
            }))["executionContextId"]
            if self.target in self._sessions:
                self._sessions[self.target]["world"] = self.world
        result = await self.page("Runtime.evaluate", {
            "expression": FOCUS, "contextId": self.world, "returnByValue": True,
        })
        value = result["result"].get("value")
        self._cached_focus = value
        return value

    async def page_state(self):
        if not self._discovering_targets or self.target not in self.tabs:
            await self._targets()
        if self._pending_popup and self._pending_popup in self.tabs and self._pending_popup != self.target:
            popup_tid = self._pending_popup
            self._pending_popup = None
            with contextlib.suppress(ChromeError, TimeoutError):
                await self.call("Target.activateTarget", {"targetId": popup_tid})
            warm = self._sessions.get(popup_tid)
            session = warm["session"] if warm else await self._attach(popup_tid)
            await self._select(popup_tid, session)
        elif self.target not in self.tabs or self._doc_hidden:
            await self._follow_active()
        elif not self._observer_installed:
            visible = (await self.page("Runtime.evaluate", {
                "expression": "!document.hidden", "returnByValue": True,
            }))["result"].get("value")
            if not visible:
                await self._follow_active()
        if self._history_dirty:
            history = await self.page("Page.getNavigationHistory")
            index = history["currentIndex"]
            self._history = (index > 0, index + 1 < len(history["entries"]))
            self._history_dirty = False
        if not self._observer_installed:
            await self._install_observer()
            focused = await self.focus()
        else:
            focused = self._cached_focus
        tab = self.tabs[self.target]
        title = self._cached_title if self._cached_title is not None else tab["title"]
        can_back, can_fwd = self._history
        return {
            "url": tab["url"][:8192], "title": title[:256], "focused_input": focused,
            "can_go_back": can_back, "can_go_forward": can_fwd,
            "tabs": [{"id": tid, "index": i, "active": tid == self.target,
                      "title": (title if tid == self.target else info["title"])[:160],
                      "url": info["url"][:2048]}
                     for i, (tid, info) in enumerate(self.tabs.items())],
        }

    async def observe(self):
        failures = 0
        while not self.reader.done():
            # Event-driven: wake immediately on CDP/isolated-world push events,
            # with a long safety heartbeat instead of 550ms active polling.
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(self.changed.wait(), 10.0)
            woke_by_event = self.changed.is_set()
            self.changed.clear()
            if self.dialog:
                continue
            if not woke_by_event and self._observer_installed and self._discovering_targets and self.target in self.tabs:
                # Idle safety tick with live push observers: zero CDP calls needed.
                continue
            try:
                async with self.lock:
                    state = await self.page_state()
                if state != self.last_state:
                    self.last_state = state
                    self.emit("page_state", page=state)
                failures = 0
            except (ChromeError, TimeoutError, KeyError):
                self.world = None
                self._observer_installed = False
                failures += 1
                if failures >= 4:
                    break
        raise ChromeError("The active Chrome tab is unavailable")

    async def _touch_viewport(self):
        # Input.dispatchTouchEvent expects CSS visual-viewport coordinates. On desktop-width
        # pages (e.g. Google Search with scale=0.40, clientWidth=980) or zoomed pages,
        # cssVisualViewport.clientWidth/Height differs from self.viewport; using self.viewport
        # directly misses taps by 2-3x.
        with contextlib.suppress(ChromeError, TimeoutError, KeyError, TypeError, ValueError):
            metrics = await self.page("Page.getLayoutMetrics")
            if isinstance(metrics, dict):
                vv = metrics.get("cssVisualViewport")
                if isinstance(vv, dict):
                    cw, ch = vv.get("clientWidth"), vv.get("clientHeight")
                    if (isinstance(cw, (int, float)) and isinstance(ch, (int, float))
                            and not isinstance(cw, bool) and not isinstance(ch, bool)
                            and cw > 0 and ch > 0):
                        return float(cw), float(ch)
        return self._effective_viewport()

    async def _touch(self, command):
        phase = command.get("phase")
        points = command.get("points")
        if phase not in ("touchStart", "touchMove", "touchCancel", "touchEnd"):
            return
        if not self.touching and phase != "touchStart":
            return
        if not isinstance(points, list) or len(points) > 5 or bool(points) != (phase in ("touchStart", "touchMove")):
            return
        for point in points:
            if not isinstance(point, dict) or type(point.get("id")) is not int or not all(
                    type(point.get(k)) in (int, float) and 0 <= point[k] <= 1 for k in ("x", "y")):
                return
        elapsed = command.get("elapsed", 0)
        if type(elapsed) not in (int, float) or not 0 <= elapsed <= 3600:
            return
        was_touching = self.touching
        if not was_touching:
            self.touch_start = time.time()
            self._touch_size = await self._touch_viewport()
        tw, th = self._touch_size or self._effective_viewport()
        mapped = [
            {
                "id": point["id"],
                "x": point["x"] * tw,
                "y": point["y"] * th,
                "radiusX": 10,
                "radiusY": 10,
                "force": 1.0,
            }
            for point in points
        ]
        self.touching = bool(mapped)
        payload = {"type": phase, "touchPoints": mapped, "timestamp": self.touch_start + elapsed}
        try:
            if phase == "touchMove":
                # Chrome acknowledges moves after compositor work. Keep delivering
                # samples in order without waiting an extra frame for every move.
                await self._send("Input.dispatchTouchEvent", payload, self.session)
            else:
                await self.page("Input.dispatchTouchEvent", payload)
        except ChromeError:
            if phase == "touchEnd" and self.target not in self.tabs:
                # Tapping a button that calls window.close() destroys the popup
                # before Chrome replies to touchEnd; the gesture completed cleanly.
                self.touching = False
                self._touch_size = None
                self.changed.set()
                return
            if not was_touching:
                self.touching = False
                self._touch_size = None
            raise
        except BaseException:
            if not was_touching:
                self.touching = False
                self._touch_size = None
            raise
        if not self.touching:
            self._touch_size = None
            # Isolated-world focusin/title listeners push state automatically when installed.
            if not self._observer_installed:
                self.changed.set()

    async def _keyboard(self, cmd):
        # Observers drive the keyboard UI, but a queued keystroke or paste
        # must still be bound to the live field, including after a tab switch.
        field = await self.focus()
        if (not field or not field.get("token") or field["token"] != cmd.get("focus_token")
                or (cmd.get("sensitive") and field.get("kind") != "password")):
            self.changed.set()
            return
        if cmd["command"] == "blur":
            await self.page("Runtime.evaluate", {
                "expression": "globalThis.lastField?.blur()", "contextId": self.world,
            })
            self._cached_focus = None
            self.changed.set()
        elif cmd["command"] == "type_text":
            text = cmd.get("text")
            if isinstance(text, str) and 0 < len(text) <= 4096:
                await self.page("Input.insertText", {"text": text})
                if not self._observer_installed:
                    self.changed.set()
        elif cmd.get("key") in KEYS:
            key, code = KEYS[cmd["key"]]
            count = cmd.get("count", 1) if key == "Backspace" else 1
            if type(count) is not int or not 1 <= count <= 64:
                count = 1
            args = {"key": key, "code": key, "windowsVirtualKeyCode": code,
                    "modifiers": 8 if cmd.get("modifiers") == ["Shift"] else 0}
            for i in range(count):
                if i and (await self.focus() or {}).get("token") != field["token"]:
                    self.changed.set()
                    break
                down = dict(args, type="keyDown")
                if key == "Enter":
                    down["text"] = "\r"
                await self.page("Input.dispatchKeyEvent", down)
                await self.page("Input.dispatchKeyEvent", dict(args, type="keyUp"))
            if not self._observer_installed or key in ("Tab", "Enter", "Escape"):
                self.changed.set()

    async def handle(self, command):
        with contextlib.suppress(DialogPending):
            await self._handle(command)

    async def _handle(self, command):
        name = command.get("command")
        if name == "frame_ack":
            if type(command.get("frame_id")) is not int:
                return
            self.in_flight.discard(command["frame_id"])
            self.flush_frame()
            return
        if self.dialog:
            # An open JS dialog can suspend the dispatch which triggered it.
            # Only the explicit answer for this exact dialog may resolve it.
            if (name == "dialog_reply" and command.get("dialog_id") == self.dialog
                    and type(command.get("accept")) is bool):
                params = {"accept": command["accept"]}
                if params["accept"] and isinstance(command.get("text"), str):
                    params["promptText"] = command["text"][:4096]
                await self.page("Page.handleJavaScriptDialog", params)
            return
        async with self.lock:
            if name == "resize":
                size = viewport_size(command.get("viewport") or {})
                if self.viewport != size:
                    self.viewport = size
                    await self._apply_viewport_change()
                    if (self._cached_focus if self._observer_installed else await self.focus()):
                        await self.page("Runtime.evaluate", {
                            "expression": "globalThis.lastField?.scrollIntoView({block:'nearest'})",
                            "contextId": self.world,
                        })
                return
            if name == "zoom":
                direction = command.get("direction")
                if direction == "in":
                    target_zoom = min(2.5, round(self._zoom_factor * 1.2, 3))
                elif direction == "out":
                    target_zoom = max(0.5, round(self._zoom_factor / 1.2, 3))
                elif direction == "reset":
                    target_zoom = 1.0
                else:
                    return
                if abs(target_zoom - self._zoom_factor) >= 0.001:
                    self._zoom_factor = target_zoom
                    await self._apply_viewport_change()
                return
            if name == "touch":
                if command.get("tab_id") == self.target:
                    await self._touch(command)
                return
            if name in ("type_text", "press_key", "blur"):
                await self._keyboard(command)
                return
            if name in ("back", "forward"):
                history = await self.page("Page.getNavigationHistory")
                index = history["currentIndex"] + (1 if name == "forward" else -1)
                if 0 <= index < len(history["entries"]):
                    self._history_dirty = True
                    await self.page("Page.navigateToHistoryEntry", {"entryId": history["entries"][index]["id"]})
            elif name == "reload":
                await self.page("Page.reload")
            elif name == "navigate":
                url = sanitize_navigation_url(command.get("url"))
                if url:
                    self._history_dirty = True
                    await self.page("Page.navigate", {"url": url})
                    self._schedule_navigation_refresh()
            elif name in ("new_tab", "switch_tab", "close_tab"):
                if not self._discovering_targets:
                    await self._targets()
                target = command.get("tab_id")
                if name == "new_tab":
                    target = (await self.call("Target.createTarget", {"url": "about:blank"}))["targetId"]
                    await self._targets()
                elif target not in self.tabs:
                    return
                if name == "close_tab":
                    if len(self.tabs) > 1:
                        warm = self._sessions.pop(target, None)
                        self._encoders.pop(target, None)
                        if warm and target != self.target:
                            await self._detach_quietly(warm["session"])
                        await self.call("Target.closeTarget", {"targetId": target})
                elif target != self.target:
                    self._pending_popup = None
                    self._preferred_target = None
                    await self.call("Target.activateTarget", {"targetId": target})
                    warm = self._sessions.get(target)
                    session = warm["session"] if warm else await self._attach(target)
                    await self._select(target, session)
            elif name == "get_cookies":
                raw_urls = command.get("urls")
                urls = [
                    u for u in (raw_urls if isinstance(raw_urls, list) else [])
                    if isinstance(u, str) and urlsplit(u).scheme.lower() in ("http", "https") and urlsplit(u).netloc
                ][:8]
                if not urls and self.target in self.tabs:
                    cur = self.tabs[self.target].get("url", "")
                    if urlsplit(cur).scheme.lower() in ("http", "https") and urlsplit(cur).netloc:
                        urls = [cur]
                cookies = []
                if urls:
                    result = await self.page("Network.getCookies", {"urls": urls})
                    for item in (result.get("cookies") or [])[:256]:
                        if not isinstance(item, dict) or not item.get("name") or not item.get("domain"):
                            continue
                        cookies.append({
                            "name": str(item["name"])[:256],
                            "value": str(item.get("value", ""))[:4096],
                            "domain": str(item["domain"])[:256],
                            "path": str(item.get("path") or "/")[:512],
                            "secure": bool(item.get("secure", False)),
                            "http_only": bool(item.get("httpOnly", False)),
                            "expires": float(item["expires"]) if isinstance(item.get("expires"), (int, float)) and item["expires"] > 0 else None,
                            "same_site": item.get("sameSite") if item.get("sameSite") in ("Strict", "Lax", "None") else None,
                        })
                self.emit("cookies", cookies=cookies, url=urls[0] if urls else None)
                return
            elif name == "set_cookies":
                raw_cookies = command.get("cookies")
                if isinstance(raw_cookies, list):
                    sanitized = []
                    for item in raw_cookies[:256]:
                        if not isinstance(item, dict):
                            continue
                        cname = item.get("name")
                        cval = item.get("value", "")
                        domain = item.get("domain")
                        if not isinstance(cname, str) or not cname or not isinstance(cval, str) or not isinstance(domain, str) or not domain:
                            continue
                        entry = {
                            "name": cname[:256],
                            "value": cval[:4096],
                            "domain": domain[:256],
                            "path": str(item.get("path") or "/")[:512],
                            "secure": bool(item.get("secure", False)),
                            "httpOnly": bool(item.get("http_only", False)),
                        }
                        if isinstance(item.get("expires"), (int, float)) and item["expires"] > 0:
                            entry["expires"] = float(item["expires"])
                        if item.get("same_site") in ("Strict", "Lax", "None"):
                            entry["sameSite"] = item["same_site"]
                        sanitized.append(entry)
                    if sanitized:
                        await self.page("Network.setCookies", {"cookies": sanitized})
                self.emit("cookies_applied", count=len(raw_cookies) if isinstance(raw_cookies, list) else 0)
                return
            elif name == "zoom":
                self._touch_size = None
                if command.get("direction") == "reset":
                    await self.page("Emulation.resetPageScaleFactor")
                else:
                    scale = (await self.page("Page.getLayoutMetrics"))["cssVisualViewport"]["scale"]
                    factor = 1.25 if command.get("direction") == "in" else 0.8
                    await self.page("Emulation.setPageScaleFactor", {"pageScaleFactor": max(0.25, min(5, scale * factor))})
            self.changed.set()
