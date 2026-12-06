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

    @Environment(WorkspaceState.self) private var workspace
    @Environment(WorkspaceAlerts.self) private var alerts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var selectedAgentID: String?
    @State private var statusFilter: StatusFilter = .all
    @State private var settledExpanded = false
    @State private var settledVisibleCount = ThreadHomeScreen.settledInitialCount

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedQuery.isEmpty
    }

    private var hasActiveFilters: Bool {
        selectedAgentID != nil || statusFilter != .all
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

        List {
            searchBarRow
            filterBarRow

            if allItems.isEmpty {
                noThreadsEmptyState
            } else if filtered.isEmpty {
                filteredEmptyState
            } else {
                shelfSection(title: "Needs you", items: attentionItems, tone: .attention)
                shelfSection(title: "Working", items: workingItems, tone: .working)
                shelfSection(title: "Pinned", items: pinnedItems, tone: .neutral)
                shelfSection(title: "Active", items: activeItems, tone: .neutral)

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
        .listSectionSpacing(8)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: filterResetKey) {
            settledVisibleCount = Self.settledInitialCount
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
                let preview = item.preview ?? ""
                let reason = item.attentionReason?.title ?? ""
                let scored = search.score(
                    title: "\(item.title) \(item.agentName) \(preview)",
                    context: "\(item.agentConnector) \(reason)"
                ) != nil
                if !scored {
                    let matchesRaw = item.title.localizedCaseInsensitiveContains(trimmedQuery)
                        || item.agentName.localizedCaseInsensitiveContains(trimmedQuery)
                        || preview.localizedCaseInsensitiveContains(trimmedQuery)
                    if !matchesRaw { return false }
                }
            }
            return true
        }
    }

    private func matchesStatus(_ item: WorkspaceThreadItem) -> Bool {
        switch statusFilter {
        case .all:
            return true
        case .needsYou:
            return item.shelf == .attention
                || item.attentionReason == .approval
                || item.attentionReason == .input
                || item.status == .approval
                || item.status == .input
        case .working:
            if item.shelf == .working { return true }
            if let status = item.status, case .working = status { return true }
            return false
        case .pinned:
            return item.isPinned || item.shelf == .pinned
        }
    }

    private var searchBarRow: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
                .accessibilityHidden(true)
            TextField(
                "Search threads",
                text: $query,
                prompt: Text("Search threads").foregroundStyle(ChatTheme.muted)
            )
            .font(.subheadline)
            .foregroundStyle(ChatTheme.ink)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .submitLabel(.search)
            .accessibilityIdentifier("threads-search")

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("threads-search-clear")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .listRowInsets(EdgeInsets(top: 2, leading: ChatTheme.gutter, bottom: 6, trailing: ChatTheme.gutter))
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
    }

    private var filterBarRow: some View {
        ThreadListFilters(
            agents: filterAgents,
            selectedAgentID: selectedAgentID,
            selectedAgentName: selectedAgentName,
            statusFilter: statusFilter,
            hasActiveFilters: hasActiveFilters,
            onSelectAgent: { selectedAgentID = $0 },
            onSelectStatus: { statusFilter = $0 },
            onReset: {
                selectedAgentID = nil
                statusFilter = .all
            }
        )
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 6, trailing: 0))
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func shelfSection(
        title: String,
        items: [WorkspaceThreadItem],
        tone: ThreadShelfHeader.Tone
    ) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    threadRow(item, showDivider: item.id != items.last?.id)
                }
            } header: {
                ThreadShelfHeader(title: title, count: items.count, tone: tone)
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
                    threadRow(item, showDivider: item.id != visibleItems.last?.id || remainingCount > 0)
                }
                if remainingCount > 0 {
                    let nextBatch = min(remainingCount, Self.settledPageCount)
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            settledVisibleCount += Self.settledPageCount
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .accessibilityHidden(true)
                            Text("Show \(nextBatch) more")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                            Spacer(minLength: 0)
                            Text("\(remainingCount) remaining")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(ChatTheme.muted.opacity(0.75))
                        }
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show \(nextBatch) more settled threads")
                    .accessibilityIdentifier("settled-show-more")
                    .listRowInsets(EdgeInsets(top: 2, leading: ChatTheme.gutter, bottom: 6, trailing: ChatTheme.gutter))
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
                HStack(spacing: 8) {
                    Text("Settled · \(totalCount)")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ChatTheme.muted)
                        .monospacedDigit()
                    Rectangle()
                        .fill(ChatTheme.sidebarDivider)
                        .frame(height: 0.5)
                        .accessibilityHidden(true)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChatTheme.muted)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 6)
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

    private func threadRow(_ item: WorkspaceThreadItem, showDivider: Bool) -> some View {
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
        .listRowInsets(EdgeInsets(top: 8, leading: ChatTheme.gutter, bottom: 8, trailing: ChatTheme.gutter))
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden, edges: .top)
        .listRowSeparator(showDivider ? .visible : .hidden, edges: .bottom)
        .listRowSeparatorTint(ChatTheme.sidebarDivider, edges: .bottom)
        .alignmentGuide(.listRowSeparatorLeading) { _ in ThreadHomeRow.textInset }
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
        VStack(spacing: 14) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .accessibilityHidden(true)
            VStack(spacing: 5) {
                Text("No threads yet")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                Text("Start a thread with any paired agent to see live progress, approvals, and replies here.")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }
            Button {
                workspace.presentNewThread()
            } label: {
                Label("Start a thread", systemImage: "square.and.pencil")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.background)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(ChatTheme.sidebarAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityIdentifier("start-first-thread")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, ChatTheme.gutter)
        .listRowInsets(EdgeInsets())
        .listRowBackground(ChatTheme.background)
        .listRowSeparator(.hidden)
    }

    private var filteredEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: isSearching ? "magnifyingglass" : "line.3.horizontal.decrease.circle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(ChatTheme.muted)
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text("No matching threads")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                Text(isSearching
                     ? "No threads match “\(trimmedQuery)” with the current filters."
                     : "No threads match the selected filters.")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            Button {
                query = ""
                selectedAgentID = nil
                statusFilter = .all
            } label: {
                Text("Reset filters")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(ChatTheme.sidebarAccent.opacity(0.35), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
            .accessibilityIdentifier("reset-thread-filters")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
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
    let hasActiveFilters: Bool
    let onSelectAgent: (String?) -> Void
    let onSelectStatus: (ThreadHomeScreen.StatusFilter) -> Void
    let onReset: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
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
                        title: selectedAgentName ?? "All agents",
                        active: selectedAgentID != nil
                    )
                }
                .accessibilityLabel("Filter threads by agent")
                .accessibilityValue(selectedAgentName ?? "All agents")
                .accessibilityIdentifier("thread-filter-agent")

                Menu {
                    ForEach(ThreadHomeScreen.StatusFilter.allCases) { option in
                        Button {
                            onSelectStatus(option)
                        } label: {
                            if statusFilter == option {
                                Label(option.rawValue, systemImage: "checkmark")
                            } else {
                                Text(option.rawValue)
                            }
                        }
                    }
                } label: {
                    FilterPillLabel(
                        title: statusFilter.rawValue,
                        active: statusFilter != .all
                    )
                }
                .accessibilityLabel("Filter threads by status")
                .accessibilityValue(statusFilter.rawValue)
                .accessibilityIdentifier("thread-filter-status")

                if hasActiveFilters {
                    Button(action: onReset) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(ChatTheme.muted)
                            .frame(width: 32, height: 32)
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

private struct FilterPillLabel: View {
    let title: String
    let active: Bool

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(active ? ChatTheme.sidebarAccent : ChatTheme.muted)
                .accessibilityHidden(true)
        }
        .foregroundStyle(active ? ChatTheme.sidebarAccent : ChatTheme.ink)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 32)
        .background(
            active ? ChatTheme.sidebarAccent.opacity(0.14) : ChatTheme.surface,
            in: Capsule()
        )
        .overlay {
            Capsule()
                .strokeBorder(
                    active ? ChatTheme.sidebarAccent.opacity(0.55) : ChatTheme.border,
                    lineWidth: active ? 1 : 0.5
                )
                .allowsHitTesting(false)
        }
        .contentShape(Capsule())
    }
}

