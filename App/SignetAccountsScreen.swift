import RiptideCore
import SwiftUI

/// Full native Agent Signet control plane inside Riptide:
/// configure OAuth apps & API keys, add custom MCP servers, manage agent RBAC grants,
/// configure/test the Alignment Judge, and approve escalations — with zero host-side steps.
struct SignetAccountsScreen: View {
    enum Tab: String, CaseIterable, Identifiable {
        case connections = "Connections"
        case agents = "Agents"
        case crons = "Crons"
        case judge = "Judge"
        var id: String { rawValue }
    }

    private struct CronEditorTarget: Identifiable {
        let existing: SignetCronMandateRecord?
        let fixedAgentID: String?
        var id: String { existing?.id ?? "new:\(fixedAgentID ?? "any")" }
    }

    private struct SetupSheetTarget: Identifiable {
        let item: SignetCatalogItem
        let instance: SignetConnectedInstance?

        var id: String {
            if let instance {
                return "reconnect:\(instance.id)"
            }
            return "setup:\(item.id)"
        }

        var isReconnecting: Bool { instance != nil }
    }

    @Environment(WorkspaceState.self) private var workspace
    @Namespace private var tabNamespace
    @State private var selectedTab: Tab = .connections
    @State private var overview: SignetOverview?
    @State private var loading = true
    @State private var connectingID: String?
    @State private var setupTarget: SetupSheetTarget?
    @State private var showingCustomMCP = false
    @State private var showingNewAgent = false
    @State private var cronEditorTarget: CronEditorTarget?
    @State private var enrollingFaceID = false
    @State private var devicePublicKeyHex = ""
    @State private var deviceAuthSymbol = "lock.shield"
    @State private var pendingRevokeMandate: SignetCronMandateRecord?
    @State private var pendingDisconnect: SignetConnectedInstance?
    @State private var expandedConnectedIDs: Set<String> = []
    @State private var expandedCatalogIDs: Set<String> = []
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
                    ForEach(0..<3, id: \.self) { index in
                        SignetServiceRowSkeleton(
                            titleWidth: [108, 134, 96][index],
                            subtitleWidth: [176, 152, 168][index]
                        )
                        .listRowBackground(ChatTheme.surface)
                    }
                } header: {
                    SkeletonLine(width: 84, height: 10, elevated: false)
                        .skeletonPulse()
                        .padding(.bottom, 2)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading Agent Signet")
                .accessibilityIdentifier("signet-overview-skeleton")

                Section {
                    ForEach(0..<2, id: \.self) { index in
                        SignetServiceRowSkeleton(
                            titleWidth: [122, 102][index],
                            subtitleWidth: [162, 144][index]
                        )
                        .listRowBackground(ChatTheme.surface)
                    }
                } header: {
                    SkeletonLine(width: 72, height: 10, elevated: false)
                        .skeletonPulse()
                        .padding(.bottom, 2)
                }
            } else if let overview {
                switch selectedTab {
                case .connections:
                    connectionsContent(overview)
                case .agents:
                    agentsContent(overview)
                case .crons:
                    cronsContent(overview)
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
                } else if selectedTab == .crons {
                    Button {
                        cronEditorTarget = CronEditorTarget(existing: nil, fixedAgentID: nil)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityIdentifier("signet-add-cron-mandate")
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
            let signingStatus = await SignetOwnerSigning.loadDeviceSigningStatus()
            devicePublicKeyHex = signingStatus.publicKeyHex
            deviceAuthSymbol = signingStatus.authSymbol
            await loadOverview()
        }
        .sheet(item: $setupTarget) { target in
            if let model = activeModel {
                SignetIntegrationSetupSheet(
                    item: target.item,
                    model: model,
                    initialInstanceID: target.instance?.instanceID ?? "personal",
                    initialLabel: target.instance?.label ?? "",
                    initialOAuthClientKey: target.instance?.oauthClientKey,
                    isReconnecting: target.isReconnecting,
                    redirectURI: overview?.redirectURI ?? SignetOAuthStart.defaultRedirectURI
                ) { done in
                    bannerMessage = target.isReconnecting
                        ? "Reconnected \(done.upstreamID) in Agent Signet Vault."
                        : "Connected \(done.upstreamID) in Agent Signet Vault."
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
                SignetNewAgentSheet(model: model, overview: overview) { created in
                    bannerMessage = "Created agent \(created.name)."
                    Task { await loadOverview() }
                }
            }
        }
        .sheet(item: $cronEditorTarget) { target in
            if let model = activeModel {
                SignetCronMandateEditorSheet(
                    model: model,
                    agents: overview?.agents ?? [],
                    overview: overview,
                    fixedAgentID: target.fixedAgentID,
                    existingMandate: target.existing,
                    onSaved: { saved in
                        bannerMessage = "Sealed cron mandate for \(saved.name)."
                        Task { await loadOverview() }
                    },
                    onDeleted: { _ in
                        bannerMessage = "Revoked cron mandate."
                        Task { await loadOverview() }
                    }
                )
            }
        }
        .confirmationDialog(
            "Revoke \"\(pendingRevokeMandate?.name ?? "mandate")\"?",
            isPresented: Binding(
                get: { pendingRevokeMandate != nil },
                set: { if !$0 { pendingRevokeMandate = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRevokeMandate
        ) { mandate in
            Button("Revoke with Face ID", role: .destructive) {
                pendingRevokeMandate = nil
                Task { await revokeCronMandate(mandate) }
            }
        } message: { _ in
            Text("Unattended writes for this scheduled job will be blocked immediately.")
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
                    let isOAuth = isOAuthInstance(instance, overview: overview)
                    connectedRow(instance: instance, overview: overview)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Disconnect", role: .destructive) {
                                pendingDisconnect = instance
                            }
                            if isOAuth {
                                Button {
                                    openReconnect(for: instance, overview: overview)
                                } label: {
                                    Label("Reconnect", systemImage: "arrow.clockwise")
                                }
                                .tint(ChatTheme.sidebarAccent)
                                .accessibilityIdentifier("signet-swipe-reconnect-\(instance.upstreamID)")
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
            let lhsSettled = lhs.isConnected || !overview.coveringUpstreams(for: lhs).isEmpty
            let rhsSettled = rhs.isConnected || !overview.coveringUpstreams(for: rhs).isEmpty
            if lhsSettled != rhsSettled {
                return !lhsSettled
            }
            return false
        }

        Section {
            ForEach(sortedCatalog) { item in
                catalogRow(item, overview: overview)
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
                .foregroundStyle(ChatTheme.background)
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

    private func isOAuthInstance(_ instance: SignetConnectedInstance, overview: SignetOverview) -> Bool {
        instance.authType.lowercased() == "oauth2"
            || overview.catalogItem(id: instance.integrationID)?.supportsOAuth == true
    }

    private func openReconnect(for instance: SignetConnectedInstance, overview: SignetOverview) {
        let item: SignetCatalogItem
        if let found = overview.catalogItem(id: instance.integrationID) {
            item = found
        } else {
            let provider = overview.providers.first {
                $0.id.caseInsensitiveCompare(instance.integrationID) == .orderedSame
            }
            item = SignetCatalogItem(
                id: instance.integrationID,
                name: provider?.name ?? SignetConnectCard.fallbackDisplayName(for: instance.integrationID),
                description: provider?.description ?? "",
                supportsOAuth: true,
                oauthConfigured: provider?.configured ?? !instance.oauthClientKey.isEmpty,
                oauthCredentialSource: provider?.credentialSource ?? "",
                availableClients: provider?.availableClients ?? [],
                defaultScopes: provider?.defaultScopes ?? "",
                supportsToken: false,
                authType: instance.authType.isEmpty ? "oauth2" : instance.authType,
                defaultTransport: instance.transport,
                defaultURL: instance.url,
                connectedInstances: [instance]
            )
        }
        setupTarget = SetupSheetTarget(item: item, instance: instance)
    }

    private func connectedRow(instance: SignetConnectedInstance, overview: SignetOverview) -> some View {
        let catalogItem = overview.catalogItem(id: instance.integrationID)
        let catalogName = catalogItem?.name
            ?? SignetConnectCard.fallbackDisplayName(for: instance.integrationID)
        let isOAuth = isOAuthInstance(instance, overview: overview)
        let fallbackScopes = instance.authType.lowercased() == "oauth2" ? (catalogItem?.defaultScopes ?? "") : ""
        let scopes = instance.effectiveCapabilityScopes(defaultScopes: fallbackScopes)
        let isExpandable = !scopes.isEmpty || isOAuth
        let isExpanded = expandedConnectedIDs.contains(instance.id)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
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
                    Group {
                        if scopes.isEmpty {
                            Text(instance.upstreamID)
                        } else {
                            Text("\(instance.upstreamID) · \(scopes.count) \(scopes.count == 1 ? "scope" : "scopes")")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(ChatTheme.sidebarAccent)
                            .frame(width: 7, height: 7)
                        Text("Connected")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ChatTheme.sidebarAccent)
                    }
                    if isExpandable {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(ChatTheme.muted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard isExpandable else { return }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    if isExpanded {
                        expandedConnectedIDs.remove(instance.id)
                    } else {
                        expandedConnectedIDs.insert(instance.id)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isExpandable ? .isButton : [])
            .accessibilityIdentifier("signet-connected-\(instance.integrationID)")

            if isExpanded, isExpandable {
                VStack(alignment: .leading, spacing: 10) {
                    Rectangle()
                        .fill(ChatTheme.border)
                        .frame(height: 0.5)
                        .padding(.top, 10)

                    if !scopes.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(instance.hasExplicitScopes ? "Granted scopes" : "Included scopes")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)

                            SignetScopeFlowLayout(spacing: 6) {
                                ForEach(scopes) { scope in
                                    SignetScopeChip(scope: scope, accent: true)
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("signet-connected-scopes-\(instance.integrationID)")
                    }

                    if isOAuth {
                        HStack(spacing: 10) {
                            Button {
                                openReconnect(for: instance, overview: overview)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("Reconnect")
                                        .font(.caption.weight(.semibold))
                                }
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
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("signet-reconnect-\(instance.upstreamID)")

                            if !instance.clientIDPreview.isEmpty {
                                Text(instance.clientIDPreview)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(ChatTheme.muted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
                .padding(.leading, 40)
                .padding(.bottom, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 3)
        .listRowBackground(ChatTheme.surface)
    }

    private func catalogRow(_ item: SignetCatalogItem, overview: SignetOverview) -> some View {
        let scopes = item.capabilityScopes
        let coveredBy = overview.coveringUpstreams(for: item)
        let coveringName: String? = coveredBy.first.map { upstream in
            overview.catalogItem(id: upstream.integrationID)?.name
                ?? SignetConnectCard.fallbackDisplayName(for: upstream.integrationID)
        }
        let isExpandable = !scopes.isEmpty
        let isExpanded = expandedCatalogIDs.contains(item.id)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: SignetConnectCard.symbolName(for: item.id))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(coveringName != nil ? ChatTheme.sidebarAccent : ChatTheme.ink)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(
                                coveringName != nil
                                    ? ChatTheme.sidebarAccent.opacity(0.12)
                                    : ChatTheme.background.opacity(0.7)
                            )
                    )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                        if isExpandable {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    if let coveringName {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(ChatTheme.sidebarAccent)
                            Text("Included in \(coveringName)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(ChatTheme.sidebarAccent)
                        }
                        .accessibilityIdentifier("signet-covered-\(item.id)")
                    } else {
                        Text(item.description.isEmpty ? "Connect via Agent Signet Vault" : item.description)
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                if connectingID == item.id {
                    ProgressView()
                        .controlSize(.small)
                } else if item.supportsOAuth && item.oauthConfigured {
                    let isSecondary = item.isConnected || coveringName != nil
                    Button(isSecondary ? "Add" : "Connect") {
                        if item.availableClients.count > 1 {
                            setupTarget = SetupSheetTarget(item: item, instance: nil)
                        } else {
                            Task { await quickOAuthConnect(item) }
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isSecondary ? ChatTheme.sidebarAccent : ChatTheme.background)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isSecondary ? ChatTheme.sidebarAccent.opacity(0.14) : ChatTheme.sidebarAccent)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(isSecondary ? ChatTheme.sidebarAccent.opacity(0.35) : .clear, lineWidth: 1)
                    )
                    .buttonStyle(.plain)
                    .disabled(connectingID != nil)
                    .accessibilityIdentifier("signet-settings-connect-\(item.id)")
                } else {
                    Button(item.isConnected ? "Add" : "Set up") {
                        setupTarget = SetupSheetTarget(item: item, instance: nil)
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
                if isExpandable {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        if isExpanded {
                            expandedCatalogIDs.remove(item.id)
                        } else {
                            expandedCatalogIDs.insert(item.id)
                        }
                    }
                } else {
                    setupTarget = SetupSheetTarget(item: item, instance: nil)
                }
            }

            if isExpanded, !scopes.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Rectangle()
                        .fill(ChatTheme.border)
                        .frame(height: 0.5)
                        .padding(.top, 10)

                    HStack {
                        Text("Scopes included")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                        Spacer()
                        Button("Configure…") {
                            setupTarget = SetupSheetTarget(item: item, instance: nil)
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                        .buttonStyle(.plain)
                    }

                    SignetScopeFlowLayout(spacing: 6) {
                        ForEach(scopes) { scope in
                            SignetScopeChip(scope: scope, accent: coveringName != nil)
                        }
                    }

                    if !coveredBy.isEmpty {
                        let viaList = coveredBy.map(\.upstreamID).joined(separator: ", ")
                        Text("Already active via \(viaList)")
                            .font(.caption2)
                            .foregroundStyle(ChatTheme.muted)
                    }
                }
                .padding(.leading, 40)
                .padding(.bottom, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityIdentifier("signet-catalog-scopes-\(item.id)")
            }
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
                                overview: overview,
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

    // MARK: - Crons Tab

    @ViewBuilder
    private func cronsContent(_ overview: SignetOverview) -> some View {
        let isEnrolled = !devicePublicKeyHex.isEmpty && overview.ownerKeys.isDevicePubkeyEnrolled(devicePublicKeyHex)

        Section {
            HStack(spacing: 12) {
                Image(systemName: isEnrolled ? "checkmark.shield.fill" : deviceAuthSymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isEnrolled ? ChatTheme.sidebarAccent : ChatTheme.attention)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill((isEnrolled ? ChatTheme.sidebarAccent : ChatTheme.attention).opacity(0.12))
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(isEnrolled ? "iPhone Face ID active" : "Authorize iPhone Face ID")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                    Text(
                        isEnrolled
                            ? "Seals cron mandates and agent grants natively on this device."
                            : "Link this device once to seal cron mandates with native Face ID."
                    )
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                }

                Spacer(minLength: 8)

                if !isEnrolled {
                    Button {
                        Task { await enrollFaceIDKey() }
                    } label: {
                        if enrollingFaceID {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Link")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ChatTheme.background)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(ChatTheme.sidebarAccent, in: Capsule())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(enrollingFaceID)
                    .accessibilityIdentifier("signet-enroll-faceid-button")
                }
            }
            .padding(.vertical, 3)
            .listRowBackground(ChatTheme.surface)
        } header: {
            Text("Device Signing")
                .textCase(nil)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ChatTheme.muted)
        }

        if overview.cronMandates.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("No sealed cron mandates")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                    Text("Ask any agent to audit its scheduled jobs, or seal a mandate directly here so unattended runs can make approved writes.")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                    Button {
                        cronEditorTarget = CronEditorTarget(existing: nil, fixedAgentID: nil)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: deviceAuthSymbol)
                                .font(.caption.weight(.semibold))
                            Text("Seal Cron Mandate")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(ChatTheme.background)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(ChatTheme.sidebarAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("signet-empty-add-cron-mandate")
                }
                .padding(.vertical, 6)
                .listRowBackground(ChatTheme.surface)
            } header: {
                Text("Standing Cron Mandates")
                    .textCase(nil)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ChatTheme.muted)
            }
        } else {
            let grouped = Dictionary(grouping: overview.cronMandates, by: \.agentID)
            let orderedAgentIDs = grouped.keys.sorted()
            ForEach(orderedAgentIDs, id: \.self) { agentID in
                let mandates = grouped[agentID] ?? []
                let agentName = overview.agents.first(where: { $0.id == agentID })?.name ?? agentID
                Section {
                    ForEach(mandates) { mandate in
                        cronMandateRow(mandate)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("Revoke", role: .destructive) {
                                    pendingRevokeMandate = mandate
                                }
                            }
                    }
                } header: {
                    Text(agentName)
                        .textCase(nil)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                }
            }
        }
    }

    private func cronMandateRow(_ mandate: SignetCronMandateRecord) -> some View {
        let isValid = mandate.isActiveAndValid
        let badgeColor: Color = isValid ? ChatTheme.sidebarAccent : (mandate.sealStatus == "invalid" ? ChatTheme.warning : ChatTheme.attention)
        let badgeLabel: String = isValid ? "Sealed" : mandate.sealStatus.capitalized
        return Button {
            cronEditorTarget = CronEditorTarget(existing: mandate, fixedAgentID: mandate.agentID)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: isValid ? "checkmark.shield.fill" : "exclamationmark.shield")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(badgeColor)
                    Text(mandate.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(badgeLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(badgeColor.opacity(0.13), in: Capsule())
                }

                SignetMandateFlowLayout(spacing: 5) {
                    ForEach(mandate.allowedTools, id: \.self) { tool in
                        let desc = SignetToolLabeler.describe(tool)
                        Text(desc.displayTitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ChatTheme.ink)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(ChatTheme.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(ChatTheme.border, lineWidth: 0.6)
                            )
                    }
                }

                HStack(spacing: 6) {
                    Text("Max \(mandate.maxWritesPerRun)/run")
                        .monospacedDigit()
                    Text("·")
                    Text(mandate.jobID)
                        .font(.caption2.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.caption2)
                .foregroundStyle(ChatTheme.muted)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(ChatTheme.surface)
        .accessibilityIdentifier("signet-cron-row-\(mandate.jobID)")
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
                        .foregroundStyle(ChatTheme.background)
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

    private func enrollFaceIDKey() async {
        guard let model = activeModel, !enrollingFaceID else { return }
        enrollingFaceID = true
        errorMessage = nil
        defer { enrollingFaceID = false }
        do {
            _ = try await SignetOwnerSigning.enrollDeviceIfNeeded(model: model, overview: overview)
            let signingStatus = await SignetOwnerSigning.loadDeviceSigningStatus()
            devicePublicKeyHex = signingStatus.publicKeyHex
            deviceAuthSymbol = signingStatus.authSymbol
            bannerMessage = "Authorized this iPhone for Face ID signing."
            await loadOverview()
        } catch SignetOwnerSigning.SigningError.cancelled {
            // Cancelled cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func revokeCronMandate(_ mandate: SignetCronMandateRecord) async {
        guard let model = activeModel else { return }
        errorMessage = nil
        do {
            try await SignetOwnerSigning.executeWithOwnerAuth(
                model: model,
                overview: overview,
                reason: "Revoke cron mandate '\(mandate.name)'"
            ) { challengeID, sigHex in
                try await model.deleteSignetCronMandate(
                    mandateID: mandate.id,
                    ownerChallengeID: challengeID,
                    ownerSignatureHex: sigHex
                )
            }
            bannerMessage = "Revoked cron mandate for \(mandate.name)."
            await loadOverview()
        } catch SignetOwnerSigning.SigningError.cancelled {
            // Cancelled cleanly.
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

private struct SignetScopeChip: View {
    let scope: SignetScopeDescriptor
    var accent: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: scope.symbolName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(accent ? ChatTheme.sidebarAccent : ChatTheme.muted)
            Text(scope.title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(ChatTheme.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(ChatTheme.background.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(
                    accent ? ChatTheme.sidebarAccent.opacity(0.24) : ChatTheme.border,
                    lineWidth: 0.75
                )
        )
    }
}

private struct SignetScopeFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxLineWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            let lineRight = x + size.width
            maxLineWidth = max(maxLineWidth, lineRight)
            x = lineRight + spacing
        }
        return CGSize(width: min(maxWidth, maxLineWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}
