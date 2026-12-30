import Foundation

public enum MuxService: String, CaseIterable, Hashable, Sendable {
    case acp = "acp"
    case attention = "attention"
    case notificationReply = "notification-reply"
    case terminal = "terminal"
    case screen = "screen"
    case dictation = "dictation"
    case antigravityDictation = "antigravity-dictation"
    case hermesTalk = "hermes-talk"
    case antigravityTalk = "antigravity-talk"
    case hermesGroups = "hermes-groups"
    case privateFile = "private-file"
    case pairHermes = "pair-hermes"
}

public struct SSHHostKey: Hashable, Sendable {
    public static let wssUsernameSentinel = "__wss__"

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

    /// Creates a pure WSS-native host key with no SSH endpoint or fallback.
    public init(wsMuxURL: URL) {
        self.host = wsMuxURL.host ?? ""
        self.port = wsMuxURL.port ?? 443
        self.username = Self.wssUsernameSentinel
        self.fingerprint = wsMuxURL.absoluteString
    }

    public var directWSMuxURL: URL? {
        guard username == Self.wssUsernameSentinel else { return nil }
        return SSHHostMultiplexer.validateWSMuxURL(fingerprint)
    }

    public var isWSSOnly: Bool {
        directWSMuxURL != nil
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

public enum HostWakeupResult: Equatable, Sendable {
    case alive
    case replaced
    case failed
}

public protocol SSHHostWSMuxStore: Sendable {
    func url(for hostKey: SSHHostKey) -> URL?
    func setURL(_ url: URL?, for hostKey: SSHHostKey)
}

public final class UserDefaultsSSHHostWSMuxStore: SSHHostWSMuxStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix: String

    public init(defaults: UserDefaults = .standard, prefix: String = "app.riptide.wsMuxURL.v1.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    private func storageKey(for hostKey: SSHHostKey) -> String {
        "\(prefix)\(hostKey.host):\(hostKey.port):\(hostKey.username):\(hostKey.fingerprint)"
    }

    public func url(for hostKey: SSHHostKey) -> URL? {
        guard let raw = defaults.string(forKey: storageKey(for: hostKey)) else { return nil }
        return SSHHostMultiplexer.validateWSMuxURL(raw)
    }

    public func setURL(_ url: URL?, for hostKey: SSHHostKey) {
        let key = storageKey(for: hostKey)
        if let url = SSHHostMultiplexer.validateWSMuxURL(url?.absoluteString) {
            defaults.set(url.absoluteString, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

public protocol SSHHostMuxTransportFactory: Sendable {
    func makeMuxTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport
    func makeDirectTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport
    func makeWebSocketMuxTransport(for url: URL) -> (any ACPTransport)?
}

public extension SSHHostMuxTransportFactory {
    func makeWebSocketMuxTransport(for url: URL) -> (any ACPTransport)? { nil }
}

private struct UnavailableMuxTransport: ACPTransport {
    let incoming = AsyncThrowingStream<Data, any Error> { $0.finish(throwing: SSHHostMuxError.disconnected) }
    func send(_ message: Data) async throws { throw SSHHostMuxError.disconnected }
}

struct DefaultSSHHostMuxTransportFactory: SSHHostMuxTransportFactory {
    static let maxMuxFrameBytes = 2 * 1024 * 1024 + 8192

    func makeWebSocketMuxTransport(for url: URL) -> (any ACPTransport)? {
        RemoteWebSocketTransport(
            url: url,
            bearer: nil,
            maximumMessageSize: Self.maxMuxFrameBytes,
            requestTimeout: 5,
            waitsForConnectivity: false
        )
    }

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

/// Maintains a single shared `riptide-acp-mux` connection (preferring persistent WSS when
/// advertised by a pinned SSH handshake, with automatic SSH fallback) and multiplexes
/// multiple Ed25519-authenticated virtual `ACPTransport` channels over it.
public actor SSHHostMultiplexer {
    private struct ActiveConnection {
        let id: UUID
        let transport: any ACPTransport
        let challenge: String
        let supportsPipelining: Bool
        let viaWebSocket: Bool
        let supportedServices: Set<String>
        let reader: Task<Void, Never>
        var watchdog: Task<Void, Never>?
    }

    private struct EstablishedHandshake {
        let id: UUID
        let transport: any ACPTransport
        let challenge: String
        let supportsPipelining: Bool
        let viaWebSocket: Bool
        let dialedWSMuxURL: URL?
        let advertisedWSMuxURL: URL?
        let supportedServices: Set<String>
        let frameReader: MuxFrameReader
    }

    public let hostKey: SSHHostKey
    private let factory: any SSHHostMuxTransportFactory
    private let wsMuxStore: (any SSHHostWSMuxStore)?
    private let silentSocketThreshold: Duration
    private let silentSocketPingTimeout: Duration
    private var connection: ActiveConnection?
    private var connectTask: Task<ActiveConnection, any Error>?
    private var muxUnsupported = false
    private var channels: [String: AsyncThrowingStream<Data, any Error>.Continuation] = [:]
    private var pendingOpens: [String: CheckedContinuation<Void, any Error>] = [:]
    private var pendingPings: [String: CheckedContinuation<Void, any Error>] = [:]
    private var nextSeq = 0
    private var consecutiveChannelErrors = 0
    private var inboundFrameCount: UInt64 = 0
    private var awaitingInboundSince: ContinuousClock.Instant?
    private var awaitingInboundBaseline: UInt64 = 0
    private var silentProbeInFlight = false

    public init(
        hostKey: SSHHostKey,
        factory: any SSHHostMuxTransportFactory,
        wsMuxStore: (any SSHHostWSMuxStore)? = nil,
        silentSocketThreshold: Duration = .milliseconds(1500),
        silentSocketPingTimeout: Duration = .milliseconds(1500)
    ) {
        self.hostKey = hostKey
        self.factory = factory
        self.wsMuxStore = wsMuxStore
        self.silentSocketThreshold = silentSocketThreshold
        self.silentSocketPingTimeout = silentSocketPingTimeout
    }

    init(hostKey: SSHHostKey, wsMuxStore: (any SSHHostWSMuxStore)? = UserDefaultsSSHHostWSMuxStore()) {
        self.hostKey = hostKey
        self.factory = DefaultSSHHostMuxTransportFactory()
        self.wsMuxStore = wsMuxStore
        self.silentSocketThreshold = .milliseconds(1500)
        self.silentSocketPingTimeout = .milliseconds(1500)
    }

    public static func validateWSMuxURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "wss",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil,
              let url = components.url else {
            return nil
        }
        return url
    }

    /// Returns `true` when both URLs are valid `wss://` endpoints sharing the exact same
    /// normalized host and effective TCP port (defaulting to 443).
    public static func isSameWSSOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = validateWSMuxURL(lhs.absoluteString),
              let right = validateWSMuxURL(rhs.absoluteString),
              let leftHost = left.host?.lowercased(),
              let rightHost = right.host?.lowercased() else {
            return false
        }
        return leftHost == rightHost && (left.port ?? 443) == (right.port ?? 443)
    }

    public var isConnected: Bool {
        connection != nil
    }

    public var isUsingWebSocket: Bool {
        connection?.viaWebSocket == true
    }

    public var cachedWSMuxURL: URL? {
        hostKey.directWSMuxURL ?? wsMuxStore?.url(for: hostKey)
    }

    public var supportedServices: Set<String> {
        connection?.supportedServices ?? []
    }

    public func supportsService(_ service: MuxService) -> Bool {
        if service == .acp { return connection != nil }
        return connection?.supportedServices.contains(service.rawValue) == true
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

    public func openChannel(
        profileID: String,
        workspace: String,
        identity: SSHDeviceIdentity,
        service: MuxService = .acp
    ) async throws -> any ACPTransport {
        if muxUnsupported {
            throw SSHHostMuxError.unsupported
        }
        let conn = try await ensureConnected(using: identity)
        nextSeq += 1
        let channelID = "\(profileID):\(nextSeq)"
        let payloadString: String
        if service == .acp {
            payloadString = "riptide-mux-v1\n\(conn.challenge)\n\(channelID)\n\(workspace)"
        } else {
            payloadString = "riptide-mux-v1\n\(conn.challenge)\n\(channelID)\n\(workspace)\n\(service.rawValue)"
        }
        let payload = Data(payloadString.utf8)
        let signature = try identity.sign(payload).base64EncodedString()

        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        channels[channelID] = continuation

        var openFrame: [String: Any] = [
            "mux": "open",
            "ch": channelID,
            "workspace": workspace,
            "publicKey": identity.publicKey,
            "signature": signature,
        ]
        if service != .acp {
            openFrame["service"] = service.rawValue
        }
        let encoded = try JSONSerialization.data(withJSONObject: openFrame)

        if conn.supportsPipelining {
            do {
                try await conn.transport.send(encoded)
            } catch {
                channels.removeValue(forKey: channelID)?.finish(throwing: error)
                await resetConnection(expectedID: conn.id, error: error)
                throw error
            }
            return BoundMultiplexedChannel(
                multiplexer: self,
                channelID: channelID,
                incoming: stream,
                supportsInitializationPipelining: conn.supportsPipelining
            )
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

        return BoundMultiplexedChannel(
            multiplexer: self,
            channelID: channelID,
            incoming: stream,
            supportsInitializationPipelining: conn.supportsPipelining
        )
    }

    public func makeChannelTransport(
        profileID: String,
        workspace: String,
        identity: SSHDeviceIdentity,
        service: MuxService = .acp
    ) -> any ACPTransport {
        let key = hostKey
        let factory = self.factory
        return SSHMultiplexedChannelTransport(
            multiplexer: self,
            profileID: profileID,
            workspace: workspace,
            identity: identity,
            service: service,
            fallback: {
                guard service == .acp, !key.isWSSOnly else { return UnavailableMuxTransport() }
                return factory.makeDirectTransport(for: key, identity: identity)
            }
        )
    }

    public func probeLiveness(timeout: Duration = .seconds(2)) async -> Bool {
        guard let conn = connection else { return false }
        let alive = await sendPing(on: conn, timeout: timeout)
        if !alive, connection?.id == conn.id {
            await resetConnection(expectedID: conn.id, error: SSHHostMuxError.disconnected)
        }
        return alive
    }

    /// T3 Code-style foreground wakeup probe with speculative parallel replacement.
    ///
    /// Pings the existing mux socket immediately; if no `pong` arrives within
    /// `replacementDelay` (typically 75–150 ms), dials a fresh replacement connection
    /// in parallel while continuing to listen for the old `pong`. Whichever finishes
    /// first wins: a live socket stays untouched with zero reconnect overhead, while
    /// a dead iOS socket swaps atomically to the already-connected replacement.
    public func probeOrReplace(
        using identity: SSHDeviceIdentity,
        replacementDelay: Duration = .milliseconds(150),
        probeTimeout: Duration = .milliseconds(1500)
    ) async -> HostWakeupResult {
        if muxUnsupported { return .failed }
        guard let existing = connection else {
            do {
                _ = try await ensureConnected(using: identity)
                return connection != nil ? .replaced : .failed
            } catch {
                return .failed
            }
        }
        let existingID = existing.id

        enum RaceEvent {
            case ping(Bool)
            case replacementDue
            case replacement(Result<EstablishedHandshake, any Error>)
        }

        var pingFinished = false
        var replacementStarted = false
        var replacementFinished = false
        var outcome: HostWakeupResult = .failed

        await withTaskGroup(of: RaceEvent.self) { group in
            group.addTask { [weak self] in
                guard let self else { return .ping(false) }
                return .ping(await self.sendPing(on: existing, timeout: probeTimeout))
            }

            func startReplacementIfNeeded() {
                guard !replacementStarted else { return }
                replacementStarted = true
                group.addTask { [weak self] in
                    guard let self else { return .replacement(.failure(SSHHostMuxError.disconnected)) }
                    do {
                        let handshake = try await self.dialHandshake(using: identity)
                        if Task.isCancelled {
                            await handshake.transport.close()
                            return .replacement(.failure(CancellationError()))
                        }
                        return .replacement(.success(handshake))
                    } catch {
                        return .replacement(.failure(error))
                    }
                }
            }

            if replacementDelay <= .zero {
                startReplacementIfNeeded()
            } else {
                group.addTask {
                    do {
                        try await Task.sleep(for: replacementDelay)
                        return .replacementDue
                    } catch {
                        return .replacementDue
                    }
                }
            }

            while let event = await group.next() {
                switch event {
                case .replacementDue:
                    if !pingFinished {
                        startReplacementIfNeeded()
                    }
                case .ping(let alive):
                    pingFinished = true
                    if alive, connection?.id == existingID {
                        outcome = .alive
                        group.cancelAll()
                        return
                    }
                    // Existing socket failed early — start replacement immediately without
                    // waiting for `replacementDelay`.
                    if !replacementStarted {
                        startReplacementIfNeeded()
                    } else if replacementFinished {
                        outcome = .failed
                        group.cancelAll()
                        return
                    }
                case .replacement(.success(let handshake)):
                    replacementFinished = true
                    if outcome == .alive {
                        await handshake.transport.close()
                        continue
                    }
                    await replaceConnection(replacing: existingID, with: handshake)
                    outcome = .replaced
                    group.cancelAll()
                    return
                case .replacement(.failure(let error)):
                    replacementFinished = true
                    if case SSHHostMuxError.unsupported = error {
                        muxUnsupported = true
                    }
                    if pingFinished {
                        outcome = .failed
                        group.cancelAll()
                        return
                    }
                }
            }
        }

        if outcome == .failed, connection?.id == existingID {
            await resetConnection(expectedID: existingID, error: SSHHostMuxError.disconnected)
        }
        return outcome
    }

    private func sendPing(on conn: ActiveConnection, timeout: Duration) async -> Bool {
        guard connection?.id == conn.id else { return false }
        nextSeq += 1
        let pingID = "p\(nextSeq)"
        let encoded: Data
        do {
            encoded = try JSONSerialization.data(withJSONObject: ["mux": "ping", "id": pingID])
        } catch {
            return false
        }

        do {
            try await withTaskCancellationHandler {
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
            } onCancel: {
                Task { [weak self] in
                    await self?.failPendingPing(pingID, error: CancellationError())
                }
            }
            return connection?.id == conn.id
        } catch {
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
            if awaitingInboundSince == nil {
                awaitingInboundSince = .now
                awaitingInboundBaseline = inboundFrameCount
                armSilentWatchdogIfNeeded(for: conn.id)
            }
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

    private func replaceConnection(replacing staleID: UUID, with handshake: EstablishedHandshake) async {
        if let existing = connection, existing.id == staleID {
            await resetConnection(expectedID: staleID, error: SSHHostMuxError.disconnected)
        }
        _ = installConnection(from: handshake)
    }

    private func installConnection(from handshake: EstablishedHandshake) -> ActiveConnection {
        if let connection {
            let extra = handshake.transport
            Task { await extra.close() }
            return connection
        }
        if !handshake.viaWebSocket {
            // Pin-verified SSH mux hello is authoritative for discovering or retiring the host's WSS mux URL.
            wsMuxStore?.setURL(handshake.advertisedWSMuxURL, for: hostKey)
        } else if let advertised = handshake.advertisedWSMuxURL,
                  let dialed = handshake.dialedWSMuxURL,
                  Self.isSameWSSOrigin(advertised, dialed) {
            // Unpinned CA-only WSS hello may only update a path on the exact same wss://host:port origin;
            // cross-origin redirects are rejected so an unpinned WSS server cannot hijack pinned SSH routing.
            wsMuxStore?.setURL(advertised, for: hostKey)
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
            viaWebSocket: handshake.viaWebSocket,
            supportedServices: handshake.supportedServices,
            reader: reader,
            watchdog: nil
        )
        connection = established
        consecutiveChannelErrors = 0
        inboundFrameCount = 0
        awaitingInboundSince = nil
        awaitingInboundBaseline = 0
        silentProbeInFlight = false
        return established
    }

    private func armSilentWatchdogIfNeeded(for connID: UUID) {
        guard var conn = connection, conn.id == connID, conn.watchdog == nil else { return }
        let threshold = silentSocketThreshold
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: threshold)
            } catch {
                return
            }
            guard let self else { return }
            await self.checkSilentSocket(connectionID: connID)
        }
        conn.watchdog = task
        connection = conn
    }

    private func disarmSilentWatchdog() {
        guard var conn = connection, let existing = conn.watchdog else { return }
        existing.cancel()
        conn.watchdog = nil
        connection = conn
    }

    private func checkSilentSocket(connectionID: UUID) async {
        guard var conn = connection, conn.id == connectionID else { return }
        conn.watchdog = nil
        connection = conn
        guard !silentProbeInFlight, !channels.isEmpty,
              let since = awaitingInboundSince,
              inboundFrameCount == awaitingInboundBaseline else {
            return
        }
        let elapsed = since.duration(to: .now)
        if elapsed < silentSocketThreshold {
            armSilentWatchdogIfNeeded(for: connectionID)
            return
        }
        silentProbeInFlight = true
        defer { silentProbeInFlight = false }
        let alive = await sendPing(on: conn, timeout: silentSocketPingTimeout)
        guard connection?.id == connectionID else { return }
        if alive {
            // Transport answered `pong` (e.g. agent is busy thinking); clear silence marker
            // until the next outbound request so we never spam pings.
            awaitingInboundSince = nil
        } else {
            await resetConnection(expectedID: connectionID, error: SSHHostMuxError.disconnected)
        }
    }

    private func dialHandshake(using identity: SSHDeviceIdentity) async throws -> EstablishedHandshake {
        let factory = self.factory
        let hostKey = self.hostKey

        // Pure WSS-native host key: dial WSS directly with zero SSH fallback or hedge.
        if let directWSURL = hostKey.directWSMuxURL {
            guard let wsTransport = factory.makeWebSocketMuxTransport(for: directWSURL) else {
                throw SSHHostMuxError.disconnected
            }
            return try await performHelloHandshake(
                transport: wsTransport,
                timeout: .seconds(5),
                viaWebSocket: true,
                dialedWSMuxURL: directWSURL
            )
        }

        // Legacy SSH-addressed host key with a previously discovered WSS mux URL:
        // dial WSS first (~60–120 ms vs ~1.3 s SSH), hedging with SSH after 1.0 s.
        if let wsURL = wsMuxStore?.url(for: hostKey),
           let wsTransport = factory.makeWebSocketMuxTransport(for: wsURL) {
            let sshDelay: Duration = .milliseconds(1000)
            enum DialAttempt {
                case ws(Result<EstablishedHandshake, any Error>)
                case ssh(Result<EstablishedHandshake, any Error>)
            }
            return try await withThrowingTaskGroup(of: DialAttempt.self) { group in
                group.addTask { [self] in
                    do {
                        let hs = try await self.performHelloHandshake(
                            transport: wsTransport,
                            timeout: .milliseconds(3500),
                            viaWebSocket: true,
                            dialedWSMuxURL: wsURL
                        )
                        return .ws(.success(hs))
                    } catch {
                        await wsTransport.close()
                        return .ws(.failure(error))
                    }
                }
                group.addTask { [self] in
                    do {
                        try await Task.sleep(for: sshDelay)
                    } catch {
                        return .ssh(.failure(error))
                    }
                    let sshTransport = factory.makeMuxTransport(for: hostKey, identity: identity)
                    do {
                        let hs = try await self.performHelloHandshake(
                            transport: sshTransport,
                            timeout: .seconds(8),
                            viaWebSocket: false,
                            dialedWSMuxURL: nil
                        )
                        return .ssh(.success(hs))
                    } catch {
                        await sshTransport.close()
                        return .ssh(.failure(error))
                    }
                }

                var wsFailed = false
                var sshStarted = false
                var lastError: (any Error)?
                while let outcome = try await group.next() {
                    switch outcome {
                    case .ws(.success(let hs)):
                        group.cancelAll()
                        return hs
                    case .ssh(.success(let hs)):
                        group.cancelAll()
                        return hs
                    case .ws(.failure(let error)):
                        wsFailed = true
                        lastError = error
                        // WSS failed before the 1 s hedge fired — launch SSH immediately instead of waiting.
                        if !sshStarted {
                            sshStarted = true
                            group.cancelAll()
                            let sshTransport = factory.makeMuxTransport(for: hostKey, identity: identity)
                            return try await performHelloHandshake(
                                transport: sshTransport,
                                timeout: .seconds(8),
                                viaWebSocket: false,
                                dialedWSMuxURL: nil
                            )
                        }
                    case .ssh(.failure(let error)):
                        sshStarted = true
                        lastError = error
                        if wsFailed {
                            group.cancelAll()
                            throw error
                        }
                    }
                }
                throw lastError ?? SSHHostMuxError.disconnected
            }
        }

        let sshTransport = factory.makeMuxTransport(for: hostKey, identity: identity)
        return try await performHelloHandshake(
            transport: sshTransport,
            timeout: .seconds(8),
            viaWebSocket: false,
            dialedWSMuxURL: nil
        )
    }

    private func performHelloHandshake(
        transport: any ACPTransport,
        timeout: Duration,
        viaWebSocket: Bool,
        dialedWSMuxURL: URL?
    ) async throws -> EstablishedHandshake {
        let frameReader = MuxFrameReader(transport.incoming)
        let helloData: Data
        do {
            guard let firstFrame = try await Self.nextFrameWithTimeout(timeout: timeout, reader: frameReader) else {
                await transport.close()
                throw viaWebSocket ? SSHHostMuxError.disconnected : SSHHostMuxError.unsupported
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
            throw viaWebSocket ? SSHHostMuxError.disconnected : SSHHostMuxError.unsupported
        }
        let supportsPipelining = hello["pipelining"] as? Bool ?? false
        let advertisedWSMuxURL = Self.validateWSMuxURL(hello["wsMuxUrl"] as? String)
        let servicesList = (hello["services"] as? [String]) ?? ["acp"]
        return EstablishedHandshake(
            id: UUID(),
            transport: transport,
            challenge: challenge,
            supportsPipelining: supportsPipelining,
            viaWebSocket: viaWebSocket,
            dialedWSMuxURL: dialedWSMuxURL,
            advertisedWSMuxURL: advertisedWSMuxURL,
            supportedServices: Set(servicesList),
            frameReader: frameReader
        )
    }

    private func ensureConnected(using identity: SSHDeviceIdentity) async throws -> ActiveConnection {
        if let connection {
            return connection
        }
        if let connectTask {
            return try await connectTask.value
        }
        let task = Task<ActiveConnection, any Error> { [weak self] in
            guard let self else { throw SSHHostMuxError.disconnected }
            let handshake = try await self.dialHandshake(using: identity)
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
        // Fast path for hot-path `{"mux":"data","ch":...,"msg":...}` frames:
        // extract raw UTF-8 `"msg"` bytes directly without ObjC JSONSerialization decode + re-encode.
        if let fast = Self.extractMuxDataFrame(frame) {
            guard let continuation = channels[fast.channel] else { return }
            inboundFrameCount &+= 1
            awaitingInboundSince = nil
            disarmSilentWatchdog()
            consecutiveChannelErrors = 0
            continuation.yield(fast.payload)
            return
        }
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
            inboundFrameCount &+= 1
            awaitingInboundSince = nil
            disarmSilentWatchdog()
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
            inboundFrameCount &+= 1
            awaitingInboundSince = nil
            disarmSilentWatchdog()
            if let id = envelope["id"] as? String {
                pendingPings.removeValue(forKey: id)?.resume()
            }
        default:
            break
        }
    }

    /// Fast zero-reencode extractor for `{"mux":"data","ch":"...","msg":{...}}` envelopes.
    /// Slices the raw UTF-8 JSON bytes of `"msg"` directly without `JSONSerialization` decode + re-encode.
    static func extractMuxDataFrame(_ frame: Data) -> (channel: String, payload: Data)? {
        frame.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let count = bytes.count
            var i = 0

            @inline(__always)
            func skipWhitespace() {
                while i < count {
                    let b = bytes[i]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                        i += 1
                    } else {
                        break
                    }
                }
            }

            func readSimpleString() -> (start: Int, end: Int)? {
                guard i < count, bytes[i] == 0x22 /* " */ else { return nil }
                i += 1
                let start = i
                while i < count {
                    let b = bytes[i]
                    if b == 0x5C /* \ */ { return nil } // Fall back to JSONSerialization for escaped keys/values.
                    if b == 0x22 /* " */ {
                        let end = i
                        i += 1
                        return (start, end)
                    }
                    i += 1
                }
                return nil
            }

            func skipValue() -> (start: Int, end: Int)? {
                skipWhitespace()
                guard i < count else { return nil }
                let start = i
                let first = bytes[i]
                if first == 0x7B /* { */ || first == 0x5B /* [ */ {
                    var depth = 0
                    var inString = false
                    while i < count {
                        let b = bytes[i]
                        if inString {
                            if b == 0x5C /* \ */ {
                                i += 2
                                continue
                            }
                            if b == 0x22 /* " */ {
                                inString = false
                            }
                        } else {
                            if b == 0x22 /* " */ {
                                inString = true
                            } else if b == 0x7B || b == 0x5B {
                                depth += 1
                            } else if b == 0x7D || b == 0x5D {
                                depth -= 1
                                if depth == 0 {
                                    i += 1
                                    return (start, i)
                                }
                            }
                        }
                        i += 1
                    }
                    return nil
                } else if first == 0x22 /* " */ {
                    i += 1
                    while i < count {
                        let b = bytes[i]
                        if b == 0x5C {
                            i += 2
                            continue
                        }
                        if b == 0x22 {
                            i += 1
                            return (start, i)
                        }
                        i += 1
                    }
                    return nil
                } else {
                    while i < count {
                        let b = bytes[i]
                        if b == 0x2C /* , */ || b == 0x7D /* } */ || b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                            break
                        }
                        i += 1
                    }
                    return i > start ? (start, i) : nil
                }
            }

            skipWhitespace()
            guard i < count, bytes[i] == 0x7B /* { */ else { return nil }
            i += 1

            var isDataOp = false
            var channelRange: (Int, Int)?
            var msgRange: (Int, Int)?

            while true {
                skipWhitespace()
                if i < count, bytes[i] == 0x7D /* } */ {
                    i += 1
                    break
                }
                guard let key = readSimpleString() else { return nil }
                skipWhitespace()
                guard i < count, bytes[i] == 0x3A /* : */ else { return nil }
                i += 1
                skipWhitespace()

                let keyLen = key.end - key.start
                if keyLen == 3 && bytes[key.start] == 0x6D /* m */ && bytes[key.start + 1] == 0x75 /* u */ && bytes[key.start + 2] == 0x78 /* x */ {
                    guard let val = readSimpleString() else { return nil }
                    if val.end - val.start == 4
                        && bytes[val.start] == 0x64 /* d */
                        && bytes[val.start + 1] == 0x61 /* a */
                        && bytes[val.start + 2] == 0x74 /* t */
                        && bytes[val.start + 3] == 0x61 /* a */ {
                        isDataOp = true
                    } else {
                        return nil
                    }
                } else if keyLen == 2 && bytes[key.start] == 0x63 /* c */ && bytes[key.start + 1] == 0x68 /* h */ {
                    guard let val = readSimpleString() else { return nil }
                    channelRange = val
                } else if keyLen == 3 && bytes[key.start] == 0x6D /* m */ && bytes[key.start + 1] == 0x73 /* s */ && bytes[key.start + 2] == 0x67 /* g */ {
                    guard let val = skipValue() else { return nil }
                    // Only take the fast path for JSON object/array payloads (matching JSONSerialization.data).
                    let firstByte = bytes[val.start]
                    guard firstByte == 0x7B || firstByte == 0x5B else { return nil }
                    msgRange = val
                } else {
                    guard skipValue() != nil else { return nil }
                }

                skipWhitespace()
                if i < count, bytes[i] == 0x2C /* , */ {
                    i += 1
                    continue
                }
                if i < count, bytes[i] == 0x7D /* } */ {
                    i += 1
                    break
                }
                return nil
            }

            guard isDataOp, let channelRange, let msgRange else { return nil }
            let channel = String(decoding: bytes[channelRange.0..<channelRange.1], as: UTF8.self)
            let payload = frame.subdata(in: msgRange.0..<msgRange.1)
            return (channel, payload)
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
        awaitingInboundSince = nil
        silentProbeInFlight = false
        conn.watchdog?.cancel()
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
    private let pipelinesInit: Bool

    init(
        multiplexer: SSHHostMultiplexer,
        channelID: String,
        incoming: AsyncThrowingStream<Data, any Error>,
        supportsInitializationPipelining: Bool
    ) {
        self.multiplexer = multiplexer
        self.channelID = channelID
        self.incoming = incoming
        self.pipelinesInit = supportsInitializationPipelining
    }

    func send(_ message: Data) async throws {
        try await multiplexer.send(channelID: channelID, message: message)
    }

    func close() async {
        await multiplexer.closeChannel(channelID)
    }

    var supportsInitializationPipelining: Bool {
        get async {
            pipelinesInit
        }
    }
}

/// Transparent `ACPTransport` wrapper that attaches to `SSHHostMultiplexer` and
/// automatically falls back to a direct `riptide-acp` SSH transport if the host
/// does not support `riptide-acp-mux`.
final class SSHMultiplexedChannelTransport: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let resolveTask: Task<any ACPTransport, any Error>
    private let forwardTask: Task<Void, Never>

    init(
        pool: SSHHostPool,
        hostKey: SSHHostKey,
        profileID: String,
        workspace: String,
        identity: SSHDeviceIdentity,
        service: MuxService = .acp,
        fallback: @escaping @Sendable () -> any ACPTransport
    ) {
        let resolve = Task<any ACPTransport, any Error> {
            let mux = await pool.multiplexer(for: hostKey)
            do {
                return try await mux.openChannel(profileID: profileID, workspace: workspace, identity: identity, service: service)
            } catch SSHHostMuxError.unsupported where service == .acp && !hostKey.isWSSOnly {
                return fallback()
            }
        }
        self.resolveTask = resolve
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = stream
        self.forwardTask = Task {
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
        service: MuxService = .acp,
        fallback: @escaping @Sendable () -> any ACPTransport
    ) {
        let resolve = Task<any ACPTransport, any Error> {
            do {
                return try await multiplexer.openChannel(profileID: profileID, workspace: workspace, identity: identity, service: service)
            } catch SSHHostMuxError.unsupported where service == .acp {
                return fallback()
            }
        }
        self.resolveTask = resolve
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = stream
        self.forwardTask = Task {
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
        forwardTask.cancel()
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
        forwardTask.cancel()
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
    private let wsMuxStore: (any SSHHostWSMuxStore)?
    private var multiplexers: [SSHHostKey: SSHHostMultiplexer] = [:]

    public init(
        factory: (any SSHHostMuxTransportFactory)? = nil,
        wsMuxStore: (any SSHHostWSMuxStore)? = nil
    ) {
        self.factory = factory ?? DefaultSSHHostMuxTransportFactory()
        self.wsMuxStore = wsMuxStore ?? (factory == nil ? UserDefaultsSSHHostWSMuxStore() : nil)
    }

    public func multiplexer(for key: SSHHostKey) -> SSHHostMultiplexer {
        if let existing = multiplexers[key] {
            return existing
        }
        let created = SSHHostMultiplexer(hostKey: key, factory: factory, wsMuxStore: wsMuxStore)
        multiplexers[key] = created
        return created
    }

    public nonisolated func channelTransport(
        hostKey: SSHHostKey,
        profileID: String,
        workspace: String,
        identity: SSHDeviceIdentity,
        service: MuxService = .acp
    ) -> any ACPTransport {
        let factory = self.factory
        return SSHMultiplexedChannelTransport(
            pool: self,
            hostKey: hostKey,
            profileID: profileID,
            workspace: workspace,
            identity: identity,
            service: service,
            fallback: {
                guard service == .acp, !hostKey.isWSSOnly else { return UnavailableMuxTransport() }
                return factory.makeDirectTransport(for: hostKey, identity: identity)
            }
        )
    }

    public func isHostConnected(for key: SSHHostKey) async -> Bool {
        guard let mux = multiplexers[key] else { return false }
        return await mux.isConnected
    }

    public func wsMuxURL(for key: SSHHostKey) async -> URL? {
        if let direct = key.directWSMuxURL { return direct }
        if let mux = multiplexers[key] {
            return await mux.cachedWSMuxURL
        }
        return wsMuxStore?.url(for: key)
    }

    public func seedWSMuxURL(_ url: URL, for key: SSHHostKey) {
        wsMuxStore?.setURL(url, for: key)
    }

    public func prepareHost(for key: SSHHostKey, identity: SSHDeviceIdentity) async -> Bool {
        let mux = multiplexer(for: key)
        return await mux.prepareConnection(using: identity)
    }

    public func probeHostLiveness(for key: SSHHostKey, timeout: Duration = .seconds(2)) async -> Bool {
        guard let mux = multiplexers[key] else { return false }
        return await mux.probeLiveness(timeout: timeout)
    }

    public func probeOrReplaceHost(
        for key: SSHHostKey,
        using identity: SSHDeviceIdentity,
        replacementDelay: Duration = .milliseconds(150),
        probeTimeout: Duration = .milliseconds(1500)
    ) async -> HostWakeupResult {
        let mux = multiplexer(for: key)
        return await mux.probeOrReplace(
            using: identity,
            replacementDelay: replacementDelay,
            probeTimeout: probeTimeout
        )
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
