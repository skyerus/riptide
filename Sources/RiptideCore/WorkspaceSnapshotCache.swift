import CryptoKit
import Foundation

public struct CachedSessionSummary: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let cwd: String?
    public let nativeSessionKey: String?
    public let lastActivityAt: Date?
    public let lastMessagePreview: String?

    public init(
        id: String,
        title: String,
        cwd: String?,
        nativeSessionKey: String? = nil,
        lastActivityAt: Date? = nil,
        lastMessagePreview: String? = nil
    ) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.nativeSessionKey = nativeSessionKey
        self.lastActivityAt = lastActivityAt
        self.lastMessagePreview = lastMessagePreview
    }

    public var sessionSummary: SessionSummary {
        SessionSummary(id: id, title: title, cwd: cwd, nativeSessionKey: nativeSessionKey, updatedAt: lastActivityAt)
    }
}

public struct WorkspaceShellSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let sessions: [CachedSessionSummary]
    public let lastModelName: String?
    public let lastConfigOptions: [SessionConfigOption]
    public let localSender: String?
    public let updatedAt: Date

    public init(
        sessions: [CachedSessionSummary],
        lastModelName: String? = nil,
        lastConfigOptions: [SessionConfigOption] = [],
        localSender: String? = nil,
        updatedAt: Date = .now,
        schemaVersion: Int = WorkspaceShellSnapshot.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.sessions = sessions
        self.lastModelName = lastModelName
        self.lastConfigOptions = lastConfigOptions
        self.localSender = SenderAttribution.validName(localSender)
        self.updatedAt = updatedAt
    }
}

public struct CachedTranscriptMessage: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let messageID: String?
    public let role: ChatRole
    public let text: String
    public let sender: String?
    public let timestamp: Date?

    public init(
        id: UUID = UUID(),
        messageID: String? = nil,
        role: ChatRole,
        text: String,
        sender: String? = nil,
        timestamp: Date? = nil
    ) {
        self.id = id
        self.messageID = messageID
        self.role = role
        self.text = text
        self.sender = SenderAttribution.validName(sender)
        self.timestamp = timestamp
    }
}

public enum CachedTranscriptEntry: Identifiable, Codable, Equatable, Sendable {
    case message(CachedTranscriptMessage)
    case tool(id: UUID, activity: ToolActivity)
    case contextCompaction(id: UUID, compaction: ContextCompaction)

    public var id: UUID {
        switch self {
        case .message(let message): message.id
        case .tool(let id, _): id
        case .contextCompaction(let id, _): id
        }
    }

    public var isMessage: Bool {
        if case .message = self { return true }
        return false
    }
}

public struct CachedChatTranscript: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2
    public static let defaultMaxMessages = 120

    public let schemaVersion: Int
    public let entries: [CachedTranscriptEntry]
    public let savedAt: Date

    public var messages: [CachedTranscriptMessage] {
        entries.compactMap { entry in
            if case .message(let message) = entry { return message }
            return nil
        }
    }

    public init(
        entries: [CachedTranscriptEntry],
        savedAt: Date = .now,
        schemaVersion: Int = CachedChatTranscript.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.entries = entries
        self.savedAt = savedAt
    }

    public init(
        messages: [CachedTranscriptMessage],
        savedAt: Date = .now,
        schemaVersion: Int = CachedChatTranscript.currentSchemaVersion
    ) {
        self.init(
            entries: messages.map(CachedTranscriptEntry.message),
            savedAt: savedAt,
            schemaVersion: schemaVersion
        )
    }

    public init(transcript: Transcript, maxMessages: Int = CachedChatTranscript.defaultMaxMessages, savedAt: Date = .now) {
        let mapped: [CachedTranscriptEntry] = transcript.entries.compactMap { entry in
            switch entry.content {
            case .message(let role, let text):
                guard entry.isConversationMessage else { return nil }
                return .message(CachedTranscriptMessage(
                    id: entry.id,
                    messageID: entry.messageID,
                    role: role,
                    text: text,
                    sender: entry.sender,
                    timestamp: entry.timestamp
                ))
            case .tool(let activity):
                return .tool(id: entry.id, activity: activity)
            case .contextCompaction(let compaction):
                return .contextCompaction(id: entry.id, compaction: compaction)
            case .pairingReceipt, .jobChange:
                return nil
            }
        }
        guard maxMessages > 0 else {
            self.init(entries: [], savedAt: savedAt)
            return
        }
        // Keep the recent tail containing at most `maxMessages` conversation messages,
        // preserving any interleaved tool-call groups and context compactions.
        var remainingMessages = maxMessages
        var startIndex = mapped.endIndex
        for index in mapped.indices.reversed() {
            if mapped[index].isMessage {
                if remainingMessages == 0 { break }
                remainingMessages -= 1
            }
            startIndex = index
        }
        self.init(entries: Array(mapped[startIndex...]), savedAt: savedAt)
    }

    public func makeTranscript() -> Transcript {
        var transcript = Transcript()
        for entry in entries {
            switch entry {
            case .message(let message):
                transcript.appendCachedMessage(
                    id: message.id,
                    messageID: message.messageID,
                    role: message.role,
                    text: message.text,
                    sender: message.sender,
                    timestamp: message.timestamp
                )
            case .tool(let id, let activity):
                transcript.appendCachedTool(id: id, activity: activity)
            case .contextCompaction(let id, let compaction):
                transcript.appendCachedCompaction(id: id, compaction: compaction)
            }
        }
        return transcript
    }
}

