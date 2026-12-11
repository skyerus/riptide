import RiptideCore
import SwiftUI
import UIKit

struct ThreadHomeScreen: View {
    private static let settledInitialCount = 6
    private static let settledPageCount = 12

    fileprivate enum StatusFilter: String, CaseIterable, Identifiable, Sendable {
        case all = "All"
        case needsYou = "Needs you"
        case working = "Working"
        case pinned = "Pinned"

        var id: String { rawValue }
    }

    fileprivate struct FilterAgentOption: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
    }

    private struct FilterResetKey: Equatable, Sendable {
        let agentID: String?
        let status: StatusFilter
        let query: String
    }

    @Binding var showingSearch: Bool
    @Binding var hasActiveFilters: Bool

    @Environment(WorkspaceState.self) private var workspace
    @Environment(WorkspaceAlerts.self) private var alerts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var selectedAgentID: String?
    @State private var statusFilter: StatusFilter = .all
    @State private var settledExpanded = false
    @State private var settledVisibleCount = ThreadHomeScreen.settledInitialCount

    init(
        showingSearch: Binding<Bool> = .constant(false),
        hasActiveFilters: Binding<Bool> = .constant(false)
    ) {
        _showingSearch = showingSearch
        _hasActiveFilters = hasActiveFilters
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedQuery.isEmpty
    }

    private var filtersActive: Bool {
        selectedAgentID != nil || statusFilter != .all
    }

    private var showsFilterControls: Bool {
        showingSearch || filtersActive || isSearching
    }

    private var filterResetKey: FilterResetKey {
        FilterResetKey(agentID: selectedAgentID, status: statusFilter, query: trimmedQuery)
    }

    private var filterAgents: [FilterAgentOption] {
        var seen = Set<String>()
        var options: [FilterAgentOption] = []
        for agent in workspace.rosterAgents() {
            if seen.insert(agent.id).inserted {
                options.append(FilterAgentOption(id: agent.id, name: agent.name))
            }
        }
        for item in workspace.threadItems {
            if seen.insert(item.id.workspace).inserted {
                options.append(FilterAgentOption(id: item.id.workspace, name: item.agentName))
            }
        }
        return options
    }

    private var selectedAgentName: String? {
        guard let selectedAgentID else { return nil }
        return filterAgents.first(where: { $0.id == selectedAgentID })?.name
            ?? workspace.agent(selectedAgentID)?.name
    }

    var body: some View {
        let allItems = workspace.threadItems
        let search = WorkspaceSearch(trimmedQuery)
        let filtered = filteredItems(from: allItems, search: search)

        let attentionItems = filtered.filter { $0.shelf == .attention }
        let workingItems = filtered.filter { $0.shelf == .working }
        let pinnedItems = filtered.filter { $0.shelf == .pinned }
        let activeItems = filtered.filter { $0.shelf == .active }
        let settledItems = filtered.filter { $0.shelf == .settled }

        let showsSettledRows = settledExpanded || isSearching
        let visibleSettled = showsSettledRows ? Array(settledItems.prefix(settledVisibleCount)) : []
        let remainingSettled = max(0, settledItems.count - visibleSettled.count)

        let agentScopedItems = allItems.filter { item in
            guard let selectedAgentID else { return true }
            return item.id.workspace == selectedAgentID
        }
        let needsCount = agentScopedItems.count { isNeedsYou($0) }
        let workingCount = agentScopedItems.count { isWorking($0) }
        let pinnedCount = agentScopedItems.count { $0.isPinned || $0.shelf == .pinned }

        let firstShelf: WorkspaceThreadItem.Shelf? = {
            if !attentionItems.isEmpty { return .attention }
            if !workingItems.isEmpty { return .working }
            if !pinnedItems.isEmpty { return .pinned }
            if !activeItems.isEmpty { return .active }
            return nil
        }()

        List {
            if showsFilterControls {
                searchBarRow
                filterBarRow(needsCount: needsCount, workingCount: workingCount, pinnedCount: pinnedCount)
            }

            if allItems.isEmpty {
                noThreadsEmptyState
            } else if filtered.isEmpty {
                filteredEmptyState
            } else {
                shelfSection(
                    title: "Needs you",
                    items: attentionItems,
                    tone: .attention,
                    isFirst: firstShelf == .attention
                )
                shelfSection(
                    title: "Working",
                    items: workingItems,
                    tone: .working,
                    isFirst: firstShelf == .working
                )
                shelfSection(
                    title: "Pinned",
                    items: pinnedItems,
                    tone: .pinned,
                    isFirst: firstShelf == .pinned
                )
                shelfSection(
                    title: "Active",
                    items: activeItems,
                    tone: .neutral,
                    isFirst: firstShelf == .active
                )

                if !settledItems.isEmpty {
                    settledSection(
                        totalCount: settledItems.count,
                        expanded: showsSettledRows,
                        visibleItems: visibleSettled,
                        remainingCount: remainingSettled
                    )
                }
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(12)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: filterResetKey) {
            settledVisibleCount = Self.settledInitialCount
            hasActiveFilters = filtersActive || isSearching
        }
        .onChange(of: showingSearch) { _, visible in
            if visible {
                searchFocused = true
            } else {
                searchFocused = false
                if !filtersActive && !isSearching {
                    query = ""
                }
            }
        }
        .refreshable {
            if let entries = await alerts.relayInbox() {
                workspace.updateRelayInbox(entries)
            } else {
                workspace.expireRelayInbox()
            }
            workspace.reconnectAllWorkspaces()
            await workspace.loadSearchCatalog()
        }
        .accessibilityIdentifier("thread-home-list")
    }

    private func filteredItems(from items: [WorkspaceThreadItem], search: WorkspaceSearch) -> [WorkspaceThreadItem] {
        items.filter { item in
            if let selectedAgentID, item.id.workspace != selectedAgentID {
                return false
            }
            if !matchesStatus(item) {
                return false
            }
            if !search.isEmpty {
                let activityTitle = item.activityTitle ?? ""
                let preview = item.preview ?? ""
                let reason = item.attentionReason?.title ?? ""
                let scored = search.score(
                    title: "\(item.title) \(item.agentName) \(activityTitle) \(preview)",
                    context: "\(item.agentConnector) \(reason)"
                ) != nil
                if !scored {
                    let matchesRaw = item.title.localizedCaseInsensitiveContains(trimmedQuery)
                        || item.agentName.localizedCaseInsensitiveContains(trimmedQuery)
                        || activityTitle.localizedCaseInsensitiveContains(trimmedQuery)
                        || preview.localizedCaseInsensitiveContains(trimmedQuery)
                    if !matchesRaw { return false }
                }
            }
            return true
        }
    }

    private func isNeedsYou(_ item: WorkspaceThreadItem) -> Bool {
        item.shelf == .attention
            || item.attentionReason == .approval
            || item.attentionReason == .input
            || item.status == .approval
            || item.status == .input
    }

    private func isWorking(_ item: WorkspaceThreadItem) -> Bool {
        if item.shelf == .working { return true }
        if let status = item.status, case .working = status { return true }
        return false
    }

    private func matchesStatus(_ item: WorkspaceThreadItem) -> Bool {
        switch statusFilter {
        case .all:
            return true
        case .needsYou:
            return isNeedsYou(item)
        case .working:
            return isWorking(item)
        case .pinned:
            return item.isPinned || item.shelf == .pinned
        }
    }

    private var searchBarRow: some View {
        HStack(spacing: 10) {
            RiptideIcon(glyph: .search, size: 15, weight: 1.55)
                .foregroundStyle(ChatTheme.muted)
            TextField(
                "Search threads",
                text: $query,
                prompt: Text("Search").foregroundStyle(ChatTheme.muted)
            )
            .font(.subheadline)
            .foregroundStyle(ChatTheme.ink)
            .focused($searchFocused)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .submitLabel(.search)
            .accessibilityIdentifier("threads-search")

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(ChatTheme.muted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("threads-search-clear")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .background(ChatTheme.surface, in: Capsule())
        .listRowInsets(EdgeInsets(top: 2, leading: ChatTheme.gutter, bottom: 8, trailing: ChatTheme.gutter))
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
    }

    private func filterBarRow(needsCount: Int, workingCount: Int, pinnedCount: Int) -> some View {
        ThreadListFilters(
            agents: filterAgents,
            selectedAgentID: selectedAgentID,
            selectedAgentName: selectedAgentName,
            statusFilter: statusFilter,
            needsCount: needsCount,
            workingCount: workingCount,
            pinnedCount: pinnedCount,
            hasActiveFilters: filtersActive,
            onSelectAgent: { selectedAgentID = $0 },
            onSelectStatus: { statusFilter = $0 },
            onReset: {
                selectedAgentID = nil
                statusFilter = .all
                query = ""
            }
        )
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 10, trailing: 0))
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func shelfSection(
        title: String,
        items: [WorkspaceThreadItem],
        tone: ThreadShelfHeader.Tone,
        isFirst: Bool
    ) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    threadRow(item)
                }
            } header: {
                ThreadShelfHeader(title: title, tone: tone, isFirst: isFirst)
                    .sidebarHeaderStyle()
            }
            .listSectionSeparator(.hidden)
        }
    }

    private func settledSection(
        totalCount: Int,
        expanded: Bool,
        visibleItems: [WorkspaceThreadItem],
        remainingCount: Int
    ) -> some View {
        Section {
            if expanded {
                ForEach(visibleItems) { item in
                    threadRow(item)
                }
                if remainingCount > 0 {
                    let nextBatch = min(remainingCount, Self.settledPageCount)
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            settledVisibleCount += Self.settledPageCount
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Show \(nextBatch) more")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                            Spacer(minLength: 0)
                            Text("\(remainingCount) remaining")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(ChatTheme.muted.opacity(0.65))
                        }
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show \(nextBatch) more settled threads")
                    .accessibilityIdentifier("settled-show-more")
                    .listRowInsets(EdgeInsets(top: 4, leading: ChatTheme.gutter, bottom: 8, trailing: ChatTheme.gutter))
                    .listRowBackground(ChatTheme.background)
                    .listRowSeparator(.hidden)
                }
            }
        } header: {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    settledExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Settled")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                    Text("\(totalCount)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(ChatTheme.muted.opacity(0.6))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ChatTheme.muted.opacity(0.65))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .padding(.top, 14)
                .padding(.bottom, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .textCase(nil)
            .accessibilityLabel("Settled, \(totalCount) threads")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Collapses settled threads" : "Expands settled threads")
            .accessibilityIdentifier("settled-shelf-toggle")
            .sidebarHeaderStyle()
        }
        .listSectionSeparator(.hidden)
    }

    private func threadRow(_ item: WorkspaceThreadItem) -> some View {
        let agent = workspace.agent(item.id.workspace) ?? WorkspaceAgent(
            id: item.id.workspace,
            name: item.agentName,
            connector: item.agentConnector,
            symbol: item.agentSymbol
        )
        return Button {
            workspace.open(item.id.workspace, chat: item.id.chat)
        } label: {
            ThreadHomeRow(item: item, agent: agent)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("thread-row-\(item.id.workspace)-\(item.id.chat)")
        .listRowInsets(EdgeInsets(
            top: 10,
            leading: ChatTheme.gutter,
            bottom: 10,
            trailing: ChatTheme.gutter
        ))
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if item.isSettled {
                Button {
                    workspace.setSettledThread(item.id, settled: false)
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .tint(ChatTheme.muted)
            } else {
                Button {
                    workspace.setSettledThread(item.id, settled: true)
                } label: {
                    Label("Settle", systemImage: "checkmark.circle")
                }
                .tint(ChatTheme.sidebarAccent)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                workspace.togglePinnedThread(item.id)
            } label: {
                Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
            }
            .tint(ChatTheme.attention)
        }
        .contextMenu {
            Button("Open chat", systemImage: "bubble.left") {
                workspace.open(item.id.workspace, chat: item.id.chat)
            }
            Button(
                item.isPinned ? "Unpin thread" : "Pin thread",
                systemImage: item.isPinned ? "pin.slash" : "pin"
            ) {
                workspace.togglePinnedThread(item.id)
            }
            Button(
                item.isSettled ? "Move to Active" : "Settle",
                systemImage: item.isSettled ? "arrow.uturn.backward" : "checkmark.circle"
            ) {
                workspace.toggleSettledThread(item.id)
            }
            Divider()
            Button("New side chat with \(item.agentName)", systemImage: "square.and.pencil") {
                workspace.presentNewThread(workspaceID: item.id.workspace)
            }
            Button("Copy thread ID", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = item.id.chat
            }
        }
    }

    private var noThreadsEmptyState: some View {
        VStack(spacing: 18) {
            RiptideBrandMark(size: 28, color: ChatTheme.sidebarAccent)
            VStack(spacing: 6) {
                Text("No threads yet")
                    .font(.headline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                Text("Start a thread with any paired agent.")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
                    .multilineTextAlignment(.center)
            }
            Button {
                workspace.presentNewThread()
            } label: {
                HStack(spacing: 7) {
                    RiptideIcon(glyph: .compose, size: 15, weight: 1.75)
                    Text("Start a thread")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(ChatTheme.background)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(ChatTheme.sidebarAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityIdentifier("start-first-thread")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 72)
        .padding(.horizontal, ChatTheme.gutter)
        .listRowInsets(EdgeInsets())
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
    }

    private var filteredEmptyState: some View {
        VStack(spacing: 14) {
            Text(isSearching
                 ? "No threads match “\(trimmedQuery)”"
                 : "No matching threads")
                .font(.subheadline)
                .foregroundStyle(ChatTheme.muted)
                .multilineTextAlignment(.center)
            Button {
                query = ""
                selectedAgentID = nil
                statusFilter = .all
            } label: {
                Text("Reset filters")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(ChatTheme.surface, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reset-thread-filters")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
        .padding(.horizontal, ChatTheme.gutter)
        .listRowInsets(EdgeInsets())
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
    }
}

private struct ThreadListFilters: View {
    let agents: [ThreadHomeScreen.FilterAgentOption]
    let selectedAgentID: String?
    let selectedAgentName: String?
    let statusFilter: ThreadHomeScreen.StatusFilter
    let needsCount: Int
    let workingCount: Int
    let pinnedCount: Int
    let hasActiveFilters: Bool
    let onSelectAgent: (String?) -> Void
    let onSelectStatus: (ThreadHomeScreen.StatusFilter) -> Void
    let onReset: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                StatusChipButton(
                    title: "All",
                    active: statusFilter == .all,
                    tint: ChatTheme.ink
                ) {
                    onSelectStatus(.all)
                }
                .accessibilityIdentifier("thread-filter-status-all")

                StatusChipButton(
                    title: needsCount > 0 ? "Needs you · \(needsCount)" : "Needs you",
                    active: statusFilter == .needsYou,
                    tint: ChatTheme.attention
                ) {
                    onSelectStatus(statusFilter == .needsYou ? .all : .needsYou)
                }
                .accessibilityIdentifier("thread-filter-status-needs")

                StatusChipButton(
                    title: workingCount > 0 ? "Working · \(workingCount)" : "Working",
                    active: statusFilter == .working,
                    tint: ChatTheme.sidebarAccent
                ) {
                    onSelectStatus(statusFilter == .working ? .all : .working)
                }
                .accessibilityIdentifier("thread-filter-status-working")

                if pinnedCount > 0 || statusFilter == .pinned {
                    StatusChipButton(
                        title: pinnedCount > 0 ? "Pinned · \(pinnedCount)" : "Pinned",
                        active: statusFilter == .pinned,
                        tint: ChatTheme.ink
                    ) {
                        onSelectStatus(statusFilter == .pinned ? .all : .pinned)
                    }
                    .accessibilityIdentifier("thread-filter-status-pinned")
                }

                Menu {
                    Button {
                        onSelectAgent(nil)
                    } label: {
                        if selectedAgentID == nil {
                            Label("All agents", systemImage: "checkmark")
                        } else {
                            Text("All agents")
                        }
                    }
                    if !agents.isEmpty {
                        Divider()
                        ForEach(agents) { agent in
                            Button {
                                onSelectAgent(agent.id)
                            } label: {
                                if selectedAgentID == agent.id {
                                    Label(agent.name, systemImage: "checkmark")
                                } else {
                                    Text(agent.name)
                                }
                            }
                        }
                    }
                } label: {
                    FilterPillLabel(
                        title: selectedAgentName ?? "Agent",
                        active: selectedAgentID != nil
                    )
                }
                .accessibilityLabel("Filter threads by agent")
                .accessibilityValue(selectedAgentName ?? "All agents")
                .accessibilityIdentifier("thread-filter-agent")

                if hasActiveFilters {
                    Button(action: onReset) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(ChatTheme.muted)
                            .frame(width: 28, height: 28)
                            .background(ChatTheme.surface, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filters")
                    .accessibilityIdentifier("thread-filter-clear")
                }
            }
            .padding(.horizontal, ChatTheme.gutter)
            .padding(.vertical, 2)
        }
    }
}

private struct StatusChipButton: View {
    let title: String
    let active: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(active ? tint : ChatTheme.muted)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(
                    active ? ChatTheme.surface : Color.clear,
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct FilterPillLabel: View {
    let title: String
    let active: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(active ? ChatTheme.ink : ChatTheme.muted)
        }
        .foregroundStyle(active ? ChatTheme.ink : ChatTheme.muted)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 32)
        .background(
            active ? ChatTheme.surface : Color.clear,
            in: Capsule()
        )
        .contentShape(Capsule())
    }
}

private struct ThreadShelfHeader: View {
    enum Tone {
        case attention
        case working
        case pinned
        case neutral
    }

    let title: String
    let tone: Tone
    let isFirst: Bool

    var body: some View {
        HStack(spacing: 5) {
            if tone == .pinned {
                RiptideIcon(glyph: .pin, size: 11, weight: 1.6)
                    .foregroundStyle(ChatTheme.attention)
            }
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(titleColor)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .textCase(nil)
        .padding(.top, isFirst ? 6 : 16)
        .padding(.bottom, 4)
    }

    private var titleColor: Color {
        switch tone {
        case .attention, .working, .pinned, .neutral: ChatTheme.muted
        }
    }
}

private struct ThreadHomeRow: View {
    static let avatarSize: CGFloat = 44
    static let spacing: CGFloat = 14

    let item: WorkspaceThreadItem
    let agent: WorkspaceAgent

    private var isApprovalOrInput: Bool {
        item.status == .approval || item.status == .input
            || item.attentionReason == .approval || item.attentionReason == .input
    }

    private var isOffline: Bool {
        if case .offline = item.connectionStatus { return true }
        return false
    }

    private var primaryTitle: String {
        item.isMainChat ? item.agentName : item.title
    }

    private var subtitleLine: String? {
        if item.isMainChat,
           let activityTitle = item.activityTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !activityTitle.isEmpty {
            return activityTitle
        }
        if let preview = item.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return preview
        }
        return item.isMainChat ? nil : item.agentName
    }

    private var statusTag: (text: String, color: Color)? {
        switch item.status {
        case .approval:
            return ("Approval", ChatTheme.attention)
        case .input:
            return ("Input", ChatTheme.attention)
        case .working:
            return ("Working", ChatTheme.sidebarAccent)
        case .queued(let count):
            return ("\(count) queued", ChatTheme.muted)
        case .offline:
            return ("Offline", ChatTheme.muted)
        case .failed:
            return ("Failed", ChatTheme.warning)
        case .reconnecting:
            return ("Reconnecting", ChatTheme.attention)
        case .connecting, .done, .none:
            return nil
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: Self.spacing) {
            AgentAvatar(agent: agent, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    avatarBadge
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(primaryTitle)
                        .font(.body.weight(item.isSettled ? .regular : .medium))
                        .foregroundStyle(item.isSettled ? ChatTheme.ink.opacity(0.68) : ChatTheme.ink)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    HStack(spacing: 5) {
                        if let statusTag {
                            Text(statusTag.text)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(statusTag.color)
                                .lineLimit(1)
                        }
                        if let lastActivityAt = item.lastActivityAt {
                            if statusTag != nil {
                                Text("·")
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted.opacity(0.6))
                                    .accessibilityHidden(true)
                            }
                            RelativeActivityLabel(date: lastActivityAt)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                if let subtitleLine {
                    Text(subtitleLine)
                        .font(.subheadline)
                        .foregroundStyle(item.isSettled ? ChatTheme.muted.opacity(0.65) : ChatTheme.muted)
                        .lineSpacing(1.5)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 54)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var avatarBadge: some View {
        if isApprovalOrInput {
            Circle()
                .fill(ChatTheme.attention)
                .frame(width: 9, height: 9)
                .padding(2.5)
                .background(ChatTheme.background, in: Circle())
                .offset(x: 2, y: 2)
                .accessibilityLabel("Needs approval")
        } else if item.hasUnread {
            Circle()
                .fill(ChatTheme.sidebarAccent)
                .frame(width: 9, height: 9)
                .padding(2.5)
                .background(ChatTheme.background, in: Circle())
                .offset(x: 2, y: 2)
                .accessibilityLabel("Unread")
        } else if isOffline {
            Circle()
                .fill(ChatTheme.muted.opacity(0.65))
                .frame(width: 8, height: 8)
                .padding(2.5)
                .background(ChatTheme.background, in: Circle())
                .offset(x: 2, y: 2)
                .accessibilityLabel("Offline")
        }
    }
}

private struct RelativeActivityLabel: View {
    let date: Date

    var body: some View {
        TimelineView(.everyMinute) { timeline in
            Text(Self.shortRelative(from: date, to: timeline.date))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(ChatTheme.muted)
                .lineLimit(1)
        }
    }

    private nonisolated static func shortRelative(from date: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let calendar = Calendar.current
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let days = hours / 24
        if days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        if days < 365 {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return "\(days / 365)y"
    }
}
