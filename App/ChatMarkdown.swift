import Markdown
import RiptideCore
import SwiftUI

struct ChatMarkdown: View {
    let source: String
    var streaming = false
    var openLink: ((URL) -> Void)? = nil
    var requestBuy: ((ShoppingCardItem) -> Void)? = nil
    var purchaseApprovalModel: AgentChatModel? = nil
    var onPurchaseApproved: ((PurchaseMandate) -> Void)? = nil
    var actionCardResolutions: [String: ActionCardResolution] = [:]
    var onActionCardSubmit: ((ActionCardSubmission) -> Void)? = nil
    var onOpenBrowser: ((ActionCard) -> Void)? = nil
    var demoMediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)? = nil

    var body: some View {
        let split = MarkdownStreamSource(source, streaming: streaming)
        let stream = hasCompleteLink(in: split.pending)
            ? MarkdownStreamSource(source, streaming: false)
            : split
        VStack(alignment: .leading, spacing: 4) {
            if !stream.committed.isEmpty {
                FormattedMarkdown(
                    source: stream.committed,
                    streaming: streaming,
                    canRequestBuy: requestBuy != nil,
                    requestBuy: requestBuy,
                    canApprovePurchase: purchaseApprovalModel != nil,
                    purchaseApprovalModel: purchaseApprovalModel,
                    onPurchaseApproved: onPurchaseApproved,
                    openLink: openLink,
                    actionCardResolutions: actionCardResolutions,
                    canSubmitActionCard: onActionCardSubmit != nil,
                    onActionCardSubmit: onActionCardSubmit,
                    canOpenBrowser: onOpenBrowser != nil,
                    onOpenBrowser: onOpenBrowser,
                    canLoadDemoMedia: demoMediaLoader != nil,
                    demoMediaLoader: demoMediaLoader
                ).equatable()
            }
            if !stream.pending.isEmpty {
                Text(stream.pending)
                    .accessibilityIdentifier("markdown-live-tail")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lineSpacing(3)
        .textSelection(.enabled)
        .environment(\.openURL, openLink.map { openLink in
            OpenURLAction { url in
                guard ChatLinks.isWebLink(url) else { return .discarded }
                openLink(url)
                return .handled
            }
        } ?? ChatLinks.openURL)
    }

    private func hasCompleteLink(in tail: String) -> Bool {
        guard openLink != nil, tail.last == ")" || tail.last == ">",
              let paragraph = Array(Document(parsing: source).children).last as? Paragraph else { return false }
        return paragraph.children.contains { $0 is Markdown.Link }
    }
}

private struct FormattedMarkdown: View, Equatable {
    let source: String
    let streaming: Bool
    let canRequestBuy: Bool
    let requestBuy: ((ShoppingCardItem) -> Void)?
    let canApprovePurchase: Bool
    let purchaseApprovalModel: AgentChatModel?
    let onPurchaseApproved: ((PurchaseMandate) -> Void)?
    let openLink: ((URL) -> Void)?
    let actionCardResolutions: [String: ActionCardResolution]
    let canSubmitActionCard: Bool
    let onActionCardSubmit: ((ActionCardSubmission) -> Void)?
    let canOpenBrowser: Bool
    let onOpenBrowser: ((ActionCard) -> Void)?
    let canLoadDemoMedia: Bool
    let demoMediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)?
    @Environment(\.openURL) private var openURL
    @State private var selection: ChatSourceSelection?
    @State private var pendingURL: URL?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
            && lhs.streaming == rhs.streaming
            && lhs.canRequestBuy == rhs.canRequestBuy
            && lhs.canApprovePurchase == rhs.canApprovePurchase
            && lhs.actionCardResolutions == rhs.actionCardResolutions
            && lhs.canSubmitActionCard == rhs.canSubmitActionCard
            && lhs.canOpenBrowser == rhs.canOpenBrowser
            && lhs.canLoadDemoMedia == rhs.canLoadDemoMedia
    }

    var body: some View {
        let blocks = Array(Document(parsing: source).children)
        let footer = streaming ? nil : ChatSourceFooter(blocks: blocks)
        VStack(alignment: .leading, spacing: ChatSourceSpacing.footer) {
            MarkdownBlocks(
                blocks: Array(blocks.dropLast(footer?.blockCount ?? 0)),
                sourceLines: source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline),
                streaming: streaming,
                footer: footer,
                requestBuy: requestBuy,
                purchaseApprovalModel: purchaseApprovalModel,
                onPurchaseApproved: onPurchaseApproved,
                openLink: openLink,
                actionCardResolutions: actionCardResolutions,
                onActionCardSubmit: onActionCardSubmit,
                onOpenBrowser: onOpenBrowser,
                demoMediaLoader: demoMediaLoader
            )
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "riptide-citation" else {
                    openURL(url)
                    return .handled
                }
                let numbers = url.lastPathComponent.split(separator: ",").compactMap { Int($0) }
                guard let sources = footer?.sources(numbered: numbers), !sources.isEmpty else { return .discarded }
                selection = ChatSourceSelection(sources: sources)
                return .handled
            })

            if let footer {
                Button {
                    selection = ChatSourceSelection(sources: footer.sources)
                } label: {
                    Label("Sources", systemImage: "link")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(.secondary)
                .accessibilityIdentifier("chat-sources")
            }
        }
        .sheet(item: $selection, onDismiss: {
            guard let pendingURL else { return }
            self.pendingURL = nil
            openURL(pendingURL)
        }) { selection in
            ChatSourcesSheet(sources: selection.sources) { url in
                pendingURL = url
                self.selection = nil
            }
        }
    }
}

