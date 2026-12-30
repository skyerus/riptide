import CryptoKit
import Foundation
import Testing
@testable import RiptideCore

private actor FakeMuxServerState {
    var muxConnectCount = 0
    var wsConnectCount = 0
    var directConnectCount = 0
    var supportsMux: Bool
    var advertisesPipelining: Bool
    var advertisedWSMuxURL: String?
    var failWebSocket = false
    var rejectPing = false
    var suppressDataReply = false
    var pingDelay: Duration = .zero
    var wsHelloDelay: Duration = .zero
    var openedChannels: [String: (workspace: String, publicKey: String)] = [:]
    var closedChannels: [String] = []
    var receivedPings: [String] = []
    var receivedMethods: [String] = []

    init(
        supportsMux: Bool = true,
        advertisesPipelining: Bool = false,
        advertisedWSMuxURL: String? = nil
    ) {
        self.supportsMux = supportsMux
        self.advertisesPipelining = advertisesPipelining
        self.advertisedWSMuxURL = advertisedWSMuxURL
    }

    func recordMethod(_ method: String) {
        receivedMethods.append(method)
    }

    func incrementMux() -> Int {
        muxConnectCount += 1
        return muxConnectCount
    }

    func incrementWS() -> Int {
        wsConnectCount += 1
        return wsConnectCount
    }

    func incrementDirect() -> Int {
        directConnectCount += 1
        return directConnectCount
    }

    func recordOpen(ch: String, workspace: String, publicKey: String) {
        openedChannels[ch] = (workspace, publicKey)
    }

    func recordClose(ch: String) {
        closedChannels.append(ch)
        openedChannels.removeValue(forKey: ch)
    }

    func recordPing(id: String) {
        receivedPings.append(id)
    }

    func setRejectPing(_ value: Bool) {
        rejectPing = value
    }

    func setFailWebSocket(_ value: Bool) {
        failWebSocket = value
    }

    func setAdvertisedWSMuxURL(_ value: String?) {
        advertisedWSMuxURL = value
    }

    func setSuppressDataReply(_ value: Bool) {
        suppressDataReply = value
    }

    func setPingDelay(_ value: Duration) {
        pingDelay = value
    }

    func setWSHelloDelay(_ value: Duration) {
        wsHelloDelay = value
    }
}

private final class InMemoryWSMuxStore: SSHHostWSMuxStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SSHHostKey: URL] = [:]

    func url(for hostKey: SSHHostKey) -> URL? {
        lock.withLock { storage[hostKey] }
    }

    func setURL(_ url: URL?, for hostKey: SSHHostKey) {
        lock.withLock { storage[hostKey] = url }
    }
}

