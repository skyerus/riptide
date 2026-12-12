import RiptideCore
import SwiftUI

struct SettingsScreen: View {
    @Environment(WorkspaceState.self) private var workspace
    @State private var pairing = false
    @State private var confirmingClearCache = false
    @State private var cachedThreads = 0
    @State private var cacheBytes: Int64 = 0

    private var pairedProfiles: [RemoteProfile] {
        workspace.orderedProfiles.filter { $0.kind != .retiredCodex }
    }

    private var formattedCacheSize: String {
        ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
    }

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        List {
            environmentsSection
            Section {
                NavigationLink {
                    AppearanceSettings()
                } label: {
                    HStack(spacing: 13) {
                        Image(systemName: "sun.horizon").frame(width: 22)
                        Text("Appearance")
                    }
                    .foregroundStyle(ChatTheme.ink)
                }
                .accessibilityIdentifier("settings-appearance")
            }
            .listRowBackground(ChatTheme.surface)
            notificationsSection
            messagingSection
            clientStorageSection
            #if DEBUG
            if !workspace.roster.isEmpty && !pairedProfiles.isEmpty {
                workspaceSection
            }
            #endif
            aboutSection
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .contentMargins(.top, 4, for: .scrollContent)
        .contentMargins(.bottom, 24, for: .scrollContent)
        .accessibilityIdentifier("settings-screen")
        .onAppear {
            refreshStorageStats()
        }
        .sheet(isPresented: $pairing, onDismiss: {
            workspace.warmAllWorkspaces()
            refreshStorageStats()
        }) {
            PairRemoteScreen(store: workspace.remotes)
        }
        .alert("Clear local cache?", isPresented: $confirmingClearCache) {
            Button("Cancel", role: .cancel) {}
            Button("Clear cache", role: .destructive) {
                workspace.clearLocalCaches()
                refreshStorageStats()
            }
        } message: {
            Text("This removes cached thread lists and offline transcript snapshots from this device. Saved connections, credentials, and host chat history stay untouched.")
        }
    }

    private func settingsRowLabel(_ title: String, glyph: RiptideGlyph, tint: Color = ChatTheme.ink.opacity(0.86), textColor: Color = ChatTheme.ink) -> some View {
        HStack(spacing: 13) {
            RiptideIcon(glyph: glyph, size: 17, weight: 1.5)
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
            Text(title)
                .foregroundStyle(textColor)
        }
    }

    private var environmentsSection: some View {
        let count = pairedProfiles.count
        let status = workspace.connectionStatus

        return Section {
            NavigationLink {
                EnvironmentsScreen()
                    .environment(workspace)
            } label: {
                HStack(spacing: 12) {
                    settingsRowLabel("Environments", glyph: .environments)
                    Spacer(minLength: 8)
                    if count > 0 {
                        connectionStatusPill(count: count, status: status)
                    } else {
                        Text("None")
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.muted)
                    }
                }
            }
            .accessibilityIdentifier("settings-environments")
            .listRowBackground(ChatTheme.surface)

            NavigationLink {
                SignetAccountsScreen()
                    .environment(workspace)
            } label: {
                HStack(spacing: 12) {
                    HStack(spacing: 13) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(ChatTheme.sidebarAccent)
                            .frame(width: 22, height: 22)
                        Text("Agent Signet")
                            .foregroundStyle(ChatTheme.ink)
                    }
                    Spacer(minLength: 8)
                    Text("MCP & Vault")
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                }
            }
            .accessibilityIdentifier("settings-signet-accounts")
            .listRowBackground(ChatTheme.surface)

            Button {
                pairing = true
            } label: {
                settingsRowLabel("Pair remote", glyph: .plus)
            }
            .accessibilityIdentifier("settings-pair-remote")
            .listRowBackground(ChatTheme.surface)

