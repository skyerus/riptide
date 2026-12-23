import Markdown
import RiptideCore
import SwiftUI
import UIKit

struct AssistantCitationSource: Equatable, Hashable, Sendable {
    let environmentId: String
    let threadId: String
    let messageId: String
}

struct ChatMarkdown: View {
    let source: String
    var streaming = false
    var openLink: ((URL) -> Void)? = nil
    var requestBuy: ((ShoppingCardItem) -> Void)? = nil
    var purchaseApprovalModel: AgentChatModel? = nil
    var onPurchaseApproved: ((PurchaseMandate) -> Void)? = nil
    var onSignetConnected: ((SignetOAuthCompletion) -> Void)? = nil
    var actionCardResolutions: [String: ActionCardResolution] = [:]
    var onActionCardSubmit: ((ActionCardSubmission) -> Void)? = nil
    var onOpenBrowser: ((ActionCard) -> Void)? = nil
    var onOpenJobs: ((String?) -> Void)? = nil
    var demoMediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)? = nil
    var citationSource: AssistantCitationSource? = nil
    var onCite: ((AssistantCitation) -> Void)? = nil
    var highlightedCitation: AssistantCitation? = nil

    var body: some View {
        let split = MarkdownStreamSource(source, streaming: streaming)
        let stream = hasCompleteLink(in: split.pending)
            ? MarkdownStreamSource(source, streaming: false)
            : split
        let activeHighlight: AssistantCitation? = {
            guard let highlightedCitation, let citationSource,
                  highlightedCitation.messageId == citationSource.messageId else { return nil }
            return highlightedCitation
        }()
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
                    onSignetConnected: onSignetConnected,
                    openLink: openLink,
                    actionCardResolutions: actionCardResolutions,
                    canSubmitActionCard: onActionCardSubmit != nil,
                    onActionCardSubmit: onActionCardSubmit,
                    canOpenBrowser: onOpenBrowser != nil,
                    onOpenBrowser: onOpenBrowser,
                    canOpenJobs: onOpenJobs != nil,
                    onOpenJobs: onOpenJobs,
                    canLoadDemoMedia: demoMediaLoader != nil,
                    demoMediaLoader: demoMediaLoader,
                    citationSource: citationSource,
                    canCite: citationSource != nil && onCite != nil,
                    onCite: onCite,
                    highlightedCitation: activeHighlight
                ).equatable()
            }
            if !stream.pending.isEmpty {
                Text(stream.pending)
                    .accessibilityIdentifier("markdown-live-tail")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lineSpacing(4)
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
              tail.contains("](") || tail.contains("://"),
              let paragraph = Array(Document(parsing: tail).children).last as? Paragraph else { return false }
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
    let onSignetConnected: ((SignetOAuthCompletion) -> Void)?
    let openLink: ((URL) -> Void)?
    let actionCardResolutions: [String: ActionCardResolution]
    let canSubmitActionCard: Bool
    let onActionCardSubmit: ((ActionCardSubmission) -> Void)?
    let canOpenBrowser: Bool
    let onOpenBrowser: ((ActionCard) -> Void)?
    let canOpenJobs: Bool
    let onOpenJobs: ((String?) -> Void)?
    let canLoadDemoMedia: Bool
    let demoMediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)?
    let citationSource: AssistantCitationSource?
    let canCite: Bool
    let onCite: ((AssistantCitation) -> Void)?
    let highlightedCitation: AssistantCitation?
    @Environment(\.openURL) private var openURL
    @State private var selection: ChatSourceSelection?
    @State private var pendingURL: URL?
    @State private var citationAlert: (title: String, message: String)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
            && lhs.streaming == rhs.streaming
            && lhs.canRequestBuy == rhs.canRequestBuy
            && lhs.canApprovePurchase == rhs.canApprovePurchase
            && lhs.actionCardResolutions == rhs.actionCardResolutions
            && lhs.canSubmitActionCard == rhs.canSubmitActionCard
            && lhs.canOpenBrowser == rhs.canOpenBrowser
            && lhs.canOpenJobs == rhs.canOpenJobs
            && lhs.canLoadDemoMedia == rhs.canLoadDemoMedia
            && lhs.citationSource == rhs.citationSource
            && lhs.canCite == rhs.canCite
            && lhs.highlightedCitation == rhs.highlightedCitation
    }

    var body: some View {
        let normalizedSource = CardMarkdownNormalizer.normalize(source, streaming: streaming)
        let blocks = MarkdownParseCache.blocks(for: normalizedSource)
        let footer = streaming ? nil : ChatSourceFooter(blocks: blocks)
        let handleURL: (URL) -> Void = { url in
            if url.scheme == "riptide-citation" {
                let numbers = url.lastPathComponent.split(separator: ",").compactMap { Int($0) }
                if let sources = footer?.sources(numbered: numbers), !sources.isEmpty {
                    selection = ChatSourceSelection(sources: sources)
                }
            } else {
                openURL(url)
            }
        }
        let citeHandler: ((String, NSRange, String) -> Void)? = {
            guard let citationSource, let onCite else { return nil }
            return { selectedText, range, fullText in
                let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                if selectedText.utf16.count > AssistantCitation.maxTextLength {
                    citationAlert = (
                        "Quote is too long",
                        "Select up to \(AssistantCitation.maxTextLength.formatted()) characters to cite."
                    )
                    return
                }
                guard let selector = AssistantCitation.createSelector(
                    in: fullText,
                    rawUTF16Start: range.location,
                    rawUTF16End: range.location + range.length
                ),
                let citation = AssistantCitation(
                    environmentId: citationSource.environmentId,
                    threadId: citationSource.threadId,
                    messageId: citationSource.messageId,
                    selector: selector
                ) else {
                    citationAlert = (
                        "Unable to locate quote",
                        "Select more surrounding text to cite its source accurately."
                    )
                    return
                }
                onCite(citation)
            }
        }()

        VStack(alignment: .leading, spacing: ChatSourceSpacing.footer) {
            MarkdownBlocks(
                blocks: Array(blocks.dropLast(footer?.blockCount ?? 0)),
                sourceLines: normalizedSource.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline),
                streaming: streaming,
                footer: footer,
                requestBuy: requestBuy,
                purchaseApprovalModel: purchaseApprovalModel,
                onPurchaseApproved: onPurchaseApproved,
                onSignetConnected: onSignetConnected,
                openLink: openLink,
                actionCardResolutions: actionCardResolutions,
                onActionCardSubmit: onActionCardSubmit,
                onOpenBrowser: onOpenBrowser,
                onOpenJobs: onOpenJobs,
                demoMediaLoader: demoMediaLoader,
                onCiteSelection: citeHandler,
                highlightedCitation: highlightedCitation,
                onOpenResolvedURL: handleURL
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
        .alert(
            citationAlert?.title ?? "Quote",
            isPresented: Binding(
                get: { citationAlert != nil },
                set: { if !$0 { citationAlert = nil } }
            )
        ) {
            Button("OK", role: .cancel) { citationAlert = nil }
        } message: {
            SwiftUI.Text(citationAlert?.message ?? "")
        }
    }
}

