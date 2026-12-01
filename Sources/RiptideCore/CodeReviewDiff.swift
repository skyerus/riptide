import Foundation

public struct CodeReviewDiff: Equatable, Sendable {
    public struct Location: Equatable, Sendable {
        public enum Side: String, Sendable { case old, new }

        public let path: String
        public let side: Side
        public let line: Int

        public var label: String { "\(path) (\(side.rawValue) line \(line))" }
    }

    public struct Comment: Equatable, Sendable {
        public let location: Location
        public let text: String

        public init?(location: Location, text: String) {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            self.location = location
            self.text = text
        }

        public static func append(_ comments: [Self], to draft: String) -> String {
            guard !comments.isEmpty else { return draft }
            let review = comments.map { comment in
                let location = comment.location
                return "- \(String(reflecting: location.path)) (\(location.side.rawValue) line \(location.line))\n\(comment.text)"
            }.joined(separator: "\n\n")
            return (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : draft + "\n\n")
                + "Review comments\n\n" + review
        }
    }

    public struct File: Equatable, Identifiable, Sendable {
        public let id: Int
        public let oldPath: String?
        public let newPath: String?
        public let lines: [UnifiedDiff.Line]

        public var path: String { newPath ?? oldPath ?? "Patch" }
        public var additions: Int { lines.count { $0.kind == .addition } }
        public var deletions: Int { lines.count { $0.kind == .deletion } }

        public func location(for line: UnifiedDiff.Line) -> Location? {
            if let path = newPath, let number = line.newNumber, number > 0 {
                return Location(path: path, side: .new, line: number)
            }
            if let path = oldPath, let number = line.oldNumber, number > 0 {
                return Location(path: path, side: .old, line: number)
            }
            return nil
        }
    }

    private static let lineLimit = 8_000

    public let files: [File]
    public let truncated: Bool

    public init(_ source: String) {
        let diff = UnifiedDiff(source, limit: Self.lineLimit)
        var files: [File] = []
        var oldPath: String?
        var newPath: String?
        var sawOldHeader = false
        var sawBinaryPatch = false
        var lines: [UnifiedDiff.Line] = []

        func finishFile() {
            guard !lines.isEmpty || oldPath != nil || newPath != nil else { return }
            files.append(File(id: files.count, oldPath: oldPath, newPath: newPath, lines: lines))
            lines = []
            oldPath = nil
            newPath = nil
            sawOldHeader = false
            sawBinaryPatch = false
        }

        for line in diff.lines {
            if line.kind == .file {
                if line.text.hasPrefix("diff --git ") {
                    finishFile()
                    (oldPath, newPath) = Self.gitPaths(line.text.dropFirst(11))
                    continue
                }
                if line.text.hasPrefix("--- ") {
                    if sawOldHeader || sawBinaryPatch { finishFile() }
                    sawOldHeader = true
                    oldPath = Self.markerPath(line.text.dropFirst(4))
                    continue
                }
                if line.text.hasPrefix("+++ ") {
                    newPath = Self.markerPath(line.text.dropFirst(4))
                    continue
                }
            } else if line.kind == .metadata {
                if line.text.hasPrefix("deleted file mode ") { newPath = nil }
                if line.text.hasPrefix("new file mode ") { oldPath = nil }
                if line.text.hasPrefix("Binary files ") || line.text == "GIT binary patch" { sawBinaryPatch = true }
                if line.text.hasPrefix("rename from ") || line.text.hasPrefix("copy from ") {
                    oldPath = Self.path(line.text.dropFirst(10))
                    continue
                }
                if line.text.hasPrefix("rename to ") || line.text.hasPrefix("copy to ") {
                    newPath = Self.path(line.text.dropFirst(8))
                    continue
                }
            }
            lines.append(line)
        }
        finishFile()
        self.files = files
        truncated = diff.truncated
    }

    init(changes: [CodexFileChange.Change]) {
        var remaining = Self.lineLimit
        var files: [File] = []
        var truncated = false
        for change in changes {
            guard remaining > 0 else {
                truncated = true
                break
            }
            let diff: UnifiedDiff
            switch change.kind {
            case .update:
                diff = UnifiedDiff(change.diff, limit: remaining)
            case .add, .delete:
                // App Server supplies raw file contents for whole-file additions and removals.
                let addition = change.kind == .add
                var lineNumber = 0
                var text = ""
                change.diff.enumerateLines { line, stop in
                    guard lineNumber < remaining else {
                        truncated = true
                        stop = true
                        return
                    }
                    lineNumber += 1
                    text += (addition ? "+" : "-") + line + "\n"
                }
                let oldRange = addition ? "0,0" : "1,\(lineNumber)"
                let newRange = addition ? "1,\(lineNumber)" : "0,0"
                diff = UnifiedDiff(text.isEmpty ? "" : "@@ -\(oldRange) +\(newRange) @@\n" + text, limit: remaining)
            }
            remaining -= diff.lines.count
            truncated = truncated || diff.truncated
            files.append(File(id: files.count, oldPath: change.oldPath, newPath: change.newPath, lines: diff.lines))
        }
        self.files = files
        self.truncated = truncated
    }

