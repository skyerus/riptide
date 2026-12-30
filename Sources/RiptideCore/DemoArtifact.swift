import CryptoKit
import Foundation

public enum DemoItemKind: String, Codable, Equatable, Hashable, Sendable {
    case html
    case video
    case svg

    public var defaultLabel: String {
        switch self {
        case .html: "Interactive"
        case .video: "Video"
        case .svg: "SVG"
        }
    }

    public var systemImage: String {
        switch self {
        case .html: "sparkles.rectangle.stack"
        case .video: "play.rectangle.fill"
        case .svg: "square.on.circle"
        }
    }
}

public struct DemoAssetPayload: Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public let sha256: String?

    public init(data: Data, mimeType: String, sha256: String? = nil) {
        self.data = data
        self.mimeType = mimeType
        self.sha256 = sha256
    }

    public var preferredFileExtension: String {
        switch mimeType.lowercased() {
        case "video/quicktime": "mov"
        case "video/webm": "webm"
        case "video/mp4", "video/x-m4v": "mp4"
        case "image/svg+xml": "svg"
        case "image/png": "png"
        case "image/jpeg": "jpg"
        case "image/webp": "webp"
        case "text/html": "html"
        default: "bin"
        }
    }
}

public enum DemoItemSource: Equatable, Hashable, Sendable {
    case stagedAsset(id: UUID, mimeType: String, byteSize: Int?, sha256: String?)
    case inlineHTML(String)
    case inlineSVG(String)
    case remoteVideo(URL)

    public var stagedAssetID: UUID? {
        if case .stagedAsset(let id, _, _, _) = self { return id }
        return nil
    }

    public var expectedSHA256: String? {
        if case .stagedAsset(_, _, _, let digest) = self { return digest }
        return nil
    }
}

public struct DemoItem: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let kind: DemoItemKind
    public let label: String
    public let source: DemoItemSource
    public let posterAssetID: UUID?
    public let posterURL: URL?
    public let aspectRatio: Double?
    public let preferredHeight: Int?
    public let autoplay: Bool
    public let loop: Bool
    public let muted: Bool

    public init(
        id: String,
        kind: DemoItemKind,
        label: String? = nil,
        source: DemoItemSource,
        posterAssetID: UUID? = nil,
        posterURL: URL? = nil,
        aspectRatio: Double? = nil,
        preferredHeight: Int? = nil,
        autoplay: Bool = false,
        loop: Bool = false,
        muted: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.label = label ?? kind.defaultLabel
        self.source = source
        self.posterAssetID = posterAssetID
        self.posterURL = posterURL
        self.aspectRatio = aspectRatio
        self.preferredHeight = preferredHeight
        self.autoplay = autoplay
        self.loop = loop
        self.muted = muted
    }
}

/// Harness-agnostic native inline demo showcase parsed from a fenced ```demo JSON block.
public struct DemoArtifact: Equatable, Hashable, Identifiable, Sendable {
    public static let maxItems = 4
    public static let maxAssetByteLimit = 32 * 1024 * 1024
    public static let maxInlineByteLimit = 256 * 1024
    public static let mediaChunkSize = 512 * 1024

