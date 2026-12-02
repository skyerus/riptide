import Observation
import RiptideCore
import SwiftUI

enum WorkspaceTab: Hashable {
    case inbox
    case agents
    case groups
}

struct WorkspaceRoute: Hashable {
    enum CodexPage: Hashable { case connector, host, project }

    let workspace: String
    var chat: String?
    var newChatRequestID: UUID?
    var hermesGroup: String?
    var opensMainChat = false
    var codexPage: CodexPage?

    var startsNewChat: Bool { newChatRequestID != nil }

    static func newCodexChat(in workspace: String) -> Self {
        Self(workspace: workspace, newChatRequestID: UUID())
    }

    static let codexConnector = Self(workspace: "codex-connector", codexPage: .connector)

    static func codexHost(_ id: UUID) -> Self {
        Self(workspace: id.uuidString, codexPage: .host)
    }

    static func codexProject(_ workspace: String) -> Self {
        Self(workspace: workspace, codexPage: .project)
    }
}

struct WorkspaceAgent: Identifiable, Equatable {
    let id: String
    let name: String
    let connector: String
    let symbol: String
}

struct WorkspaceVisit: Identifiable, Codable, Equatable {
    let id: WorkspaceChatID
    let title: String
    var attachedTo: String? = nil
}

enum CodexChatAction {
    case rename(String), fork, link, archive, restore, pin(Bool)
}

@MainActor @Observable
final class WorkspaceDrafts {
    private var values: [WorkspaceChatID: String] = [:]
    private var files: [WorkspaceChatID: [ChatAttachment]] = [:]
    private var tools: [WorkspaceChatID: [CodexComposerTool]] = [:]

    subscript(id: WorkspaceChatID) -> String {
        get { values[id] ?? "" }
        set { values[id] = newValue.isEmpty ? nil : newValue }
    }

    subscript(attachments id: WorkspaceChatID) -> [ChatAttachment] {
        get { files[id] ?? [] }
        set { files[id] = newValue.isEmpty ? nil : newValue }
    }

    subscript(codexTools id: WorkspaceChatID) -> [CodexComposerTool] {
        get { tools[id] ?? [] }
        set { tools[id] = newValue.isEmpty ? nil : newValue }
    }

    func remove(workspace: String) {
        tools = tools.filter { $0.key.workspace != workspace }
        values = values.filter { $0.key.workspace != workspace }
        files = files.filter { $0.key.workspace != workspace }
    }
}

@MainActor @Observable
final class WorkspaceState {
    static let localID = "local-codex"
    let roster: [AgentChatModel]
    let localCodex: CodexLocalEndpoint?
    let remotes: RemoteStore
    let drafts = WorkspaceDrafts()
    let alerts: WorkspaceAlerts
    let calls: WorkspaceVoiceCalls
    let avatars: AgentAvatarStore
    private let defaults: UserDefaults
    private struct ReportedContext: Codable {
        let chat: WorkspaceChatID
        let model: String?
        let used: Int
        let capacity: Int
    }
    private var reportedContexts: [ReportedContext]
    @ObservationIgnored private var hermesGroupsClients: [String: HermesGroupsClient] = [:]
    @ObservationIgnored private var hermesGroupSessions: [WorkspaceChatID: HermesGroupSession] = [:]
    #if DEBUG
    var groupFixtures: [String: HermesGroupsClient] = [:]
    #endif
    var path: [WorkspaceRoute] = []
    private(set) var sidebarTab: WorkspaceTab = .inbox
    private(set) var inboxReset = 0
    var showingSwitcher = false
    var showingAlerts = false
    var sidebarRequested: WorkspaceTab?
    var alertsRequested = false
    private(set) var visibleChat: WorkspaceChatID? {
        didSet {
            guard oldValue?.workspace != visibleChat?.workspace else { return }
            if let previous = oldValue?.workspace { remoteModels[previous]?.setConnectionInUse(false) }
            if let current = visibleChat?.workspace { remoteModels[current]?.setConnectionInUse(sceneIsActive) }
        }
    }
    private(set) var recent: [WorkspaceVisit]
    private(set) var favorites: [String]
    private(set) var demoPins: [String]
    private(set) var showDemoAgents: Bool
    private var savedAttention: [WorkspaceAttention]
    private var remoteModels: [String: AgentChatModel] = [:]
    private var codexChats: [String: [CodexChatSummary]] = [:]
    private var codexSearchCatalog: [String: [CodexChatSummary]] = [:]
    private var codexArchiveCatalog: [String: [CodexChatSummary]] = [:]
    private var codexPinnedCatalog: [String: [String]] = [:]
    private var codexCatalogRevisions: [String: Int] = [:]
    @ObservationIgnored private var checkedCodexPins = Set<String>()
    private(set) var managingCodexChats = Set<WorkspaceChatID>()
    private var codexMainChats: [String: String]
    @ObservationIgnored private var pendingCodexMainSessions: [String: CodexWorkspaceSession] = [:]
    private var lastCatalogRefresh: Date?
    private(set) var indexingChats = false
    private struct LiveCodexAttention {
        let reason: AttentionReason?
        let date: Date
    }
    private var liveCodexAttention: [WorkspaceChatID: LiveCodexAttention] = [:]
    private var runningCodexChats = Set<WorkspaceChatID>()
    private var clearedRelayEvents = Set<String>()
    @ObservationIgnored private var codexSessions: [WorkspaceChatID: CodexWorkspaceSession] = [:]
    @ObservationIgnored private var codexRecency: [WorkspaceChatID] = []
    @ObservationIgnored var notifyAttention: ((WorkspaceAttention) -> Void)?
    private var relayedInbox: [RelayedAttention] = []
    private var readRelayReplies: [String]
    private var seenACPCompletions: [WorkspaceChatID: Date] = [:]
    private var reportedCodexCompletion: [WorkspaceChatID: Date] = [:]
    @ObservationIgnored private var attemptedMainChatPreload = false
    private(set) var sceneIsActive = true
    private(set) var observedApprovals = Set<WorkspaceAttention.ID>()

    var requiresCodexApprovalAuthentication: Bool {
        defaults.bool(forKey: CodexApprovalAuthentication.preferenceKey)
    }

