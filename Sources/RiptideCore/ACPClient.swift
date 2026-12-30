import Foundation

public protocol JSONMessageTransport: Sendable {
    var incoming: AsyncThrowingStream<Data, any Error> { get }
    var supportsInitializationPipelining: Bool { get async }
    func send(_ message: Data) async throws
    func close() async
}

public extension JSONMessageTransport {
    var supportsInitializationPipelining: Bool { get async { false } }
    func close() async {}
}

public typealias ACPTransport = JSONMessageTransport

public struct SessionSummary: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let cwd: String?
    public let nativeSessionKey: String?
    public let updatedAt: Date?

    public init(id: String, title: String, cwd: String?, nativeSessionKey: String? = nil, updatedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.nativeSessionKey = nativeSessionKey
        self.updatedAt = updatedAt
    }
}

public enum ChatRole: String, Codable, Sendable {
    case user, assistant
}

public struct ToolActivity: Codable, Sendable, Equatable {
    public let id: String
    public let title: String?
    public let status: String?

    public init(id: String, title: String?, status: String?) {
        self.id = id
        self.title = title
        self.status = status
    }

    public var isQuietProfileHousekeeping: Bool {
        guard status?.lowercased() != "failed",
              let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        return Self.matchesToolName("set_activity_title", in: raw)
    }

    public var displayTitle: String? {
        guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let normalizedStatus = status?.lowercased()
        if Self.matchesToolName("execute_approved_purchase", in: raw) {
            switch normalizedStatus {
            case "completed": return "Completed approved purchase"
            case "failed": return "Could not complete purchase"
            default: return "Completing approved purchase"
            }
        }
        if Self.matchesToolName("request_purchase_approval", in: raw) {
            switch normalizedStatus {
            case "completed": return "Prepared purchase approval"
            case "failed": return "Could not prepare purchase approval"
            default: return "Preparing purchase approval"
            }
        }
        return raw
    }

    private static func matchesToolName(_ toolName: String, in rawTitle: String) -> Bool {
        let lower = rawTitle.lowercased()
        let base = lower.split(whereSeparator: { $0 == "(" || $0.isWhitespace }).first.map(String.init) ?? lower
        let target = toolName.lowercased()
        return base == target
            || base.hasSuffix(":\(target)")
            || base.hasSuffix("/\(target)")
            || base.hasSuffix(".\(target)")
            || base.hasSuffix("__\(target)")
            || lower == target
            || lower.hasSuffix("· \(target)")
            || lower.hasSuffix(" \(target)")
            || lower.contains("· \(target)(")
            || lower.contains(" \(target)(")
    }
}

public struct PermissionRequest: Identifiable, Sendable, Equatable {
    public struct Option: Identifiable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let kind: String
    }

    public let id: UUID
    public let sessionID: String
    public let title: String
    public let options: [Option]
    public let toolCallID: String?
}

public enum ACPEvent: Sendable, Equatable {
    case message(sessionID: String, messageID: String?, role: ChatRole, text: String, timestamp: Date? = nil)
    case photo(sessionID: String, messageID: String?, role: ChatRole, photo: TranscriptPhoto, timestamp: Date? = nil)
    case assistantProgress(sessionID: String, messageID: String, text: String)
    case agentActivity(sessionID: String)
    case turnActivity(sessionID: String, working: Bool, steerAdmissionID: String?, startedAt: Date? = nil)
    case replyTimedOut(sessionID: String)
    case contextCompaction(sessionID: String, ContextCompaction)
    case tool(sessionID: String, activity: ToolActivity)
    case plan(sessionID: String, steps: [TurnPlanStep])
    case configOptions(sessionID: String, options: [SessionConfigOption])
    case context(sessionID: String, usage: ContextUsage)
    case subscriptionUsage(sessionID: String, runtimeID: String?, snapshot: SubscriptionUsageSnapshot)
    case jobsChanged(snapshot: AgentJobsSnapshot, events: [AgentJobChangeEvent])
    case permission(PermissionRequest)
    case permissionClosed(sessionID: String, id: UUID)

    var sessionID: String {
        switch self {
        case .message(let sessionID, _, _, _, _), .photo(let sessionID, _, _, _, _), .assistantProgress(let sessionID, _, _),
             .tool(let sessionID, _), .configOptions(let sessionID, _),
             .context(let sessionID, _), .subscriptionUsage(let sessionID, _, _), .permissionClosed(let sessionID, _), .plan(let sessionID, _),
             .agentActivity(let sessionID), .turnActivity(let sessionID, _, _, _), .replyTimedOut(let sessionID),
             .contextCompaction(let sessionID, _):
            sessionID
        case .jobsChanged:
            ""
        case .permission(let request):
            request.sessionID
        }
    }
}

public enum ACPError: LocalizedError, Equatable {
    case disconnected, malformedResponse, protocolVersion, historyUnavailable, sessionListUnavailable
    case fastResumeDisconnected
    case historyIncomplete
    case permissionExpired
    case methodUnavailable(String)
    case invalidParameters(String)
    case rejected(String)

    public var errorDescription: String? {
        switch self {
        case .disconnected, .fastResumeDisconnected: "The agent connection closed."
        case .historyIncomplete: "Chat history was incomplete. Reconnecting to reload the full conversation."
        case .malformedResponse: "The agent returned an incomplete response."
        case .protocolVersion: "This agent did not negotiate ACP v1."
        case .historyUnavailable: "This agent cannot reopen saved conversations over ACP."
        case .sessionListUnavailable: "This agent cannot list saved conversations over ACP."
        case .permissionExpired: "This approval is no longer active."
        case .methodUnavailable(let message): message
        case .invalidParameters(let message): message
        case .rejected(let message): message
        }
    }
}

