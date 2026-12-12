import CryptoKit
import Foundation
import Testing
@testable import RiptideCore

struct NativeVoiceTests {
    @Test func chatReplyPlaybackWaitsForTheSpeakableAppendAndStopsOnInterruption() {
        var playback = VoiceReplyPlayback()
        func event(_ value: String) -> Data { Data(value.utf8) }
        let userStarts = event(#"{"type":"turn.created","turn":{"role":"user"}}"#)
        let earlyReply = event(#"{"type":"turn.done","turn":{"role":"assistant","end_ms":400}}"#)
        let chatReplyArrives = event(#"{"type":"session.context.appended","end_ms":600}"#)
        let chatReplyStarts = event(#"{"type":"turn.created","turn":{"role":"assistant","start_ms":600}}"#)
        let chatReplyEnds = event(#"{"type":"turn.done","turn":{"role":"assistant","end_ms":2000}}"#)

        #expect(playback.accept(userStarts) == .stop)
        #expect(playback.accept(earlyReply) == nil)
        #expect(playback.accept(chatReplyArrives) == nil)
        #expect(playback.accept(earlyReply) == nil)
        #expect(playback.accept(chatReplyStarts) == .play)
        #expect(playback.accept(chatReplyEnds) == .finish)
        #expect(playback.accept(chatReplyArrives) == nil)
        #expect(playback.accept(chatReplyStarts) == .play)
        #expect(playback.accept(userStarts) == .stop)
        #expect(playback.accept(chatReplyEnds) == nil)
    }

    @Test func nativeCallTranscriptKeepsThePlayedPortionOfAMergedVoiceTurn() {
        var playback = VoiceReplyPlayback()
        for frame in [
            #"{"type":"turn.done","turn":{"role":"user","id":"question","transcript":"What did we decide?"}}"#,
            #"{"type":"output_transcript.added","item":{"text":"I don't have the context.","end_ms":500}}"#,
            #"{"type":"session.context.appended","end_ms":600}"#,
            #"{"type":"output_transcript.added","item":{"text":" the context."},"start_ms":400,"end_ms":600}"#,
            #"{"type":"output_transcript.added","item":{"text":" We chose"},"start_ms":600,"end_ms":800}"#,
            #"{"type":"output_transcript.added","item":{"text":" Friday."},"start_ms":800,"end_ms":1000}"#,
            #"{"type":"turn.done","turn":{"role":"assistant","id":"answer","start_ms":300,"end_ms":1200,"transcript":"I don't have the context. We chose Friday."}}"#,
        ] {
            _ = playback.accept(Data(frame.utf8))
        }
        #expect(playback.latestCaption == "We chose Friday.")
        #expect(playback.lines == [.init(role: .user, text: "What did we decide?"),
                                   .init(role: .assistant, text: "We chose Friday.")])
    }

    @Test func antigravityDictationUsesTheSavedChatAndReturnsAnUnsentDraft() async throws {
        let recording = Data("fixture recording".utf8)
        let relay = AntigravityDictation(sessionID: "existing-hermes-chat") {
            ScriptedTransport { request in
                #expect(request["sessionId"] == "existing-hermes-chat")
                #expect(request["audio"] == .string(recording.base64EncodedString()))
                #expect(request["accountFingerprint"] == nil)
                return [["text": "  Keep this draft.\n"]]
            }
        }
        #expect(try await relay.transcribe(recording) == "Keep this draft.")
    }

    @Test func hermesUsesNativeHTTPAndSeedsOnlyBoundChatHistory() async throws {
        let profile = try #require(NativeVoiceProfile(kind: .hermes, address: "https://hermes.example", hermesProfile: "test"))
        let token = String(repeating: "h", count: 48)
        let exchange: @Sendable (URLRequest) async throws -> Data = { request in
            #expect(request.url?.host == "hermes.example")
            #expect(request.url?.query == "profile=test")
            #expect(request.value(forHTTPHeaderField: "X-Hermes-Session-Token") == token)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            if request.url?.path == "/api/audio/voice-live/status" {
                #expect(request.httpMethod == "GET")
                return Data(#"{"ok":true,"mode":"gpt-live","available":true}"#.utf8)
            }
            #expect(request.url?.path == "/api/audio/voice-live/session")
            #expect(request.httpMethod == "POST")
            let payload = try JSONDecoder().decode(JSON.self, from: #require(request.httpBody))
            #expect(payload["sdp"] == "v=0\r\n")
            #expect(payload["history"]?.array?.count == 2)
            #expect(payload["history"]?.array?.last?["content"]?.array?.first?["type"] == "output_text")
            return Data(#"{"ok":true,"transport":{"type":"webrtc","sdp":"v=0 answer"}}"#.utf8)
        }
        let client = try #require(HermesLiveVoice(profile: profile, token: token, request: exchange))
        try await client.checkAvailability()
        #expect(try await client.answer(offer: "v=0\r\n", history: [
            HermesVoiceLine(role: .user, text: "Question"), HermesVoiceLine(role: .assistant, text: "Answer")
        ]) == "v=0 answer")
    }

    @Test func hermesDelegationUsesNewestSpokenInputOnlyAndDoesNotReplayEvents() throws {
        var events = HermesLiveEvents()
        func frame(_ value: String) -> Data { Data(value.utf8) }
        let old = frame(#"{"type":"session.input_transcript.delta","delta":"Earlier question","end_ms":200}"#)
        let provider = frame(#"{"type":"session.output_transcript.delta","delta":"Do not send me as a prompt."}"#)
        let new = frame(#"{"type":"session.input_transcript.delta","delta":"Check the status","start_ms":3000}"#)
        let request = frame(#"{"type":"session.delegation.created","delegation":{"id":"ask-1"}}"#)
        #expect(events.accept(old, listening: true) == nil)
        #expect(events.accept(provider, listening: true) == nil)
        #expect(events.accept(new, listening: false) == nil)
        #expect(events.accept(new, listening: true) == nil)
        #expect(events.accept(request, listening: true) == .delegation(id: "ask-1", text: "Check the status"))
        #expect(events.accept(request, listening: true) == nil)
        let commentary = try #require(HermesLiveEvents.commentary("It finished.", delegationID: "ask-1").first)
        let message = try JSONDecoder().decode(JSON.self, from: commentary)
        #expect(message["type"] == "session.commentary.append")
        #expect(message["delegation_id"] == "ask-1")
    }

    @Test func hermesCallTranscriptReplacesDeltasAndKeepsSpeakerOrder() {
        var transcript = VoiceTranscript()
        func frame(_ value: String) -> Data { Data(value.utf8) }
        transcript.acceptHermesMedia(frame(#"{"type":"session.input_transcript.delta","delta":"Check","item_id":"a"}"#), listening: true)
        transcript.acceptHermesMedia(frame(#"{"type":"session.output_transcript.delta","delta":"One moment.","item_id":"b"}"#), listening: true)
        transcript.acceptHermesMedia(frame(#"{"type":"turn.done","turn":{"role":"user","id":"a","transcript":"Check the draft."}}"#), listening: true)
        transcript.acceptHermesMedia(frame(#"{"type":"session.input_transcript.delta","delta":"While muted","item_id":"c"}"#), listening: false)

        #expect(transcript.latestCaption == "One moment.")
        #expect(transcript.lines == [.init(role: .user, text: "Check the draft."),
                                     .init(role: .assistant, text: "One moment.")])
    }

    @Test func hermesWillNotStartABilledVoiceSessionAfterHostSwitchesModes() async throws {
        let profile = try #require(NativeVoiceProfile(kind: .hermes, address: "https://hermes.example"))
        let request: @Sendable (URLRequest) async throws -> Data = { request in
            #expect(request.url?.path == "/api/audio/voice-live/status")
            #expect(request.httpMethod == "GET")
            return Data(#"{"ok":true,"mode":"chained","available":true}"#.utf8)
        }
        let client = try #require(HermesLiveVoice(profile: profile, token: String(repeating: "h", count: 48), request: request))
        await #expect(throws: NativeVoiceError.unavailable) {
            try await client.answer(offer: "v=0\r\n", history: [])
        }
    }

    @Test func openClawOwnsVoiceAndHangsUpOnlyTheBoundChat() async throws {
        let profile = try #require(NativeVoiceProfile(kind: .openClaw, address: "wss://claw.example:7443"))
        let identity = OpenClawDeviceIdentity()
        let token = String(repeating: "d", count: 48)
        let broker = String(repeating: "b", count: 48)
        let wire = try VoiceTestTransport { request in
            let id = try #require(request["id"])
            let params = try #require(request["params"])
            let result: JSON
            var notes: [JSON] = []
            switch request["method"]?.string {
            case "connect":
                #expect(params["auth"]?["token"]?.string == token)
                #expect(params["scopes"] == .array(["operator.talk"]))
                #expect(params["device"]?["nonce"] == "pending")
                let key = try Curve25519.Signing.PrivateKey(rawRepresentation: identity.rawRepresentation).publicKey
                let fingerprint = SHA256.hash(data: key.rawRepresentation).map { String(format: "%02x", $0) }.joined()
                let payload = "v3|\(fingerprint)|cli|cli|operator|operator.talk|10|\(token)|pending|ios|iphone"
                let signature = try #require(params["device"]?["signature"]?.string)
                    .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=="
                let signatureBytes = try #require(Data(base64Encoded: signature))
                #expect(key.isValidSignature(signatureBytes, for: Data(payload.utf8)))
                result = ["type": "hello-ok", "features": ["methods": .array(["talk.client.create"])]]
            case "talk.client.create":
                #expect(params["sessionKey"] == "agent:main:work")
                #expect(params["capabilities"] == .array(["gateway-control-v1"]))
                result = ["transport": "webrtc", "offerUrl": "/plugins/openai/realtime/calls",
                          "clientControl": ["owner": "gateway"], "clientSecret": .string(broker),
                          "voiceSessionId": try #require(params["voiceSessionId"])]
            case "talk.client.close":
                #expect(params["sessionKey"] == "agent:main:work")
                let voiceID = try #require(params["voiceSessionId"]?.string)
                #expect(!voiceID.isEmpty)
                func speech(session: String, type: String, text: String) -> JSON {
                    ["type": "event", "event": "talk.event", "payload": [
                        "voiceSessionId": .string(session), "talkEvent": [
                            "type": .string(type), "turnId": "voice-turn",
                            "payload": ["role": "user", "text": .string(text)]
                        ]
                    ]]
                }
                notes = [
                    speech(session: "wrong-call", type: "transcript.done", text: "Private speech"),
                    speech(session: voiceID, type: "transcript.delta", text: "Check"),
                    speech(session: voiceID, type: "transcript.done", text: "Check the draft."),
                    speech(session: voiceID, type: "output.text.done", text: "I’ll reply in chat."),
                ]
                result = [:]
            default:
                Issue.record("Unexpected OpenClaw method")
                result = [:]
            }
            return notes + [["type": "res", "id": id, "ok": .boolean(true), "payload": result]]
        }
        let client = OpenClawTalk(profile: profile, token: token, identity: identity, transport: wire) { request in
            #expect(request.url?.absoluteString == "https://claw.example:7443/plugins/openai/realtime/calls")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(broker)")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/sdp")
            #expect(request.httpBody == Data("v=0\r\n".utf8))
            return Data("v=0 answer".utf8)
        }
        try await client.start(offer: "v=0\r\n", sessionKey: "agent:main:work")
        var events = client.events.makeAsyncIterator()
        #expect(try await events.next() == "v=0 answer")
        #expect(await client.end() == [.init(role: .user, text: "Check the draft."),
                                       .init(role: .assistant, text: "I’ll reply in chat.")])
    }

    @Test func voiceEndpointCannotDowngradeTLSOrHideCredentialsInURL() {
        #expect(NativeVoiceProfile(kind: .hermes, address: "http://host.example") == nil)
        #expect(NativeVoiceProfile(kind: .hermes, address: "https://user:password@host.example") == nil)
        #expect(NativeVoiceProfile(kind: .openClaw, address: "wss://host.example?token=bad") == nil)
        #expect(NativeVoiceProfile(kind: .openClaw, address: "wss://host.example") != nil)
    }

    @Test func voiceCatalogResolvesCodexAndAntigravityMetadataAndPreservesHostExtras() {
        #expect(VoiceHarness.forRuntime("antigravity_acp") == .antigravity)
        #expect(VoiceHarness.forRuntime("codex_app_server") == .codex)
        #expect(VoiceHarness.forRuntime(nil) == .codex)

        let codex = VoiceCatalog.resolve(wireVoices: ["vale", "arbor", "marin", "cove"], for: .codex)
        #expect(codex.map(\.id) == ["arbor", "cove", "vale", "marin"])
        #expect(codex[0].description == "Easygoing and versatile")
        #expect(codex[1].isDefault == true)
        #expect(codex[3].name == "Marin")

        let agy = VoiceCatalog.resolve(wireVoices: ["Tari", "Arlo", "Fola"], for: .antigravity)
        #expect(agy.map(\.id) == ["Fola", "Arlo", "Tari"])
        #expect(agy[0].isDefault == true)
        #expect(agy[0].description == "Clear and friendly")
    }

    @Test func sshTalkReadsVoiceCatalogPreviewCapabilityAndRunsPreview() async throws {
        let talk = HermesSSHTalk {
            ScriptedTransport { request in
                switch request["operation"]?.string {
                case "status":
                    return [["ok": .boolean(true), "voices": .array(["Fola", "Arlo"]), "preview": .boolean(true)]]
                case "preview":
                    #expect(request["voice"] == "Arlo")
                    #expect(request["sdp"] == "v=0\r\n")
                    return [["ok": .boolean(true), "sdp": "v=0 preview-answer\r\n"]]
                case "events":
                    return [["ok": .boolean(true), "cursor": .integer(1),
                             "events": .array([["sequence": .integer(1), "type": "result"]])]]
                default:
                    Issue.record("Unexpected SSH talk operation")
                    return []
                }
            }
        }
        let catalog = try await talk.voiceCatalog()
        #expect(catalog == VoiceRouteCatalog(voices: ["Fola", "Arlo"], supportsPreview: true))
        let answer = try await talk.preview(offer: "v=0\r\n", voice: "Arlo")
        #expect(answer == "v=0 preview-answer\r\n")
        #expect(try await talk.poll() == .result)
        await talk.end()
    }

    @Test func sshTalkStartsDirectlyWithEarlyAnswerAndReceivesReadyActivity() async throws {
        let talk = HermesSSHTalk {
            ScriptedTransport { request in
                switch request["operation"]?.string {
                case "start":
                    #expect(request["sessionID"] == "chat-1")
                    #expect(request["voice"] == "Arlo")
                    #expect(request["earlyAnswer"] == .boolean(true))
                    return [["ok": .boolean(true), "sdp": "v=0 early-answer\r\n", "awaitingReady": .boolean(true)]]
                case "events":
                    return [["ok": .boolean(true), "cursor": .integer(1),
                             "events": .array([["sequence": .integer(1), "type": "ready"]])]]
                default:
                    Issue.record("Expected direct start without extra status roundtrip")
                    return []
                }
            }
        }
        let answer = try await talk.answer(offer: "v=0\r\n", sessionID: "chat-1", voice: "Arlo")
        #expect(answer == "v=0 early-answer\r\n")
        #expect(await talk.awaitsHostReady() == true)
        #expect(try await talk.poll() == .ready)
        await talk.end()
    }
}

private final class VoiceTestTransport: JSONMessageTransport {
    let incoming: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let script: @Sendable (JSON) throws -> [JSON]

    init(script: @escaping @Sendable (JSON) throws -> [JSON]) throws {
        self.script = script
        (incoming, continuation) = AsyncThrowingStream.makeStream()
        continuation.yield(try JSONEncoder().encode(["type": "event", "event": "connect.challenge",
                                                   "payload": ["nonce": "pending", "ts": .integer(10)]] as JSON))
    }

    func send(_ data: Data) async throws {
        let request = try JSONDecoder().decode(JSON.self, from: data)
        for frame in try script(request) { continuation.yield(try JSONEncoder().encode(frame)) }
    }
}
