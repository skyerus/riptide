#if DEBUG
import CryptoKit
import Foundation

enum FixtureDemoMedia {
    static let interactiveAssetID = UUID(uuidString: "11111111-2222-4333-8444-555555555501")!
    static let videoAssetID = UUID(uuidString: "11111111-2222-4333-8444-555555555502")!
    static let svgAssetID = UUID(uuidString: "11111111-2222-4333-8444-555555555503")!

    static func asset(for id: UUID) -> DemoAssetPayload? {
        switch id {
        case interactiveAssetID:
            let data = Data(interactiveHTML.utf8)
            return DemoAssetPayload(data: data, mimeType: "text/html", sha256: sha256Hex(data))
        case videoAssetID:
            let clean = sampleMP4Base64.filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: clean) else { return nil }
            return DemoAssetPayload(data: data, mimeType: "video/mp4", sha256: sha256Hex(data))
        case svgAssetID:
            let data = Data(emblemSVG.utf8)
            return DemoAssetPayload(data: data, mimeType: "image/svg+xml", sha256: sha256Hex(data))
        default:
            return nil
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static let interactiveHTML = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<style>
  * { box-sizing: border-box; -webkit-user-select: none; user-select: none; }
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100%;
    background: radial-gradient(circle at 50% 42%, #1d1a14 0%, #0d0d10 72%);
    color: #f5f3ee;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    overflow: hidden;
  }
  canvas {
    position: absolute; inset: 0; width: 100%; height: 100%; display: block;
  }
  .controls {
    position: absolute; left: 8px; right: 8px; bottom: 12px;
    display: flex; gap: 6px; justify-content: center; flex-wrap: nowrap;
    z-index: 2;
  }
  button {
    appearance: none; border: 1px solid rgba(255,255,255,0.14);
    background: rgba(20,20,24,0.72); color: rgba(245,243,238,0.88);
    backdrop-filter: blur(12px); -webkit-backdrop-filter: blur(12px);
    font-size: 11px; font-weight: 600; letter-spacing: -0.01em;
    padding: 6px 10px; border-radius: 999px; cursor: pointer; white-space: nowrap;
    transition: background 140ms ease, border-color 140ms ease, color 140ms ease;
  }
  button.active {
    background: rgba(245,192,34,0.22);
    border-color: rgba(245,192,34,0.68);
    color: #ffd866;
  }
  .fps {
    position: absolute; top: 10px; right: 12px;
    font-size: 11px; font-weight: 600; font-variant-numeric: tabular-nums;
    color: rgba(245,243,238,0.52);
    background: rgba(15,15,18,0.55); padding: 4px 8px; border-radius: 999px;
    border: 1px solid rgba(255,255,255,0.08);
  }
</style>
</head>
<body>
<canvas id="stage"></canvas>
<div class="fps" id="fps">60 fps</div>
<div class="controls">
  <button class="active" data-mode="gold">Gold Logo</button>
  <button data-mode="cascade">Layered Cascade</button>
  <button data-mode="wireframe">SVG Wireframe</button>
</div>
<script>
(() => {
  const canvas = document.getElementById("stage");
  const ctx = canvas.getContext("2d");
  const fpsEl = document.getElementById("fps");
  let mode = "gold";
  let w = 0, h = 0, dpr = Math.min(window.devicePixelRatio || 1, 2);
  let pointer = { x: 0.5, y: 0.45, active: false };
  const particles = Array.from({ length: 140 }, (_, i) => ({
    layer: i % 5,
    t: (i / 140) * Math.PI * 2,
    speed: 0.45 + (i % 5) * 0.14,
    size: 1.4 + (i % 3) * 0.9,
    offset: (Math.sin(i * 12.9898) * 43758.5453) % 1
  }));

  function resize() {
    w = window.innerWidth;
    h = window.innerHeight;
    canvas.width = Math.max(1, Math.floor(w * dpr));
    canvas.height = Math.max(1, Math.floor(h * dpr));
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  }
  window.addEventListener("resize", resize);
  resize();

  document.querySelectorAll("button[data-mode]").forEach(btn => {
    btn.addEventListener("click", () => {
      mode = btn.dataset.mode;
      document.querySelectorAll("button[data-mode]").forEach(b => b.classList.toggle("active", b === btn));
    });
  });

  canvas.addEventListener("pointerdown", e => {
    pointer = { x: e.clientX / Math.max(1, w), y: e.clientY / Math.max(1, h), active: true };
  });
  canvas.addEventListener("pointermove", e => {
    if (pointer.active) pointer = { x: e.clientX / Math.max(1, w), y: e.clientY / Math.max(1, h), active: true };
  });
  window.addEventListener("pointerup", () => { pointer.active = false; });

  const palette = ["#f7c937", "#f2b222", "#e39b18", "#cf8414", "#b56f12"];
  let last = performance.now(), frames = 0, fpsClock = last;

  function draw(now) {
    const t = now * 0.001;
    frames++;
    if (now - fpsClock >= 500) {
      fpsEl.textContent = Math.round((frames * 1000) / (now - fpsClock)) + " fps";
      frames = 0;
      fpsClock = now;
    }

    ctx.clearRect(0, 0, w, h);
    const cx = w * 0.5;
    const cy = h * 0.44;
    const radius = Math.min(w, h) * 0.31;

    // Circular emblem clip
    ctx.save();
    ctx.beginPath();
    ctx.arc(cx, cy, radius, 0, Math.PI * 2);
    if (mode === "wireframe") {
      ctx.strokeStyle = "rgba(247,201,55,0.48)";
      ctx.lineWidth = 1.25;
      ctx.stroke();
    } else {
      ctx.fillStyle = "rgba(247,201,55,0.06)";
      ctx.fill();
    }
    ctx.clip();

    // 5 wave ribbons
    for (let layer = 0; layer < 5; layer++) {
      const yBase = cy - radius * 0.62 + layer * (radius * 0.34);
      const amp = radius * (mode === "cascade" ? 0.22 : 0.14);
      const phase = t * (1.2 + layer * 0.28) + (pointer.active ? (pointer.x - 0.5) * 3 : 0);

      ctx.beginPath();
      const steps = 48;
      for (let s = 0; s <= steps; s++) {
        const u = s / steps;
        const x = cx - radius + u * radius * 2;
        const y = yBase + Math.sin(u * Math.PI * 2.2 + phase) * amp;
        if (s === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
      }

      if (mode === "wireframe") {
        ctx.strokeStyle = palette[layer];
        ctx.lineWidth = 1.6;
        ctx.stroke();
      } else {
        const band = radius * 0.19;
        for (let s = steps; s >= 0; s--) {
          const u = s / steps;
          const x = cx - radius + u * radius * 2;
          const y = yBase + band + Math.sin(u * Math.PI * 2.2 + phase + 0.35) * (amp * 0.85);
          ctx.lineTo(x, y);
        }
        ctx.closePath();
        ctx.fillStyle = palette[layer];
        ctx.globalAlpha = mode === "cascade" ? (0.45 + layer * 0.11) : 0.94;
        ctx.fill();
      }
    }
    ctx.restore();

    // Orbiting gold particles
    ctx.globalAlpha = 1;
    for (const p of particles) {
      const angle = p.t + t * p.speed * (mode === "cascade" ? 1.5 : 0.7);
      const drift = radius * (0.94 + Math.sin(t * 2 + p.layer + p.offset * 6) * 0.12);
      const px = cx + Math.cos(angle) * drift;
      const py = cy + Math.sin(angle) * drift * 0.92;
      ctx.beginPath();
      ctx.arc(px, py, p.size, 0, Math.PI * 2);
      ctx.fillStyle = mode === "wireframe" ? "rgba(255,216,102,0.75)" : palette[p.layer];
      ctx.globalAlpha = 0.25 + 0.55 * (0.5 + 0.5 * Math.sin(t * 3 + p.t));
      ctx.fill();
    }
    ctx.globalAlpha = 1;
    requestAnimationFrame(draw);
  }
  requestAnimationFrame(draw);
})();
</script>
</body>
</html>
"""#

    static let emblemSVG = #"""
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 320" width="320" height="320">
  <defs>
    <clipPath id="emblem-circle">
      <circle cx="160" cy="160" r="126"/>
    </clipPath>
    <linearGradient id="gold-1" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#ffe066"/>
      <stop offset="100%" stop-color="#eab01e"/>
    </linearGradient>
    <linearGradient id="gold-2" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#f5c022"/>
      <stop offset="100%" stop-color="#c97f10"/>
    </linearGradient>
  </defs>
  <circle cx="160" cy="160" r="132" fill="none" stroke="rgba(245,192,34,0.28)" stroke-width="1.5"/>
  <g clip-path="url(#emblem-circle)">
    <rect x="20" y="20" width="280" height="280" fill="#141317"/>
    <path d="M24,90 C90,54 150,126 218,86 C252,66 280,74 298,86 L298,118 C272,108 248,104 218,120 C150,156 90,90 24,124 Z" fill="url(#gold-1)"/>
    <path d="M24,132 C94,96 154,166 222,126 C256,106 282,114 298,124 L298,158 C272,148 248,144 218,162 C152,200 92,132 24,166 Z" fill="url(#gold-2)" opacity="0.95"/>
    <path d="M24,174 C96,138 156,208 224,168 C256,148 282,156 298,168 L298,200 C272,190 246,188 218,204 C150,242 90,174 24,208 Z" fill="url(#gold-1)" opacity="0.9"/>
    <path d="M24,216 C96,182 156,250 224,210 C256,192 282,200 298,210 L298,242 C272,232 246,230 218,246 C150,282 90,218 24,250 Z" fill="url(#gold-2)" opacity="0.86"/>
    <path d="M24,258 C96,226 156,288 224,252 C256,236 282,242 298,252 L298,286 L24,286 Z" fill="#b56f12" opacity="0.82"/>
  </g>
</svg>
"""#

    static let sampleMP4Base64 = """
AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAOCbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAABkAAAQAA
AQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAgAAAq10cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAABkAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAA
AAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAPAAAADwAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAZAAAAAAAABAAAAAAIl
bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAA8AAAAYABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl
b0hhbmRsZXIAAAAB0G1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAA
AQAAAZBzdGJsAAAAuHN0c2QAAAAAAAAAAQAAAKhhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAPAA8ABIAAAASAAAAAAA
AAABFUxhdmM2MS4xOS4xMDAgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAALmF2Y0MBQsAe/+EAFmdCwB7ZA8fsBEAAAAMAQAAA
B4PFi5IBAAVoy4CEsgAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAALeOAAC3jgAAABhzdHRzAAAAAAAAAAEAAAAYAAAE
AAAAABRzdHNzAAAAAAAAAAEAAAABAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAYAAAAAQAAAHRzdHN6AAAAAAAAAAAAAAAYAAAM
9AAAAaQAAAETAAAA4wAAAN8AAAD/AAABEgAAASIAAAE1AAABEAAAAScAAAETAAABGAAAAU8AAAFhAAAA/wAAAPEAAAEDAAAA
9gAAAQEAAADqAAAAwQAAAKoAAACQAAAAFHN0Y28AAAAAAAAAAQAAA7IAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAA
AAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAwAAAACGZy
ZWUAACS+bWRhdAAAAnEGBf//bdxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjQgcjMxMDggMzFlMTlmOSAtIEguMjY0
L01QRUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjMgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0
bWwgLSBvcHRpb25zOiBjYWJhYz0wIHJlZj0zIGRlYmxvY2s9MTowOjAgYW5hbHlzZT0weDE6MHgxMTEgbWU9aGV4IHN1Ym1l
PTcgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MSBtZV9yYW5nZT0xNiBjaHJvbWFfbWU9MSB0cmVsbGlzPTEg
OHg4ZGN0PTAgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9LTIgdGhyZWFkcz03
IGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJh
eV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MCB3ZWlnaHRwPTAga2V5aW50PTI1MCBrZXlpbnRfbWlu
PTE1IHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NDAgcmM9Y3JmIG1idHJlZT0xIGNyZj0zNC4w
IHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAKe2WIhA7x
GKAAI4Mc0nJycnJycnJycnJycnJ11111G11111111111111///wXAm4AFfRKXoPnG/8Ai8Cqkbcb7/335AXjuAjo8jPAE36Z
UZ/kAHg4cw3rZ7NDUf1+46r/ob3CWXhhf5m+A6plo3WXf/19eHYdzQUBzLys2vzDuER8Dg7tt///QKg6IJIcHg4jNA4jNYgT
IgTP/viug6HAE1PQcuCan9lBuVGWQ0GWj//qvsFol4INHdwQm1hEALcM5OTx7tMN1PXXXXXXaLqvqv+g0CwCX2/G4z9cIOPd
BR5wP0KsMyBqPTT+v1XUBWHcNJqcz9+vD4nqPeELcKgwxxb/+o/BafAheU14RMTUQ6MuF52Hm2KgnFMCkQjPCuWS5f//96Do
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
"""
}
#endif
