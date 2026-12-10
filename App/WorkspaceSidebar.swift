import RiptideCore
import SwiftUI
import UIKit

struct WorkspaceSidebar: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editing = false
    @State private var showingSearch = false
    @State private var hasActiveFilters = false

    private var topWashColor: Color? {
        let attentionItems = workspace.threadItems.filter { $0.shelf == .attention }
        if !workspace.approvalIDs.isEmpty
            || attentionItems.contains(where: {
                $0.status == .approval || $0.status == .input
                    || $0.attentionReason == .approval || $0.attentionReason == .input
            }) {
            return ChatTheme.attention
        }
        if !attentionItems.isEmpty {
            return ChatTheme.sidebarAccent
        }
        return nil
    }

    var body: some View {
        ZStack(alignment: .top) {
            ChatTheme.background.ignoresSafeArea()

            // Subtle ambient ocean glow only when an approval or unread reply is waiting
            if let topWashColor {
                RadialGradient(
                    stops: [
                        .init(color: topWashColor.opacity(0.085), location: 0.0),
                        .init(color: Color.clear, location: 1.0),
                    ],
                    center: UnitPoint(x: 0.22, y: 0.05),
                    startRadius: 12,
                    endRadius: 230
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                header
                AgentGrid()
                    .zIndex(2)
                ThreadHomeScreen(
                    showingSearch: $showingSearch,
                    hasActiveFilters: $hasActiveFilters
                )
                .id(workspace.inboxReset)
                .zIndex(1)
            }
            .frame(maxWidth: ChatTheme.readingWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Riptide")
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $editing) { WorkspaceEditor().environment(workspace) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            WorkspaceConnectionHeader(
                title: "Riptide",
                subtitle: nil,
                status: workspace.connectionStatus,
                onTapStatus: { workspace.showingSettings = true }
            )

            Spacer(minLength: 8)

            trailingGlassBar
        }
        .frame(minHeight: 48)
        .foregroundStyle(ChatTheme.ink)
        .padding(.horizontal, ChatTheme.gutter)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var trailingGlassBar: some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    showingSearch.toggle()
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    RiptideIcon(glyph: .search, size: 16, weight: showingSearch ? 1.85 : 1.55)
                        .foregroundStyle(
                            (showingSearch || hasActiveFilters) ? ChatTheme.sidebarAccent : ChatTheme.ink.opacity(0.84)
                        )
                        .frame(width: 40, height: 40)

                    if hasActiveFilters && !showingSearch {
                        Circle()
                            .fill(ChatTheme.sidebarAccent)
                            .frame(width: 5.5, height: 5.5)
                            .offset(x: -9, y: 9)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingSearch ? "Hide search and filters" : "Search and filter threads")
            .accessibilityIdentifier("threads-search-toggle")

            Button {
                workspace.showingSettings = true
            } label: {
                RiptideIcon(glyph: .settings, size: 16, weight: 1.55)
                    .foregroundStyle(ChatTheme.ink.opacity(0.84))
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("sidebar-settings")

            Button {
                workspace.presentNewThread()
            } label: {
                RiptideIcon(glyph: .compose, size: 16, weight: 1.7)
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New thread")
            .accessibilityIdentifier("new-thread-button")
        }
        .padding(.horizontal, 4)
        .frame(height: 40)
        .chatGlass(in: Capsule())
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