    init(roster: [AgentChatModel], localCodex: CodexLocalEndpoint?, remotes: RemoteStore,
         defaults: UserDefaults, avatarNamespace: UUID?) {
        self.roster = roster
        self.localCodex = localCodex
        self.remotes = remotes
        self.defaults = defaults
        reportedContexts = (try? JSONDecoder().decode([ReportedContext].self,
                                                      from: defaults.data(forKey: "workspace.context-usage") ?? Data())) ?? []
        let alerts = WorkspaceAlerts()
        alerts.remotes = remotes
        self.alerts = alerts
        calls = WorkspaceVoiceCalls(defaults: defaults, namespace: avatarNamespace, alerts: alerts)
        avatars = AgentAvatarStore(namespace: avatarNamespace)
        recent = (try? JSONDecoder().decode([WorkspaceVisit].self,
                                          from: defaults.data(forKey: "workspace.recent") ?? Data())) ?? []
        savedAttention = (try? JSONDecoder().decode([WorkspaceAttention].self,
                                                   from: defaults.data(forKey: "workspace.attention") ?? Data())) ?? []
        readRelayReplies = defaults.stringArray(forKey: "workspace.relay-read") ?? []
        favorites = defaults.stringArray(forKey: "workspace.favorites") ?? []
        codexMainChats = defaults.dictionary(forKey: "workspace.codex-main-chats") as? [String: String] ?? [:]
        let availableDemos = Set(roster.map(\.target.id))
        let storedPins = (try? JSONDecoder().decode([String].self, from: defaults.data(forKey: "roster.pinned") ?? Data()))
            ?? Array(roster.prefix(4).map(\.target.id))
        demoPins = storedPins.filter(availableDemos.contains)
        showDemoAgents = defaults.bool(forKey: "roster.show-demos")
    }

    var needsFirstAgent: Bool {
        remotes.profiles.isEmpty && remotes.codexHosts.isEmpty && localCodex == nil && roster.isEmpty
    }

    func lastReportedContext(for chat: WorkspaceChatID, model: String?) -> ContextUsage? {
        guard let report = reportedContexts.first(where: { $0.chat == chat }),
              model == nil || report.model == model else { return nil }
        return ContextUsage(used: report.used, capacity: report.capacity)
    }

    func recordContext(_ context: ContextUsage, for chat: WorkspaceChatID, model: String?) {
        if let report = reportedContexts.first(where: { $0.chat == chat }),
           report.model == model, report.used == context.used, report.capacity == context.capacity { return }
        reportedContexts.removeAll { $0.chat == chat }
        reportedContexts.insert(ReportedContext(chat: chat, model: model, used: context.used, capacity: context.capacity), at: 0)
        reportedContexts = Array(reportedContexts.prefix(48))
        persistReportedContexts()
    }

    func clearReportedContext(for chat: WorkspaceChatID) {
        let count = reportedContexts.count
        reportedContexts.removeAll { $0.chat == chat }
        if reportedContexts.count != count { persistReportedContexts() }
    }

    private func persistReportedContexts() {
        defaults.set(try? JSONEncoder().encode(reportedContexts), forKey: "workspace.context-usage")
    }

    var agents: [WorkspaceAgent] {
        let paired = orderedProfiles.map {
            WorkspaceAgent(id: $0.id.uuidString, name: $0.name, connector: $0.kind.name, symbol: $0.kind.connectorSymbol)
        }
        let desktop = localCodex == nil ? [] : [
            WorkspaceAgent(id: Self.localID, name: "Codex on this Mac", connector: "Codex", symbol: "desktopcomputer")
        ]
        return paired + desktop + roster.map {
            WorkspaceAgent(id: $0.target.id, name: $0.target.name, connector: "Demo",
                           symbol: $0.target.id == "hermes" ? "waveform" : "terminal")
        }
    }

    var orderedProfiles: [RemoteProfile] {
        let byID = Dictionary(uniqueKeysWithValues: remotes.profiles.map { ($0.id.uuidString, $0) })
        let first = favorites.compactMap { byID[$0] }
        return first + remotes.profiles.filter { !favorites.contains($0.id.uuidString) }
    }

    var connectorAgents: [WorkspaceAgent] {
        let visible = agents.filter { profile($0.id)?.kind != .retiredCodex }
        guard !remotes.codexConnections.isEmpty else { return visible }
        let codex = WorkspaceAgent(id: WorkspaceRoute.codexConnector.workspace, name: "Codex",
                                   connector: "Codex", symbol: RemoteKind.retiredCodex.connectorSymbol)
        return visible + [codex]
    }

    var knownChats: [WorkspaceVisit] {
        var seen = Set<WorkspaceChatID>()
        let acp = models.flatMap { model in
            model.sessions.map {
                WorkspaceVisit(id: .init(workspace: model.target.id, chat: $0.id),
                               title: $0.id == model.target.mainSessionID ? "Main Chat" : $0.title)
            }
        }
        let codex = codexChats.flatMap { id, chats in
            chats.map { WorkspaceVisit(id: .init(workspace: id, chat: $0.id), title: $0.title, attachedTo: $0.attachedToThreadID) }
        }
        let indexed = codexSearchCatalog.flatMap { id, chats in
            chats.map { WorkspaceVisit(id: .init(workspace: id, chat: $0.id), title: $0.title, attachedTo: $0.attachedToThreadID) }
        }
        let available = Set(agents.map(\.id))
        return (recent + acp + codex + indexed).filter { visit in
            available.contains(visit.id.workspace) && !isCodexArchived(visit.id) && seen.insert(visit.id).inserted
        }
    }

    var previousWorkspace: WorkspaceAgent? {
        guard let current = path.last?.workspace else { return nil }
        return recent.lazy.filter { $0.id.workspace != current }.compactMap { self.agent($0.id.workspace) }.first
    }

