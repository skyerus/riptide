import AVFAudio
import Foundation
@preconcurrency import WebRTC

struct VoiceCallAudioRoute {
    var name = "iPhone"
    var port: AVAudioSession.Port? = .builtInReceiver
    var externalInputs: [AVAudioSessionPortDescription] = []

    var onSpeaker: Bool { port == .builtInSpeaker }

    var symbol: String {
        switch port {
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headphones: "headphones"
        default: onSpeaker ? "speaker.wave.2.fill" : "speaker.wave.2"
        }
    }

    @MainActor
    static func current() -> Self {
        let session = AVAudioSession.sharedInstance()
        let output = session.currentRoute.outputs.first
        let name = output?.portType == .builtInReceiver ? "iPhone" : output?.portName ?? "iPhone"
        let externalInputs = (session.availableInputs ?? []).filter { $0.portType != .builtInMic }
        return Self(name: name, port: output?.portType, externalInputs: externalInputs)
    }
}

@MainActor
final class CodexVoiceMedia: NSObject {
    enum State: Sendable {
        case connected, interrupted, failed
    }

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let audio = RTCAudioSessionConfiguration.webRTC()
        audio.categoryOptions.insert(.defaultToSpeaker)
        RTCAudioSessionConfiguration.setWebRTC(audio)
        return RTCPeerConnectionFactory()
    }()

    private var peer: RTCPeerConnection?
    private var disconnectDeadline: Task<Void, Never>?
    private var gatheringContinuation: CheckedContinuation<Void, Never>?
    private var microphone: RTCAudioTrack?
    private var playbackAllowed: Bool?
    private var channel: RTCDataChannel?
    private var audioDisabled = false
    private var previousAudioConfiguration: RTCAudioSessionConfiguration?
    private let onState: @MainActor (State) -> Void
    private let onData: (@MainActor (Data) -> Void)?

    init(onState: @escaping @MainActor (State) -> Void, onData: (@MainActor (Data) -> Void)? = nil) {
        self.onState = onState
        self.onData = onData
    }

    /// The inbound WebRTC meter drives only the visible call scene. No audio is copied or retained.
    func remoteAudioLevel() async -> Float {
        guard !audioDisabled, playbackAllowed != false, let peer else { return 0 }
        return await withCheckedContinuation { continuation in
            peer.statistics { report in
                let levels = report.statistics.values.compactMap { stat -> Float? in
                    guard stat.type == "inbound-rtp", stat.values["kind"] as? String == "audio" else { return nil }
                    return (stat.values["audioLevel"] as? NSNumber)?.floatValue
                }
                continuation.resume(returning: levels.max() ?? 0)
            }
        }
    }

    func prepareSystemAudio() throws {
        _ = Self.factory
        let session = RTCAudioSession.sharedInstance()
        let configuration = RTCAudioSessionConfiguration()
        configuration.categoryOptions = [.allowBluetoothHFP]
        configuration.mode = AVAudioSession.Mode.voiceChat.rawValue

        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: configuration.categoryOptions)
        previousAudioConfiguration = RTCAudioSessionConfiguration.webRTC()
        RTCAudioSessionConfiguration.setWebRTC(configuration)
        session.useManualAudio = true
        session.isAudioEnabled = false
    }

    static func systemAudioActivated(_ audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
    }

    static func systemAudioDeactivated(_ audioSession: AVAudioSession) {
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
    }

    func setSystemAudioEnabled(_ enabled: Bool) {
        guard previousAudioConfiguration != nil else { return }
        RTCAudioSession.sharedInstance().isAudioEnabled = enabled
    }

    func selectSystemAudioOutput(speaker: Bool, input: AVAudioSessionPortDescription?) throws {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        let audioSession = AVAudioSession.sharedInstance()
        let destination = speaker ? nil : input ?? audioSession.availableInputs?.first { $0.portType == .builtInMic }
        try audioSession.overrideOutputAudioPort(.none)
        try audioSession.setPreferredInput(destination)
        if speaker { try audioSession.overrideOutputAudioPort(.speaker) }
    }

    func preparePreviewAudio() throws {
        _ = Self.factory
        let session = RTCAudioSession.sharedInstance()
        let configuration = RTCAudioSessionConfiguration()
        configuration.category = AVAudioSession.Category.playback.rawValue
        configuration.categoryOptions = []
        configuration.mode = AVAudioSession.Mode.default.rawValue

        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default, options: [])
        try audioSession.setActive(true)
        previousAudioConfiguration = RTCAudioSessionConfiguration.webRTC()
        RTCAudioSessionConfiguration.setWebRTC(configuration)
        session.useManualAudio = false
        session.isAudioEnabled = true
    }

    func previewOffer() async throws -> String {
        try preparePreviewAudio()
        return try await offer(listenOnly: true, dataChannel: false, disableAudio: false)
    }

    func offer(listenOnly: Bool, dataChannel: Bool = true, disableAudio: Bool = true) async throws -> String {
        if listenOnly && disableAudio {
            let session = RTCAudioSession.sharedInstance()
            session.useManualAudio = true
            session.isAudioEnabled = false
            audioDisabled = true
        }
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.bundlePolicy = .maxBundle
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = Self.factory.peerConnection(with: configuration, constraints: constraints, delegate: self) else {
            throw VoiceMediaError.setup
        }
        self.peer = peer
        let audio = RTCRtpTransceiverInit()
        audio.direction = listenOnly ? .recvOnly : .sendRecv
        if listenOnly {
            guard peer.addTransceiver(of: .audio, init: audio) != nil else { throw VoiceMediaError.setup }
        } else {
            let track = Self.factory.audioTrack(withTrackId: "riptide-voice")
            track.isEnabled = false
            guard peer.addTransceiver(with: track, init: audio) != nil else { throw VoiceMediaError.setup }
            microphone = track
        }
        if dataChannel {
            channel = peer.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
            guard channel != nil else { throw VoiceMediaError.setup }
            if onData != nil { channel?.delegate = self }
        }
        let offer = try await peer.offer(for: constraints)
        try await peer.setLocalDescription(offer)
        if peer.iceGatheringState != .complete {
            let timeout = Task { @MainActor [weak self] in
                // Return promptly once local host candidates are gathered instead of waiting up to 5s on slow interfaces.
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                if self?.peer?.localDescription?.sdp.contains("a=candidate:") != true {
                    try? await Task.sleep(for: .seconds(4))
                }
                guard !Task.isCancelled else { return }
                self?.resumeGathering()
            }
            defer { timeout.cancel() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard self.peer === peer, peer.iceGatheringState != .complete else {
                        continuation.resume()
                        return
                    }
                    self.gatheringContinuation = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.resumeGathering() }
            }
        }
        try Task.checkCancellation()
        if let sdp = peer.localDescription?.sdp,
           peer.iceGatheringState == .complete || sdp.contains("a=candidate:") {
            return sdp
        }
        throw VoiceMediaError.network
    }

    private func resumeGathering() {
        gatheringContinuation?.resume()
        gatheringContinuation = nil
    }

    func accept(_ answer: String) async throws {
        guard let peer, peer.remoteDescription == nil else { throw VoiceMediaError.setup }
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        applyPlaybackAllowance()
    }

    func setMuted(_ muted: Bool) { microphone?.isEnabled = !muted }

    func setPlaybackAllowed(_ allowed: Bool) {
        playbackAllowed = allowed
        applyPlaybackAllowance()
    }

    private func applyPlaybackAllowance() {
        guard let playbackAllowed else { return }
        for receiver in peer?.receivers ?? [] {
            (receiver.track as? RTCAudioTrack)?.source.volume = playbackAllowed ? 1 : 0
        }
    }

    func send(_ data: Data) {
        guard let channel, channel.readyState == .open, channel.bufferedAmount < 128 * 1024 else { return }
        _ = channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func close() {
        disconnectDeadline?.cancel()
        disconnectDeadline = nil
        resumeGathering()
        setMuted(true)
        channel?.close()
        peer?.close()
        channel = nil
        peer = nil
        microphone = nil
        if audioDisabled {
            RTCAudioSession.sharedInstance().useManualAudio = false
            audioDisabled = false
        }
        if let previousAudioConfiguration {
            let session = RTCAudioSession.sharedInstance()
            session.isAudioEnabled = false
            session.useManualAudio = false
            RTCAudioSessionConfiguration.setWebRTC(previousAudioConfiguration)
            self.previousAudioConfiguration = nil
        }
    }

}

