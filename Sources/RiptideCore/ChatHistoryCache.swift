import CryptoKit
import Foundation

struct ChatHistoryCheckpoint: Codable, Equatable, Sendable {
    let rows: Int
    let digest: String

    var wire: JSON { ["rows": .integer(rows), "digest": .string(digest)] }

    init?(wire: JSON?) {
        guard let rows = wire?["rows"]?.integer, rows >= 0,
              let digest = wire?["digest"]?.string, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.rows = rows
        self.digest = digest
    }
}

struct ChatHistorySnapshot: Codable, Equatable, Sendable {
    /// Schema v2 requires explicit integrity verification (`verifiedUpdateCount`) so any
    /// legacy v1 cache entry persisted before end-to-end replay count validation is
    /// automatically evicted on first read instead of pinning a truncated transcript.
    static let currentSchemaVersion = 2

    let schemaVersion: Int?
    let checkpoint: ChatHistoryCheckpoint
    let updates: [JSON]
    let verifiedUpdateCount: Int?

    init(
        checkpoint: ChatHistoryCheckpoint,
        updates: [JSON],
        verifiedUpdateCount: Int? = nil,
        schemaVersion: Int? = ChatHistorySnapshot.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.checkpoint = checkpoint
        self.updates = updates
        self.verifiedUpdateCount = verifiedUpdateCount ?? updates.count
    }

    var isIntegrityValid: Bool {
        guard schemaVersion == Self.currentSchemaVersion else { return false }
        guard let verifiedUpdateCount, verifiedUpdateCount == updates.count else { return false }
        return true
    }
}

public struct ChatHistoryCache: Sendable {
    private let directory: URL
    private static let byteLimit = 8 * 1_048_576
    private static let chatLimit = 8

    public init(workspace: String, root: URL = URL.cachesDirectory.appending(path: "ACPChatHistory-v1")) {
        directory = root.appending(path: Self.key(workspace))
    }

    private static let ioQueue = DispatchQueue(label: "app.riptide.chat-history-cache", qos: .userInitiated)

    func read(_ chat: String) -> ChatHistorySnapshot? {
        Self.ioQueue.sync {
            readSynchronously(chat)
        }
    }

    func readAsync(_ chat: String) async -> (snapshot: ChatHistorySnapshot, modifiedAt: Date?)? {
        await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                guard let snapshot = readSynchronously(chat) else {
                    continuation.resume(returning: nil)
                    return
                }
                let modifiedAt = try? file(chat).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                continuation.resume(returning: (snapshot, modifiedAt))
            }
        }
    }

    private func readSynchronously(_ chat: String) -> ChatHistorySnapshot? {
        let url = file(chat)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        guard size <= Self.byteLimit,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ChatHistorySnapshot.self, from: data),
              decoded.isIntegrityValid else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return decoded
    }

    func modifiedAt(_ chat: String) -> Date? {
        Self.ioQueue.sync {
            try? file(chat).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    func modifiedAtAsync(_ chat: String) async -> Date? {
        let target = file(chat)
        return await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                let date = try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                continuation.resume(returning: date)
            }
        }
    }

    func write(_ snapshot: ChatHistorySnapshot, chat: String, writtenAt: Date = .now) {
        let copy = self
        Self.ioQueue.async {
            let url = copy.file(chat)
            guard snapshot.isIntegrityValid,
                  let data = try? JSONEncoder().encode(snapshot),
                  data.count <= Self.byteLimit else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            do {
                try FileManager.default.createDirectory(at: copy.directory, withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                try? FileManager.default.setAttributes([.modificationDate: writtenAt], ofItemAtPath: url.path)
                let keys: Set<URLResourceKey> = [.contentModificationDateKey]
                let files = try FileManager.default.contentsOfDirectory(at: copy.directory, includingPropertiesForKeys: Array(keys))
                let others = files.filter { $0 != url }.sorted {
                    ((try? $0.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast) >
                        ((try? $1.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast)
                }
                for old in others.dropFirst(Self.chatLimit - 1) { try? FileManager.default.removeItem(at: old) }
            } catch {
                // A locked or unavailable cache never prevents connecting to the live chat.
            }
        }
    }

    func remove(_ chat: String) {
        let target = file(chat)
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: target)
        }
    }

    public func removeWorkspace() {
        let dir = directory
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func file(_ chat: String) -> URL { directory.appending(path: Self.key(chat)) }

    private static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
