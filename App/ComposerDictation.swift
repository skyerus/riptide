import AVFoundation
import RiptideCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

typealias DictationTranscriber = @Sendable (Data) async throws -> String

struct MessageComposer<Options: View, Actions: View>: View {
    @Binding var focused: Bool
    let prompt: String
    let editorIdentifier: String
    let editorEnabled: Bool
    let chatID: String?
    let canDictate: Bool
    @Binding var draft: String
    @Binding var attachments: [ChatAttachment]
    let acceptsImages: Bool
    let attachmentByteLimit: Int
    let canAttach: Bool
    let privateFileTransfer: PrivateFileTransfer?
    let codexTools: CodexComposerTools?
    let transcribe: DictationTranscriber?
    let dismissKeyboard: () -> Void
    let canSubmit: Bool
    let submitDraft: () -> Void
    let dictationSubmission: ChatComposer.Submission
    let alternative: ComposerAction.Alternative?
    let showsAlternativeMenu: Bool
    let compact: Bool
    var onOpenCitationSource: ((AssistantCitation) -> Void)? = nil
    @ViewBuilder let options: () -> Options
    @ViewBuilder let actions: (_ canSend: Bool) -> Actions

    @Environment(\.scenePhase) private var scenePhase
    @State private var dictation = ComposerDictation()
    @State private var importingAttachments = false
    @State private var clipboard: [NSItemProvider] = []
    @State private var selectedCitation: ComposerSelectedCitation?

    var body: some View {
        let hasDraft = ComposerDraft(text: $draft, files: $attachments, tools: codexTools?.$selected).hasContent
        let canSend = canSubmit && !importingAttachments && hasDraft
        ComposerSurface(focused: focused && !dictation.active, showsOptions: !dictation.active,
                        compact: compact && !dictation.active) {
            if dictation.active {
                recordingDisplay
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ComposerAttachmentStrip(attachments: $attachments)
                        .disabled(!editorEnabled)
                    if let codexTools {
                        CodexComposerToolStrip(selection: codexTools.$selected)
                            .disabled(!canSubmit)
                    }
                    HStack(spacing: 0) {
                        ComposerEditor(text: $draft, focused: $focused, prompt: prompt,
                                       identifier: editorIdentifier, enabled: editorEnabled,
                                       onTapCitation: { selected in
                                           dismissKeyboard()
                                           selectedCitation = selected
                                       }) { providers in
                            if canAttach { clipboard.append(contentsOf: providers) }
                        }
                        .overlay(alignment: .topLeading) {
                            if draft.isEmpty {
                                Text(prompt)
                                    .font(.body)
                                    .foregroundStyle(ChatTheme.muted)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        if showsAlternativeMenu, hasDraft, let alternative {
                            alternative.menu(disabled: !canSend)
                        }
                    }
                }
            }
        } attachment: {
            ComposerAttachmentPicker(attachments: $attachments, isImporting: $importingAttachments,
                                     clipboard: $clipboard, acceptsImages: acceptsImages, byteLimit: attachmentByteLimit,
                                     canAttach: canAttach, privateFileTransfer: privateFileTransfer,
                                     codexTools: canSubmit ? codexTools : nil)
                .id(chatID)
        } options: {
            options()
        } actions: {
            if dictation.active {
                control("Cancel dictation", symbol: "xmark", identifier: "dictation-cancel", action: dictation.cancel)
                if dictation.canFinish, (transcribe != nil || OnDeviceSpeechTranscriber.isAvailable) {
                    control("Stop dictation", symbol: "stop.fill", identifier: "dictation-stop") {
                        dictation.finish(transcribe: transcribe, insert: insert)
                    }
                    let dictatedAlternative = alternative.map { option in
                        ComposerAction.Alternative(submission: option.submission) {
                            finish(transcribe, then: option.action)
                        }
                    }
                    let disabled = !canSubmit || importingAttachments
                    if showsAlternativeMenu, let dictatedAlternative {
                        dictatedAlternative.menu(disabled: disabled)
                    }
                    ComposerAction(dictationSubmission.rawValue, symbol: dictationSubmission.symbol,
                                   disabled: disabled, alternative: dictatedAlternative) {
                        finish(transcribe, then: submitDraft)
                    }
                    .accessibilityIdentifier("dictation-send")
                }
            } else {
                if transcribe != nil || OnDeviceSpeechTranscriber.isAvailable {
                    control("Dictate", symbol: "mic", identifier: "dictation-start", disabled: !canDictate || importingAttachments) {
                        dismissKeyboard()
                        dictation.start()
                    }
                }
                actions(canSend)
            }
        }
        .task(id: dictation.recording) {
            while !Task.isCancelled, dictation.recording {
                if dictation.sample() {
                    dictation.stopRecording()
                    break
                }
                do { try await Task.sleep(for: .milliseconds(90)) } catch { break }
            }
        }
        .onChange(of: chatID) {
            clipboard = []
            selectedCitation = nil
            reset()
        }
        .onChange(of: canDictate) { if !canDictate { reset() } }
        .onChange(of: scenePhase) {
            if scenePhase == .background {
                if dictation.recording {
                    dictation.stopRecording()
                } else if !dictation.canFinish {
                    reset()
                }
            }
        }
        .onDisappear(perform: reset)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if dictation.recording, note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ==
                AVAudioSession.InterruptionType.began.rawValue {
                dictation.stopRecording()
            }
        }
        .alert("Dictation", isPresented: Binding(
            get: { dictation.error != nil },
            set: { if !$0 { dictation.error = nil } }
        )) {
            Button("OK", role: .cancel) { dictation.error = nil }
        } message: {
            Text(dictation.error ?? "")
        }
        .sheet(item: $selectedCitation) { selected in
            AssistantCitationSheet(
                citation: selected.citation,
                onCommentChange: editorEnabled ? { newComment in
                    updateSelectedCitation(selected, comment: newComment)
                } : nil,
                canChangeComment: editorEnabled ? { newComment in
                    canUpdateSelectedCitation(selected, comment: newComment)
                } : nil,
                onOpenSource: onOpenCitationSource,
                onRemove: editorEnabled ? {
                    removeSelectedCitation(selected)
                } : nil
            )
        }
    }

