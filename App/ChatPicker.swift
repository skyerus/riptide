import RiptideCore
import SwiftUI

struct ChatPicker: View {
    private static let compactDetent = PresentationDetent.height(310)
    private static let codexDetent = PresentationDetent.height(390)

    private enum Catalog: String, Hashable {
        case current = "Current", archived = "Archived"
    }

    private struct SearchRequest: Hashable {
        let query: String
        let catalog: Catalog
        let revision: Int
    }

    let agent: WorkspaceAgent
    var attachedTo: WorkspaceVisit? = nil
    var isProjectPage = false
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
    @State private var catalog = Catalog.current
    @State private var searchResponse: (SearchRequest, [CodexChatSearchResult])?
    @State private var searchFailure: String?
    @State private var searchAttempt = 0
    @State private var chatActions = CodexChatActions()
    @State private var archivedPreview: WorkspaceVisit?

    private var isCodex: Bool {
        attachedTo != nil || agent.id == WorkspaceState.localID || workspace.profile(agent.id)?.kind.chatProtocol == .codexAppServer
    }
    private var compactDetent: PresentationDetent { isCodex ? Self.codexDetent : Self.compactDetent }
    private var usesMainChat: Bool { workspace.profile(agent.id)?.kind != .retiredCodex }
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showsArchive: Bool { isCodex && !isProjectPage }
    private var searchRequest: SearchRequest {
        .init(query: query, catalog: catalog, revision: workspace.codexCatalogRevision(for: agent.id))
    }

    private var acpModel: AgentChatModel? {
        guard !isCodex else { return nil }
        return workspace.preparedRemoteModel(for: agent.id)
            ?? workspace.roster.first { $0.target.id == agent.id }
    }

    var body: some View {
        if isProjectPage {
            content.background(ChatTheme.background)
        } else {
            content
                .presentationBackground(ChatTheme.background)
                .presentationDetents([compactDetent, .large], selection: $detent)
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.visible)
                .onChange(of: dynamicTypeSize, initial: true) {
                    detent = dynamicTypeSize.isAccessibilitySize ? .large : compactDetent
                }
                .onChange(of: searching) {
                    if searching { detent = .large }
                }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, ChatTheme.gutter)
                .padding(.top, 14)
                .padding(.bottom, isProjectPage ? 12 : 16)

