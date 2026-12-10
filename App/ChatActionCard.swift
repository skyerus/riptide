import RiptideCore
import SafariServices
import SwiftUI
import UIKit

/// Native iOS interactive UI card rendered inline inside Riptide chat transcripts for ```action-card blocks.
struct ChatActionCardView: View {
    let card: ActionCard
    var resolution: ActionCardResolution? = nil
    var openLink: ((URL) -> Void)? = nil
    var onSubmit: ((ActionCardSubmission) -> Void)? = nil
    var onOpenBrowser: ((ActionCard) -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var activeInputAction: ActionCardAction?
    @State private var draftText = ""
    @State private var localResolution: ActionCardResolution?
    @State private var expandedResolvedText = false
    @State private var safariURL: IdentifiableURL?
    @FocusState private var inputFocused: Bool

    private var effectiveResolution: ActionCardResolution? {
        resolution ?? localResolution
    }

    private var isResolved: Bool {
        effectiveResolution != nil
    }

    var body: some View {
        if card.kind == .browser {
            browserCardBody
        } else {
            standardCardBody
        }
    }

    private var browserCardBody: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let host = card.browserDisplayHost ?? card.badge ?? "VPS Chrome"
        let isSecure = card.browserURL?.scheme?.lowercased() == "https"
        return VStack(alignment: .leading, spacing: 12) {
            // Mini mobile-Chrome address pill
            HStack(spacing: 6) {
                Circle()
                    .fill(ChatTheme.sidebarAccent)
                    .frame(width: 6, height: 6)
                RiptideIcon(glyph: isSecure ? .lock : .globe, size: 12, weight: 1.6)
                    .foregroundStyle(ChatTheme.muted)
                Text(host)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.ink.opacity(0.9))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("VPS Chrome")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ChatTheme.inset, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(card.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle = card.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let body = card.body {
                bodyTextView(body)
            }

            if let effectiveResolution {
                HStack(spacing: 8) {
                    RiptideIcon(glyph: .check, size: 14, weight: 1.8)
                        .foregroundStyle(ChatTheme.sidebarAccent)
                    Text(effectiveResolution.actionLabel)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                    Spacer(minLength: 8)
                    if let onOpenBrowser {
                        Button("Open again") {
                            onOpenBrowser(card)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .accessibilityIdentifier("action-card-reopen-browser-\(card.id)")
                    }
                }
            } else {
                Button {
                    if let onOpenBrowser {
                        onOpenBrowser(card)
                    } else if let url = card.browserURL {
                        openMediaURL(url)
                    }
                } label: {
                    HStack(spacing: 7) {
                        RiptideIcon(glyph: .globe, size: 15, weight: 1.75)
                        Text(card.actions.first?.label ?? "Open Browser")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(ChatTheme.background)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(ChatTheme.sidebarAccent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(onOpenBrowser == nil && card.browserURL == nil)
                .accessibilityIdentifier("action-card-open-browser-\(card.id)")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(borderColor, lineWidth: isResolved ? 0.75 : 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("action-card-\(card.id)")
    }

    private var standardCardBody: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 12) {
            headerRow

            if let body = card.body {
                bodyTextView(body)
            }

            if let editable = card.editableText,
               activeInputAction == nil,
               !isResolved,
               !editable.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               editable.value.trimmingCharacters(in: .whitespacesAndNewlines) != card.body?.trimmingCharacters(in: .whitespacesAndNewlines) {
                editablePreviewBox(editable)
            }

            if !card.metadata.isEmpty {
                metadataSection
            }

            if !card.media.isEmpty {
                mediaSection
            }

            if let effectiveResolution {
                resolvedBar(effectiveResolution)
            } else if let editing = activeInputAction {
                inlineEditor(for: editing)
            } else if !card.actions.isEmpty {
                actionButtonsSection
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(borderColor, lineWidth: isResolved ? 0.75 : 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("action-card-\(card.id)")
        .sheet(item: $safariURL) { item in
            ActionCardSafariSheet(url: item.url)
                .ignoresSafeArea()
        }
    }

    private var borderColor: Color {
        guard let effectiveResolution else { return ChatTheme.border }
        return isNegativeResolution(effectiveResolution)
            ? ChatTheme.warning.opacity(0.32)
            : ChatTheme.sidebarAccent.opacity(0.3)
    }

    private var headerRow: some View {
        HStack(alignment: .top, spacing: 11) {
            RiptideIcon(glyph: kindGlyph, size: 15, weight: 1.6)
                .foregroundStyle(kindAccent)
                .frame(width: 28, height: 28)
                .background(kindAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(kindAccent.opacity(0.22), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(card.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle = card.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let badge = card.badge {
                Text(badge)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(1)
                    .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private func bodyTextView(_ value: String) -> some View {
        let rich = (try? AttributedString(
            markdown: value,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(value)
        Text(ChatLinks.styled(rich))
            .font(.subheadline)
            .foregroundStyle(ChatTheme.ink.opacity(0.92))
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func editablePreviewBox(_ editable: ActionCardEditableText) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Rectangle()
                .fill(ChatTheme.sidebarDivider)
                .frame(height: 0.5)
                .padding(.bottom, 5)
                .accessibilityHidden(true)
            if let label = editable.label {
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            }
            Text(editable.value)
                .font(.subheadline)
                .foregroundStyle(ChatTheme.ink.opacity(0.94))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Rectangle()
                .fill(ChatTheme.sidebarDivider)
                .frame(height: 0.5)
                .padding(.bottom, 3)
                .accessibilityHidden(true)
            ForEach(card.metadata) { item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.label)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                    Spacer(minLength: 8)
                    Text(item.value)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ChatTheme.ink.opacity(0.9))
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    private var mediaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(card.media) { item in
                VStack(alignment: .leading, spacing: 8) {
                    if let imageURL = item.imageURL {
                        mediaImage(imageURL, targetURL: item.url)
                    }
                    if let url = item.url {
                        Button {
                            openMediaURL(url)
                        } label: {
                            HStack(spacing: 6) {
                                RiptideIcon(glyph: .link, size: 12, weight: 1.6)
                                    .foregroundStyle(ChatTheme.sidebarAccent)
                                Text(item.label ?? displayHost(for: url))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(ChatTheme.ink.opacity(0.9))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                RiptideIcon(glyph: .arrowUpRight, size: 11, weight: 1.6)
                                    .foregroundStyle(ChatTheme.muted)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("action-card-\(card.id)-media-link")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mediaImage(_ imageURL: URL, targetURL: URL?) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let preview = AsyncImage(url: imageURL) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .frame(height: 156)
                    .clipped()
            case .failure:
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                    Text("Preview unavailable")
                }
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
                .frame(maxWidth: .infinity)
                .frame(height: 64)
                .background(ChatTheme.inset)
            case .empty:
                ProgressView()
                    .tint(ChatTheme.muted)
                    .frame(maxWidth: .infinity)
                    .frame(height: 112)
                    .background(ChatTheme.inset)
            @unknown default:
                EmptyView()
            }
        }
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }

        if let targetURL {
            Button {
                openMediaURL(targetURL)
            } label: {
                preview
            }
            .buttonStyle(.plain)
        } else {
            preview
        }
    }

    @ViewBuilder
    private var actionButtonsSection: some View {
        let actions = card.actions
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(actions) { action in
                    actionButton(action, fullWidth: true)
                }
            }
        } else if actions.count <= 2 {
            HStack(spacing: 8) {
                ForEach(actions) { action in
                    actionButton(action, fullWidth: true)
                }
            }
            .padding(.top, 2)
        } else {
            let primaryIndex = actions.firstIndex(where: { $0.style == .primary }) ?? 0
            let primaryAction = actions[primaryIndex]
            let secondaryActions = actions.enumerated().compactMap { $0.offset == primaryIndex ? nil : $0.element }

            VStack(spacing: 6) {
                actionButton(primaryAction, fullWidth: true)

                HStack(spacing: 0) {
                    ForEach(Array(secondaryActions.enumerated()), id: \.element.id) { index, action in
                        secondaryFlatActionButton(action)
                        if index < secondaryActions.count - 1 {
                            Rectangle()
                                .fill(ChatTheme.sidebarDivider)
                                .frame(width: 0.5, height: 14)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    private func actionButton(_ action: ActionCardAction, fullWidth: Bool) -> some View {
        let isDisabled = onSubmit == nil
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return Button {
            handleActionTap(action)
        } label: {
            Text(action.label)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(buttonForeground(for: action.style))
                .padding(.horizontal, 14)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .frame(minHeight: 41)
                .background(buttonBackground(for: action.style), in: shape)
                .overlay {
                    if let border = buttonBorder(for: action.style) {
                        shape
                            .strokeBorder(border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1)
        .accessibilityIdentifier("action-card-\(card.id)-button-\(action.id)")
    }

    private func secondaryFlatActionButton(_ action: ActionCardAction) -> some View {
        let isDisabled = onSubmit == nil
        let color: Color = switch action.style {
        case .destructive: ChatTheme.warning.opacity(0.9)
        case .primary: ChatTheme.sidebarAccent
        case .secondary: ChatTheme.ink.opacity(0.82)
        }
        return Button {
            handleActionTap(action)
        } label: {
            Text(action.label)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(color)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .accessibilityIdentifier("action-card-\(card.id)-button-\(action.id)")
    }

    private func inlineEditor(for action: ActionCardAction) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let placeholder = action.inputPlaceholder ?? card.editableText?.placeholder ?? "Write your update…"
        let canSend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && onSubmit != nil

        return VStack(alignment: .leading, spacing: 10) {
            if let label = card.editableText?.label {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ChatTheme.muted)
            }

            TextField(placeholder, text: $draftText, axis: .vertical)
                .font(.subheadline)
                .foregroundStyle(ChatTheme.ink)
                .lineLimit(3...8)
                .focused($inputFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ChatTheme.background, in: shape)
                .overlay {
                    shape
                        .strokeBorder(ChatTheme.sidebarAccent.opacity(0.45), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .accessibilityIdentifier("action-card-\(card.id)-editor")

            HStack(spacing: 8) {
                Button {
                    submitAction(action, text: draftText)
                } label: {
                    HStack(spacing: 6) {
                        RiptideIcon(glyph: .arrowUp, size: 13, weight: 1.85)
                        Text("Send")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(ChatTheme.background)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(ChatTheme.sidebarAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.45)
                .accessibilityIdentifier("action-card-\(card.id)-submit")

                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        inputFocused = false
                        activeInputAction = nil
                    }
                } label: {
                    Text("Cancel")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ChatTheme.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(ChatTheme.raised, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("action-card-\(card.id)-cancel")

                Spacer(minLength: 0)
            }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func resolvedBar(_ resolved: ActionCardResolution) -> some View {
        let negative = isNegativeResolution(resolved)
        let accent = negative ? ChatTheme.warning : ChatTheme.sidebarAccent
        let glyph: RiptideGlyph = negative ? .close : .check
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                RiptideIcon(glyph: glyph, size: 13, weight: 1.8)
                    .foregroundStyle(accent)
                Text(resolved.statusSummary)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(accent.opacity(0.11), in: shape)
            .overlay {
                shape
                    .strokeBorder(accent.opacity(0.28), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("action-card-resolved-\(card.id)")

            if let submitted = resolved.submittedText {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        expandedResolvedText.toggle()
                    }
                } label: {
                    Text(submitted)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(expandedResolvedText ? nil : 2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(ChatTheme.inset, in: shape)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func handleActionTap(_ action: ActionCardAction) {
        if action.collectsInput {
            draftText = card.editableText?.value ?? ""
            withAnimation(.snappy(duration: 0.22)) {
                activeInputAction = action
            }
            DispatchQueue.main.async {
                inputFocused = true
            }
        } else {
            submitAction(action, text: nil)
        }
    }

    private func submitAction(_ action: ActionCardAction, text: String?) {
        guard let onSubmit else { return }
        let submission = ActionCardSubmission(
            cardID: card.id,
            actionID: action.id,
            actionLabel: action.label,
            submittedText: text
        )
        withAnimation(.snappy(duration: 0.22)) {
            inputFocused = false
            activeInputAction = nil
            localResolution = ActionCardResolution(
                cardID: card.id,
                actionID: action.id,
                actionLabel: action.label,
                senderName: nil,
                submittedText: submission.submittedText
            )
        }
        onSubmit(submission)
    }

    private func openMediaURL(_ url: URL) {
        if let openLink {
            openLink(url)
        } else {
            safariURL = IdentifiableURL(url: url)
        }
    }

    private var kindGlyph: RiptideGlyph {
        switch card.kind {
        case .approval: .shield
        case .review: .search
        case .choice: .threads
        case .input: .compose
        case .info: .link
        case .browser: .globe
        }
    }

    private var kindAccent: Color {
        switch card.kind {
        case .approval, .choice, .input, .browser: ChatTheme.sidebarAccent
        case .review: ChatTheme.attention
        case .info: ChatTheme.muted
        }
    }

    private func buttonForeground(for style: ActionCardButtonStyle) -> Color {
        switch style {
        case .primary: ChatTheme.background
        case .secondary: ChatTheme.ink
        case .destructive: ChatTheme.warning
        }
    }

    private func buttonBackground(for style: ActionCardButtonStyle) -> Color {
        switch style {
        case .primary: ChatTheme.sidebarAccent
        case .secondary: ChatTheme.background.opacity(0.6)
        case .destructive: ChatTheme.warning.opacity(0.11)
        }
    }

    private func buttonBorder(for style: ActionCardButtonStyle) -> Color? {
        switch style {
        case .primary: nil
        case .secondary: ChatTheme.border
        case .destructive: ChatTheme.warning.opacity(0.35)
        }
    }

    private func isNegativeResolution(_ resolved: ActionCardResolution) -> Bool {
        if let matched = card.actions.first(where: { $0.id == resolved.actionID }) {
            return matched.style == .destructive
        }
        let lowered = resolved.actionID.lowercased()
        return lowered == "reject" || lowered == "dismiss" || lowered == "skip" || lowered == "cancel"
    }

    private func displayHost(for url: URL) -> String {
        let host = (url.host ?? "Open link").lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

private struct IdentifiableURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

private struct ActionCardSafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredBarTintColor = UIColor(ChatTheme.background)
        controller.preferredControlTintColor = UIColor(ChatTheme.sidebarAccent)
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