public struct WorkspaceSnapshotCache: Sendable {
    public static let defaultRoot = URL.cachesDirectory.appending(path: "RiptideSnapshots-v1")
    public static let maxChatsPerWorkspace = 24
    public static let maxChatBytes = 512 * 1024
    public static let maxShellBytes = 512 * 1024

    private let directory: URL
    private let chatsDirectory: URL
    private let shellFile: URL

    public init(workspace: String, root: URL = WorkspaceSnapshotCache.defaultRoot) {
        let workspaceDir = root.appending(path: Self.key(workspace), directoryHint: .isDirectory)
        directory = workspaceDir
        chatsDirectory = workspaceDir.appending(path: "chats", directoryHint: .isDirectory)
        shellFile = workspaceDir.appending(path: "shell.json")
    }

    private static let ioQueue = DispatchQueue(label: "app.riptide.workspace-snapshot-cache", qos: .userInitiated)

    public func loadShell() -> WorkspaceShellSnapshot? {
        Self.ioQueue.sync {
            guard let size = try? shellFile.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= Self.maxShellBytes,
                  let data = try? Data(contentsOf: shellFile) else { return nil }
            do {
                let decoded = try Self.decoder().decode(WorkspaceShellSnapshot.self, from: data)
                guard decoded.schemaVersion == WorkspaceShellSnapshot.currentSchemaVersion else {
                    try? FileManager.default.removeItem(at: shellFile)
                    return nil
                }
                return decoded
            } catch {
                try? FileManager.default.removeItem(at: shellFile)
                return nil
            }
        }
    }

