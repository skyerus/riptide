import RiptideCore
import SwiftUI
import UIKit

struct WorkspaceSidebar: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection
    @State private var showingSearch = false
    @State private var hasActiveFilters = false
    @State private var pairing = false
    @State private var editing = false

    private var inbox: Bool { workspace.sidebarTab == .threads }
    private var showingAgents: Bool { workspace.sidebarTab == .agents }
    private var showingJobs: Bool { workspace.sidebarTab == .jobs }
    private var animation: Animation? {
        reduceMotion || !MoonpoolClock.shared.motion ? nil : .snappy(duration: 0.32)
    }

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 460 || showingSearch || hasActiveFilters || textSize.isAccessibilitySize
            let height = compact ? CGFloat(0) : min(proxy.size.height * 0.37, proxy.size.width * 0.84 - proxy.safeAreaInsets.top)
            ZStack(alignment: .top) {
                if height > 0 {
                    MoonpoolScene(layout: .inbox, working: workspace.threadItems.contains { $0.shelf == .working },
                                  visible: workspace.path.isEmpty && workspace.calls.presentation == nil &&
                                    !workspace.showingSettings && !workspace.showingNewThread && !editing && !pairing)
                        .frame(height: height + proxy.safeAreaInsets.top)
                        .offset(y: -proxy.safeAreaInsets.top)
                        .transition(.opacity)
                }
                VStack(spacing: 0) {
                    if !compact { Color.clear.frame(height: max(0, height - 49)).allowsHitTesting(false) }
                    if compact { header }
                    tabs(compactAction: proxy.size.height < 380 || showingSearch)
                    if inbox {
                        ThreadHomeScreen(showingSearch: $showingSearch, hasActiveFilters: $hasActiveFilters)
                            .id(workspace.inboxReset)
                            .transition(.opacity)
                    } else if showingJobs {
                        WorkspaceJobsView()
                            .frame(maxHeight: .infinity, alignment: .top)
                            .transition(.opacity)
                    } else {
                        AgentGrid().frame(maxHeight: .infinity, alignment: .top)
                            .transition(.opacity)
                    }
                    if !showingSearch && proxy.size.height >= 380 {
                        newChat
                            .padding(.top, 6)
                            .padding(.bottom, 12)
                    }
                }
                if !compact { header }
            }
            .frame(maxWidth: ChatTheme.readingWidth)
            .frame(maxWidth: .infinity)
            .animation(animation, value: compact)
            .animation(animation, value: workspace.sidebarTab)
        }
        .background(ChatTheme.background.ignoresSafeArea())
        .navigationTitle("Riptide")
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $editing) {
            WorkspaceEditor().environment(workspace)
        }
        .sheet(isPresented: $pairing, onDismiss: { workspace.warmAllWorkspaces() }) {
            PairRemoteScreen(store: workspace.remotes)
        }
        .onChange(of: inbox) {
            if !inbox { showingSearch = false; hasActiveFilters = false }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            WorkspaceConnectionHeader(title: "Riptide", status: workspace.connectionStatus,
                                      onTapStatus: { workspace.showingSettings = true })
            Spacer(minLength: 4)
            Button {
                if !inbox { workspace.showSidebar(.threads) }
                showingSearch.toggle()
            } label: {
                Image(systemName: showingSearch ? "xmark" : "magnifyingglass")
                    .contentTransition(.symbolEffect(.replace))
                    .font(.title3)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(showingSearch ? "Hide search and filters" : "Search and filter threads")
            .accessibilityIdentifier("threads-search-toggle")
            Button { workspace.showingSettings = true } label: {
                Image(systemName: "ellipsis").font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("sidebar-settings")
        }
        .buttonStyle(.plain)
        .foregroundStyle(ChatTheme.ink)
        .padding(.leading, 26)
        .padding(.trailing, 13)
        .frame(minHeight: 53)
    }

    private func tabs(compactAction: Bool) -> some View {
        HStack(spacing: textSize.isAccessibilitySize ? 7 : 16) {
            tab(.threads, title: "Inbox", identifier: "sidebar-inbox")
            tab(.agents, title: "Agents", identifier: "sidebar-agents")
            tab(.jobs, title: "Jobs", identifier: "sidebar-jobs")
            Spacer(minLength: 0)
            if inbox {
                Button { showingSearch.toggle() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(hasActiveFilters || showingSearch ? ChatTheme.sidebarAccent : ChatTheme.muted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Filters")
                .accessibilityIdentifier("inbox-filters")
            } else if showingAgents {
                Button { editing = true } label: {
                    Image(systemName: "person.2").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Manage agents")
                .accessibilityIdentifier("edit-roster")
                Button { pairing = true } label: {
                    Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Pair agent")
                .accessibilityIdentifier("agent-grid-pair-remote")
            }
            if compactAction {
                Button { workspace.presentNewThread() } label: {
                    Image(systemName: "square.and.pencil").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("New chat")
                .accessibilityIdentifier("new-thread-compact")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(ChatTheme.ink)
        .padding(.leading, 27)
        .padding(.trailing, 14)
        .padding(.bottom, 8)
        .sensoryFeedback(.selection, trigger: workspace.sidebarTab)
    }

    private func tab(_ tab: WorkspaceTab, title: String, identifier: String) -> some View {
        let selected = workspace.sidebarTab == tab
        let waiting = tab == .threads ? workspace.needsAttentionCount : 0
        return Button {
            if !selected { workspace.showSidebar(tab) }
        } label: {
            Text(title)
                .font(.title2.weight(selected ? .medium : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .tracking(-0.6)
                .foregroundStyle(selected ? ChatTheme.ink : ChatTheme.muted)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .overlay(alignment: .bottomLeading) {
                    if selected {
                        Capsule().fill(ChatTheme.sidebarAccent).frame(width: 23, height: 1.5)
                            .matchedGeometryEffect(id: "page", in: selection)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if waiting > 0 && !selected {
                        Circle().fill(ChatTheme.attention).frame(width: 6, height: 6).offset(x: 8, y: 8)
                    }
                }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
        .accessibilityValue(tab == .threads ? (waiting == 0 ? "All caught up" : "\(waiting) need attention") : "")
    }

    private var newChat: some View {
        Button { workspace.presentNewThread() } label: {
            Label("New chat", systemImage: "plus")
                .font(.callout.weight(.medium))
                .padding(.horizontal, 23)
                .frame(minHeight: 51)
                .foregroundStyle(ChatTheme.ink)
                .chatGlass(in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("new-thread-button")
    }
}

struct SidebarSectionTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ChatTheme.ink)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 4)
    }
}

extension View {
    func sidebarHeaderStyle() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: ChatTheme.gutter, bottom: 0, trailing: ChatTheme.gutter))
    }

    func sidebarRowStyle(divider: Bool = false) -> some View {
        let inset = WorkspaceRow.textInset
        return listRowInsets(EdgeInsets(top: 5, leading: ChatTheme.gutter, bottom: 5, trailing: ChatTheme.gutter))
            .listRowBackground(ChatTheme.background)
            .listRowSeparator(.hidden, edges: .top)
            .listRowSeparator(divider ? .visible : .hidden, edges: .bottom)
            .listRowSeparatorTint(ChatTheme.sidebarDivider, edges: .bottom)
            .alignmentGuide(.listRowSeparatorLeading) { _ in inset }
    }
}

private struct WorkspaceEditor: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false
    @State private var forgetting: RemoteProfile?
    @State private var issue: String?

    private var pins: Binding<[String]> {
        Binding(get: { workspace.demoPins }, set: { workspace.setDemoPins($0) })
    }

    var body: some View {
        let agents = workspace.orderedProfiles.filter { $0.kind != .retiredCodex }
        NavigationStack {
            List {
                Section {
                    Button("Pair remote", systemImage: "plus") { pairing = true }
                        .accessibilityIdentifier("pair-remote")
                    if !workspace.roster.isEmpty && !agents.isEmpty {
                        Toggle("Show demo agents", isOn: Binding(
                            get: { workspace.showDemoAgents }, set: { workspace.setShowDemoAgents($0) }
                        ))
                    }
                    if let issue { Text(issue).font(.footnote).foregroundStyle(ChatTheme.warning) }
                }
                if !agents.isEmpty {
                    Section("Paired agents") {
                        ForEach(agents) { profile in
                            let id = profile.id.uuidString
                            let pinned = workspace.favorites.contains(id)
                            Menu {
                                Button(pinned ? "Unpin agent" : "Pin agent", systemImage: pinned ? "pin.slash" : "pin") {
                                    workspace.toggleFavorite(id)
                                }
                                Button("Copy workspace ID", systemImage: "doc.on.doc") {
                                    UIPasteboard.general.string = id
                                }
                                Button("Forget remote", systemImage: "trash", role: .destructive) { forgetting = profile }
                            } label: {
                                WorkspaceRow(title: profile.name, subtitle: profile.kind.name,
                                             symbol: pinned ? "pin" : "server.rack")
                            }
                        }
                    }
                }
                if !workspace.roster.isEmpty && (agents.isEmpty || workspace.showDemoAgents) {
                    Section {
                        ForEach(pins.wrappedValue, id: \.self) { id in
                            if let agent = workspace.roster.first(where: { $0.target.id == id }) {
                                pinRow(agent.target, pinned: true)
                            }
                        }
                        .onMove { pins.wrappedValue.move(fromOffsets: $0, toOffset: $1) }
                    } header: { Text("Pinned demos") }
                    let remaining = workspace.roster.filter { !pins.wrappedValue.contains($0.target.id) }
                    if !remaining.isEmpty {
                        Section("Available to pin") {
                            ForEach(remaining, id: \.target.id) { model in pinRow(model.target, pinned: false) }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ChatTheme.background)
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Manage agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $pairing) { PairRemoteScreen(store: workspace.remotes) }
            .confirmationDialog("Forget this remote?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
            ), titleVisibility: .visible, presenting: forgetting) { profile in
                Button("Forget", role: .destructive) {
                    do {
                        try workspace.remotes.forget(profile)
                        workspace.forgot(profile.id.uuidString)
                        issue = nil
                    } catch { issue = error.localizedDescription }
                    forgetting = nil
                }
            } message: { _ in
                Text("Riptide removes the connection and its token from this device. Chats on the host stay in place.")
            }
        }
    }

    private func pinRow(_ agent: AgentTarget, pinned: Bool) -> some View {
        HStack {
            Text(agent.name)
            Spacer()
            Button {
                if pinned { pins.wrappedValue.removeAll { $0 == agent.id } }
                else if pins.wrappedValue.count < 4 { pins.wrappedValue.append(agent.id) }
            } label: {
                Image(systemName: pinned ? "pin.slash" : "pin").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!pinned && pins.wrappedValue.count >= 4)
            .accessibilityLabel(pinned ? "Unpin \(agent.name)" : "Pin \(agent.name)")
            .accessibilityIdentifier("\(pinned ? "unpin" : "pin")-\(agent.id)")
        }
    }
}
