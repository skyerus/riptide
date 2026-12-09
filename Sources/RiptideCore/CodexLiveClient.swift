import CryptoKit
import Foundation

public struct CodexLocalEndpoint: Sendable {
    public let workspace: String
    private let projectID: String?
    private let connection: CodexConnectionTransport
    private let accountFingerprint: String?

    public init?(remote: RemoteProfile, bearer: String) {
        guard remote.kind.chatProtocol == .codexAppServer,
              let connection = CodexConnectionTransport(address: remote.address, sshHostFingerprint: remote.sshHostFingerprint,
                                                         credential: bearer),
              remote.codexProjectID != nil || remote.workspace.hasPrefix("/") else { return nil }
        self.init(connection: connection, workspace: remote.workspace, projectID: remote.codexProjectID,
                  accountFingerprint: remote.accountFingerprint)
    }

    public init?(environment: [String: String]) {
        guard let raw = environment["RIPTIDE_CODEX_URL"], let url = URL(string: raw),
              url.scheme == "ws", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.path.isEmpty, url.query == nil, url.fragment == nil,
              let token = environment["RIPTIDE_CODEX_BEARER"], token.count >= 32,
              token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }),
              let workspace = environment["RIPTIDE_CODEX_WORKSPACE"], workspace.hasPrefix("/") else { return nil }
        self.init(connection: .webSocket(url, token), workspace: workspace, projectID: nil, accountFingerprint: nil)
    }

    private init(connection: CodexConnectionTransport, workspace: String, projectID: String?, accountFingerprint: String?) {
        self.connection = connection
        self.workspace = workspace
        self.projectID = projectID
        self.accountFingerprint = accountFingerprint
    }

    #if DEBUG
    public init?(projectFixture remote: RemoteProfile, bearer: String, environment: [String: String]) {
        guard let url = CodexProjectEndpoint.fixtureURL(address: remote.address, environment: environment),
              RemoteProfile.validBearer(bearer) else { return nil }
        self.init(connection: .webSocket(url, bearer), workspace: remote.workspace, projectID: remote.codexProjectID,
                  accountFingerprint: remote.accountFingerprint)
    }
    #endif

    public var supportsRunLocation: Bool { projectID != nil }

    #if DEBUG && targetEnvironment(simulator)
    public var isApprovalAuthenticationFixture: Bool {
        guard case .webSocket(let url, let bearer) = connection else { return false }
        return url.scheme == "ws" && url.host == "127.0.0.1" && workspace == "/riptide-ux-fixture"
            && bearer == "fixture-" + String(repeating: "x", count: 40)
    }
    #endif

    public var dictation: CodexDictation {
        connection.dictation(accountFingerprint: accountFingerprint)
    }

    public func subscriptionVoices() async throws -> [String] {
        let client = makeClient()
        do {
            let voices = try await client.subscriptionVoices()
            await client.close()
            return voices
        } catch {
            await client.close()
            throw error
        }
    }

    public func makeClient() -> CodexLiveClient {
        let transport = connection.makeChatTransport(maximumMessageSize: 24 * 1024 * 1024)
        return CodexLiveClient(transport: transport, workspace: CodexProject.validPath(workspace),
                               accountFingerprint: accountFingerprint, projectID: projectID)
    }
}

public struct CodexLiveTurn: Equatable, Sendable {
    public let threadID: String
    public let turnID: String
    public let startedAt: Date?
    public let model: String?
    public let prompt: String?
    public let compactions: [ContextCompaction]
}

public enum CodexLiveEvent: Equatable, Sendable {
    case output(turnID: String, text: String)
    case assistantDelta(turnID: String, itemID: String, text: String)
    case assistantCompleted(turnID: String, message: CodexChatMessage)
    case contextCompaction(turnID: String, ContextCompaction)
    case diff(turnID: String, patch: String)
    case context(turnID: String, usage: ContextUsage?)
    case completed(turnID: String, status: String)

    var turnID: String {
        switch self {
        case .output(let turnID, _), .assistantDelta(let turnID, _, _), .diff(let turnID, _), .context(let turnID, _),
             .assistantCompleted(let turnID, _), .contextCompaction(let turnID, _), .completed(let turnID, _): turnID
        }
    }
}

public enum CodexCallEvent: Equatable, Sendable {
    case answer(String)
}

public enum CodexMessageDelivery: Equatable, Sendable {
    case steered(turnID: String)
    case started(turnID: String)
}

public enum CodexLiveError: LocalizedError, Equatable {
    case connectionClosed, timedOut, noActiveTurn, multipleActiveThreads, invalidResponse, wrongTurn
    case requiresChatGPTSignIn
    case wrongWorkspace, expiredApproval, notSignedIn, accountChanged, accountUnidentified
    case rejected(String), methodUnavailable(String), projectCatalogUnavailable
    case initialApprovalPolicyMismatch

    public var errorDescription: String? {
        switch self {
        case .connectionClosed: "The connection to Codex closed."
        case .timedOut: "Codex did not respond in time."
        case .noActiveTurn: "No running turn in this workspace. Start one in Codex, then try again."
        case .multipleActiveThreads: "More than one chat is active here. Use a workspace with one test chat."
        case .invalidResponse: "Codex returned an incomplete response."
        case .wrongTurn: "Codex did not confirm the same turn."
        case .requiresChatGPTSignIn: "Voice requires a ChatGPT subscription sign-in on the Codex host. API keys aren’t used."
        case .wrongWorkspace: "This chat does not belong to the paired workspace."
        case .expiredApproval: "This request is no longer available on this connection."
        case .notSignedIn: "Sign in to Codex on the host before pairing."
        case .accountChanged: "The host’s Codex account or workspace changed. Pair it again to use that account."
        case .accountUnidentified: "The host did not return a ChatGPT account identity. Use a current, signed-in App Server."
        case .methodUnavailable(let reason): reason
        case .rejected(let reason): reason
        case .projectCatalogUnavailable: "This Codex host doesn’t support projects in App Server."
        case .initialApprovalPolicyMismatch: "Codex created this chat with the host’s required approval policy. Open it from Chats."
        }
    }
}

