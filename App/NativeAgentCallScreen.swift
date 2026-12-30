import AVFAudio
import Observation
import RiptideCore
import SwiftUI

@MainActor
protocol VoiceCallControls: AnyObject {
    var name: String { get }
    var connectedAt: Date? { get }
    var finished: Bool { get }
    var displayStatus: String { get }
    var isThinking: Bool { get }
    var muted: Bool { get }
    var canMute: Bool { get }
    var audioRoute: VoiceCallAudioRoute { get }
    var audioControlsEnabled: Bool { get }
    var liveCaption: String? { get }
    func remoteAudioLevel() async -> Float
    func toggleMute()
    func refreshAudioRoute()
    func setAudioOutput(speaker: Bool, input: AVAudioSessionPortDescription?)
    func requestEnd()
}

struct AgentCallScreen<Call: VoiceCallControls, Approvals: View>: View {
    let call: Call
    let agentID: String
    let context: String?
    let accessibilityPrefix: String
    let minimize: () -> Void
    @ViewBuilder let approvals: () -> Approvals
    @State private var showingAudioRoutes = false
    @State private var captions = false
    @State private var energy: Float = 0
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var size

    private var sampling: Bool {
        phase == .active && !call.finished && call.connectedAt != nil && call.audioControlsEnabled
            && MoonpoolClock.shared.motion
    }

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let top = geometry.safeAreaInsets.top
            let compact = height < 470 || size.isAccessibilitySize
            ZStack(alignment: .top) {
                if !compact {
                    MoonpoolScene(layout: .call, agentID: agentID, working: call.isThinking, speech: energy)
                        .frame(height: (height + top) * 0.755)
                        .offset(y: -top)
                }
                VStack(spacing: 0) {
                    header
                    Spacer(minLength: 4)
                    ViewThatFits(in: .vertical) {
                        detail.fixedSize(horizontal: false, vertical: true)
                        ScrollView { detail }
                            .background(ChatTheme.background.opacity(0.95), in: RoundedRectangle(cornerRadius: 24))
                    }
                    .frame(maxWidth: 480, maxHeight: compact ? .infinity : max(100, height * 0.315 - 108),
                           alignment: .top)
                    .padding(.horizontal, 20)
                    controls
                        .padding(.top, 12)
                        .padding(.bottom, height > 620 ? 25 : 6)
                }
                .foregroundStyle(ChatTheme.ink)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ChatTheme.background.ignoresSafeArea())
        .moonpoolColorScheme()
        .onAppear { call.refreshAudioRoute() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            call.refreshAudioRoute()
        }
        .task(id: sampling) {
            guard sampling else { energy = 0; return }
            while !Task.isCancelled {
                let level = await call.remoteAudioLevel()
                guard !Task.isCancelled else { return }
                energy = max(min(sqrt(max(level, 0)) * 1.8, 1), energy * 0.55)
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            }
        }
        .confirmationDialog("Call audio", isPresented: $showingAudioRoutes, titleVisibility: .visible) {
            Button("iPhone") { call.setAudioOutput(speaker: false, input: nil) }
            Button("Speaker") { call.setAudioOutput(speaker: true, input: nil) }
            ForEach(call.audioRoute.externalInputs, id: \.uid) { input in
                Button(input.portName) { call.setAudioOutput(speaker: false, input: input) }
            }
        }
    }

    private var header: some View {
        VStack(spacing: 7) {
            Text(call.name)
                .font(.title.weight(.medium))
                .tracking(-0.6)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            if let connectedAt = call.connectedAt, !call.finished {
                Text(connectedAt, style: .timer)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(ChatTheme.ink.opacity(0.84))
                    .accessibilityIdentifier("\(accessibilityPrefix)-duration")
            }
            if let context {
                Text(context).font(.footnote).lineLimit(1)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 68)
        .padding(.top, 19)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .topLeading) {
            if !call.finished {
                Button(action: minimize) {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .padding(.leading, 16)
                .accessibilityLabel("Minimize call")
                .accessibilityIdentifier("minimize-voice-call")
            }
        }
        .overlay(alignment: .topTrailing) {
            if call.liveCaption != nil, !call.finished {
                Button { captions.toggle() } label: {
                    Image(systemName: captions ? "captions.bubble.fill" : "captions.bubble")
                        .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .padding(.trailing, 16)
                .accessibilityLabel(captions ? "Hide captions" : "Show captions")
                .accessibilityIdentifier("\(accessibilityPrefix)-captions")
            }
        }
        .buttonStyle(.plain)
    }

    private var detail: some View {
        VStack(spacing: 13) {
            if call.connectedAt != nil && !call.finished {
                MoonpoolBars(count: 35, height: 24, energy: max(call.isThinking ? 0.85 : 0.39, energy))
                    .foregroundStyle(ChatTheme.sidebarAccent)
            }
            Text(call.displayStatus)
                .font(.title3)
                .contentTransition(.opacity)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("\(accessibilityPrefix)-status")
            if captions, let caption = call.liveCaption {
                Text(caption)
                    .font(.callout)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(ChatTheme.muted)
            }
            approvals()
        }
        .frame(maxWidth: .infinity)
    }

    private var controls: some View {
        HStack(alignment: .top, spacing: 0) {
            if !call.finished {
                callButton(call.muted ? "Unmute" : "Mute",
                           symbol: call.muted ? "mic.slash.fill" : "mic",
                           active: call.muted, identifier: "mute") { call.toggleMute() }
                    .disabled(!call.canMute)
            }
            callButton(call.finished ? "Done" : "End Call",
                       symbol: call.finished ? "checkmark" : "phone.down.fill",
                       end: !call.finished, identifier: "end") {
                if call.finished { minimize() } else { call.requestEnd() }
            }
            if !call.finished {
                callButton(call.audioRoute.externalInputs.isEmpty ? "Speaker" : "Audio", symbol: call.audioRoute.symbol,
                           active: call.audioRoute.onSpeaker, identifier: "audio") {
                    if call.audioRoute.externalInputs.isEmpty {
                        call.setAudioOutput(speaker: !call.audioRoute.onSpeaker, input: nil)
                    } else {
                        showingAudioRoutes = true
                    }
                }
                .disabled(!call.audioControlsEnabled)
                .accessibilityValue(call.audioRoute.name)
            }
        }
        .frame(maxWidth: 328)
        .padding(.horizontal, 14)
    }

    private func callButton(_ title: String, symbol: String, active: Bool = false, end: Bool = false,
                            identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: end ? 25 : 21, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: end ? 70 : 60, height: end ? 70 : 60)
                    .foregroundStyle(end ? Color.white : active ? ChatTheme.background : ChatTheme.ink)
                    .background {
                        if end {
                            Circle().fill(LinearGradient(colors: [Color(red: 1, green: 0.5, blue: 0.42),
                                                                 Color(red: 0.94, green: 0.29, blue: 0.36)],
                                                         startPoint: .top, endPoint: .bottom))
                        } else if active {
                            Circle().fill(ChatTheme.sidebarAccent)
                        } else {
                            Color.clear.chatGlass(in: Circle())
                        }
                    }
                    .frame(height: 70)
                Text(title).font(.caption.weight(.medium)).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("\(accessibilityPrefix)-\(identifier)")
    }
}