private final class FakeMuxServerTransport: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let emit: AsyncThrowingStream<Data, any Error>.Continuation
    private let state: FakeMuxServerState
    private let challenge: String
    private let authorizedKeys: [String: String] // publicKey -> workspace
    private let isWebSocket: Bool

    init(
        state: FakeMuxServerState,
        challenge: String,
        authorizedKeys: [String: String],
        isWebSocket: Bool = false
    ) {
        self.state = state
        self.challenge = challenge
        self.authorizedKeys = authorizedKeys
        self.isWebSocket = isWebSocket
        let (stream, cont) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = stream
        self.emit = cont
        Task {
            if isWebSocket {
                if await state.failWebSocket {
                    cont.finish(throwing: SSHHostMuxError.disconnected)
                    return
                }
                let delay = await state.wsHelloDelay
                if delay > .zero {
                    try? await Task.sleep(for: delay)
                }
            }
            let supported = await state.supportsMux
            if supported {
                var helloObj: [String: Any] = [
                    "mux": "hello",
                    "version": 1,
                    "challenge": challenge,
                ]
                if await state.advertisesPipelining {
                    helloObj["pipelining"] = true
                }
                if let wsURL = await state.advertisedWSMuxURL {
                    helloObj["wsMuxUrl"] = wsURL
                }
                let hello = try! JSONSerialization.data(withJSONObject: helloObj)
                cont.yield(hello)
            } else {
                cont.finish(throwing: SSHACPError.channelRejected)
            }
        }
    }

    func send(_ message: Data) async throws {
        guard let frame = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              let op = frame["mux"] as? String else { return }
        switch op {
        case "open":
            guard let ch = frame["ch"] as? String,
                  let workspace = frame["workspace"] as? String,
                  let pubKey = frame["publicKey"] as? String,
                  let sigB64 = frame["signature"] as? String,
                  let sigData = Data(base64Encoded: sigB64),
                  authorizedKeys[pubKey] == workspace else {
                let err = try JSONSerialization.data(withJSONObject: [
                    "mux": "error", "ch": frame["ch"] as? String ?? "",
                    "code": "unauthorized", "message": "Denied",
                ])
                emit.yield(err)
                return
            }
            let service = frame["service"] as? String
            let payloadString: String
            if let service, service != "acp" {
                payloadString = "riptide-mux-v1\n\(challenge)\n\(ch)\n\(workspace)\n\(service)"
            } else {
                payloadString = "riptide-mux-v1\n\(challenge)\n\(ch)\n\(workspace)"
            }
            // Verify signature matches the challenge payload using CryptoKit directly.
            guard Self.verifyOpenSSHSignature(
                publicKey: pubKey,
                signature: sigData,
                payload: Data(payloadString.utf8)
            ) else {
                let err = try JSONSerialization.data(withJSONObject: [
                    "mux": "error", "ch": ch, "code": "unauthorized", "message": "Bad signature",
                ])
                emit.yield(err)
                return
            }
            await state.recordOpen(ch: ch, workspace: workspace, publicKey: pubKey)
            let ok = try JSONSerialization.data(withJSONObject: ["mux": "opened", "ch": ch])
            emit.yield(ok)
        case "data":
            guard let ch = frame["ch"] as? String,
                  let msg = frame["msg"] as? [String: Any] else { return }
            let id = msg["id"] ?? 0
            let method = msg["method"] as? String ?? ""
            await state.recordMethod(method)
            if await state.suppressDataReply {
                return
            }
            let pipelining = await state.advertisesPipelining
            let result: [String: Any]
            if method == "initialize" && pipelining {
                result = [
                    "protocolVersion": 1,
                    "agentCapabilities": [
                        "loadSession": true,
                        "_meta": ["app.riptide.fastResume": 1],
                    ],
                ]
            } else if method == "_riptide/session/resume" && pipelining {
                result = [
                    "checkpoint": ["rows": 2, "digest": String(repeating: "a", count: 64)],
                    "reuseHistory": false,
                    "configOptions": [],
                ]
            } else {
                result = ["echoChannel": ch, "method": method]
            }
            let reply = try JSONSerialization.data(withJSONObject: [
                "mux": "data",
                "ch": ch,
                "msg": [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": result,
                ],
            ])
            emit.yield(reply)
        case "close":
            if let ch = frame["ch"] as? String {
                await state.recordClose(ch: ch)
                let closed = try JSONSerialization.data(withJSONObject: ["mux": "closed", "ch": ch])
                emit.yield(closed)
            }
        case "ping":
            if let id = frame["id"] as? String {
                await state.recordPing(id: id)
                if !(await state.rejectPing) {
                    let delay = await state.pingDelay
                    if delay > .zero {
                        try? await Task.sleep(for: delay)
                    }
                    let pong = try JSONSerialization.data(withJSONObject: ["mux": "pong", "id": id])
                    emit.yield(pong)
                }
            }
        default:
            break
        }
    }

    func close() async {
        emit.finish()
    }

    private static func verifyOpenSSHSignature(publicKey: String, signature: Data, payload: Data) -> Bool {
        let parts = publicKey.split(separator: " ")
        guard parts.count >= 2, parts[0] == "ssh-ed25519",
              let blob = Data(base64Encoded: String(parts[1])) else { return false }
        // OpenSSH ssh-ed25519 blob: uint32 len("ssh-ed25519") + "ssh-ed25519" + uint32 len(32) + 32-byte raw key
        guard blob.count >= 32 else { return false }
        let rawKey = blob.suffix(32)
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey) else { return false }
        return key.isValidSignature(signature, for: payload)
    }
}

private final class FakeDirectTransport: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let emit: AsyncThrowingStream<Data, any Error>.Continuation

    init() {
        let (stream, cont) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = stream
        self.emit = cont
    }

    func send(_ message: Data) async throws {
        guard let msg = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] else { return }
        let reply = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": msg["id"] ?? 0,
            "result": ["directFallback": true],
        ])
        emit.yield(reply)
    }

    func close() async {
        emit.finish()
    }
}

private final class FakeMuxTransportFactory: SSHHostMuxTransportFactory {
    let state: FakeMuxServerState
    let authorizedKeys: [String: String]

