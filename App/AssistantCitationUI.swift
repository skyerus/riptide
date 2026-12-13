import RiptideCore
import SwiftUI
import UIKit

enum CitationTheme {
    /// The same violet accent works in inline text attachments and SwiftUI.
    static let accent = Color(red: 138 / 255, green: 112 / 255, blue: 221 / 255)
    static let foreground = Color(uiColor: foregroundUI)
    static let accentUI = UIColor(red: 138 / 255, green: 112 / 255, blue: 221 / 255, alpha: 1)
    static let foregroundUI = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 192 / 255, green: 176 / 255, blue: 249 / 255, alpha: 1)
            : UIColor(red: 72 / 255, green: 40 / 255, blue: 136 / 255, alpha: 1)
    }
    static let pillFillUI = UIColor(red: 138 / 255, green: 112 / 255, blue: 221 / 255, alpha: 0.17)
    static let pillBorderUI = UIColor(red: 138 / 255, green: 112 / 255, blue: 221 / 255, alpha: 0.36)
    static let highlightUI = UIColor(red: 138 / 255, green: 112 / 255, blue: 221 / 255, alpha: 0.28)
}

/// Inline NSTextAttachment rendering a T3 Code-style citation pill inside `UITextView`
/// (shared between `ComposerEditor` drafts and sent message bubbles).
final class CitationTextAttachment: NSTextAttachment {
    let citation: AssistantCitation
    let source: String

    init(citation: AssistantCitation, source: String? = nil, font: UIFont, maxWidth: CGFloat) {
        self.citation = citation
        self.source = source ?? citation.serializedMarkdown
        super.init(data: nil, ofType: nil)

        let rendered = Self.renderChipImage(label: citation.label, font: font, maxWidth: maxWidth)
        self.image = rendered.image
        let baselineOffset = round((font.capHeight - rendered.size.height) / 2)
        self.bounds = CGRect(x: 0, y: baselineOffset, width: rendered.size.width, height: rendered.size.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func renderChipImage(label: String, font: UIFont, maxWidth: CGFloat) -> (image: UIImage, size: CGSize) {
        let chipFontSize = max(12, round(font.pointSize * 0.86))
        let chipFont = UIFont.systemFont(ofSize: chipFontSize, weight: .medium)
        let horizontalPadding: CGFloat = 7
        let verticalPadding: CGFloat = 2.5
        let iconGap: CGFloat = 4.5
        let clampedMaxWidth = max(96, min(maxWidth, 236))

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: chipFontSize * 0.88, weight: .semibold)
        let icon = UIImage(systemName: "quote.bubble.fill", withConfiguration: symbolConfig)?
            .withTintColor(CitationTheme.foregroundUI, renderingMode: .alwaysOriginal)
        let iconSize = icon?.size ?? CGSize(width: chipFontSize, height: chipFontSize)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: chipFont,
            .foregroundColor: CitationTheme.foregroundUI,
            .paragraphStyle: paragraph,
        ]
        let availableTextWidth = max(36, clampedMaxWidth - horizontalPadding * 2 - iconSize.width - iconGap)
        let measuredText = (label as NSString).boundingRect(
            with: CGSize(width: availableTextWidth, height: chipFont.lineHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: textAttributes,
            context: nil
        )
        let textWidth = min(availableTextWidth, ceil(measuredText.width))
        let pillWidth = ceil(horizontalPadding * 2 + iconSize.width + iconGap + textWidth)
        let pillHeight = ceil(max(iconSize.height, chipFont.lineHeight) + verticalPadding * 2)
        let size = CGSize(width: pillWidth, height: pillHeight)

        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let insetRect = rect.insetBy(dx: 0.5, dy: 0.5)
            let path = UIBezierPath(roundedRect: insetRect, cornerRadius: 7)
            CitationTheme.pillFillUI.setFill()
            path.fill()
            CitationTheme.pillBorderUI.setStroke()
            path.lineWidth = 0.75
            path.stroke()

            if let icon {
                let iconOrigin = CGPoint(
                    x: horizontalPadding,
                    y: round((size.height - iconSize.height) / 2)
                )
                icon.draw(in: CGRect(origin: iconOrigin, size: iconSize))
            }

            let textRect = CGRect(
                x: horizontalPadding + iconSize.width + iconGap,
                y: round((size.height - chipFont.lineHeight) / 2),
                width: textWidth,
                height: ceil(chipFont.lineHeight)
            )
            (label as NSString).draw(
                with: textRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
                attributes: textAttributes,
                context: nil
            )
        }
        return (image, size)
    }
}