            chatList
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await loadChats() }
                .accessibilityIdentifier("chat-picker-list")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(ChatTheme.ink)
        .task(id: catalog) { await loadChats() }
        .task(id: searchRequest) { await searchChats(searchRequest) }
        .task(id: searchAttempt) {
            if searchAttempt > 0 { await searchChats(searchRequest) }
        }
        .task(id: creating) {
            if creating { await createChat() }
        }
        .modifier(CodexChatActionPrompts(actions: chatActions, restoresOnDesktop: isProjectPage))
        .sheet(item: $archivedPreview) { chat in
            if let endpoint = workspace.codexEndpoint(for: agent.id) {
                NavigationStack { CodexArchivedChatScreen(endpoint: endpoint, chat: chat) }
            }
        }
    }

    private var header: some View {
        let controls = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))

        return VStack(alignment: .leading, spacing: 16) {
            if !isProjectPage {
                sheetHeading
            }
            controls {
                searchField
                if catalog == .current { newChatButton }
            }
            if showsArchive {
                Picker("Chat history", selection: $catalog) {
                    Text("Current").tag(Catalog.current)
                    Text("Archived").tag(Catalog.archived)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("codex-chat-catalog")
            }
        }
    }

    private var sheetHeading: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(attachedTo != nil ? "Linked chats" : isCodex ? "Chats" : "Side chats")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    ConnectionStatusDot(status: workspace.connectionStatus(for: agent.id), size: 7)
                        .accessibilityHidden(true)
                    Text(attachedTo?.title ?? workspace.agent(agent.id)?.name ?? agent.name)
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
            if isCodex && attachedTo == nil { openRoute(.newCodexChat(in: agent.id)) }
            else { creating = true }
        } label: {
            HStack(spacing: 7) {
                if creating {
                    ProgressView().controlSize(.small).tint(ChatTheme.background)
                } else {
                    Image(systemName: isProjectPage ? "plus" : "square.and.pencil")
                        .accessibilityHidden(true)
                }
                Text(creating ? "Starting…" : attachedTo != nil ? "New linked chat" : "New chat")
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
        let results = searchResponse.flatMap { $0.0 == searchRequest ? $0.1 : nil }
        let matches = Dictionary(uniqueKeysWithValues: (results ?? []).map { ($0.id, $0) })
        let matchingRows = displayedChats.filter { chat in
            if query.isEmpty { return true }
            if chat.title.localizedCaseInsensitiveContains(query) { return true }
            if matches[chat.id.chat] != nil { return true }
            if let preview = model?.cachedPreview(for: chat.id.chat),
               preview.localizedCaseInsensitiveContains(query) {
                return true
            }
            return false
        }
        let pinned: [WorkspaceVisit] = {
            guard catalog == .current, query.isEmpty else { return [] }
            if isCodex {
                let pinnedIDs = workspace.pinnedCodexChatIDs(for: agent.id) ?? []
                let byID = Dictionary(uniqueKeysWithValues: matchingRows.map { ($0.id.chat, $0) })
                return pinnedIDs.compactMap { byID[$0] }
            }
            return matchingRows.filter { workspace.isPinnedThread($0.id) }
        }()
        let visiblePins = Set(pinned.map(\.id))
        let unpinned = matchingRows.filter { !visiblePins.contains($0.id) }
        let status = Dictionary(uniqueKeysWithValues: workspace.inboxRows.map { ($0.chat, $0.reason) })
        let searching = isCodex && !query.isEmpty && results == nil && searchFailure == nil

        return Group {
            if isProjectPage {
                List {
                    catalogIssues
                        .listRowBackground(ChatTheme.background)
                        .listRowSeparator(.hidden)
                    if !pinned.isEmpty {
                        Section {
                            ForEach(pinned) { chat in
                                projectRow(chat, status: status[chat.id], pinned: true)
                            }
                        } header: {
                            Text("Pinned")
                                .font(.caption.weight(.semibold))
                                .textCase(nil)
                                .foregroundStyle(ChatTheme.muted)
                        }
                    }
                    ForEach(unpinned) { chat in
                        projectRow(chat, status: status[chat.id], snippet: matches[chat.id.chat]?.snippet)
                    }
                    catalogPlaceholder(searching: searching, isEmpty: matchingRows.isEmpty)
                        .listRowBackground(ChatTheme.background)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        catalogIssues.padding(.horizontal, 4)
                        if !pinned.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Pinned")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ChatTheme.muted)
                                    .padding(.horizontal, 6)
                                    .accessibilityAddTraits(.isHeader)
                                chatCard(pinned, status: status, matches: matches, pinned: true)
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
                                chatCard(unpinned, status: status, matches: matches, pinned: false)
                            }
                        }
                        catalogPlaceholder(searching: searching, isEmpty: matchingRows.isEmpty)
                            .padding(.horizontal, 6)
                        if agent.id == WorkspaceState.localID, attachedTo == nil, catalog == .current, query.isEmpty {
                            Button("Watch desktop turn", systemImage: "desktopcomputer") { openRoute(.init(workspace: agent.id)) }
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ChatTheme.ink)
                                .frame(minHeight: 44)
                                .padding(.horizontal, 12)
                                .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 12)
                                        .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                }
                                .accessibilityIdentifier("watch-desktop-codex")
                        }
                    }
                    .padding(.horizontal, ChatTheme.gutter)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private func chatCard(
        _ chats: [WorkspaceVisit],
        status: [WorkspaceChatID: AttentionReason],
        matches: [String: CodexChatSearchResult],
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
                chatRow(chat, status: status[chat.id], snippet: matches[chat.id.chat]?.snippet, pinned: pinned)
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

        if let searchFailure, !query.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(searchFailure, systemImage: "exclamationmark.circle").foregroundStyle(ChatTheme.warning)
                Button("Retry search") { searchAttempt += 1 }
            }
            .font(.footnote)
        }
    }

    @ViewBuilder
    private func catalogPlaceholder(searching: Bool, isEmpty: Bool) -> some View {
        if searching || loading && isEmpty {
            ChatListSkeleton(
                rows: searching ? 3 : 5,
                grouped: !isProjectPage,
                label: searching ? "Searching chats" : "Loading chats"
            )
        } else if failure == nil && searchFailure == nil && isEmpty {
            if !query.isEmpty {
                ContentUnavailableView.search(text: query)
                    .accessibilityIdentifier("chat-picker-no-results")
            } else if isProjectPage {
                ContentUnavailableView("No chats yet", systemImage: "bubble.left.and.bubble.right")
            } else {
                Text(catalog == .archived ? "No archived chats." : isCodex ? "No chats yet." : "No side chats yet.")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
            }
        }
    }

    private func projectRow(_ chat: WorkspaceVisit, status: AttentionReason?, snippet: String? = nil,
                            pinned: Bool = false) -> some View {
        chatRow(chat, status: status, snippet: snippet, pinned: pinned)
            .listRowInsets(EdgeInsets(top: 0, leading: ChatTheme.gutter, bottom: 0, trailing: 10))
            .listRowBackground(ChatTheme.background)
            .listRowSeparatorTint(ChatTheme.sidebarDivider)
    }

    private var displayedChats: [WorkspaceVisit] {
        guard isCodex else { return workspace.sideChats(for: agent.id) }
        if let attachedTo { return workspace.linkedCodexChats(to: attachedTo.id, archived: catalog == .archived) }
        if catalog == .archived {
            return workspace.archivedCodexChats(for: agent.id).filter { $0.attachedToThreadID == nil }.map {
                .init(id: .init(workspace: agent.id, chat: $0.id), title: $0.title)
            }
        }
        return workspace.knownChats.filter { $0.id.workspace == agent.id && $0.attachedTo == nil }.map { chat in
            .init(id: chat.id, title: workspace.codexChatTitle(for: chat.id) ?? chat.title)
        }
    }

    @ViewBuilder
    private func chatRow(_ chat: WorkspaceVisit, status: AttentionReason?, snippet: String? = nil, pinned: Bool = false) -> some View {
        if isCodex {
            HStack(spacing: 2) {
                if catalog == .archived {
                    Button { archivedPreview = chat } label: {
                        ChatPickerRowContent(
                            title: chat.title,
                            preview: snippet,
                            timestamp: rowTimestamp(for: chat),
                            pill: nil,
                            symbol: "archivebox",
                            symbolColor: ChatTheme.muted
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("archived-codex-chat-\(chat.id.chat)")
                } else {
                    chatLink(chat, status: status, snippet: snippet, pinned: pinned)
                        .contextMenu { managementButtons(chat) }
                }
                if workspace.managingCodexChats.contains(chat.id) {
                    ProgressView().controlSize(.small)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Updating \(chat.title)")
                } else if catalog == .archived {
                    Button("Restore chat", systemImage: "arrow.uturn.backward") {
                        chatActions.perform(.restore, chat: chat.id, workspace: workspace) { _ in }
                    }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Restore \(chat.title)")
                    .accessibilityIdentifier("restore-codex-chat-\(chat.id.chat)")
                } else {
                    Menu { managementButtons(chat) } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(ChatTheme.muted)
                            .frame(minWidth: 40, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Actions for \(chat.title)")
                    .accessibilityIdentifier("codex-chat-row-actions-\(chat.id.chat)")
                }
            }
        } else {
            chatLink(chat, status: status, snippet: snippet, pinned: pinned)
                .contextMenu {
                    let isPinned = workspace.isPinnedThread(chat.id)
                    Button(isPinned ? "Unpin thread" : "Pin thread",
                           systemImage: isPinned ? "pin.slash" : "pin") {
                        workspace.togglePinnedThread(chat.id)
                    }
                    FollowUpButton(chat: chat.id, title: chat.title)
                }
        }
    }

    private func chatLink(_ chat: WorkspaceVisit, status: AttentionReason?, snippet: String?, pinned: Bool) -> some View {
        Button {
            if usesMainChat && workspace.isMainChat(chat.id) { openRoute(.init(workspace: agent.id, opensMainChat: true)) }
            else { openRoute(.init(workspace: agent.id, chat: chat.id.chat)) }
        } label: {
            ChatPickerRowContent(
                title: chat.title,
                preview: rowPreview(for: chat, snippet: snippet),
                timestamp: rowTimestamp(for: chat),
                pill: rowStatusPill(for: chat, status: status),
                symbol: pinned ? "pin.fill" : "bubble.left",
                symbolColor: pinned ? ChatTheme.sidebarAccent : ChatTheme.muted
            )
            .frame(minHeight: isProjectPage ? 58 : 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar-chat-\(chat.id.chat)")
    }

    private func rowPreview(for chat: WorkspaceVisit, snippet: String?) -> String? {
        if let snippet, !snippet.isEmpty { return snippet }
        if let preview = acpModel?.cachedPreview(for: chat.id.chat), !preview.isEmpty { return preview }
        if isCodex && usesMainChat && workspace.isMainChat(chat.id) { return "Main Chat" }
        return nil
    }

    private func rowTimestamp(for chat: WorkspaceVisit) -> Date? {
        if isCodex {
            return workspace.codexChatSummary(for: chat.id)?.updatedAt
        }
        return acpModel?.lastActivityDate(for: chat.id.chat)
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
        } else if isCodex, let summary = workspace.codexChatSummary(for: chat.id) {
            if summary.status == .approval { return .approval }
            if summary.status == .input { return .input }
            if summary.status == .active { return .working(nil) }
        }
        if status == .reply {
            return .done
        }
        return nil
    }

    @ViewBuilder
    private func managementButtons(_ chat: WorkspaceVisit) -> some View {
        CodexChatActionButtons(chat: chat, actions: chatActions) { id in
            openRoute(.init(workspace: agent.id, chat: id))
        }
        FollowUpButton(chat: chat.id, title: chat.title)
    }

    private func loadChats() async {
        loading = true
        failure = nil
        defer { loading = false }
        if isCodex, let endpoint = workspace.codexEndpoint(for: agent.id) {
            let selected = catalog
            let revision = workspace.codexCatalogRevision(for: agent.id)
            let client = endpoint.makeClient()
            do {
                let chats: [CodexChatSummary]
                if let attachedTo { chats = try await client.listAttachedChats(to: attachedTo.id.chat, archived: selected == .archived) }
                else { chats = try await client.listSavedChats(archived: selected == .archived) }
                try Task.checkCancellation()
                if selected == .archived {
                    workspace.rememberCodexArchive(chats, workspaceID: agent.id, revision: revision)
                } else {
                    workspace.rememberCodexCatalog(chats, workspaceID: agent.id, revision: revision)
                    if attachedTo == nil {
                        if usesMainChat, revision == workspace.codexCatalogRevision(for: agent.id), let first = chats.first {
                            workspace.useCodexMainChat(first.id, workspaceID: agent.id)
                        }
                        await workspace.refreshCodexPins(for: agent.id, force: true)
                    }
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            await client.close()
        } else if !isCodex, let model = workspace.agentChatModel(for: agent.id) {
            await model.refreshSessions()
            if !Task.isCancelled { failure = model.listError }
        } else {
            failure = "Unlock this device or pair the remote again."
        }
    }

    private func searchChats(_ request: SearchRequest) async {
        guard isCodex, !request.query.isEmpty, let endpoint = workspace.codexEndpoint(for: agent.id) else { return }
        searchFailure = nil
        let client = endpoint.makeClient()
        do {
            try await Task.sleep(for: .milliseconds(300))
            let archived = request.catalog == .archived
            let result = try await client.searchSavedChats(request.query, archived: archived, attachedTo: attachedTo?.id.chat)
            if !Task.isCancelled, request == searchRequest {
                searchResponse = (request, result)
                let chats = result.map(\.chat)
                if archived { workspace.rememberCodexArchive(chats, workspaceID: agent.id, revision: request.revision) }
                else { workspace.rememberCodexCatalog(chats, workspaceID: agent.id, revision: request.revision) }
            }
        } catch {
            if !Task.isCancelled, request == searchRequest { searchFailure = error.localizedDescription }
        }
        await client.close()
    }

    private func createChat() async {
        defer { creating = false }
        if let attachedTo {
            do {
                if let chat = try await workspace.performCodexChatAction(.link, chat: attachedTo.id), !Task.isCancelled {
                    openRoute(.init(workspace: agent.id, chat: chat.id))
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            return
        }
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
