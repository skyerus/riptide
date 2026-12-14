import Foundation

/// Extracts the clipboard-ready markdown text for an assistant response message,
/// omitting Riptide's rendered interactive UI-card fenced JSON blocks while
/// preserving all normal prose, inline formatting, and code blocks verbatim.
public enum AssistantMessageCopyText {
    public static func copyableText(from source: String) -> String {
        guard !source.isEmpty else { return "" }

        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var keptLines: [String] = []
        keptLines.reserveCapacity(lines.count)

        var removedCardBlock = false
        var index = 0

        while index < lines.count {
            let line = lines[index]
            if let opener = parseFenceOpener(line) {
                var closingIndex: Int?
                var bodyLines: [String] = []
                var scan = index + 1
                while scan < lines.count {
                    if isFenceCloser(lines[scan], char: opener.char, minLength: opener.length) {
                        closingIndex = scan
                        break
                    }
                    bodyLines.append(lines[scan])
                    scan += 1
                }

                if let closingIndex {
                    let body = bodyLines.joined(separator: "\n")
                    if isRenderedCardBlock(language: opener.language, body: body) {
                        removedCardBlock = true
                        index = closingIndex + 1
                        continue
                    }
                    keptLines.append(contentsOf: lines[index...closingIndex])
                    index = closingIndex + 1
                    continue
                } else {
                    // Unclosed fence: keep the remainder verbatim.
                    keptLines.append(contentsOf: lines[index...])
                    break
                }
            }

            keptLines.append(line)
            index += 1
        }

        var result = keptLines.joined(separator: "\n")
        if removedCardBlock {
            result = collapseBlankLineRuns(in: result)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct FenceOpener {
        let char: Character
        let length: Int
        let language: String
    }

    private static func stripTrailingCR(_ line: String) -> Substring {
        if line.hasSuffix("\r") {
            return line.dropLast()
        }
        return line[...]
    }

    private static func parseFenceOpener(_ line: String) -> FenceOpener? {
        let content = stripTrailingCR(line)
        var cursor = content.startIndex
        var leadingSpaces = 0
        while cursor < content.endIndex, content[cursor] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            cursor = content.index(after: cursor)
        }
        guard cursor < content.endIndex else { return nil }
        let fenceChar = content[cursor]
        guard fenceChar == "`" || fenceChar == "~" else { return nil }

        var count = 0
        while cursor < content.endIndex, content[cursor] == fenceChar {
            count += 1
            cursor = content.index(after: cursor)
        }
        guard count >= 3 else { return nil }

        let info = content[cursor...]
        if fenceChar == "`", info.contains("`") {
            return nil
        }
        let language = info
            .trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: \.isWhitespace)
            .first?
            .lowercased() ?? ""
        return FenceOpener(char: fenceChar, length: count, language: language)
    }

    private static func isFenceCloser(_ line: String, char: Character, minLength: Int) -> Bool {
        let content = stripTrailingCR(line)
        var cursor = content.startIndex
        var leadingSpaces = 0
        while cursor < content.endIndex, content[cursor] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            cursor = content.index(after: cursor)
        }
        var count = 0
        while cursor < content.endIndex, content[cursor] == char {
            count += 1
            cursor = content.index(after: cursor)
        }
        guard count >= minLength else { return false }
        while cursor < content.endIndex {
            let ch = content[cursor]
            guard ch == " " || ch == "\t" else { return false }
            cursor = content.index(after: cursor)
        }
        return true
    }

    private static func isRenderedCardBlock(language: String, body: String) -> Bool {
        switch language {
        case "shopping", "products":
            return ShoppingShelf(jsonSource: body) != nil
        case "purchase-approval":
            return PurchaseApprovalBlock(jsonSource: body) != nil
        case "signet-connect":
            return SignetConnectBlock(jsonSource: body) != nil
        case "signet-cron-mandate":
            return SignetCronMandateBlock(jsonSource: body) != nil
        case "action-card":
            return ActionCard(jsonSource: body) != nil
        case "job-card":
            return JobCard(jsonSource: body) != nil
        case "demo":
            return DemoArtifact(jsonSource: body) != nil
        default:
            return false
        }
    }

    private static func collapseBlankLineRuns(in text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var output: [Substring] = []
        output.reserveCapacity(lines.count)
        var blankRun = 0
        for line in lines {
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blankRun += 1
                if blankRun <= 1 {
                    output.append("")
                }
            } else {
                blankRun = 0
                output.append(line)
            }
        }
        return output.joined(separator: "\n")
    }
}