public actor CodexLiveClient {
    private static let pinnedSectionID = "01984de2-8f74-7c91-a3b2-5c5e937cf318"
    private static let initialTurnsLimit = 12
    public nonisolated let events: AsyncThrowingStream<CodexLiveEvent, any Error>
    public nonisolated let chatEvents: AsyncThrowingStream<CodexChatEvent, any Error>
    private let emit: AsyncThrowingStream<CodexLiveEvent, any Error>.Continuation
    private var emitVoice: AsyncThrowingStream<CodexCallEvent, any Error>.Continuation?
    private let emitChat: AsyncThrowingStream<CodexChatEvent, any Error>.Continuation
    private let transport: any JSONMessageTransport
    private let workspace: String?
    private let projectID: String?
    private var projectRoots: Set<String>?
    private var catalogFingerprint: String?
    private var projectCatalogRevision = 0
    private var verifiedAccount = false
    private var codexHome: String?
    private let accountFingerprint: String?
    private var reader: Task<Void, Never>?
    private var pending: [JSON: (method: String, continuation: CheckedContinuation<JSON, any Error>)] = [:]
    private var nextID = 0
    private var closed = false
    private var threadID: String?
    private var activeTurnID: String?
    private var voiceThreadID: String?
    private var voiceAttempt: UUID?
    private var voiceSessionID: String?
    private var canonicalVoiceTranscript = VoiceTranscript()
    private var voiceItemRoles: [String: ChatRole] = [:]
    private var legacyVoiceTranscript = VoiceTranscript()
    private var endingVoice = false
    private var joined = false
    private var joiningEvents: [CodexLiveEvent] = []
    private var savedChat = false
    private var verifiedChat = false
    private var readOnlyHistory = false
    private var composerCWD: String?
    private var turnChanged = false
    private var submitting = false
    private var latestCompletedTurn: String?
    private var approvals: [JSON: CodexChatApproval] = [:]
    private var responsesInFlight = Set<JSON>()
    private var fileApprovalChanges: [CodexFileApprovalItem: [CodexChatApproval.FileChange]] = [:]
    private var threadSettings: CodexThreadSettings?
    private var modelCatalog: [CodexCatalogModel] = []
    private var settingsRevision = 0
    private var olderTurnsCursor: String?
    private var seenHistoryCursors = Set<String>()
    private var fetchingHistory = false
    private var collaborationPresets: [CodexCollaborationMode: CodexCollaborationPreset] = [:]
    private var collaborationMode: CodexCollaborationMode = .standard
    private var selectedMode: CodexCollaborationMode?
    private var modeRevision = 0
    private var goalsAvailable = false
    private var goalRevision = 0
    private var compactionStart: AsyncStream<Void>.Continuation?
    private var workflowTurnID: String?

    private var configOptions: [SessionConfigOption] { threadSettings?.configOptions(catalog: modelCatalog) ?? [] }

    init(transport: any JSONMessageTransport, workspace: String?, accountFingerprint: String? = nil,
         projectID: String? = nil) {
        self.transport = transport
        self.workspace = workspace
        self.projectID = projectID
        self.accountFingerprint = accountFingerprint
        (events, emit) = AsyncThrowingStream.makeStream()
        (chatEvents, emitChat) = AsyncThrowingStream.makeStream()
    }

    deinit { reader?.cancel(); emit.finish(); emitVoice?.finish(); emitChat.finish() }

    func threadListScope() throws -> [String: JSON] {
        if let projectID { return ["projectId": .string(projectID)] }
        if let workspace { return ["cwd": .string(workspace)] }
        throw CodexLiveError.wrongWorkspace
    }

    func matchesWorkspace(_ thread: JSON?) -> Bool {
        guard let projectID else { return matchesNewChatScope(thread) }
        if !Self.isUnassigned(thread) { return thread?["projectId"] == .string(projectID) }
        guard let cwd = thread?["cwd"]?.string else { return false }
        return projectRoots?.contains(cwd) == true
    }

    private static func isUnassigned(_ thread: JSON?) -> Bool {
        guard let thread else { return false }
        return thread["projectId"] == nil || thread["projectId"] == .null
    }

    private func matchesNewChatScope(_ thread: JSON?) -> Bool {
        if let projectID { return thread?["projectId"] == .string(projectID) }
        guard let workspace else { return false }
        return thread?["cwd"] == .string(workspace)
    }

    private func loadProjectRoots(refresh: Bool = false) async throws {
        guard let projectID, refresh || projectRoots == nil else { return }
        projectRoots = Set(try await readProject(projectID).roots)
    }

    private var unassignedThreadScope: [String: JSON]? {
        guard let projectRoots, !projectRoots.isEmpty else { return nil }
        return ["projectId": .null, "cwd": .array(projectRoots.sorted().map(JSON.string))]
    }

    public func listSavedChats(maximumPages: Int = 20, archived: Bool = false) async throws -> [CodexChatSummary] {
        try await connectForChatManagement()
        return try await listChats(maximumPages: maximumPages, archived: archived)
    }

    private func connectForChatManagement() async throws {
        if reader == nil { try await connect(experimental: true) }
        let account = try await checkedAccount()
        guard account["account"]?["type"]?.string != nil else { throw CodexLiveError.notSignedIn }
        try await loadProjectRoots()
    }

    private func listChats(maximumPages: Int = 20, archived: Bool = false,
                           section: String? = nil, titleQuery: String? = nil,
                           attachedTo: String? = nil) async throws -> [CodexChatSummary] {
        var params = try threadListScope()
        params["currentAccountOnly"] = .boolean(true)
        params["archived"] = .boolean(archived)
        params["limit"] = .integer(50)
        params["sortKey"] = section == nil ? "updated_at" : "section_position"
        if let section { params["sectionId"] = .string(section) }
        if let titleQuery { params["searchTerm"] = .string(titleQuery) }
        if let attachedTo { params["attachedToThreadId"] = .string(attachedTo) }
        if section != nil, unassignedThreadScope != nil {
            // One section query retains the server's ordering across assigned and older chats.
            params["projectId"] = nil
        }
        let listed = try await listScopedChats(params, maximumPages: maximumPages, titleQuery: titleQuery, attachedTo: attachedTo)
        guard section == nil, let unassignedThreadScope else { return listed }
        let unassignedParams = params.merging(unassignedThreadScope) { _, replacement in replacement }
        let unassigned = try await listScopedChats(unassignedParams, maximumPages: maximumPages,
                                                  titleQuery: titleQuery, attachedTo: attachedTo)
        var seen = Set<String>()
        return (listed + unassigned).filter { seen.insert($0.id).inserted }
            .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    private func listScopedChats(_ params: [String: JSON], maximumPages: Int, titleQuery: String?,
                                 attachedTo: String?) async throws -> [CodexChatSummary] {
        try await catalogPages("thread/list", params, maximumPages: maximumPages) { thread in
            guard let chat = scopedChat(thread), chat.attachedToThreadID == attachedTo else { return nil }
            if let titleQuery, !chat.title.localizedCaseInsensitiveContains(titleQuery) { return nil }
            return (chat.id, chat)
        }
    }

    public func searchSavedChats(_ query: String, archived: Bool = false,
                                 attachedTo: String? = nil) async throws -> [CodexChatSearchResult] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        try await connectForChatManagement()
        var params: [String: JSON] = [
            "currentAccountOnly": .boolean(true), "archived": .boolean(archived),
            "searchTerm": .string(query), "limit": .integer(50), "sortKey": "updated_at"
        ]
        if attachedTo != nil { params["includeAttachedThreads"] = .boolean(true) }
        do {
            return try await catalogPages("thread/search", params, maximumPages: 20) { result in
                guard let thread = result["thread"], let chat = scopedChat(thread), chat.attachedToThreadID == attachedTo else {
                    return nil
                }
                let snippet = result["snippet"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (chat.id, .init(chat: chat, snippet: snippet?.isEmpty == false ? snippet : nil))
            }
        } catch CodexLiveError.methodUnavailable {
            return try await listChats(archived: archived, titleQuery: query, attachedTo: attachedTo)
                .map { .init(chat: $0, snippet: nil) }
        }
    }

    /// Returns nil on servers that do not advertise the built-in pinned section.
    public func listPinnedChats() async throws -> [CodexChatSummary]? {
        try await connectForChatManagement()
        guard try await supportsPinnedSection() else { return nil }
        return try await listChats(section: Self.pinnedSectionID)
    }

    public func setSavedChatPinned(_ chatID: String, pinned: Bool) async throws {
        try await connectForChatManagement()
        guard try await supportsPinnedSection() else {
            throw CodexLiveError.methodUnavailable("Pinning requires a newer Codex App Server.")
        }
        _ = try await readManagedChat(chatID)
        try await acknowledgeChatMutation("thread/section/move", [
            "threadId": .string(chatID), "sectionId": pinned ? .string(Self.pinnedSectionID) : .null
        ])
    }

    public func renameSavedChat(_ chatID: String, name: String) async throws -> CodexChatSummary {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CodexLiveError.rejected("Enter a chat name.") }
        try await connectForChatManagement()
        let chat = try await readManagedChat(chatID)
        try await acknowledgeChatMutation("thread/name/set", ["threadId": .string(chatID), "name": .string(name)])
        return chat.renamed(to: name)
    }

    public func forkSavedChat(_ chatID: String) async throws -> CodexChatSummary {
        try await connectForChatManagement()
        _ = try await readManagedChat(chatID)
        let result = try await call("thread/fork", [
            "threadId": .string(chatID), "ephemeral": .boolean(false), "excludeTurns": .boolean(true),
            "deferGoalContinuation": .boolean(true)
        ])
        guard let thread = result["thread"], let chat = scopedChat(thread), chat.id != chatID else {
            throw CodexLiveError.invalidResponse
        }
        return chat
    }

    public func listAttachedChats(to chatID: String, archived: Bool = false) async throws -> [CodexChatSummary] {
        try await connectForChatManagement()
        try await checkAttachedChatSupport(chatID)
        return try await listChats(archived: archived, attachedTo: chatID)
    }

    public func createAttachedChat(to chatID: String) async throws -> CodexChatSummary {
        try await connectForChatManagement()
        try await checkAttachedChatSupport(chatID)
        let result = try await call("thread/fork", [
            "threadId": .string(chatID), "attachToSource": .boolean(true),
            "ephemeral": .boolean(false), "excludeTurns": .boolean(true)
        ])
        guard let thread = result["thread"], let chat = scopedChat(thread), chat.id != chatID,
              chat.attachedToThreadID == chatID else { throw CodexLiveError.invalidResponse }
        return chat
    }

    private func checkAttachedChatSupport(_ chatID: String) async throws {
        let source = try await readManagedChat(chatID)
        guard source.canHaveAttachedChats else {
            throw CodexLiveError.methodUnavailable("Linked chats require a Codex chat with paginated history on a supported server.")
        }
    }

    public func archiveSavedChat(_ chatID: String) async throws -> CodexChatSummary {
        try await connectForChatManagement()
        let chat = try await readManagedChat(chatID)
        guard !chat.status.hasActiveTurn else {
            throw CodexLiveError.rejected("Wait for this chat to finish working before archiving it.")
        }
        try await acknowledgeChatMutation("thread/archive", ["threadId": .string(chatID)])
        return chat
    }

    public func restoreSavedChat(_ chatID: String) async throws -> CodexChatSummary {
        try await connectForChatManagement()
        _ = try await readManagedChat(chatID)
        let result = try await call("thread/unarchive", ["threadId": .string(chatID)])
        guard let thread = result["thread"], let chat = scopedChat(thread), chat.id == chatID else {
            throw CodexLiveError.invalidResponse
        }
        return chat
    }

    public func readArchivedChat(_ chatID: String, before cursor: String? = nil) async throws -> CodexChatSnapshot {
        try await connectForChatManagement()
        let chat = try await readManagedChat(chatID)
        let page = try await savedChatTurnPage(chatID, cursor: cursor)
        let turns = page.turns.reversed().compactMap { CodexTranscriptTurn(history: $0, readOnly: true) }
        return CodexChatSnapshot(chat: chat, turns: turns, activeTurnID: nil, activeTurnStartedAt: nil,
                                 olderTurnsCursor: page.cursor, isReadOnly: true)
    }

    private func supportsPinnedSection() async throws -> Bool {
        do {
            let sections = try await catalogPages("threadSection/list", ["limit": .integer(100)], maximumPages: 20) { section in
                section["id"]?.string.map { ($0, $0) }
            }
            return sections.contains(Self.pinnedSectionID)
        } catch CodexLiveError.methodUnavailable {
            return false
        }
    }

    private func readManagedChat(_ id: String) async throws -> CodexChatSummary {
        let result = try await call("thread/read", ["threadId": .string(id), "includeTurns": .boolean(false)])
        guard let thread = result["thread"], let chat = scopedChat(thread), chat.id == id else {
            throw CodexLiveError.wrongWorkspace
        }
        return chat
    }

    private func scopedChat(_ thread: JSON) -> CodexChatSummary? {
        guard matchesWorkspace(thread) else { return nil }
        return CodexChatSummary(thread)
    }

    private func acknowledgeChatMutation(_ method: String, _ params: JSON) async throws {
        guard try await call(method, params).isObject else { throw CodexLiveError.invalidResponse }
    }

    private func catalogPages<Row>(_ method: String, _ parameters: [String: JSON], maximumPages: Int,
                                   row: (JSON) -> (String, Row)?) async throws -> [Row] {
        var page: String?
        var cursors = Set<String>()
        var ids = Set<String>()
        var rows: [Row] = []
        repeat {
            var params = parameters
            if let page { params["cursor"] = .string(page) }
            let response = try await call(method, .object(params))
            guard let data = response["data"]?.array else { throw CodexLiveError.invalidResponse }
            for item in data {
                if let (id, value) = row(item), ids.insert(id).inserted { rows.append(value) }
            }
            page = response["nextCursor"]?.string
            if let page, !cursors.insert(page).inserted { throw CodexLiveError.invalidResponse }
        } while page != nil && cursors.count < max(1, min(20, maximumPages))
        return rows
    }

    public func initialApprovalPolicies() async throws -> [CodexInitialApprovalPolicy] {
        try await connectForChatManagement()
        let result = try await call("configRequirements/read", .null)
        guard let requirements = result["requirements"] else { throw CodexLiveError.invalidResponse }
        guard requirements == .null || requirements.isObject else { throw CodexLiveError.invalidResponse }
        if requirements == .null || requirements["allowedApprovalPolicies"] == .null
            || requirements["allowedApprovalPolicies"] == nil {
            return CodexInitialApprovalPolicy.allCases
        }
        guard let allowed = requirements["allowedApprovalPolicies"]?.array else {
            throw CodexLiveError.invalidResponse
        }
        return CodexInitialApprovalPolicy.allCases.filter { allowed.contains(.string($0.rawValue)) }
    }

    public func createSavedChat(at location: CodexChatStartLocation? = nil,
                                approvalPolicy: CodexInitialApprovalPolicy? = nil) async throws -> CodexChatSummary {
        if reader == nil { try await connect(experimental: true) }
        if accountFingerprint != nil { _ = try await checkedAccount() }
        var params = try threadListScope()
        if let projectID {
            let project = try await readProject(projectID)
            switch location {
            case .currentCheckout(let path):
                guard project.roots.contains(path) else { throw CodexLiveError.wrongWorkspace }
                params["cwd"] = .string(path)
            case .worktree(let worktree):
                guard worktree.projectID == projectID, project.roots.contains(worktree.sourceRoot) else {
                    throw CodexLiveError.wrongWorkspace
                }
                params["cwd"] = .string(worktree.cwd)
            case nil:
                if let root = project.roots.first { params["cwd"] = .string(root) }
                else { params["environments"] = .array([]) }
            }
        } else if location != nil {
            throw CodexLiveError.wrongWorkspace
        }
        if let approvalPolicy { params["approvalPolicy"] = .string(approvalPolicy.rawValue) }
        params["ephemeral"] = .boolean(false)
        let result = try await call("thread/start", .object(params))
        guard let thread = result["thread"], matchesNewChatScope(thread),
              params["cwd"] == nil || thread["cwd"] == params["cwd"],
              let chat = CodexChatSummary(thread) else { throw CodexLiveError.invalidResponse }
        if let approvalPolicy, result["approvalPolicy"] != .string(approvalPolicy.rawValue) {
            throw CodexLiveError.initialApprovalPolicyMismatch
        }
        threadID = chat.id
        composerCWD = chat.workingDirectory
        threadSettings = CodexThreadSettings(result)
        savedChat = true
        verifiedChat = true
        return chat
    }

    public func latestReply(in chatID: String) async throws -> String? {
        if reader == nil { try await connect(experimental: true) }
        if accountFingerprint != nil { _ = try await checkedAccount() }
        let result = try await call("thread/read", ["threadId": .string(chatID), "includeTurns": .boolean(false)])
        if Self.isUnassigned(result["thread"]) { try await loadProjectRoots() }
        guard result["thread"]?["id"]?.string == chatID,
              matchesWorkspace(result["thread"]) else { throw CodexLiveError.wrongWorkspace }
        let history = try await call("thread/turns/list", [
            "threadId": .string(chatID), "limit": .integer(1), "itemsView": "full", "sortDirection": "desc"
        ])
        guard let turn = history["data"]?.array?.first, turn["status"] == "completed" else { return nil }
        return CodexTranscriptTurn(history: turn)?.replyText
    }

    public func openSavedChat(_ id: String, preferCompactHistory: Bool = false,
                              showHistory: (@Sendable ([CodexTranscriptTurn]) async -> Void)? = nil)
        async throws -> CodexChatSnapshot {
        try await connect(experimental: true)
        if accountFingerprint != nil { _ = try await checkedAccount() }
        let summary = try await checkedSavedThread(id)
        savedChat = true
        threadID = id
        let previewView: SavedChatItemsView = preferCompactHistory ? .summary : .full
        let openingActiveTurn = preferCompactHistory && summary.status.hasActiveTurn
        // Codex returns the active turn snapshot and starts live delivery at the same boundary.
        let historyView: SavedChatItemsView = openingActiveTurn ? .full : previewView
        let openingLimit = openingActiveTurn ? 1 : Self.initialTurnsLimit
        // A normal resume returns its first page. If the writer is slow to attach, show scoped history separately.
        let preview = showHistory.map { showHistory in
            Task {
                try await Task.sleep(for: .milliseconds(350))
                let page = try await firstSavedChatPage(id, itemsView: previewView)
                // The indexed lookup runs independently of the pending writer request.
                let canShow = await canPreviewSavedChat(id)
                try Task.checkCancellation()
                if canShow && !closed {
                    await showHistory(page.turns.reversed().compactMap { CodexTranscriptTurn(history: $0, readOnly: true) })
                }
                return page
            }
        }
        defer { preview?.cancel() }
        let resume: JSON
        do {
            resume = try await resumeSavedThreadWithFirstPage(id, limit: openingLimit, itemsView: historyView)
        } catch CodexLiveError.rejected(let message) where message == "thread \(id) already has an active writer" {
            savedChat = false
            if preview == nil { try await confirmReadOnlyHistoryScope(id) }
            let page = if let preview { try await preview.value } else { try await firstSavedChatPage(id, itemsView: previewView) }
            try await confirmReadOnlyHistoryScope(id)
            try Task.checkCancellation()
            guard !closed else { throw CodexLiveError.connectionClosed }
            readOnlyHistory = true
            setInitialHistoryCursor(page.cursor)
            let turns = page.turns.reversed().compactMap { CodexTranscriptTurn(history: $0, readOnly: true) }
            return CodexChatSnapshot(chat: summary, turns: turns, activeTurnID: nil, activeTurnStartedAt: nil,
                                     olderTurnsCursor: page.cursor, isReadOnly: true,
                                     hasDeferredHistoryDetails: page.itemsView == .summary && !turns.isEmpty)
        }
        guard let thread = resume["thread"], let chat = scopedChat(thread) else { throw CodexLiveError.invalidResponse }
        composerCWD = chat.workingDirectory
        threadSettings = CodexThreadSettings(resume)
        collaborationMode = resume["collaborationMode"]?["mode"]?.string
            .flatMap(CodexCollaborationMode.init(rawValue:)) ?? collaborationMode
        let page = if let initial = resume["initialTurnsPage"], let data = initial["data"]?.array {
            SavedChatOpeningPage(turns: data, cursor: initial["nextCursor"]?.string, itemsView: historyView)
        } else {
            try await firstSavedChatPage(id, limit: openingLimit, itemsView: historyView)
        }
        preview?.cancel()
        try Task.checkCancellation()
        guard !closed else { throw CodexLiveError.connectionClosed }
        let turns = page.turns
        setInitialHistoryCursor(page.cursor)
        verifiedChat = true
        if !turnChanged {
            activeTurnID = turns.first(where: { $0["status"] == "inProgress" })?["id"]?.string
        }
        if let activeTurnID, let turn = turns.first(where: { $0["id"] == .string(activeTurnID) }) {
            for item in turn["items"]?.array ?? [] where item["type"] == "fileChange" && item["status"] == "inProgress" {
                if let itemID = item["id"]?.string {
                    let key = CodexFileApprovalItem(turn: activeTurnID, item: itemID)
                    if fileApprovalChanges[key] == nil { recordFileApprovalChanges(item["changes"], for: key) }
                }
            }
        }
        let transcript = turns.reversed().compactMap { CodexTranscriptTurn(history: $0) }
        let activeTurn = activeTurnID.flatMap { id in turns.first { $0["id"]?.string == id } }
        if let current = transcript.last(where: { $0.id == activeTurnID }) {
            // A turn can start after the status read. Queue follow-ups until that turn ends
            // when the compact snapshot cannot establish whether it is safe to steer.
            if page.itemsView == .summary || current.isCompactingContext || current.isReviewing {
                markWorkflowTurn(current.id)
            }
        }
        return CodexChatSnapshot(chat: chat, turns: transcript, activeTurnID: activeTurnID,
                                 activeTurnStartedAt: activeTurn.flatMap(Self.turnStartDate),
                                 olderTurnsCursor: olderTurnsCursor,
                                 hasDeferredHistoryDetails: page.itemsView == .summary
                                     && transcript.contains { $0.id != activeTurnID },
                                 compactActiveTurnID: page.itemsView == .summary ? activeTurn?["id"]?.string : nil)
    }

    /// Uses a separate client so historical tool output cannot delay live turns and the composer.
    public func readSavedChatOpeningDetails(_ id: String, turnIDs: Set<String>, readOnly: Bool)
        async throws -> [CodexTranscriptTurn] {
        guard !turnIDs.isEmpty else { return [] }
        try await connect(experimental: true)
        defer { close() }
        if accountFingerprint != nil { _ = try await checkedAccount() }
        try await confirmReadOnlyHistoryScope(id)
        var remaining = turnIDs
        var details: [CodexTranscriptTurn] = []
        var cursor: String?
        var seenCursors = Set<String>()
        for _ in 0..<6 {
            let page = try await savedChatTurnPage(id, cursor: cursor, limit: 3)
            for item in page.turns {
                if let turn = CodexTranscriptTurn(history: item, readOnly: readOnly), remaining.remove(turn.id) != nil {
                    details.append(turn)
                }
            }
            guard !remaining.isEmpty, let next = page.cursor, seenCursors.insert(next).inserted else { break }
            cursor = next
        }
        try await confirmReadOnlyHistoryScope(id)
        try Task.checkCancellation()
        guard !closed else { throw CodexLiveError.connectionClosed }
        return details.reversed()
    }

    private func canPreviewSavedChat(_ id: String) async -> Bool {
        let response = try? await call("thread/list", ["includedThreadIds": .array([.string(id)]),
            "limit": .integer(1), "currentAccountOnly": .boolean(true)])
        guard let thread = response?["data"]?.array?.first(where: { $0["id"] == .string(id) }) else { return false }
        if Self.isUnassigned(thread) {
            do { try await loadProjectRoots(refresh: true) }
            catch { return false }
        }
        return matchesWorkspace(thread)
    }

    private func confirmReadOnlyHistoryScope(_ id: String) async throws {
        do { _ = try await checkedSavedThread(id, refreshProjectRoots: true) }
        catch CodexLiveError.wrongWorkspace {
            close(CodexLiveError.wrongWorkspace)
            throw CodexLiveError.wrongWorkspace
        }
    }

    private func setInitialHistoryCursor(_ cursor: String?) {
        olderTurnsCursor = cursor
        if let cursor { seenHistoryCursors.insert(cursor) }
    }

    private enum SavedChatItemsView: String {
        case full, summary
    }

    private struct SavedChatOpeningPage {
        let turns: [JSON]
        let cursor: String?
        let itemsView: SavedChatItemsView
    }

    private func firstSavedChatPage(_ id: String, limit: Int = initialTurnsLimit, itemsView: SavedChatItemsView = .full)
        async throws -> SavedChatOpeningPage {
        do {
            let page = try await savedChatTurnPage(id, cursor: nil, limit: limit, itemsView: itemsView)
            return SavedChatOpeningPage(turns: page.turns, cursor: page.cursor, itemsView: itemsView)
        } catch CodexLiveError.methodUnavailable {
            let history = try await call("thread/read", ["threadId": .string(id), "includeTurns": .boolean(true)])
            guard let thread = history["thread"], thread["id"]?.string == id, matchesWorkspace(thread),
                  let turns = thread["turns"]?.array else { throw CodexLiveError.invalidResponse }
            return SavedChatOpeningPage(turns: Array(turns.reversed()), cursor: nil, itemsView: .full)
        }
    }

    public func loadOlderSavedChatTurns() async throws -> (turns: [CodexTranscriptTurn], hasOlderTurns: Bool) {
        guard (verifiedChat || readOnlyHistory), let threadID, !fetchingHistory else { throw CodexLiveError.connectionClosed }
        guard let cursor = olderTurnsCursor else { return ([], false) }
        fetchingHistory = true
        defer { fetchingHistory = false }
        if readOnlyHistory { try await confirmReadOnlyHistoryScope(threadID) }
        let page = try await savedChatTurnPage(threadID, cursor: cursor)
        if readOnlyHistory { try await confirmReadOnlyHistoryScope(threadID) }
        if let next = page.cursor, !seenHistoryCursors.insert(next).inserted {
            olderTurnsCursor = nil
            throw CodexLiveError.invalidResponse
        }
        olderTurnsCursor = page.cursor
        return (page.turns.reversed().compactMap { CodexTranscriptTurn(history: $0, readOnly: readOnlyHistory) },
                page.cursor != nil)
    }

    private func savedChatTurnPage(_ threadID: String, cursor: String?, limit: Int = 30,
                                   itemsView: SavedChatItemsView = .full)
        async throws -> (turns: [JSON], cursor: String?) {
        var params: [String: JSON] = [
            "threadId": .string(threadID), "limit": .integer(limit), "itemsView": .string(itemsView.rawValue), "sortDirection": "desc"
        ]
        if let cursor { params["cursor"] = .string(cursor) }
        let history = try await call("thread/turns/list", .object(params))
        guard let turns = history["data"]?.array else { throw CodexLiveError.invalidResponse }
        return (turns, history["nextCursor"]?.string)
    }

    public func discoverSavedChatConfiguration() async {
        guard verifiedChat, let settings = threadSettings else { return }
        emitChat.yield(.configOptions(configOptions))
        var cursor: String?
        var seen = Set<String>()
        var ids = Set<String>()
        var catalog: [CodexCatalogModel] = []
        repeat {
            var params: [String: JSON] = ["includeHidden": .boolean(true), "limit": .integer(100)]
            if let provider = settings.provider { params["modelProvider"] = .string(provider) }
            if let cursor { params["cursor"] = .string(cursor) }
            guard let result = try? await call("model/list", .object(params)),
                  let models = result["data"]?.array else { return }
            catalog.append(contentsOf: models.compactMap(CodexCatalogModel.init).filter { ids.insert($0.id).inserted })
            cursor = result["nextCursor"]?.string
            if let cursor, !seen.insert(cursor).inserted { return }
        } while cursor != nil && seen.count < 20
        modelCatalog = catalog
        emitChat.yield(.configOptions(configOptions))
    }

    public func setSavedChatConfigOption(_ id: String, value: String) async throws -> [SessionConfigOption] {
        guard verifiedChat, let threadID, var settings = threadSettings, !submitting, activeTurnID == nil,
              let option = configOptions.first(where: { $0.id == id }), option.choices.contains(where: { $0.id == value }) else {
            throw CodexLiveError.rejected("This setting is unavailable in this chat right now.")
        }
        var params: [String: JSON] = ["threadId": .string(threadID)]
        switch option.category {
        case .model:
            guard let nextModel = modelCatalog.first(where: { $0.id == value }) else { throw CodexLiveError.invalidResponse }
            settings.model = value
            params["model"] = .string(value)
            if let effort = nextModel.defaultEffort, !nextModel.efforts.contains(where: { $0.id == settings.effort }) {
                params["effort"] = .string(effort)
                settings.effort = effort
            }
        case .thoughtLevel:
            params["effort"] = .string(value)
            settings.effort = value
        case .serviceTier:
            guard let fast = modelCatalog.first(where: { $0.id == settings.model })?.fastTier else { throw CodexLiveError.invalidResponse }
            let tier = value == "fast" ? fast : "default"
            params["serviceTier"] = .string(tier)
            settings.serviceTier = tier
        case .modelConfig, .speed, .executionRuntime:
            throw CodexLiveError.invalidResponse
        }
        let revision = settingsRevision
        _ = try await call("thread/settings/update", .object(params))
        // A settings notification can arrive before the acknowledgment with the server's effective value.
        if settingsRevision == revision { threadSettings = settings }
        return configOptions
    }

    public func savedChatComposerTools() async throws -> CodexComposerToolCatalog {
        guard verifiedChat, let cwd = composerCWD, !cwd.isEmpty, !closed else {
            throw CodexLiveError.connectionClosed
        }
        let scope: JSON = ["cwds": .array([.string(cwd)])]
        async let skills = try? call("skills/list", scope)
        async let plugins = try? call("plugin/installed", scope)
        return await CodexComposerToolCatalog(skills: skills, plugins: plugins, cwd: cwd)
    }

    @discardableResult
    public func sendToSavedChat(_ text: String, attachments: [ChatAttachment] = [],
                                tools: [CodexComposerTool] = [], startOnly: Bool = false,
                                expectedSteeringTurnID: String? = nil) async throws -> CodexMessageDelivery {
        guard verifiedChat, let threadID, !submitting else { throw CodexLiveError.connectionClosed }
        let turnID = activeTurnID
        let staleSteer = CodexLiveError.rejected("The Codex turn changed. Your follow-up is still in the composer.")
        if let expectedSteeringTurnID, turnID != expectedSteeringTurnID { throw staleSteer }
        if let turnID, startOnly || workflowTurnID == turnID {
            throw CodexLiveError.rejected("Codex is already working on this chat.")
        }
        submitting = true
        defer { submitting = false }
        let (input, directory) = try await savedChatInput(text, attachments: attachments, tools: tools)
        if closed {
            await removeUnsentAttachments(directory)
            throw CodexLiveError.connectionClosed
        }
        if let expectedSteeringTurnID, activeTurnID != expectedSteeringTurnID {
            await removeUnsentAttachments(directory)
            throw staleSteer
        }
        if let current = activeTurnID, current != turnID {
            await removeUnsentAttachments(directory)
            throw CodexLiveError.rejected("The Codex turn changed while the attachments were uploading. Send again to use the current turn.")
        }
        if let turnID {
            do {
                let result = try await call("turn/steer", [
                    "threadId": .string(threadID), "expectedTurnId": .string(turnID), "input": input
                ])
                guard result["turnId"]?.string == turnID else { throw CodexLiveError.wrongTurn }
                return .steered(turnID: turnID)
            } catch CodexLiveError.rejected(let message)
                where message == "no active turn to steer" && (activeTurnID == turnID || activeTurnID == nil) {
                if expectedSteeringTurnID != nil {
                    await removeUnsentAttachments(directory)
                    throw staleSteer
                }
                // App Server explicitly rejected the input before the completion notification arrived.
            }
        }
        var params: [String: JSON] = ["threadId": .string(threadID), "input": input]
        if let selectedMode, let settings = threadSettings, let preset = collaborationPresets[selectedMode] {
            params["collaborationMode"] = preset.parameters(mode: selectedMode, settings: settings)
        }
        let result = try await call("turn/start", .object(params))
        guard let turn = result["turn"], let id = turn["id"]?.string else { throw CodexLiveError.invalidResponse }
        acceptStartedTurn(turn, id: id, replacing: turnID)
        return .started(turnID: id)
    }

    // Like Codex's TUI, stage files on the app-server host before referencing them in a turn.
    private func savedChatInput(_ rawText: String, attachments: [ChatAttachment],
                                tools: [CodexComposerTool] = []) async throws -> (JSON, String?) {
        let text = AssistantCitation.expandForProvider(rawText)
        var input: [JSON] = text.isEmpty && (!attachments.isEmpty || !tools.isEmpty)
            ? [] : [["type": "text", "text": .string(text)]]
        input.append(contentsOf: tools.map(\.input))
        guard !attachments.isEmpty else { return (.array(input), nil) }
        guard attachments.count <= ChatAttachment.maxCount,
              attachments.reduce(0, { $0 + $1.data.count }) <= ChatAttachment.codexByteLimit else {
            throw CodexLiveError.rejected("A message can include up to four attachments and 8 MB total.")
        }
        guard let codexHome, codexHome.hasPrefix("/") else {
            throw CodexLiveError.rejected("Update Codex on the paired host to send attachments.")
        }
        let directory = "\(codexHome)/attachments/\(UUID().uuidString.lowercased())"
        do {
            try await call("fs/createDirectory", ["path": .string(directory), "recursive": .boolean(true)])
            for (index, attachment) in attachments.enumerated() {
                let path = "\(directory)/\(index + 1)-\(attachment.hostFilename)"
                try await call("fs/writeFile", ["path": .string(path), "dataBase64": .string(attachment.data.base64EncodedString())])
                if attachment.imageMIMEType != nil {
                    input.append(["type": "localImage", "path": .string(path)])
                } else {
                    input.append(["type": "text", "text": .string(attachment.reference(to: path))])
                }
            }
        } catch {
            await removeUnsentAttachments(directory)
            throw error
        }
        return (.array(input), directory)
    }

    public func readTranscriptPhoto(at path: String) async throws -> Data {
        guard let codexHome, codexHome.hasPrefix("/") else { throw CodexLiveError.invalidResponse }
        let directory = URL(fileURLWithPath: codexHome).standardizedFileURL.appending(path: "attachments")
        let photo = URL(fileURLWithPath: path)
        let parent = photo.deletingLastPathComponent()
        guard photo.path == photo.standardizedFileURL.path,
              parent.deletingLastPathComponent().path == directory.path,
              UUID(uuidString: parent.lastPathComponent) != nil else { throw CodexLiveError.invalidResponse }
        let result = try await call("fs/readFile", ["path": .string(path)])
        guard let encoded = result["dataBase64"]?.string, encoded.utf8.count <= ChatAttachment.codexByteLimit * 2,
              let data = Data(base64Encoded: encoded), data.count <= ChatAttachment.codexByteLimit else {
            throw CodexLiveError.invalidResponse
        }
        return data
    }

    public func readGeneratedImage(at path: String) async throws -> Data {
        guard let codexHome, codexHome.hasPrefix("/") else { throw CodexLiveError.invalidResponse }
        let root = URL(fileURLWithPath: codexHome).standardizedFileURL.appending(path: "generated_images")
        let photo = URL(fileURLWithPath: path)
        let parent = photo.deletingLastPathComponent()
        guard photo.path == photo.standardizedFileURL.path,
              parent.deletingLastPathComponent().path == root.path,
              ["png", "jpg", "jpeg", "webp"].contains(photo.pathExtension.lowercased()) else {
            throw CodexLiveError.invalidResponse
        }
        let result = try await call("fs/readFile", ["path": .string(path)])
        guard let data = TranscriptPhoto.imageData(result["dataBase64"]?.string) else {
            throw CodexLiveError.invalidResponse
        }
        return data
    }

    public func readDemoMedia(_ assetID: UUID) async throws -> DemoAssetPayload {
        guard let codexHome, codexHome.hasPrefix("/") else { throw DemoAssetError.unavailable }
        let root = URL(fileURLWithPath: codexHome).standardizedFileURL.appending(path: "riptide-demos")
        let ref = assetID.uuidString.lowercased()
        let binPath = root.appending(path: "\(ref).bin").path
        let metaPath = root.appending(path: "\(ref).json").path

        var mimeType = "application/octet-stream"
        var sha256: String?
        if let metaResult = try? await call("fs/readFile", ["path": .string(metaPath)]),
           let encodedMeta = metaResult["dataBase64"]?.string,
           let metaData = Data(base64Encoded: encodedMeta),
           let metaObj = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] {
            if let mime = metaObj["mimeType"] as? String, !mime.isEmpty { mimeType = mime }
            if let digest = metaObj["sha256"] as? String, !digest.isEmpty { sha256 = digest }
        }

        let result = try await call("fs/readFile", ["path": .string(binPath)])
        guard let encoded = result["dataBase64"]?.string,
              let data = Data(base64Encoded: encoded),
              !data.isEmpty,
              data.count <= DemoArtifact.maxAssetByteLimit,
              DemoArtifact.verifyDigest(data, expectedSHA256: sha256) else {
            throw DemoAssetError.corruptAsset
        }
        return DemoAssetPayload(data: data, mimeType: mimeType, sha256: sha256)
    }

    public func readChangedFile(_ file: CodeReviewDiff.File, in chatID: String) async throws -> CodeReviewSource {
        guard let changedPath = file.newPath else {
            throw CodexLiveError.rejected("This file was deleted. Its previous contents are available in the diff.")
        }
        guard verifiedChat, threadID == chatID else { throw CodexLiveError.wrongWorkspace }
        let response = try await call("thread/read", ["threadId": .string(chatID), "includeTurns": .boolean(false)])
        guard let thread = response["thread"], thread["id"]?.string == chatID,
              matchesWorkspace(thread), threadID == chatID, let cwd = thread["cwd"]?.string,
              let path = CodeReviewSource.relativePath(for: changedPath, in: cwd) else {
            throw CodexLiveError.rejected("This file is outside the current chat workspace or its path is unavailable.")
        }
        guard CodeReviewSource.supportsLocalEnvironment(thread["environments"], cwd: cwd) else {
            throw CodexLiveError.rejected("This chat uses an execution environment that source preview can’t open.")
        }
        let result = try await call("command/exec", [
            "command": .array(CodeReviewSource.readCommand(cwd: cwd, path: path).map(JSON.string)),
            "cwd": .string(cwd), "env": ["PATH": .string(CodeReviewSource.interpreterPath)],
            "outputBytesCap": .integer(CodeReviewSource.base64Limit + 256),
            "timeoutMs": .integer(5_000)
        ])
        guard threadID == chatID else { throw CodexLiveError.wrongWorkspace }
        switch result["exitCode"]?.integer {
        case 0: break
        case 2: throw CodexLiveError.rejected("This file is missing from the current workspace.")
        case 3: throw CodexLiveError.rejected("This file could not be opened as a regular file in the workspace.")
        case 4: throw CodexLiveError.rejected("This file exceeds the 96 KB source preview limit.")
        case 5: throw CodexLiveError.rejected("Only UTF-8 text files can be opened.")
        default: throw CodexLiveError.rejected("The paired host could not open this source file.")
        }
        guard let output = result["stdout"]?.string, output.utf8.count <= CodeReviewSource.base64Limit,
              let bytes = Data(base64Encoded: output), bytes.count <= CodeReviewSource.byteLimit,
              let text = String(data: bytes, encoding: .utf8),
              text.unicodeScalars.allSatisfy(CodeReviewSource.isTextScalar) else {
            throw CodexLiveError.invalidResponse
        }
        return CodeReviewSource(path: path, text: text)
    }

    private func removeUnsentAttachments(_ directory: String?) async {
        guard let directory else { return }
        _ = try? await call("fs/remove", ["path": .string(directory), "recursive": .boolean(true)])
    }

    public func answer(_ approval: CodexChatApproval, allow: Bool) async throws {
        try await answer(approval, decision: allow ? .accept : .decline)
    }

    public func answer(_ approval: CodexChatApproval, decision: CodexApprovalDecision) async throws {
        guard verifiedChat, !closed, let id = approvals.first(where: { $0.value.id == approval.id })?.key,
              let current = approvals[id], current.decisions.contains(decision),
              current.turnID == nil || current.turnID == activeTurnID,
              !decision.grantsAccess || current == approval,
              responsesInFlight.insert(id).inserted else { throw CodexLiveError.expiredApproval }
        do {
            try await send(JSON.reply(id, result: current.reply(decision)))
        } catch {
            responsesInFlight.remove(id)
            throw error
        }
    }

    public func answerInput(_ request: CodexChatApproval, values: [String: String]) async throws {
        guard verifiedChat, !closed, let id = approvals.first(where: { $0.value.id == request.id })?.key,
              let current = approvals[id], current.isInput, let questions = current.questions,
              questions.count == values.count else { throw CodexLiveError.expiredApproval }
        var answers: [String: JSON] = [:]
        for question in questions {
            guard let value = values[question.id], question.accepts(value) else {
                throw CodexLiveError.rejected("Answer each question using an offered choice or an allowed text response.")
            }
            answers[question.id] = ["answers": .array([.string(value)])]
        }
        guard responsesInFlight.insert(id).inserted else { throw CodexLiveError.expiredApproval }
        do {
            try await send(JSON.reply(id, result: ["answers": .object(answers)]))
        } catch {
            responsesInFlight.remove(id)
            throw error
        }
    }

    public func interruptSavedTurn() async throws {
        guard verifiedChat, let threadID, let activeTurnID else { throw CodexLiveError.noActiveTurn }
        _ = try await call("turn/interrupt", ["threadId": .string(threadID), "turnId": .string(activeTurnID)])
    }

    public func pairingFingerprint() async throws -> String {
        if reader == nil { try await connect(experimental: true) }
        let reply = try await checkedAccount()
        guard let fingerprint = Self.fingerprint(reply) else { throw CodexLiveError.accountUnidentified }
        return fingerprint
    }

    func projectCatalog() async throws -> CodexProjectCatalog {
        let fingerprint = try await bindProjectCatalog()
        for _ in 0..<2 {
            let revision = projectCatalogRevision
            guard let projects = try await readProjectCatalog(at: revision) else { continue }
            _ = try await checkedAccount()
            if projectCatalogRevision == revision {
                return CodexProjectCatalog(accountFingerprint: fingerprint, projects: projects)
            }
        }
        throw CodexLiveError.rejected("Codex projects changed while loading. Refresh to try again.")
    }

    private func readProjectCatalog(at revision: Int) async throws -> [CodexProject]? {
        var projects: [CodexProject] = []
        var cursor: String?
        var cursors = Set<String>()
        var ids = Set<String>()
        repeat {
            var params: [String: JSON] = ["limit": .integer(50), "sortKey": "position", "sortDirection": "asc"]
            if let cursor { params["cursor"] = .string(cursor) }
            let result = try await call("project/list", .object(params))
            guard projectCatalogRevision == revision else { return nil }
            guard let rows = result["data"]?.array else { throw CodexLiveError.invalidResponse }
            for row in rows {
                guard let project = CodexProject(row), ids.insert(project.id).inserted else {
                    throw CodexLiveError.invalidResponse
                }
                projects.append(project)
            }
            cursor = result["nextCursor"]?.string
            if let cursor, !cursors.insert(cursor).inserted || cursors.count >= 100 {
                throw CodexLiveError.invalidResponse
            }
        } while cursor != nil
        return projects
    }

    private func bindProjectCatalog() async throws -> String {
        let fingerprint = try await pairingFingerprint()
        catalogFingerprint = fingerprint
        return fingerprint
    }

    private func readProject(_ id: String) async throws -> CodexProject {
        let response = try await call("project/read", ["projectId": .string(id)])
        guard let project = CodexProject(response["project"]), project.id == id else {
            throw CodexLiveError.invalidResponse
        }
        return project
    }

    func addProject(name: String, folder: String, idempotencyKey: UUID) async throws -> CodexProject {
        guard let name = CodexProject.validName(name), let folder = CodexProject.directoryPath(folder) else {
            throw CodexLiveError.rejected("Enter a project name and an absolute folder path on the host.")
        }
        _ = try await bindProjectCatalog()
        try await verifyProjectDirectory(folder)
        let response = try await call("project/create", [
            "name": .string(name), "roots": .array([["path": .string(folder)]]), "idempotencyKey": .string(idempotencyKey.uuidString)
        ])
        guard let project = CodexProject(response["project"]) else { throw CodexLiveError.invalidResponse }
        return project
    }

    func projectSubfolders(root: String, components: [String]) async throws -> [String] {
        guard var path = CodexProject.directoryPath(root), components.count <= 12,
              components.allSatisfy(CodexProject.validDirectoryName) else {
            throw CodexLiveError.rejected("Enter a specific absolute folder on the host before browsing.")
        }
        _ = try await bindProjectCatalog()
        try await verifyProjectDirectory(path)
        for component in components {
            path += "/" + component
            guard CodexProject.validPath(path) != nil else { throw CodexLiveError.invalidResponse }
            try await verifyProjectDirectory(path)
        }
        let result = try await call("fs/readDirectory", ["path": .string(path)])
        guard let entries = result["entries"]?.array else { throw CodexLiveError.invalidResponse }
        let folders = entries.compactMap { entry -> String? in
            guard entry["isDirectory"] == .boolean(true), let name = entry["fileName"]?.string,
                  CodexProject.validDirectoryName(name), !name.hasPrefix(".") else { return nil }
            return name
        }
        return Set(folders).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func verifyProjectDirectory(_ path: String) async throws {
        let metadata = try await call("fs/getMetadata", ["path": .string(path)])
        guard metadata["isDirectory"] == .boolean(true), metadata["isSymlink"] == .boolean(false) else {
            throw CodexLiveError.rejected("Choose a folder on the host. Symbolic links can’t be opened here.")
        }
    }

    func renameProject(_ id: String, name: String) async throws -> CodexProject {
        guard let name = CodexProject.validName(name) else {
            throw CodexLiveError.rejected("Enter a project name.")
        }
        _ = try await bindProjectCatalog()
        let response = try await call("project/update", ["projectId": .string(id), "name": .string(name)])
        guard let project = CodexProject(response["project"]), project.id == id else {
            throw CodexLiveError.invalidResponse
        }
        return project
    }

    func removeProject(_ id: String) async throws {
        _ = try await bindProjectCatalog()
        _ = try await call("project/delete", ["projectId": .string(id)])
    }

    private func checkedAccount() async throws -> JSON {
        try await call("account/read", ["refreshToken": .boolean(false)])
    }

    private static func fingerprint(_ response: JSON) -> String? {
        guard response["account"]?["type"] == "chatgpt",
              let accountID = response["workspaceRouting"]?["chatgptAccountId"]?.string,
              !accountID.isEmpty else { return nil }
        let email = response["account"]?["email"]?.string ?? ""
        let identity = "\(accountID)\u{0}\(email)"
        return Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    public func attach() async throws -> CodexLiveTurn {
        try await connect(experimental: projectID != nil)
        if accountFingerprint != nil { _ = try await checkedAccount() }
        try await loadProjectRoots()

        var params = try threadListScope()
        params["limit"] = .integer(20)
        if projectID != nil { params["currentAccountOnly"] = .boolean(true) }
        var activeThreads = try await activeChatIDs(params)
        if let unassignedThreadScope {
            let unassignedParams = params.merging(unassignedThreadScope) { _, replacement in replacement }
            activeThreads.formUnion(try await activeChatIDs(unassignedParams))
        }
        guard activeThreads.count < 2 else { throw CodexLiveError.multipleActiveThreads }
        guard let selected = activeThreads.first else { throw CodexLiveError.noActiveTurn }
        threadID = selected

        let resume: JSON
        if projectID != nil {
            resume = try await resumeSavedThread(selected)
        } else {
            resume = try await call("thread/resume", ["threadId": .string(selected), "excludeTurns": .boolean(true)])
            guard resume["thread"]?["id"]?.string == selected else { throw CodexLiveError.invalidResponse }
        }
        let history = try await call("thread/turns/list", [
            "threadId": .string(selected), "limit": .integer(3), "itemsView": "full", "sortDirection": "desc"
        ])
        guard let turn = history["data"]?.array?.first(where: { $0["status"] == "inProgress" }),
              let inFlight = turn["id"]?.string,
              !joiningEvents.contains(where: {
                  if case .completed(let id, _) = $0 { return id == inFlight }
                  return false
              }) else { throw CodexLiveError.noActiveTurn }
        let userItem = turn["items"]?.array?.first(where: { $0["type"] == "userMessage" })
        let prompt = userItem?["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: "\n")
        activeTurnID = inFlight
        joined = true
        for event in joiningEvents where event.turnID == inFlight { emit.yield(event) }
        joiningEvents.removeAll()
        let compactions = (turn["items"]?.array ?? []).compactMap {
            ContextCompaction(historicalItem: $0, turnInProgress: true)
        }
        return CodexLiveTurn(threadID: selected, turnID: inFlight, startedAt: Self.turnStartDate(turn),
                             model: resume["model"]?.string,
                             prompt: prompt, compactions: compactions)
    }

    private func activeChatIDs(_ params: [String: JSON]) async throws -> Set<String> {
        let listing = try await call("thread/list", .object(params))
        guard let entries = listing["data"]?.array else { throw CodexLiveError.invalidResponse }
        return Set(entries.compactMap { thread in
            guard matchesWorkspace(thread), thread["status"]?["type"] == "active" else { return nil }
            return thread["id"]?.string
        })
    }

    @discardableResult
    public func steer(_ text: String, expected turn: CodexLiveTurn, attachments: [ChatAttachment] = []) async throws -> String {
        guard threadID == turn.threadID, activeTurnID == turn.turnID, !submitting else { throw CodexLiveError.noActiveTurn }
        submitting = true
        defer { submitting = false }
        let (input, directory) = try await savedChatInput(text, attachments: attachments)
        guard activeTurnID == turn.turnID, !closed else {
            await removeUnsentAttachments(directory)
            throw CodexLiveError.noActiveTurn
        }
        let result = try await call("turn/steer", [
            "threadId": .string(turn.threadID),
            "expectedTurnId": .string(turn.turnID),
            "input": input
        ])
        guard result["turnId"]?.string == turn.turnID else { throw CodexLiveError.wrongTurn }
        return turn.turnID
    }

    public func close() { close(CodexLiveError.connectionClosed) }

    public func subscriptionVoices() async throws -> [String] {
        if reader == nil {
            try await connect(experimental: true)
            _ = try await checkedAccount()
        }
        let catalog = try await call("thread/realtime/listVoices", [:])["voices"]
        guard let values = (catalog?["v3"] ?? catalog?["v1"])?.array else { throw CodexLiveError.invalidResponse }
        return values.compactMap(\.string)
    }

    public func startSubscriptionCall(offer: String, threadID: String? = nil, voice: String? = nil) async throws
        -> AsyncThrowingStream<CodexCallEvent, any Error> {
        guard offer.hasPrefix("v=0"), offer.utf8.count <= 65_536 else { throw CodexLiveError.invalidResponse }
        guard !endingVoice, voiceAttempt == nil else { throw CodexLiveError.rejected("A call is already open or ending.") }
        let attempt = UUID()
        voiceAttempt = attempt
        do {
            return try await openVoice(offer: offer, on: threadID, voice: voice, attempt: attempt)
        } catch {
            if voiceAttempt == attempt { await endSubscriptionCall() }
            throw error
        }
    }

    private func openVoice(offer: String, on threadID: String?, voice: String?, attempt: UUID) async throws
        -> AsyncThrowingStream<CodexCallEvent, any Error> {
        if verifiedChat {
            guard let threadID, threadID == self.threadID else { throw CodexLiveError.wrongWorkspace }
        } else {
            try await connect(experimental: true)
        }
        let account = try await checkedAccount()
        guard account["account"]?["type"] == "chatgpt" else { throw CodexLiveError.requiresChatGPTSignIn }
        guard voiceAttempt == attempt else { throw CancellationError() }
        let id: String
        if let threadID {
            if !verifiedChat { _ = try await resumeSavedThread(threadID) }
            id = threadID
        } else {
            var params = try threadListScope()
            params["modelProvider"] = "openai"
            params["ephemeral"] = .boolean(true)
            params["sandbox"] = "read-only"
            params["approvalPolicy"] = "never"
            params["environments"] = .array([])
            params["developerInstructions"] = "This is an isolated voice call. Do not use tools or take external actions."
            let created = try await call("thread/start", .object(params))
            guard let createdID = created["thread"]?["id"]?.string,
                  matchesNewChatScope(created["thread"]) else { throw CodexLiveError.invalidResponse }
            id = createdID
        }
        guard voiceAttempt == attempt else { throw CancellationError() }
        let (stream, continuation) = AsyncThrowingStream<CodexCallEvent, any Error>
            .makeStream(bufferingPolicy: .bufferingNewest(2))
        emitVoice = continuation
        voiceThreadID = id
        var params: [String: JSON] = [
            "threadId": .string(id), "version": "v3", "model": "gpt-live-1.1-codex",
            "outputModality": "audio", "includeStartupContext": .boolean(threadID != nil),
            "voiceSessionId": .string(attempt.uuidString.lowercased()),
            "transport": ["type": "webrtc", "sdp": .string(offer)]
        ]
        if let voice { params["voice"] = .string(voice) }
        _ = try await call("thread/realtime/start", .object(params))
        return stream
    }

    @discardableResult
    public func endSubscriptionCall() async -> [VoiceTranscriptLine] {
        guard !endingVoice else { return [] }
        endingVoice = true
        defer { endingVoice = false }
        voiceAttempt = nil
        if let id = voiceThreadID, !closed {
            _ = try? await call("thread/realtime/stop", ["threadId": .string(id)], timeout: .seconds(4))
            // Keep receiving speech through the close notification, including the final utterance.
            for _ in 0..<15 where voiceThreadID != nil && !closed {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            }
        }
        voiceThreadID = nil
        voiceSessionID = nil
        emitVoice?.finish()
        emitVoice = nil
        let canonical = canonicalVoiceTranscript.lines
        let lines = canonical.isEmpty ? legacyVoiceTranscript.lines : canonical
        canonicalVoiceTranscript = VoiceTranscript()
        voiceItemRoles.removeAll()
        legacyVoiceTranscript = VoiceTranscript()
        if !verifiedChat { close() }
        return lines
    }

    private func checkedSavedThread(_ id: String, refreshProjectRoots: Bool = false) async throws -> CodexChatSummary {
        let params: JSON = ["threadId": .string(id), "includeTurns": .boolean(false)]
        let read = try await call("thread/read", params)
        if Self.isUnassigned(read["thread"]) { try await loadProjectRoots(refresh: refreshProjectRoots) }
        guard let thread = read["thread"], let chat = scopedChat(thread), chat.id == id else {
            throw CodexLiveError.wrongWorkspace
        }
        return chat
    }

    private func resumeSavedThread(_ id: String) async throws -> JSON {
        _ = try await checkedSavedThread(id)
        return try await resumeCheckedSavedThread(id)
    }

    private func resumeSavedThreadWithFirstPage(_ id: String, limit: Int, itemsView: SavedChatItemsView) async throws -> JSON {
        do {
            return try await resumeCheckedSavedThread(id, initialPage: (limit, itemsView))
        } catch CodexLiveError.methodUnavailable(let reason) where reason == "list_turns is not supported yet" {
            // Some server backends support live resume before they support the optional history page.
            return try await resumeCheckedSavedThread(id)
        }
    }

    private func resumeCheckedSavedThread(_ id: String, initialPage: (limit: Int, itemsView: SavedChatItemsView)? = nil)
        async throws -> JSON {
        var resumeParams: [String: JSON] = ["threadId": .string(id), "excludeTurns": .boolean(true)]
        if let initialPage {
            resumeParams["initialTurnsPage"] = ["limit": .integer(initialPage.limit), "sortDirection": "desc",
                                                  "itemsView": .string(initialPage.itemsView.rawValue)]
        }
        let resume = try await call("thread/resume", .object(resumeParams))
        guard resume["thread"]?["id"]?.string == id,
              matchesWorkspace(resume["thread"]) else { throw CodexLiveError.wrongWorkspace }
        return resume
    }

    private func connect(experimental: Bool) async throws {
        guard !closed, reader == nil else { throw CodexLiveError.connectionClosed }
        reader = Task { [weak self, transport] in
            do {
                for try await data in transport.incoming {
                    try Task.checkCancellation()
                    await self?.receive(data)
                }
                await self?.close()
            } catch {
                await self?.close(error)
            }
        }
        var parameters: JSON = ["clientInfo": ["name": "riptide", "title": "Riptide", "version": "0.1.0"]]
        if experimental {
            parameters = [
                "clientInfo": parameters["clientInfo"] ?? [:],
                "capabilities": ["experimentalApi": .boolean(true), "requestAttestation": .boolean(false)]
            ]
        }
        codexHome = try await call("initialize", parameters)["codexHome"]?.string
        try await send(["method": "initialized"])
    }

    private func send(_ message: JSON) async throws {
        try await transport.send(JSONEncoder().encode(message))
    }

    private func call(_ method: String, _ params: JSON, timeout duration: Duration = .seconds(12)) async throws -> JSON {
        try Task.checkCancellation()
        guard !closed else { throw CodexLiveError.connectionClosed }
        nextID += 1
        let id = JSON.integer(nextID)
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            await self?.fail(id, CodexLiveError.timedOut)
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = (method, continuation)
                Task {
                    guard pending[id] != nil else { return }
                    do { try await send(["id": id, "method": .string(method), "params": params]) }
                    catch { fail(id, error) }
                }
            }
        } onCancel: {
            Task { await self.fail(id, CancellationError()) }
        }
    }

    private func receive(_ data: Data) {
        guard let packet = try? JSONDecoder().decode(JSON.self, from: data) else { return }
        if let method = packet["method"]?.string {
            if catalogFingerprint != nil, method == "project/changed", packet["id"] == nil {
                projectCatalogRevision += 1
                return
            }
            if (accountFingerprint != nil || catalogFingerprint != nil) && method == "account/updated" && packet["id"] == nil {
                // App Server can publish the initial account state before replying to the first account/read.
                // That reply must match the pairing before any project or chat request proceeds.
                if verifiedAccount || packet["params"]?["reason"] != "workspaceRoutingReady" {
                    close(CodexLiveError.accountChanged)
                }
                return
            }
            if let projectID, let threadID, method == "thread/project/updated", packet["id"] == nil,
               let params = packet["params"], params["threadId"]?.string == threadID,
               params["projectId"]?.string != projectID {
                close(CodexLiveError.wrongWorkspace)
                return
            }
            if method.hasPrefix("thread/realtime/"), packet["id"] == nil, let voiceThreadID,
               let params = packet["params"], params["threadId"]?.string == voiceThreadID {
                switch method {
                case "thread/realtime/sdp":
                    if let sdp = params["sdp"]?.string, sdp.hasPrefix("v=0"), sdp.utf8.count <= 65_536 {
                        emitVoice?.yield(.answer(sdp))
                    } else {
                        emitVoice?.finish(throwing: CodexLiveError.invalidResponse)
                    }
                case "thread/realtime/error":
                    emitVoice?.finish(throwing: CodexLiveError.rejected(params["message"]?.string ?? "Codex voice failed."))
                case "thread/realtime/closed":
                    self.voiceThreadID = nil
                    emitVoice?.finish()
                case "thread/realtime/started":
                    voiceSessionID = params["realtimeSessionId"]?.string ?? voiceSessionID
                case "thread/realtime/item/started", "thread/realtime/item/completed":
                    if let item = params["item"] { receiveVoiceItem(item, final: method.hasSuffix("/completed")) }
                case "thread/realtime/item/transcript/delta":
                    if let id = params["itemId"]?.string, let role = voiceItemRoles[id], let text = params["delta"]?.string {
                        canonicalVoiceTranscript.append(role: role, text: text, itemID: id, final: false)
                    }
                case "thread/realtime/transcript/delta", "thread/realtime/transcript/done":
                    let final = method.hasSuffix("/done")
                    if let role = params["role"]?.string.flatMap(ChatRole.init(rawValue:)),
                       let text = params[final ? "text" : "delta"]?.string {
                        legacyVoiceTranscript.append(role: role, text: text, final: final)
                    }
                default:
                    break
                }
                return
            }
            if savedChat, let threadID, let params = packet["params"], params["threadId"]?.string == threadID {
                receiveSavedChat(method, requestID: packet["id"], params: params)
                return
            }
            guard packet["id"] == nil, let threadID, let params = packet["params"],
                  params["threadId"]?.string == threadID, let event = Self.event(method, params) else { return }
            if !joined {
                if joiningEvents.count == 256 { joiningEvents.removeFirst() }
                joiningEvents.append(event)
            } else if event.turnID == activeTurnID {
                if case .completed = event { activeTurnID = nil }
                emit.yield(event)
            }
        } else if let id = packet["id"], let request = pending.removeValue(forKey: id) {
            if let reason = packet["error"]?["message"]?.string {
                let code = packet["error"]?["code"]?.integer
                let unsupported = code == -32601 ||
                    (code == -32600 && reason.hasPrefix("Invalid request: unknown variant `\(request.method)`"))
                let error: CodexLiveError
                if unsupported {
                    error = request.method == "project/list" ? .projectCatalogUnavailable : .methodUnavailable(reason)
                } else {
                    error = .rejected(reason)
                }
                request.continuation.resume(throwing: error)
            } else if let result = packet["result"] {
                if request.method == "account/read", let expected = accountFingerprint ?? catalogFingerprint {
                    guard Self.fingerprint(result) == expected else {
                        close(CodexLiveError.accountChanged)
                        request.continuation.resume(throwing: CodexLiveError.accountChanged)
                        return
                    }
                    verifiedAccount = true
                }
                request.continuation.resume(returning: result)
            } else {
                request.continuation.resume(throwing: CodexLiveError.invalidResponse)
            }
        }
    }

    private func receiveVoiceItem(_ item: JSON, final: Bool) {
        guard let session = item["realtimeSessionId"]?.string,
              voiceSessionID == nil || voiceSessionID == session else { return }
        if item["type"] == "realtimeSessionStarted" {
            voiceSessionID = session
            return
        }
        let transcript = item["type"] == "frame" ? item["channels"]?["voice_transcript"] : item
        guard item["type"] == "transcriptSegment" || item["type"] == "frame",
              let id = item["id"]?.string,
              let role = transcript?["role"]?.string.flatMap(ChatRole.init(rawValue:)),
              let text = transcript?["text"]?.string else { return }
        voiceSessionID = session
        if final {
            voiceItemRoles[id] = nil
        } else if voiceItemRoles.count < 1_000 {
            voiceItemRoles[id] = role
        }
        canonicalVoiceTranscript.append(role: role, text: text, itemID: id, final: final)
    }

    private func receiveSavedChat(_ method: String, requestID: JSON?, params: JSON) {
        if let requestID, requestID.rpcID {
            guard approvals[requestID] == nil else { return }
            if let turnID = params["turnId"]?.string,
               turnID == latestCompletedTurn || (activeTurnID != nil && turnID != activeTurnID) { return }
            var approval = CodexChatApproval(method: method, params: params)
            if let item = approval.fileItem, let changes = fileApprovalChanges[item], !changes.isEmpty {
                approval.fileChanges = changes
            }
            approvals[requestID] = approval
            emitChat.yield(.approval(approval))
            return
        }
        if method == "serverRequest/resolved", let id = params["requestId"] {
            resolveApproval(id)
            return
        }
        if method == "thread/settings/updated", let value = params["threadSettings"], let settings = CodexThreadSettings(value) {
            let previous = configOptions
            if threadSettings?.model != settings.model { emitChat.yield(.context(nil)) }
            threadSettings = settings
            settingsRevision += 1
            if let mode = value["collaborationMode"]?["mode"]?.string.flatMap(CodexCollaborationMode.init(rawValue:)) {
                if selectedMode != mode { selectedMode = nil }
                collaborationMode = mode
                modeRevision += 1
                emitCollaborationMode()
            }
            if configOptions != previous { emitChat.yield(.configOptions(configOptions)) }
            return
        }
        if method == "thread/goal/cleared" {
            updateGoal(nil)
            return
        }
        if method == "thread/goal/updated", let threadID, let value = params["goal"],
           let goal = CodexChatGoal(value, threadID: threadID) {
            updateGoal(goal)
            return
        }
        if method == "turn/started", let turn = params["turn"], let id = turn["id"]?.string {
            let startedAt = Self.turnStartDate(turn)
            guard id != latestCompletedTurn, id != activeTurnID || startedAt != nil else { return }
            turnChanged = true
            if activeTurnID != id { workflowTurnID = nil }
            activeTurnID = id
            emitChat.yield(.turnStarted(id, startedAt: startedAt))
            if let compactionStart {
                self.compactionStart = nil
                markWorkflowTurn(id)
                compactionStart.yield(())
            }
            return
        }
        if let reportedTurn = params["turnId"]?.string,
           reportedTurn == latestCompletedTurn || (activeTurnID != nil && reportedTurn != activeTurnID) { return }
        if method == "turn/completed", let reportedTurn = params["turn"]?["id"]?.string,
           reportedTurn == latestCompletedTurn || (activeTurnID != nil && reportedTurn != activeTurnID) { return }
        receiveFileApprovalContext(method, params: params)
        if method == "item/plan/delta", let turn = params["turnId"]?.string,
           let id = params["itemId"]?.string, let text = params["delta"]?.string {
            emitChat.yield(.planDelta(turnID: turn, itemID: id, text: text))
            return
        }
        if method == "item/started" || method == "item/completed",
           let turn = params["turnId"]?.string, let item = params["item"],
           let artifact = CodexTurnArtifact(item, starting: method == "item/started") {
            if artifact.kind == .reviewTarget, activeTurnID == turn { markWorkflowTurn(turn) }
            emitChat.yield(.artifact(artifact, turnID: turn))
            return
        }
        if let progress = CodexWorkDecoder.decode(method, params) { emitChat.yield(.progress(progress)) }
        if method == "error", let message = params["error"]?["message"]?.string {
            emitChat.yield(.issue(params["willRetry"] == .boolean(true)
                                  ? "Codex is reconnecting…" : String(message.prefix(600))))
        }
        if method == "item/started", let item = params["item"],
           let message = CodexChatMessage(item, starting: item["type"] == "agentMessage") {
            emitChat.yield(.message(message, turnID: params["turnId"]?.string ?? activeTurnID))
        }
        if method == "item/completed", let item = params["item"], let change = CodexFileChange(item),
           let turnID = params["turnId"]?.string ?? activeTurnID {
            emitChat.yield(.fileChange(change, turnID: turnID))
        }
        if method == "item/completed", let item = params["item"], let message = CodexChatMessage(item) {
            emitChat.yield(.message(message, turnID: params["turnId"]?.string ?? activeTurnID))
            if message.role == .assistant { return }
        }
        if method == "thread/realtime/item/completed", let item = params["item"],
           item["type"] == "transcriptSegment", let id = item["id"]?.string,
           let roleName = item["role"]?.string, let role = ChatRole(rawValue: roleName),
           let text = item["text"]?.string, !text.isEmpty {
            emitChat.yield(.message(CodexChatMessage(id: id, role: role, text: text, streaming: false), turnID: activeTurnID))
        }
        if let event = Self.event(method, params) {
            if case .completed(let id, _) = event {
                turnChanged = true
                latestCompletedTurn = id
                if activeTurnID == id {
                    activeTurnID = nil
                    workflowTurnID = nil
                }
                for (requestID, approval) in approvals where approval.turnID == id { resolveApproval(requestID) }
                fileApprovalChanges = fileApprovalChanges.filter { $0.key.turn != id }
            }
            emitChat.yield(.live(event))
        }
    }

    private func acceptStartedTurn(_ turn: JSON, id: String, replacing previous: String? = nil) {
        let startedAt = Self.turnStartDate(turn)
        if latestCompletedTurn != id, activeTurnID == nil || activeTurnID == previous
            || (activeTurnID == id && startedAt != nil) {
            activeTurnID = id
            emitChat.yield(.turnStarted(id, startedAt: startedAt))
        }
    }

    private func markWorkflowTurn(_ id: String) {
        guard workflowTurnID != id else { return }
        workflowTurnID = id
        emitChat.yield(.workflowTurn(id))
    }

    private func receiveFileApprovalContext(_ method: String, params: JSON) {
        guard let turn = params["turnId"]?.string else { return }
        let item = params["item"]
        if method == "item/fileChange/patchUpdated", let id = params["itemId"]?.string {
            recordFileApprovalChanges(params["changes"], for: CodexFileApprovalItem(turn: turn, item: id))
        } else if item?["type"] == "fileChange", let id = item?["id"]?.string {
            let key = CodexFileApprovalItem(turn: turn, item: id)
            if method == "item/started", item?["status"] == "inProgress" {
                recordFileApprovalChanges(item?["changes"], for: key)
            } else if method == "item/completed" {
                recordFileApprovalChanges(nil, for: key)
                for (requestID, approval) in approvals where approval.fileItem == key { resolveApproval(requestID) }
            }
        }
    }

    private func recordFileApprovalChanges(_ payload: JSON?, for item: CodexFileApprovalItem) {
        guard fileApprovalChanges[item] != nil || fileApprovalChanges.count < 64 else { return }
        let changes = CodexChatApproval.FileChange.changes(payload)
        // Record invalid live context too so an older history snapshot cannot restore it.
        fileApprovalChanges[item] = changes ?? []
        for (id, current) in approvals where current.fileItem == item && current.fileChanges != changes {
            var updated = current
            updated.fileChanges = changes
            approvals[id] = updated
            emitChat.yield(.approval(updated))
        }
    }

    private func resolveApproval(_ id: JSON) {
        responsesInFlight.remove(id)
        if let approval = approvals.removeValue(forKey: id) { emitChat.yield(.approvalResolved(approval.id)) }
    }

    private static func turnStartDate(_ turn: JSON) -> Date? {
        guard let seconds = turn["startedAt"]?.integer, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    private static func event(_ method: String, _ params: JSON) -> CodexLiveEvent? {
        if method == "turn/completed", let turn = params["turn"],
           let id = turn["id"]?.string, let status = turn["status"]?.string {
            return .completed(turnID: id, status: status)
        }
        guard let turnID = params["turnId"]?.string else { return nil }
        switch method {
        case "thread/tokenUsage/updated":
            guard let usage = params["tokenUsage"], let used = usage["last"]?["totalTokens"]?.integer else { return nil }
            let context = usage["modelContextWindow"]?.integer.flatMap { ContextUsage(used: used, capacity: $0) }
            return .context(turnID: turnID, usage: context)
        case "turn/diff/updated":
            return params["diff"]?.string.map { .diff(turnID: turnID, patch: $0) }
        case "item/commandExecution/outputDelta":
            return params["delta"]?.string.map { .output(turnID: turnID, text: $0) }
        case "item/agentMessage/delta":
            guard let itemID = params["itemId"]?.string, let text = params["delta"]?.string else { return nil }
            return .assistantDelta(turnID: turnID, itemID: itemID, text: text)
        case "item/started", "item/completed":
            guard let item = params["item"] else { return nil }
            let starting = method == "item/started"
            if let compaction = ContextCompaction(item, running: starting,
                                                  timestamp: params[starting ? "startedAtMs" : "completedAtMs"]) {
                return .contextCompaction(turnID: turnID, compaction)
            }
            guard !starting, let message = CodexChatMessage(item), message.role == .assistant else { return nil }
            return .assistantCompleted(turnID: turnID, message: message)
        default:
            return nil
        }
    }

    private func fail(_ id: JSON, _ error: any Error) {
        pending.removeValue(forKey: id)?.continuation.resume(throwing: error)
    }

    private func close(_ error: any Error) {
        guard !closed else { return }
        closed = true
        activeTurnID = nil
        compactionStart?.finish()
        reader?.cancel()
        reader = nil
        let requests = pending.values
        pending.removeAll()
        for request in requests { request.continuation.resume(throwing: error) }
        emit.finish(throwing: error)
        emitVoice?.finish(throwing: error)
        approvals.removeAll()
        fileApprovalChanges.removeAll()
        responsesInFlight.removeAll()
        emitChat.finish(throwing: error)
    }
}


extension CodexLiveClient {
    public func discoverSavedChatWorkflow() async {
        guard verifiedChat, let threadID else { return }
        async let modes: Void = discoverCollaborationModes()
        async let goal: Void = discoverThreadGoal(threadID)
        _ = await (modes, goal)
    }

    private func discoverCollaborationModes() async {
        if let result = try? await call("collaborationMode/list", [:]), let presets = result["data"]?.array {
            for preset in presets {
                guard let mode = preset["mode"]?.string.flatMap(CodexCollaborationMode.init(rawValue:)) else { continue }
                collaborationPresets[mode] = CodexCollaborationPreset(preset)
            }
        }
        emitCollaborationMode()
    }

    private func emitCollaborationMode() {
        emitChat.yield(.collaborationMode(collaborationMode,
                                         planAvailable: collaborationPresets[.plan] != nil && threadSettings != nil))
    }

    public func setSavedChatMode(_ mode: CodexCollaborationMode) async throws {
        guard verifiedChat, let threadID, let settings = threadSettings, !submitting, activeTurnID == nil,
              collaborationPresets[.plan] != nil else {
            throw CodexLiveError.rejected("Plan mode is unavailable in this chat right now.")
        }
        let preset = collaborationPresets[mode] ?? CodexCollaborationPreset([:])
        submitting = true
        defer { submitting = false }
        let revision = modeRevision
        do {
            _ = try await call("thread/settings/update", [
                "threadId": .string(threadID), "collaborationMode": preset.parameters(mode: mode, settings: settings)
            ])
        } catch CodexLiveError.methodUnavailable {
            // Older App Servers accept collaboration mode when a turn starts.
        }
        collaborationPresets[mode] = preset
        if modeRevision == revision { collaborationMode = mode }
        selectedMode = collaborationMode == mode ? mode : nil
        emitCollaborationMode()
    }

    private func discoverThreadGoal(_ threadID: String) async {
        let revision = goalRevision
        guard let result = try? await call("thread/goal/get", ["threadId": .string(threadID)]),
              let value = result["goal"], goalRevision == revision else { return }
        if value == .null {
            updateGoal(nil)
        } else if let goal = CodexChatGoal(value, threadID: threadID) {
            updateGoal(goal)
        }
    }

    private func updateGoal(_ goal: CodexChatGoal?) {
        goalsAvailable = true
        goalRevision += 1
        emitChat.yield(.goal(goal))
    }

    public func changeSavedChatGoal(_ action: CodexGoalAction) async throws {
        guard verifiedChat, let threadID, goalsAvailable, !submitting else {
            throw CodexLiveError.rejected("Goals are unavailable in this chat right now.")
        }
        submitting = true
        defer { submitting = false }
        let revision = goalRevision
        var params: [String: JSON] = ["threadId": .string(threadID), "origin": "user"]
        switch action {
        case .create(let objective):
            let objective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !objective.isEmpty, objective.unicodeScalars.count <= 4_000 else {
                throw CodexLiveError.rejected("Enter a goal of up to 4,000 characters.")
            }
            params["objective"] = .string(objective)
            params["status"] = "active"
        case .pause:
            params["status"] = "paused"
        case .resume:
            params["status"] = "active"
        case .clear:
            let result = try await call("thread/goal/clear", .object(params))
            guard result["cleared"] == .boolean(true) || result["cleared"] == .boolean(false) else {
                throw CodexLiveError.invalidResponse
            }
            if goalRevision == revision { updateGoal(nil) }
            return
        }
        let result = try await call("thread/goal/set", .object(params))
        guard let value = result["goal"], let goal = CodexChatGoal(value, threadID: threadID) else {
            throw CodexLiveError.invalidResponse
        }
        if goalRevision == revision { updateGoal(goal) }
    }

    public func compactSavedChat() async throws -> String? {
        guard verifiedChat, let threadID, !submitting, activeTurnID == nil else {
            throw CodexLiveError.rejected("Wait for the current turn before compacting context.")
        }
        let (started, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        compactionStart = signal
        submitting = true
        defer {
            signal.finish()
            compactionStart = nil
            submitting = false
        }
        let result = try await call("thread/compact/start", ["threadId": .string(threadID)])
        guard result.isObject else { throw CodexLiveError.invalidResponse }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            signal.finish()
        }
        defer { timeout.cancel() }
        var iterator = started.makeAsyncIterator()
        if await iterator.next() == nil {
            try Task.checkCancellation()
            if closed { throw CodexLiveError.connectionClosed }
            throw CodexLiveError.timedOut
        }
        return workflowTurnID
    }

    public func startSavedChatReview(_ target: CodexInlineReviewTarget) async throws -> String? {
        guard verifiedChat, let threadID, !submitting, activeTurnID == nil else {
            throw CodexLiveError.rejected("Wait for the current turn before starting a review.")
        }
        submitting = true
        defer { submitting = false }
        let result = try await call("review/start", [
            "threadId": .string(threadID), "delivery": "inline", "target": target.parameters
        ])
        guard result["reviewThreadId"]?.string == threadID, let turn = result["turn"],
              let id = turn["id"]?.string else { throw CodexLiveError.invalidResponse }
        acceptStartedTurn(turn, id: id)
        if activeTurnID == id {
            markWorkflowTurn(id)
            for item in turn["items"]?.array ?? [] {
                if let message = CodexChatMessage(item) { emitChat.yield(.message(message, turnID: id)) }
            }
        }
        return workflowTurnID == id ? id : nil
    }

    public func savedChatRateLimits() async throws -> [CodexRateLimit] {
        try await savedChatRateLimitReport().limits
    }

    public func savedChatSubscriptionUsage() async throws -> SubscriptionUsageSnapshot {
        let report = try await savedChatRateLimitReport()
        return SubscriptionUsageSnapshot(codexRateLimits: report.limits, planLabel: report.planLabel)
    }

    private func savedChatRateLimitReport() async throws -> (limits: [CodexRateLimit], planLabel: String?) {
        guard verifiedChat else { throw CodexLiveError.connectionClosed }
        let result = try await call("account/rateLimits/read", [:], timeout: .seconds(6))
        guard let fallback = result["rateLimits"], fallback.isObject else { throw CodexLiveError.invalidResponse }
        let rawPlan = fallback["planType"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let planLabel: String? = rawPlan.flatMap { value in
            guard !value.isEmpty else { return nil }
            switch value.lowercased() {
            case "plus": return "ChatGPT Plus"
            case "pro": return "ChatGPT Pro"
            case "team": return "ChatGPT Team"
            case "enterprise": return "ChatGPT Enterprise"
            case "edu": return "ChatGPT Edu"
            case "go": return "ChatGPT Go"
            case "free": return "ChatGPT Free"
            default: return value.capitalized
            }
        }
        let snapshots: [String: JSON]
        if case .object(let buckets) = result["rateLimitsByLimitId"], !buckets.isEmpty {
            snapshots = buckets
        } else {
            snapshots = [fallback["limitId"]?.string ?? "codex": fallback]
        }
        let limits = snapshots.keys.sorted().flatMap { key in
            ["primary", "secondary"].compactMap { window in
                snapshots[key].flatMap { CodexRateLimit(bucketID: key, window: window, snapshot: $0) }
            }
        }
        return (limits, planLabel)
    }
}


final class RemoteWebSocketTransport: JSONMessageTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let reader: Task<Void, Never>

    init(url: URL, bearer: String? = nil, maximumMessageSize: Int = 1024 * 1024,
         requestTimeout: TimeInterval = 12, waitsForConnectivity: Bool = false) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.waitsForConnectivity = waitsForConnectivity
        let session = URLSession(configuration: config, delegate: NoRemoteRedirects(), delegateQueue: nil)
        var request = URLRequest(url: url)
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = maximumMessageSize
        self.session = session
        self.socket = socket
        let (incoming, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = incoming
        socket.resume()
        reader = Task {
            do {
                while !Task.isCancelled {
                    switch try await socket.receive() {
                    case .string(let message): continuation.yield(Data(message.utf8))
                    case .data(let data): continuation.yield(data)
                    @unknown default: break
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    deinit {
        reader.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func close() async {
        reader.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func send(_ message: Data) async throws {
        try await socket.send(.string(String(decoding: message, as: UTF8.self)))
    }
}

final class NoRemoteRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension CodexLiveClient {
    public func projectRunRoots() async throws -> [String] {
        try await selectedRunProject().roots
    }

    public func worktreeBranches(in root: String) async throws -> [CodexWorktreeBranch] {
        _ = try await worktreeProject(in: root)
        _ = try await worktreeRepositoryPrefix(in: root)
        return try await CodexWorktreeGit.branches(runWorktreeGit(CodexWorktreeGit.listBranches, in: root))
    }

    public func prepareWorktree(in root: String, from branch: CodexWorktreeBranch,
                                requestID: UUID) async throws -> CodexPreparedWorktree {
        let project = try await worktreeProject(in: root)
        guard let codexHome, let home = CodexProject.directoryPath(codexHome) else {
            throw CodexLiveError.rejected("This host did not provide a worktree location.")
        }
        let prefix = try await worktreeRepositoryPrefix(in: root)
        let destination = "\(home)/worktrees/riptide-\(requestID.uuidString.lowercased())"
        let cwd = prefix.isEmpty ? destination : "\(destination)/\(prefix.dropLast())"
        guard CodexProject.directoryPath(cwd) != nil else { throw CodexLiveError.invalidResponse }

        let listed = try await runWorktreeGit(CodexWorktreeGit.listWorktrees, in: root)
        if let registered = try CodexWorktreeGit.registeredCommit(listed, destination: destination) {
            guard registered == branch.commit,
                  try await worktreeRepositoryPrefix(in: cwd) == prefix else {
                throw CodexLiveError.rejected("The existing worktree could not be verified. Check it on the Codex host.")
            }
            // A lost response can leave registration on the host. Reuse only a populated checkout.
            try await verifyWorktree(destination, commit: registered)
        } else {
            let ref = try await runWorktreeGit(
                ["rev-parse", "--verify", "--end-of-options", "\(branch.reference)^{commit}"], in: root
            ).trimmingCharacters(in: .newlines)
            guard ref == branch.commit else {
                throw CodexLiveError.rejected("The base branch changed. Choose the branch again.")
            }
            if !prefix.isEmpty {
                let object = try await runWorktreeGit(["cat-file", "-t", "\(ref):\(prefix.dropLast())"], in: root)
                guard object == "tree\n" else {
                    throw CodexLiveError.rejected("The selected project folder is missing on this base branch.")
                }
            }
            _ = try await runWorktreeGit(["worktree", "add", "--detach", "--no-checkout", "--", destination, ref], in: root)
            do {
                // Resolve the destination's effective Git config before populating files.
                let filters = try await worktreeFilters(in: destination)
                _ = try await runWorktreeGit(["--work-tree=.", "reset", "--hard", "--no-recurse-submodules", ref],
                                             in: destination, filters: filters)
                guard try await worktreeRepositoryPrefix(in: cwd) == prefix else {
                    throw CodexLiveError.rejected("The selected project folder could not be verified in the new worktree.")
                }
            } catch {
                // Git refuses ordinary removal when files are dirty or untracked.
                if !Task.isCancelled {
                    _ = try? await runWorktreeGit(["worktree", "remove", "--", destination], in: root)
                }
                throw error
            }
        }
        return CodexPreparedWorktree(projectID: project.id, sourceRoot: root, cwd: cwd)
    }

    private func selectedRunProject() async throws -> CodexProject {
        guard let projectID else { throw CodexLiveError.wrongWorkspace }
        if reader == nil { try await connect(experimental: true) }
        _ = try await checkedAccount()
        return try await readProject(projectID)
    }

    private func worktreeProject(in root: String) async throws -> CodexProject {
        let project = try await selectedRunProject()
        guard project.roots.contains(root), CodexProject.directoryPath(root) != nil else {
            throw CodexLiveError.wrongWorkspace
        }
        return project
    }

    private func worktreeRepositoryPrefix(in root: String) async throws -> String {
        let output = try await runWorktreeGit(["rev-parse", "--show-prefix"], in: root)
        guard output.hasSuffix("\n") else { throw CodexLiveError.invalidResponse }
        let prefix = String(output.dropLast())
        guard prefix.isEmpty ||
                (prefix.hasSuffix("/") && CodexProject.directoryPath("/" + prefix.dropLast()) != nil) else {
            throw CodexLiveError.invalidResponse
        }
        return prefix
    }

    private func worktreeFilters(in cwd: String) async throws -> [String] {
        try await CodexWorktreeGit.filters(runWorktreeGit(CodexWorktreeGit.readFilters, in: cwd, accepted: [0, 1]))
    }

    private func verifyWorktree(_ cwd: String, commit: String) async throws {
        let filters = try await worktreeFilters(in: cwd)
        _ = try await runWorktreeGit(["diff", "--cached", "--quiet", "--no-ext-diff", "--no-textconv", commit, "--"],
                                     in: cwd, filters: filters)
        _ = try await runWorktreeGit(["diff-files", "--quiet", "--no-ext-diff", "--no-textconv", "--"],
                                     in: cwd, filters: filters)
    }

    private func runWorktreeGit(_ arguments: [String], in cwd: String, filters: [String] = [],
                                accepted: Set<Int> = [0]) async throws -> String {
        let result = try await call("command/exec", [
            "command": .array(CodexWorktreeGit.command(arguments, filters: filters).map(JSON.string)),
            "cwd": .string(cwd), "env": .object(CodexWorktreeGit.gitEnvironment),
            "outputBytesCap": .integer(512_000), "timeoutMs": .integer(60_000)
        ], timeout: .seconds(65))
        guard let status = result["exitCode"]?.integer, let output = result["stdout"]?.string,
              let standardError = result["stderr"]?.string else { throw CodexLiveError.invalidResponse }
        guard accepted.contains(status) else {
            let detail = standardError.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600)
            if detail.localizedCaseInsensitiveContains("permission denied") ||
                detail.localizedCaseInsensitiveContains("operation not permitted") {
                throw CodexLiveError.rejected("The Codex host’s permissions blocked this Git operation.")
            }
            throw CodexLiveError.rejected(detail.isEmpty ? "Codex could not verify the Git worktree." : String(detail))
        }
        return output
    }
}
