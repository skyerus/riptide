import Foundation

public struct SSHHostKey: Hashable, Sendable {
    public let host: String
    public let port: Int
    public let username: String
    public let fingerprint: String

    public init(host: String, port: Int, username: String, fingerprint: String) {
        self.host = host
        self.port = port
        self.username = username
        self.fingerprint = fingerprint
    }
}

public enum SSHHostMuxError: LocalizedError, Equatable, Sendable {
    case unsupported
    case disconnected
    case timeout
    case unauthorized(String)
    case malformedFrame

    public var errorDescription: String? {
        switch self {
        case .unsupported: "This host does not support multiplexed ACP connections."
        case .disconnected: "The shared host SSH connection closed."
        case .timeout: "Timed out waiting for the shared host connection."
        case .unauthorized(let message): message
        case .malformedFrame: "The host returned an invalid multiplexed frame."
        }
    }
}

public protocol SSHHostMuxTransportFactory: Sendable {
    func makeMuxTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport
    func makeDirectTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport
}

private struct UnavailableMuxTransport: ACPTransport {
    let incoming = AsyncThrowingStream<Data, any Error> { $0.finish(throwing: SSHHostMuxError.disconnected) }
    func send(_ message: Data) async throws { throw SSHHostMuxError.disconnected }
}

struct DefaultSSHHostMuxTransportFactory: SSHHostMuxTransportFactory {
    static let maxMuxFrameBytes = 2 * 1024 * 1024 + 8192

    func makeMuxTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport {
        guard let pin = SSHHostPin(key.fingerprint) else {
            return UnavailableMuxTransport()
        }
        return SSHACPTransport(
            host: key.host,
            port: key.port,
            username: key.username,
            identity: identity,
            pin: pin,
            command: "riptide-acp-mux",
            maximumFrameBytes: Self.maxMuxFrameBytes
        )
    }

    func makeDirectTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport {
        guard let pin = SSHHostPin(key.fingerprint) else {
            return UnavailableMuxTransport()
        }
        return SSHACPTransport(
            host: key.host,
            port: key.port,
            username: key.username,
            identity: identity,
            pin: pin,
            command: "riptide-acp"
        )
    }
}