private struct MarkdownBlocks: View {
    let blocks: [any Markup]
    let sourceLines: [Substring]
    let streaming: Bool
    let footer: ChatSourceFooter?
    var requestBuy: ((ShoppingCardItem) -> Void)? = nil
    var purchaseApprovalModel: AgentChatModel? = nil
    var onPurchaseApproved: ((PurchaseMandate) -> Void)? = nil
    var openLink: ((URL) -> Void)? = nil
    var actionCardResolutions: [String: ActionCardResolution] = [:]
    var onActionCardSubmit: ((ActionCardSubmission) -> Void)? = nil
    var onOpenBrowser: ((ActionCard) -> Void)? = nil
    var demoMediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)? = nil
    @ScaledMetric(relativeTo: .subheadline) private var minimumColumnWidth: CGFloat = 104

    var body: some View {
        VStack(alignment: .leading, spacing: ChatSourceSpacing.paragraph) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                if let table = block as? Markdown.Table {
                    tableView(table)
                } else if let code = block as? CodeBlock {
                    let language = code.language?.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
                    if (language == "shopping" || language == "products"), isClosed(code),
                       let shelf = ShoppingShelf(jsonSource: code.code) {
                        ChatShoppingCardsView(shelf: shelf, requestBuy: requestBuy).id(code.code)
                    } else if language == "purchase-approval", isClosed(code),
                              let approvalBlock = PurchaseApprovalBlock(jsonSource: code.code),
                              let purchaseApprovalModel {
                        PurchaseApprovalCard(
                            mandateID: approvalBlock.mandateID,
                            model: purchaseApprovalModel,
                            onApproved: onPurchaseApproved
                        )
                        .id(approvalBlock.mandateID)
                    } else if language == "action-card", isClosed(code),
                              let actionCard = ActionCard(jsonSource: code.code) {
                        ChatActionCardView(
                            card: actionCard,
                            resolution: actionCardResolutions[actionCard.id],
                            openLink: openLink,
                            onSubmit: onActionCardSubmit,
                            onOpenBrowser: onOpenBrowser
                        )
                        .id(actionCard.id)
                    } else if language == "demo", isClosed(code),
                              let demo = DemoArtifact(jsonSource: code.code) {
                        ChatDemoCardView(
                            demo: demo,
                            mediaLoader: demoMediaLoader
                        )
                        .id(demo.id)
                    } else if language == "mermaid", isClosed(code) {
                        DiagramPreview(source: code.code).id(code.code)
                    } else if language == "diff" || language == "patch" {
                        DiffPreview(source: code.code)
                    } else {
                        CodePreview(source: code.code, language: language, streaming: streaming && !isClosed(code))
                    }
                } else if let heading = block as? Heading {
                    inline(content(of: heading))
                        .font(heading.level == 1 ? .title3.weight(.semibold) : .headline)
                        .accessibilityAddTraits(.isHeader)
                } else if let paragraph = block as? Paragraph {
                    inline(content(of: paragraph))
                } else if let ordered = block as? OrderedList {
                    list(ordered, start: Int(ordered.startIndex))
                } else if let unordered = block as? UnorderedList {
                    list(unordered, start: nil)
                } else if let quote = block as? BlockQuote {
                    nested(quote)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) {
                            Capsule().fill(ChatTheme.border).frame(width: 3)
                        }
                } else if block is ThematicBreak {
                    Divider()
                } else {
                    inline(block.format().trimmingCharacters(in: .newlines))
                }
            }
        }
    }

    private func nested(_ block: any Markup) -> MarkdownBlocks {
        MarkdownBlocks(
            blocks: Array(block.children),
            sourceLines: sourceLines,
            streaming: streaming,
            footer: footer,
            requestBuy: requestBuy,
            purchaseApprovalModel: purchaseApprovalModel,
            onPurchaseApproved: onPurchaseApproved,
            openLink: openLink,
            actionCardResolutions: actionCardResolutions,
            onActionCardSubmit: onActionCardSubmit,
            onOpenBrowser: onOpenBrowser,
            demoMediaLoader: demoMediaLoader
        )
    }

    private func list(_ block: any Markup, start: Int?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(block.children.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let checkbox = (item as? ListItem)?.checkbox {
                        let checked = checkbox == .checked
                        Image(systemName: checked ? "checkmark.square" : "square")
                            .accessibilityLabel(checked ? "Done" : "Not done")
                    } else {
                        Text(start.map { "\($0 + index)." } ?? "•")
                            .monospacedDigit()
                            .accessibilityHidden(true)
                    }
                    nested(item)
                }
            }
        }
    }

    private func isClosed(_ code: CodeBlock) -> Bool {
        guard let range = code.range,
              range.lowerBound.line > 0,
              range.upperBound.line <= sourceLines.count,
              range.upperBound.line > range.lowerBound.line else { return false }
        let opener = sourceLines[range.lowerBound.line - 1]
        let leadingBytes = opener.utf8.dropFirst(max(0, range.lowerBound.column - 1))
        let openFence = Substring(String(decoding: leadingBytes, as: UTF8.self))
        let closer = sourceLines[range.upperBound.line - 1]
        guard MarkdownStreamSource.closesFence(opening: openFence, closing: closer) else { return false }
        let lastCodeLine = code.code.split(whereSeparator: \.isNewline).last
        return lastCodeLine?.trimmingCharacters(in: .whitespaces) != closer.trimmingCharacters(in: .whitespaces)
    }

    private func tableView(_ table: Markdown.Table) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let columns = CGFloat(max(1, table.head.childCount))
        let spacing: CGFloat = 1
        return ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: spacing, verticalSpacing: 1) {
                GridRow {
                    ForEach(Array(table.head.children.enumerated()), id: \.offset) { column, cell in
                        tableCell(cell, alignment: alignment(of: table, column: column))
                            .fontWeight(.semibold)
                            .background(ChatTheme.surface)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                ForEach(Array(table.body.children.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.children.enumerated()), id: \.offset) { column, cell in
                            tableCell(cell, alignment: alignment(of: table, column: column))
                                .background(ChatTheme.background)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .containerRelativeFrame(.horizontal) { viewportWidth, _ in
                max(viewportWidth, columns * minimumColumnWidth + spacing * (columns - 1))
            }
            .background(ChatTheme.border)
            .clipShape(shape)
            .overlay { shape.strokeBorder(ChatTheme.border, lineWidth: 0.5) }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .accessibilityIdentifier("markdown-table")
    }

    private func tableCell(_ cell: any Markup, alignment: (frame: Alignment, text: TextAlignment)) -> some View {
        inline(content(of: cell))
            .font(.subheadline)
            .multilineTextAlignment(alignment.text)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minWidth: minimumColumnWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: alignment.frame)
    }

    private func alignment(of table: Markdown.Table, column: Int) -> (Alignment, TextAlignment) {
        guard table.columnAlignments.indices.contains(column) else { return (.leading, .leading) }
        switch table.columnAlignments[column] {
        case .center: return (.center, .center)
        case .right: return (.trailing, .trailing)
        default: return (.leading, .leading)
        }
    }

    private func content(of markup: any Markup) -> String {
        Paragraph(markup.children.compactMap { $0 as? any InlineMarkup })
            .format().trimmingCharacters(in: .newlines)
    }

    @ViewBuilder
    private func inline(_ value: String) -> some View {
        let rich = (try? AttributedString(
            markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(value)
        let styled = ChatLinks.styled(rich)
        if let footer {
            footer.citing(styled).textRenderer(ChatCitationRenderer())
        } else {
            SwiftUI.Text(styled)
        }
    }
}

enum ChatLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    @MainActor static let openURL = OpenURLAction { url in isWebLink(url) ? .systemAction : .discarded }

    static func styled(_ text: AttributedString) -> AttributedString {
        var result = text
        let plain = String(text.characters)
        for match in detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? [] {
            guard let url = match.url, isWebLink(url),
                  let range = Range(match.range, in: plain),
                  let start = AttributedString.Index(range.lowerBound, within: text),
                  let end = AttributedString.Index(range.upperBound, within: text),
                  text[start..<end].runs.allSatisfy({
                      $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true
                  }) else { continue }
            result[start..<end].link = url
        }
        let webLinks = result.runs.compactMap { run in
            run.link.flatMap { isWebLink($0) ? run.range : nil }
        }
        for range in webLinks {
            result[range].foregroundColor = ChatTheme.sidebarAccent
            result[range].underlineStyle = .single
        }
        return result
    }

    static func isWebLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }
}
