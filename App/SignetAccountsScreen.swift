import RiptideCore
import SwiftUI

/// Full native Agent Signet control plane inside Riptide:
/// configure OAuth apps & API keys, add custom MCP servers, manage agent RBAC grants,
/// configure/test the Alignment Judge, and approve escalations — with zero host-side steps.
struct SignetAccountsScreen: View {
    enum Tab: String, CaseIterable, Identifiable {
        case connections = "Connections"
        case agents = "Agents"
        case judge = "Judge"
        var id: String { rawValue }
    }

    @Environment(WorkspaceState.self) private var workspace
    @Namespace private var tabNamespace
    @State private var selectedTab: Tab = .connections
    @State private var overview: SignetOverview?
    @State private var loading = true
    @State private var connectingID: String?
    @State private var setupItem: SignetCatalogItem?
    @State private var showingCustomMCP = false
    @State private var showingNewAgent = false
    @State private var pendingDisconnect: SignetConnectedInstance?
    @State private var judgeProvider = ""
    @State private var judgeModel = ""
    @State private var savingJudge = false
    @State private var testingJudge = false
    @State private var judgeTestResult: SignetJudgeTestResult?
    @State private var errorMessage: String?
    @State private var bannerMessage: String?

    private var activeModel: AgentChatModel? {
        for profile in workspace.orderedProfiles {
            if let model = workspace.agentChatModel(for: profile.id.uuidString) {
                return model
            }
        }
        return workspace.roster.first(where: { $0.target.id == "hermes" }) ?? workspace.roster.first
    }