/// Inline NSTextAttachment rendering a web source citation badge (`[1]`, `2, 3`) inside `UITextView`.
final class WebSourceBadgeAttachment: NSTextAttachment {
    let url: URL
    let label: String

    init(label: String, url: URL, font: UIFont) {
        self.label = label
        self.url = url
        super.init(data: nil, ofType: nil)

        let rendered = Self.renderBadgeImage(label: label, font: font)
        self.image = rendered.image
        let baselineOffset = round((font.capHeight - rendered.size.height) / 2)
        self.bounds = CGRect(x: 0, y: baselineOffset, width: rendered.size.width, height: rendered.size.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func renderBadgeImage(label: String, font: UIFont) -> (image: UIImage, size: CGSize) {
        let badgeFont = UIFont.preferredFont(forTextStyle: .caption1)
        let mediumFont = UIFont.systemFont(ofSize: badgeFont.pointSize, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: mediumFont,
            .foregroundColor: UIColor.label,
        ]
        let textSize = (label as NSString).size(withAttributes: attributes)
        let horizontalPadding: CGFloat = 6
        let verticalPadding: CGFloat = 1.5
        let size = CGSize(
            width: ceil(textSize.width + horizontalPadding * 2),
            height: ceil(mediumFont.lineHeight + verticalPadding * 2)
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { _ in
            let path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            UIColor.secondaryLabel.withAlphaComponent(0.22).setFill()
            path.fill()
            let textRect = CGRect(
                x: horizontalPadding,
                y: round((size.height - mediumFont.lineHeight) / 2),
                width: ceil(textSize.width),
                height: ceil(mediumFont.lineHeight)
            )
            (label as NSString).draw(in: textRect, withAttributes: attributes)
        }
        return (image, size)
    }
}

enum CitationAttributedTextBuilder {
    static func draftAttributedString(
        from rawText: String,
        font: UIFont,
        textColor: UIColor,
        maxChipWidth: CGFloat
    ) -> NSAttributedString {
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
        ]
        let matches = AssistantCitation.collect(in: rawText)
        guard !matches.isEmpty else {
            return NSAttributedString(string: rawText, attributes: baseAttributes)
        }
        let result = NSMutableAttributedString()
        var cursor = rawText.startIndex
        for match in matches {
            if cursor < match.range.lowerBound {
                result.append(NSAttributedString(string: String(rawText[cursor..<match.range.lowerBound]), attributes: baseAttributes))
            }
            let attachment = CitationTextAttachment(
                citation: match.citation,
                source: match.source,
                font: font,
                maxWidth: maxChipWidth
            )
            let chipString = NSMutableAttributedString(attachment: attachment)
            chipString.addAttributes(baseAttributes, range: NSRange(location: 0, length: chipString.length))
            result.append(chipString)
            cursor = match.range.upperBound
        }
        if cursor < rawText.endIndex {
            result.append(NSAttributedString(string: String(rawText[cursor...]), attributes: baseAttributes))
        }
        return result
    }

    static func serializeDraft(from attributedText: NSAttributedString, in range: NSRange? = nil) -> String {
        let targetRange = range ?? NSRange(location: 0, length: attributedText.length)
        guard targetRange.location >= 0, targetRange.location + targetRange.length <= attributedText.length else {
            return attributedText.string
        }
        var output = ""
        let fullString = attributedText.string as NSString
        attributedText.enumerateAttributes(in: targetRange, options: []) { attributes, runRange, _ in
            if let attachment = attributes[.attachment] as? CitationTextAttachment {
                output += attachment.source
            } else {
                output += fullString.substring(with: runRange)
            }
        }
        return output
    }

    /// Maps a UTF-16 offset in the raw draft string (with `[Assistant quote](t3-citation://...)`)
    /// to the corresponding UTF-16 offset in the visual `UITextView` (where each citation is 1 char `\u{FFFC}`).
    static func visualOffset(forRawUTF16Offset rawOffset: Int, in rawText: String) -> Int {
        let matches = AssistantCitation.collect(in: rawText)
        guard !matches.isEmpty else { return rawOffset }
        var delta = 0
        for match in matches {
            let start = match.utf16Range.location
            let end = start + match.utf16Range.length
            if rawOffset <= start {
                break
            } else if rawOffset >= end {
                delta += match.utf16Range.length - 1
            } else {
                // Inside a citation token — snap right after the chip.
                return start - delta + 1
            }
        }
        return max(0, rawOffset - delta)
    }

    static func rawUTF16Range(
        forAttachmentAt visualIndex: Int,
        in attributedText: NSAttributedString
    ) -> (source: String, citation: AssistantCitation, rawUTF16Range: NSRange)? {
        guard visualIndex >= 0, visualIndex < attributedText.length,
              let attachment = attributedText.attribute(.attachment, at: visualIndex, effectiveRange: nil) as? CitationTextAttachment else {
            return nil
        }
        let prefixRaw = serializeDraft(from: attributedText, in: NSRange(location: 0, length: visualIndex))
        let start = (prefixRaw as NSString).length
        let length = (attachment.source as NSString).length
        return (attachment.source, attachment.citation, NSRange(location: start, length: length))
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func sentMessageAttributedString(
        from parsed: ParsedCitationMessage,
        font: UIFont,
        textColor: UIColor,
        linkColor: UIColor,
        maxChipWidth: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]
        let detector = linkDetector
        let result = NSMutableAttributedString()

        for segment in parsed.segments {
            switch segment {
            case .text(let value):
                let chunk = NSMutableAttributedString(string: value, attributes: baseAttributes)
                if ChatLinks.mightContainWebLink(value) {
                    let nsValue = value as NSString
                    for match in detector?.matches(in: value, range: NSRange(location: 0, length: nsValue.length)) ?? [] {
                        guard let url = match.url, ChatLinks.isWebLink(url) else { continue }
                        chunk.addAttributes([
                            .link: url,
                            .foregroundColor: linkColor,
                            .underlineStyle: NSUnderlineStyle.single.rawValue,
                        ], range: match.range)
                    }
                }
                result.append(chunk)
            case .citation(let citation):
                let attachment = CitationTextAttachment(
                    citation: citation,
                    font: font,
                    maxWidth: maxChipWidth
                )
                let chip = NSMutableAttributedString(attachment: attachment)
                chip.addAttributes(baseAttributes, range: NSRange(location: 0, length: chip.length))
                result.append(chip)
            }
        }
        return result
    }
}

/// Interactive citation inspector & comment editor sheet matching T3 Code's `AssistantCitationSheet`.
struct AssistantCitationSheet: View {
    let citation: AssistantCitation
    var onCommentChange: ((String) -> Void)? = nil
    var canChangeComment: ((String) -> Bool)? = nil
    var onOpenSource: ((AssistantCitation) -> Void)? = nil
    var onRemove: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var comment: String
    @State private var copied = false

    private static let contextChars = 80

    init(
        citation: AssistantCitation,
        onCommentChange: ((String) -> Void)? = nil,
        canChangeComment: ((String) -> Bool)? = nil,
        onOpenSource: ((AssistantCitation) -> Void)? = nil,
        onRemove: (() -> Void)? = nil
    ) {
        self.citation = citation
        self.onCommentChange = onCommentChange
        self.canChangeComment = canChangeComment
        self.onOpenSource = onOpenSource
        self.onRemove = onRemove
        _comment = State(initialValue: citation.comment ?? "")
    }

    private var trimmedComment: String {
        comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var commentChanged: Bool {
        trimmedComment != (citation.comment ?? "")
    }

    private var commentTooLong: Bool {
        commentChanged && (canChangeComment?(comment) == false)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    quoteCard

                    if onCommentChange != nil {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Comment")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .padding(.horizontal, 4)

                            VStack(alignment: .leading, spacing: 8) {
                                TextField("Add an optional comment…", text: $comment, axis: .vertical)
                                    .lineLimit(3...8)
                                    .font(.body)
                                    .foregroundStyle(ChatTheme.ink)
                                    .tint(CitationTheme.foreground)
                                    .onChange(of: comment) { _, newValue in
                                        if newValue.utf16.count > AssistantCitation.maxCommentLength {
                                            comment = String(newValue.prefix(AssistantCitation.maxCommentLength))
                                        }
                                    }
                                    .accessibilityLabel("Comment on quote")
                                    .accessibilityIdentifier("citation-comment-input")

                                if commentTooLong {
                                    Text("This comment makes the message too long to send. Shorten it to save and close.")
                                        .font(.footnote)
                                        .foregroundStyle(ChatTheme.warning)
                                }
                            }
                            .padding(14)
                            .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                    .allowsHitTesting(false)
                            }
                        }
                    } else if let existing = citation.comment, !existing.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Comment")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .padding(.horizontal, 4)

                            Text(existing)
                                .font(.body)
                                .foregroundStyle(ChatTheme.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                                .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                }
                                .accessibilityIdentifier("citation-comment-display")
                        }
                    }

