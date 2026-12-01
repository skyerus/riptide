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
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachedTo != nil ? "Linked chats" : isCodex ? "Chats" : "Side chats")
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(attachedTo?.title ?? workspace.agent(agent.id)?.name ?? agent.name)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(ChatTheme.surface, in: Circle())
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
                .frame(minHeight: 48)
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
            .frame(minHeight: 48)
            .foregroundStyle(ChatTheme.background)
            .background(isProjectPage ? ChatTheme.sidebarAccent : ChatTheme.ink,
                        in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(creating)
        .accessibilityIdentifier("new-chat")
    }

    private var chatList: some View {
        let results = searchResponse.flatMap { $0.0 == searchRequest ? $0.1 : nil }
        let matches = Dictionary(uniqueKeysWithValues: (results ?? []).map { ($0.id, $0) })
        let matchingRows = displayedChats.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || matches[$0.id.chat] != nil }
        let pinnedIDs = workspace.pinnedCodexChatIDs(for: agent.id) ?? []
        let byID = Dictionary(uniqueKeysWithValues: matchingRows.map { ($0.id.chat, $0) })
        let pinned = catalog == .current && query.isEmpty ? pinnedIDs.compactMap { byID[$0] } : []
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
                    LazyVStack(alignment: .leading, spacing: 16) {
                        catalogIssues.padding(.horizontal, 12)
                        if !pinned.isEmpty {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                Text("Pinned")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(pinned) { chat in
                                    chatRow(chat, status: status[chat.id], pinned: true)
                                }
                            }
                        }
                        if !unpinned.isEmpty {
                            LazyVStack(spacing: 2) {
                                ForEach(unpinned) { chat in
                                    chatRow(chat, status: status[chat.id], snippet: matches[chat.id.chat]?.snippet)
                                }
                            }
                        }
                        catalogPlaceholder(searching: searching, isEmpty: matchingRows.isEmpty)
                            .padding(.horizontal, 12)
                        if agent.id == WorkspaceState.localID, attachedTo == nil, catalog == .current, query.isEmpty {
                            Button("Watch desktop turn", systemImage: "desktopcomputer") { openRoute(.init(workspace: agent.id)) }
                                .font(.subheadline)
                                .frame(minHeight: 44)
                                .padding(.horizontal, 12)
                                .accessibilityIdentifier("watch-desktop-codex")
                        }
                    }
                    .padding(.horizontal, ChatTheme.gutter)
                    .padding(.bottom, 12)
                }
            }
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
            ProgressView(searching ? "Searching chats…" : "Loading chats…")
                .font(.subheadline)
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
                        WorkspaceRow(title: chat.title, subtitle: snippet ?? "", symbol: "archivebox")
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("archived-codex-chat-\(chat.id.chat)")
                } else {
                    chatLink(chat, status: status, snippet: snippet, symbol: pinned ? "pin" : "bubble.left")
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
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Actions for \(chat.title)")
                    .accessibilityIdentifier("codex-chat-row-actions-\(chat.id.chat)")
                }
            }
        } else {
            chatLink(chat, status: status, snippet: nil, symbol: "bubble.left")
                .contextMenu { FollowUpButton(chat: chat.id, title: chat.title) }
        }
    }

    private func chatLink(_ chat: WorkspaceVisit, status: AttentionReason?, snippet: String?, symbol: String) -> some View {
        Button {
            if usesMainChat && workspace.isMainChat(chat.id) { openRoute(.init(workspace: agent.id, opensMainChat: true)) }
            else { openRoute(.init(workspace: agent.id, chat: chat.id.chat)) }
        } label: {
            if isProjectPage {
                WorkspaceRow(title: chat.title, subtitle: snippet ?? rowDetail(for: chat, status: status),
                             symbol: symbol, color: symbol == "pin" ? ChatTheme.sidebarAccent : ChatTheme.muted)
                    .frame(minHeight: 58)
                    .contentShape(Rectangle())
            } else {
                WorkspaceRow(title: chat.title, subtitle: snippet ?? rowDetail(for: chat, status: status), symbol: symbol)
                    .padding(.horizontal, 8)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar-chat-\(chat.id.chat)")
    }

    private func rowDetail(for chat: WorkspaceVisit, status: AttentionReason?) -> String {
        if let status, status != .followUp { return status.title }
        return isCodex && usesMainChat && workspace.isMainChat(chat.id) ? "Main Chat" : ""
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