    public func saveShell(_ snapshot: WorkspaceShellSnapshot) {
        let directory = self.directory
        let shellFile = self.shellFile
        Self.ioQueue.async {
            guard let data = try? Self.encoder().encode(snapshot), data.count <= Self.maxShellBytes else {
                try? FileManager.default.removeItem(at: shellFile)
                return
            }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: shellFile, options: [.atomic, .completeFileProtection])
            } catch {
                // A locked or unavailable disk cache never prevents connecting to the live chat.
            }
        }
    }

    public func hasTranscript(for sessionID: String) -> Bool {
        Self.ioQueue.sync {
            FileManager.default.fileExists(atPath: chatFile(sessionID).path)
        }
    }

    public func transcriptModifiedAt(for sessionID: String) -> Date? {
        Self.ioQueue.sync {
            try? chatFile(sessionID).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    public func transcriptModifiedAtAsync(for sessionID: String) async -> Date? {
        let url = chatFile(sessionID)
        return await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                continuation.resume(returning: date)
            }
        }
    }

    public func loadTranscript(for sessionID: String) -> CachedChatTranscript? {
        Self.ioQueue.sync {
            readTranscriptSynchronously(for: sessionID)
        }
    }

    public func loadTranscriptAsync(for sessionID: String) async -> (snapshot: CachedChatTranscript, modifiedAt: Date?)? {
        let copy = self
        return await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                guard let snapshot = copy.readTranscriptSynchronously(for: sessionID) else {
                    continuation.resume(returning: nil)
                    return
                }
                let modifiedAt = try? copy.chatFile(sessionID).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                continuation.resume(returning: (snapshot, modifiedAt))
            }
        }
    }

    private func readTranscriptSynchronously(for sessionID: String) -> CachedChatTranscript? {
        let url = chatFile(sessionID)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.maxChatBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        do {
            let decoded = try Self.decoder().decode(CachedChatTranscript.self, from: data)
            guard decoded.schemaVersion == CachedChatTranscript.currentSchemaVersion else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return decoded
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    public func saveTranscript(_ snapshot: CachedChatTranscript, for sessionID: String) {
        let copy = self
        Self.ioQueue.async {
            let url = copy.chatFile(sessionID)
            guard !snapshot.entries.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            let encoder = Self.encoder()
            guard let data = Self.encodeBoundedTranscript(snapshot, encoder: encoder) else {
                // An older copy of a thread now too large to keep would paint stale on reopen.
                try? FileManager.default.removeItem(at: url)
                return
            }
            do {
                try FileManager.default.createDirectory(at: copy.chatsDirectory, withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                copy.enforceChatLRU(keeping: url)
            } catch {
                // A locked or unavailable disk cache never prevents connecting to the live chat.
            }
        }
    }

    public func saveTranscript(_ transcript: Transcript, for sessionID: String, savedAt: Date = .now) {
        let copy = self
        Self.ioQueue.async {
            let snapshot = CachedChatTranscript(transcript: transcript, savedAt: savedAt)
            let url = copy.chatFile(sessionID)
            guard !snapshot.entries.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            let encoder = Self.encoder()
            guard let data = Self.encodeBoundedTranscript(snapshot, encoder: encoder) else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            do {
                try FileManager.default.createDirectory(at: copy.chatsDirectory, withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                copy.enforceChatLRU(keeping: url)
            } catch {
                // A locked or unavailable disk cache never prevents connecting to the live chat.
            }
        }
    }

    public func removeTranscript(for sessionID: String) {
        let url = chatFile(sessionID)
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func removeWorkspace() {
        let dir = directory
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    public static func totalCacheBytes(root: URL = defaultRoot) -> Int64 {
        ioQueue.sync {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return 0 }
            var total: Int64 = 0
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      let size = values.fileSize else { continue }
                total += Int64(size)
            }
            return total
        }
    }

    public static func cachedChatCount(root: URL = defaultRoot) -> Int {
        ioQueue.sync {
            guard let workspaces = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return 0 }
            var count = 0
            for workspace in workspaces {
                let chatsDir = workspace.appending(path: "chats", directoryHint: .isDirectory)
                guard let files = try? FileManager.default.contentsOfDirectory(
                    at: chatsDir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                count += files.count { url in
                    (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }
            }
            return count
        }
    }

    public static func clearAllCaches(root: URL = defaultRoot) {
        ioQueue.async {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func chatFile(_ sessionID: String) -> URL {
        chatsDirectory.appending(path: "\(Self.key(sessionID)).json")
    }

    private func enforceChatLRU(keeping latest: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: chatsDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }
        let others = files.filter { $0 != latest }.sorted { lhs, rhs in
            let leftDate = (try? lhs.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            let rightDate = (try? rhs.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            return leftDate > rightDate
        }
        for stale in others.dropFirst(max(Self.maxChatsPerWorkspace - 1, 0)) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    private static func encodeBoundedTranscript(_ snapshot: CachedChatTranscript, encoder: JSONEncoder) -> Data? {
        if let data = try? encoder.encode(snapshot), data.count <= maxChatBytes {
            return data
        }
        // Progressively drop older entries so long chats still cache their recent tail within 512 KB.
        var count = snapshot.entries.count / 2
        while count > 0 {
            let trimmed = CachedChatTranscript(
                entries: Array(snapshot.entries.suffix(count)),
                savedAt: snapshot.savedAt,
                schemaVersion: snapshot.schemaVersion
            )
            if let data = try? encoder.encode(trimmed), data.count <= maxChatBytes {
                return data
            }
            count /= 2
        }
        return nil
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
