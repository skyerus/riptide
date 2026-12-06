import CryptoKit
import Foundation
import Testing
@testable import RiptideCore

private actor FakeMuxServerState {
    var muxConnectCount = 0
    var directConnectCount = 0
    var supportsMux: Bool
    var rejectPing = false
    var openedChannels: [String: (workspace: String, publicKey: String)] = [:]
    var closedChannels: [String] = []
    var receivedPings: [String] = []

    init(supportsMux: Bool = true) {
        self.supportsMux = supportsMux
    }

    func incrementMux() -> Int {
        muxConnectCount += 1
        return muxConnectCount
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
}

private final class FakeMuxServerTransport: ACPTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let emit: AsyncThrowingStream<Data, any Error>.Continuation
    private let state: FakeMuxServerState
    private let challenge: String
    private let authorizedKeys: [String: String] // publicKey -> workspace

    init(state: FakeMuxServerState, challenge: String, authorizedKeys: [String: String]) {
        self.state = state
        self.challenge = challenge
        self.authorizedKeys = authorizedKeys
        let (stream, cont) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.incoming = stream
        self.emit = cont
        Task {
            let supported = await state.supportsMux
            if supported {
                let hello = try! JSONSerialization.data(withJSONObject: [
                    "mux": "hello",
                    "version": 1,
                    "challenge": challenge,
                ])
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
            // Verify signature matches the challenge payload using CryptoKit directly.
            guard Self.verifyOpenSSHSignature(
                publicKey: pubKey,
                signature: sigData,
                payload: Data("riptide-mux-v1\n\(challenge)\n\(ch)\n\(workspace)".utf8)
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
            let reply = try JSONSerialization.data(withJSONObject: [
                "mux": "data",
                "ch": ch,
                "msg": [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["echoChannel": ch, "method": msg["method"] ?? ""],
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
}
