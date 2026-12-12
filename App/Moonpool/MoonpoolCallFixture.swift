#if DEBUG && targetEnvironment(simulator)
import AVFAudio
import SwiftUI

/// Renders the real call surface in UI tests without starting CallKit or a peer connection.
@MainActor @Observable
final class MoonpoolCallFixture: VoiceCallControls {
    let agentID: String
    let name: String

    init(agentID: String, name: String) {
        self.agentID = agentID
        self.name = name
    }

    let connectedAt: Date? = .now.addingTimeInterval(-12)
    var finished = false
    var displayStatus: String { finished ? "Call ended" : muted ? "Microphone off" : "Connected" }
    let isThinking = ProcessInfo.processInfo.environment["RIPTIDE_MOONPOOL_THINKING"] == "1"
    var muted = false
    let canMute = true
    var audioRoute = VoiceCallAudioRoute()
    let audioControlsEnabled = true
    let liveCaption: String? = "I’ve put the three sketches in your draft."

    func remoteAudioLevel() async -> Float { 0 }
    func toggleMute() { muted.toggle() }
    func refreshAudioRoute() {}
    func setAudioOutput(speaker: Bool, input: AVAudioSessionPortDescription?) {
        audioRoute = VoiceCallAudioRoute(name: speaker ? "Speaker" : "iPhone",
                                         port: speaker ? .builtInSpeaker : .builtInReceiver)
    }
    func requestEnd() { finished = true }
}
#endif
