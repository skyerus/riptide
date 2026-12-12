import JavaScriptCore
import RiptideCore
import SwiftUI

struct CodePreview: View {
    let source: String
    let language: String
    var streaming = false
    var wrapLines = false
    var highlightByteLimit = 24_000

    @State private var highlighted: HighlightResult?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "Code" : language)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = source
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "document.on.document")
                        .font(.caption)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("copy-code")
            }
            .padding(.horizontal, 12)
            Divider()
            if wrapLines {
                code.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal) { code }
            }
        }
        .contentPanel()
        .task(id: HighlightRequest(source: source, language: language, streaming: streaming)) {
            copied = false
            if streaming { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            highlighted = NativeHighlighter.highlight(source, language: language, byteLimit: highlightByteLimit)
                .map { HighlightResult(source: source, language: language, text: $0) }
        }
    }

    private var code: some View {
        Text(highlighted?.source == source && highlighted?.language == language
             ? highlighted?.text ?? AttributedString(source) : AttributedString(source))
            .font(.system(.footnote, design: .monospaced))
            .lineSpacing(4)
            .fixedSize(horizontal: !wrapLines, vertical: true)
            .padding(12)
            .textSelection(.enabled)
    }

    static func language(for filename: String) -> String {
        let name = filename.lowercased()
        if ["dockerfile", "makefile", "cmakelists.txt"].contains(name) {
            return name == "cmakelists.txt" ? "cmake" : name
        }
        let suffix = (name as NSString).pathExtension
        switch suffix {
        case "c", "cc", "cpp", "h", "hpp": return "cpp"
        case "kt", "kts": return "kotlin"
        case "m", "mm": return "objectivec"
        case "mjs", "cjs", "jsx": return "javascript"
        case "tsx": return "typescript"
        case "toml": return "ini"
        default: return suffix
        }
    }

    private struct HighlightResult {
        let source: String
        let language: String
        let text: AttributedString
    }

    private struct HighlightRequest: Equatable {
        let source: String
        let language: String
        let streaming: Bool
    }
}

struct DiffPreview: View {
    let source: String
    var title = "Diff"
    @State private var copied = false

    var body: some View {
        let diff = UnifiedDiff(source)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "plus.forwardslash.minus").accessibilityHidden(true)
                Text(title).font(.caption.weight(.semibold))
                Spacer()
                Text("+\(diff.additions)").foregroundStyle(DiffLineStyle.foreground(.addition))
                Text("−\(diff.deletions)").foregroundStyle(DiffLineStyle.foreground(.deletion))
                Button {
                    UIPasteboard.general.string = source
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "document.on.document")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Copied diff" : "Copy diff")
            }
            .font(.caption.monospacedDigit())
            .padding(.leading, 12)
            Divider()
            GeometryReader { geometry in
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.lines.enumerated()), id: \.offset) { _, line in
                            HStack(spacing: 0) {
                                number(line.oldNumber)
                                number(line.newNumber)
                                Text(line.text.replacingOccurrences(of: "\t", with: "    "))
                                    .fixedSize()
                                    .padding(.horizontal, 8)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 3)
                            .foregroundStyle(DiffLineStyle.foreground(line.kind))
                            .background(DiffLineStyle.background(line.kind))
                        }
                    }
                    .font(.system(.caption, design: .monospaced))
                    .frame(minWidth: geometry.size.width)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.vertical, 4)
                }
            }
            .frame(height: min(CGFloat(diff.lines.count * 23 + 8), 328))
            .textSelection(.enabled)
            if diff.truncated {
                Divider()
                Text("Preview only. Copy diff for the full patch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        }
        .contentPanel()
        .accessibilityIdentifier("markdown-diff")
        .onChange(of: source) { copied = false }
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .foregroundStyle(.secondary)
            .frame(minWidth: 32, alignment: .trailing)
            .padding(.trailing, 5)
            .accessibilityHidden(true)
    }

}

