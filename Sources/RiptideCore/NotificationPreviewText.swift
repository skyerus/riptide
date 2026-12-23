import Foundation

/// Converts raw assistant or cron Markdown text into clean, single-line plain text
/// suitable for iOS notification banners and thread previews.
public enum NotificationPreviewText {
    public static let maxLength = 180

    /// Renders raw message text (handling cron headers, citations, UI card blocks, code fences,
    /// and Markdown syntax) into a single plain-text preview line capped at `maxLength` scalars.
    public static func preview(for rawText: String) -> String? {
        if let cron = CronInvocation.parse(rawText) {
            return cron.previewText
        }
        if let purchase = PurchaseApprovalSubmission.parseAttributed(rawText)?.submission {
            return purchase.displaySummary
        }
        if let action = ActionCardSubmission.parseAttributed(rawText)?.submission {
            return action.displaySummary
        }
        let withoutCitations = AssistantCitation.plainTextPreview(for: rawText)
        return plainTextLine(from: withoutCitations)
    }

    /// Renders an incoming notification body for display, preserving standard system alert reasons
    /// while stripping any Markdown syntax that an upstream sender may have included.
    public static func renderedNotificationBody(_ body: String) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if AttentionReason.allCases.contains(where: { $0.title == trimmed }) {
            return trimmed
        }
        return preview(for: trimmed) ?? trimmed
    }

    /// Extracts the first meaningful plain-text line from Markdown text without re-running
    /// cron invocation parsing (used by `CronInvocation.previewText` and `preview(for:)`).
    public static func plainTextLine(from rawText: String, maxLength: Int = maxLength) -> String? {
        guard !rawText.isEmpty else { return nil }
        let normalizedNewlines = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let strippedComments = stripHTMLComments(from: normalizedNewlines)
        let normalizedCards = CardMarkdownNormalizer.normalize(strippedComments, streaming: false)
        let lines = normalizedCards.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var fallbackCardSummary: String?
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
                    if let cardSummary = cardBlockFallback(language: opener.language, body: body) {
                        if fallbackCardSummary == nil, !cardSummary.isEmpty {
                            fallbackCardSummary = cardSummary
                        }
                        index = closingIndex + 1
                        continue
                    }
                    // Regular fenced code block: skip the fence markers and use the first non-empty code line.
                    for codeLine in bodyLines {
                        let cleaned = normalizeWhitespace(stripTrailingCR(codeLine))
                        if !cleaned.isEmpty {
                            return truncate(cleaned, maxLength: maxLength)
                        }
                    }
                    index = closingIndex + 1
                    continue
                } else {
                    // Unclosed fence: skip the opening marker line and inspect subsequent lines.
                    if isCardLanguage(opener.language) {
                        break
                    }
                    index += 1
                    continue
                }
            }

            if let rendered = renderBlockLine(line) {
                return truncate(rendered, maxLength: maxLength)
            }
            index += 1
        }

        if let fallbackCardSummary {
            return truncate(fallbackCardSummary, maxLength: maxLength)
        }
        return nil
    }

    /// Renders a single non-code Markdown line into plain text, returning `nil` for structural or empty lines.
    public static func renderBlockLine(_ rawLine: String) -> String? {
        var line = stripTrailingCR(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        // Skip thematic breaks / Setext underlines (`---`, `***`, `___`, `===`).
        if isThematicOrSetextRule(line) { return nil }
        // Skip Markdown table alignment separator rows (`| --- | :---: |`).
        if isTableSeparatorRow(line) { return nil }

        var checkboxPrefix = ""
        // Iteratively peel block-level prefixes (`>`, `#`, `- [x]`, `-`, `*`, `+`).
        while !line.isEmpty {
            if line.hasPrefix(">") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                if isThematicOrSetextRule(line) || isTableSeparatorRow(line) { return nil }
                continue
            }
            if line.hasPrefix("#") {
                let hashes = line.prefix(while: { $0 == "#" })
                if hashes.count <= 6 {
                    let rest = line.dropFirst(hashes.count)
                    if rest.isEmpty { return nil }
                    if rest.first == " " || rest.first == "\t" {
                        line = stripTrailingATXHashes(String(rest).trimmingCharacters(in: .whitespaces))
                        continue
                    }
                }
            }
            if let task = peelTaskListPrefix(line) {
                if task.checked && checkboxPrefix.isEmpty {
                    checkboxPrefix = "✓ "
                }
                line = task.remainder
                continue
            }
            if let remainder = peelUnorderedListPrefix(line) {
                line = remainder
                continue
            }
            break
        }

        guard !line.isEmpty else { return nil }
        if isThematicOrSetextRule(line) || isTableSeparatorRow(line) { return nil }

        let rendered: String
        if let cells = parseTableRow(line) {
            let renderedCells = cells.compactMap { cell -> String? in
                let cleaned = renderInlineMarkdown(cell)
                return cleaned.isEmpty ? nil : cleaned
            }
            guard !renderedCells.isEmpty else { return nil }
            rendered = renderedCells.joined(separator: " · ")
        } else {
            rendered = renderInlineMarkdown(line)
        }

        let combined = normalizeWhitespace(checkboxPrefix + rendered)
        return combined.isEmpty ? nil : combined
    }

    /// Strips inline Markdown formatting (code spans, images, links, autolinks, safe HTML tags,
    /// bold, italic, strikethrough, escapes, and common HTML entities) while preserving literal text.
    public static func renderInlineMarkdown(_ input: String) -> String {
        var result = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return "" }

        let sentinel = uniqueSentinel(avoiding: result)
        var protected: [String] = []

        func protect(_ value: String) -> String {
            let token = "\(sentinel)\(protected.count)\(sentinel)"
            protected.append(value)
            return token
        }

        // 1. Protect inline code spans (`code` or `` `code` ``) first so underscores/asterisks inside stay intact.
        result = extractInlineCodeSpans(in: result, protect: protect)

        // 2. Protect backslash-escaped Markdown punctuation (`\*`, `\_`, `\#`, etc.).
        result = replaceMatches(in: result, regex: backslashEscapeRegex) { match, source in
            let char = (source as NSString).substring(with: match.range(at: 1))
            return protect(char)
        }

        // 3. Images before links so `![alt](url)` never leaves a stray `!`.
        result = replaceMatches(in: result, regex: inlineImageRegex) { match, source in
            (source as NSString).substring(with: match.range(at: 1))
        }
        result = replaceMatches(in: result, regex: referenceImageRegex) { match, source in
            (source as NSString).substring(with: match.range(at: 1))
        }

        // 4. Inline & reference links, plus autolinks (`<https://...>`, `<mailto:...>`).
        result = replaceMatches(in: result, regex: inlineLinkRegex) { match, source in
            (source as NSString).substring(with: match.range(at: 1))
        }
        result = replaceMatches(in: result, regex: referenceLinkRegex) { match, source in
            (source as NSString).substring(with: match.range(at: 1))
        }
        result = replaceMatches(in: result, regex: autolinkRegex) { match, source in
            let raw = (source as NSString).substring(with: match.range(at: 1))
            if raw.lowercased().hasPrefix("mailto:") {
                return String(raw.dropFirst("mailto:".count))
            }
            return raw
        }

        // 5. Safe inline HTML formatting tags (`<br>`, `<b>`, `<strong>`, `<em>`, `<code>`, etc.).
        result = replaceMatches(in: result, regex: htmlBreakRegex) { _, _ in " " }
        result = replaceMatches(in: result, regex: htmlInlineTagRegex) { _, _ in "" }

        // 6. Emphasis & strikethrough (up to 3 passes to unwrap nested `***bold italic***` or `**bold _italic_**`).
        for _ in 0..<3 {
            let before = result
            result = replaceRegex(in: result, regex: tripleAsteriskRegex, template: "$1")
            result = replaceRegex(in: result, regex: tripleUnderscoreRegex, template: "$1")
            result = replaceRegex(in: result, regex: boldAsteriskRegex, template: "$1")
            result = replaceRegex(in: result, regex: boldUnderscoreRegex, template: "$1")
            result = replaceRegex(in: result, regex: strikethroughRegex, template: "$1")
            result = replaceRegex(in: result, regex: italicAsteriskRegex, template: "$1")
            result = replaceRegex(in: result, regex: italicUnderscoreRegex, template: "$1")
            if result == before { break }
        }

        // 7. Clean up stray delimiters left behind by upstream truncation (literal escaped chars & code spans are protected).
        result = result
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "~~", with: "")
            .replacingOccurrences(of: "`", with: "")

        // 8. Decode common HTML entities.
        result = decodeCommonHTMLEntities(result)

        // 9. Restore protected code spans and escaped punctuation.
        if !protected.isEmpty {
            for idx in protected.indices.reversed() {
                result = result.replacingOccurrences(of: "\(sentinel)\(idx)\(sentinel)", with: protected[idx])
            }
        }

        return normalizeWhitespace(result)
    }

    public static func truncate(_ text: String, maxLength: Int = maxLength) -> String {
        guard maxLength > 0 else { return "" }
        if text.unicodeScalars.count <= maxLength {
            return text
        }
        guard maxLength > 1 else { return "…" }
        let prefix = String(text.unicodeScalars.prefix(maxLength - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix + "…"
    }

    // MARK: - Block & Fence Helpers

    private struct FenceOpener {
        let char: Character
        let length: Int
        let language: String
    }

    private static let cardLanguages: Set<String> = [
        "shopping",
        "products",
        "purchase-approval",
        "signet-connect",
        "signet-cron-mandate",
        "action-card",
        "job-card",
        "demo",
    ]

    private static func isCardLanguage(_ language: String) -> Bool {
        cardLanguages.contains(language)
    }

    private static func stripTrailingCR(_ line: String) -> String {
        line.hasSuffix("\r") ? String(line.dropLast()) : line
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

    /// Returns a human fallback summary if the block is a valid Riptide UI card block, or `nil` if not a card block.
    private static func cardBlockFallback(language: String, body: String) -> String? {
        switch language {
        case "shopping", "products":
            guard let shelf = ShoppingShelf(jsonSource: body) else { return nil }
            let raw = shelf.title ?? shelf.items.first?.title ?? "Product options"
            return renderInlineMarkdown(raw)
        case "purchase-approval":
            guard PurchaseApprovalBlock(jsonSource: body) != nil else { return nil }
            return "Purchase approval requested"
        case "signet-connect":
            guard let block = SignetConnectBlock(jsonSource: body) else { return nil }
            let label = block.label?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (label?.isEmpty == false ? label! : block.integrationID)
            return renderInlineMarkdown("Connect \(name)")
        case "signet-cron-mandate":
            guard let block = SignetCronMandateBlock(jsonSource: body) else { return nil }
            return renderInlineMarkdown(block.name)
        case "action-card":
            guard let card = ActionCard(jsonSource: body) else { return nil }
            return renderInlineMarkdown(card.title)
        case "job-card":
            guard let card = JobCard(jsonSource: body) else { return nil }
            return renderInlineMarkdown(card.name)
        case "demo":
            guard let demo = DemoArtifact(jsonSource: body) else { return nil }
            return renderInlineMarkdown(demo.title)
        default:
            return nil
        }
    }

    private static func stripHTMLComments(from text: String) -> String {
        guard text.contains("<!--") else { return text }
        return replaceMatches(in: text, regex: htmlCommentRegex) { _, _ in "" }
    }

    private static func isThematicOrSetextRule(_ line: String) -> Bool {
        let stripped = line.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first else { return false }
        guard first == "-" || first == "*" || first == "_" || first == "=" else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private static func isTableSeparatorRow(_ line: String) -> Bool {
        guard line.contains("-") && (line.contains("|") || line.contains(":")) else { return false }
        return tableSeparatorRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    private static func stripTrailingATXHashes(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespaces)
        guard result.hasSuffix("#") else { return result }
        let withoutHashes = result.dropLast(result.reversed().prefix(while: { $0 == "#" }).count)
        if withoutHashes.isEmpty { return "" }
        if withoutHashes.last == " " || withoutHashes.last == "\t" {
            result = String(withoutHashes).trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private static func peelTaskListPrefix(_ line: String) -> (checked: Bool, remainder: String)? {
        guard let first = line.first, first == "-" || first == "*" || first == "+" else { return nil }
        let rest = line.dropFirst()
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let trimmed = rest.drop(while: { $0 == " " || $0 == "\t" })
        guard trimmed.count >= 3,
              trimmed.first == "[" else { return nil }
        let markIndex = trimmed.index(after: trimmed.startIndex)
        let closeIndex = trimmed.index(after: markIndex)
        guard closeIndex < trimmed.endIndex, trimmed[closeIndex] == "]" else { return nil }
        let mark = trimmed[markIndex]
        guard mark == " " || mark == "x" || mark == "X" else { return nil }
        let afterBracket = trimmed[trimmed.index(after: closeIndex)...]
        guard afterBracket.isEmpty || afterBracket.first == " " || afterBracket.first == "\t" else { return nil }
        return (mark == "x" || mark == "X", String(afterBracket).trimmingCharacters(in: .whitespaces))
    }

    private static func peelUnorderedListPrefix(_ line: String) -> String? {
        guard let first = line.first, first == "-" || first == "*" || first == "+" else { return nil }
        let rest = line.dropFirst()
        guard rest.first == " " || rest.first == "\t" else { return nil }
        return String(rest).trimmingCharacters(in: .whitespaces)
    }

    private static func parseTableRow(_ line: String) -> [String]? {
        guard line.contains("|") else { return nil }
        let hasOuterPipe = line.hasPrefix("|") || line.hasSuffix("|")
        let pipeCount = line.filter { $0 == "|" }.count
        guard hasOuterPipe || pipeCount >= 2 else { return nil }
        var inner = line[...]
        if inner.hasPrefix("|") { inner = inner.dropFirst() }
        if inner.hasSuffix("|") { inner = inner.dropLast() }
        let cells = inner.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.count >= 2 ? cells : nil
    }

    // MARK: - Inline Helpers

    private static func uniqueSentinel(avoiding text: String) -> String {
        var candidate = "\u{E000}"
        while text.contains(candidate) {
            candidate += "\u{E001}"
        }
        return candidate
    }

    private static func extractInlineCodeSpans(in input: String, protect: (String) -> String) -> String {
        guard input.contains("`") else { return input }
        var output = ""
        var cursor = input.startIndex

        while cursor < input.endIndex {
            guard let openStart = input[cursor...].firstIndex(of: "`") else {
                output += input[cursor...]
                break
            }
            output += input[cursor..<openStart]

            var openEnd = openStart
            while openEnd < input.endIndex, input[openEnd] == "`" {
                openEnd = input.index(after: openEnd)
            }
            let tickCount = input.distance(from: openStart, to: openEnd)

            // Find a matching closing sequence of the exact same length `tickCount`.
            var search = openEnd
            var closingRange: Range<String.Index>?
            while search < input.endIndex {
                guard let candidateStart = input[search...].firstIndex(of: "`") else { break }
                var candidateEnd = candidateStart
                while candidateEnd < input.endIndex, input[candidateEnd] == "`" {
                    candidateEnd = input.index(after: candidateEnd)
                }
                if input.distance(from: candidateStart, to: candidateEnd) == tickCount {
                    closingRange = candidateStart..<candidateEnd
                    break
                }
                search = candidateEnd
            }

            if let closingRange {
                var content = String(input[openEnd..<closingRange.lowerBound])
                if content.count >= 2, content.first == " ", content.last == " ",
                   content.contains(where: { $0 != " " }) {
                    content = String(content.dropFirst().dropLast())
                }
                output += protect(content)
                cursor = closingRange.upperBound
            } else {
                output += input[openStart..<openEnd]
                cursor = openEnd
            }
        }
        return output
    }

    private static func decodeCommonHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: #"[ \t\u{00A0}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceRegex(in text: String, regex: NSRegularExpression, template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        replacement: (NSTextCheckingResult, String) -> String
    ) -> String {
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var location = 0
        for match in matches {
            if match.range.location > location {
                result += nsText.substring(with: NSRange(location: location, length: match.range.location - location))
            }
            result += replacement(match, text)
            location = match.range.location + match.range.length
        }
        if location < nsText.length {
            result += nsText.substring(with: NSRange(location: location, length: nsText.length - location))
        }
        return result
    }

    // MARK: - Compiled Regexes

    private static let htmlCommentRegex = try! NSRegularExpression(
        pattern: #"<!--[\s\S]*?-->"#,
        options: []
    )
    private static let tableSeparatorRegex = try! NSRegularExpression(
        pattern: #"^\|?\s*:?-{2,}:?\s*(?:\|\s*:?-{2,}:?\s*)+\|?$"#,
        options: []
    )
    private static let backslashEscapeRegex = try! NSRegularExpression(
        pattern: #"\\([\\`*_{}\[\]()#+\-.!~|>])"#,
        options: []
    )
    private static let inlineImageRegex = try! NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\(\s*(?:<[^>\r\n]+>|[^()\s]+(?:\([^()\s]*\)[^()\s]*)*)(?:\s+(?:"[^"\r\n]*"|'[^'\r\n]*'))?\s*\)"#,
        options: []
    )
    private static let referenceImageRegex = try! NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\[[^\]]*\]"#,
        options: []
    )
    private static let inlineLinkRegex = try! NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(\s*(?:<[^>\r\n]+>|[^()\s]+(?:\([^()\s]*\)[^()\s]*)*)(?:\s+(?:"[^"\r\n]*"|'[^'\r\n]*'))?\s*\)"#,
        options: []
    )
    private static let referenceLinkRegex = try! NSRegularExpression(
        pattern: #"\[([^\]]+)\]\[[^\]]*\]"#,
        options: []
    )
    private static let autolinkRegex = try! NSRegularExpression(
        pattern: #"<((?:https?://|mailto:)[^\s>]+|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})>"#,
        options: [.caseInsensitive]
    )
    private static let htmlBreakRegex = try! NSRegularExpression(
        pattern: #"<br\s*/?>"#,
        options: [.caseInsensitive]
    )
    private static let htmlInlineTagRegex = try! NSRegularExpression(
        pattern: #"</?(?:a|b|code|del|em|i|ins|kbd|mark|p|s|small|span|strong|sub|sup|u)(?:\s+[^>]*)?/?>"#,
        options: [.caseInsensitive]
    )
    private static let tripleAsteriskRegex = try! NSRegularExpression(
        pattern: #"(?<!\*)\*\*\*(?!\s)(.+?)(?<!\s)\*\*\*(?!\*)"#,
        options: []
    )
    private static let tripleUnderscoreRegex = try! NSRegularExpression(
        pattern: #"(?<!\w)___(?!\s)(.+?)(?<!\s)___(?!\w)"#,
        options: []
    )
    private static let boldAsteriskRegex = try! NSRegularExpression(
        pattern: #"(?<!\*)\*\*(?!\s)(.+?)(?<!\s)\*\*(?!\*)"#,
        options: []
    )
    private static let boldUnderscoreRegex = try! NSRegularExpression(
        pattern: #"(?<!\w)__(?!\s)(.+?)(?<!\s)__(?!\w)"#,
        options: []
    )
    private static let strikethroughRegex = try! NSRegularExpression(
        pattern: #"~~(?!\s)(.+?)(?<!\s)~~"#,
        options: []
    )
    private static let italicAsteriskRegex = try! NSRegularExpression(
        pattern: #"(?<!\*)\*(?!\s)(.+?)(?<!\s)\*(?!\*)"#,
        options: []
    )
    private static let italicUnderscoreRegex = try! NSRegularExpression(
        pattern: #"(?<!\w)_(?!\s)(.+?)(?<!\s)_(?!\w)"#,
        options: []
    )
}
