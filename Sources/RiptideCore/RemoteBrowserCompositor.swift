import CoreGraphics
import Foundation
import ImageIO

/// Reusable offscreen BGRA8888 compositor for shared Chrome delta frames,
/// vertical Scroll-CopyRect (`memmove`), dirty-rect WebP/JPEG patches, and
/// instant per-tab frame reuse. Runs off the main actor.
public actor RemoteBrowserFrameCompositor {
    private final class TabCanvas {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let context: CGContext
        let buffer: UnsafeMutableRawPointer
        var snapshot: CGImage?

        init?(width: Int, height: Int) {
            guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
            let bpr = width * 4
            let byteCount = bpr * height
            guard let ptr = calloc(1, byteCount) else { return nil }
            let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let ctx = CGContext(
                data: ptr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo
            ) else {
                free(ptr)
                return nil
            }
            ctx.interpolationQuality = .medium
            self.width = width
            self.height = height
            self.bytesPerRow = bpr
            self.context = ctx
            self.buffer = ptr
        }

        deinit {
            free(buffer)
        }

        func drawFull(_ image: CGImage) {
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            snapshot = context.makeImage()
        }

        func scrollVertical(dyCanvas: Int, topCanvas: Int, bottomCanvas: Int) {
            let top = max(0, min(height, topCanvas))
            let bot = max(top, min(height, bottomCanvas))
            let bandH = bot - top
            guard bandH > 0, dyCanvas != 0, abs(dyCanvas) < bandH else { return }
            let rowsToMove = bandH - abs(dyCanvas)
            let byteCount = rowsToMove * bytesPerRow
            if dyCanvas > 0 {
                // Content moves UP: row [top + dy .. bot) -> [top .. bot - dy)
                let src = buffer.advanced(by: (top + dyCanvas) * bytesPerRow)
                let dst = buffer.advanced(by: top * bytesPerRow)
                memmove(dst, src, byteCount)
            } else {
                // Content moves DOWN: row [top .. bot + dy) -> [top - dy .. bot)
                let shift = -dyCanvas
                let src = buffer.advanced(by: top * bytesPerRow)
                let dst = buffer.advanced(by: (top + shift) * bytesPerRow)
                memmove(dst, src, byteCount)
            }
        }

        func drawPatch(_ image: CGImage, topDownRect: CGRect) {
            // Convert top-down coordinates (origin top-left) into CGContext coordinates (origin bottom-left).
            let cgY = Double(height) - topDownRect.origin.y - topDownRect.size.height
            let rect = CGRect(x: topDownRect.origin.x, y: cgY, width: topDownRect.size.width, height: topDownRect.size.height)
            context.draw(image, in: rect)
        }

        func finalizeSnapshot() -> CGImage? {
            let img = context.makeImage()
            snapshot = img
            return img
        }
    }

    public struct Output: @unchecked Sendable {
        public let image: CGImage
        public let size: CGSize
        public let tabID: String?
    }

    private var canvases: [String: TabCanvas] = [:]
    private var lruOrder: [String] = []
    private let maxCachedTabs: Int

    public init(maxCachedTabs: Int = 6) {
        self.maxCachedTabs = max(1, maxCachedTabs)
    }

    public func clear() {
        canvases.removeAll()
        lruOrder.removeAll()
    }

    public func apply(_ event: RemoteBrowserEvent) -> Output? {
        let key = event.tabID ?? "__default__"
        // Reject malformed geometry before converting offsets or touching
        // the existing canvas. A partial patch would corrupt later frames.
        let width = event.srcW ?? canvases[key]?.width ?? 4096
        let height = event.srcH ?? canvases[key]?.height ?? 4096
        guard (1...4096).contains(width), (1...4096).contains(height),
              (-height...height).contains(event.scrollDY ?? 0),
              (0...height).contains(event.scrollTop ?? 0),
              (0...height).contains(event.scrollBottom ?? height) else { return nil }
        for patch in event.patches ?? [] {
            guard (1...width).contains(patch.w), (1...height).contains(patch.h),
                  (0...(width - patch.w)).contains(patch.x),
                  (0...(height - patch.h)).contains(patch.y) else { return nil }
        }

        // 1. Instant cached tab reuse (zero pixel decode).
        if event.cached == true, let canvas = canvases[key] {
            touchLRU(key)
            var mutated = false
            if let patches = event.patches, !patches.isEmpty {
                applyPatches(patches, to: canvas, srcW: event.srcW, srcH: event.srcH)
                mutated = true
            }
            if let img = mutated ? canvas.finalizeSnapshot() : (canvas.snapshot ?? canvas.finalizeSnapshot()) {
                return Output(image: img, size: CGSize(width: canvas.width, height: canvas.height), tabID: event.tabID)
            }
            return nil
        }

        // 2. Full keyframe (WebP, JPEG, or PNG).
        if let b64 = event.data, !b64.isEmpty {
            guard let decoded = decodeCGImage(base64: b64) else { return nil }
            let w = decoded.width
            let h = decoded.height
            let canvas: TabCanvas
            if let existing = canvases[key], existing.width == w, existing.height == h {
                canvas = existing
            } else if let created = TabCanvas(width: w, height: h) {
                canvases[key] = created
                canvas = created
            } else {
                return Output(image: decoded, size: CGSize(width: w, height: h), tabID: event.tabID)
            }
            touchLRU(key)
            canvas.drawFull(decoded)
            guard let img = canvas.snapshot else { return nil }
            return Output(image: img, size: CGSize(width: w, height: h), tabID: event.tabID)
        }

        // 3. Delta frame (Scroll-CopyRect and/or dirty-rect patches).
        guard let canvas = canvases[key] else { return nil }
        touchLRU(key)

        let srcW = max(1, event.srcW ?? canvas.width)
        let srcH = max(1, event.srcH ?? canvas.height)
        let sy = Double(canvas.height) / Double(srcH)

        if let scrollDY = event.scrollDY, scrollDY != 0 {
            let dyCanvas = Int((Double(scrollDY) * sy).rounded())
            let topCanvas = Int((Double(event.scrollTop ?? 0) * sy).rounded())
            let botCanvas = Int((Double(event.scrollBottom ?? srcH) * sy).rounded())
            canvas.scrollVertical(dyCanvas: dyCanvas, topCanvas: topCanvas, bottomCanvas: botCanvas)
        }

        if let patches = event.patches, !patches.isEmpty {
            applyPatches(patches, to: canvas, srcW: srcW, srcH: srcH)
        }

        guard let img = canvas.finalizeSnapshot() else { return nil }
        return Output(image: img, size: CGSize(width: canvas.width, height: canvas.height), tabID: event.tabID)
    }

    private func applyPatches(_ patches: [RemoteBrowserFramePatch], to canvas: TabCanvas, srcW: Int?, srcH: Int?) {
        let sw = max(1, srcW ?? canvas.width)
        let sh = max(1, srcH ?? canvas.height)
        let sx = Double(canvas.width) / Double(sw)
        let sy = Double(canvas.height) / Double(sh)
        for patch in patches {
            guard patch.w > 0, patch.h > 0, let decoded = decodeCGImage(base64: patch.data) else { continue }
            let dx = floor(Double(patch.x) * sx)
            let dy = floor(Double(patch.y) * sy)
            let dw = max(1, ceil(Double(patch.x + patch.w) * sx) - dx)
            let dh = max(1, ceil(Double(patch.y + patch.h) * sy) - dy)
            canvas.drawPatch(decoded, topDownRect: CGRect(x: dx, y: dy, width: dw, height: dh))
        }
    }

    private func touchLRU(_ key: String) {
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
        while lruOrder.count > maxCachedTabs {
            let evicted = lruOrder.removeFirst()
            canvases.removeValue(forKey: evicted)
        }
    }

    private let decodeOptions: CFDictionary = [
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceShouldAllowFloat: false,
    ] as CFDictionary

    private func decodeCGImage(base64: String) -> CGImage? {
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, decodeOptions)
    }
}