@MainActor enum DiffLineStyle {
    static func foreground(_ kind: UnifiedDiff.Kind) -> Color {
        switch kind {
        case .addition: ChatTheme.light.isLight ? Color(red: 0.08, green: 0.37, blue: 0.24) : Color(red: 0.73, green: 0.83, blue: 0.69)
        case .deletion: ChatTheme.warning
        case .hunk: ChatTheme.light.isLight ? Color(red: 0.14, green: 0.32, blue: 0.62) : Color(red: 0.68, green: 0.77, blue: 1)
        case .file: .secondary
        default: .primary
        }
    }

    static func background(_ kind: UnifiedDiff.Kind) -> Color {
        switch kind {
        case .addition: Color.green.opacity(0.12)
        case .deletion: Color.red.opacity(0.15)
        case .hunk: Color.blue.opacity(0.10)
        default: .clear
        }
    }
}

extension View {
    func contentPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return background(ChatTheme.surface, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(ChatTheme.border, lineWidth: 0.5).allowsHitTesting(false) }
    }
}

@MainActor
private enum NativeHighlighter {
    private static let context: JSContext? = {
        guard let url = Bundle.main.url(forResource: "highlight", withExtension: "js", subdirectory: "RichContent"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              let context = JSContext() else { return nil }
        context.evaluateScript(script)
        return context
    }()

    static func highlight(_ text: String, language: String, byteLimit: Int) -> AttributedString? {
        guard !language.isEmpty, text.utf8.count <= byteLimit,
              let value = context?.objectForKeyedSubscript("highlightCode")?.call(withArguments: [text, language]),
              !value.isNull, !value.isUndefined, let html = value.toString() else { return nil }
        let delegate = HighlightSpans()
        let parser = XMLParser(data: Data("<root>\(html)</root>".utf8))
        parser.delegate = delegate
        return parser.parse() ? delegate.output : nil
    }
}

private final class HighlightSpans: NSObject, XMLParserDelegate {
    var output = AttributedString()
    private var colors: [Color?] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let scopes = Set((attributes["class"] ?? "").split(separator: " "))
        func adaptive(day: UIColor, night: UIColor) -> Color {
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? night : day })
        }
        let color: Color?
        if !scopes.isDisjoint(with: ["hljs-comment", "hljs-quote"]) {
            color = adaptive(day: UIColor(red: 0.29, green: 0.37, blue: 0.41, alpha: 1),
                             night: UIColor(red: 0.57, green: 0.63, blue: 0.68, alpha: 1))
        } else if !scopes.isDisjoint(with: ["hljs-keyword", "hljs-selector-tag", "hljs-meta"]) {
            color = adaptive(day: UIColor(red: 0.42, green: 0.18, blue: 0.62, alpha: 1),
                             night: UIColor(red: 0.85, green: 0.69, blue: 1, alpha: 1))
        } else if !scopes.isDisjoint(with: ["hljs-string", "hljs-regexp", "hljs-addition"]) {
            color = adaptive(day: UIColor(red: 0.11, green: 0.36, blue: 0.16, alpha: 1),
                             night: UIColor(red: 0.67, green: 0.89, blue: 0.67, alpha: 1))
        } else if !scopes.isDisjoint(with: ["hljs-number", "hljs-literal", "hljs-deletion"]) {
            color = adaptive(day: UIColor(red: 0.57, green: 0.23, blue: 0.1, alpha: 1),
                             night: UIColor(red: 1, green: 0.75, blue: 0.57, alpha: 1))
        } else if !scopes.isDisjoint(with: ["hljs-title", "hljs-type", "hljs-built_in", "hljs-attr"]) {
            color = adaptive(day: UIColor(red: 0.05, green: 0.34, blue: 0.56, alpha: 1),
                             night: UIColor(red: 0.60, green: 0.83, blue: 1, alpha: 1))
        } else {
            color = nil
        }
        colors.append(color ?? colors.last.flatMap { $0 })
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        var token = AttributedString(string)
        token.foregroundColor = colors.last.flatMap { $0 }
        output.append(token)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        _ = colors.popLast()
    }
}
