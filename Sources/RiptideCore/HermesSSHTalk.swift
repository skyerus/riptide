import Foundation

actor HermesSSHTalk: HermesTalkCalling {
    private let connect: @Sendable () -> (any JSONMessageTransport)?
    private var transport: (any JSONMessageTransport)?
    private var started = false
    private var polling = false
    private var closed = false
    private var chatReplyPlayback = false
    private var awaitingHostReady = false
    private var events = HermesTalkEvents()

    init(connect: @escaping @Sendable () -> (any JSONMessageTransport)?) {
        self.connect = connect
    }

    func answer(offer: String, sessionID: String, voice: String?) async throws -> String {
        guard !closed, transport == nil else { throw NativeVoiceError.expired }
        let offer = try NativeVoiceHTTP.checkedSDP(offer)
        try Task.checkCancellation()
        guard let transport = connect() else { throw NativeVoiceError.authentication }
        self.transport = transport
        do {
            var params: [String: JSON] = [
                "operation": "start",
                "sessionID": .string(sessionID),
                "sdp": .string(offer),
                "earlyAnswer": .boolean(true),
            ]
            if let voice, !voice.isEmpty {
                params["voice"] = .string(voice)
            }
            let reply = try await Self.exchange(.object(params), over: transport, timeout: .seconds(44))
            guard !closed else { throw NativeVoiceError.expired }
            let answer = try NativeVoiceHTTP.checkedSDP(reply["sdp"]?.string)
            chatReplyPlayback = reply["playback"] == "chatReplies"
            awaitingHostReady = reply["awaitingReady"] == .boolean(true)
            started = true
            return answer
        } catch {
            await end()
            throw error
        }
    }

    func preview(offer: String, voice: String) async throws -> String {
        guard !closed, transport == nil else { throw NativeVoiceError.expired }
        let offer = try NativeVoiceHTTP.checkedSDP(offer)
        let trimmedVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVoice.isEmpty else { throw NativeVoiceError.invalidReply }
        try Task.checkCancellation()
        guard let transport = connect() else { throw NativeVoiceError.authentication }
        self.transport = transport
        do {
            let reply = try await Self.exchange(
                ["operation": "preview", "voice": .string(trimmedVoice), "sdp": .string(offer)],
                over: transport, timeout: .seconds(40)
            )
            guard !closed else { throw NativeVoiceError.expired }
            let answer = try NativeVoiceHTTP.checkedSDP(reply["sdp"]?.string)
            started = true
            return answer
        } catch {
            await end()
            throw error
        }
    }

    func playsOnlyChatReplies() async -> Bool { chatReplyPlayback }
    func awaitsHostReady() async -> Bool { awaitingHostReady }

    func poll() async throws -> HermesTalkVoice.Activity? {
        guard !closed, started, !polling, let transport else { throw NativeVoiceError.expired }
        polling = true
        defer { polling = false }
        let reply = try await Self.exchange([
            "operation": "events", "after": .integer(events.cursor)
        ], over: transport, timeout: .seconds(12))
        guard !closed else { throw NativeVoiceError.expired }
        return try events.accept(reply)
    }

    func availableVoices() async throws -> [String] {
        try await voiceCatalog().voices
    }

    func voiceCatalog() async throws -> VoiceRouteCatalog {
        guard let transport = connect() else { throw NativeVoiceError.authentication }
        do {
            let catalog = try await Self.catalog(over: transport)
            await transport.close()
            return catalog
        } catch {
            await transport.close()
            throw error
        }
    }

    private static func catalog(over transport: any JSONMessageTransport) async throws -> VoiceRouteCatalog {
        let response = try await exchange(["operation": "status"], over: transport, timeout: .seconds(8))
        let voices = response["voices"]?.array?.compactMap(\.string) ?? []
        let supportsPreview = response["preview"] == .boolean(true)
        return VoiceRouteCatalog(voices: voices, supportsPreview: supportsPreview)
    }

    @discardableResult
    func end() async -> [VoiceTranscriptLine] {
        closed = true
        let transport = transport
        self.transport = nil
        // Closing the call channel releases its host-side Talk binding.
        await transport?.close()
        return events.transcript.lines
    }

    private static func exchange(_ request: JSON, over transport: any JSONMessageTransport,
                                 timeout: Duration) async throws -> JSON {
        try await withThrowingTaskGroup(of: JSON.self) { group in
            group.addTask {
                try await transport.send(JSONEncoder().encode(request))
                var frames = transport.incoming.makeAsyncIterator()
                guard let frame = try await frames.next() else { throw NativeVoiceError.sshTalkUnavailable }
                let reply = try JSONDecoder().decode(JSON.self, from: frame)
                switch reply["error"]?.string {
                case "disabled": throw NativeVoiceError.sshTalkUnavailable
                case "subscription": throw HermesTalkVoiceError.subscriptionRequired
                case "wrongChat": throw HermesTalkVoiceError.wrongChat
                case "googleSignIn": throw NativeVoiceError.antigravityCallSignIn
                case "googleCallConfiguration": throw NativeVoiceError.antigravityCallConfiguration
                case "authentication": throw NativeVoiceError.authentication
                case "unavailable": throw NativeVoiceError.unavailable
                default:
                    guard reply["ok"] == .boolean(true) else { throw NativeVoiceError.invalidReply }
                    return reply
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw NativeVoiceError.timedOut
            }
            defer { group.cancelAll() }
            guard let reply = try await group.next() else { throw NativeVoiceError.expired }
            try Task.checkCancellation()
            return reply
        }
    }
}
