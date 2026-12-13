import RiptideCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ComposerSelectedCitation: Identifiable, Equatable {
    let id = UUID()
    let citation: AssistantCitation
    let source: String
    let rawUTF16Range: NSRange
}

struct ComposerEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let prompt: String
    let identifier: String
    let enabled: Bool
    var onTapCitation: ((ComposerSelectedCitation) -> Void)? = nil
    let pasteAttachments: ([NSItemProvider]) -> Void

    func makeUIView(context: Context) -> PasteTextView {
        let view = PasteTextView()
        view.backgroundColor = .clear
        view.textColor = UIColor(ChatTheme.ink)
        view.tintColor = UIColor(ChatTheme.ink)
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityIdentifier = identifier
        view.accessibilityLabel = prompt
        view.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: PasteTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.editor = self
        view.pasteAttachments = pasteAttachments
        view.accessibilityLabel = prompt
        view.onActivateCitation = onTapCitation
        view.tintColor = UIColor(ChatTheme.sidebarAccent)
        if view.textColor != UIColor(ChatTheme.ink), view.markedTextRange == nil {
            view.textColor = UIColor(ChatTheme.ink)
        }

        let font = UIFont.preferredFont(forTextStyle: .body)
        let widthBucket = Int(max(160, view.bounds.width) / 24)
        let hasCitations = AssistantCitation.containsCitation(text)
        let needsChipRefresh = hasCitations &&
            (view.lastChipWidthBucket != widthBucket || view.lastFontSize != font.pointSize ||
             view.lastLightAppearance != ChatTheme.light.isLight)

        if coordinator.lastSyncedText == text && !needsChipRefresh {
            // Fast path: binding matches the UITextView contents without re-serializing attributes.
        } else if view.markedTextRange == nil {
            let currentSerialized = CitationAttributedTextBuilder.serializeDraft(from: view.attributedText)
            if currentSerialized != text || needsChipRefresh {
                let previousVisualOffset = view.selectedRange.location
                let previousSerialized = currentSerialized
                let maxChipWidth = max(140, (view.bounds.width > 0 ? view.bounds.width : 280) - 12)
                let rendered = CitationAttributedTextBuilder.draftAttributedString(
                    from: text,
                    font: font,
                    textColor: UIColor(ChatTheme.ink),
                    maxChipWidth: maxChipWidth
                )
                coordinator.isSyncingFromBinding = true
                view.attributedText = rendered
                view.lastChipWidthBucket = widthBucket
                view.lastFontSize = font.pointSize
                view.lastLightAppearance = ChatTheme.light.isLight
                view.restoreBaseTypingAttributes(font: font)

                if text.count > previousSerialized.count, text.hasPrefix(previousSerialized) {
                    let end = view.attributedText.length
                    view.selectedRange = NSRange(location: end, length: 0)
                } else {
                    let clamped = min(previousVisualOffset, view.attributedText.length)
                    view.selectedRange = NSRange(location: clamped, length: 0)
                }
                coordinator.isSyncingFromBinding = false
                coordinator.lastSyncedText = text
                if hasCitations || coordinator.hadCitations {
                    coordinator.hadCitations = hasCitations
                    view.refreshCitationAccessibilityActions()
                }
                view.invalidateIntrinsicContentSize()
            } else {
                coordinator.lastSyncedText = text
            }
        }

        view.isEditable = enabled
        guard view.isFirstResponder != (enabled && focused) else { return }
        Task { @MainActor [weak view, weak coordinator] in
            guard let view, view.window != nil, let editor = coordinator?.editor else { return }
            if editor.enabled && editor.focused {
                if !view.isFirstResponder { view.becomeFirstResponder() }
            } else if view.isFirstResponder {
                view.resignFirstResponder()
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, let lineHeight = uiView.font?.lineHeight else { return nil }
        let measured = uiView.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: width, height: min(ceil(lineHeight * 6), max(ceil(lineHeight), measured.height)))
    }

    func makeCoordinator() -> Coordinator { Coordinator(editor: self) }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var editor: ComposerEditor
        var isSyncingFromBinding = false
        var lastSyncedText: String?
        var hadCitations = false
        var lastMeasuredHeight: CGFloat = 0

        init(editor: ComposerEditor) { self.editor = editor }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView = recognizer.view as? PasteTextView,
                  let onTapCitation = editor.onTapCitation else { return }
            let point = recognizer.location(in: textView)
            if let hit = textView.citationHit(at: point) {
                onTapCitation(hit)
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isSyncingFromBinding else { return }
            let pasteView = textView as? PasteTextView
            let serialized: String
            if hadCitations || textView.attributedText.string.contains("\u{FFFC}") {
                serialized = CitationAttributedTextBuilder.serializeDraft(from: textView.attributedText)
            } else {
                serialized = textView.text ?? ""
            }
            lastSyncedText = serialized
            if serialized != editor.text {
                editor.text = serialized
            }
            let font = UIFont.preferredFont(forTextStyle: .body)
            let rawString = textView.attributedText.string
            // If plain-text paste inserted raw `[Assistant quote](t3-citation://...)` text, immediately chip it.
            if textView.markedTextRange == nil,
               rawString.contains(AssistantCitation.hrefPrefix),
               AssistantCitation.collect(in: rawString).isEmpty == false {
                let rawCaret = CitationAttributedTextBuilder.serializeDraft(
                    from: textView.attributedText,
                    in: NSRange(location: 0, length: textView.selectedRange.location)
                )
                let maxChipWidth = max(140, (textView.bounds.width > 0 ? textView.bounds.width : 280) - 12)
                isSyncingFromBinding = true
                textView.attributedText = CitationAttributedTextBuilder.draftAttributedString(
                    from: serialized,
                    font: font,
                    textColor: UIColor(ChatTheme.ink),
                    maxChipWidth: maxChipWidth
                )
                let visualCaret = CitationAttributedTextBuilder.visualOffset(
                    forRawUTF16Offset: (rawCaret as NSString).length,
                    in: serialized
                )
                textView.selectedRange = NSRange(location: min(visualCaret, textView.attributedText.length), length: 0)
                pasteView?.restoreBaseTypingAttributes(font: font)
                isSyncingFromBinding = false
                hadCitations = true
                pasteView?.refreshCitationAccessibilityActions()
            } else {
                pasteView?.restoreBaseTypingAttributes(font: font)
                let nowHasCitations = AssistantCitation.containsCitation(serialized)
                if nowHasCitations || hadCitations {
                    hadCitations = nowHasCitations
                    pasteView?.refreshCitationAccessibilityActions()
                }
            }
            let width = textView.bounds.width
            if width > 0 {
                let measuredHeight = ceil(textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
                if abs(measuredHeight - lastMeasuredHeight) > 0.5 {
                    lastMeasuredHeight = measuredHeight
                    textView.invalidateIntrinsicContentSize()
                }
            } else {
                textView.invalidateIntrinsicContentSize()
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            (textView as? PasteTextView)?.restoreBaseTypingAttributes(font: UIFont.preferredFont(forTextStyle: .body))
        }

        func textViewDidBeginEditing(_ textView: UITextView) { editor.focused = true }

        func textViewDidEndEditing(_ textView: UITextView) { editor.focused = false }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .textAttachment(let attachment) = textItem.content,
               attachment is CitationTextAttachment,
               let pasteView = textView as? PasteTextView,
               let onTapCitation = editor.onTapCitation,
               let hit = pasteView.citationHit(atVisualIndex: textItem.range.location) {
                return UIAction { _ in
                    onTapCitation(hit)
                }
            }
            return defaultAction
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard textView.isEditable, ClipboardAttachment.isOnPasteboard,
                  !suggestedActions.contains(where: Self.isPasteAction) else { return nil }
            let paste = UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { [weak textView] _ in
                textView?.paste(nil)
            }
            return UIMenu(children: [paste] + suggestedActions)
        }

        private static func isPasteAction(_ element: UIMenuElement) -> Bool {
            if let command = element as? UICommand { return command.action == #selector(UIResponder.paste(_:)) }
            if let menu = element as? UIMenu { return menu.children.contains(where: isPasteAction) }
            return false
        }
    }

    final class PasteTextView: UITextView {
        var pasteAttachments: (([NSItemProvider]) -> Void)?
        var onActivateCitation: ((ComposerSelectedCitation) -> Void)?
        var lastChipWidthBucket: Int = 0
        var lastFontSize: CGFloat = 0
        var lastLightAppearance: Bool?

        func restoreBaseTypingAttributes(font: UIFont) {
            typingAttributes = [
                .font: font,
                .foregroundColor: UIColor(ChatTheme.ink),
            ]
        }

        func citationHit(at point: CGPoint) -> ComposerSelectedCitation? {
            guard let position = closestPosition(to: point) else { return nil }
            let offset = self.offset(from: beginningOfDocument, to: position)
            for candidate in [offset, offset - 1] where candidate >= 0 && candidate < attributedText.length {
                guard let hit = citationHit(atVisualIndex: candidate) else { continue }
                let rect = rectForCharacterRange(NSRange(location: candidate, length: 1)).insetBy(dx: -2, dy: -2)
                if rect.contains(point) {
                    return hit
                }
            }
            return nil
        }

        func citationHit(atVisualIndex visualIndex: Int) -> ComposerSelectedCitation? {
            guard let match = CitationAttributedTextBuilder.rawUTF16Range(
                forAttachmentAt: visualIndex,
                in: attributedText
            ) else { return nil }
            return ComposerSelectedCitation(
                citation: match.citation,
                source: match.source,
                rawUTF16Range: match.rawUTF16Range
            )
        }

        func refreshCitationAccessibilityActions() {
            guard let attributed = attributedText, attributed.length > 0 else {
                accessibilityCustomActions = nil
                return
            }
            var actions: [UIAccessibilityCustomAction] = []
            attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length), options: []) { value, range, _ in
                guard let attachment = value as? CitationTextAttachment else { return }
                let visualIndex = range.location
                actions.append(UIAccessibilityCustomAction(name: "Open quote: \(attachment.citation.label)") { [weak self] _ in
                    guard let self, let hit = self.citationHit(atVisualIndex: visualIndex) else { return false }
                    self.onActivateCitation?(hit)
                    return true
                })
            }
            accessibilityCustomActions = actions.isEmpty ? nil : actions
        }

        private func rectForCharacterRange(_ range: NSRange) -> CGRect {
            guard let start = position(from: beginningOfDocument, offset: range.location),
                  let end = position(from: start, offset: range.length),
                  let textRange = textRange(from: start, to: end) else {
                return .zero
            }
            let rect = firstRect(for: textRange)
            return rect.isNull ? .zero : rect
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), isEditable, ClipboardAttachment.isOnPasteboard { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func copy(_ sender: Any?) {
            let range = selectedRange
            guard range.length > 0 else { return super.copy(sender) }
            UIPasteboard.general.string = CitationAttributedTextBuilder.serializeDraft(from: attributedText, in: range)
        }

        override func cut(_ sender: Any?) {
            guard isEditable else { return }
            let range = selectedRange
            guard range.length > 0 else { return super.cut(sender) }
            UIPasteboard.general.string = CitationAttributedTextBuilder.serializeDraft(from: attributedText, in: range)
            let mutable = NSMutableAttributedString(attributedString: attributedText)
            mutable.replaceCharacters(in: range, with: "")
            attributedText = mutable
            selectedRange = NSRange(location: range.location, length: 0)
            delegate?.textViewDidChange?(self)
        }

        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            let clipboard = UIPasteboard.general
            guard ClipboardAttachment.isOnPasteboard || clipboard.numberOfItems > 1 else { return super.paste(sender) }

            let providers = clipboard.itemProviders
            let attachments = providers.filter { ClipboardAttachment.type(in: $0) != nil }
            guard !attachments.isEmpty else { return super.paste(sender) }
            pasteAttachments?(attachments)

            let textItems = providers.filter { ClipboardAttachment.type(in: $0) == nil }
            if !textItems.isEmpty { super.paste(itemProviders: textItems) }
        }
    }
}

@MainActor
enum ClipboardAttachment {
    static var isOnPasteboard: Bool {
        let clipboard = UIPasteboard.general
        return clipboard.hasImages || type(from: clipboard.types) != nil
    }

    static func type(in provider: NSItemProvider) -> UTType? { type(from: provider.registeredTypeIdentifiers) }

    private static func type(from identifiers: [String]) -> UTType? {
        let types = identifiers.compactMap(UTType.init)
        if let image = types.first(where: { $0.conforms(to: .image) }) { return image }
        let file = types.first { $0.conforms(to: .data) && !$0.conforms(to: .text) && !$0.conforms(to: .url) }
        if types.contains(.fileURL) { return file == nil || file == .data ? .fileURL : file }
        // Let UIKit insert pasted text, rich text, and ordinary URLs at the caret.
        if types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) }) { return nil }
        return file
    }

    static func filename(for provider: NSItemProvider, type: UTType) -> String {
        let name = provider.suggestedName ?? (type.conforms(to: .image) ? "Pasted photo" : "Pasted file")
        guard (name as NSString).pathExtension.isEmpty, let suffix = type.preferredFilenameExtension else { return name }
        return name + "." + suffix
    }
}