    private func canUpdateSelectedCitation(_ selected: ComposerSelectedCitation, comment: String) -> Bool {
        guard let updated = replacingSelectedCitation(selected, with: selected.citation.withComment(comment).serializedMarkdown) else {
            return true
        }
        return AssistantCitation.draftWithinLimit(updated)
    }

    private func updateSelectedCitation(_ selected: ComposerSelectedCitation, comment: String) {
        let replacement = selected.citation.withComment(comment).serializedMarkdown
        guard let updated = replacingSelectedCitation(selected, with: replacement),
              AssistantCitation.draftWithinLimit(updated) else { return }
        draft = updated
    }

    private func removeSelectedCitation(_ selected: ComposerSelectedCitation) {
        let nsDraft = draft as NSString
        guard selected.rawUTF16Range.location >= 0,
              selected.rawUTF16Range.location + selected.rawUTF16Range.length <= nsDraft.length,
              nsDraft.substring(with: selected.rawUTF16Range) == selected.source else { return }
        var deleteRange = selected.rawUTF16Range
        let afterIndex = deleteRange.location + deleteRange.length
        if afterIndex < nsDraft.length, nsDraft.substring(with: NSRange(location: afterIndex, length: 1)) == " " {
            deleteRange.length += 1
        }
        draft = nsDraft.replacingCharacters(in: deleteRange, with: "")
    }

    private func replacingSelectedCitation(_ selected: ComposerSelectedCitation, with replacement: String) -> String? {
        let nsDraft = draft as NSString
        guard selected.rawUTF16Range.location >= 0,
              selected.rawUTF16Range.location + selected.rawUTF16Range.length <= nsDraft.length,
              nsDraft.substring(with: selected.rawUTF16Range) == selected.source else { return nil }
        return nsDraft.replacingCharacters(in: selected.rawUTF16Range, with: replacement)
    }