private struct MarkdownBlocks: View {
    let blocks: [any Markup]
    let sourceLines: [Substring]
    let streaming: Bool
    let footer: ChatSourceFooter?
    var inBlockQuote = false
    var requestBuy: ((ShoppingCardItem) -> Void)? = nil
    var purchaseApprovalModel: AgentChatModel? = nil
    var onPurchaseApproved: ((PurchaseMandate) -> Void)? = nil
    var onSignetConnected: ((SignetOAuthCompletion) -> Void)? = nil
    var openLink: ((URL) -> Void)? = nil
    var actionCardResolutions: [String: ActionCardResolution] = [:]
    var onActionCardSubmit: ((ActionCardSubmission) -> Void)? = nil
    var onOpenBrowser: ((ActionCard) -> Void)? = nil
    var onOpenJobs: ((String?) -> Void)? = nil
    var demoMediaLoader: (@Sendable (UUID) async throws -> DemoAssetPayload)? = nil
    var onCiteSelection: ((String, NSRange, String) -> Void)? = nil
    var highlightedCitation: AssistantCitation? = nil
    var onOpenResolvedURL: ((URL) -> Void)? = nil
    @ScaledMetric(relativeTo: .subheadline) private var minimumColumnWidth: CGFloat = 104
    @ScaledMetric(relativeTo: .body) private var paragraphGapFontSize: CGFloat = 4
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private enum RenderedBlock {
        case textRun([any Markup])
        case block(any Markup)
    }