    var inbox: [WorkspaceAttention] {
        var unique: [WorkspaceAttention.ID: WorkspaceAttention] = [:]
        let now = Date.distantPast
        for entry in savedAttention where agent(entry.chat.workspace) != nil && !isCodexArchived(entry.chat) { unique[entry.id] = entry }
        for entry in relayedInbox where agent(entry.workspace) != nil &&
            !readRelayReplies.contains(entry.receipt) && !clearedRelayEvents.contains(entry.receipt) {
            let row = WorkspaceAttention(chat: entry.locator, title: displayName(for: entry.locator),
                                         reason: entry.reason, date: Date(timeIntervalSince1970: entry.observedAt))
            if unique[row.id] == nil { unique[row.id] = row }
        }
        for model in models {
            for (chat, date) in model.pendingApprovalSince {
                let entry = WorkspaceAttention(chat: .init(workspace: model.target.id, chat: chat),
                                               title: model.title(for: chat), reason: .approval, date: date)
                unique[entry.id] = entry
            }
        }
        for (id, chats) in codexChats where agent(id) != nil {
            for chat in chats {
                let key = WorkspaceChatID(workspace: id, chat: chat.id)
                if liveCodexAttention[key] != nil { continue }
                let reason: AttentionReason? = chat.status == .approval ? .approval : chat.status == .input ? .input : nil
                guard let reason else { continue }
                let entry = WorkspaceAttention(chat: key, title: chat.title, reason: reason, date: chat.updatedAt ?? now)
                unique[entry.id] = entry
            }
        }
        for (chat, state) in liveCodexAttention where agent(chat.workspace) != nil {
            guard let reason = state.reason else { continue }
            let key = WorkspaceAttention.ID(chat: chat, reason: reason)
            unique[key] = .init(chat: chat, title: displayName(for: chat), reason: reason, date: state.date)
        }
        return WorkspaceAttention.prioritized(unique.values.filter { !isCodexArchived($0.chat) })
    }

    var approvalIDs: Set<WorkspaceAttention.ID> {
        Set(inbox.lazy.filter { $0.reason == .approval || $0.reason == .input }.map(\.id))
    }

    var inboxRows: [WorkspaceAttention] { WorkspaceAttention.onePerChat(inbox) }