/// Maintains a single shared `riptide-acp-mux` SSH connection to a host and
/// multiplexes multiple authenticated virtual `ACPTransport` channels over it.
public actor SSHHostMultiplexer {
    private struct ActiveConnection {
        let id: UUID
        let transport: any ACPTransport
        let challenge: String
        let supportsPipelining: Bool
        let reader: Task<Void, Never>
    }

    private struct EstablishedHandshake {
        let id: UUID
        let transport: any ACPTransport
        let challenge: String
        let supportsPipelining: Bool
        let frameReader: MuxFrameReader
    }

    public let hostKey: SSHHostKey
    private let factory: any SSHHostMuxTransportFactory
    private var connection: ActiveConnection?
    private var connectTask: Task<ActiveConnection, any Error>?
    private var muxUnsupported = false
    private var channels: [String: AsyncThrowingStream<Data, any Error>.Continuation] = [:]
    private var pendingOpens: [String: CheckedContinuation<Void, any Error>] = [:]
    private var pendingPings: [String: CheckedContinuation<Void, any Error>] = [:]
    private var nextSeq = 0
    private var consecutiveChannelErrors = 0

    public init(hostKey: SSHHostKey, factory: any SSHHostMuxTransportFactory) {
        self.hostKey = hostKey
        self.factory = factory
    }

    init(hostKey: SSHHostKey) {
        self.hostKey = hostKey
        self.factory = DefaultSSHHostMuxTransportFactory()
    }

    public var isConnected: Bool {
        connection != nil
    }

    public var isMuxUnsupported: Bool {
        muxUnsupported
    }

    public var supportsPipelining: Bool {
        connection?.supportsPipelining == true
    }

    public var openChannelCount: Int {
        channels.count
    }

    /// Pre-establishes the single shared host SSH + mux handshake without opening any profile channel yet.
    /// Returns `true` when the host is connected and ready for concurrent multiplexed channels.
    public func prepareConnection(using identity: SSHDeviceIdentity) async -> Bool {
        if muxUnsupported { return false }
        do {
            _ = try await ensureConnected(using: identity)
            return !muxUnsupported && connection != nil
        } catch {
            return false
        }
    }

    public func openChannel(profileID: String, workspace: String, identity: SSHDeviceIdentity) async throws -> any ACPTransport {
        if muxUnsupported {
            throw SSHHostMuxError.unsupported
        }
        let conn = try await ensureConnected(using: identity)
        nextSeq += 1
        let channelID = "\(profileID):\(nextSeq)"
        let payload = Data("riptide-mux-v1\n\(conn.challenge)\n\(channelID)\n\(workspace)".utf8)
        let signature = try identity.sign(payload).base64EncodedString()

        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        channels[channelID] = continuation

        let openFrame: [String: Any] = [
            "mux": "open",
            "ch": channelID,
            "workspace": workspace,
            "publicKey": identity.publicKey,
            "signature": signature,
        ]
        let encoded = try JSONSerialization.data(withJSONObject: openFrame)

        if conn.supportsPipelining {
            do {
                try await conn.transport.send(encoded)
            } catch {
                channels.removeValue(forKey: channelID)?.finish(throwing: error)
                await resetConnection(expectedID: conn.id, error: error)
                throw error
            }
            return BoundMultiplexedChannel(multiplexer: self, channelID: channelID, incoming: stream)
        }

        do {
            try await withCheckedThrowingContinuation { (openContinuation: CheckedContinuation<Void, any Error>) in
                pendingOpens[channelID] = openContinuation
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await conn.transport.send(encoded)
                    } catch {
                        await self.failPendingOpen(channelID, error: error)
                    }
                }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    await self?.failPendingOpen(channelID, error: SSHHostMuxError.timeout)
                }
            }
        } catch {
            channels.removeValue(forKey: channelID)?.finish(throwing: error)
            throw error
        }

        return BoundMultiplexedChannel(multiplexer: self, channelID: channelID, incoming: stream)
    }

    public func makeChannelTransport(profileID: String, workspace: String, identity: SSHDeviceIdentity) -> any ACPTransport {
        let key = hostKey
        let factory = self.factory
        return SSHMultiplexedChannelTransport(
            multiplexer: self,
            profileID: profileID,
            workspace: workspace,
            identity: identity,
            fallback: { factory.makeDirectTransport(for: key, identity: identity) }
        )
    }

    public func probeLiveness(timeout: Duration = .seconds(2)) async -> Bool {
        guard let conn = connection else { return false }
        nextSeq += 1
        let pingID = "p\(nextSeq)"
        let encoded: Data
        do {
            encoded = try JSONSerialization.data(withJSONObject: ["mux": "ping", "id": pingID])
        } catch {
            return false
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                pendingPings[pingID] = continuation
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await conn.transport.send(encoded)
                    } catch {
                        await self.failPendingPing(pingID, error: error)
                    }
                }
                Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    await self?.failPendingPing(pingID, error: SSHHostMuxError.timeout)
                }
            }
            return connection?.id == conn.id
        } catch {
            if connection?.id == conn.id {
                await resetConnection(expectedID: conn.id, error: SSHHostMuxError.disconnected)
            }
            return false
        }
    }

    public func disconnect() async {
        connectTask?.cancel()
        connectTask = nil
        if let conn = connection {
            await resetConnection(expectedID: conn.id, error: SSHHostMuxError.disconnected)
        }
    }

    fileprivate func send(channelID: String, message: Data) async throws {
        guard let conn = connection, channels[channelID] != nil else {
            throw SSHHostMuxError.disconnected
        }
        guard !message.contains(10) else {
            throw SSHHostMuxError.malformedFrame
        }
        let quotedChannel = try JSONSerialization.data(withJSONObject: [channelID])
        // quotedChannel is `["<escaped>"]`; slice off the surrounding `[` and `]`.
        let channelLiteral = quotedChannel.dropFirst().dropLast()
        var envelope = Data()
        envelope.reserveCapacity(message.count + channelLiteral.count + 24)
        envelope.append(contentsOf: "{\"mux\":\"data\",\"ch\":".utf8)
        envelope.append(channelLiteral)
        envelope.append(contentsOf: ",\"msg\":".utf8)
        envelope.append(message)
        envelope.append(UInt8(ascii: "}"))
        do {
            try await conn.transport.send(envelope)
        } catch {
            await resetConnection(expectedID: conn.id, error: error)
            throw error
        }
    }

    fileprivate func closeChannel(_ channelID: String) async {
        channels.removeValue(forKey: channelID)?.finish()
        if let pending = pendingOpens.removeValue(forKey: channelID) {
            pending.resume(throwing: SSHHostMuxError.disconnected)
        }
        guard let conn = connection else { return }
        if let encoded = try? JSONSerialization.data(withJSONObject: ["mux": "close", "ch": channelID]) {
            try? await conn.transport.send(encoded)
        }
    }

    private func installConnection(from handshake: EstablishedHandshake) -> ActiveConnection {
        if let connection {
            let extra = handshake.transport
            Task { await extra.close() }
            return connection
        }
        let connID = handshake.id
        let frameReader = handshake.frameReader
        let reader = Task { [weak self] in
            do {
                while let frame = try await frameReader.next() {
                    await self?.handleInbound(frame, connectionID: connID)
                }
                await self?.resetConnection(expectedID: connID, error: SSHHostMuxError.disconnected)
            } catch {
                await self?.resetConnection(expectedID: connID, error: error)
            }
        }
        let established = ActiveConnection(
            id: connID,
            transport: handshake.transport,
            challenge: handshake.challenge,
            supportsPipelining: handshake.supportsPipelining,
            reader: reader
        )
        connection = established
        consecutiveChannelErrors = 0
        return established
    }

    private func ensureConnected(using identity: SSHDeviceIdentity) async throws -> ActiveConnection {
        if let connection {
            return connection
        }
        if let connectTask {
            return try await connectTask.value
        }
        let factory = self.factory
        let hostKey = self.hostKey
        let task = Task<ActiveConnection, any Error> { [weak self] in
            let transport = factory.makeMuxTransport(for: hostKey, identity: identity)
            let frameReader = MuxFrameReader(transport.incoming)
            let helloData: Data
            do {
                guard let firstFrame = try await Self.nextFrameWithTimeout(timeout: .seconds(8), reader: frameReader) else {
                    await transport.close()
                    throw SSHHostMuxError.unsupported
                }
                helloData = firstFrame
            } catch SSHACPError.channelRejected {
                await transport.close()
                throw SSHHostMuxError.unsupported
            } catch {
                await transport.close()
                throw error
            }

            guard let hello = (try? JSONSerialization.jsonObject(with: helloData)) as? [String: Any],
                  hello["mux"] as? String == "hello",
                  let version = hello["version"] as? Int, version == 1,
                  let challenge = hello["challenge"] as? String, !challenge.isEmpty else {
                await transport.close()
                throw SSHHostMuxError.unsupported
            }
            let supportsPipelining = hello["pipelining"] as? Bool ?? false
            let handshake = EstablishedHandshake(
                id: UUID(),
                transport: transport,
                challenge: challenge,
                supportsPipelining: supportsPipelining,
                frameReader: frameReader
            )
            guard let self else {
                await transport.close()
                throw SSHHostMuxError.disconnected
            }
            return await self.installConnection(from: handshake)
        }
        connectTask = task
        do {
            let established = try await task.value
            connectTask = nil
            return established
        } catch {
            connectTask = nil
            if case SSHHostMuxError.unsupported = error {
                muxUnsupported = true
            }
            throw error
        }
    }

    private static func nextFrameWithTimeout(
        timeout: Duration,
        reader: MuxFrameReader
    ) async throws -> Data? {
        try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask {
                try await reader.next()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SSHHostMuxError.timeout
            }
            guard let result = try await group.next() else {
                throw SSHHostMuxError.disconnected
            }
            group.cancelAll()
            return result
        }
    }

    private func handleInbound(_ frame: Data, connectionID: UUID) {
        guard connection?.id == connectionID else { return }
        guard let envelope = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any],
              let op = envelope["mux"] as? String else {
            return
        }
        switch op {
        case "data":
            guard let ch = envelope["ch"] as? String,
                  let msg = envelope["msg"],
                  let continuation = channels[ch],
                  let payload = try? JSONSerialization.data(withJSONObject: msg) else { return }
            consecutiveChannelErrors = 0
            continuation.yield(payload)
        case "opened":
            consecutiveChannelErrors = 0
            if let ch = envelope["ch"] as? String {
                pendingOpens.removeValue(forKey: ch)?.resume()
            }
        case "error":
            if let ch = envelope["ch"] as? String {
                let message = envelope["message"] as? String ?? "Multiplexed channel refused."
                let error = SSHHostMuxError.unauthorized(message)
                pendingOpens.removeValue(forKey: ch)?.resume(throwing: error)
                channels.removeValue(forKey: ch)?.finish(throwing: error)
                consecutiveChannelErrors += 1
                // If the shared mux repeatedly rejects channel opens, recycle the underlying
                // SSH connection so automatic reconnect starts from a clean handshake.
                if consecutiveChannelErrors >= 2 {
                    Task { [weak self] in
                        await self?.resetConnection(expectedID: connectionID, error: error)
                    }
                }
            }
        case "closed":
            if let ch = envelope["ch"] as? String {
                pendingOpens.removeValue(forKey: ch)?.resume(throwing: SSHHostMuxError.disconnected)
                channels.removeValue(forKey: ch)?.finish()
            }
        case "pong":
            if let id = envelope["id"] as? String {
                pendingPings.removeValue(forKey: id)?.resume()
            }
        default:
            break
        }
    }

    private func failPendingOpen(_ channelID: String, error: any Error) {
        pendingOpens.removeValue(forKey: channelID)?.resume(throwing: error)
    }

    private func failPendingPing(_ pingID: String, error: any Error) {
        pendingPings.removeValue(forKey: pingID)?.resume(throwing: error)
    }

    private func resetConnection(expectedID: UUID, error: any Error) async {
        guard let conn = connection, conn.id == expectedID else { return }
        connection = nil
        consecutiveChannelErrors = 0
        conn.reader.cancel()
        let activeChannels = channels
        channels.removeAll()
        for continuation in activeChannels.values {
            continuation.finish(throwing: error)
        }
        let opens = pendingOpens
        pendingOpens.removeAll()
        for continuation in opens.values {
            continuation.resume(throwing: error)
        }
        let pings = pendingPings
        pendingPings.removeAll()
        for continuation in pings.values {
            continuation.resume(throwing: error)
        }
        await conn.transport.close()
    }
}