private struct ThreadShelfHeader: View {
    enum Tone {
        case attention
        case working
        case neutral
    }

    let title: String
    let count: Int
    let tone: Tone

    var body: some View {
        HStack(spacing: 7) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(titleColor)
                .accessibilityAddTraits(.isHeader)
            if tone == .attention || tone == .working {
                Text("\(count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(badgeForeground)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(badgeBackground, in: Capsule())
            } else {
                Text("\(count)")
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(ChatTheme.muted.opacity(0.75))
            }
            Rectangle()
                .fill(ChatTheme.sidebarDivider)
                .frame(height: 0.5)
                .accessibilityHidden(true)
        }
        .textCase(nil)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    private var titleColor: Color {
        switch tone {
        case .attention: ChatTheme.attention
        case .working: ChatTheme.ink
        case .neutral: ChatTheme.muted
        }
    }

    private var badgeForeground: Color {
        switch tone {
        case .attention: ChatTheme.attention
        case .working: ChatTheme.sidebarAccent
        case .neutral: ChatTheme.muted
        }
    }

    private var badgeBackground: Color {
        switch tone {
        case .attention: ChatTheme.attention.opacity(0.16)
        case .working: ChatTheme.sidebarAccent.opacity(0.14)
        case .neutral: ChatTheme.surface
        }
    }
}

private struct ThreadHomeRow: View {
    static let avatarSize: CGFloat = 36
    static let spacing: CGFloat = 12
    static let textInset: CGFloat = avatarSize + spacing

