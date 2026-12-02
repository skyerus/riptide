import Foundation

public enum CodexDictationError: LocalizedError {
    case unavailable, invalidAudio, connectionClosed, timedOut, invalidResponse
    case signIn, accountChanged, serviceUnavailable, noSpeech

    public var errorDescription: String? {
        switch self {
        case .unavailable, .connectionClosed:
            "Dictation could not reach the Codex relay on this host."
        case .invalidAudio: "The recording was empty or too large. Try a shorter recording."
        case .timedOut: "Codex took too long to transcribe the recording."
        case .invalidResponse, .serviceUnavailable:
            "Codex could not transcribe this recording. Try again."
        case .signIn: "Sign in to Codex with ChatGPT on the paired host to use dictation."
        case .accountChanged: "The host’s Codex account changed. Pair it again to use dictation."
        case .noSpeech: "Codex did not detect any speech in the recording."
        }
    }
}

public struct CodexDictation: Sendable {
    public static let maximumAudioBytes = 1_000_000
    public static let maximumDuration: TimeInterval = 120
    private let connect: @Sendable () throws -> any JSONMessageTransport
    private let accountFingerprint: String?

    init(accountFingerprint: String? = nil,
         connect: @escaping @Sendable () throws -> any JSONMessageTransport) {
        self.connect = connect
        self.accountFingerprint = accountFingerprint
    }

    static func webSocket(at url: URL, bearer: String, accountFingerprint: String? = nil) -> Self {
        let relay = URLComponents(url: url, resolvingAgainstBaseURL: false).flatMap { original -> URL? in
            var route = original
            route.path = "/riptide-dictation"
            return route.url
        }
        return Self(accountFingerprint: accountFingerprint) {
            guard let relay else { throw CodexDictationError.unavailable }
            return RemoteWebSocketTransport(url: relay, bearer: bearer)
        }
    }

    public func transcribe(_ audio: Data) async throws -> String {
        guard !audio.isEmpty, audio.count <= Self.maximumAudioBytes else { throw CodexDictationError.invalidAudio }
        let request = Request(audio: audio, accountFingerprint: accountFingerprint)
        do {
            let frame = try await exchangeDictation(request, timeout: .seconds(40), connect: connect)
            guard let reply = try? JSONDecoder().decode(Reply.self, from: frame) else {
                throw CodexDictationError.invalidResponse
            }
            if let error = reply.error { throw error.failure }
            guard let text = reply.text?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw CodexDictationError.invalidResponse
            }
            guard !text.isEmpty else { throw CodexDictationError.noSpeech }
            return text
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CodexDictationError {
            throw error
        } catch {
            throw CodexDictationError.connectionClosed
        }
    }

    private struct Request: Encodable, Sendable {
        let audio: Data
        let accountFingerprint: String?
    }

    private struct Reply: Decodable {
        let text: String?
        let error: Rejection?
    }

    private enum Rejection: String, Decodable {
        case disabled, invalidAudio, signIn, accountChanged, serviceUnavailable, noSpeech

        var failure: CodexDictationError {
            switch self {
            case .disabled: .unavailable
            case .invalidAudio: .invalidAudio
            case .signIn: .signIn
            case .accountChanged: .accountChanged
            case .serviceUnavailable: .serviceUnavailable
            case .noSpeech: .noSpeech
            }
        }
    }
}

func exchangeDictation<Request: Encodable & Sendable>(
    _ request: Request, timeout: Duration, connect: @escaping @Sendable () throws -> any JSONMessageTransport
) async throws -> Data {
    try Task.checkCancellation()
    return try await withThrowingTaskGroup(of: Data.self) { group in
        group.addTask {
            let transport = try connect()
            do {
                try await transport.send(JSONEncoder().encode(request))
                var frames = transport.incoming.makeAsyncIterator()
                guard let frame = try await frames.next() else { throw CodexDictationError.connectionClosed }
                await transport.close()
                return frame
            } catch {
                await transport.close()
                throw error
            }
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw CodexDictationError.timedOut
        }
        defer { group.cancelAll() }
        guard let frame = try await group.next() else { throw CodexDictationError.connectionClosed }
        try Task.checkCancellation()
        return frame
    }
}