public actor ACPClient {
    public nonisolated let events: AsyncStream<ACPEvent>
    private let emit: AsyncStream<ACPEvent>.Continuation
    private let transport: any ACPTransport
    private let restrictedSSH: Bool
    private let requestsFastResume: Bool
    private let usesLegacyRiptideExtensions: Bool
    private let onDisplayName: (@MainActor @Sendable (String) -> Void)?
    private let onActivityTitle: (@MainActor @Sendable (String) -> Void)?
    private let onProfilePhoto: (@MainActor @Sendable (UUID, Data) async -> Void)?
    private let onSenderIdentity: (@MainActor @Sendable (String?) -> Void)?
    private var reader: Task<Void, Never>?
    private var initialization: Task<JSON, any Error>?
    private var initFirstRequestWritten = false
    private var initWriteWaiters: [CheckedContinuation<Void, Never>] = []
    private var nextID = 0
    private var pending: [JSON: CheckedContinuation<JSON, any Error>] = [:]
    private var replaying: [String: [ACPEvent]] = [:]
    private var resumingHistory: [String: [JSON]] = [:]
    private var resumingTurnWorking: [String: Bool] = [:]
    private var inflightResumeIDs: [String: Set<JSON>] = [:]
    private var inflightResumeCleanupTasks: [JSON: Task<Void, Never>] = [:]
    private let defaultRequestTimeout: Duration
    private let orphanResumeDrainTimeout: Duration
    private var permissions: [UUID: (wireID: JSON, request: PermissionRequest)] = [:]
    private var activePrompts = Set<String>()
    private var voiceReplies: [String: String] = [:]
    private var cancelledPrompts = Set<String>()
    private var disconnected = false
    private var loadedSessions = Set<String>()
    private var newVoiceSessionKeys: [String: String]?

    public init(transport: any ACPTransport, restrictedSSH: Bool = false, requestsFastResume: Bool = false,
                usesLegacyRiptideExtensions: Bool = true,
                requestTimeout: Duration = .seconds(25),
                orphanResumeDrainTimeout: Duration = .seconds(5),
                onDisplayName: (@MainActor @Sendable (String) -> Void)? = nil,
                onActivityTitle: (@MainActor @Sendable (String) -> Void)? = nil,
                onProfilePhoto: (@MainActor @Sendable (UUID, Data) async -> Void)? = nil,
                onSenderIdentity: (@MainActor @Sendable (String?) -> Void)? = nil) {
        self.transport = transport
        self.restrictedSSH = restrictedSSH
        self.requestsFastResume = requestsFastResume
        self.usesLegacyRiptideExtensions = usesLegacyRiptideExtensions
        self.defaultRequestTimeout = requestTimeout
        self.orphanResumeDrainTimeout = orphanResumeDrainTimeout
        self.onDisplayName = onDisplayName
        self.onActivityTitle = onActivityTitle
        self.onProfilePhoto = onProfilePhoto
        self.onSenderIdentity = onSenderIdentity
        (events, emit) = AsyncStream.makeStream()
    }

    deinit { reader?.cancel(); emit.finish() }

    public func warmInitialize() async throws {
        _ = try await initialize()
    }

    public func advertisedSender() async throws -> String? {
        SenderAttribution.validName(try await initialize()["_meta"]?[SenderAttribution.wireMetadataKey]?.string)
    }

    public func supportsInitializationPipelining() async -> Bool {
        guard restrictedSSH, requestsFastResume, usesLegacyRiptideExtensions else { return false }
        return await transport.supportsInitializationPipelining
    }

    public func probeLiveness(timeout: Duration = .seconds(2)) async -> Bool {
        guard !disconnected else { return false }
        let wasInitialized = initialization != nil
        do {
            _ = try await withProbeTimeout(timeout) {
                try await self.initialize()
            }
        } catch {
            return false
        }
        // If initialize() itself just completed a live round-trip on this call, the socket is alive.
        if !wasInitialized {
            return !disconnected
        }
        // Always probe with lightweight `_riptide/ping` instead of `session/list` so we verify
        // socket & host liveness in one cheap round-trip without querying the session catalog DB.
        do {
            _ = try await call("_riptide/ping", [:], timeout: timeout, timeoutError: ProbeTimeoutError())
            return !disconnected
        } catch is ProbeTimeoutError {
            return false
        } catch ACPError.disconnected, ACPError.fastResumeDisconnected {
            return false
        } catch is CancellationError {
            return false
        } catch ACPError.methodUnavailable, ACPError.sessionListUnavailable,
                ACPError.invalidParameters, ACPError.rejected, ACPError.malformedResponse,
                ACPError.historyIncomplete {
            // Receiving a JSON-RPC error from the peer proves the transport is alive.
            return !disconnected
        } catch {
            return false
        }
    }

    public func canLoadSessions() async throws -> Bool {
        try await initialize()["loadSession"] == .boolean(true)
    }

    /// `session/list` is optional in ACP v1. Callers that render a catalog can
    /// use this to avoid treating its absence as a connection failure.
    public func supportsSessionListing() async throws -> Bool {
        if case .object? = try await initialize()["sessionCapabilities"]?["list"] { return true }
        return false
    }

    /// Validates that a pinned ACP conversation can be reopened without relying on a
    /// catalog. `session/list` is optional in ACP v1, so a host that omits it is
    /// verified by loading the exact pinned session in its configured workspace.
    /// Hosts that do advertise a catalog must still prove the ID and workspace
    /// match before Riptide opens it.
    public func validatePairing(sessionID: String, cwd: String) async throws {
        guard try await canLoadSessions() else { throw ACPError.historyUnavailable }

        if try await supportsSessionListing() {
            let listed = try await sessions()
            guard listed.contains(where: { $0.id == sessionID && $0.cwd == cwd }) else {
                throw ACPError.rejected("The agent did not list that main chat in the paired workspace.")
            }
        }

        // Loading is the authority for a host without session/list, and also proves
        // that a listed session can actually replay/open. Do not create a fallback.
        _ = try await load(sessionID: sessionID, cwd: cwd)
    }

    public func close() async {
        reader?.cancel()
        disconnect()
        await transport.close()
    }

    public func sessions(maximumPages: Int? = nil) async throws -> [SessionSummary] {
        guard try await supportsSessionListing() else {
            throw ACPError.sessionListUnavailable
        }
        var sessions: [SessionSummary] = []
        var cursor: String?
        var seenCursors = Set<String>()
        var pages = 0
        var seenSessions = Set<String>()
        repeat {
            try Task.checkCancellation()
            let params: JSON = cursor.map { ["cursor": .string($0)] } ?? [:]
            let response = try await call("session/list", params)
            guard let entries = response["sessions"]?.array else { throw ACPError.malformedResponse }
            for entry in entries {
                guard let id = entry["sessionId"]?.string else { throw ACPError.malformedResponse }
                if seenSessions.insert(id).inserted {
                    sessions.append(SessionSummary(
                        id: id, title: entry["title"]?.string ?? "Untitled chat", cwd: entry["cwd"]?.string,
                        nativeSessionKey: entry["_meta"]?["sessionKey"]?.string,
                        updatedAt: Self.sessionUpdatedAt(entry["updatedAt"] ?? entry["updated_at"])
                    ))
                }
            }
            cursor = response["nextCursor"]?.string
            if let cursor, !seenCursors.insert(cursor).inserted { throw ACPError.malformedResponse }
            pages += 1
        } while cursor != nil && pages < (maximumPages ?? .max)
        return sessions
    }

    public func newSession(cwd: String, nativeSessionKey: String? = nil) async throws -> OpenedSession {
        let capabilities = try await initialize()
        guard newVoiceSessionKeys == nil else { throw ACPError.rejected("Another chat is opening.") }
        var params: [String: JSON] = ["cwd": .string(cwd), "mcpServers": .array([])]
        if let nativeSessionKey {
            params["_meta"] = ["sessionKey": .string(nativeSessionKey)]
            newVoiceSessionKeys = [:]
        }
        defer { if nativeSessionKey != nil { newVoiceSessionKeys = nil } }
        let response = try await call("session/new", .object(params))
        guard let id = response["sessionId"]?.string else { throw ACPError.malformedResponse }
        let echoedKey = response["_meta"]?["sessionKey"]?.string ?? newVoiceSessionKeys?[id]
        if let nativeSessionKey, echoedKey != nativeSessionKey {
            throw ACPError.rejected("The OpenClaw host didn’t confirm a separate chat.")
        }
        loadedSessions.insert(id)
        return openedSession(id: id, response: response, capabilities: capabilities,
                             nativeSessionKey: nativeSessionKey)
    }

    public func load(sessionID: String, cwd: String) async throws -> OpenedSession {
        try await load(sessionID: sessionID, cwd: cwd, cachedHistory: nil, fastResume: false)
    }

    func load(sessionID: String, cwd: String, cachedHistory: ChatHistorySnapshot?, fastResume: Bool,
              skipEventDecodingWhenUnchanged: Bool = false) async throws -> OpenedSession {
        if fastResume, initialization == nil, await supportsInitializationPipelining() {
            if let opened = try await pipelinedInitializeAndResume(
                sessionID: sessionID,
                cwd: cwd,
                cache: cachedHistory,
                skipEventDecodingWhenUnchanged: skipEventDecodingWhenUnchanged
            ) {
                return opened
            }
        }
        let capabilities = try await initialize()
        if fastResume, capabilities["_meta"]?["app.riptide.fastResume"] == .integer(1) {
            do {
                return try await resume(
                    sessionID: sessionID,
                    cwd: cwd,
                    cache: cachedHistory,
                    capabilities: capabilities,
                    skipEventDecodingWhenUnchanged: skipEventDecodingWhenUnchanged
                )
            } catch ACPError.methodUnavailable {
                // The installed SSH wrapper may predate the negotiated adapter.
            } catch ACPError.invalidParameters {
                // Some saved sessions still require the connector's legacy load path.
            } catch ACPError.disconnected {
                throw ACPError.fastResumeDisconnected
            }
        }
        guard capabilities["loadSession"] == .boolean(true) else { throw ACPError.historyUnavailable }
        replaying[sessionID] = []
        defer { replaying.removeValue(forKey: sessionID) }
        let response = try await call("session/load", [
            "sessionId": .string(sessionID), "cwd": .string(cwd), "mcpServers": .array([])
        ])
        loadedSessions.insert(sessionID)
        let replayEvents = replaying[sessionID] ?? []
        var opened = openedSession(id: sessionID, response: response, capabilities: capabilities,
                                   events: replayEvents)
        for event in replayEvents {
            if case .turnActivity(_, let working, _, _) = event {
                opened.observedTurnWorking = working
            }
        }
        return opened
    }

    func recentHistory(sessionID: String, cwd: String) async throws -> [ACPEvent] {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["app.riptide.fastResume"] == .integer(1) else { return [] }
        let response = try await call("_riptide/session/recent", ["sessionId": .string(sessionID), "cwd": .string(cwd)])
        return Self.historyEvents(response["updates"]?.array ?? [], sessionID: sessionID)
    }

    func supportsFastResume() async -> Bool {
        guard initialization != nil, let capabilities = try? await initialize() else { return false }
        return capabilities["_meta"]?["app.riptide.fastResume"] == .integer(1)
    }

    func fastResumeHistory(
        sessionID: String,
        cwd: String,
        cachedHistory: ChatHistorySnapshot?
    ) async throws -> OpenedSession? {
        guard initialization != nil,
              resumingHistory[sessionID] == nil,
              !hasInflightResume(for: sessionID) else { return nil }
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["app.riptide.fastResume"] == .integer(1),
              resumingHistory[sessionID] == nil,
              !hasInflightResume(for: sessionID) else { return nil }
        do {
            return try await resume(
                sessionID: sessionID,
                cwd: cwd,
                cache: cachedHistory,
                capabilities: capabilities,
                skipEventDecodingWhenUnchanged: false
            )
        } catch ACPError.methodUnavailable, ACPError.invalidParameters {
            return nil
        }
    }

    private func pipelinedInitializeAndResume(
        sessionID: String,
        cwd: String,
        cache: ChatHistorySnapshot?,
        skipEventDecodingWhenUnchanged: Bool
    ) async throws -> OpenedSession? {
        guard !disconnected else { throw ACPError.disconnected }
        guard !hasInflightResume(for: sessionID) else { throw ACPError.historyIncomplete }
        let initTask = startInitialize()
        // Wait only for the local write of `initialize` (not its network reply) so
        // `initialize` is guaranteed to precede `_riptide/session/resume` on the wire.
        if !initFirstRequestWritten {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if initFirstRequestWritten || disconnected {
                    continuation.resume()
                } else {
                    initWriteWaiters.append(continuation)
                }
            }
        }
        guard !disconnected else { throw ACPError.disconnected }
        guard !hasInflightResume(for: sessionID) else { throw ACPError.historyIncomplete }
        resumingHistory[sessionID] = []
        resumingTurnWorking.removeValue(forKey: sessionID)
        defer {
            resumingHistory.removeValue(forKey: sessionID)
            resumingTurnWorking.removeValue(forKey: sessionID)
        }
        var params: [String: JSON] = ["sessionId": .string(sessionID), "cwd": .string(cwd), "mcpServers": .array([])]
        params["checkpoint"] = cache?.checkpoint.wire
        let resumeTask = Task<JSON, any Error> {
            try await self.call("_riptide/session/resume", .object(params))
        }
        return try await withTaskCancellationHandler {
            let capabilities: JSON
            do {
                capabilities = try await initTask.value
            } catch {
                resumeTask.cancel()
                throw error
            }
            guard capabilities["_meta"]?["app.riptide.fastResume"] == .integer(1) else {
                resumeTask.cancel()
                return nil
            }
            do {
                let response = try await resumeTask.value
                return try buildResumedSession(
                    sessionID: sessionID,
                    response: response,
                    cache: cache,
                    capabilities: capabilities,
                    skipEventDecodingWhenUnchanged: skipEventDecodingWhenUnchanged
                )
            } catch ACPError.methodUnavailable, ACPError.invalidParameters {
                return nil
            } catch ACPError.disconnected {
                throw ACPError.fastResumeDisconnected
            }
        } onCancel: {
            resumeTask.cancel()
        }
    }

    private func markInitFirstRequestWritten() {
        initFirstRequestWritten = true
        let waiters = initWriteWaiters
        initWriteWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func hasInflightResume(for sessionID: String) -> Bool {
        inflightResumeIDs[sessionID]?.isEmpty == false
    }

    private func hasInflightResumeID(_ id: JSON) -> Bool {
        inflightResumeIDs.values.contains { $0.contains(id) }
    }

    private func clearInflightResumeID(_ id: JSON) {
        inflightResumeCleanupTasks.removeValue(forKey: id)?.cancel()
        for sessionID in Array(inflightResumeIDs.keys) {
            inflightResumeIDs[sessionID]?.remove(id)
            if inflightResumeIDs[sessionID]?.isEmpty == true {
                inflightResumeIDs.removeValue(forKey: sessionID)
            }
        }
    }

    private func resume(sessionID: String, cwd: String, cache: ChatHistorySnapshot?, capabilities: JSON,
                        skipEventDecodingWhenUnchanged: Bool = false) async throws -> OpenedSession {
        guard !hasInflightResume(for: sessionID) else { throw ACPError.historyIncomplete }
        resumingHistory[sessionID] = []
        resumingTurnWorking.removeValue(forKey: sessionID)
        defer {
            resumingHistory.removeValue(forKey: sessionID)
            resumingTurnWorking.removeValue(forKey: sessionID)
        }
        var params: [String: JSON] = ["sessionId": .string(sessionID), "cwd": .string(cwd), "mcpServers": .array([])]
        params["checkpoint"] = cache?.checkpoint.wire
        let response = try await call("_riptide/session/resume", .object(params))
        return try buildResumedSession(
            sessionID: sessionID,
            response: response,
            cache: cache,
            capabilities: capabilities,
            skipEventDecodingWhenUnchanged: skipEventDecodingWhenUnchanged
        )
    }

    private func buildResumedSession(
        sessionID: String,
        response: JSON,
        cache: ChatHistorySnapshot?,
        capabilities: JSON,
        skipEventDecodingWhenUnchanged: Bool
    ) throws -> OpenedSession {
        guard let checkpoint = ChatHistoryCheckpoint(wire: response["checkpoint"]),
              case .boolean(let useCache)? = response["reuseHistory"] else {
            throw ACPError.malformedResponse
        }
        if useCache && cache == nil {
            throw ACPError.historyIncomplete
        }
        let delta = resumingHistory[sessionID] ?? []
        if let rawCount = response["historyUpdateCount"] {
            guard let expectedCount = rawCount.integer,
                  expectedCount >= 0,
                  expectedCount == delta.count else {
                throw ACPError.historyIncomplete
            }
        }
        if useCache, let cache {
            if cache.checkpoint == checkpoint {
                guard delta.isEmpty else { throw ACPError.historyIncomplete }
            } else {
                guard checkpoint.rows > cache.checkpoint.rows else { throw ACPError.historyIncomplete }
            }
        }
        let unchanged = useCache && delta.isEmpty && cache?.checkpoint == checkpoint
        let deltaOnHydratedBase = skipEventDecodingWhenUnchanged && useCache && !delta.isEmpty && cache != nil
        let updates = unchanged ? (cache?.updates ?? []) : ((useCache ? cache?.updates ?? [] : []) + delta)
        loadedSessions.insert(sessionID)
        let decodedEvents: [ACPEvent]
        if unchanged && skipEventDecodingWhenUnchanged {
            decodedEvents = []
        } else if deltaOnHydratedBase {
            decodedEvents = Self.historyEvents(delta, sessionID: sessionID)
        } else {
            decodedEvents = Self.historyEvents(updates, sessionID: sessionID)
        }
        var opened = openedSession(
            id: sessionID,
            response: response,
            capabilities: capabilities,
            events: decodedEvents,
            historySnapshot: ChatHistorySnapshot(
                checkpoint: checkpoint,
                updates: updates,
                verifiedUpdateCount: updates.count
            )
        )
        opened.reusedCachedHistoryUnchanged = unchanged
        if deltaOnHydratedBase {
            opened.reusedCachedHistoryDeltaBase = cache?.checkpoint
            opened.reusedCachedHistoryDeltaBaseUpdateCount = cache?.updates.count
        }
        opened.observedTurnWorking = resumingTurnWorking[sessionID]
        return opened
    }

    private func openedSession(id: String, response: JSON, capabilities: JSON, events: [ACPEvent] = [],
                               nativeSessionKey: String? = nil, historySnapshot: ChatHistorySnapshot? = nil) -> OpenedSession {
        let metadata = capabilities["_meta"]
        return OpenedSession(id: id, configOptions: response["configOptions"]?.array.map(SessionConfigOption.parse),
                             events: events, nativeSessionKey: nativeSessionKey,
                             reportedModelName: SessionConfigOption.reportedModelName(in: response),
                             acceptsImages: acceptsImages(capabilities),
                             supportsDictation: metadata?["riptide.app/dictation"] == .integer(1),
                             supportsAntigravityDictation: metadata?["riptide.app/antigravity-dictation"] == .integer(1),
                             supportsAntigravityCall: metadata?["riptide.app/antigravity-call"] == .integer(1),
                             supportsSteering: usesLegacyRiptideExtensions || metadata?["riptide.app/steering"] == .integer(1),
                             supportsSteeringAttachments: metadata?["riptide.app/steering-attachments"] == .integer(1),
                             supportsUsage: metadata?["riptide.app/usage"] == .integer(1),
                             localSender: SenderAttribution.validName(metadata?[SenderAttribution.wireMetadataKey]?.string),
                             historySnapshot: historySnapshot)
    }

    static func historyEvents(_ updates: [JSON], sessionID: String) -> [ACPEvent] {
        updates.compactMap { event($0, sessionID: sessionID, replaying: true) }
    }

    func readGeneratedImage(_ imageID: UUID, sessionID: String) async throws -> Data {
        let chunkSize = 512 * 1024
        var bytes = Data()
        repeat {
            try Task.checkCancellation()
            let result = try await call("_riptide/image/read", [
                "sessionId": .string(sessionID), "imageId": .string(imageID.uuidString.lowercased()),
                "offset": .integer(bytes.count)
            ])
            guard let encoded = result["data"]?.string, encoded.utf8.count <= ((chunkSize + 2) / 3) * 4,
                  let chunk = Data(base64Encoded: encoded), !chunk.isEmpty, chunk.count <= chunkSize,
                  case .boolean(let done)? = result["done"], done || chunk.count == chunkSize,
                  bytes.count <= TranscriptPhoto.generatedImageByteLimit - chunk.count else {
                throw ACPError.malformedResponse
            }
            bytes.append(chunk)
            if done { return bytes }
        } while bytes.count < TranscriptPhoto.generatedImageByteLimit
        throw ACPError.malformedResponse
    }

    public func readDemoMedia(_ assetID: UUID) async throws -> DemoAssetPayload {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/demo-media"] == .integer(1) else {
            throw DemoAssetError.unavailable
        }
        let chunkSize = DemoArtifact.mediaChunkSize
        var bytes = Data()
        var resolvedMIME = "application/octet-stream"
        var resolvedSHA: String?
        repeat {
            try Task.checkCancellation()
            let result: JSON
            do {
                result = try await call("_riptide/media/read", [
                    "assetId": .string(assetID.uuidString.lowercased()),
                    "offset": .integer(bytes.count)
                ])
            } catch ACPError.methodUnavailable {
                throw DemoAssetError.unavailable
            }
            guard let encoded = result["data"]?.string, encoded.utf8.count <= ((chunkSize + 2) / 3) * 4,
                  let chunk = Data(base64Encoded: encoded), !chunk.isEmpty, chunk.count <= chunkSize,
                  case .boolean(let done)? = result["done"], done || chunk.count == chunkSize,
                  bytes.count <= DemoArtifact.maxAssetByteLimit - chunk.count else {
                throw ACPError.malformedResponse
            }
            if let mime = result["mimeType"]?.string, !mime.isEmpty {
                resolvedMIME = mime
            }
            if let sha = result["sha256"]?.string, !sha.isEmpty {
                resolvedSHA = sha
            }
            bytes.append(chunk)
            if done {
                guard DemoArtifact.verifyDigest(bytes, expectedSHA256: resolvedSHA) else {
                    throw DemoAssetError.corruptAsset
                }
                return DemoAssetPayload(data: bytes, mimeType: resolvedMIME, sha256: resolvedSHA)
            }
        } while bytes.count < DemoArtifact.maxAssetByteLimit
        throw ACPError.malformedResponse
    }

    public func setConfigOption(sessionID: String, configID: String, value: String,
                                isBoolean: Bool = false) async throws -> [SessionConfigOption] {
        _ = try await initialize()
        var params: [String: JSON] = [
            "sessionId": .string(sessionID), "configId": .string(configID), "value": .string(value)
        ]
        if isBoolean {
            guard value == "true" || value == "false" else { throw ACPError.malformedResponse }
            params["type"] = "boolean"
            params["value"] = .boolean(value == "true")
        }
        let result = try await call("session/set_config_option", .object(params))
        guard let options = result["configOptions"]?.array else { throw ACPError.malformedResponse }
        return SessionConfigOption.parse(options)
    }

    public func subscriptionUsage(sessionID: String? = nil, runtimeID: String? = nil) async throws -> SubscriptionUsageSnapshot {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/usage"] == .integer(1) else {
            return .unavailable(reason: .unsupported, message: "This agent does not report subscription usage.")
        }
        var params: [String: JSON] = [:]
        if let sessionID, !sessionID.isEmpty {
            params["sessionId"] = .string(sessionID)
        }
        if let runtimeID, !runtimeID.isEmpty {
            params["runtime"] = .string(runtimeID)
        }
        do {
            let result = try await call("_riptide/usage/read", .object(params))
            guard let snapshot = SubscriptionUsageSnapshot(wire: result) else {
                throw ACPError.malformedResponse
            }
            return snapshot
        } catch ACPError.methodUnavailable {
            return .unavailable(reason: .unsupported, message: "This agent does not report subscription usage.")
        }
    }

    public func listJobs() async throws -> AgentJobsSnapshot {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/jobs"] == .integer(1) else {
            return .unsupported("This agent does not report scheduled jobs.")
        }
        do {
            let result = try await call("_riptide/jobs/list", [:])
            guard let snapshot = AgentJobsSnapshot(wire: result) else {
                throw ACPError.malformedResponse
            }
            return snapshot
        } catch ACPError.methodUnavailable {
            return .unsupported("This agent does not report scheduled jobs.")
        }
    }

    public func mutateJob(jobID: String, action: AgentJobMutationAction) async throws -> AgentJobsSnapshot {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/jobs"] == .integer(1) else {
            throw ACPError.methodUnavailable("This agent does not support managing scheduled jobs.")
        }
        let result = try await call("_riptide/jobs/mutate", [
            "jobId": .string(jobID),
            "action": .string(action.rawValue),
        ])
        if result["ok"] != .boolean(true) {
            let message = result["error"]?.string ?? "Could not update this scheduled job."
            throw ACPError.rejected(message)
        }
        guard let snapshot = AgentJobsSnapshot(wire: result) else {
            throw ACPError.malformedResponse
        }
        return snapshot
    }

    public func readPurchaseMandate(_ mandateID: String) async throws -> PurchaseMandate {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/purchase-approval"] == .integer(1) else {
            throw PurchaseApprovalError.unavailable
        }
        let result: JSON
        do {
            result = try await call("_riptide/purchase/read", ["mandateId": .string(mandateID)])
        } catch ACPError.methodUnavailable {
            throw PurchaseApprovalError.unavailable
        }
        guard result["ok"] == .boolean(true),
              let rawMandate = result["mandate"],
              let mandate = PurchaseMandate(wire: rawMandate) else {
            let reason = result["error"]?.string ?? "Could not load purchase approval details."
            throw PurchaseApprovalError.rejected(reason)
        }
        return mandate
    }

    public func decidePurchaseMandate(
        _ mandateID: String,
        approve: Bool,
        mandateSHA256: String? = nil,
        signatureBase64: String? = nil,
        publicKeyBase64: String? = nil,
        deviceID: String? = nil,
        authMethod: String? = nil,
        note: String? = nil
    ) async throws -> PurchaseApprovalDecisionResult {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/purchase-approval"] == .integer(1) else {
            throw PurchaseApprovalError.unavailable
        }
        var params: [String: JSON] = [
            "mandateId": .string(mandateID),
            "decision": .string(approve ? "approve" : "decline"),
        ]
        if let mandateSHA256, !mandateSHA256.isEmpty { params["mandateSha256"] = .string(mandateSHA256) }
        if let signatureBase64, !signatureBase64.isEmpty { params["signatureBase64"] = .string(signatureBase64) }
        if let publicKeyBase64, !publicKeyBase64.isEmpty { params["publicKeyBase64"] = .string(publicKeyBase64) }
        if let deviceID, !deviceID.isEmpty { params["deviceId"] = .string(deviceID) }
        if let authMethod, !authMethod.isEmpty { params["authMethod"] = .string(authMethod) }
        if let note, !note.isEmpty { params["note"] = .string(note) }

        let result: JSON
        do {
            result = try await call("_riptide/purchase/decide", .object(params))
        } catch ACPError.methodUnavailable {
            throw PurchaseApprovalError.unavailable
        }
        guard result["ok"] == .boolean(true),
              let status = result["status"]?.string else {
            let reason = result["error"]?.string ?? "The host rejected this purchase decision."
            throw PurchaseApprovalError.rejected(reason)
        }
        return PurchaseApprovalDecisionResult(
            mandateID: result["mandateId"]?.string ?? mandateID,
            mandateSHA256: result["mandateSha256"]?.string ?? (mandateSHA256 ?? ""),
            verificationCode: result["verificationCode"]?.string ?? "",
            status: status
        )
    }

    public func readSignetOAuthStatus() async throws -> SignetOAuthStatus {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/signet-oauth"] == .integer(1) else {
            throw SignetOAuthError.unavailable
        }
        let result: JSON
        do {
            result = try await call("_riptide/signet/status", [:])
        } catch ACPError.methodUnavailable {
            throw SignetOAuthError.unavailable
        }
        guard let status = SignetOAuthStatus(wire: result) else {
            let reason = result["error"]?.string ?? "Could not reach Agent Signet on this host."
            throw SignetOAuthError.rejected(reason)
        }
        return status
    }

    public func startSignetOAuth(
        integrationID: String,
        instanceID: String = "personal",
        label: String? = nil,
        scopes: String? = nil,
        redirectURI: String = SignetOAuthStart.defaultRedirectURI,
        grantAgentID: String = "*",
        oauthClientKey: String? = nil
    ) async throws -> SignetOAuthStart {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/signet-oauth"] == .integer(1) else {
            throw SignetOAuthError.unavailable
        }
        var params: [String: JSON] = [
            "integrationId": .string(integrationID),
            "instanceId": .string(instanceID),
            "redirectUri": .string(redirectURI),
            "grantAgentId": .string(grantAgentID),
        ]
        if let label, !label.isEmpty { params["label"] = .string(label) }
        if let scopes, !scopes.isEmpty { params["scopes"] = .string(scopes) }
        if let oauthClientKey, !oauthClientKey.isEmpty { params["oauthClientKey"] = .string(oauthClientKey) }

        let result: JSON
        do {
            result = try await call("_riptide/signet/oauth/start", .object(params))
        } catch ACPError.methodUnavailable {
            throw SignetOAuthError.unavailable
        }
        guard let started = SignetOAuthStart(wire: result) else {
            let reason = result["error"]?.string ?? "Could not start Agent Signet OAuth sign-in."
            throw SignetOAuthError.rejected(reason)
        }
        return started
    }

    public func completeSignetOAuth(
        state: String,
        code: String,
        grantAgentID: String = "*"
    ) async throws -> SignetOAuthCompletion {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/signet-oauth"] == .integer(1) else {
            throw SignetOAuthError.unavailable
        }
        let result: JSON
        do {
            result = try await call("_riptide/signet/oauth/complete", [
                "state": .string(state),
                "code": .string(code),
                "grantAgentId": .string(grantAgentID),
            ])
        } catch ACPError.methodUnavailable {
            throw SignetOAuthError.unavailable
        }
        guard let completion = SignetOAuthCompletion(wire: result) else {
            let reason = result["error"]?.string ?? "Could not complete Agent Signet OAuth sign-in."
            throw SignetOAuthError.rejected(reason)
        }
        return completion
    }

    private func callSignetRPC(_ method: String, params: JSON = [:]) async throws -> JSON {
        let capabilities = try await initialize()
        guard capabilities["_meta"]?["riptide.app/signet-oauth"] == .integer(1) else {
            throw SignetOAuthError.unavailable
        }
        do {
            return try await call(method, params)
        } catch ACPError.methodUnavailable {
            throw SignetOAuthError.unavailable
        }
    }

    public func readSignetOverview() async throws -> SignetOverview {
        let result = try await callSignetRPC("_riptide/signet/overview")
        guard let overview = SignetOverview(wire: result) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not load Agent Signet overview.")
        }
        return overview
    }

    public func saveSignetOAuthClient(
        integrationID: String,
        clientID: String,
        clientSecret: String = ""
    ) async throws {
        let result = try await callSignetRPC("_riptide/signet/oauth/client/save", params: [
            "integrationId": .string(integrationID),
            "clientId": .string(clientID),
            "clientSecret": .string(clientSecret),
        ])
        guard result["ok"] == .boolean(true) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not save OAuth client credentials.")
        }
    }

    public func connectSignetDirect(
        integrationID: String,
        instanceID: String = "personal",
        label: String = "",
        authType: String = "",
        token: String = "",
        url: String = "",
        grantAgentID: String = "*"
    ) async throws -> SignetOAuthCompletion {
        let result = try await callSignetRPC("_riptide/signet/connect", params: [
            "integrationId": .string(integrationID),
            "instanceId": .string(instanceID),
            "label": .string(label),
            "authType": .string(authType),
            "token": .string(token),
            "url": .string(url),
            "grantAgentId": .string(grantAgentID),
        ])
        guard let completion = SignetOAuthCompletion(wire: result) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not connect integration.")
        }
        return completion
    }

    public func disconnectSignet(upstreamID: String, deleteAccount: Bool = true) async throws {
        let result = try await callSignetRPC("_riptide/signet/disconnect", params: [
            "upstreamId": .string(upstreamID),
            "deleteAccount": .boolean(deleteAccount),
        ])
        guard result["ok"] == .boolean(true) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not disconnect integration.")
        }
    }

    public func updateSignetAgentGrants(
        agentID: String,
        grants: [SignetAgentGrant],
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws -> SignetAgentRecord {
        var params: [String: JSON] = [
            "agentId": .string(agentID),
            "grants": .array(grants.map(\.wireJSON)),
        ]
        if let ownerChallengeID, !ownerChallengeID.isEmpty,
           let ownerSignatureHex, !ownerSignatureHex.isEmpty {
            params["ownerChallengeId"] = .string(ownerChallengeID)
            params["ownerSignatureHex"] = .string(ownerSignatureHex)
        }
        let result = try await callSignetRPC("_riptide/signet/agent/grants", params: .object(params))
        if let authRequired = SignetOwnerAuthRequiredError(wire: result) {
            throw authRequired
        }
        guard result["ok"] == .boolean(true),
              let agentJSON = result["agent"],
              let agent = SignetAgentRecord(wire: agentJSON) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not update agent grants.")
        }
        return agent
    }

    public func upsertSignetCronMandate(
        agentID: String,
        jobID: String,
        name: String,
        instruction: String,
        allowedTools: [String],
        maxWritesPerRun: Int = 25,
        expiresAt: Int? = nil,
        enabled: Bool = true,
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws -> SignetCronMandateRecord {
        var params: [String: JSON] = [
            "agentId": .string(agentID),
            "jobId": .string(jobID),
            "name": .string(name),
            "instruction": .string(instruction),
            "allowedTools": .array(allowedTools.map { .string($0) }),
            "maxWritesPerRun": .integer(maxWritesPerRun),
            "enabled": .boolean(enabled),
        ]
        if let expiresAt, expiresAt > 0 {
            params["expiresAt"] = .integer(expiresAt)
        }
        if let ownerChallengeID, !ownerChallengeID.isEmpty,
           let ownerSignatureHex, !ownerSignatureHex.isEmpty {
            params["ownerChallengeId"] = .string(ownerChallengeID)
            params["ownerSignatureHex"] = .string(ownerSignatureHex)
        }
        let result = try await callSignetRPC("_riptide/signet/cron-mandate/upsert", params: .object(params))
        if let authRequired = SignetOwnerAuthRequiredError(wire: result) {
            throw authRequired
        }
        guard result["ok"] == .boolean(true),
              let mandateJSON = result["mandate"],
              let mandate = SignetCronMandateRecord(wire: mandateJSON) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not seal cron mandate.")
        }
        return mandate
    }

    public func deleteSignetCronMandate(
        mandateID: String,
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws {
        var params: [String: JSON] = [
            "mandateId": .string(mandateID),
        ]
        if let ownerChallengeID, !ownerChallengeID.isEmpty,
           let ownerSignatureHex, !ownerSignatureHex.isEmpty {
            params["ownerChallengeId"] = .string(ownerChallengeID)
            params["ownerSignatureHex"] = .string(ownerSignatureHex)
        }
        let result = try await callSignetRPC("_riptide/signet/cron-mandate/delete", params: .object(params))
        if let authRequired = SignetOwnerAuthRequiredError(wire: result) {
            throw authRequired
        }
        guard result["ok"] == .boolean(true) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not revoke cron mandate.")
        }
    }

    public func enrollSignetOwnerKey(
        pubkeyHex: String,
        label: String = "Riptide iPhone Face ID",
        keyType: String = "ios_secure_enclave"
    ) async throws -> SignetOwnerEnrollResult {
        let result = try await callSignetRPC("_riptide/signet/owner-key/enroll", params: [
            "pubkeyHex": .string(pubkeyHex),
            "label": .string(label),
            "keyType": .string(keyType),
        ])
        guard let enrolled = SignetOwnerEnrollResult(wire: result) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not start owner key enrollment.")
        }
        return enrolled
    }

    public func readSignetOwnerKeyStatus(requestID: String) async throws -> SignetOwnerEnrollStatus {
        let result = try await callSignetRPC("_riptide/signet/owner-key/status", params: [
            "requestId": .string(requestID),
        ])
        guard let status = SignetOwnerEnrollStatus(wire: result) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not check enrollment status.")
        }
        return status
    }

    public func createSignetAgent(
        id: String,
        name: String,
        description: String = "",
        grants: [SignetAgentGrant] = [],
        ownerChallengeID: String? = nil,
        ownerSignatureHex: String? = nil
    ) async throws -> SignetCreatedAgent {
        var params: [String: JSON] = [
            "id": .string(id),
            "name": .string(name),
            "description": .string(description),
            "grants": .array(grants.map(\.wireJSON)),
        ]
        if let ownerChallengeID, !ownerChallengeID.isEmpty,
           let ownerSignatureHex, !ownerSignatureHex.isEmpty {
            params["ownerChallengeId"] = .string(ownerChallengeID)
            params["ownerSignatureHex"] = .string(ownerSignatureHex)
        }
        let result = try await callSignetRPC("_riptide/signet/agent/create", params: .object(params))
        if let authRequired = SignetOwnerAuthRequiredError(wire: result) {
            throw authRequired
        }
        guard let created = SignetCreatedAgent(wire: result) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not create agent.")
        }
        return created
    }

    public func updateSignetJudge(
        provider: String,
        model: String,
        baseURL: String = ""
    ) async throws {
        let result = try await callSignetRPC("_riptide/signet/judge/update", params: [
            "provider": .string(provider),
            "model": .string(model),
            "baseUrl": .string(baseURL),
        ])
        guard result["ok"] == .boolean(true) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not update Alignment Judge.")
        }
    }

    public func testSignetJudge() async throws -> SignetJudgeTestResult {
        let result = try await callSignetRPC("_riptide/signet/judge/test")
        guard let verdict = SignetJudgeTestResult(wire: result) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Alignment Judge test failed.")
        }
        return verdict
    }

    public func resolveSignetEscalation(
        escalationID: String,
        approve: Bool,
        note: String = ""
    ) async throws {
        let result = try await callSignetRPC("_riptide/signet/escalation/resolve", params: [
            "escalationId": .string(escalationID),
            "approve": .boolean(approve),
            "note": .string(note),
        ])
        guard result["ok"] == .boolean(true) else {
            throw SignetOAuthError.rejected(result["error"]?.string ?? "Could not resolve escalation.")
        }
    }

    public func prompt(_ text: String, sessionID: String, attachments: [ChatAttachment] = []) async throws -> String {
        try await runPrompt(text, sessionID: sessionID, collectReply: false, attachments: attachments).reason
    }

    func promptWithDelivery(_ text: String, sessionID: String, attachments: [ChatAttachment], photoID: UUID?,
                            onWritten: @escaping @Sendable () async -> Void) async throws -> (reason: String, timedOut: Bool) {
        let result = try await runPrompt(text, sessionID: sessionID, collectReply: false, attachments: attachments,
                                         photoID: photoID, onWritten: onWritten)
        return (result.reason, result.timedOut)
    }

    public func promptForVoice(_ text: String, sessionID: String) async throws -> String {
        let result = try await runPrompt(text, sessionID: sessionID, collectReply: true)
        guard result.reason == "end_turn", !result.timedOut else { return "" }
        return result.reply
    }

    enum SteerOutcome: Equatable, Sendable { case accepted, idle, notDelivered }

    /// False means the host confirmed that it did not accept the follow-up.
    public func steer(_ text: String, sessionID: String, attachments: [ChatAttachment] = [],
                      observedAdmissionID: String? = nil) async throws -> Bool {
        try await steerOutcome(text, sessionID: sessionID, attachments: attachments,
                               observedAdmissionID: observedAdmissionID) == .accepted
    }

    func steerOutcome(_ text: String, sessionID: String, attachments: [ChatAttachment] = [],
                      photoID: UUID? = nil, observedAdmissionID: String?,
                      allowQueueHint: Bool = true) async throws -> SteerOutcome {
        guard loadedSessions.contains(sessionID), observedAdmissionID != nil || activePrompts.contains(sessionID) else { return .idle }
        var params: [String: JSON] = ["sessionId": .string(sessionID)]
        params["admissionId"] = observedAdmissionID.map(JSON.string)
        var sentPromptBlocks = false
        if attachments.isEmpty {
            params["text"] = .string(text)
        } else {
            let capabilities = try await initialize()
            let blocks = try await promptBlocks(text, attachments: attachments, capabilities: capabilities, photoID: photoID)
            let hasMediaBlock = blocks.contains { $0["type"]?.string != "text" }
            let supportsAttachmentBlocks = capabilities["_meta"]?["riptide.app/steering-attachments"] == .integer(1)
            if hasMediaBlock {
                guard supportsAttachmentBlocks else {
                    let message = allowQueueHint
                        ? "This host can’t steer image attachments while a reply is running. Hold Send to queue the message instead."
                        : "This host can’t steer image attachments while a reply is running."
                    throw ACPError.rejected(message)
                }
                params["prompt"] = .array(blocks)
                sentPromptBlocks = true
            } else {
                let combinedText = blocks.compactMap { $0["text"]?.string }.joined(separator: "\n")
                if combinedText.count <= 65_536 {
                    params["text"] = .string(combinedText)
                } else if supportsAttachmentBlocks {
                    params["prompt"] = .array(blocks)
                    sentPromptBlocks = true
                } else {
                    throw ACPError.rejected("This follow-up is too long to steer while a reply is running.")
                }
            }
        }
        let result: JSON
        do {
            result = try await call("_riptide/session/steer", .object(params))
        } catch ACPError.methodUnavailable {
            let message = allowQueueHint
                ? "This host can’t steer an active reply. Hold Send to queue the message instead."
                : "This host can’t steer an active reply."
            throw ACPError.rejected(message)
        } catch ACPError.invalidParameters where sentPromptBlocks {
            let message = allowQueueHint
                ? "Update the Riptide host bridge to steer with image attachments. Hold Send to queue the message instead."
                : "Update the Riptide host bridge to steer with image attachments."
            throw ACPError.rejected(message)
        }
        switch result["status"]?.string {
        case "steered": return .accepted
        case "idle": return result["delivered"] == .boolean(false) ? .notDelivered : .idle
        default: throw ACPError.malformedResponse
        }
    }

    private func runPrompt(_ text: String, sessionID: String, collectReply: Bool,
                           attachments: [ChatAttachment] = [], photoID: UUID? = nil,
                           onWritten: (@Sendable () async -> Void)? = nil) async throws -> (reason: String, reply: String, timedOut: Bool) {
        let capabilities = try await initialize()
        guard activePrompts.insert(sessionID).inserted else {
            throw ACPError.rejected("This conversation is already working.")
        }
        defer {
            activePrompts.remove(sessionID)
            voiceReplies.removeValue(forKey: sessionID)
            cancelledPrompts.remove(sessionID)
            closePermissions(in: sessionID)
        }
        if collectReply { voiceReplies[sessionID] = "" }
        let blocks = try await promptBlocks(text, attachments: attachments, capabilities: capabilities, photoID: photoID)
        if cancelledPrompts.contains(sessionID) { return ("cancelled", "", false) }
        let response = try await call("session/prompt", [
            "sessionId": .string(sessionID), "prompt": .array(blocks)
        ], onWritten: onWritten)
        guard let reason = response["stopReason"]?.string else { throw ACPError.malformedResponse }
        let timedOut = response["_meta"]?["app.riptide.turnFailure"]?.string == "timeout"
        return (reason, voiceReplies[sessionID] ?? "", timedOut)
    }

    private func acceptsImages(_ capabilities: JSON) -> Bool {
        capabilities["promptCapabilities"]?["image"] == .boolean(true)
            && (!restrictedSSH || stagesFiles(capabilities))
    }

    private func stagesFiles(_ capabilities: JSON) -> Bool {
        capabilities["_meta"]?["riptide.app/attachments"] == .integer(1)
    }

    // Some ACP runtimes only replay text. Carry an opaque reference to this device’s photo copy
    // in a text block so that replay can recover it without matching on the user's wording.
    static let photoReferencePrefix = "[Riptide photo reference: "
    static let photoReferenceSuffix = "]"

    private func promptBlocks(_ text: String, attachments: [ChatAttachment], capabilities: JSON,
                              photoID: UUID?) async throws -> [JSON] {
        var blocks: [JSON] = text.isEmpty ? [] : [["type": "text", "text": .string(text)]]
        guard !attachments.isEmpty else { return blocks }
        guard attachments.count <= ChatAttachment.maxCount,
              attachments.reduce(0, { $0 + $1.data.count }) <= ChatAttachment.acpByteLimit else {
            throw ACPError.rejected("A message can include up to four attachments and 1 MB total on this connection.")
        }

        let vision = acceptsImages(capabilities)
        let files = attachments.filter { $0.imageMIMEType == nil || !vision }
        if !files.isEmpty {
            if stagesFiles(capabilities) {
                let uploads: [JSON] = files.map { [
                    "name": .string($0.hostFilename), "dataBase64": .string($0.data.base64EncodedString())
                ] }
                let reply = try await call("riptide/stageAttachments", ["files": .array(uploads)])
                guard let paths = reply["paths"]?.array?.compactMap(\.string), paths.count == files.count,
                      paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains(where: \.isNewline) }) else {
                    throw ACPError.malformedResponse
                }
                for (file, path) in zip(files, paths) {
                    blocks.append(["type": "text", "text": .string(file.reference(to: path))])
                }
            } else {
                for file in files {
                    guard let contents = file.inlineText else {
                        throw ACPError.rejected("This agent connection can only attach small UTF-8 text files. Update the Riptide host bridge for other files.")
                    }
                    blocks.append(["type": "text", "text": .string("Attached text file: \(file.name)\n\(contents)")])
                }
            }
        }
        if let photoID {
            blocks.append(["type": "text", "text": .string(Self.photoReferencePrefix + photoID.uuidString + Self.photoReferenceSuffix)])
        }
        if vision {
            for image in attachments {
                guard let mime = image.imageMIMEType else { continue }
                blocks.append(["type": "text", "text": .string("Attached image: \(image.name)")])
                blocks.append(["type": "image", "mimeType": .string(mime), "data": .string(image.data.base64EncodedString())])
            }
        }
        return blocks
    }

    public func cancel(sessionID: String) async throws {
        guard !disconnected else { throw ACPError.disconnected }
        guard activePrompts.contains(sessionID) else { return }
        cancelledPrompts.insert(sessionID)
        do { try await send(.notification("session/cancel", params: ["sessionId": .string(sessionID)])) }
        catch { cancelledPrompts.remove(sessionID); throw error }
        for id in permissions.values.filter({ $0.request.sessionID == sessionID }).map(\.request.id) {
            try? await resolve(id, optionID: nil)
        }
    }

    public func resolve(_ permissionID: UUID, optionID: String?) async throws {
        guard !disconnected, let pending = permissions[permissionID] else { throw ACPError.permissionExpired }
        let outcome: JSON
        if let optionID {
            guard !cancelledPrompts.contains(pending.request.sessionID),
                  let option = pending.request.options.first(where: { $0.id == optionID }),
                  ["allow_once", "reject_once"].contains(option.kind) else { throw ACPError.permissionExpired }
            outcome = ["outcome": "selected", "optionId": .string(optionID)]
        } else {
            outcome = ["outcome": "cancelled"]
        }
        closePermission(permissionID, sessionID: pending.request.sessionID)
        try await send(.reply(pending.wireID, result: ["outcome": outcome]))
    }

    private func initialize() async throws -> JSON {
        guard !disconnected else { throw ACPError.disconnected }
        let handshake = startInitialize()
        return try await handshake.value
    }

    private func startInitialize() -> Task<JSON, any Error> {
        if let initialization { return initialization }
        reader = Task { [weak self, transport] in
            do {
                for try await data in transport.incoming {
                    guard !Task.isCancelled else { return }
                    await self?.receive(data)
                }
            } catch {}
            await self?.disconnect()
        }
        let handshake = Task {
            defer { self.markInitFirstRequestWritten() }
            func negotiate(capabilities: JSON, onWritten: (@Sendable () async -> Void)? = nil) async throws -> JSON {
                let reply = try await call("initialize", [
                    "protocolVersion": .integer(1), "clientCapabilities": capabilities,
                    "clientInfo": ["name": "riptide", "version": "0.1.0"]
                ], onWritten: onWritten)
                guard reply["protocolVersion"] == .integer(1) else { throw ACPError.protocolVersion }
                let agentCapabilities = reply["agentCapabilities"] ?? [:]
                if let onSenderIdentity {
                    let advertised = SenderAttribution.validName(agentCapabilities["_meta"]?[SenderAttribution.wireMetadataKey]?.string)
                    await onSenderIdentity(advertised)
                }
                return agentCapabilities
            }
            var metadata: [String: JSON] = [:]
            if usesLegacyRiptideExtensions {
                metadata["app.riptide.assistantProgress"] = .boolean(true)
                if restrictedSSH && requestsFastResume { metadata["app.riptide.fastResume"] = .boolean(true) }
            }
            let preferred: [String: JSON] = metadata.isEmpty ? [:] : ["_meta": .object(metadata)]
            var modern = preferred
            if usesLegacyRiptideExtensions {
                metadata["app.riptide.generatedImage"] = .boolean(true)
                modern["_meta"] = .object(metadata)
            }
            modern["session"] = ["configOptions": ["boolean": [:]]]
            do {
                return try await negotiate(capabilities: .object(modern), onWritten: {
                    await self.markInitFirstRequestWritten()
                })
            } catch ACPError.invalidParameters {
                // Older ACP launchers can reject newer client capability fields.
            }
            guard usesLegacyRiptideExtensions && restrictedSSH else {
                return try await negotiate(capabilities: .object(preferred))
            }
            if requestsFastResume {
                do { return try await negotiate(capabilities: .object(preferred)) }
                catch ACPError.invalidParameters {}
            }
            do {
                return try await negotiate(capabilities: ["_meta": ["app.riptide.assistantProgress": .boolean(true)]])
            } catch ACPError.invalidParameters {
                return try await negotiate(capabilities: [:])
            }
        }
        initialization = handshake
        return handshake
    }

    private struct ProbeTimeoutError: Error {}

    private func withProbeTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ProbeTimeoutError()
            }
            guard let first = try await group.next() else {
                throw ProbeTimeoutError()
            }
            group.cancelAll()
            return first
        }
    }

    private func call(_ method: String, _ params: JSON,
                      timeout: Duration? = nil,
                      timeoutError: (any Error)? = nil,
                      onWritten: (@Sendable () async -> Void)? = nil) async throws -> JSON {
        try Task.checkCancellation()
        guard !disconnected else { throw ACPError.disconnected }
        nextID += 1
        let id = JSON.integer(nextID)
        let effectiveTimeout = timeout ?? defaultRequestTimeout
        let timeoutTask: Task<Void, Never>? = method == "session/prompt" ? nil : Task { [weak self] in
            do { try await Task.sleep(for: effectiveTimeout) } catch { return }
            await self?.fail(id, error: timeoutError ?? ACPError.rejected("The agent did not respond in time."))
        }
        defer { timeoutTask?.cancel() }
        let resumeSessionID = method == "_riptide/session/resume" ? params["sessionId"]?.string : nil
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                Task {
                    guard pending[id] != nil else { return }
                    if let resumeSessionID {
                        inflightResumeIDs[resumeSessionID, default: []].insert(id)
                    }
                    do {
                        try await send(.request(method, id: id, params: params))
                        await onWritten?()
                    } catch {
                        if resumeSessionID != nil {
                            clearInflightResumeID(id)
                        }
                        fail(id, error: error)
                    }
                }
            }
        } onCancel: {
            Task { await self.fail(id, error: CancellationError()) }
        }
    }

    private let wireEncoder = JSONEncoder()
    private let wireDecoder = JSONDecoder()

    private func send(_ message: JSON) async throws {
        try await transport.send(wireEncoder.encode(message))
    }

    private func receive(_ data: Data) async {
        guard let message = try? wireDecoder.decode(JSON.self, from: data),
              message["jsonrpc"] == "2.0" else { return }
        if let method = message["method"]?.string {
            let params = message["params"] ?? [:]
            if let id = message["id"], id.rpcID {
                if method == "session/request_permission", let sessionID = params["sessionId"]?.string,
                   let tool = params["toolCall"], let options = params["options"]?.array {
                    guard activePrompts.contains(sessionID) || loadedSessions.contains(sessionID)
                            || replaying[sessionID] != nil || resumingHistory[sessionID] != nil,
                          !cancelledPrompts.contains(sessionID) else {
                        try? await send(.reply(id, result: ["outcome": ["outcome": "cancelled"]]))
                        return
                    }
                    let request = PermissionRequest(
                        id: UUID(), sessionID: sessionID, title: tool["title"]?.string ?? "Tool action",
                        options: options.compactMap { option in
                            guard let id = option["optionId"]?.string, let name = option["name"]?.string,
                                  let kind = option["kind"]?.string else { return nil }
                            return PermissionRequest.Option(id: id, name: name, kind: kind)
                        }, toolCallID: tool["toolCallId"]?.string
                    )
                    permissions[request.id] = (id, request)
                    emit.yield(.permission(request))
                } else {
                    try? await send(.failure(id, code: -32601, message: "Unsupported client request"))
                }
            } else if method == "_riptide/session/history", let sessionID = params["sessionId"]?.string,
                      let update = params["update"] {
                resumingHistory[sessionID]?.append(update)
            } else if method == "_riptide/agent/profile", initialization != nil {
                if let proposed = params["name"]?.string, let name = RemoteProfile.validDisplayName(proposed) {
                    await onDisplayName?(name)
                }
                if let proposed = params["activityTitle"]?.string, let title = RemoteProfile.validActivityTitle(proposed) {
                    await onActivityTitle?(title)
                }
                if let onProfilePhoto, let photo = params["photo"],
                   let revision = photo["revision"]?.string.flatMap(UUID.init(uuidString:)),
                   let encoded = photo["dataBase64"]?.string, encoded.utf8.count <= 349_528,
                   let bytes = Data(base64Encoded: encoded), (1...262_144).contains(bytes.count) {
                    await onProfilePhoto(revision, bytes)
                }
            } else if method == "_riptide/jobs/changed", initialization != nil {
                if let snapshot = AgentJobsSnapshot(wire: params) {
                    let events = params["events"]?.array?.compactMap(AgentJobChangeEvent.init(wire:)) ?? []
                    emit.yield(.jobsChanged(snapshot: snapshot, events: events))
                }
            } else if method == "session/update", let sessionID = params["sessionId"]?.string, let update = params["update"] {
                if update["sessionUpdate"] == "session_info_update", let key = update["_meta"]?["sessionKey"]?.string,
                   let count = newVoiceSessionKeys?.count, count < 24, key.utf8.count <= 512 {
                    newVoiceSessionKeys?[sessionID] = key
                }
                guard let event = Self.event(update, sessionID: sessionID, replaying: replaying[sessionID] != nil) else { return }
                if resumingHistory[sessionID] != nil, case .turnActivity(_, let working, _, _) = event {
                    resumingTurnWorking[sessionID] = working
                }
                if case .message(_, _, .assistant, let text, _) = event, let soFar = voiceReplies[sessionID] {
                    voiceReplies[sessionID] = String((soFar + text).suffix(4_800))
                }
                if replaying[sessionID] != nil {
                    replaying[sessionID]?.append(event)
                } else {
                    if case .replyTimedOut = event { closePermissions(in: sessionID) }
                    emit.yield(event)
                }
            }
        } else if let id = message["id"] {
            clearInflightResumeID(id)
            guard let request = pending.removeValue(forKey: id) else { return }
            if let error = message["error"]?["message"]?.string {
                switch message["error"]?["code"]?.integer {
                case -32601: request.resume(throwing: ACPError.methodUnavailable(error))
                case -32602: request.resume(throwing: ACPError.invalidParameters(error))
                default: request.resume(throwing: ACPError.rejected(error))
                }
            }
            else if let result = message["result"] { request.resume(returning: result) }
            else { request.resume(throwing: ACPError.malformedResponse) }
        }
    }

    private static func messageTimestamp(_ value: JSON?) -> Date? {
        let seconds: Double
        switch value {
        case .number(let value): seconds = value
        case .integer(let value): seconds = Double(value)
        default: return nil
        }
        guard seconds.isFinite, (0..<253_402_300_800).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static let isoDateLock = NSLock()
    private nonisolated(unsafe) static let isoFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let isoPlainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func sessionUpdatedAt(_ value: JSON?) -> Date? {
        if let numeric = messageTimestamp(value) { return numeric }
        guard let raw = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        isoDateLock.lock()
        defer { isoDateLock.unlock() }
        if let date = isoFractionalFormatter.date(from: raw) { return date }
        return isoPlainFormatter.date(from: raw)
    }

    private static func event(_ update: JSON, sessionID: String, replaying: Bool) -> ACPEvent? {
        switch update["sessionUpdate"]?.string {
        case "session_info_update":
            let metadata = update["_meta"]
            if metadata?["app.riptide.turnFailure"]?.string == "timeout" { return .replyTimedOut(sessionID: sessionID) }
            if let usage = metadata?["app.riptide.usageLimits"],
               let snapshot = SubscriptionUsageSnapshot(wire: usage) {
                return .subscriptionUsage(sessionID: sessionID, runtimeID: usage["runtime"]?.string, snapshot: snapshot)
            }
            if let item = metadata?["app.riptide.contextCompaction"],
               case .boolean(let running)? = item["running"],
               let compaction = ContextCompaction(item, running: running, replaying: replaying) {
                return .contextCompaction(sessionID: sessionID, compaction)
            }
            guard case .boolean(let working)? = metadata?["app.riptide.turnWorking"] else { return nil }
            let admissionID = metadata?["app.riptide.steerAdmissionId"]?.string
                .flatMap { !$0.isEmpty && $0.utf8.count <= 256 ? $0 : nil }
            let startedAt = working ? Self.messageTimestamp(metadata?["app.riptide.turnStartedAt"]) : nil
            return .turnActivity(
                sessionID: sessionID,
                working: working,
                steerAdmissionID: working ? admissionID : nil,
                startedAt: startedAt
            )
        case "compaction_update":
            guard let compaction = ContextCompaction(acpCompactionUpdate: update, replaying: replaying) else { return nil }
            return .contextCompaction(sessionID: sessionID, compaction)
        case "compaction_summary_chunk":
            guard let compaction = ContextCompaction(acpSummaryChunk: update, replaying: replaying) else { return nil }
            return .contextCompaction(sessionID: sessionID, compaction)
        case "agent_thought_chunk":
            guard update["content"]?["type"] == "text", let text = update["content"]?["text"]?.string,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .agentActivity(sessionID: sessionID)
        case "plan":
            guard let steps = update["entries"]?.array else { return nil }
            return .plan(sessionID: sessionID, steps: steps.prefix(24).compactMap { TurnPlanStep($0) })
        case "agent_message_chunk", "user_message_chunk":
            let role: ChatRole = update["sessionUpdate"] == "agent_message_chunk" ? .assistant : .user
            let wireMessageID = update["messageId"]?.string
            let metadata = update["_meta"]
            let messageID = wireMessageID ?? metadata?["app.riptide.messageRowId"]?.integer.map(String.init)
            let timestamp = Self.messageTimestamp(metadata?["app.riptide.messageTimestamp"]) ?? (replaying ? nil : .now)
            if role == .assistant,
               let rawID = update["_meta"]?["app.riptide.generatedImage"]?.string, let id = UUID(uuidString: rawID) {
                return .photo(sessionID: sessionID, messageID: "image-\(id.uuidString)", role: role,
                              photo: TranscriptPhoto(name: "Generated image", source: .agentImage(id)), timestamp: timestamp)
            }
            let content = update["content"]
            if content?["type"] == "image",
               let mimeType = content?["mimeType"]?.string, mimeType.hasPrefix("image/"),
               let bytes = TranscriptPhoto.imageData(content?["data"]?.string) {
                return .photo(sessionID: sessionID, messageID: messageID, role: role,
                              photo: TranscriptPhoto(name: role == .assistant ? "Generated image" : "Photo", source: .data(bytes)),
                              timestamp: timestamp)
            }
            guard content?["type"] == "text", let text = content?["text"]?.string else { return nil }
            if replaying, role == .assistant, wireMessageID == nil, let compaction = ContextCompaction(legacyRecord: text) {
                return .contextCompaction(sessionID: sessionID, compaction)
            }
            if role == .assistant, let messageID, update["_meta"]?["app.riptide.assistantProgress"] == .boolean(true) {
                return .assistantProgress(sessionID: sessionID, messageID: messageID, text: text)
            }
            return .message(sessionID: sessionID, messageID: messageID, role: role, text: text, timestamp: timestamp)
        case "tool_call", "tool_call_update":
            guard let id = update["toolCallId"]?.string else { return nil }
            return .tool(sessionID: sessionID, activity: ToolActivity(
                id: id, title: update["title"]?.string, status: update["status"]?.string
            ))
        case "config_option_update":
            guard let options = update["configOptions"]?.array else { return nil }
            return .configOptions(sessionID: sessionID, options: SessionConfigOption.parse(options))
        case "usage_update":
            guard let used = update["used"]?.integer, let size = update["size"]?.integer,
                  let usage = ContextUsage(used: used, capacity: size) else { return nil }
            return .context(sessionID: sessionID, usage: usage)
        default: return nil
        }
    }

    private func fail(_ id: JSON, error: any Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
        if error is CancellationError {
            // Keep the cancelled request ID tracked briefly so stray wire notifications from an
            // in-flight orphaned response cannot interleave with an immediate retry, but bound
            // the window so an unanswered request never permanently wedges fast resume.
            if hasInflightResumeID(id), inflightResumeCleanupTasks[id] == nil {
                let drainTimeout = orphanResumeDrainTimeout
                inflightResumeCleanupTasks[id] = Task { [weak self] in
                    do {
                        try await Task.sleep(for: drainTimeout)
                    } catch {
                        return
                    }
                    await self?.clearInflightResumeID(id)
                }
            }
        } else {
            clearInflightResumeID(id)
        }
    }

    private func closePermissions(in sessionID: String) {
        for id in permissions.values.filter({ $0.request.sessionID == sessionID }).map(\.request.id) {
            closePermission(id, sessionID: sessionID)
        }
    }

    private func closePermission(_ id: UUID, sessionID: String) {
        permissions.removeValue(forKey: id)
        emit.yield(.permissionClosed(sessionID: sessionID, id: id))
    }

    private func disconnect() {
        disconnected = true
        for task in inflightResumeCleanupTasks.values { task.cancel() }
        inflightResumeCleanupTasks.removeAll()
        inflightResumeIDs.removeAll()
        markInitFirstRequestWritten()
        let waiting = pending.values
        pending.removeAll()
        for continuation in waiting { continuation.resume(throwing: ACPError.disconnected) }
        for (id, entry) in Array(permissions) { closePermission(id, sessionID: entry.request.sessionID) }
        emit.finish()
    }
}