    private var recordingDisplay: some View {
        HStack(spacing: 9) {
            if dictation.canFinish {
                Circle()
                    .fill(dictation.recording ? Color.red : ChatTheme.muted)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(dictation.elapsed,
                     format: .time(pattern: dictation.elapsed >= .seconds(3600) ? .hourMinuteSecond : .minuteSecond))
                    .monospacedDigit()
                    .accessibilityHidden(true)
                GeometryReader { geometry in
                    let spacing = 3.0
                    let count = max(1, Int(geometry.size.width / (3 + spacing)))
                    HStack(spacing: spacing) {
                        ForEach(Array(dictation.levels.suffix(count).enumerated()), id: \.offset) { _, level in
                            Capsule()
                                .fill(ChatTheme.sidebarAccent)
                                .frame(width: 3, height: 3 + level * 19)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                }
                .frame(height: 22)
                .accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
                Text(dictation.activeLabel)
                    .lineLimit(1)
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dictation.activeLabel)
        .accessibilityIdentifier("dictation-status")
    }

    private func control(_ title: String, symbol: String, identifier: String, disabled: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "stop.fill" ? 12 : 16, weight: .medium))
                .foregroundStyle(ChatTheme.muted)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private func insert(_ transcript: String) {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = transcript
        } else {
            if draft.last?.isWhitespace == false { draft += " " }
            draft += transcript
        }
    }

    private func finish(_ transcribe: DictationTranscriber?, then action: @escaping () -> Void) {
        dictation.finish(transcribe: transcribe) { transcript in
            insert(transcript)
            action()
        }
    }


    private func reset() {
        dictation.cancel()
        dictation.error = nil
    }
}

@MainActor
@Observable
private final class ComposerDictation {
    private enum Phase { case idle, preparing, recording, recorded, transcribing }
    private var phase: Phase = .idle
    private var task: Task<Void, Never>?
    private var recorder: AVAudioRecorder?
    private var recordingStarted: ContinuousClock.Instant?
    private var recordingURL: URL?
    private var sessionActive = false
    private var idleTimerDisabledByDictation = false

    private var recordingLimit: TimeInterval? {
        if let fixtureLimit = DictationFixture.recordingLimit {
            return fixtureLimit
        }
        return OnDeviceSpeechTranscriber.isAvailable ? nil : CodexDictation.maximumDuration
    }

    var error: String?
    private(set) var levels: [CGFloat] = []
    private(set) var elapsed: Duration = .zero
    var active: Bool { phase != .idle }
    var recording: Bool { phase == .recording }
    var canFinish: Bool { recording || phase == .recorded }
    var activeLabel: String {
        switch phase {
        case .idle: ""
        case .preparing: "Starting microphone…"
        case .recording: "Recording dictation"
        case .recorded: "Recording ready"
        case .transcribing: "Transcribing…"
        }
    }