private actor MuxFrameReader {
    private var iterator: AsyncThrowingStream<Data, any Error>.AsyncIterator

    init(_ stream: AsyncThrowingStream<Data, any Error>) {
        self.iterator = stream.makeAsyncIterator()
    }

    func next() async throws -> Data? {
        var iterator = self.iterator
        let frame = try await iterator.next(isolation: self)
        self.iterator = iterator
        return frame
    }
}

private final class BoundMultiplexedChannel: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let multiplexer: SSHHostMultiplexer
    private let channelID: String

    init(multiplexer: SSHHostMultiplexer, channelID: String, incoming: AsyncThrowingStream<Data, any Error>) {
        self.multiplexer = multiplexer
        self.channelID = channelID
        self.incoming = incoming
    }

    func send(_ message: Data) async throws {
        try await multiplexer.send(channelID: channelID, message: message)
    }

    func close() async {
        await multiplexer.closeChannel(channelID)
    }

    var supportsInitializationPipelining: Bool {
        get async {
            await multiplexer.supportsPipelining
        }
    }
}

/// Transparent `ACPTransport` wrapper that attaches to `SSHHostMultiplexer` and
/// automatically falls back to a direct `riptide-acp` SSH transport if the host
/// does not support `riptide-acp-mux`.
final class SSHMultiplexedChannelTransport: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let resolveTask: Task<any ACPTransport, any Error>

    init(
        pool: SSHHostPool,
        hostKey: SSHHostKey,
        profileID: String,
        workspace: String,
        identity: SSHDeviceIdentity,
        fallback: @escaping @Sendable () -> any ACPTransport
    ) {
        let resolve = Task<any ACPTransport, any Error> {
            let mux = await pool.multiplexer(for: hostKey)
            do {
                return try await mux.openChannel(profileID: profileID, workspace: workspace, identity: identity)
            } catch SSHHostMuxError.unsupported {
                return fallback()
            }
        }
        self.resolveTask = resolve
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = stream
        Task {
            do {
                let inner = try await resolve.value
                for try await frame in inner.incoming {
                    continuation.yield(frame)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    init(
        multiplexer: SSHHostMultiplexer,
        profileID: String,
        workspace: String,
        identity: SSHDeviceIdentity,
        fallback: @escaping @Sendable () -> any ACPTransport
    ) {
        let resolve = Task<any ACPTransport, any Error> {
            do {
                return try await multiplexer.openChannel(profileID: profileID, workspace: workspace, identity: identity)
            } catch SSHHostMuxError.unsupported {
                return fallback()
            }
        }
        self.resolveTask = resolve
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = stream
        Task {
            do {
                let inner = try await resolve.value
                for try await frame in inner.incoming {
                    continuation.yield(frame)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    deinit {
        let task = resolveTask
        task.cancel()
        Task {
            if let inner = try? await task.value {
                await inner.close()
            }
        }
    }

    func send(_ message: Data) async throws {
        let inner = try await resolveTask.value
        try await inner.send(message)
    }

    func close() async {
        resolveTask.cancel()
        if let inner = try? await resolveTask.value {
            await inner.close()
        }
    }

    var supportsInitializationPipelining: Bool {
        get async {
            guard let inner = try? await resolveTask.value else { return false }
            return await inner.supportsInitializationPipelining
        }
    }
}

/// Process-wide registry sharing one `SSHHostMultiplexer` per unique SSH host.
public actor SSHHostPool {
    public static let shared = SSHHostPool()

    private let factory: any SSHHostMuxTransportFactory
    private var multiplexers: [SSHHostKey: SSHHostMultiplexer] = [:]

    public init(factory: (any SSHHostMuxTransportFactory)? = nil) {
        self.factory = factory ?? DefaultSSHHostMuxTransportFactory()
    }

    public func multiplexer(for key: SSHHostKey) -> SSHHostMultiplexer {
        if let existing = multiplexers[key] {
            return existing
        }
        let created = SSHHostMultiplexer(hostKey: key, factory: factory)
        multiplexers[key] = created
        return created
    }

    public nonisolated func channelTransport(
        hostKey: SSHHostKey,
        profileID: String,
        workspace: String,
        identity: SSHDeviceIdentity
    ) -> any ACPTransport {
        let factory = self.factory
        return SSHMultiplexedChannelTransport(
            pool: self,
            hostKey: hostKey,
            profileID: profileID,
            workspace: workspace,
            identity: identity,
            fallback: { factory.makeDirectTransport(for: hostKey, identity: identity) }
        )
    }

    public func prepareHost(for key: SSHHostKey, identity: SSHDeviceIdentity) async -> Bool {
        let mux = multiplexer(for: key)
        return await mux.prepareConnection(using: identity)
    }

    public func probeHostLiveness(for key: SSHHostKey, timeout: Duration = .seconds(2)) async -> Bool {
        guard let mux = multiplexers[key] else { return false }
        return await mux.probeLiveness(timeout: timeout)
    }

    public func isMuxSupported(for key: SSHHostKey) async -> Bool {
        guard let mux = multiplexers[key] else { return true }
        return await !mux.isMuxUnsupported
    }

    public func disconnect(host key: SSHHostKey) async {
        if let mux = multiplexers[key] {
            await mux.disconnect()
        }
    }

    public func disconnectAll() async {
        for mux in multiplexers.values {
            await mux.disconnect()
        }
    }
}
