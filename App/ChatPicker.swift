import RiptideCore
import SwiftUI

struct ChatPicker: View {
    private static let compactDetent = PresentationDetent.height(310)

    let agent: WorkspaceAgent
    let openRoute: (WorkspaceRoute) -> Void
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var searching: Bool
    @State private var search = ""
    @State private var detent = compactDetent
    @State private var loading = true
    @State private var creating = false
    @State private var failure: String?

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var acpModel: AgentChatModel? {
        workspace.preparedRemoteModel(for: agent.id)
            ?? workspace.roster.first { $0.target.id == agent.id }
    }

    var body: some View {
        content
            .presentationBackground(ChatTheme.background)
            .presentationDetents([Self.compactDetent, .large], selection: $detent)
            .presentationContentInteraction(.scrolls)
            .presentationDragIndicator(.visible)
            .onChange(of: dynamicTypeSize, initial: true) {
                detent = dynamicTypeSize.isAccessibilitySize ? .large : Self.compactDetent
            }
            .onChange(of: searching) {
                if searching { detent = .large }
            }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, ChatTheme.gutter)
                .padding(.top, 14)
                .padding(.bottom, 16)

            chatList
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await loadChats() }
                .accessibilityIdentifier("chat-picker-list")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(ChatTheme.ink)
        .task { await loadChats() }
        .task(id: creating) {
            if creating { await createChat() }
        }
    }

    private var header: some View {
        let controls = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))

        return VStack(alignment: .leading, spacing: 16) {
            sheetHeading
            controls {
                searchField
                newChatButton
            }
        }
    }

    private var sheetHeading: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Side chats")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    ConnectionStatusDot(status: workspace.connectionStatus(for: agent.id), size: 7)
                        .accessibilityHidden(true)
                    Text(workspace.agent(agent.id)?.name ?? agent.name)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.muted)
                    .frame(width: 36, height: 36)
                    .background(ChatTheme.surface, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close chats")
            .accessibilityIdentifier("close-chats")
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
                .accessibilityHidden(true)
            TextField("Find a chat", text: $search, prompt: Text("Find a chat").foregroundStyle(ChatTheme.muted))
                .font(.subheadline)
                .frame(minHeight: 44)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .focused($searching)
                .onSubmit { searching = false }
                .accessibilityIdentifier("chat-picker-search")
            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -8)
                .accessibilityLabel("Clear chat search")
            }
        }
        .padding(.horizontal, 12)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(ChatTheme.surface)
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .onTapGesture { searching = true }
                .accessibilityHidden(true)
        }
    }

    private var newChatButton: some View {
        Button {
            creating = true
        } label: {
            HStack(spacing: 7) {
                if creating {
                    ProgressView().controlSize(.small).tint(ChatTheme.background)
                } else {
                    Image(systemName: "square.and.pencil")
                        .accessibilityHidden(true)
                }
                Text(creating ? "Starting…" : "New chat")
            }
            .font(.subheadline.weight(.semibold))
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .foregroundStyle(ChatTheme.background)
            .background(ChatTheme.sidebarAccent, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(creating)
        .accessibilityIdentifier("new-chat")
    }

    private var chatList: some View {
        let model = acpModel
        let matchingRows = displayedChats.filter { chat in
            if query.isEmpty { return true }
            if chat.title.localizedCaseInsensitiveContains(query) { return true }
            if let preview = model?.cachedPreview(for: chat.id.chat),
               preview.localizedCaseInsensitiveContains(query) {
                return true
            }
            return false
        }
        let pinned: [WorkspaceVisit] = query.isEmpty
            ? matchingRows.filter { workspace.isPinnedThread($0.id) }
            : []
        let visiblePins = Set(pinned.map(\.id))
        let unpinned = matchingRows.filter { !visiblePins.contains($0.id) }
        let status = Dictionary(uniqueKeysWithValues: workspace.inboxRows.map { ($0.chat, $0.reason) })

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                catalogIssues.padding(.horizontal, 4)
                if !pinned.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Pinned")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.muted)
                            .padding(.horizontal, 6)
                            .accessibilityAddTraits(.isHeader)
                        chatCard(pinned, status: status, pinned: true)
                    }
                }
                if !unpinned.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        if !pinned.isEmpty {
                            Text("Recent")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .padding(.horizontal, 6)
                                .accessibilityAddTraits(.isHeader)
                        }
                        chatCard(unpinned, status: status, pinned: false)
                    }
                }
                catalogPlaceholder(isEmpty: matchingRows.isEmpty)
                    .padding(.horizontal, 6)
            }
            .padding(.horizontal, ChatTheme.gutter)
            .padding(.bottom, 16)
        }
    }

    private func chatCard(
        _ chats: [WorkspaceVisit],
        status: [WorkspaceChatID: AttentionReason],
        pinned: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        return VStack(spacing: 0) {
            ForEach(Array(chats.enumerated()), id: \.element.id) { index, chat in
                if index > 0 {
                    Divider()
                        .overlay(ChatTheme.sidebarDivider)
                        .padding(.leading, 44)
                        .accessibilityHidden(true)
                }
                chatRow(chat, status: status[chat.id], pinned: pinned)
                    .padding(.horizontal, 12)
            }
        }
        .background(ChatTheme.surface, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var catalogIssues: some View {
        if let failure {
            VStack(alignment: .leading, spacing: 8) {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(ChatTheme.warning)
                Button("Retry") { Task { await loadChats() } }
            }
            .font(.footnote)
        }
    }

    @ViewBuilder
    private func catalogPlaceholder(isEmpty: Bool) -> some View {
        if loading && isEmpty {
            ChatListSkeleton(
                rows: 5,
                grouped: true,
                label: "Loading chats"
            )
        } else if failure == nil && isEmpty {
            if !query.isEmpty {
                ContentUnavailableView.search(text: query)
                    .accessibilityIdentifier("chat-picker-no-results")
            } else {
                Text("No side chats yet.")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
            }
        }
    }

    private var displayedChats: [WorkspaceVisit] {
        workspace.sideChats(for: agent.id)
    }

    private func chatRow(_ chat: WorkspaceVisit, status: AttentionReason?, pinned: Bool = false) -> some View {
        chatLink(chat, status: status, pinned: pinned)
            .contextMenu {
                let isPinned = workspace.isPinnedThread(chat.id)
                Button(isPinned ? "Unpin thread" : "Pin thread",
                       systemImage: isPinned ? "pin.slash" : "pin") {
                    workspace.togglePinnedThread(chat.id)
                }
                FollowUpButton(chat: chat.id, title: chat.title)
            }
    }

    private func chatLink(_ chat: WorkspaceVisit, status: AttentionReason?, pinned: Bool) -> some View {
        Button {
            if workspace.isMainChat(chat.id) { openRoute(.init(workspace: agent.id, opensMainChat: true)) }
            else { openRoute(.init(workspace: agent.id, chat: chat.id.chat)) }
        } label: {
            ChatPickerRowContent(
                title: chat.title,
                preview: rowPreview(for: chat),
                timestamp: rowTimestamp(for: chat),
                pill: rowStatusPill(for: chat, status: status),
                symbol: pinned ? "pin.fill" : "bubble.left",
                symbolColor: pinned ? ChatTheme.sidebarAccent : ChatTheme.muted
            )
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar-chat-\(chat.id.chat)")
    }

    private func rowPreview(for chat: WorkspaceVisit) -> String? {
        if let preview = acpModel?.cachedPreview(for: chat.id.chat), !preview.isEmpty { return preview }
        return nil
    }

    private func rowTimestamp(for chat: WorkspaceVisit) -> Date? {
        acpModel?.lastActivityDate(for: chat.id.chat)
    }

    private func rowStatusPill(for chat: WorkspaceVisit, status: AttentionReason?) -> ThreadStatusPill.Kind? {
        if status == .approval || acpModel?.pendingApprovalSince[chat.id.chat] != nil {
            return .approval
        }
        if status == .input {
            return .input
        }
        if let model = acpModel {
            if model.workingChats.contains(chat.id.chat) {
                return .working(model.state(for: chat.id.chat).turnStartedAt)
            }
            let queued = model.state(for: chat.id.chat).queuedMessages.count
            if queued > 0 {
                return .queued(queued)
            }
        }
        if status == .reply {
            return .done
        }
        return nil
    }

    private func loadChats() async {
        loading = true
        failure = nil
        defer { loading = false }
        if let model = workspace.agentChatModel(for: agent.id) {
            await model.refreshSessions()
            if !Task.isCancelled { failure = model.listError }
        } else {
            failure = "Unlock this device or pair the remote again."
        }
    }

    private func createChat() async {
        defer { creating = false }
        guard let model = workspace.agentChatModel(for: agent.id) else {
            failure = "Unlock this device or pair the remote again."
            return
        }
        let id = await model.createSideChat(openClaw: workspace.profile(agent.id)?.kind == .openClaw)
        guard !Task.isCancelled else { return }
        if let id { openRoute(.init(workspace: agent.id, chat: id)) }
        else { failure = model.listError }
    }
}

private struct ChatPickerRowContent: View {
    let title: String
    let preview: String?
    let timestamp: Date?
    let pill: ThreadStatusPill.Kind?
    let symbol: String
    let symbolColor: Color

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(symbolColor)
                .frame(width: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let timestamp {
                        Text(Self.compactRelativeTime(from: timestamp))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(ChatTheme.muted)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                if (preview != nil && !(preview?.isEmpty ?? true)) || pill != nil {
                    HStack(alignment: .center, spacing: 8) {
                        if let preview, !preview.isEmpty {
                            Text(preview)
                                .font(.footnote)
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Spacer(minLength: 0)
                        }

                        if let pill {
                            ThreadStatusPill(kind: pill)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 9)
    }

    private static func compactRelativeTime(from date: Date, now: Date = .now) -> String {
        let elapsed = max(0, now.timeIntervalSince(date))
        if elapsed < 60 { return "now" }
        let minutes = Int(elapsed / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = Int(elapsed / 3_600)
        if hours < 24 { return "\(hours)h" }
        let days = Int(elapsed / 86_400)
        if days < 7 { return "\(days)d" }
        let weeks = Int(days / 7)
        if weeks < 52 { return "\(weeks)w" }
        return "\(max(1, days / 365))y"
    }
}