            if count > 0 {
                Button {
                    workspace.reconnectAllWorkspaces()
                } label: {
                    settingsRowLabel("Reconnect all", glyph: .reconnect)
                }
                .accessibilityIdentifier("settings-reconnect-all")
                .listRowBackground(ChatTheme.surface)
            }
        } header: {
            Text("Environments")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private var notificationsSection: some View {
        Section {
            Button {
                workspace.alertsRequested = true
                workspace.showingSettings = false
            } label: {
                HStack(spacing: 12) {
                    settingsRowLabel("Notifications", glyph: .bell)
                    Spacer(minLength: 8)
                    Text(workspace.alerts.policy.delivery.title)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                    RiptideIcon(glyph: .chevronRight, size: 13, weight: 1.55)
                        .foregroundStyle(ChatTheme.muted.opacity(0.65))
                }
            }
            .accessibilityIdentifier("settings-notifications")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("Notifications")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private var messagingSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { workspace.alwaysSteer },
                    set: { workspace.setAlwaysSteer($0) }
                )
            ) {
                settingsRowLabel("Always steer", glyph: .steer)
            }
            .tint(ChatTheme.sidebarAccent)
            .accessibilityIdentifier("settings-always-steer")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("Messaging")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        } footer: {
            Text("Turn off message queuing and always steer active replies instead.")
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private var clientStorageSection: some View {
        Section {
            HStack {
                settingsRowLabel("Cached threads", glyph: .cache)
                Spacer(minLength: 8)
                Text(cachedThreads.formatted())
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ChatTheme.muted)
            }
            .accessibilityIdentifier("settings-cached-threads")
            .listRowBackground(ChatTheme.surface)

            HStack {
                settingsRowLabel("Local cache", glyph: .storage)
                Spacer(minLength: 8)
                Text(formattedCacheSize)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ChatTheme.muted)
            }
            .accessibilityIdentifier("settings-cache-size")
            .listRowBackground(ChatTheme.surface)

            Button(role: .destructive) {
                confirmingClearCache = true
            } label: {
                let enabled = cacheBytes > 0 || cachedThreads > 0
                settingsRowLabel(
                    "Clear local cache",
                    glyph: .trash,
                    tint: enabled ? ChatTheme.warning : ChatTheme.muted,
                    textColor: enabled ? ChatTheme.warning : ChatTheme.muted
                )
            }
            .disabled(cacheBytes == 0 && cachedThreads == 0)
            .accessibilityIdentifier("settings-clear-cache")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("Storage")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        } footer: {
            Text("Clearing local cache removes offline thread snapshots from this device. Credentials and host history stay untouched.")
                .foregroundStyle(ChatTheme.muted)
        }
    }

    #if DEBUG
    private var workspaceSection: some View {
        Section {
            Toggle(
                "Show demo agents",
                isOn: Binding(
                    get: { workspace.showDemoAgents },
                    set: { workspace.setShowDemoAgents($0) }
                )
            )
            .tint(ChatTheme.sidebarAccent)
            .accessibilityIdentifier("settings-show-demo-agents")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("Workspace")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        }
    }
    #endif

    private var aboutSection: some View {
        Section {
            HStack(spacing: 13) {
                RiptideBrandMark(size: 16, color: ChatTheme.sidebarAccent)
                    .frame(width: 22, height: 22)
                Text("Version")
                    .foregroundStyle(ChatTheme.ink)
                Spacer(minLength: 8)
                Text(appVersion)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ChatTheme.muted)
            }
            .accessibilityIdentifier("settings-version")
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("About")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        } footer: {
            Text("Riptide · Private mobile cockpit for self-hosted agents.")
                .foregroundStyle(ChatTheme.muted)
                .padding(.bottom, 12)
        }
    }

    private func connectionStatusPill(count: Int, status: HeaderConnectionStatus) -> some View {
        HStack(spacing: 6) {
            ConnectionStatusDot(status: status, size: 7)
            Text(status.isConnected ? "\(count) paired" : status.statusLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(statusPillColor(for: status))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(ChatTheme.raised, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(ChatTheme.border, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func statusPillColor(for status: HeaderConnectionStatus) -> Color {
        switch status {
        case .connected:
            ChatTheme.ink
        case .connecting, .reconnecting:
            ChatTheme.attention
        case .offline:
            ChatTheme.warning
        }
    }

    private func refreshStorageStats() {
        cachedThreads = workspace.cachedThreadCount()
        cacheBytes = workspace.totalLocalCacheBytes()
    }
}