    func start() {
        guard !active else { return }
        phase = .preparing
        task = Task {
            #if DEBUG
            if DictationFixture.transcribe != nil || DictationFixture.relayAudio != nil {
                beginRecording()
                return
            }
            #endif
            OnDeviceSpeechTranscriber.prewarm()
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled else { return }
            guard allowed else {
                phase = .idle
                error = "Allow microphone access for Riptide in Settings to use dictation."
                return
            }
            do {
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.record, mode: .measurement)
                try audio.setActive(true)
                sessionActive = true
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("riptide-dictation-\(UUID().uuidString).m4a")
                recordingURL = url
                let input = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000
                ])
                recorder = input
                input.isMeteringEnabled = true
                let started = if let limit = recordingLimit {
                    input.record(forDuration: limit)
                } else {
                    input.record()
                }
                guard started else {
                    throw CodexDictationError.invalidAudio
                }
                beginRecording()
            } catch {
                cancel()
                self.error = "Couldn’t start the microphone. Try again."
            }
        }
    }

    private func beginRecording() {
        elapsed = .zero
        levels = Array(repeating: 0, count: 64)
        recordingStarted = .now
        #if canImport(UIKit)
        if !UIApplication.shared.isIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = true
            idleTimerDisabledByDictation = true
        }
        #endif
        phase = .recording
    }

    func sample() -> Bool {
        guard let recordingStarted else { return false }
        elapsed = recordingStarted.duration(to: .now)
        recorder?.updateMeters()
        let power = recorder?.averagePower(forChannel: 0) ?? -32
        levels.removeFirst()
        levels.append(CGFloat(min(1, max(0, (power + 55) / 55))))
        if let limit = recordingLimit, elapsed >= .seconds(limit) {
            return true
        }
        return recorder?.isRecording == false
    }

    func stopRecording() {
        guard recording else { return }
        stopMicrophone()
        phase = .recorded
    }

    func finish(transcribe: DictationTranscriber?, insert: @escaping (String) -> Void) {
        guard canFinish else { return }
        stopRecording()
        let url = recordingURL
        recordingURL = nil
        phase = .transcribing
        task = Task {
            defer { if let url { try? FileManager.default.removeItem(at: url) } }
            do {
                if let url, OnDeviceSpeechTranscriber.isAvailable {
                    do {
                        let transcript = try await OnDeviceSpeechTranscriber.transcribeFile(at: url)
                        guard !Task.isCancelled else { return }
                        insert(transcript)
                        phase = .idle
                        return
                    } catch is CancellationError {
                        return
                    } catch OnDeviceSpeechError.noSpeech {
                        throw OnDeviceSpeechError.noSpeech
                    } catch {
                        // Fall through to remote transcriber if on-device speech cannot run and audio fits the relay.
                        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        if transcribe == nil || fileSize > CodexDictation.maximumAudioBytes {
                            throw error
                        }
                    }
                }
                guard let transcribe else { throw OnDeviceSpeechError.unavailable }
                let audio = try url.map { try Data(contentsOf: $0) } ?? DictationFixture.relayAudio ?? Data()
                try Task.checkCancellation()
                let transcript = try await transcribe(audio)
                guard !Task.isCancelled else { return }
                insert(transcript)
                phase = .idle
            } catch {
                guard !Task.isCancelled else { return }
                phase = .idle
                self.error = error.localizedDescription
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        stopMicrophone()
        if let recordingURL { try? FileManager.default.removeItem(at: recordingURL) }
        recordingURL = nil
        phase = .idle
    }

    private func stopMicrophone() {
        recorder?.stop()
        recorder = nil
        recordingStarted = nil
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
        #if canImport(UIKit)
        if idleTimerDisabledByDictation {
            UIApplication.shared.isIdleTimerDisabled = false
            idleTimerDisabledByDictation = false
        }
        #endif
    }
}

enum DictationFixture {
    static let relayAudio: Data? = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["RIPTIDE_DICTATION_RELAY_FIXTURE"] == "1" {
            return Data("fixture audio".utf8)
        }
        #endif
        return nil
    }()

    static let recordingLimit: TimeInterval? = {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["RIPTIDE_DICTATION_FIXTURE"] == "1",
           let seconds = environment["RIPTIDE_DICTATION_FIXTURE_LIMIT"].flatMap(Double.init),
           seconds.isFinite, seconds > 0 {
            return seconds
        }
        #endif
        return nil
    }()

    static let transcribe: DictationTranscriber? = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["RIPTIDE_DICTATION_FIXTURE"] == "1" {
            return { _ in
                try await Task.sleep(for: .milliseconds(500))
                return "Add a quick summary of the open items."
            }
        }
        #endif
        return nil
    }()
}

@MainActor
struct ComposerDraft {
    let text: String
    let attachments: [ChatAttachment]
    let tools: [CodexComposerTool]
    private let editor: Binding<String>
    private let files: Binding<[ChatAttachment]>

    private let selection: Binding<[CodexComposerTool]>?

    init(text: Binding<String>, files: Binding<[ChatAttachment]>, tools: Binding<[CodexComposerTool]>? = nil) {
        editor = text
        self.files = files
        self.text = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        attachments = files.wrappedValue
        selection = tools
        self.tools = tools?.wrappedValue ?? []
    }

    var hasContent: Bool { !text.isEmpty || !attachments.isEmpty || !tools.isEmpty }

    func restoreIfEmpty() {
        guard editor.wrappedValue.isEmpty, files.wrappedValue.isEmpty else { return }
        editor.wrappedValue = text
        files.wrappedValue = attachments
    }

    func clear() {
        if editor.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) == text { editor.wrappedValue = "" }
        let sent = Set(attachments.map(\.id))
        files.wrappedValue.removeAll { sent.contains($0.id) }
        let sentTools = Set(tools.map(\.id))
        selection?.wrappedValue.removeAll { sentTools.contains($0.id) }
    }
}