                    actionsCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(ChatTheme.background.ignoresSafeArea())
            .navigationTitle("Quote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { saveAndDismiss() }
                        .disabled(commentTooLong)
                        .accessibilityIdentifier("citation-sheet-done")
                }
            }
        }
        .interactiveDismissDisabled(commentTooLong)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(ChatTheme.background)
        .onDisappear {
            if !commentTooLong, commentChanged {
                onCommentChange?(comment)
            }
        }
        .accessibilityIdentifier("assistant-citation-sheet")
    }

    private var quoteCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Capsule()
                .fill(CitationTheme.accent)
                .frame(width: 4)
            quoteContextText
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("citation-quote-text")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private var quoteContextText: Text {
        let before = Self.contextBefore(citation.prefix)
        let after = Self.contextAfter(citation.suffix)
        var result = AttributedString()
        if !before.isEmpty {
            var prefixAttr = AttributedString(before)
            prefixAttr.foregroundColor = ChatTheme.muted
            result.append(prefixAttr)
        }
        var quoteAttr = AttributedString(citation.text)
        quoteAttr.foregroundColor = ChatTheme.ink
        quoteAttr.font = .body.weight(.medium)
        result.append(quoteAttr)
        if !after.isEmpty {
            var suffixAttr = AttributedString(after)
            suffixAttr.foregroundColor = ChatTheme.muted
            result.append(suffixAttr)
        }
        return Text(result)
    }

    private var actionsCard: some View {
        VStack(spacing: 0) {
            if let onOpenSource {
                actionRow(
                    title: "Go to message",
                    systemImage: "arrow.up.right",
                    identifier: "citation-go-to-message"
                ) {
                    guard !commentTooLong else { return }
                    let updated = commentChanged ? citation.withComment(comment) : citation
                    if commentChanged { onCommentChange?(comment) }
                    dismiss()
                    onOpenSource(updated)
                }
                Divider().overlay(ChatTheme.sidebarDivider).padding(.leading, 46)
            }

            actionRow(
                title: copied ? "Copied quote" : "Copy quote",
                systemImage: copied ? "checkmark" : "doc.on.doc",
                identifier: "citation-copy-quote"
            ) {
                UIPasteboard.general.string = citation.text
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copied = false
                }
            }

            if let onRemove {
                Divider().overlay(ChatTheme.sidebarDivider).padding(.leading, 46)
                actionRow(
                    title: "Remove from draft",
                    systemImage: "trash",
                    destructive: true,
                    identifier: "citation-remove-from-draft"
                ) {
                    onRemove()
                    dismiss()
                }
            }
        }
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func actionRow(
        title: String,
        systemImage: String,
        destructive: Bool = false,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(destructive ? ChatTheme.warning : ChatTheme.muted)
                    .frame(width: 22)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body)
                    .foregroundStyle(destructive ? ChatTheme.warning : ChatTheme.ink)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func saveAndDismiss() {
        guard !commentTooLong else { return }
        if commentChanged {
            onCommentChange?(comment)
        }
        dismiss()
    }

    private static func contextBefore(_ prefix: String) -> String {
        let flat = AssistantCitation.normalizeWhitespace(prefix)
        if flat.count <= contextChars {
            return String(flat.drop(while: \.isWhitespace))
        }
        let cut = String(flat.suffix(contextChars))
        if let space = cut.firstIndex(of: " ") {
            return "…\(cut[cut.index(after: space)...])"
        }
        return "…\(cut)"
    }

    private static func contextAfter(_ suffix: String) -> String {
        let flat = AssistantCitation.normalizeWhitespace(suffix)
        if flat.count <= contextChars {
            return flat.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        }
        let cut = String(flat.prefix(contextChars))
        if let space = cut.lastIndex(of: " ") {
            return "\(cut[..<space])…"
        }
        return "\(cut)…"
    }
}