    var body: some View {
        VStack(spacing: 0) {
            SignetUnderlineTabBar(
                tabs: Tab.allCases,
                selection: $selectedTab,
                namespace: tabNamespace,
                idPrefix: "signet-tab"
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("signet-section-picker")

            List {
                if let bannerMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(ChatTheme.sidebarAccent)
                        Text(bannerMessage)
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.ink)
                    }
                    .listRowBackground(ChatTheme.sidebarAccent.opacity(0.12))
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.warning)
                        .listRowBackground(ChatTheme.surface)
                }
            }

            if loading && overview == nil {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading Agent Signet…")
                            .foregroundStyle(ChatTheme.muted)
                    }
                    .listRowBackground(ChatTheme.surface)
                }
            } else if let overview {
                switch selectedTab {
                case .connections:
                    connectionsContent(overview)
                case .agents:
                    agentsContent(overview)
                case .judge:
                    judgeContent(overview)
                }
            } else {
                Section {
                    ContentUnavailableView(
                        "Agent Signet unavailable",
                        systemImage: "lock.shield",
                        description: Text("Reconnect your environment to manage Agent Signet MCP accounts, agents, and policy.")
                    )
                    .listRowBackground(ChatTheme.surface)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .contentMargins(.top, 4, for: .scrollContent)
        .accessibilityIdentifier("signet-accounts-screen")
        .refreshable {
            await loadOverview()
        }
        }
        .background(ChatTheme.background)
        .navigationTitle("Agent Signet")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if selectedTab == .agents {
                    Button {
                        showingNewAgent = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityIdentifier("signet-add-agent")
                } else {
                    Button {
                        showingCustomMCP = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityIdentifier("signet-add-custom-mcp")
                }
            }
        }
        .task {
            await loadOverview()
        }
        .sheet(item: $setupItem) { item in
            if let model = activeModel {
                SignetIntegrationSetupSheet(
                    item: item,
                    model: model,
                    redirectURI: overview?.redirectURI ?? SignetOAuthStart.defaultRedirectURI
                ) { done in
                    bannerMessage = "Connected \(done.upstreamID) in Agent Signet Vault."
                    Task { await loadOverview() }
                }
            }
        }
        .sheet(isPresented: $showingCustomMCP) {
            if let model = activeModel {
                SignetCustomMCPSheet(model: model) { done in
                    bannerMessage = "Connected \(done.upstreamID) in Agent Signet Vault."
                    Task { await loadOverview() }
                }
            }
        }
        .sheet(isPresented: $showingNewAgent) {
            if let model = activeModel {
                SignetNewAgentSheet(model: model) { created in
                    bannerMessage = "Created agent \(created.name)."
                    Task { await loadOverview() }
                }
            }
        }
        .alert(
            "Disconnect \(pendingDisconnect?.upstreamID ?? "")?",
            isPresented: Binding(
                get: { pendingDisconnect != nil },
                set: { if !$0 { pendingDisconnect = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingDisconnect = nil }
            Button("Disconnect", role: .destructive) {
                if let target = pendingDisconnect {
                    pendingDisconnect = nil
                    Task { await disconnect(target) }
                }
            }
        } message: {
            Text("Removes this MCP connection and deletes its stored credentials from Agent Signet Vault.")
        }
    }

    // MARK: - Connections Tab

    @ViewBuilder
    private func connectionsContent(_ overview: SignetOverview) -> some View {
        if !overview.escalations.isEmpty {
            Section {
                ForEach(overview.escalations) { esc in
                    escalationRow(esc)
                }
            } header: {
                Text("Pending Approvals")
                    .textCase(nil)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.warning)
            }
        }

        if !overview.upstreams.isEmpty {
            Section {
                ForEach(overview.upstreams) { instance in
                    connectedRow(instance: instance, overview: overview)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Disconnect", role: .destructive) {
                                pendingDisconnect = instance
                            }
                        }
                }
            } header: {
                Text("Connected to Agent Signet")
                    .textCase(nil)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            }
        }

        let sortedCatalog = overview.catalog.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected {
                return !lhs.isConnected
            }
            return false
        }

        Section {
            ForEach(sortedCatalog) { item in
                catalogRow(item)
            }

            Button {
                showingCustomMCP = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Custom MCP Server")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                        Text("Connect any remote MCP URL with Bearer, API key, or no auth")
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                    }
                    Spacer()
                }
                .padding(.vertical, 3)
            }
            .listRowBackground(ChatTheme.surface)
            .accessibilityIdentifier("signet-row-custom-mcp")
        } header: {
            Text("Add Integration")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        } footer: {
            Text("Set up OAuth apps, sign in, or save API keys right here. Credentials stay encrypted inside Agent Signet’s Vault and are never sent to models.")
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private func escalationRow(_ esc: SignetEscalationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(esc.toolURI)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChatTheme.ink)
            if !esc.reason.isEmpty {
                Text(esc.reason)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            }
            HStack(spacing: 10) {
                Button("Approve") {
                    Task { await resolveEscalation(esc, approve: true) }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill(ChatTheme.sidebarAccent))
                .buttonStyle(.plain)

                Button("Deny") {
                    Task { await resolveEscalation(esc, approve: false) }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.warning)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill(ChatTheme.warning.opacity(0.14)))
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(ChatTheme.surface)
    }

    private func connectedRow(instance: SignetConnectedInstance, overview: SignetOverview) -> some View {
        let catalogName = overview.catalogItem(id: instance.integrationID)?.name
            ?? SignetConnectCard.fallbackDisplayName(for: instance.integrationID)
        return HStack(spacing: 12) {
            Image(systemName: SignetConnectCard.symbolName(for: instance.integrationID))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ChatTheme.sidebarAccent.opacity(0.14))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(catalogName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                Text(instance.upstreamID)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Circle()
                    .fill(ChatTheme.sidebarAccent)
                    .frame(width: 7, height: 7)
                Text("Connected")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
            }
        }
        .padding(.vertical, 3)
        .listRowBackground(ChatTheme.surface)
        .accessibilityIdentifier("signet-connected-\(instance.integrationID)")
    }

    private func catalogRow(_ item: SignetCatalogItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: SignetConnectCard.symbolName(for: item.id))
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ChatTheme.ink)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ChatTheme.background.opacity(0.7))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                Text(item.description.isEmpty ? "Connect via Agent Signet Vault" : item.description)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            if connectingID == item.id {
                ProgressView()
                    .controlSize(.small)
            } else if item.supportsOAuth && item.oauthConfigured {
                Button(item.isConnected ? "Add" : "Connect") {
                    Task { await quickOAuthConnect(item) }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(ChatTheme.sidebarAccent)
                )
                .buttonStyle(.plain)
                .disabled(connectingID != nil)
                .accessibilityIdentifier("signet-settings-connect-\(item.id)")
            } else {
                Button(item.isConnected ? "Add" : "Set up") {
                    setupItem = item
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(ChatTheme.sidebarAccent.opacity(0.14))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(ChatTheme.sidebarAccent.opacity(0.35), lineWidth: 1)
                )
                .buttonStyle(.plain)
                .accessibilityIdentifier("signet-settings-setup-\(item.id)")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            setupItem = item
        }
        .padding(.vertical, 3)
        .listRowBackground(ChatTheme.surface)
    }

    // MARK: - Agents Tab

    @ViewBuilder
    private func agentsContent(_ overview: SignetOverview) -> some View {
        Section {
            if overview.agents.isEmpty {
                Text("No Agent Signet agents registered yet.")
                    .foregroundStyle(ChatTheme.muted)
                    .listRowBackground(ChatTheme.surface)
            } else {
                ForEach(overview.agents) { agent in
                    if let model = activeModel {
                        NavigationLink {
                            SignetAgentDetailScreen(
                                agent: agent,
                                upstreams: overview.upstreams,
                                model: model
                            ) { _ in
                                Task { await loadOverview() }
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(agent.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(ChatTheme.ink)
                                    Text(agent.id)
                                        .font(.caption)
                                        .foregroundStyle(ChatTheme.muted)
                                }
                                Spacer()
                                Text(agent.hasWildcardAll ? "All MCP" : "\(agent.grants.count) grants")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(ChatTheme.sidebarAccent)
                            }
                            .padding(.vertical, 2)
                        }
                        .listRowBackground(ChatTheme.surface)
                        .accessibilityIdentifier("signet-agent-\(agent.id)")
                    }
                }
            }
        } header: {
            Text("Agent Access Control")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        } footer: {
            Text("Tap any agent to grant or revoke individual MCP accounts.")
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
        }
    }

    // MARK: - Judge & Audit Tab

    @ViewBuilder
    private func judgeContent(_ overview: SignetOverview) -> some View {
        Section {
            if !overview.judge.availableProviders.isEmpty {
                Picker("Provider", selection: $judgeProvider) {
                    ForEach(overview.judge.availableProviders) { opt in
                        Text(opt.name).tag(opt.id)
                    }
                }
                .listRowBackground(ChatTheme.surface)
                .onChange(of: judgeProvider) { _, newValue in
                    if let match = overview.judge.availableProviders.first(where: { $0.id == newValue }),
                       !match.defaultModel.isEmpty,
                       judgeModel.isEmpty {
                        judgeModel = match.defaultModel
                    }
                }
            } else {
                TextField("Provider", text: $judgeProvider)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .listRowBackground(ChatTheme.surface)
            }

            HStack {
                Text("Model")
                    .foregroundStyle(ChatTheme.muted)
                TextField("Model ID", text: $judgeModel)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(ChatTheme.ink)
            }
            .listRowBackground(ChatTheme.surface)

            HStack(spacing: 12) {
                Button {
                    Task { await saveJudge() }
                } label: {
                    Text(savingJudge ? "Saving…" : "Save Judge")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(ChatTheme.sidebarAccent))
                }
                .buttonStyle(.plain)
                .disabled(savingJudge || judgeProvider.isEmpty)
                .accessibilityIdentifier("signet-save-judge")

                Button {
                    Task { await testJudge() }
                } label: {
                    Text(testingJudge ? "Testing…" : "Run Test")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(ChatTheme.sidebarAccent.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .disabled(testingJudge)
                .accessibilityIdentifier("signet-test-judge")
            }
            .listRowBackground(ChatTheme.surface)

            if let judgeTestResult {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Verdict: \(judgeTestResult.decision.uppercased())")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ChatTheme.sidebarAccent)
                        Spacer()
                        Text("\(judgeTestResult.latencyMs) ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ChatTheme.muted)
                    }
                    if !judgeTestResult.reason.isEmpty {
                        Text(judgeTestResult.reason)
                            .font(.caption)
                            .foregroundStyle(ChatTheme.ink.opacity(0.88))
                    }
                }
                .padding(.vertical, 2)
                .listRowBackground(ChatTheme.surface)
                .accessibilityIdentifier("signet-judge-test-result")
            }
        } header: {
            Text("Alignment Judge")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        } footer: {
            Text("Every guarded MCP tool call is checked by the Alignment Judge before credentials are injected.")
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
        }

        if !overview.audit.isEmpty {
            Section {
                ForEach(overview.audit.prefix(12)) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.target.isEmpty ? entry.action : entry.target)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.ink)
                                .lineLimit(1)
                            Spacer()
                            Text(entry.decision.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(entry.decision == "allow" ? ChatTheme.sidebarAccent : ChatTheme.warning)
                        }
                        if !entry.reason.isEmpty {
                            Text(entry.reason)
                                .font(.caption2)
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(ChatTheme.surface)
                }
            } header: {
                Text("Recent Audit")
                    .textCase(nil)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            }
        }
    }

    // MARK: - Actions

    private func loadOverview() async {
        guard let model = activeModel else {
            loading = false
            return
        }
        loading = true
        defer { loading = false }
        do {
            let loaded = try await model.readSignetOverview()
            overview = loaded
            if judgeProvider.isEmpty {
                judgeProvider = loaded.judge.provider
            }
            if judgeModel.isEmpty {
                judgeModel = loaded.judge.model
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func quickOAuthConnect(_ item: SignetCatalogItem) async {
        guard let model = activeModel, connectingID == nil else { return }
        connectingID = item.id
        errorMessage = nil
        defer { connectingID = nil }
        do {
            let started = try await model.startSignetOAuth(
                integrationID: item.id,
                instanceID: item.isConnected ? "account-\(item.connectedInstances.count + 1)" : "personal"
            )
            let (state, code) = try await SignetOAuthSessionRunner.authorize(started)
            let done = try await model.completeSignetOAuth(state: state, code: code)
            bannerMessage = "Connected \(item.name) (\(done.upstreamID)) in Agent Signet Vault."
            await loadOverview()
        } catch SignetOAuthError.cancelled {
            // User cancelled cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func disconnect(_ instance: SignetConnectedInstance) async {
        guard let model = activeModel else { return }
        do {
            try await model.disconnectSignet(upstreamID: instance.upstreamID)
            bannerMessage = "Disconnected \(instance.upstreamID)."
            await loadOverview()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveJudge() async {
        guard let model = activeModel else { return }
        savingJudge = true
        errorMessage = nil
        defer { savingJudge = false }
        do {
            try await model.updateSignetJudge(provider: judgeProvider, model: judgeModel)
            bannerMessage = "Updated Alignment Judge to \(judgeProvider)."
            await loadOverview()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func testJudge() async {
        guard let model = activeModel else { return }
        testingJudge = true
        errorMessage = nil
        defer { testingJudge = false }
        do {
            judgeTestResult = try await model.testSignetJudge()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func resolveEscalation(_ esc: SignetEscalationRecord, approve: Bool) async {
        guard let model = activeModel else { return }
        do {
            try await model.resolveSignetEscalation(escalationID: esc.id, approve: approve)
            bannerMessage = approve ? "Approved \(esc.toolURI)." : "Denied \(esc.toolURI)."
            await loadOverview()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Minimal editorial underline tab bar — pure obsidian ground, crisp hairline divider,
/// and a spring-animated 2pt emerald active underline (replaces chunky gray UISegmentedControl pills).
struct SignetUnderlineTabBar<Option: RawRepresentable & Hashable & Identifiable>: View where Option.RawValue == String {
    let tabs: [Option]
    @Binding var selection: Option
    let namespace: Namespace.ID
    let idPrefix: String
    var background: Color = ChatTheme.background
    var showBottomDivider: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(tabs) { tab in
                    let isSelected = selection == tab
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            selection = tab
                        }
                    } label: {
                        VStack(spacing: 10) {
                            Text(tab.rawValue)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? ChatTheme.ink : ChatTheme.muted)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)

                            ZStack {
                                Color.clear.frame(height: 2)
                                if isSelected {
                                    Capsule(style: .continuous)
                                        .fill(ChatTheme.sidebarAccent)
                                        .frame(width: 44, height: 2)
                                        .matchedGeometryEffect(id: "\(idPrefix)-indicator", in: namespace)
                                }
                            }
                        }
                        .padding(.top, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(idPrefix)-\(tab.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)

            if showBottomDivider {
                Rectangle()
                    .fill(ChatTheme.border)
                    .frame(height: 0.5)
            }
        }
        .background(background)
    }
}