@MainActor
@Observable
final class NativeAgentCall: Identifiable, VoiceCallControls, SystemVoiceCall {
    let id = UUID()
    let name: String
    let model: AgentChatModel
    let chatID: String
    let locator: WorkspaceChatID
    let approvals: () -> AnyView
    private let link: NativeVoiceLink
    private let voice: String?
    @ObservationIgnored private weak var workspace: WorkspaceState?
    @ObservationIgnored private var transcript = VoiceTranscript()
    @ObservationIgnored private let clock = ContinuousClock()
    @ObservationIgnored private var connectedInstant: ContinuousClock.Instant?
    private var status = "Calling…"
    private var talkActivity: HermesTalkVoice.Activity?
    private(set) var connectedAt: Date?
    private(set) var muted = false
    private(set) var finished = false
    private(set) var audioRoute = VoiceCallAudioRoute()
    private var systemAudioActive = false
    private var held = false
    private var peerConnected = false
    private var hostReady = true
    @ObservationIgnored private let ringback = VoiceRingbackTone()
    @ObservationIgnored private var began = false
    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored private var media: CodexVoiceMedia?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var hermesEvents = HermesLiveEvents()
    @ObservationIgnored private var replyPlayback: VoiceReplyPlayback?
    @ObservationIgnored private var playbackTail: Task<Void, Never>?
    private var delegating = false