    init(state: FakeMuxServerState, authorizedKeys: [String: String]) {
        self.state = state
        self.authorizedKeys = authorizedKeys
    }

    func makeMuxTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport {
        Task { _ = await state.incrementMux() }
        return FakeMuxServerTransport(
            state: state,
            challenge: UUID().uuidString.replacingOccurrences(of: "-", with: ""),
            authorizedKeys: authorizedKeys
        )
    }

    func makeDirectTransport(for key: SSHHostKey, identity: SSHDeviceIdentity) -> any ACPTransport {
        Task { _ = await state.incrementDirect() }
        return FakeDirectTransport()
    }

    func makeWebSocketMuxTransport(for url: URL) -> (any ACPTransport)? {
        Task { _ = await state.incrementWS() }
        return FakeMuxServerTransport(
            state: state,
            challenge: UUID().uuidString.replacingOccurrences(of: "-", with: ""),
            authorizedKeys: authorizedKeys,
            isWebSocket: true
        )
    }
}

@Suite("SSHHostMultiplexer")
struct SSHHostMultiplexerTests {
    @Test("Coalesces concurrent profiles onto one SSH connection and probes liveness once")
    func coalescesConcurrentProfilesAndProbesLiveness() async throws {
        let id1 = SSHDeviceIdentity()
        let id2 = SSHDeviceIdentity()
        let id3 = SSHDeviceIdentity()
        let state = FakeMuxServerState(supportsMux: true)
        let factory = FakeMuxTransportFactory(
            state: state,
            authorizedKeys: [
                id1.publicKey: "/ws/one",
                id2.publicKey: "/ws/two",
                id3.publicKey: "/ws/three",
            ]
        )
        let hostKey = SSHHostKey(host: "169.58.118.175", port: 22, username: "root", fingerprint: "SHA256:test")
        let pool = SSHHostPool(factory: factory)

        let t1 = pool.channelTransport(hostKey: hostKey, profileID: "p1", workspace: "/ws/one", identity: id1)
        let t2 = pool.channelTransport(hostKey: hostKey, profileID: "p2", workspace: "/ws/two", identity: id2)
        let t3 = pool.channelTransport(hostKey: hostKey, profileID: "p3", workspace: "/ws/three", identity: id3)

        let pingPayload = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        async let r1: Data? = {
            try await t1.send(pingPayload)
            var it = t1.incoming.makeAsyncIterator()
            return try await it.next()
        }()
        async let r2: Data? = {
            try await t2.send(pingPayload)
            var it = t2.incoming.makeAsyncIterator()
            return try await it.next()
        }()
        async let r3: Data? = {
            try await t3.send(pingPayload)
            var it = t3.incoming.makeAsyncIterator()
            return try await it.next()
        }()

        let (d1, d2, d3) = try await (r1, r2, r3)
        #expect(d1 != nil && d2 != nil && d3 != nil)
        #expect(await state.muxConnectCount == 1)
        #expect(await state.directConnectCount == 0)

        let mux = await pool.multiplexer(for: hostKey)
        #expect(await mux.openChannelCount == 3)

        // Closing one virtual channel leaves the shared host connection and other channels alive.
        await t1.close()
        #expect(await mux.openChannelCount == 2)
        #expect(await pool.probeHostLiveness(for: hostKey, timeout: .seconds(1)) == true)
        #expect(await state.receivedPings.count == 1)

        // When the host stops responding to ping, probeLiveness returns false and resets the shared connection.
        await state.setRejectPing(true)
        #expect(await pool.probeHostLiveness(for: hostKey, timeout: .milliseconds(150)) == false)
        #expect(await mux.isConnected == false)
        #expect(await mux.openChannelCount == 0)
    }

    @Test("Falls back transparently to direct SSH when host does not support riptide-acp-mux")
    func fallsBackToDirectSSHWhenUnsupported() async throws {
        let identity = SSHDeviceIdentity()
        let state = FakeMuxServerState(supportsMux: false)
        let factory = FakeMuxTransportFactory(state: state, authorizedKeys: [identity.publicKey: "/ws/legacy"])
        let hostKey = SSHHostKey(host: "legacy.example", port: 22, username: "root", fingerprint: "SHA256:legacy")
        let pool = SSHHostPool(factory: factory)

        let transport = pool.channelTransport(hostKey: hostKey, profileID: "legacy", workspace: "/ws/legacy", identity: identity)
        let req = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        try await transport.send(req)
        var it = transport.incoming.makeAsyncIterator()
        let replyData = try await it.next()
        let reply = try #require(replyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["directFallback"] as? Bool == true)
        #expect(await pool.isMuxSupported(for: hostKey) == false)
        #expect(await state.directConnectCount == 1)
    }