    private static func markerPath(_ source: Substring) -> String? {
        let name = source.first == "\"" ? source : source.prefix(while: { $0 != "\t" })
        guard let result = path(name), result != "/dev/null" else { return nil }
        return stripGitPrefix(result)
    }

    private static func gitPaths(_ header: Substring) -> (String?, String?) {
        if header.first == "\"", let old = quotedPath(header),
           let new = path(old.remainder.drop(while: \.isWhitespace)) {
            return (stripGitPrefix(old.value), stripGitPrefix(new))
        }
        if let boundary = header.range(of: " \"b/"),
           let new = path(header[header.index(after: boundary.lowerBound)...]) {
            return (stripGitPrefix(String(header[..<boundary.lowerBound])), stripGitPrefix(new))
        }
        // Git leaves ordinary spaces unquoted. Match equal paths before using the final delimiter.
        var boundary = header.range(of: " b/")
        var lastBoundary = boundary
        while let candidate = boundary {
            let old = String(header[..<candidate.lowerBound])
            let new = String(header[header.index(after: candidate.lowerBound)...])
            if stripGitPrefix(old) == stripGitPrefix(new) {
                return (stripGitPrefix(old), stripGitPrefix(new))
            }
            lastBoundary = candidate
            boundary = header.range(of: " b/", range: candidate.upperBound..<header.endIndex)
        }
        guard let lastBoundary else { return (nil, nil) }
        return (stripGitPrefix(String(header[..<lastBoundary.lowerBound])),
                stripGitPrefix(String(header[header.index(after: lastBoundary.lowerBound)...])))
    }

    private static func stripGitPrefix(_ name: String) -> String {
        name.hasPrefix("a/") || name.hasPrefix("b/") ? String(name.dropFirst(2)) : name
    }

    private static func path(_ source: Substring) -> String? {
        guard !source.isEmpty else { return nil }
        return source.first == "\"" ? quotedPath(source)?.value : String(source)
    }

    private static func quotedPath(_ source: Substring) -> (value: String, remainder: Substring)? {
        var bytes: [UInt8] = []
        var index = source.utf8.index(after: source.utf8.startIndex)
        while index < source.utf8.endIndex {
            let byte = source.utf8[index]
            source.utf8.formIndex(after: &index)
            switch byte {
            case 34:
                guard !bytes.isEmpty, let value = String(bytes: bytes, encoding: .utf8) else { return nil }
                return (value, source[index...])
            case 92:
                guard index < source.utf8.endIndex else { return nil }
                let escaped = source.utf8[index]
                source.utf8.formIndex(after: &index)
                switch escaped {
                case 34, 92: bytes.append(escaped)
                case 97: bytes.append(7)
                case 98: bytes.append(8)
                case 102: bytes.append(12)
                case 110: bytes.append(10)
                case 114: bytes.append(13)
                case 116: bytes.append(9)
                case 118: bytes.append(11)
                case 48...51:
                    var value = escaped - 48
                    for _ in 0..<2 {
                        guard index < source.utf8.endIndex, (48...55).contains(source.utf8[index]) else { return nil }
                        value = value * 8 + (source.utf8[index] - 48)
                        source.utf8.formIndex(after: &index)
                    }
                    bytes.append(value)
                default: return nil
                }
            default:
                bytes.append(byte)
            }
        }
        return nil
    }
}

public struct CodexFileChange: Equatable, Identifiable, Sendable {
    struct Change: Equatable, Sendable {
        enum Kind: String, Sendable { case add, delete, update }

        let oldPath: String?
        let newPath: String?
        let kind: Kind
        let diff: String

        init?(_ value: JSON) {
            guard let path = value["path"]?.string, !path.isEmpty, let kindValue = value["kind"],
                  let name = kindValue["type"]?.string, let kind = Kind(rawValue: name),
                  let diff = value["diff"]?.string else { return nil }
            oldPath = kind == .add ? nil : path
            newPath = kind == .delete ? nil : kindValue["move_path"]?.string ?? path
            self.kind = kind
            self.diff = diff
        }
    }

    public let id: String
    private let changes: [Change]

    init?(_ item: JSON) {
        guard item["type"] == "fileChange", item["status"] == "completed",
              let id = item["id"]?.string, let changes = item["changes"]?.array else { return nil }
        self.changes = changes.compactMap(Change.init)
        guard !self.changes.isEmpty else { return nil }
        self.id = id
    }

    public var diff: CodeReviewDiff { CodeReviewDiff(changes: changes) }
}
