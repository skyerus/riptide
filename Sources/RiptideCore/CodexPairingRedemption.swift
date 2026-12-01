import Foundation
import Security

/// Keeps the same per-device credential for any retry of an invitation.
public struct CodexPairingRedemption: Sendable {
    private let url: URL
    private let invitation: String
    public let deviceCredential: String

    public init?(code: CodexPairingCode) {
        guard case .invitation(let invitation) = code.credential,
              var parts = URLComponents(string: code.address) else { return nil }
        parts.path = "/codex/pair"
        guard let url = parts.url else { return nil }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        self.url = url
        self.invitation = invitation
        self.deviceCredential = CodexPairingCode.encodeDeviceSecret(Data(bytes))
    }

    public func matches(_ code: CodexPairingCode) -> Bool {
        guard case .invitation(let invitation) = code.credential,
              var parts = URLComponents(string: code.address) else { return false }
        parts.path = "/codex/pair"
        return parts.url == url && invitation == self.invitation
    }

    public func redeem(deviceName: String) async throws {
        guard let deviceName = RemotePairingFields.validDisplayName(deviceName) else { throw Failure.unavailable }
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
        let body = try JSONEncoder().encode(RedemptionRequest(deviceName: deviceName, deviceCredential: deviceCredential))
        do {
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                tasks.addTask {
                    try await withTaskCancellationHandler {
                        try Task.checkCancellation()
                        socket.resume()
                        try await socket.send(.string(String(decoding: body, as: UTF8.self)))
                        guard case .string(let reply) = try await socket.receive(),
                              let result = try? JSONDecoder().decode(RedemptionReply.self, from: Data(reply.utf8)) else {
                            throw Failure.unavailable
                        }
                        guard result.ok else { throw Failure.rejected }
                    } onCancel: {
                        socket.cancel(with: .goingAway, reason: nil)
                    }
                }
                tasks.addTask {
                    try await Task.sleep(for: .seconds(12))
                    throw Failure.unavailable
                }
                defer { tasks.cancelAll() }
                try await tasks.next()
            }
        } catch {
            try Task.checkCancellation()
            if let status = (socket.response as? HTTPURLResponse)?.statusCode, [401, 403].contains(status) {
                throw Failure.rejected
            }
            throw (error as? Failure) ?? .unavailable
        }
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