    @Test("Prepares shared host once and pipelines open + initialize + fast resume")
    func preparesHostAndPipelinesInitAndFastResume() async throws {
        let id1 = SSHDeviceIdentity()
        let id2 = SSHDeviceIdentity()
        let state = FakeMuxServerState(supportsMux: true, advertisesPipelining: true)
        let factory = FakeMuxTransportFactory(
            state: state,
            authorizedKeys: [
                id1.publicKey: "/ws/one",
                id2.publicKey: "/ws/two",
            ]
        )
        let hostKey = SSHHostKey(host: "169.58.118.175", port: 22, username: "root", fingerprint: "SHA256:pipe")
        let pool = SSHHostPool(factory: factory)

        #expect(await pool.prepareHost(for: hostKey, identity: id1) == true)
        #expect(await state.muxConnectCount == 1)

        let t1 = pool.channelTransport(hostKey: hostKey, profileID: "p1", workspace: "/ws/one", identity: id1)
        let t2 = pool.channelTransport(hostKey: hostKey, profileID: "p2", workspace: "/ws/two", identity: id2)
        let c1 = ACPClient(transport: t1, restrictedSSH: true, requestsFastResume: true)
        let c2 = ACPClient(transport: t2, restrictedSSH: true, requestsFastResume: true)

        #expect(await c1.supportsInitializationPipelining() == true)
        #expect(await c2.supportsInitializationPipelining() == true)

        async let o1 = c1.load(sessionID: "s1", cwd: "/ws/one", cachedHistory: nil, fastResume: true)
        async let o2 = c2.load(sessionID: "s2", cwd: "/ws/two", cachedHistory: nil, fastResume: true)
        let (opened1, opened2) = try await (o1, o2)
        #expect(opened1.id == "s1")
        #expect(opened2.id == "s2")
        #expect(await state.muxConnectCount == 1)
        #expect(await state.directConnectCount == 0)
        let methods = await state.receivedMethods
        #expect(methods.filter { $0 == "initialize" }.count == 2)
        #expect(methods.filter { $0 == "_riptide/session/resume" }.count == 2)
    }

    @Test("Discovers WSS mux URL via pinned SSH hello, reconnects over WSS, and falls back to SSH on failure")
    func discoversWSMuxOverSSHAndFallsBackCleanly() async throws {
        let identity = SSHDeviceIdentity()
        let advertised = "wss://riptide.sablehouse.studio/mux"
        let state = FakeMuxServerState(supportsMux: true, advertisesPipelining: true, advertisedWSMuxURL: advertised)
        let factory = FakeMuxTransportFactory(state: state, authorizedKeys: [identity.publicKey: "/ws/one"])
        let store = InMemoryWSMuxStore()
        let hostKey = SSHHostKey(host: "169.58.118.175", port: 22, username: "root", fingerprint: "SHA256:wsdiscover")
        let pool = SSHHostPool(factory: factory, wsMuxStore: store)

        // First connect uses SSH and discovers + persists wsMuxUrl from the pinned SSH hello.
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        let mux = await pool.multiplexer(for: hostKey)
        #expect(await mux.isUsingWebSocket == false)
        #expect(store.url(for: hostKey)?.absoluteString == advertised)
        #expect(await state.muxConnectCount == 1)
        #expect(await state.wsConnectCount == 0)

        // Disconnect and reconnect: immediately uses WSS without touching SSH.
        await pool.disconnect(host: hostKey)
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        #expect(await mux.isUsingWebSocket == true)
        #expect(await state.wsConnectCount == 1)
        #expect(await state.muxConnectCount == 1)

        // If WSS fails and SSH no longer advertises wsMuxUrl, falls back to SSH and clears cache.
        await pool.disconnect(host: hostKey)
        await state.setFailWebSocket(true)
        await state.setAdvertisedWSMuxURL(nil)
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        #expect(await mux.isUsingWebSocket == false)
        #expect(await state.wsConnectCount == 2)
        #expect(await state.muxConnectCount == 2)
        #expect(store.url(for: hostKey) == nil)
    }

