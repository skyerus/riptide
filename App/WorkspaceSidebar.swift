import RiptideCore
import SwiftUI
import UIKit

struct WorkspaceSidebar: View {
    @Environment(WorkspaceState.self) private var workspace
    @State private var editing = false
    @State private var creatingGroup = false

    private var headerTitle: String {
        switch workspace.sidebarTab {
        case .threads: "Threads"
        case .agents: "Agents"
        case .groups: "Group chats"
        case .settings: "Settings"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    WorkspaceTabBar(selected: workspace.sidebarTab)
                }
        }
        .frame(maxWidth: ChatTheme.readingWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ChatTheme.background.ignoresSafeArea())
        .navigationTitle("Workspaces")
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $editing) { WorkspaceEditor().environment(workspace) }
    }

    @ViewBuilder
    private var content: some View {
        switch workspace.sidebarTab {
        case .threads:
            ThreadHomeScreen().id(workspace.inboxReset)
        case .agents:
            AgentGrid()
        case .groups:
            HermesGroupCatalog(sources: workspace.hermesGroupSources, creating: $creatingGroup)
        case .settings:
            SettingsScreen()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 4) {
            if workspace.sidebarTab == .settings {
                Text(headerTitle)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("sidebar-heading")
            } else {
                WorkspaceConnectionHeader(
                    title: headerTitle,
                    subtitle: nil,
                    status: workspace.connectionStatus,
                    onTapStatus: { workspace.showSidebar(.settings) }
                )
            }
            Spacer(minLength: 6)
            trailingActions
        }
        .frame(minHeight: 44)
        .foregroundStyle(ChatTheme.ink)
        .padding(.leading, ChatTheme.gutter)
        .padding(.trailing, ChatTheme.gutter - 4)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var trailingActions: some View {
        switch workspace.sidebarTab {
        case .threads:
            sidebarAction("Notification settings", symbol: "bell") {
                workspace.showingAlerts = true
            }
            .accessibilityIdentifier("inbox-notifications")
            sidebarAction("New thread", symbol: "square.and.pencil", accent: true) {
                workspace.presentNewThread()
            }
            .accessibilityIdentifier("new-thread-button")
        case .agents:
            sidebarAction("New thread", symbol: "square.and.pencil") {
                workspace.presentNewThread()
            }
            .accessibilityIdentifier("new-thread-button")
            sidebarAction("Manage agents", symbol: "plus") {
                editing = true
            }
            .accessibilityIdentifier("edit-roster")
        case .groups:
            if !workspace.hermesGroupSources.isEmpty {
                sidebarAction("New group chat", symbol: "plus") {
                    creatingGroup = true
                }
                .accessibilityIdentifier("new-hermes-group")
            }
        case .settings:
            if !workspace.connectionStatus.isConnected {
                Button {
                    workspace.reconnectAllWorkspaces()
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(minHeight: 34)
                        .background(ChatTheme.sidebarAccent.opacity(0.14), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(ChatTheme.sidebarAccent.opacity(0.35), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reconnect all workspaces")
                .accessibilityIdentifier("settings-reconnect")
            }
        }
    }

    private func sidebarAction(
        _ title: String,
        symbol: String,
        accent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent ? ChatTheme.sidebarAccent : ChatTheme.ink)
                .frame(width: 34, height: 34)
                .background(
                    accent ? ChatTheme.sidebarAccent.opacity(0.14) : ChatTheme.surface,
                    in: Circle()
                )
                .overlay {
                    Circle()
                        .strokeBorder(
                            accent ? ChatTheme.sidebarAccent.opacity(0.35) : ChatTheme.border,
                            lineWidth: 0.5
                        )
                        .allowsHitTesting(false)
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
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
        listRowInsets(EdgeInsets(top: 5, leading: ChatTheme.gutter, bottom: 5, trailing: ChatTheme.gutter))
            .listRowBackground(ChatTheme.background)
            .listRowSeparator(.hidden, edges: .top)
            .listRowSeparator(divider ? .visible : .hidden, edges: .bottom)
            .listRowSeparatorTint(ChatTheme.sidebarDivider, edges: .bottom)
            .alignmentGuide(.listRowSeparatorLeading) { _ in WorkspaceRow.textInset }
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
                Image(systemName: pinned ? "pin.slash" : "pin").frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .disabled(!pinned && pins.wrappedValue.count >= 4)
            .accessibilityLabel(pinned ? "Unpin \(agent.name)" : "Pin \(agent.name)")
            .accessibilityIdentifier("\(pinned ? "unpin" : "pin")-\(agent.id)")
        }
    }
}