    let item: WorkspaceThreadItem
    let agent: WorkspaceAgent

    private var primaryTitle: String {
        item.isMainChat ? item.agentName : item.title
    }

    private var metadataLine: String {
        let contextLabel = item.isMainChat ? "Main Chat" : item.agentName
        if let preview = item.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return "\(contextLabel) · \(preview)"
        }
        return contextLabel
    }

    var body: some View {
        HStack(alignment: .center, spacing: Self.spacing) {
            AgentAvatar(agent: agent, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    avatarBadge
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(primaryTitle)
                        .font(.body.weight(item.isSettled ? .medium : .semibold))
                        .foregroundStyle(item.isSettled ? ChatTheme.ink.opacity(0.74) : ChatTheme.ink)
                        .lineLimit(1)
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ChatTheme.attention)
                            .accessibilityHidden(true)
                    }
                }

                Text(metadataLine)
                    .font(.footnote)
                    .foregroundStyle(item.isSettled ? ChatTheme.muted.opacity(0.8) : ChatTheme.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 4) {
                if let lastActivityAt = item.lastActivityAt {
                    RelativeActivityLabel(date: lastActivityAt)
                }
                if let status = item.status {
                    ThreadStatusPill(kind: status)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var avatarBadge: some View {
        if item.hasUnread {
            Circle()
                .fill(ChatTheme.sidebarAccent)
                .frame(width: 9, height: 9)
                .padding(2)
                .background(ChatTheme.background, in: Circle())
                .offset(x: 2, y: 2)
                .accessibilityLabel("Unread")
        } else {
            ConnectionStatusDot(status: item.connectionStatus, size: 8)
                .padding(2)
                .background(ChatTheme.background, in: Circle())
                .offset(x: 2, y: 2)
        }
    }
}

private struct RelativeActivityLabel: View {
    let date: Date

    var body: some View {
        TimelineView(.everyMinute) { timeline in
            Text(Self.shortRelative(from: date, to: timeline.date))
                .font(.caption2.monospacedDigit())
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
        let days = hours / 24
        if days < 7 { return "\(days)d" }
        let weeks = days / 7
        if weeks < 5 { return "\(weeks)w" }
        if days < 365 {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return "\(days / 365)y"
    }
}