    public let id: String
    public let title: String
    public let subtitle: String?
    public let badge: String?
    public let caption: String?
    public let items: [DemoItem]

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        badge: String? = nil,
        caption: String? = nil,
        items: [DemoItem]
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.caption = caption
        self.items = items
    }

    public init?(jsonSource: String) {
        let trimmed = jsonSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        guard let rawTitle = root["title"] as? String,
              let title = Self.cleanSingleLine(rawTitle, maxLength: 160) else {
            return nil
        }

        let demoID: String
        let explicitID = root["demo_id"] ?? root["demoId"] ?? root["id"]
        if let explicitID, !(explicitID is NSNull) {
            guard let rawID = explicitID as? String else { return nil }
            let cleaned = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ActionCard.isValidCardID(cleaned) else { return nil }
            demoID = cleaned
        } else {
            demoID = Self.deterministicID(from: trimmed)
        }

        if let rawSubtitle = root["subtitle"], !(rawSubtitle is NSNull), !(rawSubtitle is String) { return nil }
        if let rawBadge = root["badge"], !(rawBadge is NSNull), !(rawBadge is String) { return nil }
        if let rawCaption = root["caption"], !(rawCaption is NSNull), !(rawCaption is String) { return nil }

        let subtitle = (root["subtitle"] as? String).flatMap { Self.cleanSingleLine($0, maxLength: 160) }
        let badge = (root["badge"] as? String).flatMap { Self.cleanSingleLine($0, maxLength: 40) }
        let caption = (root["caption"] as? String).flatMap { Self.cleanMultiline($0, maxLength: 500) }

        guard let rawItems = root["items"] as? [[String: Any]], !rawItems.isEmpty else {
            return nil
        }

        var seenIDs = Set<String>()
        var parsedItems: [DemoItem] = []
        for (index, entry) in rawItems.prefix(Self.maxItems).enumerated() {
            guard let item = Self.parseItem(entry, index: index, seenIDs: &seenIDs) else {
                return nil
            }
            parsedItems.append(item)
        }
        guard !parsedItems.isEmpty else { return nil }

        self.id = demoID
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.caption = caption
        self.items = parsedItems
    }

    private static func parseItem(_ entry: [String: Any], index: Int, seenIDs: inout Set<String>) -> DemoItem? {
        guard let rawKind = entry["kind"] as? String,
              let kind = DemoItemKind(rawValue: rawKind.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }

        let itemID: String
        if let rawID = entry["id"] as? String, !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cleaned = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ActionCard.isValidActionID(cleaned) else { return nil }
            itemID = cleaned
        } else {
            itemID = "\(kind.rawValue)_\(index + 1)"
        }
        guard seenIDs.insert(itemID).inserted else { return nil }

        let label = (entry["label"] as? String).flatMap { cleanSingleLine($0, maxLength: 40) } ?? kind.defaultLabel

        let rawAssetID = (entry["asset_id"] as? String) ?? (entry["assetId"] as? String)
        let rawHTML = entry["html"] as? String
        let rawSVG = entry["svg"] as? String
        let rawURL = entry["url"] as? String

        let source: DemoItemSource
        if let rawAssetID, let uuid = UUID(uuidString: rawAssetID.trimmingCharacters(in: .whitespacesAndNewlines)) {
            let defaultMIME: String = switch kind {
            case .html: "text/html"
            case .video: "video/mp4"
            case .svg: "image/svg+xml"
            }
            let rawMIME = (entry["mime_type"] as? String) ?? (entry["mimeType"] as? String)
            let mimeType = rawMIME.flatMap { cleanSingleLine($0, maxLength: 80) } ?? defaultMIME
            let rawByteSize = (entry["byte_size"] as? NSNumber)?.intValue ?? (entry["byteSize"] as? NSNumber)?.intValue
            if let rawByteSize, (rawByteSize <= 0 || rawByteSize > maxAssetByteLimit) {
                return nil
            }
            let rawSHA = entry["sha256"] as? String
            let sha256: String?
            if let rawSHA {
                let lowered = rawSHA.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard lowered.wholeMatch(of: /[0-9a-f]{64}/) != nil else { return nil }
                sha256 = lowered
            } else {
                sha256 = nil
            }
            source = .stagedAsset(id: uuid, mimeType: mimeType, byteSize: rawByteSize, sha256: sha256)
        } else if kind == .html, let rawHTML {
            let bytes = rawHTML.utf8.count
            guard bytes > 0, bytes <= maxInlineByteLimit, !rawHTML.contains("\0") else { return nil }
            source = .inlineHTML(rawHTML)
        } else if kind == .svg, let rawSVG {
            let bytes = rawSVG.utf8.count
            guard bytes > 0, bytes <= maxInlineByteLimit, !rawSVG.contains("\0"),
                  rawSVG.lowercased().contains("<svg") else { return nil }
            source = .inlineSVG(rawSVG)
        } else if kind == .video, let rawURL, let url = ActionCard.validWebURL(rawURL) {
            source = .remoteVideo(url)
        } else {
            return nil
        }

        let rawPosterAsset = (entry["poster_asset_id"] as? String) ?? (entry["posterAssetId"] as? String)
        let posterAssetID = rawPosterAsset.flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let rawPosterURL = (entry["poster_url"] as? String) ?? (entry["posterUrl"] as? String)
        let posterURL = rawPosterURL.flatMap(ActionCard.validWebURL)

        let aspectRatio: Double?
        let rawRatio = entry["aspect_ratio"] ?? entry["aspectRatio"]
        if let rawRatio, !(rawRatio is NSNull) {
            guard let number = rawRatio as? NSNumber, !Self.isJSONBoolean(number) else { return nil }
            let value = number.doubleValue
            guard value.isFinite, (0.25...4.0).contains(value) else { return nil }
            aspectRatio = value
        } else {
            aspectRatio = nil
        }

        let preferredHeight: Int?
        let rawHeight = entry["height"]
        if let rawHeight, !(rawHeight is NSNull) {
            guard let number = rawHeight as? NSNumber, !Self.isJSONBoolean(number) else { return nil }
            let value = number.intValue
            guard (160...480).contains(value) else { return nil }
            preferredHeight = value
        } else {
            preferredHeight = nil
        }

        let autoplay = (entry["autoplay"] as? Bool) ?? false
        let loop = (entry["loop"] as? Bool) ?? false
        let muted = (entry["muted"] as? Bool) ?? false

        return DemoItem(
            id: itemID,
            kind: kind,
            label: label,
            source: source,
            posterAssetID: posterAssetID,
            posterURL: posterURL,
            aspectRatio: aspectRatio,
            preferredHeight: preferredHeight,
            autoplay: autoplay,
            loop: loop,
            muted: muted
        )
    }

    public static func verifyDigest(_ data: Data, expectedSHA256: String?) -> Bool {
        guard let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !expected.isEmpty else {
            return true
        }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return actual == expected
    }

    /// Strict CSP for offline-safe interactive HTML5/Canvas/SVG demos inside a non-persistent WKWebView.
    public static let htmlSandboxCSP =
        "default-src 'none'; script-src 'unsafe-inline' blob:; style-src 'unsafe-inline'; " +
        "img-src data: blob:; font-src data:; media-src data: blob:; worker-src blob:; " +
        "connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"

    /// Strict zero-script CSP for standalone SVG rendering.
    public static let svgSandboxCSP =
        "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'"

    private enum HTMLPrologueInsertion {
        case afterHeadTag(String.Index)
        case afterHTMLTag(String.Index)
        case wrapDocument
    }

    private static func isASCIIWhitespace(_ char: Character) -> Bool {
        char == " " || char == "\t" || char == "\n" || char == "\r" || char == "\u{000C}"
    }

    private static func isTagNameBoundary(_ char: Character) -> Bool {
        isASCIIWhitespace(char) || char == ">" || char == "/"
    }

    private static func hasCaseInsensitivePrefix(_ source: String, at index: String.Index, prefix: String) -> Bool {
        var i = index
        for expected in prefix {
            guard i < source.endIndex, source[i].lowercased() == String(expected) else {
                return false
            }
            i = source.index(after: i)
        }
        return true
    }

    /// Scans an HTML start tag starting at `<` using quote-aware parsing so `>` inside
    /// quoted attribute values cannot terminate the tag early. Returns the index immediately
    /// after the closing `>`, or `nil` if the tag is malformed or unclosed.
    private static func scanStartTagEnd(in source: String, from start: String.Index) -> String.Index? {
        var i = source.index(after: start)
        var quote: Character?
        while i < source.endIndex {
            let ch = source[i]
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                return source.index(after: i)
            }
            i = source.index(after: i)
        }
        return nil
    }

    /// Locates a safe CSP `<meta>` insertion point strictly outside HTML comments, strictly
    /// outside quoted attributes, and strictly before any executable or body markup.
    private static func findSafeHeadInjectionPoint(in rawHTML: String) -> HTMLPrologueInsertion {
        var index = rawHTML.startIndex
        if index < rawHTML.endIndex, rawHTML[index] == "\u{FEFF}" {
            index = rawHTML.index(after: index)
        }

        var htmlTagEnd: String.Index?

        while index < rawHTML.endIndex {
            while index < rawHTML.endIndex, isASCIIWhitespace(rawHTML[index]) {
                index = rawHTML.index(after: index)
            }
            guard index < rawHTML.endIndex else { break }

            // Skip complete HTML comments; unclosed comments fail closed before the comment.
            if rawHTML[index...].hasPrefix("<!--") {
                let commentBodyStart = rawHTML.index(index, offsetBy: 4)
                guard let closeRange = rawHTML.range(of: "-->", range: commentBodyStart..<rawHTML.endIndex) else {
                    return htmlTagEnd.map(HTMLPrologueInsertion.afterHTMLTag) ?? .wrapDocument
                }
                index = closeRange.upperBound
                continue
            }

            // Allow leading <!doctype ...> before <html>/<head>.
            if htmlTagEnd == nil, hasCaseInsensitivePrefix(rawHTML, at: index, prefix: "<!doctype") {
                let afterKeyword = rawHTML.index(index, offsetBy: 9)
                if afterKeyword < rawHTML.endIndex, isASCIIWhitespace(rawHTML[afterKeyword]) || rawHTML[afterKeyword] == ">" {
                    guard let doctypeEnd = scanStartTagEnd(in: rawHTML, from: index) else {
                        return .wrapDocument
                    }
                    index = doctypeEnd
                    continue
                }
                return .wrapDocument
            }

            // Allow one leading <html ...> start tag before <head>.
            if htmlTagEnd == nil, hasCaseInsensitivePrefix(rawHTML, at: index, prefix: "<html") {
                let afterTag = rawHTML.index(index, offsetBy: 5)
                if afterTag < rawHTML.endIndex, isTagNameBoundary(rawHTML[afterTag]) {
                    guard let tagEnd = scanStartTagEnd(in: rawHTML, from: index) else {
                        return .wrapDocument
                    }
                    htmlTagEnd = tagEnd
                    index = tagEnd
                    continue
                }
                return .wrapDocument
            }

            // Allow a real prologue <head ...> start tag only before any other markup.
            if hasCaseInsensitivePrefix(rawHTML, at: index, prefix: "<head") {
                let afterTag = rawHTML.index(index, offsetBy: 5)
                if afterTag < rawHTML.endIndex, isTagNameBoundary(rawHTML[afterTag]) {
                    guard let tagEnd = scanStartTagEnd(in: rawHTML, from: index) else {
                        return htmlTagEnd.map(HTMLPrologueInsertion.afterHTMLTag) ?? .wrapDocument
                    }
                    return .afterHeadTag(tagEnd)
                }
            }

            // Any other token (<script>, <div>, <body>, text, etc.) stops prologue scanning
            // so CSP is always injected strictly before executable markup.
            return htmlTagEnd.map(HTMLPrologueInsertion.afterHTMLTag) ?? .wrapDocument
        }

        return htmlTagEnd.map(HTMLPrologueInsertion.afterHTMLTag) ?? .wrapDocument
    }

    /// Wraps or augments an HTML document with strict offline-sandbox CSP and mobile viewport tags.
    public static func sandboxedHTMLDocument(for rawHTML: String) -> String {
        let cspMeta = #"<meta http-equiv="Content-Security-Policy" content="\#(htmlSandboxCSP)">"#
        let viewportMeta = #"<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">"#
        let baseStyle = #"<style>html,body{-webkit-tap-highlight-color:transparent;touch-action:manipulation;}</style>"#

        let lower = rawHTML.lowercased()
        let injection = cspMeta + (lower.contains("name=\"viewport\"") || lower.contains("name='viewport'") ? "" : viewportMeta) + baseStyle

        switch findSafeHeadInjectionPoint(in: rawHTML) {
        case .afterHeadTag(let headEnd):
            var copy = rawHTML
            copy.insert(contentsOf: "\n" + injection + "\n", at: headEnd)
            return copy
        case .afterHTMLTag(let htmlEnd):
            var copy = rawHTML
            copy.insert(contentsOf: "\n<head><meta charset=\"utf-8\">\(injection)</head>\n", at: htmlEnd)
            return copy
        case .wrapDocument:
            return """
            <!doctype html>
            <html lang="en">
            <head>
            <meta charset="utf-8">
            \(injection)
            <style>
              html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #0f0f12; color: #f2f0f1; overflow: hidden; }
            </style>
            </head>
            <body>
            \(rawHTML)
            </body>
            </html>
            """
        }
    }

    /// Wraps standalone SVG markup into a clean, responsive vector canvas document.
    public static func sandboxedSVGDocument(for rawSVG: String) -> String {
        """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=6, user-scalable=yes">
        <meta http-equiv="Content-Security-Policy" content="\(svgSandboxCSP)">
        <style>
          * { box-sizing: border-box; }
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: #111114;
            display: flex;
            align-items: center;
            justify-content: center;
            overflow: hidden;
          }
          .stage {
            width: 100%;
            height: 100%;
            padding: 16px;
            display: flex;
            align-items: center;
            justify-content: center;
          }
          .stage svg {
            max-width: 100%;
            max-height: 100%;
            width: auto;
            height: auto;
            display: block;
          }
        </style>
        </head>
        <body>
        <div class="stage">\(rawSVG)</div>
        </body>
        </html>
        """
    }

    private static func isJSONBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func deterministicID(from source: String) -> String {
        let digest = SHA256.hash(data: Data(source.utf8))
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return "demo_\(hex)"
    }

    private static func cleanSingleLine(_ raw: String, maxLength: Int) -> String? {
        let stripped = String(raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F || scalar == "\n" || scalar == "\r" || scalar == "\t"
        })
        let collapsed = stripped
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxLength))
    }

    private static func cleanMultiline(_ raw: String, maxLength: Int) -> String? {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let filtered = String(normalized.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        return filtered.isEmpty ? nil : String(filtered.prefix(maxLength))
    }
}