    var liveChats: [WorkspaceVisit] {
        var locations = runningCodexChats
        for model in models {
            for chat in model.workingChats { locations.insert(.init(workspace: model.target.id, chat: chat)) }
        }
        for (workspaceID, chats) in codexChats {
            for chat in chats where chat.status == .active || chat.status == .approval || chat.status == .input {
                locations.insert(.init(workspace: workspaceID, chat: chat.id))
            }
        }
        let urgent = Set(approvalIDs.map(\.chat))
        locations.formUnion(urgent)
        let names = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0.name) })
        var ordered = Array(locations.filter { names[$0.workspace] != nil && $0 != visibleChat })
        ordered.sort { left, right in
            if urgent.contains(left) != urgent.contains(right) { return urgent.contains(left) }
            let leftName = names[left.workspace] ?? ""
            let rightName = names[right.workspace] ?? ""
            if leftName != rightName { return leftName.localizedStandardCompare(rightName) == .orderedAscending }
            return left.chat < right.chat
        }
        return ordered.map { WorkspaceVisit(id: $0, title: displayName(for: $0)) }
    }

    var acpCompletions: [WorkspaceChatID: AgentChatModel.CompletedReply] {
        var result: [WorkspaceChatID: AgentChatModel.CompletedReply] = [:]
        for model in models {
            for (chat, reply) in model.completedReplies {
                result[.init(workspace: model.target.id, chat: chat)] = reply
            }
        }
        return result
    }

    private var models: [AgentChatModel] { roster + Array(remoteModels.values) }

    func agent(_ id: String) -> WorkspaceAgent? { agents.first { $0.id == id } }
    func profile(_ id: String) -> RemoteProfile? { remotes.profiles.first { $0.id.uuidString == id } }

    func privateFileTransfer(for id: String) -> PrivateFileTransfer? {
        guard let profile = profile(id), let credential = remotes.bearer(for: profile) else { return nil }
        return profile.makePrivateFileTransfer(credential: credential)
    }

    func isMainChat(_ chat: WorkspaceChatID) -> Bool {
        mainChatID(for: chat.workspace) == chat.chat
    }

    func mainChatID(for workspaceID: String) -> String? {
        roster.first { $0.target.id == workspaceID }?.target.mainSessionID ?? profile(workspaceID)?.mainSessionID ??
            codexMainChats[workspaceID]
    }

    func sideChats(for workspaceID: String) -> [WorkspaceVisit] {
        knownChats.filter { $0.id.workspace == workspaceID && !isMainChat($0.id) }
    }

    func codexEndpoint(for workspaceID: String) -> CodexLocalEndpoint? {
        if workspaceID == Self.localID { return localCodex }
        guard let profile = profile(workspaceID), let bearer = remotes.bearer(for: profile) else { return nil }
        return remotes.codexEndpoint(for: profile, credential: bearer)
    }

    func agentChatModel(for workspaceID: String) -> AgentChatModel? {
        if let demo = roster.first(where: { $0.target.id == workspaceID }) { return demo }
        guard let profile = profile(workspaceID), profile.kind.chatProtocol == .acpV1,
              let bearer = remotes.bearer(for: profile) else { return nil }
        return configuredModel(profile, bearer: bearer)
    }

    func preparedRemoteModel(for workspaceID: String) -> AgentChatModel? { remoteModels[workspaceID] }

    func preloadRecentMainChat() async {
        guard !attemptedMainChatPreload, !Task.isCancelled else { return }
        attemptedMainChatPreload = true
        guard path.isEmpty, let chat = recent.first?.id,
              mainChatID(for: chat.workspace) == chat.chat,
              let model = agentChatModel(for: chat.workspace) else { return }
        await model.preloadMain()
    }

    func preloadReply(from notification: WorkspaceChatNotification) {
        guard let profile = profile(notification.chat.workspace), profile.kind == .hermes,
              profile.sshHostFingerprint != nil,
              let model = agentChatModel(for: notification.chat.workspace) else { return }
        if let locator = notification.replyLocator, let fullReply = NotificationReplyStore.shared?.read(locator) {
            model.preloadReplyPreview(fullReply, receivedAt: notification.date, in: notification.chat.chat, complete: true)
        } else if let preview = notification.replyPreview {
            model.preloadReplyPreview(preview, receivedAt: notification.date, in: notification.chat.chat)
        }
    }

    func codexCatalogRevision(for workspaceID: String) -> Int { codexCatalogRevisions[workspaceID, default: 0] }

    func rememberCodexCatalog(_ chats: [CodexChatSummary], workspaceID: String, revision: Int) {
        guard agent(workspaceID) != nil, revision == codexCatalogRevision(for: workspaceID) else { return }
        let ids = Set(chats.map(\.id))
        codexSearchCatalog[workspaceID] = chats + (codexSearchCatalog[workspaceID] ?? []).filter { !ids.contains($0.id) }
        codexArchiveCatalog[workspaceID]?.removeAll { ids.contains($0.id) }
        refreshCodexTitles(chats, workspaceID: workspaceID)
    }

    func rememberCodexArchive(_ chats: [CodexChatSummary], workspaceID: String, revision: Int) {
        guard agent(workspaceID) != nil, revision == codexCatalogRevision(for: workspaceID) else { return }
        let ids = Set(chats.map(\.id))
        codexArchiveCatalog[workspaceID] = chats + (codexArchiveCatalog[workspaceID] ?? []).filter { !ids.contains($0.id) }
        hideArchivedCodexChats(ids, workspaceID: workspaceID)
    }

    func rememberPinnedCodexChats(_ chats: [CodexChatSummary]?, workspaceID: String, revision: Int) {
        guard agent(workspaceID) != nil, revision == codexCatalogRevision(for: workspaceID) else { return }
        codexPinnedCatalog[workspaceID] = chats?.map(\.id)
        checkedCodexPins.insert(workspaceID)
        if let chats {
            let existing = Set((codexSearchCatalog[workspaceID] ?? []).map(\.id))
            codexSearchCatalog[workspaceID, default: []].append(contentsOf: chats.filter { !existing.contains($0.id) })
        }
    }

    func refreshCodexPins(for workspaceID: String, force: Bool = false) async {
        guard force || !checkedCodexPins.contains(workspaceID), let endpoint = codexEndpoint(for: workspaceID) else { return }
        let revision = codexCatalogRevision(for: workspaceID)
        let client = endpoint.makeClient()
        do {
            let chats = try await client.listPinnedChats()
            if !Task.isCancelled { rememberPinnedCodexChats(chats, workspaceID: workspaceID, revision: revision) }
        } catch {
            // An unavailable or interrupted capability probe can be retried on the next open.
        }
        await client.close()
    }

    func archivedCodexChats(for workspaceID: String) -> [CodexChatSummary] { codexArchiveCatalog[workspaceID] ?? [] }

    func pinnedCodexChatIDs(for workspaceID: String) -> [String]? { codexPinnedCatalog[workspaceID] }

    func isCodexArchived(_ chat: WorkspaceChatID) -> Bool {
        archivedCodexChats(for: chat.workspace).contains { $0.id == chat.chat }
    }

    func codexChatSummary(for locator: WorkspaceChatID) -> CodexChatSummary? {
        codexSearchCatalog[locator.workspace]?.first { $0.id == locator.chat } ??
            codexChats[locator.workspace]?.first { $0.id == locator.chat }
    }

    func codexChatTitle(for locator: WorkspaceChatID) -> String? { codexChatSummary(for: locator)?.title }

    func linkedCodexChats(to parent: WorkspaceChatID, archived: Bool) -> [WorkspaceVisit] {
        let catalog = archived ? codexArchiveCatalog : codexSearchCatalog
        return (catalog[parent.workspace] ?? []).filter { $0.attachedToThreadID == parent.chat }.map {
            .init(id: .init(workspace: parent.workspace, chat: $0.id), title: $0.title, attachedTo: parent.chat)
        }
    }

    func canArchiveCodexChat(_ chat: WorkspaceChatID) -> Bool {
        !runningCodexChats.contains(chat) && codexSessions[chat]?.needsConnection != true && calls.active?.chat != chat
    }

    @discardableResult
    func performCodexChatAction(_ action: CodexChatAction, chat: WorkspaceChatID) async throws -> CodexChatSummary? {
        guard let endpoint = codexEndpoint(for: chat.workspace) else {
            throw CodexLiveError.rejected("Unlock this device or pair the remote again.")
        }
        guard managingCodexChats.insert(chat).inserted else { return nil }
        defer { managingCodexChats.remove(chat) }
        let client = endpoint.makeClient()
        let result: CodexChatSummary?
        do {
            switch action {
            case .rename(let name): result = try await client.renameSavedChat(chat.chat, name: name)
            case .fork: result = try await client.forkSavedChat(chat.chat)
            case .link: result = try await client.createAttachedChat(to: chat.chat)
            case .archive:
                guard canArchiveCodexChat(chat) else {
                    throw CodexLiveError.rejected("Wait for this chat to finish working before archiving it.")
                }
                result = try await client.archiveSavedChat(chat.chat)
            case .restore: result = try await client.restoreSavedChat(chat.chat)
            case .pin(let pinned):
                try await client.setSavedChatPinned(chat.chat, pinned: pinned)
                result = nil
            }
        } catch {
            await client.close()
            throw error
        }
        if agent(chat.workspace) != nil { applyCodexChatAction(action, chat: chat, result: result) }
        await client.close()
        return result
    }

    private func applyCodexChatAction(_ action: CodexChatAction, chat: WorkspaceChatID, result: CodexChatSummary?) {
        let workspaceID = chat.workspace
        codexCatalogRevisions[workspaceID, default: 0] += 1
        let revision = codexCatalogRevision(for: workspaceID)
        switch action {
        case .rename:
            if let result {
                if let index = codexChats[workspaceID]?.firstIndex(where: { $0.id == result.id }) {
                    codexChats[workspaceID]?[index] = result
                }
                rememberCodexCatalog([result], workspaceID: workspaceID, revision: revision)
            }
        case .fork, .link, .restore:
            if let result { rememberCodexCatalog([result], workspaceID: workspaceID, revision: revision) }
        case .archive:
            if let result { rememberCodexArchive([result], workspaceID: workspaceID, revision: revision) }
        case .pin(let pinned):
            if let existing = codexPinnedCatalog[workspaceID] {
                var ids = existing.filter { $0 != chat.chat }
                if pinned { ids.append(chat.chat) }
                codexPinnedCatalog[workspaceID] = ids
            }
        }
    }

    private func refreshCodexTitles(_ chats: [CodexChatSummary], workspaceID: String) {
        let summaries = Dictionary(uniqueKeysWithValues: chats.map { ($0.id, $0) })
        for chat in chats {
            codexSessions[.init(workspace: workspaceID, chat: chat.id)]?.updateChatSummary(chat)
        }
        let updatedRecent = recent.map { entry in
            guard entry.id.workspace == workspaceID, !isMainChat(entry.id), let summary = summaries[entry.id.chat] else { return entry }
            return WorkspaceVisit(id: entry.id, title: summary.title, attachedTo: summary.attachedToThreadID)
        }
        if updatedRecent != recent {
            recent = updatedRecent
            persistRecent()
        }
        let updatedAttention = savedAttention.map { entry in
            guard entry.chat.workspace == workspaceID, let title = summaries[entry.chat.chat]?.title, title != entry.title else { return entry }
            return WorkspaceAttention(chat: entry.chat, title: title, reason: entry.reason, date: entry.date,
                                      replyText: entry.reason == .reply ? entry.notificationBody : nil)
        }
        if updatedAttention != savedAttention {
            savedAttention = updatedAttention
            persistAttention()
        }
    }

    private func hideArchivedCodexChats(_ ids: Set<String>, workspaceID: String) {
        guard !ids.isEmpty else { return }
        codexChats[workspaceID]?.removeAll { ids.contains($0.id) }
        codexSearchCatalog[workspaceID]?.removeAll { ids.contains($0.id) }
        codexPinnedCatalog[workspaceID]?.removeAll { ids.contains($0) }
        for id in ids {
            let key = WorkspaceChatID(workspace: workspaceID, chat: id)
            if codexSessions[key]?.needsConnection == false, calls.active?.chat != key {
                codexSessions.removeValue(forKey: key)?.detach()
                codexRecency.removeAll { $0 == key }
            }
        }
        let recentCount = recent.count
        recent.removeAll { $0.id.workspace == workspaceID && ids.contains($0.id.chat) }
        if recent.count != recentCount { persistRecent() }
        let attentionCount = savedAttention.count
        savedAttention.removeAll { $0.chat.workspace == workspaceID && ids.contains($0.chat.chat) }
        if savedAttention.count != attentionCount { persistAttention() }
        if let main = codexMainChats[workspaceID], ids.contains(main) {
            let next = codexChats[workspaceID]?.first ?? codexSearchCatalog[workspaceID]?.first { $0.attachedToThreadID == nil }
            codexMainChats[workspaceID] = next?.id
            persistCodexMainChats()
        }
        let route = path.last
        if route?.workspace == workspaceID, !((route?.opensMainChat) ?? false),
           let current = route?.chat ?? visibleChat?.chat, ids.contains(current) {
            openMainChat(workspaceID)
        }
    }

    func displayName(for locator: WorkspaceChatID) -> String {
        codexChatTitle(for: locator) ??
            recent.first { $0.id == locator }?.title ??
            models.first { $0.target.id == locator.workspace }?.title(for: locator.chat) ??
            agent(locator.workspace)?.name ?? "Saved chat"
    }

    func updateRelayInbox(_ entries: [RelayedAttention]) {
        relayedInbox = entries
        clearedRelayEvents.formIntersection(entries.map(\.receipt))
        if sceneIsActive, let visibleChat { acknowledgeRelayReply(visibleChat) }
    }

    func expireRelayInbox(now: Date = .now) {
        relayedInbox.removeAll { now.timeIntervalSince1970 - $0.observedAt > 3_600 }
    }

    func configuredModel(_ profile: RemoteProfile, bearer: String) -> AgentChatModel? {
        let id = profile.id.uuidString
        if let existing = remoteModels[id] { return existing }
        guard let main = profile.mainSessionID else { return nil }
        let target = AgentTarget(id: id, name: profile.name, mainSessionID: main, cwd: profile.workspace)
        let cache = profile.kind == .hermes && profile.sshHostFingerprint != nil ? ChatHistoryCache(workspace: id) : nil
        let model = AgentChatModel(target: target, historyCache: cache, recentSideChats: { [weak self] in
            self?.recent.filter { $0.id.workspace == id && $0.id.chat != main }.map { ($0.id.chat, $0.title) } ?? []
        }, connect: { [remotes, avatars] in
            profile.makeACPClient(credential: bearer, onDisplayName: { [weak remotes] name in
                remotes?.updateDisplayName(name, for: profile.id)
            }, onProfilePhoto: { [weak remotes, weak avatars] revision, data in
                guard remotes?.profiles.contains(where: { $0.id == profile.id }) == true else { return }
                await avatars?.applyProfilePhoto(data, revision: revision, for: id)
            }) ?? ACPClient(transport: UnavailableWorkspaceTransport())
        })
        remoteModels[id] = model
        return model
    }

    func open(_ workspaceID: String, chat: String) {
        guard agent(workspaceID) != nil else { return }
        if profile(workspaceID)?.kind != .retiredCodex, isMainChat(.init(workspace: workspaceID, chat: chat)) {
            openMainChat(workspaceID)
        }
        else { open(WorkspaceRoute(workspace: workspaceID, chat: chat)) }
    }

    func openMainChat(_ workspaceID: String) {
        if profile(workspaceID)?.kind == .retiredCodex {
            open(.codexProject(workspaceID))
            return
        }
        open(WorkspaceRoute(workspace: workspaceID, opensMainChat: true))
    }

    func openCodexProjects() {
        sidebarTab = .agents
        open(.codexConnector)
    }

    func openCodexFromShortcut() -> Bool {
        if !remotes.codexConnections.isEmpty {
            openCodexProjects()
            return true
        }
        if let route = path.last, codexEndpoint(for: route.workspace) != nil {
            return true
        }
        if let chat = recent.first(where: { codexEndpoint(for: $0.id.workspace) != nil && !isCodexArchived($0.id) }) {
            open(chat.id.workspace, chat: chat.id.chat)
            return true
        }
        if localCodex != nil {
            openMainChat(Self.localID)
            return true
        }
        return false
    }

    var hermesGroupSources: [WorkspaceAgent] { agents.filter { supportsHermesGroups($0.id) } }

    func supportsHermesGroups(_ workspaceID: String) -> Bool {
        #if DEBUG
        if groupFixtures[workspaceID] != nil { return true }
        #endif
        return profile(workspaceID)?.canOpenHermesGroups == true
    }

    func hermesGroupsClient(for workspaceID: String) -> HermesGroupsClient? {
        #if DEBUG
        if let groupFixture = groupFixtures[workspaceID] { return groupFixture }
        #endif
        guard let profile = profile(workspaceID), let bearer = remotes.bearer(for: profile) else {
            hermesGroupsClients[workspaceID] = nil
            return nil
        }
        if let client = hermesGroupsClients[workspaceID] { return client }
        let client = profile.makeHermesGroups(credential: bearer)
        hermesGroupsClients[workspaceID] = client
        return client
    }

    func hermesGroupSession(roomID: String, workspaceID: String) -> HermesGroupSession? {
        guard let client = hermesGroupsClient(for: workspaceID) else { return nil }
        let key = WorkspaceChatID(workspace: workspaceID, chat: roomID)
        if let session = hermesGroupSessions[key] { return session }
        hermesGroupSessions = hermesGroupSessions.filter { $0.value.sending || $0.value.acting }
        let session = HermesGroupSession(client: client, roomID: roomID, workspaceID: workspaceID)
        hermesGroupSessions[key] = session
        return session
    }

    func openHermesGroup(_ roomID: String, in workspaceID: String) {
        guard supportsHermesGroups(workspaceID) else { return }
        open(WorkspaceRoute(workspace: workspaceID, hermesGroup: roomID))
    }

    func open(_ route: WorkspaceRoute) {
        let destination: [WorkspaceRoute]
        switch route.codexPage {
        case .connector:
            guard !remotes.codexConnections.isEmpty else { return }
            destination = [.codexConnector]
        case .host:
            guard remotes.codexConnections.contains(where: { $0.id.uuidString == route.workspace }) else { return }
            destination = [.codexConnector, route]
        case .project, nil:
            guard agent(route.workspace) != nil else { return }
            if let profile = profile(route.workspace), profile.kind == .retiredCodex {
                let hostID = profile.codexHostID ?? profile.id
                var stack: [WorkspaceRoute] = [.codexConnector]
                if remotes.codexConnections.count > 1 { stack.append(.codexHost(hostID)) }
                stack.append(.codexProject(route.workspace))
                if route.codexPage == nil && !route.opensMainChat { stack.append(route) }
                destination = stack
            } else {
                destination = [route]
            }
        }
        showingSwitcher = false
        if path != destination {
            if route.hermesGroup == nil, !route.startsNewChat, let model = agentChatModel(for: route.workspace),
               let chat = route.opensMainChat ? model.target.mainSessionID : route.chat {
                model.prepareToOpen(chat)
            }
            visibleChat = nil
            path = destination
        }
    }

    func showSidebar(_ tab: WorkspaceTab) {
        sidebarTab = tab
        if tab == .inbox { inboxReset += 1 }
        visibleChat = nil
        showingSwitcher = false
        if !path.isEmpty { path = [] }
    }

    func rosterAgents() -> [WorkspaceAgent] {
        let all = connectorAgents
        let paired = all.filter { $0.connector != "Demo" }
        let demos = all.filter { $0.connector == "Demo" }
        guard (remotes.profiles.isEmpty && remotes.codexHosts.isEmpty) || showDemoAgents else {
            return paired
        }
        let byID = Dictionary(uniqueKeysWithValues: demos.map { ($0.id, $0) })
        return paired + demoPins.compactMap { byID[$0] } + demos.filter { !demoPins.contains($0.id) }
    }

    func setDemoPins(_ pins: [String]) {
        demoPins = pins
        if let data = try? JSONEncoder().encode(pins) { defaults.set(data, forKey: "roster.pinned") }
    }

    func setShowDemoAgents(_ value: Bool) {
        showDemoAgents = value
        defaults.set(value, forKey: "roster.show-demos")
    }

    func visit(_ chat: WorkspaceChatID, title: String) {
        guard let route = path.last, route.workspace == chat.workspace, !isCodexArchived(chat) else { return }
        if route.opensMainChat, !isMainChat(chat) { return }
        if let expected = route.chat, expected != chat.chat { return }
        visibleChat = chat
        let title = String(title.prefix(180))
        let entry = WorkspaceVisit(id: chat, title: title, attachedTo: codexChatSummary(for: chat)?.attachedToThreadID)
        if recent.first != entry {
            recent.removeAll { $0.id == chat }
            recent.insert(entry, at: 0)
            recent = Array(recent.prefix(40))
            persistRecent()
        }
        clear(chat, reason: .reply)
    }

    func leave(_ chat: WorkspaceChatID) {
        if visibleChat == chat { visibleChat = nil }
    }

    func setSceneActive(_ active: Bool) {
        sceneIsActive = active
        if let current = visibleChat?.workspace { remoteModels[current]?.setConnectionInUse(active) }
    }

    func isFollowing(_ chat: WorkspaceChatID) -> Bool {
        savedAttention.contains { $0.chat == chat && $0.reason == .followUp }
    }

    func toggleFollowUp(_ chat: WorkspaceChatID, title: String) {
        if isFollowing(chat) { clear(chat, reason: .followUp) }
        else { store(.init(chat: chat, title: String(title.prefix(180)), reason: .followUp)) }
    }

    func clear(_ chat: WorkspaceChatID, reason: AttentionReason) {
        if reason == .reply { acknowledgeRelayReply(chat) }
        let original = savedAttention.count
        savedAttention.removeAll { $0.chat == chat && $0.reason == reason }
        if savedAttention.count != original { persistAttention() }
    }

    func forgot(_ workspaceID: String) {
        calls.forget(workspaceID)
        reportedContexts.removeAll { $0.chat.workspace == workspaceID }
        persistReportedContexts()
        hermesGroupsClients[workspaceID] = nil
        hermesGroupSessions = hermesGroupSessions.filter { $0.key.workspace != workspaceID }
        HermesGroupSession.removeDrafts(workspaceID: workspaceID)
        SentPhotoStore(workspace: workspaceID).removeWorkspace()
        if let model = remoteModels[workspaceID] {
            model.disconnect()
            model.removeCachedHistory()
        } else { ChatHistoryCache(workspace: workspaceID).removeWorkspace() }
        try? avatars.removePhoto(for: workspaceID)
        if path.contains(where: { $0.workspace == workspaceID }) { showSidebar(.agents) }
        for key in codexRecency.filter({ $0.workspace == workspaceID }) {
            codexSessions.removeValue(forKey: key)?.detach()
        }
        codexRecency.removeAll { $0.workspace == workspaceID }
        remoteModels.removeValue(forKey: workspaceID)
        codexChats.removeValue(forKey: workspaceID)
        codexSearchCatalog.removeValue(forKey: workspaceID)
        codexArchiveCatalog.removeValue(forKey: workspaceID)
        codexPinnedCatalog.removeValue(forKey: workspaceID)
        checkedCodexPins.remove(workspaceID)
        codexCatalogRevisions[workspaceID, default: 0] += 1
        if codexMainChats.removeValue(forKey: workspaceID) != nil { persistCodexMainChats() }
        pendingCodexMainSessions.removeValue(forKey: workspaceID)?.detach()
        lastCatalogRefresh = nil
        liveCodexAttention = liveCodexAttention.filter { $0.key.workspace != workspaceID }
        runningCodexChats = runningCodexChats.filter { $0.workspace != workspaceID }
        seenACPCompletions = seenACPCompletions.filter { $0.key.workspace != workspaceID }
        reportedCodexCompletion = reportedCodexCompletion.filter { $0.key.workspace != workspaceID }
        recent.removeAll { $0.id.workspace == workspaceID }
        savedAttention.removeAll { $0.chat.workspace == workspaceID }
        relayedInbox.removeAll { $0.workspace == workspaceID }
        drafts.remove(workspace: workspaceID)
        if favorites.contains(workspaceID) { toggleFavorite(workspaceID) }
        persistRecent()
        persistAttention()
    }

    func loadSearchCatalog() async {
        guard !indexingChats, lastCatalogRefresh.map({ Date().timeIntervalSince($0) >= 45 }) ?? true else { return }
        indexingChats = true
        defer { indexingChats = false }
        var acp = roster
        var codex: [(String, CodexLocalEndpoint)] = []
        if let localCodex { codex.append((Self.localID, localCodex)) }
        for profile in remotes.profiles {
            guard let bearer = remotes.bearer(for: profile) else { continue }
            if let endpoint = remotes.codexEndpoint(for: profile, credential: bearer) {
                codex.append((profile.id.uuidString, endpoint))
            } else if let model = configuredModel(profile, bearer: bearer) {
                acp.append(model)
            }
        }
        for offset in stride(from: 0, to: acp.count, by: 4) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for model in acp.dropFirst(offset).prefix(4) {
                    group.addTask { await model.refreshSessions(maximumPages: 4) }
                }
            }
        }
        for offset in stride(from: 0, to: codex.count, by: 4) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: (String, Int, [CodexChatSummary]?).self) { group in
                for (id, endpoint) in codex.dropFirst(offset).prefix(4) {
                    let revision = codexCatalogRevision(for: id)
                    group.addTask {
                        let client = endpoint.makeClient()
                        let rows = try? await client.listSavedChats(maximumPages: 2)
                        await client.close()
                        return (id, revision, rows)
                    }
                }
                for await (id, revision, rows) in group where !Task.isCancelled {
                    if let rows { rememberCodexCatalog(rows, workspaceID: id, revision: revision) }
                }
            }
        }
        if !Task.isCancelled { lastCatalogRefresh = .now }
    }

    func toggleFavorite(_ workspaceID: String) {
        if favorites.contains(workspaceID) { favorites.removeAll { $0 == workspaceID } }
        else if profile(workspaceID) != nil { favorites.insert(workspaceID, at: 0) }
        defaults.set(favorites, forKey: "workspace.favorites")
    }

    func setCodexAttention(_ reason: AttentionReason?, chat: WorkspaceChatID, connected: Bool) {
        if !connected {
            liveCodexAttention[chat] = nil
        } else if liveCodexAttention[chat] == nil || liveCodexAttention[chat]?.reason != reason {
            guard reason != nil || liveCodexAttention[chat] != nil else { return }
            let old = liveCodexAttention[chat]?.reason
            liveCodexAttention[chat] = LiveCodexAttention(reason: reason, date: .now)
            if let old, old != reason {
                let cleared = relayedInbox.filter { $0.locator == chat && $0.reason == old }
                clearedRelayEvents.formUnion(cleared.map(\.receipt))
            }
        }
    }

    func setCodexRunning(_ running: Bool, chat: WorkspaceChatID) {
        if running { runningCodexChats.insert(chat) }
        else { runningCodexChats.remove(chat) }
    }

    func useCodexMainChat(_ id: String, workspaceID: String) {
        guard agent(workspaceID) != nil, codexMainChats[workspaceID] == nil,
              !isCodexArchived(.init(workspace: workspaceID, chat: id)) else { return }
        codexMainChats[workspaceID] = id
        persistCodexMainChats()
    }

    private func persistCodexMainChats() {
        defaults.set(codexMainChats, forKey: "workspace.codex-main-chats")
    }

    func codexSession(endpoint: CodexLocalEndpoint, initialChat: CodexChatSummary?, workspaceID: String,
                      isMainChat: Bool = false, startLocation: CodexChatStartLocation? = nil,
                      initialApprovalPolicy: CodexInitialApprovalPolicy? = nil) -> CodexWorkspaceSession {
        if let initialChat, let existing = codexSessions[.init(workspace: workspaceID, chat: initialChat.id)] {
            retain(existing)
            return existing
        }
        if isMainChat, let pending = pendingCodexMainSessions[workspaceID] { return pending }
        let session = CodexWorkspaceSession(endpoint: endpoint, chat: initialChat, workspaceID: workspaceID,
                                           workspace: self, startLocation: startLocation,
                                           initialApprovalPolicy: initialApprovalPolicy)
        if isMainChat, initialChat == nil { pendingCodexMainSessions[workspaceID] = session }
        retain(session)
        return session
    }

    func retain(_ session: CodexWorkspaceSession) {
        guard let key = session.locator else { return }
        if pendingCodexMainSessions[key.workspace] === session {
            useCodexMainChat(key.chat, workspaceID: key.workspace)
            pendingCodexMainSessions[key.workspace] = nil
        }
        codexSessions[key] = session
        codexRecency.removeAll { $0 == key }
        codexRecency.insert(key, at: 0)
        pruneCodexSessions(except: key)
    }

    func pruneCodexSessions(except keep: WorkspaceChatID? = nil) {
        let idle = codexRecency.filter {
            $0 != visibleChat && $0 != keep && $0 != calls.active?.chat && codexSessions[$0]?.needsConnection == false
        }
        for key in idle.dropFirst(4) {
            codexSessions.removeValue(forKey: key)?.detach()
            codexRecency.removeAll { $0 == key }
        }
    }

    func receivedCodexReply(_ chat: WorkspaceChatID, title: String, reply: String) {
        if let entry = codexCompleted(chat, title: title, reply: reply) { notifyAttention?(entry) }
    }

    func handleACPCompletions(_ completions: [WorkspaceChatID: AgentChatModel.CompletedReply]) -> [WorkspaceAttention] {
        var changed: [WorkspaceAttention] = []
        for (chat, reply) in completions where seenACPCompletions[chat] != reply.date {
            seenACPCompletions[chat] = reply.date
            if let model = models.first(where: { $0.target.id == chat.workspace }),
               let entry = recordReply(chat, title: model.title(for: chat.chat), date: reply.date, reply: reply.preview) {
                changed.append(entry)
            }
        }
        return changed
    }

    func newApprovals() -> [WorkspaceAttention] {
        let snapshot = approvalIDs
        let added = snapshot.subtracting(observedApprovals)
        observedApprovals = snapshot
        return inbox.filter { added.contains($0.id) }
    }

    private func codexCompleted(_ chat: WorkspaceChatID, title: String, reply: String) -> WorkspaceAttention? {
        reportedCodexCompletion[chat] = .now
        return recordReply(chat, title: title, date: .now, reply: reply)
    }

    func updateCodexChats(_ chats: [CodexChatSummary], workspaceID: String, revision: Int,
                          verifiedReplies: [String: String] = [:]) -> [WorkspaceAttention] {
        guard agent(workspaceID) != nil, revision == codexCatalogRevision(for: workspaceID) else { return [] }
        let previous = Dictionary(uniqueKeysWithValues: (codexChats[workspaceID] ?? []).map { ($0.id, $0.status) })
        codexChats[workspaceID] = chats
        rememberCodexCatalog(chats, workspaceID: workspaceID, revision: revision)
        for chat in chats {
            let key = WorkspaceChatID(workspace: workspaceID, chat: chat.id)
            if liveCodexAttention[key]?.reason == nil, liveCodexAttention[key] != nil {
                liveCodexAttention[key] = nil
            }
        }
        var completed: [WorkspaceAttention] = []
        for chat in chats where chat.status == .idle {
            guard let reply = verifiedReplies[chat.id],
                  let was = previous[chat.id], was == .active || was == .approval || was == .input else { continue }
            let key = WorkspaceChatID(workspace: workspaceID, chat: chat.id)
            if let last = reportedCodexCompletion[key], Date().timeIntervalSince(last) < 30 { continue }
            if let entry = codexCompleted(key, title: chat.title, reply: reply) { completed.append(entry) }
        }
        return completed
    }

    func pollCodex() async -> [WorkspaceAttention] {
        let endpoints: [(String, CodexLocalEndpoint)] = remotes.profiles.compactMap { profile in
            guard profile.kind.chatProtocol == .codexAppServer, let bearer = remotes.bearer(for: profile),
                  let endpoint = remotes.codexEndpoint(for: profile, credential: bearer) else { return nil }
            return (profile.id.uuidString, endpoint)
        }
        var found: [WorkspaceAttention] = []
        let previous = codexChats
        await withTaskGroup(of: (String, Int, [CodexChatSummary]?, [String: String]).self) { group in
            for (id, endpoint) in endpoints {
                let revision = codexCatalogRevision(for: id)
                group.addTask {
                    let client = endpoint.makeClient()
                    let result = try? await client.listSavedChats(maximumPages: 1)
                    var verified: [String: String] = [:]
                    if let result {
                        let busy = Set((previous[id] ?? []).filter {
                            $0.status == .active || $0.status == .approval || $0.status == .input
                        }.map(\.id))
                        for chat in result.lazy.filter({ $0.status == .idle && busy.contains($0.id) }).prefix(6) {
                            verified[chat.id] = try? await client.latestReply(in: chat.id)
                        }
                    }
                    await client.close()
                    return (id, revision, result, verified)
                }
            }
            for await (id, revision, chats, verified) in group {
                guard !Task.isCancelled else { break }
                if let chats { found += updateCodexChats(chats, workspaceID: id, revision: revision, verifiedReplies: verified) }
                else if revision == codexCatalogRevision(for: id) { codexChats[id] = nil }
            }
        }
        return found
    }

    private func recordReply(_ chat: WorkspaceChatID, title: String, date: Date, reply: String) -> WorkspaceAttention? {
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !isCodexArchived(chat),
              let agent = agent(chat.workspace), agent.connector != "Demo",
              !(sceneIsActive && visibleChat == chat && !showingSwitcher && !showingAlerts) else { return nil }
        let entry = WorkspaceAttention(chat: chat, title: String(title.prefix(180)), reason: .reply, date: date,
                                       replyText: reply)
        store(entry)
        return entry
    }

    private func store(_ entry: WorkspaceAttention) {
        savedAttention.removeAll { $0.id == entry.id }
        savedAttention.append(entry)
        if savedAttention.count > 150 {
            savedAttention = Array(savedAttention.sorted { $0.date > $1.date }.prefix(150))
        }
        persistAttention()
    }

    private func persistRecent() {
        if let data = try? JSONEncoder().encode(recent) { defaults.set(data, forKey: "workspace.recent") }
    }

    private func persistAttention() {
        if let data = try? JSONEncoder().encode(savedAttention) { defaults.set(data, forKey: "workspace.attention") }
    }

    private func acknowledgeRelayReply(_ chat: WorkspaceChatID) {
        let IDs = relayedInbox.filter { $0.locator == chat && $0.reason == .reply }.map(\.receipt)
        let new = IDs.filter { !readRelayReplies.contains($0) }
        guard !new.isEmpty else { return }
        readRelayReplies = Array((new + readRelayReplies).prefix(250))
        defaults.set(readRelayReplies, forKey: "workspace.relay-read")
    }
}

private struct UnavailableWorkspaceTransport: JSONMessageTransport {
    let incoming = AsyncThrowingStream<Data, any Error> { $0.finish(throwing: ACPError.disconnected) }
    func send(_ message: Data) async throws { throw ACPError.disconnected }
}