/// Renders a sent user message containing inline T3-style citation chips + optional prose,
/// opening `AssistantCitationSheet` on tap and supporting copy/jump actions.
struct CitationMessageBodyView: View {
    let parsed: ParsedCitationMessage
    var onOpenCitationSource: ((AssistantCitation) -> Void)? = nil

    @State private var selectedCitation: AssistantCitation?
    @Environment(\.openURL) private var openURL

    var body: some View {
        CitationDisplayTextView(
            parsed: parsed,
            onTapCitation: { selectedCitation = $0 },
            onOpenURL: { openURL($0) }
        )
        .sheet(item: $selectedCitation) { citation in
            AssistantCitationSheet(
                citation: citation,
                onOpenSource: onOpenCitationSource
            )
        }
    }
}

private struct CitationDisplayTextView: UIViewRepresentable {
    let parsed: ParsedCitationMessage
    let onTapCitation: (AssistantCitation) -> Void
    let onOpenURL: (URL) -> Void

    func makeUIView(context: Context) -> DisplayTextView {
        let view = DisplayTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.linkTextAttributes = [
            .foregroundColor: UIColor(ChatTheme.sidebarAccent),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: DisplayTextView, context: Context) {
        context.coordinator.parent = self
        let font = UIFont.preferredFont(forTextStyle: .body)
        let maxChipWidth = max(140, (view.bounds.width > 0 ? view.bounds.width : 260) - 8)
        let signature = DisplaySignature(parsed: parsed, pointSize: font.pointSize, maxWidthBucket: Int(maxChipWidth / 16))
        if view.signature != signature {
            view.signature = signature
            view.attributedText = CitationAttributedTextBuilder.sentMessageAttributedString(
                from: parsed,
                font: font,
                textColor: UIColor(ChatTheme.ink),
                linkColor: UIColor(ChatTheme.sidebarAccent),
                maxChipWidth: maxChipWidth
            )
            view.onTapCitation = onTapCitation
            view.rebuildAccessibilityElements()
            view.invalidateIntrinsicContentSize()
        } else {
            view.onTapCitation = onTapCitation
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DisplayTextView, context: Context) -> CGSize? {
        let maxWidth = proposal.width ?? uiView.bounds.width
        guard maxWidth > 0, maxWidth.isFinite else { return nil }
        let measured = uiView.sizeThatFits(CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: min(maxWidth, ceil(measured.width)), height: ceil(measured.height))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    struct DisplaySignature: Equatable {
        let parsed: ParsedCitationMessage
        let pointSize: CGFloat
        let maxWidthBucket: Int
    }

    final class DisplayTextView: UITextView {
        var signature: DisplaySignature?
        var onTapCitation: ((AssistantCitation) -> Void)?
        private var cachedElements: [Any]?
        private var lastAccessibilitySize: CGSize = .zero
        private var lastAccessibilitySignature: DisplaySignature?

        override var accessibilityElements: [Any]? {
            get { cachedElements }
            set { cachedElements = newValue }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != lastAccessibilitySize || signature != lastAccessibilitySignature {
                lastAccessibilitySize = bounds.size
                lastAccessibilitySignature = signature
                rebuildAccessibilityElements()
            }
        }

        func rebuildAccessibilityElements() {
            guard let attributed = attributedText, attributed.length > 0 else {
                cachedElements = nil
                return
            }
            var elements: [UIAccessibilityElement] = []
            let plainParts = NSMutableString()
            let fullString = attributed.string as NSString
            attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length), options: []) { attrs, range, _ in
                if let attachment = attrs[.attachment] as? CitationTextAttachment {
                    let chip = CitationAccessibilityElement(accessibilityContainer: self)
                    chip.isAccessibilityElement = true
                    chip.accessibilityTraits = .button
                    chip.accessibilityIdentifier = "assistant-citation-chip"
                    chip.accessibilityLabel = "Assistant quote: \(attachment.citation.label)"
                    chip.accessibilityFrameInContainerSpace = rectForCharacterRange(range)
                    chip.onActivate = { [weak self] in
                        self?.onTapCitation?(attachment.citation)
                        return true
                    }
                    elements.append(chip)
                } else {
                    plainParts.append(fullString.substring(with: range))
                }
            }
            let prose = (plainParts as String).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prose.isEmpty {
                let textElement = UIAccessibilityElement(accessibilityContainer: self)
                textElement.isAccessibilityElement = true
                textElement.accessibilityTraits = .staticText
                textElement.accessibilityLabel = prose
                textElement.accessibilityFrameInContainerSpace = bounds
                elements.insert(textElement, at: 0)
            }
            cachedElements = elements.isEmpty ? nil : elements
        }

        func rectForCharacterRange(_ range: NSRange) -> CGRect {
            guard let start = position(from: beginningOfDocument, offset: range.location),
                  let end = position(from: start, offset: range.length),
                  let textRange = textRange(from: start, to: end) else {
                return bounds
            }
            let rect = firstRect(for: textRange)
            return rect.isNull || rect.isEmpty ? bounds : rect
        }

        func citationAttachment(at point: CGPoint) -> CitationTextAttachment? {
            guard let position = closestPosition(to: point) else { return nil }
            let offset = self.offset(from: beginningOfDocument, to: position)
            for candidate in [offset, offset - 1] where candidate >= 0 && candidate < attributedText.length {
                guard let attachment = attributedText.attribute(.attachment, at: candidate, effectiveRange: nil) as? CitationTextAttachment else {
                    continue
                }
                let rect = rectForCharacterRange(NSRange(location: candidate, length: 1)).insetBy(dx: -4, dy: -4)
                if rect.contains(point) {
                    return attachment
                }
            }
            return nil
        }

        override func copy(_ sender: Any?) {
            let range = selectedRange
            guard range.length > 0 else { return super.copy(sender) }
            let serialized = CitationAttributedTextBuilder.serializeDraft(from: attributedText, in: range)
            UIPasteboard.general.string = serialized
        }
    }

    private final class CitationAccessibilityElement: UIAccessibilityElement {
        var onActivate: (() -> Bool)?

        override func accessibilityActivate() -> Bool {
            onActivate?() ?? false
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: CitationDisplayTextView

        init(parent: CitationDisplayTextView) {
            self.parent = parent
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView = recognizer.view as? DisplayTextView else { return }
            let point = recognizer.location(in: textView)
            if let attachment = textView.citationAttachment(at: point) {
                parent.onTapCitation(attachment.citation)
            }
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content {
                return UIAction { _ in
                    self.parent.onOpenURL(url)
                }
            }
            if case .textAttachment(let attachment) = textItem.content,
               let citationAttachment = attachment as? CitationTextAttachment {
                return UIAction { _ in
                    self.parent.onTapCitation(citationAttachment.citation)
                }
            }
            return defaultAction
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            if case .textAttachment(let attachment) = textItem.content,
               let citationAttachment = attachment as? CitationTextAttachment {
                let openAction = UIAction(title: "Open quote", image: UIImage(systemName: "quote.bubble")) { _ in
                    self.parent.onTapCitation(citationAttachment.citation)
                }
                let copyAction = UIAction(title: "Copy quote", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = citationAttachment.citation.text
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
                return UITextItem.MenuConfiguration(menu: UIMenu(title: "Assistant quote", children: [openAction, copyAction]))
            }
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }
    }
}

/// Read-only selectable `UITextView` for assistant markdown blocks with:
/// - Native iOS text selection + custom "Cite" (`quote.bubble`) action in the iOS edit menu
/// - Temporary purple highlight when jumping back to a cited passage
/// - Web link + `riptide-citation://` web source pill tapping
struct SelectableMarkdownTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    let signature: String
    let highlightCitation: AssistantCitation?
    let textAlignment: NSTextAlignment
    let onCite: ((_ selectedText: String, _ selectedUTF16Range: NSRange, _ fullRenderedText: String) -> Void)?
    let onOpenURL: (URL) -> Void

    func makeUIView(context: Context) -> SelectableTextView {
        let view = SelectableTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.tintColor = CitationTheme.accentUI
        view.linkTextAttributes = [
            .foregroundColor: UIColor(ChatTheme.sidebarAccent),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: SelectableTextView, context: Context) {
        context.coordinator.parent = self
        let highlightID = highlightCitation?.id
        let nextKey = RenderKey(signature: signature, highlightID: highlightID, alignment: textAlignment.rawValue)
        guard view.renderedKey != nextKey else { return }
        view.renderedKey = nextKey

        let needsAlignment = textAlignment != .natural && textAlignment != .left
        let highlightRange = highlightCitation.flatMap {
            AssistantCitation.findRawUTF16Range(in: attributedText.string, selector: $0.selector)
        }
        if !needsAlignment && highlightRange == nil {
            view.attributedText = attributedText
        } else {
            let mutable = NSMutableAttributedString(attributedString: attributedText)
            if needsAlignment {
                mutable.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: mutable.length), options: []) { value, range, _ in
                    let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                    style.alignment = textAlignment
                    mutable.addAttribute(.paragraphStyle, value: style, range: range)
                }
            }
            if let highlightRange {
                mutable.addAttribute(.backgroundColor, value: CitationTheme.highlightUI, range: highlightRange)
            }
            view.attributedText = mutable
        }
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelectableTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0, width.isFinite else { return nil }
        let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(measured.height))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    struct RenderKey: Equatable {
        let signature: String
        let highlightID: String?
        let alignment: Int
    }

    final class SelectableTextView: UITextView {
        var renderedKey: RenderKey?
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SelectableMarkdownTextView

        init(parent: SelectableMarkdownTextView) {
            self.parent = parent
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0, let onCite = parent.onCite else { return nil }
            let fullText = textView.attributedText.string
            let nsText = fullText as NSString
            guard range.location >= 0, range.location + range.length <= nsText.length else { return nil }
            let selected = nsText.substring(with: range)
            guard !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

            let citeAction = UIAction(
                title: "Cite",
                image: UIImage(systemName: "quote.bubble")
            ) { [weak textView] _ in
                onCite(selected, range, fullText)
                textView?.selectedRange = NSRange(location: 0, length: 0)
            }
            return UIMenu(children: [citeAction] + suggestedActions)
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content {
                return UIAction { _ in
                    self.parent.onOpenURL(url)
                }
            }
            if case .textAttachment(let attachment) = textItem.content,
               let badge = attachment as? WebSourceBadgeAttachment {
                return UIAction { _ in
                    self.parent.onOpenURL(badge.url)
                }
            }
            return defaultAction
        }
    }
}