    var body: some View {
        let groupedBlocks = Self.group(blocks, inBlockQuote: inBlockQuote)
        VStack(alignment: .leading, spacing: ChatSourceSpacing.paragraph) {
            ForEach(Array(groupedBlocks.enumerated()), id: \.offset) { _, item in
                switch item {
                case .textRun(let run):
                    renderTextRun(run)
                case .block(let block):
                    renderBlock(block)
                }
            }
        }
    }

    @ViewBuilder
    private func renderBlock(_ block: any Markup) -> some View {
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
            } else if language == "signet-connect", isClosed(code),
                      let connectBlock = SignetConnectBlock(jsonSource: code.code),
                      let purchaseApprovalModel {
                SignetConnectCard(
                    block: connectBlock,
                    model: purchaseApprovalModel,
                    onConnected: onSignetConnected
                )
                .id(connectBlock.id)
            } else if language == "signet-cron-mandate", isClosed(code),
                      let mandateBlock = SignetCronMandateBlock(jsonSource: code.code),
                      let purchaseApprovalModel {
                SignetCronMandateCard(
                    block: mandateBlock,
                    model: purchaseApprovalModel
                )
                .id(mandateBlock.id)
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
            } else if language == "job-card", isClosed(code),
                      let jobCard = JobCard(jsonSource: code.code) {
                ChatJobCardView(
                    card: jobCard,
                    model: purchaseApprovalModel,
                    onOpenJobs: onOpenJobs
                )
                .id(jobCard.id)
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
            let role: TextStyleRole = heading.level == 1 ? .heading1 : .heading2
            renderInlineText(content(of: heading), role: role, alignment: .natural)
                .accessibilityAddTraits(.isHeader)
        } else if let ordered = block as? OrderedList {
            list(ordered, start: Int(ordered.startIndex))
        } else if let unordered = block as? UnorderedList {
            list(unordered, start: nil)
        } else if let quote = block as? BlockQuote {
            nested(quote, inBlockQuote: true)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Capsule().fill(ChatTheme.border).frame(width: 3)
                }
        } else if block is ThematicBreak {
            Divider()
        } else {
            renderInlineText(block.format().trimmingCharacters(in: .newlines), role: .body, alignment: .natural)
        }
    }

    private static func group(_ blocks: [any Markup], inBlockQuote: Bool) -> [RenderedBlock] {
        var result: [RenderedBlock] = []
        var pendingText: [any Markup] = []
        func flushPending() {
            guard !pendingText.isEmpty else { return }
            result.append(.textRun(pendingText))
            pendingText.removeAll(keepingCapacity: true)
        }
        for block in blocks {
            if isMergeableTextBlock(block, inBlockQuote: inBlockQuote) {
                pendingText.append(block)
            } else {
                flushPending()
                result.append(.block(block))
            }
        }
        flushPending()
        return result
    }

    private static func isMergeableTextBlock(_ block: any Markup, inBlockQuote: Bool) -> Bool {
        if block is Paragraph { return true }
        if block is Markdown.Table || block is CodeBlock || block is BlockQuote || block is ThematicBreak {
            return false
        }
        if inBlockQuote {
            if block is Heading { return true }
            if let list = block as? any ListItemContainer {
                return isSimpleTextList(list)
            }
            return true
        }
        if block is Heading || block is OrderedList || block is UnorderedList {
            return false
        }
        return true
    }

    private static func isSimpleTextList(_ list: any ListItemContainer) -> Bool {
        for child in list.children {
            guard let item = child as? ListItem, item.checkbox == nil, item.childCount > 0 else {
                return false
            }
            for itemChild in item.children where !(itemChild is Paragraph) {
                return false
            }
        }
        return true
    }

    private enum TextStyleRole {
        case body
        case heading1
        case heading2
        case tableHeader
        case tableCell

        var uiFont: UIFont {
            switch self {
            case .body:
                return .preferredFont(forTextStyle: .body)
            case .heading1:
                let base = UIFont.preferredFont(forTextStyle: .title3)
                return .systemFont(ofSize: base.pointSize, weight: .semibold)
            case .heading2:
                return .preferredFont(forTextStyle: .headline)
            case .tableHeader:
                let base = UIFont.preferredFont(forTextStyle: .subheadline)
                return .systemFont(ofSize: base.pointSize, weight: .semibold)
            case .tableCell:
                return .preferredFont(forTextStyle: .subheadline)
            }
        }

        var swiftUIFont: Font? {
            switch self {
            case .body: nil
            case .heading1: .title3.weight(.semibold)
            case .heading2: .headline
            case .tableHeader: .subheadline.weight(.semibold)
            case .tableCell: .subheadline
            }
        }
    }

    @ViewBuilder
    private func renderTextRun(_ run: [any Markup]) -> some View {
        if onCiteSelection != nil || highlightedCitation != nil {
            let nsAttributed = nsAttributedRun(run)
            let sig = "\(nsAttributed.string)|\(inBlockQuote)|\(dynamicTypeSize)|\(footer != nil)"
            SelectableMarkdownTextView(
                attributedText: nsAttributed,
                signature: sig,
                highlightCitation: highlightedCitation,
                textAlignment: .natural,
                onCite: onCiteSelection,
                onOpenURL: { url in
                    if let onOpenResolvedURL { onOpenResolvedURL(url) }
                    else { openURL(url) }
                }
            )
            .accessibilityRepresentation {
                if let footer {
                    footer.citing(attributedRun(run)).textRenderer(ChatCitationRenderer())
                } else {
                    SwiftUI.Text(nsAttributed.string)
                }
            }
        } else if let footer {
            footer.citing(attributedRun(run)).textRenderer(ChatCitationRenderer())
        } else {
            SwiftUI.Text(attributedRun(run))
        }
    }

    @ViewBuilder
    private func renderInlineText(_ value: String, role: TextStyleRole, alignment: NSTextAlignment) -> some View {
        let styled = inlineAttributed(value)
        if onCiteSelection != nil || highlightedCitation != nil {
            let nsAttributed = nsInlineAttributed(styled, baseFont: role.uiFont, textColor: baseUITextColor)
            let sig = "\(value)|\(role)|\(inBlockQuote)|\(dynamicTypeSize)|\(footer != nil)"
            SelectableMarkdownTextView(
                attributedText: nsAttributed,
                signature: sig,
                highlightCitation: highlightedCitation,
                textAlignment: alignment,
                onCite: onCiteSelection,
                onOpenURL: { url in
                    if let onOpenResolvedURL { onOpenResolvedURL(url) }
                    else { openURL(url) }
                }
            )
            .accessibilityRepresentation {
                let textView: SwiftUI.Text = footer.map { $0.citing(styled) } ?? SwiftUI.Text(styled)
                if let font = role.swiftUIFont {
                    textView.font(font)
                } else {
                    textView
                }
            }
        } else {
            let textView: some View = Group {
                if let footer {
                    footer.citing(styled).textRenderer(ChatCitationRenderer())
                } else {
                    SwiftUI.Text(styled)
                }
            }
            if let font = role.swiftUIFont {
                textView.font(font)
            } else {
                textView
            }
        }
    }

    private var baseUITextColor: UIColor {
        inBlockQuote ? .secondaryLabel : UIColor(ChatTheme.ink)
    }

    private var paragraphBreakAttributed: AttributedString {
        var result = AttributedString("\n")
        var spacer = AttributedString("\n")
        spacer.font = .system(size: paragraphGapFontSize)
        result.append(spacer)
        return result
    }

    private var nsParagraphBreak: NSAttributedString {
        let result = NSMutableAttributedString(string: "\n", attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body),
            .foregroundColor: baseUITextColor,
        ])
        result.append(NSAttributedString(string: "\n", attributes: [
            .font: UIFont.systemFont(ofSize: paragraphGapFontSize),
            .foregroundColor: baseUITextColor,
        ]))
        return result
    }

    private func attributedRun(_ run: [any Markup]) -> AttributedString {
        joinAttributed(run.map(attributedPiece(for:)), separator: paragraphBreakAttributed)
    }

    private func nsAttributedRun(_ run: [any Markup]) -> NSAttributedString {
        let pieces = run.map(nsAttributedPiece(for:))
        return joinNSAttributed(pieces, separator: nsParagraphBreak)
    }

    private func joinAttributed(_ pieces: [AttributedString], separator: AttributedString) -> AttributedString {
        guard var combined = pieces.first else { return AttributedString() }
        for piece in pieces.dropFirst() {
            combined.append(separator)
            combined.append(piece)
        }
        return combined
    }

    private func joinNSAttributed(_ pieces: [NSAttributedString], separator: NSAttributedString) -> NSAttributedString {
        guard let first = pieces.first else { return NSAttributedString() }
        let combined = NSMutableAttributedString(attributedString: first)
        for piece in pieces.dropFirst() {
            combined.append(separator)
            combined.append(piece)
        }
        return combined
    }

    private func attributedPiece(for block: any Markup) -> AttributedString {
        if let paragraph = block as? Paragraph {
            return inlineAttributed(content(of: paragraph))
        }
        if let heading = block as? Heading {
            var text = inlineAttributed(content(of: heading))
            text.font = heading.level == 1 ? .title3.weight(.semibold) : .headline
            return text
        }
        if let ordered = block as? OrderedList {
            return inlineListAttributed(ordered, start: Int(ordered.startIndex))
        }
        if let unordered = block as? UnorderedList {
            return inlineListAttributed(unordered, start: nil)
        }
        return inlineAttributed(block.format().trimmingCharacters(in: .newlines))
    }

    private func nsAttributedPiece(for block: any Markup) -> NSAttributedString {
        if let paragraph = block as? Paragraph {
            return nsInlineAttributed(inlineAttributed(content(of: paragraph)), baseFont: TextStyleRole.body.uiFont, textColor: baseUITextColor)
        }
        if let heading = block as? Heading {
            let role: TextStyleRole = heading.level == 1 ? .heading1 : .heading2
            return nsInlineAttributed(inlineAttributed(content(of: heading)), baseFont: role.uiFont, textColor: baseUITextColor)
        }
        if let ordered = block as? OrderedList {
            return nsInlineListAttributed(ordered, start: Int(ordered.startIndex))
        }
        if let unordered = block as? UnorderedList {
            return nsInlineListAttributed(unordered, start: nil)
        }
        return nsInlineAttributed(
            inlineAttributed(block.format().trimmingCharacters(in: .newlines)),
            baseFont: TextStyleRole.body.uiFont,
            textColor: baseUITextColor
        )
    }

    private func inlineListAttributed(_ list: any Markup, start: Int?) -> AttributedString {
        let items = Array(list.children.enumerated()).map { index, item -> AttributedString in
            var marker = AttributedString(start.map { "\($0 + index). " } ?? "• ")
            if start != nil {
                marker.font = .body.monospacedDigit()
            }
            let paragraphs = item.children.compactMap { $0 as? Paragraph }.map { inlineAttributed(content(of: $0)) }
            marker.append(joinAttributed(paragraphs, separator: paragraphBreakAttributed))
            return marker
        }
        return joinAttributed(items, separator: AttributedString("\n"))
    }

    private func nsInlineListAttributed(_ list: any Markup, start: Int?) -> NSAttributedString {
        let baseFont = TextStyleRole.body.uiFont
        let markerFont = start != nil
            ? UIFont.monospacedDigitSystemFont(ofSize: baseFont.pointSize, weight: .regular)
            : baseFont
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 3
        let items = Array(list.children.enumerated()).map { index, item -> NSAttributedString in
            let line = NSMutableAttributedString(
                string: start.map { "\($0 + index). " } ?? "• ",
                attributes: [
                    .font: markerFont,
                    .foregroundColor: baseUITextColor,
                    .paragraphStyle: paragraphStyle,
                ]
            )
            let paragraphs = item.children.compactMap { $0 as? Paragraph }.map {
                nsInlineAttributed(inlineAttributed(content(of: $0)), baseFont: baseFont, textColor: baseUITextColor)
            }
            line.append(joinNSAttributed(paragraphs, separator: nsParagraphBreak))
            return line
        }
        return joinNSAttributed(items, separator: NSAttributedString(string: "\n", attributes: [.font: baseFont, .foregroundColor: baseUITextColor]))
    }

    private func nsInlineAttributed(_ styled: AttributedString, baseFont: UIFont, textColor: UIColor) -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 3
        let result = NSMutableAttributedString()
        let plain = String(styled.characters)

        let citationGroups = footer?.citationGroups(in: styled) ?? []
        if citationGroups.isEmpty {
            appendRuns(of: styled, into: result, baseFont: baseFont, textColor: textColor, paragraphStyle: paragraphStyle)
            return result
        }

        var cursor = plain.startIndex
        for group in citationGroups {
            if cursor < group.range.lowerBound,
               let startIdx = AttributedString.Index(cursor, within: styled),
               let endIdx = AttributedString.Index(group.range.lowerBound, within: styled) {
                appendRuns(of: AttributedString(styled[startIdx..<endIdx]), into: result, baseFont: baseFont, textColor: textColor, paragraphStyle: paragraphStyle)
            }
            if group.range.lowerBound > plain.startIndex, !plain[plain.index(before: group.range.lowerBound)].isWhitespace {
                result.append(NSAttributedString(string: "\u{00A0}", attributes: [
                    .font: baseFont,
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraphStyle,
                ]))
            }
            let badge = WebSourceBadgeAttachment(label: group.label, url: group.url, font: baseFont)
            let badgeText = NSMutableAttributedString(attachment: badge)
            badgeText.addAttributes([
                .paragraphStyle: paragraphStyle,
            ], range: NSRange(location: 0, length: badgeText.length))
            result.append(badgeText)
            cursor = group.range.upperBound
        }
        if cursor < plain.endIndex,
           let startIdx = AttributedString.Index(cursor, within: styled) {
            appendRuns(of: AttributedString(styled[startIdx...]), into: result, baseFont: baseFont, textColor: textColor, paragraphStyle: paragraphStyle)
        }
        return result
    }

    private func appendRuns(
        of attributed: AttributedString,
        into target: NSMutableAttributedString,
        baseFont: UIFont,
        textColor: UIColor,
        paragraphStyle: NSParagraphStyle
    ) {
        for run in attributed.runs {
            let chunk = String(attributed[run.range].characters)
            guard !chunk.isEmpty else { continue }
            let intent = run.inlinePresentationIntent ?? []
            var font = resolvedFont(base: baseFont, intent: intent)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor,
                .paragraphStyle: paragraphStyle,
            ]
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if intent.contains(.code) {
                font = UIFont.monospacedSystemFont(ofSize: baseFont.pointSize * 0.92, weight: .regular)
                attributes[.font] = font
            }
            if let url = run.link {
                attributes[.link] = url
                if ChatLinks.isWebLink(url) {
                    attributes[.foregroundColor] = UIColor(ChatTheme.sidebarAccent)
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            target.append(NSAttributedString(string: chunk, attributes: attributes))
        }
    }

    private func resolvedFont(base: UIFont, intent: InlinePresentationIntent) -> UIFont {
        var traits: UIFontDescriptor.SymbolicTraits = base.fontDescriptor.symbolicTraits
        if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
        if intent.contains(.emphasized) { traits.insert(.traitItalic) }
        guard traits != base.fontDescriptor.symbolicTraits,
              let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else {
            return base
        }
        return UIFont(descriptor: descriptor, size: base.pointSize)
    }

    private func nested(_ block: any Markup, inBlockQuote: Bool = false) -> MarkdownBlocks {
        MarkdownBlocks(
            blocks: Array(block.children),
            sourceLines: sourceLines,
            streaming: streaming,
            footer: footer,
            inBlockQuote: inBlockQuote,
            requestBuy: requestBuy,
            purchaseApprovalModel: purchaseApprovalModel,
            onPurchaseApproved: onPurchaseApproved,
            onSignetConnected: onSignetConnected,
            openLink: openLink,
            actionCardResolutions: actionCardResolutions,
            onActionCardSubmit: onActionCardSubmit,
            onOpenBrowser: onOpenBrowser,
            onOpenJobs: onOpenJobs,
            demoMediaLoader: demoMediaLoader,
            onCiteSelection: onCiteSelection,
            highlightedCitation: highlightedCitation,
            onOpenResolvedURL: onOpenResolvedURL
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
                        tableCell(cell, alignment: alignment(of: table, column: column), isHeader: true)
                            .background(ChatTheme.surface)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                ForEach(Array(table.body.children.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.children.enumerated()), id: \.offset) { column, cell in
                            tableCell(cell, alignment: alignment(of: table, column: column), isHeader: false)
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

    private func tableCell(_ cell: any Markup, alignment: (frame: Alignment, text: TextAlignment, ns: NSTextAlignment), isHeader: Bool) -> some View {
        renderInlineText(content(of: cell), role: isHeader ? .tableHeader : .tableCell, alignment: alignment.ns)
            .multilineTextAlignment(alignment.text)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minWidth: minimumColumnWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: alignment.frame)
    }

    private func alignment(of table: Markdown.Table, column: Int) -> (Alignment, TextAlignment, NSTextAlignment) {
        guard table.columnAlignments.indices.contains(column) else { return (.leading, .leading, .natural) }
        switch table.columnAlignments[column] {
        case .center: return (.center, .center, .center)
        case .right: return (.trailing, .trailing, .right)
        default: return (.leading, .leading, .natural)
        }
    }

    private func content(of markup: any Markup) -> String {
        Paragraph(markup.children.compactMap { $0 as? any InlineMarkup })
            .format().trimmingCharacters(in: .newlines)
    }

    private func inlineAttributed(_ value: String) -> AttributedString {
        MarkdownParseCache.inlineAttributed(for: value)
    }
}

@MainActor
private enum MarkdownParseCache {
    private final class BlocksBox {
        let blocks: [any Markup]
        init(_ blocks: [any Markup]) { self.blocks = blocks }
    }

    private final class AttributedBox {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let documentCache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 96
        return cache
    }()

    private static let inlineCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 512
        return cache
    }()

    static func blocks(for source: String) -> [any Markup] {
        let key = source as NSString
        if let cached = documentCache.object(forKey: key) {
            return cached.blocks
        }
        let parsed = Array(Document(parsing: source).children)
        documentCache.setObject(BlocksBox(parsed), forKey: key)
        return parsed
    }

    static func inlineAttributed(for value: String) -> AttributedString {
        let key = value as NSString
        if let cached = inlineCache.object(forKey: key) {
            return cached.value
        }
        let rich = (try? AttributedString(
            markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(value)
        let styled = ChatLinks.styled(rich)
        inlineCache.setObject(AttributedBox(styled), forKey: key)
        return styled
    }
}

enum ChatLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    @MainActor static let openURL = OpenURLAction { url in isWebLink(url) ? .systemAction : .discarded }

    static func mightContainWebLink(_ plain: String) -> Bool {
        let bytes = Array(plain.utf8)
        let count = bytes.count
        guard count >= 4 else { return false }
        var i = 0
        while i < count {
            let b = bytes[i]
            if b == 58 /* : */, i + 2 < count, bytes[i + 1] == 47 /* / */, bytes[i + 2] == 47 /* / */ {
                return true
            }
            if b == 46 /* . */, i > 0, i + 1 < count {
                let prev = bytes[i - 1]
                let next = bytes[i + 1]
                let prevAlnum = (prev >= 48 && prev <= 57) || (prev >= 65 && prev <= 90) || (prev >= 97 && prev <= 122)
                let nextAlpha = (next >= 65 && next <= 90) || (next >= 97 && next <= 122)
                if prevAlnum && nextAlpha {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    @MainActor static func styled(_ text: AttributedString) -> AttributedString {
        var result = text
        let plain = String(text.characters)
        if mightContainWebLink(plain) {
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
        }
        var webLinks: [Range<AttributedString.Index>] = []
        for run in result.runs {
            if let link = run.link, isWebLink(link) {
                webLinks.append(run.range)
            }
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
