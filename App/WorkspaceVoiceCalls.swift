import AVFAudio
import Observation
import RiptideCore
import SwiftUI

struct ChatCallRecord: Codable, Identifiable {
    enum Anchor: Codable, Equatable {
        case codexMessage(turn: String?, after: String?)
        case acpMessages(Int)
    }

    let id: UUID
    let chat: WorkspaceChatID
    let anchor: Anchor
    let endedAt: Date
    let duration: TimeInterval
    var transcript: [VoiceTranscriptLine]

    var durationLabel: String {
        Duration.seconds(max(0, duration)).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

@MainActor
@Observable
final class WorkspaceVoiceCalls {
    enum Call: Identifiable {
        case codex(CodexVoiceCallModel)
        case native(NativeAgentCall)

        var id: UUID {
            switch self {
            case .codex(let call): call.id
            case .native(let call): call.id
            }
        }

        var chat: WorkspaceChatID? {
            switch self {
            case .codex(let call): call.locator
            case .native(let call): call.locator
            }
        }

        var name: String {
            switch self {
            case .codex(let call): call.name
            case .native(let call): call.name
            }
        }

        @MainActor var connectedAt: Date? {
            switch self {
            case .codex(let call): call.connectedAt
            case .native(let call): call.connectedAt
            }
        }

        @MainActor var finished: Bool {
            switch self {
            case .codex(let call): call.finished
            case .native(let call): call.finished
            }
        }

        @MainActor func end() {
            switch self {
            case .codex(let call): call.requestEnd()
            case .native(let call): call.requestEnd()
            }
        }
    }

    private let defaults: UserDefaults
    private let alerts: WorkspaceAlerts
    private let file: URL
    private var records: [ChatCallRecord]
    private var voices: [String: String]
    private var harnessVoices: [String: String]
    private var defaultHarnessVoices: [String: String]
    private(set) var active: Call?
    private var expanded = false
    private var closingCodex = false
    @ObservationIgnored private var forgotten = Set<String>()
    private(set) var saveFailure: WorkspaceChatID?

    var presentation: Call? {
        get { expanded ? active : nil }
        set {
            if newValue == nil {
                expanded = false
                if active?.finished == true { active = nil }
            }
        }
    }

    init(defaults: UserDefaults, namespace: UUID?, alerts: WorkspaceAlerts) {
        self.defaults = defaults
        self.alerts = alerts
        let directory = URL.applicationSupportDirectory.appending(path: "RiptideCalls", directoryHint: .isDirectory)
        file = directory.appending(path: namespace?.uuidString ?? "history").appendingPathExtension("json")
        records = (try? JSONDecoder().decode([ChatCallRecord].self, from: Data(contentsOf: file))) ?? []
        voices = defaults.dictionary(forKey: "voice.preferences") as? [String: String] ?? [:]
        harnessVoices = defaults.dictionary(forKey: "voice.preferences.harnesses.v1") as? [String: String] ?? [:]
        defaultHarnessVoices = defaults.dictionary(forKey: "voice.preferences.defaults.v1") as? [String: String] ?? [:]
    }

    func canOpen(chat: WorkspaceChatID? = nil) -> Bool {
        !closingCodex && (active == nil || (chat != nil && active?.chat == chat))
    }

    func present(_ call: Call) {
        guard !closingCodex else { return }
        guard active == nil else {
            if active?.chat == call.chat { expanded = true }
            return
        }
        active = call
        expanded = true
        if let chat = call.chat { alerts.beginCall(call.id, chat: chat) }
        Task {
            switch call {
            case .codex(let model): await model.run()
            case .native(let model): await model.run()
            }
        }
    }

    func resume() { if active != nil { expanded = true } }

    func setClosingCodex(_ closing: Bool) { closingCodex = closing }

    func finished(_ id: UUID, dismiss: Bool) {
        guard active?.id == id else { return }
        alerts.endCall(id)
        if dismiss || !expanded { presentation = nil }
    }

    func records(in chat: WorkspaceChatID?) -> [ChatCallRecord] {
        guard let chat else { return [] }
        return records.filter { $0.chat == chat }
    }

    func save(_ record: ChatCallRecord) {
        guard !forgotten.contains(record.chat.workspace) else { return }
        if let index = records.firstIndex(where: { $0.id == record.id }) { records[index] = record }
        else { records.append(record) }
        persist(chat: record.chat)
    }

    func defaultVoice(for harness: VoiceHarness) -> String {
        defaultHarnessVoices[harness.rawValue] ?? ""
    }

    func explicitVoice(for workspace: String, harness: VoiceHarness = .codex) -> String {
        if let stored = harnessVoices[Self.voiceKey(workspace: workspace, harness: harness)] {
            return stored
        }
        return harness == .codex ? (voices[workspace] ?? "") : ""
    }

    func voice(for workspace: String, harness: VoiceHarness = .codex) -> String {
        let explicit = explicitVoice(for: workspace, harness: harness)
        if !explicit.isEmpty { return explicit }
        return defaultVoice(for: harness)
    }

    func setVoice(_ voice: String, for workspace: String, harness: VoiceHarness = .codex) {
        let key = Self.voiceKey(workspace: workspace, harness: harness)
        harnessVoices[key] = voice.isEmpty ? nil : voice
        defaults.set(harnessVoices, forKey: "voice.preferences.harnesses.v1")
        if harness == .codex {
            voices[workspace] = voice.isEmpty ? nil : voice
            defaults.set(voices, forKey: "voice.preferences")
        }
    }

    func setDefaultVoice(_ voice: String, for harness: VoiceHarness, clearingOverrides: Bool = true) {
        defaultHarnessVoices[harness.rawValue] = voice.isEmpty ? nil : voice
        defaults.set(defaultHarnessVoices, forKey: "voice.preferences.defaults.v1")
        if clearingOverrides {
            let suffix = "::\(harness.rawValue)"
            var changedHarness = false
            for key in Array(harnessVoices.keys) where key.hasSuffix(suffix) {
                harnessVoices.removeValue(forKey: key)
                changedHarness = true
            }
            if changedHarness {
                defaults.set(harnessVoices, forKey: "voice.preferences.harnesses.v1")
            }
            if harness == .codex && !voices.isEmpty {
                voices.removeAll()
                defaults.set(voices, forKey: "voice.preferences")
            }
        }
    }

    func forget(_ workspace: String) {
        forgotten.insert(workspace)
        if active?.chat?.workspace == workspace { active?.end() }
        records.removeAll { $0.chat.workspace == workspace }
        persist(chat: nil)
        for harness in VoiceHarness.allCases {
            setVoice("", for: workspace, harness: harness)
        }
    }

    private static func voiceKey(workspace: String, harness: VoiceHarness) -> String {
        "\(workspace)::\(harness.rawValue)"
    }

    private func persist(chat: WorkspaceChatID?) {
        do {
            var directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try directory.setResourceValues(attributes)
            try JSONEncoder().encode(records).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            saveFailure = nil
        } catch {
            saveFailure = chat
        }
    }
}

struct VoiceCallBar: View {
    let call: WorkspaceVoiceCalls.Call
    let resume: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: resume) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .foregroundStyle(ChatTheme.sidebarAccent)
                    Text(call.name).lineLimit(1)
                    if let connectedAt = call.connectedAt {
                        Text(connectedAt, style: .timer).monospacedDigit()
                    } else {
                        Text("Connecting…")
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.caption.weight(.semibold))
                }
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Return to call with \(call.name)")
            .accessibilityIdentifier("resume-voice-call")
            Button("End call", systemImage: "phone.down.fill") { call.end() }
                .labelStyle(.iconOnly)
                .foregroundStyle(.red)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("end-minimized-call")
        }
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .background(.regularMaterial)
    }
}

struct ChatCallReceipt: View {
    let record: ChatCallRecord

    var body: some View {
        if record.transcript.isEmpty {
            header
        } else {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(record.transcript.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(line.role == .user ? "You" : "Agent")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(verbatim: line.text).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12)
                .font(.subheadline)
                .accessibilityIdentifier("call-transcript")
            } label: { header }
            .accessibilityHint("Show call transcript")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("Call ended", systemImage: "phone.down")
                .font(.subheadline.weight(.medium))
            Spacer()
            Text(record.durationLabel)
                .monospacedDigit()
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-call-ended")
    }
}

extension Duration {
    var secondsValue: TimeInterval {
        TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
}

@MainActor
@discardableResult
func finishVoiceInBackground(_ finish: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    let application = UIApplication.shared
    var background = UIBackgroundTaskIdentifier.invalid
    let end = {
        guard background != .invalid else { return }
        application.endBackgroundTask(background)
        background = .invalid
    }
    background = application.beginBackgroundTask(withName: "Save voice call", expirationHandler: end)
    return Task {
        defer { end() }
        await finish()
    }
}
