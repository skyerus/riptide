import Foundation

/// Normalizes interrupted, unclosed, or merged fenced Riptide UI-card blocks so CommonMark
/// rendering, copy extraction, and notification previews recover valid interactive cards cleanly.
public enum CardMarkdownNormalizer {
    public static let cardLanguages: Set<String> = [
        "shopping",
        "products",
        "purchase-approval",
        "signet-connect",
        "signet-cron-mandate",
        "action-card",
        "job-card",
        "demo",
    ]

    public static func isCardLanguage(_ language: String) -> Bool {
        cardLanguages.contains(language)
    }

    public static func isValidCardBlock(language: String, body: String) -> Bool {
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

    /// Repairs interrupted or unclosed card fences without touching non-card code blocks or
    /// intentionally malformed card examples.
    public static func normalize(_ source: String, streaming: Bool = false) -> String {
        guard !source.isEmpty, source.contains("```") || source.contains("~~~") else {
            return source
        }

        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var output: [String] = []
        output.reserveCapacity(lines.count + 4)

        var didModify = false
        var index = 0

        while index < lines.count {
            let line = lines[index]
            guard let opener = parseFenceOpener(line) else {
                output.append(line)
                index += 1
                continue
            }

            let closeIndex = findClosingFence(in: lines, from: index + 1, opener: opener)

            // Non-card code blocks (including outer ```markdown examples) stay completely untouched.
            guard isCardLanguage(opener.language) else {
                let end = closeIndex ?? (lines.count - 1)
                output.append(contentsOf: lines[index...end])
                index = end + 1
                continue
            }

            // Fast path: already a valid closed card block.
            if let closeIndex {
                let body = lines[(index + 1)..<closeIndex].joined(separator: "\n")
                if isValidCardBlock(language: opener.language, body: body) {
                    output.append(contentsOf: lines[index...closeIndex])
                    index = closeIndex + 1
                    continue
                }
            }

            let scanEnd = closeIndex ?? lines.count

            // Case 2: Valid complete balanced JSON card right after the opener whose closing fence
            // was omitted (e.g. followed by prose/another card or EOF) or glued onto the final brace (`}```).
            if let balanced = extractBalancedJSONPrefix(lines: lines, from: index + 1, upTo: scanEnd, opener: opener),
               isValidCardBlock(language: opener.language, body: balanced.jsonLines.joined(separator: "\n")),
               (!streaming || balanced.hasStuckCloser || balanced.endLineIndex + 1 < lines.count) {
                output.append(lines[index])
                output.append(contentsOf: balanced.jsonLines)
                output.append(opener.syntheticCloser)
                didModify = true
                if !balanced.hasStuckCloser,
                   let closeIndex,
                   closeIndex > balanced.endLineIndex,
                   !lines[(balanced.endLineIndex + 1)..<closeIndex].contains(where: { parseFenceOpener($0) != nil }) {
                    output.append(contentsOf: lines[(balanced.endLineIndex + 1)..<closeIndex])
                    index = closeIndex + 1
                } else {
                    index = balanced.endLineIndex + 1
                }
                continue
            }

            // Case 3: Unclosed/aborted card fence that swallowed prose and a subsequent valid card fence.
            if let innerOpenIndex = findFirstRecoverableInnerCardOpener(
                in: lines,
                from: index + 1,
                upTo: scanEnd,
                closingIndex: closeIndex,
                streaming: streaming
            ) {
                let recoveredProse = stripAbortedJSONPrefix(from: lines[(index + 1)..<innerOpenIndex])
                if !recoveredProse.isEmpty {
                    let needsSeparator = output.last.map { !stripTrailingCR($0).trimmingCharacters(in: .whitespaces).isEmpty } ?? false
                    let startsBlank = stripTrailingCR(recoveredProse[0]).trimmingCharacters(in: .whitespaces).isEmpty
                    if needsSeparator && !startsBlank {
                        output.append("")
                    }
                    output.append(contentsOf: recoveredProse)
                }
                didModify = true
                index = innerOpenIndex
                continue
            }

            // Fallback: preserve genuinely malformed card examples or still-streaming unclosed cards verbatim.
            let end = closeIndex ?? (lines.count - 1)
            output.append(contentsOf: lines[index...end])
            index = end + 1
        }

        return didModify ? output.joined(separator: "\n") : source
    }

    // MARK: - Fence Parsing

    private struct FenceOpener {
        let indent: String
        let char: Character
        let length: Int
        let language: String

        var syntheticCloser: String {
            indent + String(repeating: char, count: length)
        }
    }

    private static func stripTrailingCR(_ line: String) -> Substring {
        line.hasSuffix("\r") ? line.dropLast() : line[...]
    }

    private static func parseFenceOpener(_ line: String) -> FenceOpener? {
        let content = stripTrailingCR(line)
        var cursor = content.startIndex
        var leadingSpaces = 0
        while cursor < content.endIndex, content[cursor] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            cursor = content.index(after: cursor)
        }
        let indent = String(content[..<cursor])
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
        return FenceOpener(indent: indent, char: fenceChar, length: count, language: language)
    }