    @Test("probeOrReplace keeps live socket untouched and speculatively replaces dead socket after 150ms")
    func probeOrReplaceRacesSpeculativeReplacement() async throws {
        let identity = SSHDeviceIdentity()
        let state = FakeMuxServerState(supportsMux: true, advertisesPipelining: true, advertisedWSMuxURL: "wss://riptide.sablehouse.studio/mux")
        let factory = FakeMuxTransportFactory(state: state, authorizedKeys: [identity.publicKey: "/ws/one"])
        let store = InMemoryWSMuxStore()
        let hostKey = SSHHostKey(host: "169.58.118.175", port: 22, username: "root", fingerprint: "SHA256:spec")
        let pool = SSHHostPool(factory: factory, wsMuxStore: store)

        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        let mux = await pool.multiplexer(for: hostKey)
        #expect(await mux.isUsingWebSocket == false)

        // Healthy socket responds immediately -> .alive with zero speculative dials.
        let aliveResult = await pool.probeOrReplaceHost(
            for: hostKey,
            using: identity,
            replacementDelay: .milliseconds(120),
            probeTimeout: .seconds(1)
        )
        #expect(aliveResult == .alive)
        #expect(await state.wsConnectCount == 0)

        // Dead socket ignores ping -> speculative WSS replacement fires after 60ms and swaps in
        // well before the 2s probeTimeout.
        await state.setRejectPing(true)
        let start = ContinuousClock.now
        let replacedResult = await pool.probeOrReplaceHost(
            for: hostKey,
            using: identity,
            replacementDelay: .milliseconds(60),
            probeTimeout: .seconds(2)
        )
        let elapsed = start.duration(to: .now)
        #expect(replacedResult == .replaced)
        #expect(elapsed < .milliseconds(700))
        #expect(await mux.isUsingWebSocket == true)
        #expect(await state.wsConnectCount == 1)

        // With replacementDelay == .zero (long background past server ping timeout),
        // speculative replacement dials immediately at t=0ms in parallel with ping.
        let immediateStart = ContinuousClock.now
        let immediateResult = await pool.probeOrReplaceHost(
            for: hostKey,
            using: identity,
            replacementDelay: .zero,
            probeTimeout: .seconds(2)
        )
        let immediateElapsed = immediateStart.duration(to: .now)
        #expect(immediateResult == .replaced)
        #expect(immediateElapsed < .milliseconds(500))
        #expect(await state.wsConnectCount == 2)
    }

