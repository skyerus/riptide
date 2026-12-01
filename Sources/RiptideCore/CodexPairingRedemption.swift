import Foundation
import Security

/// Keeps the same per-device credential for any retry of an invitation.
public struct CodexPairingRedemption: Sendable {
    private enum Destination: Equatable, Sendable {
        case webSocket(URL)
        case ssh(CodexSSHRoute)

        init?(_ code: CodexPairingCode) {
            if let pin = code.sshHostFingerprint {
                guard let route = CodexSSHRoute(address: code.address, fingerprint: pin) else { return nil }
                self = .ssh(route)
            } else {
                guard var parts = URLComponents(string: code.address) else { return nil }
                parts.path = "/codex/pair"
                guard let url = parts.url else { return nil }
                self = .webSocket(url)
            }
        }
    }

    private let destination: Destination
    private let invitation: String
    public let deviceCredential: String

    public init?(code: CodexPairingCode) {
        guard case .invitation(let invitation) = code.credential, let destination = Destination(code) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        self.destination = destination
        self.invitation = invitation
        self.deviceCredential = CodexPairingCode.encodeDeviceSecret(Data(bytes))
    }

    public func matches(_ code: CodexPairingCode) -> Bool {
        guard case .invitation(let invitation) = code.credential else { return false }
        return Destination(code) == destination && invitation == self.invitation
    }

    public func connectionCredential(using identity: SSHDeviceIdentity) -> String {
        if case .ssh = destination { return CodexConnectionTransport.storedCredential(identity: identity, bearer: deviceCredential) }
        return deviceCredential
    }

    public func redeem(deviceName: String, sshIdentity: SSHDeviceIdentity? = nil) async throws {
        guard let deviceName = RemotePairingFields.validDisplayName(deviceName) else { throw Failure.unavailable }
        let body = try JSONEncoder().encode(RedemptionRequest(deviceName: deviceName, deviceCredential: deviceCredential))
        switch destination {
        case .webSocket(let url):
            try await redeemWebSocket(url: url, body: body)
        case .ssh(let route):
            guard let sshIdentity else { throw Failure.unavailable }
            let transport = route.connect(identity: sshIdentity, command: "riptide-codex-pair", credential: invitation,
                                          maximumMessageSize: 2_048)
            do {
                try await waitForReply {
                    try await withTaskCancellationHandler {
                        try await transport.send(body)
                        var replies = transport.incoming.makeAsyncIterator()
                        guard let reply = try await replies.next() else { throw Failure.unavailable }
                        try Self.validateReply(reply)
                    } onCancel: {
                        Task { await transport.close() }
                    }
                }
                await transport.close()
            } catch {
                await transport.close()
                throw error
            }
        }
    }

    private func redeemWebSocket(url: URL, body: Data) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRemoteRedirects(), delegateQueue: nil)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(invitation)", forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 1_024
        defer { session.invalidateAndCancel() }
        do {
            try await waitForReply {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    socket.resume()
                    try await socket.send(.string(String(decoding: body, as: UTF8.self)))
                    guard case .string(let reply) = try await socket.receive() else {
                        throw Failure.unavailable
                    }
                    try Self.validateReply(Data(reply.utf8))
                } onCancel: {
                    socket.cancel(with: .goingAway, reason: nil)
                }
            }
        } catch {
            try Task.checkCancellation()
            if let status = (socket.response as? HTTPURLResponse)?.statusCode, [401, 403].contains(status) {
                throw Failure.rejected
            }
            throw (error as? Failure) ?? .unavailable
        }
    }

    private func waitForReply(_ receive: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            tasks.addTask(operation: receive)
            tasks.addTask {
                try await Task.sleep(for: .seconds(12))
                throw Failure.unavailable
            }
            defer { tasks.cancelAll() }
            try await tasks.next()
        }
    }

    private static func validateReply(_ reply: Data) throws {
        guard let result = try? JSONDecoder().decode(RedemptionReply.self, from: reply) else { throw Failure.unavailable }
        guard result.ok else { throw Failure.rejected }
    }

    private struct RedemptionRequest: Encodable {
        let `protocol` = 1
        let deviceName: String
        let deviceCredential: String
    }

    private struct RedemptionReply: Decodable {
        let ok: Bool
    }

    private enum Failure: LocalizedError {
        case unavailable, rejected

        var errorDescription: String? {
            switch self {
            case .unavailable: "Couldn’t reach the Codex pairing service. Check the host and try again."
            case .rejected: "This pairing code was declined. Check that it’s current, or get a new code from the host."
            }
        }
    }
}
