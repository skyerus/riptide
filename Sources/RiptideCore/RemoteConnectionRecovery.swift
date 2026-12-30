import Foundation

/// A connection recovered from a host using an authorized Ed25519 key still present in Keychain.
public struct DiscoveredRemoteConnection: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let profile: RemoteProfile
    public let credential: String
    public let alreadyConnected: Bool

    public init(id: UUID, profile: RemoteProfile, credential: String, alreadyConnected: Bool = false) {
        self.id = id
        self.profile = profile
        self.credential = credential
        self.alreadyConnected = alreadyConnected
    }
}

public enum RemoteConnectionRecoveryError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case noKeys
    case unsupportedHost
    case connectionFailed(String)
    case timeout

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "Enter a valid wss://host/mux endpoint."
        case .noKeys:
            "No saved device keys were found in Keychain."
        case .unsupportedHost:
            "This host doesn’t support key discovery yet. Update the Riptide daemon on your host or pair manually."
        case .connectionFailed(let message):
            message.isEmpty ? "Couldn’t reach this host." : message
        case .timeout:
            "Timed out waiting for the host to respond."
        }
    }
}

public enum RemoteConnectionRecovery {
    public static let maxKeysPerBatch = 32

    /// Normalizes a user-typed host or `wss://` endpoint into a validated `wss://<host>/mux` URL.
    public static func normalizedEndpoint(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512,
              !trimmed.contains(where: \.isWhitespace) else { return nil }
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            candidate = "wss://\(trimmed)"
        }
        guard var components = URLComponents(string: candidate),
              components.scheme?.lowercased() == "wss",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            return nil
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/mux"
        }
        guard let url = components.url else { return nil }
        return SSHHostMultiplexer.validateWSMuxURL(url.absoluteString)
    }

    public static func discoverChallengePayload(challenge: String, publicKey: String) -> Data {
        Data("riptide-mux-v1\n\(challenge)\ndiscover\n\(publicKey)".utf8)
    }

    /// Queries a Riptide WSS mux host with signed proofs for surviving Keychain device keys
    /// and returns the authorized agent connections ready to restore.
    public static func discover(
        endpoint: String,
        keys: [OrphanedDeviceKey],
        existingProfiles: [RemoteProfile] = [],
        timeout: Duration = .seconds(12),
        transportFactory: (@Sendable (URL) -> (any ACPTransport)?)? = nil
    ) async throws -> [DiscoveredRemoteConnection] {
        guard let url = normalizedEndpoint(endpoint) else {
            throw RemoteConnectionRecoveryError.invalidEndpoint
        }
        let validKeys = keys.compactMap { key -> (OrphanedDeviceKey, SSHDeviceIdentity)? in
            guard let identity = SSHDeviceIdentity(privateCredential: key.credential) else { return nil }
            return (key, identity)
        }
        guard !validKeys.isEmpty else {
            throw RemoteConnectionRecoveryError.noKeys
        }

        let transport: any ACPTransport
        if let transportFactory {
            guard let custom = transportFactory(url) else {
                throw RemoteConnectionRecoveryError.connectionFailed("Couldn’t connect to \(url.host ?? "host").")
            }
            transport = custom
        } else {
            transport = RemoteWebSocketTransport(
                url: url,
                bearer: nil,
                maximumMessageSize: DefaultSSHHostMuxTransportFactory.maxMuxFrameBytes,
                requestTimeout: 8,
                waitsForConnectivity: false
            )
        }

        let deadlineTask = Task {
            try? await Task.sleep(for: timeout)
            await transport.close()
        }
        defer {
            deadlineTask.cancel()
            Task { await transport.close() }
        }

        var iterator = transport.incoming.makeAsyncIterator()
        let helloFrame: [String: Any]
        do {
            guard let rawHello = try await iterator.next(),
                  let parsed = try JSONSerialization.jsonObject(with: rawHello) as? [String: Any],
                  parsed["mux"] as? String == "hello",
                  let challenge = parsed["challenge"] as? String, !challenge.isEmpty else {
                throw RemoteConnectionRecoveryError.connectionFailed("The host did not complete the Riptide handshake.")
            }
            helloFrame = parsed
        } catch let error as RemoteConnectionRecoveryError {
            throw error
        } catch {
            if deadlineTask.isCancelled == false, Task.isCancelled { throw CancellationError() }
            throw RemoteConnectionRecoveryError.connectionFailed(error.localizedDescription)
        }

        guard helloFrame["discover"] as? Bool == true else {
            throw RemoteConnectionRecoveryError.unsupportedHost
        }
        guard let challenge = helloFrame["challenge"] as? String, !challenge.isEmpty else {
            throw RemoteConnectionRecoveryError.connectionFailed("The host returned an invalid challenge.")
        }
        // Pin recovery endpoints to the user-entered WSS origin so a compromised or misconfigured
        // host cannot silently redirect recovered profiles to a cross-origin wss:// URL.
        func sameOriginWSMuxURL(_ raw: String?) -> URL? {
            guard let candidate = SSHHostMultiplexer.validateWSMuxURL(raw),
                  SSHHostMultiplexer.isSameWSSOrigin(candidate, url) else {
                return nil
            }
            return candidate
        }
        let advertisedURL = sameOriginWSMuxURL(helloFrame["wsMuxUrl"] as? String) ?? url

        let keyByPublic = Dictionary(uniqueKeysWithValues: validKeys.map { ($0.1.publicKey, $0.0) })
        let existingProfileIDs = Set(existingProfiles.map(\.id))
        let existingRoutes = Set(existingProfiles.map(routeKey(for:)))
        let existingPinnedRoutes = Set(
            existingProfiles.compactMap { existing -> RouteKey? in
                guard existing.sshHostFingerprint != nil,
                      let sshHost = existing.legacySSHHostKey?.host.lowercased() else { return nil }
                return RouteKey(
                    endpoint: sshHost,
                    workspace: normalizedWorkspace(existing.workspace),
                    mainSessionID: existing.mainSessionID ?? ""
                )
            }
        )
        var seenRecoveredRoutes = Set<RouteKey>()
        var discovered: [DiscoveredRemoteConnection] = []

        var batchIndex = 0
        var offset = 0
        while offset < validKeys.count {
            let end = min(offset + maxKeysPerBatch, validKeys.count)
            let chunk = validKeys[offset..<end]
            offset = end
            batchIndex += 1
            let requestID = "discover-\(batchIndex)"

            var signedKeys: [[String: String]] = []
            signedKeys.reserveCapacity(chunk.count)
            for (_, identity) in chunk {
                let payload = discoverChallengePayload(challenge: challenge, publicKey: identity.publicKey)
                guard let signature = try? identity.sign(payload).base64EncodedString() else { continue }
                signedKeys.append([
                    "publicKey": identity.publicKey,
                    "signature": signature,
                ])
            }
            guard !signedKeys.isEmpty else { continue }

            let request: [String: Any] = [
                "mux": "discover",
                "id": requestID,
                "keys": signedKeys,
            ]
            do {
                let encoded = try JSONSerialization.data(withJSONObject: request)
                try await transport.send(encoded)
            } catch {
                throw RemoteConnectionRecoveryError.connectionFailed(error.localizedDescription)
            }

            let replyFrame: [String: Any]
            do {
                var matchedReply: [String: Any]?
                while let raw = try await iterator.next() {
                    guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                          let mux = obj["mux"] as? String else { continue }
                    if mux == "discovered", obj["id"] as? String == requestID {
                        matchedReply = obj
                        break
                    }
                    if mux == "error", obj["id"] as? String == requestID {
                        let msg = (obj["message"] as? String) ?? "Discovery failed on this host."
                        throw RemoteConnectionRecoveryError.connectionFailed(msg)
                    }
                }
                guard let matchedReply else {
                    throw RemoteConnectionRecoveryError.timeout
                }
                replyFrame = matchedReply
            } catch let error as RemoteConnectionRecoveryError {
                throw error
            } catch {
                throw RemoteConnectionRecoveryError.connectionFailed(error.localizedDescription)
            }

            let effectiveURL = sameOriginWSMuxURL(replyFrame["wsMuxUrl"] as? String) ?? advertisedURL
            let rows = replyFrame["profiles"] as? [[String: Any]] ?? []
            for row in rows {
                guard let pubKey = row["publicKey"] as? String,
                      let key = keyByPublic[pubKey],
                      let rawKind = row["kind"] as? String,
                      let kind = RemoteKind(rawValue: rawKind),
                      kind != .retiredCodex,
                      let name = row["name"] as? String,
                      let workspace = row["workspace"] as? String,
                      let mainSessionID = row["mainSessionID"] as? String else { continue }
                let sender = row["sender"] as? String
                guard let profile = RemoteProfile(
                    id: key.id,
                    kind: kind,
                    name: name,
                    address: effectiveURL.absoluteString,
                    workspace: workspace,
                    mainSessionID: mainSessionID,
                    wsMuxURL: effectiveURL.absoluteString,
                    senderName: sender
                ) else { continue }

                let route = routeKey(for: profile)
                guard seenRecoveredRoutes.insert(route).inserted else { continue }
                let pinnedRoute = RouteKey(
                    endpoint: (effectiveURL.host ?? "").lowercased(),
                    workspace: normalizedWorkspace(profile.workspace),
                    mainSessionID: profile.mainSessionID ?? ""
                )
                let matchesExistingSSHPin = existingProfileIDs.contains(key.id)
                    || existingPinnedRoutes.contains(pinnedRoute)
                discovered.append(
                    DiscoveredRemoteConnection(
                        id: key.id,
                        profile: profile,
                        credential: key.credential,
                        alreadyConnected: existingRoutes.contains(route) || matchesExistingSSHPin
                    )
                )
            }
        }

        return discovered.sorted { lhs, rhs in
            if lhs.alreadyConnected != rhs.alreadyConnected {
                return !lhs.alreadyConnected
            }
            return lhs.profile.name.localizedCaseInsensitiveCompare(rhs.profile.name) == .orderedAscending
        }
    }

    private struct RouteKey: Hashable {
        let endpoint: String
        let workspace: String
        let mainSessionID: String
    }

    private static func normalizedWorkspace(_ workspace: String) -> String {
        "/\(workspace.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
    }

    private static func routeKey(for profile: RemoteProfile) -> RouteKey {
        let endpoint = (profile.resolvedWSMuxURL()?.absoluteString ?? profile.address).lowercased()
        return RouteKey(
            endpoint: endpoint,
            workspace: normalizedWorkspace(profile.workspace),
            mainSessionID: profile.mainSessionID ?? ""
        )
    }
}