    private(set) var liveCaption: String?

    func remoteAudioLevel() async -> Float { await media?.remoteAudioLevel() ?? 0 }

    var connected: Bool { connectedAt != nil && !finished }
    var canMute: Bool { connected && !listenOnly }
    var audioControlsEnabled: Bool { systemAudioActive && !held && !finished }

    var isThinking: Bool {
        connected && !held && (listenOnly || systemAudioActive) &&
            (delegating || talkActivity == .working || model.workingChats.contains(chatID))
    }

    var displayStatus: String {
        if connected && held { return "On hold" }
        if connected && !listenOnly && !systemAudioActive { return "Audio paused" }
        if isThinking {
            if case .openClaw = link { return "OpenClaw is working…" }
            return "Hermes is working…"
        }
        if connected && !listenOnly && muted { return "Microphone off" }
        if connected && talkActivity == .listening && !listenOnly { return "Listening" }
        return status
    }

    var listenOnly: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["RIPTIDE_NATIVE_VOICE_CHECK"] == "1"
        #else
        false
        #endif
    }

    init(name: String, model: AgentChatModel, locator: WorkspaceChatID, link: NativeVoiceLink,
         harness: VoiceHarness = .codex, workspace: WorkspaceState, approvals: @escaping () -> AnyView) {
        self.name = name
        self.model = model
        self.locator = locator
        chatID = locator.chat
        self.link = link
        self.workspace = workspace
        self.approvals = approvals
        let selected = workspace.calls.voice(for: locator.workspace, harness: harness)
        if case .hermesTalk(_, let allowsVoiceSelection) = link, allowsVoiceSelection, !selected.isEmpty { voice = selected }
        else { voice = nil }
    }

    func run() async {
        guard !finished, !began else { return }
        began = true
        model.setVoiceConnectionInUse(true)
        var started = false
        defer {
            if !started && !finished {
                finish()
            }
        }
        do {
            try checkCurrent()
            if case .hermesTalk = link,
               model.selected.working || model.selected.configuring || !model.selected.permissions.isEmpty {
                throw ACPError.rejected("Finish the current chat turn before calling Hermes Talk.")
            }
            if !listenOnly {
                guard await AVAudioApplication.requestRecordPermission() else { throw VoiceMediaError.microphoneDenied }
            }
            guard !finished, !Task.isCancelled else { return }
            if listenOnly { try startMedia(systemAudio: false) }
            else { try await NativeCallSystem.shared.start(self) }
            started = true
        } catch {
            if !Task.isCancelled && !finished { finish(error.localizedDescription) }
        }
    }

    func startMedia(systemAudio: Bool) throws {
        let peer = CodexVoiceMedia(onState: { [weak self] state in self?.receive(state) },
                                   onData: { [weak self] data in self?.receiveHermes(data) })
        if systemAudio {
            try peer.prepareSystemAudio()
            ringback.prepare()
        }
        media = peer
        status = "Connecting…"
        startup = Task { await connect(peer) }
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(48))
            guard !Task.isCancelled, let self, !self.connected else { return }
            self.finish("Voice did not connect in time.")
        }
    }

    private func connect(_ peer: CodexVoiceMedia) async {
        do {
            try checkCurrent()
            switch link {
            case .hermes(let hermes):
                let history = model.recentMessages(in: chatID).compactMap { entry -> HermesVoiceLine? in
                    guard case .message(let role, let text) = entry.content else { return nil }
                    return HermesVoiceLine(role: role, text: text)
                }
                let offer = try await peer.offer(listenOnly: listenOnly)
                try checkCurrent()
                let answer = try await hermes.answer(offer: offer, history: history)
                try checkCurrent()
                try await peer.accept(answer)
            case .hermesTalk(let talk, _):
                let offer = try await peer.offer(listenOnly: listenOnly)
                try checkCurrent()
                let answer = try await talk.answer(offer: offer, sessionID: chatID, voice: voice)
                hostReady = !(await talk.awaitsHostReady())
                if await talk.playsOnlyChatReplies() {
                    replyPlayback = VoiceReplyPlayback()
                    peer.setPlaybackAllowed(false)
                }
                try checkCurrent()
                try await peer.accept(answer)
                finalizeAnsweredIfReady()
                while !finished && !Task.isCancelled {
                    let activity = try await talk.poll()
                    if finished || Task.isCancelled { break }
                    try checkCurrent()
                    if let activity {
                        switch activity {
                        case .ready:
                            hostReady = true
                            finalizeAnsweredIfReady()
                        case .listening:
                            talkActivity = activity
                            if connected { status = listenOnly ? "Connected · Microphone off" : "Connected" }
                        case .working:
                            talkActivity = activity
                        case .result:
                            talkActivity = activity
                            if connected {
                                status = "Hermes returned a result"
                                await model.refreshTalkHistory(in: chatID)
                            }
                        }
                    }
                    if hostReady {
                        try await Task.sleep(for: .seconds(1))
                    }
                }
                if !finished && !Task.isCancelled {
                    _ = try? await talk.poll()
                }
            case .openClaw(let claw):
                let session = try await model.openClawVoiceSessionKey(for: chatID)
                let offer = try await peer.offer(listenOnly: listenOnly, dataChannel: false)
                try checkCurrent()
                try await claw.start(offer: offer, sessionKey: session)
                for try await answer in claw.events {
                    try checkCurrent()
                    try await peer.accept(answer)
                }
                finish()
            }
        } catch {
            if !Task.isCancelled && !finished { finish(error.localizedDescription) }
        }
    }

    func toggleMute() {
        guard canMute else { return }
        Task {
            do { try await NativeCallSystem.shared.requestMute(!muted, for: self) }
            catch { if !finished { status = "Couldn’t change microphone mute." } }
        }
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        updateMicrophone()
    }

    func setHeld(_ held: Bool) {
        self.held = held
        updateAudio()
    }

    func setSystemAudioActive(_ active: Bool) {
        systemAudioActive = active
        updateAudio()
        refreshAudioRoute()
    }

    func refreshAudioRoute() {
        guard systemAudioActive else { return }
        audioRoute = VoiceCallAudioRoute.current()
    }

    func setAudioOutput(speaker: Bool, input: AVAudioSessionPortDescription?) {
        guard audioControlsEnabled, let media else { return }
        do { try media.selectSystemAudioOutput(speaker: speaker, input: input) }
        catch { status = "Couldn’t change audio output." }
        refreshAudioRoute()
    }

    func requestEnd() {
        if listenOnly { finish(); return }
        Task {
            do { try await NativeCallSystem.shared.requestEnd(self) }
            catch { finish() }
            if media == nil { finish() }
        }
    }

    func finish(_ message: String? = nil) {
        guard !finished else { return }
        let record = connectedInstant.map { start in
            ChatCallRecord(id: id, chat: locator, anchor: .acpMessages(model.messageCount(in: chatID)),
                           endedAt: .now, duration: start.duration(to: clock.now).secondsValue,
                           transcript: replyPlayback?.lines ?? transcript.lines)
        }
        let startup = self.startup
        self.startup = nil
        finished = true
        muted = true
        ringback.stop()
        status = message ?? "Call ended"
        startup?.cancel()
        model.setVoiceConnectionInUse(false)
        deadline?.cancel()
        playbackTail?.cancel()
        if case .hermes = link { media?.send(HermesLiveEvents.closeFrame()) }
        media?.close()
        media = nil
        if !listenOnly { NativeCallSystem.shared.ended(self, reason: message == nil ? .remoteEnded : .failed) }
        if let record { workspace?.calls.save(record) }
        workspace?.calls.finished(id, dismiss: message == nil)
        switch link {
        case .hermes:
            break
        case .openClaw(let claw):
            finishVoiceInBackground { [weak workspace, model, chatID] in
                let lines = await claw.end()
                if var record {
                    if !lines.isEmpty {
                        record.transcript = lines
                        workspace?.calls.save(record)
                    }
                    await model.refreshTalkHistory(in: chatID)
                }
            }
        case .hermesTalk(let talk, _):
            finishVoiceInBackground { [weak workspace, model, chatID] in
                let lines = await talk.end()
                if var record {
                    if record.transcript.isEmpty && !lines.isEmpty {
                        record.transcript = lines
                        workspace?.calls.save(record)
                    }
                    await model.refreshTalkHistory(in: chatID)
                }
            }
        }
    }

    private func checkCurrent() throws {
        try Task.checkCancellation()
        guard !finished, model.isLoaded(chatID) else { throw NativeVoiceError.expired }
    }

    private func updateAudio() {
        // Keep WebRTC's VoiceProcessingIO disabled while ringing so AVAudioPlayer owns CallKit's audio session
        // cleanly and starts dialing immediately without AudioUnit contention.
        media?.setSystemAudioEnabled(connected && audioControlsEnabled)
        updateMicrophone()
        updateRingback()
    }

    private func updateRingback() {
        let shouldRing = !finished && !listenOnly && !connected && !held && systemAudioActive
        if shouldRing { ringback.start() } else { ringback.stop() }
    }

    private func updateMicrophone() {
        let shouldMute = !connected || muted || !audioControlsEnabled
        if shouldMute { hermesEvents.clearInput() }
        media?.setMuted(shouldMute)
        if case .hermes = link { media?.send(HermesLiveEvents.muteFrame(shouldMute)) }
    }

    private func finalizeAnsweredIfReady() {
        guard !finished, !connected, peerConnected, hostReady else { return }
        ringback.stop()
        connectedAt = Date()
        connectedInstant = clock.now
        status = listenOnly ? "Connected · Microphone off" : "Connected"
        updateAudio()
        if !listenOnly { NativeCallSystem.shared.connected(self) }
        deadline?.cancel()
    }

    private func receive(_ state: CodexVoiceMedia.State) {
        guard !finished else { return }
        switch state {
        case .connected:
            peerConnected = true
            finalizeAnsweredIfReady()
        case .interrupted, .failed:
            finish("Voice connection lost.")
        }
    }

    private func receiveHermes(_ data: Data) {
        guard !finished else { return }
        if let change = replyPlayback?.accept(data) {
            playbackTail?.cancel()
            switch change {
            case .play:
                media?.setPlaybackAllowed(true)
            case .stop:
                media?.setPlaybackAllowed(false)
            case .finish:
                // The data channel can finish the turn before WebRTC plays the buffered audio.
                playbackTail = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    self?.media?.setPlaybackAllowed(false)
                }
            }
        }
        if let replyPlayback {
            liveCaption = replyPlayback.latestCaption
        }
        guard case .hermes = link else { return }
        transcript.acceptHermesMedia(data, listening: connected && audioControlsEnabled && !muted)
        liveCaption = transcript.latestCaption
        switch hermesEvents.accept(data, listening: connected && audioControlsEnabled && !muted) {
        case .closed:
            finish()
        case .delegation(let id, let text):
            guard !delegating, !model.workingChats.contains(chatID) else {
                speak("Hermes is already working in this chat.", id: id)
                return
            }
            delegating = true
            Task { [weak self, model, chatID] in
                do {
                    let reply = try await model.submitHermesVoice(text, in: chatID)
                    self?.speak(reply.isEmpty ? "Hermes finished without a spoken reply." : reply, id: id)
                } catch {
                    self?.speak("Hermes could not complete that request. Check the chat for details.", id: id)
                }
                guard let self, !self.finished else { return }
                self.delegating = false
                self.status = "Connected"
            }
        case nil:
            break
        }
    }

    private func speak(_ reply: String, id: String) {
        guard connected, !finished else { return }
        for frame in HermesLiveEvents.commentary(reply, delegationID: id) { media?.send(frame) }
    }
}