    @Test("Silent-socket watchdog pings during long replies and resets when pong times out")
    func silentSocketWatchdogResetsHalfOpenTransport() async throws {
        let identity = SSHDeviceIdentity()
        let state = FakeMuxServerState(supportsMux: true, advertisesPipelining: true)
        let factory = FakeMuxTransportFactory(state: state, authorizedKeys: [identity.publicKey: "/ws/one"])
        let hostKey = SSHHostKey(host: "169.58.118.175", port: 22, username: "root", fingerprint: "SHA256:watchdog")
        let mux = SSHHostMultiplexer(
            hostKey: hostKey,
            factory: factory,
            silentSocketThreshold: .milliseconds(25),
            silentSocketPingTimeout: .milliseconds(35)
        )

        let channel = try await mux.openChannel(profileID: "p1", workspace: "/ws/one", identity: identity)
        // Suppress data replies to simulate a long-running agent turn while socket is healthy.
        await state.setSuppressDataReply(true)
        let req = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "session/prompt", "params": [:]])
        try await channel.send(req)

        // Wait past threshold: watchdog sends ping, server answers pong, connection stays alive!
        let pingDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (await state.receivedPings.isEmpty), ContinuousClock.now < pingDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await state.receivedPings.count >= 1)
        #expect(await mux.isConnected == true)

        // Now simulate a half-open dead socket (drops both data and pings).
        await state.setRejectPing(true)
        try await channel.send(req)
        let dropDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await mux.isConnected, ContinuousClock.now < dropDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await mux.isConnected == false)
    }

    @Test("Pure WSS-only host key dials WSS directly with zero SSH dials and supports service channels")
    func pureWSSOnlyHostKeyAvoidsSSHAndOpensNamedServices() async throws {
        let identity = SSHDeviceIdentity()
        let wsURL = try #require(URL(string: "wss://riptide.sablehouse.studio/mux"))
        let state = FakeMuxServerState(supportsMux: true, advertisesPipelining: true, advertisedWSMuxURL: wsURL.absoluteString)
        let factory = FakeMuxTransportFactory(state: state, authorizedKeys: [identity.publicKey: "/ws/one"])
        let hostKey = SSHHostKey(wsMuxURL: wsURL)
        #expect(hostKey.isWSSOnly)
        #expect(hostKey.directWSMuxURL == wsURL)

        let pool = SSHHostPool(factory: factory, wsMuxStore: InMemoryWSMuxStore())
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        #expect(await state.wsConnectCount == 1)
        #expect(await state.muxConnectCount == 0)
        #expect(await state.directConnectCount == 0)

        // Open a named non-ACP service channel over the same single WSS mux connection.
        let attTransport = pool.channelTransport(
            hostKey: hostKey,
            profileID: "p1:attention",
            workspace: "/ws/one",
            identity: identity,
            service: .attention
        )
        let req = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "register", "params": [:]])
        try await attTransport.send(req)
        var iterator = attTransport.incoming.makeAsyncIterator()
        let reply = try await iterator.next()
        #expect(reply != nil)
        #expect(await state.wsConnectCount == 1)
        #expect(await state.muxConnectCount == 0)

        // Even when WSS fails, a pure WSS-only host key NEVER falls back to SSH.
        await pool.disconnect(host: hostKey)
        await state.setFailWebSocket(true)
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == false)
        #expect(await state.wsConnectCount == 2)
        #expect(await state.muxConnectCount == 0)
        #expect(await state.directConnectCount == 0)
    }

    @Test("Unpinned WSS hello rejects cross-origin wsMuxURL hijacks while permitting same-origin and SSH-pinned updates")
    func unpinnedWSSHelloRejectsCrossOriginWSMuxURLOverride() async throws {
        let identity = SSHDeviceIdentity()
        let trustedURL = try #require(URL(string: "wss://trusted.example.test/mux"))
        let sameOriginV2 = try #require(URL(string: "wss://trusted.example.test/mux-v2"))
        let crossOriginHost = try #require(URL(string: "wss://attacker.example.test/mux"))
        let crossOriginPort = try #require(URL(string: "wss://trusted.example.test:8443/mux"))
        let sshVerifiedNewHost = try #require(URL(string: "wss://migrated.example.test/mux"))

        #expect(SSHHostMultiplexer.isSameWSSOrigin(trustedURL, sameOriginV2))
        #expect(!SSHHostMultiplexer.isSameWSSOrigin(trustedURL, crossOriginHost))
        #expect(!SSHHostMultiplexer.isSameWSSOrigin(trustedURL, crossOriginPort))

        let hostKey = SSHHostKey(host: "192.0.2.10", port: 22, username: "root", fingerprint: "SHA256:pinnedhost")
        let store = InMemoryWSMuxStore()
        store.setURL(trustedURL, for: hostKey)

        // 1. Rogue/compromised WSS server advertises a cross-origin host -> MUST NOT overwrite store.
        let state = FakeMuxServerState(
            supportsMux: true,
            advertisesPipelining: true,
            advertisedWSMuxURL: crossOriginHost.absoluteString
        )
        let factory = FakeMuxTransportFactory(state: state, authorizedKeys: [identity.publicKey: "/ws/one"])
        let pool = SSHHostPool(factory: factory, wsMuxStore: store)
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        #expect(await pool.multiplexer(for: hostKey).isUsingWebSocket == true)
        #expect(store.url(for: hostKey) == trustedURL)

        // 2. Different port on same host over WSS -> still cross-origin, MUST NOT overwrite store.
        await pool.disconnect(host: hostKey)
        await state.setAdvertisedWSMuxURL(crossOriginPort.absoluteString)
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        #expect(store.url(for: hostKey) == trustedURL)

        // 3. Same-origin path update over WSS -> allowed.
        await pool.disconnect(host: hostKey)
        await state.setAdvertisedWSMuxURL(sameOriginV2.absoluteString)
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        #expect(store.url(for: hostKey) == sameOriginV2)

        // 4. SSH-host-key-verified hello (`viaWebSocket == false`) IS authoritative to migrate origin.
        await pool.disconnect(host: hostKey)
        await state.setFailWebSocket(true)
        await state.setAdvertisedWSMuxURL(sshVerifiedNewHost.absoluteString)
        #expect(await pool.prepareHost(for: hostKey, identity: identity) == true)
        #expect(await pool.multiplexer(for: hostKey).isUsingWebSocket == false)
        #expect(store.url(for: hostKey) == sshVerifiedNewHost)
    }
}