extension CodexVoiceMedia: RTCDataChannelDelegate {
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        guard dataChannel.readyState == .closed else { return }
        Task { @MainActor [weak self] in self?.onState(.interrupted) }
    }

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let payload = buffer.data
        guard !buffer.isBinary, payload.count <= 64 * 1024 else { return }
        Task { @MainActor [weak self] in self?.onData?(payload) }
    }
}

extension CodexVoiceMedia: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let state: State
        switch newState {
        case .connected: state = .connected
        case .disconnected: state = .interrupted
        case .failed, .closed: state = .failed
        default: return
        }
        Task { @MainActor [weak self] in self?.reportPeerState(state) }
    }

    private func reportPeerState(_ state: State) {
        guard peer != nil else { return }
        disconnectDeadline?.cancel()
        disconnectDeadline = nil
        if state == .interrupted {
            // ICE can briefly disconnect during a network handoff while the call is still active.
            disconnectDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                self?.onState(.interrupted)
            }
        } else {
            onState(state)
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        guard newState == .complete else { return }
        Task { @MainActor [weak self] in self?.resumeGathering() }
    }
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        Task { @MainActor [weak self] in self?.applyPlaybackAllowance() }
    }
}

enum VoiceMediaError: LocalizedError {
    case setup, network, microphoneDenied, callInProgress

    var errorDescription: String? {
        switch self {
        case .setup: "The phone couldn’t start voice audio."
        case .network: "The voice connection couldn’t reach Codex."
        case .microphoneDenied: "Allow microphone access in Settings to make a voice call."
        case .callInProgress: "End the current Riptide call before starting another."
        }
    }
}