    private static func isFenceCloser(_ line: Substring, char: Character, minLength: Int) -> Bool {
        var cursor = line.startIndex
        var leadingSpaces = 0
        while cursor < line.endIndex, line[cursor] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            cursor = line.index(after: cursor)
        }
        var count = 0
        while cursor < line.endIndex, line[cursor] == char {
            count += 1
            cursor = line.index(after: cursor)
        }
        guard count >= minLength else { return false }
        while cursor < line.endIndex {
            let ch = line[cursor]
            guard ch == " " || ch == "\t" else { return false }
            cursor = line.index(after: cursor)
        }
        return true
    }

    private static func findClosingFence(in lines: [String], from start: Int, opener: FenceOpener) -> Int? {
        var scan = start
        while scan < lines.count {
            if isFenceCloser(stripTrailingCR(lines[scan]), char: opener.char, minLength: opener.length) {
                return scan
            }
            scan += 1
        }
        return nil
    }

    // MARK: - Balanced JSON Extraction

    private struct BalancedJSON {
        let jsonLines: [String]
        let endLineIndex: Int
        let hasStuckCloser: Bool
    }

    private static func extractBalancedJSONPrefix(
        lines: [String],
        from start: Int,
        upTo end: Int,
        opener: FenceOpener
    ) -> BalancedJSON? {
        var first = start
        while first < end, stripTrailingCR(lines[first]).trimmingCharacters(in: .whitespaces).isEmpty {
            first += 1
        }
        guard first < end else { return nil }
        let firstLine = stripTrailingCR(lines[first])
        guard let firstNonWS = firstLine.firstIndex(where: { $0 != " " && $0 != "\t" }) else { return nil }
        let rootChar = firstLine[firstNonWS]
        guard rootChar == "{" || rootChar == "[" else { return nil }

        var stack: [Character] = []
        var inString = false
        var escaping = false

        for lineIndex in first..<end {
            let content = stripTrailingCR(lines[lineIndex])
            var cursor = lineIndex == first ? firstNonWS : content.startIndex
            while cursor < content.endIndex {
                let ch = content[cursor]
                if inString {
                    if escaping {
                        escaping = false
                    } else if ch == "\\" {
                        escaping = true
                    } else if ch == "\"" {
                        inString = false
                    }
                    cursor = content.index(after: cursor)
                    continue
                }

                if ch == "\"" {
                    inString = true
                    cursor = content.index(after: cursor)
                    continue
                }
                if ch == "{" {
                    stack.append("}")
                } else if ch == "[" {
                    stack.append("]")
                } else if ch == "}" || ch == "]" {
                    guard stack.last == ch else { return nil }
                    stack.removeLast()
                    if stack.isEmpty {
                        let afterClose = content.index(after: cursor)
                        let remainder = content[afterClose...]
                        let trimmedRemainder = remainder.trimmingCharacters(in: .whitespaces)
                        let stuckCloser = !trimmedRemainder.isEmpty
                            && isFenceCloser(remainder, char: opener.char, minLength: opener.length)
                        guard trimmedRemainder.isEmpty || stuckCloser else { return nil }

                        var jsonLines: [String] = []
                        jsonLines.reserveCapacity(lineIndex - first + 1)
                        if first < lineIndex {
                            for idx in first..<lineIndex {
                                jsonLines.append(String(stripTrailingCR(lines[idx])))
                            }
                        }
                        jsonLines.append(String(content[..<afterClose]))
                        return BalancedJSON(
                            jsonLines: jsonLines,
                            endLineIndex: lineIndex,
                            hasStuckCloser: stuckCloser
                        )
                    }
                }
                cursor = content.index(after: cursor)
            }
            // RFC 8259 forbids unescaped raw newlines inside string literals.
            if inString {
                return nil
            }
        }
        return nil
    }

    // MARK: - Swallowed Inner Card Detection

    private static func findFirstRecoverableInnerCardOpener(
        in lines: [String],
        from start: Int,
        upTo scanEnd: Int,
        closingIndex: Int?,
        streaming: Bool
    ) -> Int? {
        var innerOpeners: [(index: Int, opener: FenceOpener)] = []
        var scan = start
        while scan < scanEnd {
            if let candidate = parseFenceOpener(lines[scan]), isCardLanguage(candidate.language) {
                innerOpeners.append((scan, candidate))
            }
            scan += 1
        }
        guard !innerOpeners.isEmpty else { return nil }

        // Check whether any inner card opener inside this swallowed block starts a valid card.
        var hasValidTarget = false
        for position in innerOpeners.indices.reversed() {
            let entry = innerOpeners[position]
            let innerScanEnd: Int
            if let closingIndex,
               isFenceCloser(stripTrailingCR(lines[closingIndex]), char: entry.opener.char, minLength: entry.opener.length) {
                innerScanEnd = closingIndex
            } else {
                innerScanEnd = findClosingFence(in: lines, from: entry.index + 1, opener: entry.opener) ?? lines.count
            }

            if innerScanEnd < lines.count,
               isFenceCloser(stripTrailingCR(lines[innerScanEnd]), char: entry.opener.char, minLength: entry.opener.length) {
                let body = lines[(entry.index + 1)..<innerScanEnd].joined(separator: "\n")
                if isValidCardBlock(language: entry.opener.language, body: body) {
                    hasValidTarget = true
                    break
                }
            }

            if let balanced = extractBalancedJSONPrefix(
                lines: lines,
                from: entry.index + 1,
                upTo: innerScanEnd,
                opener: entry.opener
            ),
               isValidCardBlock(language: entry.opener.language, body: balanced.jsonLines.joined(separator: "\n")),
               (!streaming || balanced.hasStuckCloser || balanced.endLineIndex + 1 < lines.count) {
                hasValidTarget = true
                break
            }
        }

        return hasValidTarget ? innerOpeners[0].index : nil
    }

    // MARK: - Incremental RFC 8259 JSON Prefix Stripper

    private enum JSONPrefixState {
        case expectRoot
        case objectExpectKeyOrClose
        case objectExpectKey
        case objectExpectColon
        case objectExpectValue
        case objectExpectCommaOrClose
        case arrayExpectValueOrClose
        case arrayExpectValue
        case arrayExpectCommaOrClose
        case complete
    }

    private struct JSONPrefixParser {
        var stack: [JSONPrefixState] = [.expectRoot]

        var state: JSONPrefixState {
            get { stack.last ?? .complete }
            set {
                if stack.isEmpty {
                    stack.append(newValue)
                } else {
                    stack[stack.count - 1] = newValue
                }
            }
        }

        var expectsValue: Bool {
            switch state {
            case .objectExpectValue, .arrayExpectValueOrClose, .arrayExpectValue:
                return true
            default:
                return false
            }
        }

        var expectsKey: Bool {
            switch state {
            case .objectExpectKeyOrClose, .objectExpectKey:
                return true
            default:
                return false
            }
        }

        mutating func finishValue() {
            switch state {
            case .objectExpectValue:
                state = .objectExpectCommaOrClose
            case .arrayExpectValueOrClose, .arrayExpectValue:
                state = .arrayExpectCommaOrClose
            default:
                state = .complete
            }
        }

        enum LineResult {
            case valid
            case truncatedAtEOL
            case mismatch(at: Substring.Index, consumedTokenOnLine: Bool)
        }

        mutating func stepLine(_ line: Substring) -> LineResult {
            var cursor = line.startIndex
            var consumedToken = false

            while true {
                while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
                    cursor = line.index(after: cursor)
                }
                if cursor == line.endIndex {
                    return .valid
                }

                let tokenStart = cursor
                let ch = line[cursor]

                if ch == "{" {
                    guard state == .expectRoot || expectsValue else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    if state == .expectRoot {
                        state = .complete
                    } else {
                        finishValue()
                    }
                    stack.append(.objectExpectKeyOrClose)
                    cursor = line.index(after: cursor)
                    consumedToken = true
                    continue
                }

                if ch == "[" {
                    guard state == .expectRoot || expectsValue else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    if state == .expectRoot {
                        state = .complete
                    } else {
                        finishValue()
                    }
                    stack.append(.arrayExpectValueOrClose)
                    cursor = line.index(after: cursor)
                    consumedToken = true
                    continue
                }

                if ch == "}" {
                    guard state == .objectExpectKeyOrClose || state == .objectExpectCommaOrClose else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    stack.removeLast()
                    cursor = line.index(after: cursor)
                    consumedToken = true
                    continue
                }

                if ch == "]" {
                    guard state == .arrayExpectValueOrClose || state == .arrayExpectCommaOrClose else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    stack.removeLast()
                    cursor = line.index(after: cursor)
                    consumedToken = true
                    continue
                }

                if ch == ":" {
                    guard state == .objectExpectColon else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    state = .objectExpectValue
                    cursor = line.index(after: cursor)
                    consumedToken = true
                    continue
                }

                if ch == "," {
                    if state == .objectExpectCommaOrClose {
                        state = .objectExpectKey
                    } else if state == .arrayExpectCommaOrClose {
                        state = .arrayExpectValue
                    } else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    cursor = line.index(after: cursor)
                    consumedToken = true
                    continue
                }

                if ch == "\"" {
                    guard expectsKey || expectsValue else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    var scan = line.index(after: cursor)
                    var escaping = false
                    var closed = false
                    while scan < line.endIndex {
                        let s = line[scan]
                        if escaping {
                            escaping = false
                        } else if s == "\\" {
                            escaping = true
                        } else if s == "\"" {
                            closed = true
                            scan = line.index(after: scan)
                            break
                        }
                        scan = line.index(after: scan)
                    }
                    if !closed {
                        return .truncatedAtEOL
                    }
                    if expectsKey {
                        state = .objectExpectColon
                    } else {
                        finishValue()
                    }
                    cursor = scan
                    consumedToken = true
                    continue
                }

                if ch == "-" || (ch >= "0" && ch <= "9") {
                    guard expectsValue else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    let numberEnd = scanJSONNumber(line, from: cursor)
                    if numberEnd == nil {
                        // Could be a truncated number prefix at EOL (e.g. `-`, `12.`, `1e+`).
                        if isTruncatedJSONNumberPrefix(line[cursor...]) {
                            return .truncatedAtEOL
                        }
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    finishValue()
                    cursor = numberEnd!
                    consumedToken = true
                    continue
                }

                if ch == "t" || ch == "f" || ch == "n" {
                    guard expectsValue else {
                        return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                    }
                    let literal: String = ch == "t" ? "true" : (ch == "f" ? "false" : "null")
                    let rest = line[cursor...]
                    if rest.hasPrefix(literal) {
                        let after = line.index(cursor, offsetBy: literal.count)
                        if after == line.endIndex || !line[after].isLetter && !line[after].isNumber && line[after] != "_" {
                            finishValue()
                            cursor = after
                            consumedToken = true
                            continue
                        }
                    } else if literal.hasPrefix(String(rest)) {
                        return .truncatedAtEOL
                    }
                    return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
                }

                return .mismatch(at: tokenStart, consumedTokenOnLine: consumedToken)
            }
        }
    }

    private static func scanJSONNumber(_ line: Substring, from start: Substring.Index) -> Substring.Index? {
        var idx = start
        if idx < line.endIndex, line[idx] == "-" {
            idx = line.index(after: idx)
        }
        guard idx < line.endIndex, line[idx] >= "0" && line[idx] <= "9" else { return nil }
        if line[idx] == "0" {
            idx = line.index(after: idx)
        } else {
            while idx < line.endIndex, line[idx] >= "0" && line[idx] <= "9" {
                idx = line.index(after: idx)
            }
        }
        if idx < line.endIndex, line[idx] == "." {
            idx = line.index(after: idx)
            guard idx < line.endIndex, line[idx] >= "0" && line[idx] <= "9" else { return nil }
            while idx < line.endIndex, line[idx] >= "0" && line[idx] <= "9" {
                idx = line.index(after: idx)
            }
        }
        if idx < line.endIndex, line[idx] == "e" || line[idx] == "E" {
            idx = line.index(after: idx)
            if idx < line.endIndex, line[idx] == "+" || line[idx] == "-" {
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex, line[idx] >= "0" && line[idx] <= "9" else { return nil }
            while idx < line.endIndex, line[idx] >= "0" && line[idx] <= "9" {
                idx = line.index(after: idx)
            }
        }
        return idx
    }

    private static func isTruncatedJSONNumberPrefix(_ slice: Substring) -> Bool {
        let trimmed = slice.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if trimmed == "-" { return true }
        return trimmed.wholeMatch(of: /-?(?:0|[1-9][0-9]*)(?:\.[0-9]*)?(?:[eE][+-]?[0-9]*)?/) != nil
    }

    /// Removes the leading truncated JSON fragment from `slice` (lines between an aborted card
    /// fence opener and a valid inner card fence opener), returning any recovered prose lines.
    private static func stripAbortedJSONPrefix(from slice: ArraySlice<String>) -> [String] {
        let lines = Array(slice)
        var cursor = 0
        while cursor < lines.count, stripTrailingCR(lines[cursor]).trimmingCharacters(in: .whitespaces).isEmpty {
            cursor += 1
        }
        guard cursor < lines.count else { return [] }

        let firstTrimmed = stripTrailingCR(lines[cursor]).trimmingCharacters(in: .whitespaces)
        guard firstTrimmed.hasPrefix("{") || firstTrimmed.hasPrefix("[") else {
            return Array(lines[cursor...])
        }

        var parser = JSONPrefixParser()
        var sawBlankAfterJSON = false

        for lineIndex in cursor..<lines.count {
            let raw = stripTrailingCR(lines[lineIndex])
            if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                sawBlankAfterJSON = true
                continue
            }

            let isUnindented = !raw.hasPrefix(" ") && !raw.hasPrefix("\t")
            var probe = parser
            let result = probe.stepLine(raw)

            switch result {
            case .valid:
                // After a blank line, an unindented standalone quoted sentence (ending in
                // `.objectExpectColon` without a `:`) is prose, not a JSON key.
                if sawBlankAfterJSON && isUnindented && probe.state == .objectExpectColon {
                    return Array(lines[lineIndex...])
                }
                parser = probe
                sawBlankAfterJSON = false
                if parser.state == .complete {
                    var next = lineIndex + 1
                    while next < lines.count, stripTrailingCR(lines[next]).trimmingCharacters(in: .whitespaces).isEmpty {
                        next += 1
                    }
                    return next < lines.count ? Array(lines[next...]) : []
                }

            case .truncatedAtEOL:
                // An unindented open quote after a blank line is more likely prose than truncated JSON.
                if sawBlankAfterJSON && isUnindented && raw.hasPrefix("\"") && !raw.contains("\":") {
                    return Array(lines[lineIndex...])
                }
                var next = lineIndex + 1
                while next < lines.count, stripTrailingCR(lines[next]).trimmingCharacters(in: .whitespaces).isEmpty {
                    next += 1
                }
                return next < lines.count ? Array(lines[next...]) : []

            case .mismatch(let mismatchIndex, let consumedTokenOnLine):
                if !consumedTokenOnLine || sawBlankAfterJSON {
                    return Array(lines[lineIndex...])
                }
                let tail = String(raw[mismatchIndex...])
                var recovered = [tail]
                if lineIndex + 1 < lines.count {
                    recovered.append(contentsOf: lines[(lineIndex + 1)...])
                }
                return recovered
            }
        }

        return []
    }
}
