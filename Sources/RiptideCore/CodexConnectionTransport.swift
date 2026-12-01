import Foundation

enum CodexConnectionTransport: Sendable {
    case webSocket(URL, String)
    case ssh(CodexSSHRoute, SSHDeviceIdentity, String)

    init?(address: String, sshHostFingerprint: String?, credential: String) {
        if let sshHostFingerprint {
            let parts = credential.split(separator: ":", omittingEmptySubsequences: false)
            guard let route = CodexSSHRoute(address: address, fingerprint: sshHostFingerprint),
                  parts.count == 2, let identity = SSHDeviceIdentity(privateCredential: String(parts[0])),
                  CodexPairingCode.validDeviceSecret(String(parts[1])) else { return nil }
            self = .ssh(route, identity, String(parts[1]))
        } else {
            guard let url = RemoteProfile.secureURL(address), RemoteProfile.validBearer(credential) else { return nil }
            self = .webSocket(url, credential)
        }
    }

    static func storedCredential(identity: SSHDeviceIdentity, bearer: String) -> String {
        identity.privateCredential + ":" + bearer
    }

    func makeChatTransport(maximumMessageSize: Int) -> any JSONMessageTransport {
        switch self {
        case .webSocket(let url, let bearer):
            RemoteWebSocketTransport(url: url, bearer: bearer, maximumMessageSize: maximumMessageSize)
        case .ssh(let route, let identity, let bearer):
            route.connect(identity: identity, command: "riptide-codex", credential: bearer,
                          maximumMessageSize: maximumMessageSize)
        }
    }

    func dictation(accountFingerprint: String?) -> CodexDictation {
        switch self {
        case .webSocket(let url, let bearer):
            .webSocket(at: url, bearer: bearer, accountFingerprint: accountFingerprint)
        case .ssh(let route, let identity, let bearer):
            CodexDictation(accountFingerprint: accountFingerprint) {
                route.connect(identity: identity, command: "riptide-codex-dictation", credential: bearer,
                              maximumMessageSize: 2 * 1024 * 1024)
            }
        }
    }
}

struct CodexSSHRoute: Equatable, Sendable {
    private let host: String
    private let port: Int
    private let username: String
    private let pin: SSHHostPin

    init?(address: String, fingerprint: String) {
        guard let endpoint = RemotePairingFields.sshEndpoint(address),
              let pin = SSHHostPin(fingerprint) else { return nil }
        host = endpoint.host
        port = endpoint.port
        username = endpoint.username
        self.pin = pin
    }

    func connect(identity: SSHDeviceIdentity, command: String, credential: String,
                 maximumMessageSize: Int) -> SSHACPTransport {
        SSHACPTransport(host: host, port: port, username: username, identity: identity,
                        pin: pin, command: command,
                        initialFrame: Data(credential.utf8), maximumFrameBytes: maximumMessageSize)
    }
}