/// Persistent on-device cache for downloaded staged demo assets (enables native AVPlayer file URLs & instant re-opens).
public actor DemoAssetCache {
    public static let shared = DemoAssetCache()

    private let directory: URL
    private var inFlight: [UUID: Task<CachedDemoAsset, any Error>] = [:]

    public struct CachedDemoAsset: Equatable, Sendable {
        public let fileURL: URL
        public let mimeType: String
        public let data: Data
    }

    public init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        .appendingPathComponent("RiptideDemoCache", isDirectory: true)) {
        self.directory = directory
    }

    public func load(
        assetID: UUID,
        expectedMIMEType: String,
        expectedSHA256: String?,
        fetcher: @escaping @Sendable (UUID) async throws -> DemoAssetPayload
    ) async throws -> CachedDemoAsset {
        let ext = DemoAssetPayload(data: Data(), mimeType: expectedMIMEType).preferredFileExtension
        let cachedURL = fileURL(for: assetID, extension: ext)
        if let existing = try? Data(contentsOf: cachedURL), !existing.isEmpty,
           DemoArtifact.verifyDigest(existing, expectedSHA256: expectedSHA256) {
            return CachedDemoAsset(fileURL: cachedURL, mimeType: expectedMIMEType, data: existing)
        }

        if let running = inFlight[assetID] {
            return try await running.value
        }

        let dir = directory
        let task = Task<CachedDemoAsset, any Error> {
            let payload = try await fetcher(assetID)
            guard !payload.data.isEmpty,
                  payload.data.count <= DemoArtifact.maxAssetByteLimit,
                  DemoArtifact.verifyDigest(payload.data, expectedSHA256: expectedSHA256 ?? payload.sha256) else {
                throw DemoAssetError.corruptAsset
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let resolvedExt = payload.preferredFileExtension
            let destination = dir.appendingPathComponent("\(assetID.uuidString.lowercased()).\(resolvedExt)")
            try payload.data.write(to: destination, options: [.atomic, .completeFileProtection])
            return CachedDemoAsset(fileURL: destination, mimeType: payload.mimeType, data: payload.data)
        }
        inFlight[assetID] = task
        defer { inFlight.removeValue(forKey: assetID) }
        return try await task.value
    }

    public func writeInlineExport(id: String, data: Data, fileExtension: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeID = String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }.prefix(48))
        let name = safeID.isEmpty ? "demo" : safeID
        let destination = directory.appendingPathComponent("\(name).\(fileExtension)")
        try data.write(to: destination, options: [.atomic, .completeFileProtection])
        return destination
    }

    private func fileURL(for assetID: UUID, extension ext: String) -> URL {
        directory.appendingPathComponent("\(assetID.uuidString.lowercased()).\(ext)")
    }
}

public enum DemoAssetError: LocalizedError, Equatable, Sendable {
    case unavailable
    case corruptAsset

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Demo media isn’t available on this connection."
        case .corruptAsset: "The demo media failed integrity verification."
        }
    }
}
