import Foundation

/// Dictation produced by the official Antigravity CLI for a paired Hermes chat.
public struct AntigravityDictation: Sendable {
    let sessionID: String
    let connect: @Sendable () throws -> any JSONMessageTransport

    public func transcribe(_ audio: Data) async throws -> String {
        guard !audio.isEmpty, audio.count <= CodexDictation.maximumAudioBytes else { throw Failure.invalidAudio }
        do {
            let frame = try await exchangeDictation(Request(audio: audio, sessionId: sessionID),
                                                     timeout: .seconds(180), connect: connect)
            let reply = try JSONDecoder().decode(Reply.self, from: frame)
            if let error = reply.error { throw Failure(rawValue: error) ?? .unavailable }
            guard let draft = reply.text?.trimmingCharacters(in: .whitespacesAndNewlines), !draft.isEmpty else {
                throw Failure.noSpeech
            }
            return draft
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as Failure {
            throw error
        } catch CodexDictationError.timedOut {
            throw Failure.timedOut
        } catch {
            throw Failure.unavailable
        }
    }

    private struct Request: Encodable, Sendable {
        let audio: Data
        let sessionId: String
    }

    private struct Reply: Decodable {
        let text: String?
        let error: String?
    }

    enum Failure: String, LocalizedError {
        case disabled, wrongChat, unavailable, invalidAudio, noSpeech, busy, timedOut

        var errorDescription: String? {
            switch self {
            case .disabled: "Antigravity dictation is unavailable on this paired host."
            case .wrongChat: "Open a Hermes chat using Antigravity before dictating."
            case .unavailable: "Antigravity dictation could not start. Check Google sign-in on the paired host."
            case .invalidAudio: "The recording was empty or too large. Try a shorter recording."
            case .noSpeech: "Antigravity did not return a speech transcript."
            case .busy: "Antigravity is already transcribing a recording on this host."
            case .timedOut: "Antigravity took too long to transcribe this recording."
            }
        }
    }
}
