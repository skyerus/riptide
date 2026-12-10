import AVFAudio
import Observation
import RiptideCore
import SwiftUI

struct VoiceHarnessRoute: Identifiable {
    let harness: VoiceHarness
    let unavailableMessage: String?
    let loadCatalog: (() async throws -> VoiceRouteCatalog)?
    let makePreviewClient: (() -> (any HermesTalkCalling)?)?
    let simulatePreview: Bool

    var id: VoiceHarness { harness }

    init(
        harness: VoiceHarness,
        unavailableMessage: String? = nil,
        loadCatalog: (() async throws -> VoiceRouteCatalog)? = nil,
        makePreviewClient: (() -> (any HermesTalkCalling)?)? = nil,
        simulatePreview: Bool = false
    ) {
        self.harness = harness
        self.unavailableMessage = unavailableMessage
        self.loadCatalog = loadCatalog
        self.makePreviewClient = makePreviewClient
        self.simulatePreview = simulatePreview
    }
}

@MainActor
@Observable
private final class VoicePreviewController {
    enum State: Equatable {
        case idle
        case loading(String)
        case playing(String)
        case failed(voice: String, message: String)
    }

    private(set) var state: State = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var media: CodexVoiceMedia?
    @ObservationIgnored private var talk: (any HermesTalkCalling)?

    func isActive(for voiceID: String) -> Bool {
        switch state {
        case .loading(let id), .playing(let id): id == voiceID
        default: false
        }
    }

    func isPlaying(for voiceID: String) -> Bool {
        if case .playing(let id) = state { return id == voiceID }
        return false
    }

    func toggle(voice: VoiceOption, route: VoiceHarnessRoute) {
        if isActive(for: voice.id) {
            stop()
            return
        }
        stop()
        state = .loading(voice.id)
        if route.simulatePreview {
            task = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, let self else { return }
                    self.state = .playing(voice.id)
                    try await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    self.state = .idle
                } catch {}
            }
            return
        }
        guard let client = route.makePreviewClient?() else {
            state = .failed(voice: voice.id, message: "Voice preview isn’t available on this route.")
            return
        }
        talk = client
        task = Task { [weak self] in
            await self?.runLivePreview(voice: voice, client: client)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        media?.close()
        media = nil
        let activeTalk = talk
        talk = nil
        if let activeTalk {
            Task { _ = await activeTalk.end() }
        }
        if state != .idle { state = .idle }
    }

    func clearError() {
        if case .failed = state { state = .idle }
    }

    private func runLivePreview(voice: VoiceOption, client: any HermesTalkCalling) async {
        let peer = CodexVoiceMedia(onState: { [weak self] connectionState in
            guard let self else { return }
            switch connectionState {
            case .connected:
                if case .loading(let active) = self.state, active == voice.id {
                    self.state = .playing(voice.id)
                }
            case .interrupted, .failed:
                if self.isActive(for: voice.id) {
                    self.stop()
                }
            }
        })
        media = peer
        do {
            let offer = try await peer.previewOffer()
            try Task.checkCancellation()
            let answer = try await client.preview(offer: offer, voice: voice.id)
            try Task.checkCancellation()
            try await peer.accept(answer)
            if case .loading(let active) = state, active == voice.id {
                state = .playing(voice.id)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(14))
            while !Task.isCancelled && ContinuousClock.now < deadline {
                let activity = try await client.poll()
                if activity == .result {
                    // Let buffered WebRTC audio finish playing out.
                    try? await Task.sleep(for: .milliseconds(600))
                    break
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            if !Task.isCancelled {
                stop()
            }
        } catch is CancellationError {
            // Cancelled cleanly by stop().
        } catch {
            media?.close()
            media = nil
            let activeTalk = talk
            talk = nil
            if let activeTalk {
                Task { _ = await activeTalk.end() }
            }
            state = .failed(voice: voice.id, message: error.localizedDescription)
        }
    }
}

struct AgentVoiceSettings: View {
    let workspaceID: String
    let routes: [VoiceHarnessRoute]
    let initialHarness: VoiceHarness
    var pair: (() -> Void)?

    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss

    @State private var selectedHarness: VoiceHarness
    @State private var loadedCatalogs: [VoiceHarness: VoiceRouteCatalog] = [:]
    @State private var loadingHarnesses: Set<VoiceHarness> = []
    @State private var failures: [VoiceHarness: String] = [:]
    @State private var focusedVoiceByHarness: [VoiceHarness: String] = [:]
    @State private var preview = VoicePreviewController()

    init(
        workspaceID: String,
        routes: [VoiceHarnessRoute],
        initialHarness: VoiceHarness = .codex,
        pair: (() -> Void)? = nil
    ) {
        self.workspaceID = workspaceID
        self.routes = routes
        let resolvedInitial = routes.contains { $0.harness == initialHarness }
            ? initialHarness
            : (routes.first?.harness ?? .codex)
        self.initialHarness = resolvedInitial
        self.pair = pair
        _selectedHarness = State(initialValue: resolvedInitial)
    }

    init(
        workspaceID: String,
        availableVoices: (() async throws -> [String])?,
        pair: (() -> Void)? = nil
    ) {
        let route = VoiceHarnessRoute(
            harness: .codex,
            unavailableMessage: availableVoices == nil ? "This voice route uses the host’s configured voice." : nil,
            loadCatalog: availableVoices.map { loader in
                { VoiceRouteCatalog(voices: try await loader(), supportsPreview: false) }
            }
        )
        self.init(workspaceID: workspaceID, routes: [route], initialHarness: .codex, pair: pair)
    }

    private var activeRoute: VoiceHarnessRoute {
        routes.first { $0.harness == selectedHarness } ?? VoiceHarnessRoute(harness: selectedHarness)
    }

    private var activeCatalog: VoiceRouteCatalog? {
        loadedCatalogs[selectedHarness]
    }

    private var activeOptions: [VoiceOption] {
        guard let catalog = activeCatalog else { return [] }
        return VoiceCatalog.resolve(wireVoices: catalog.voices, for: selectedHarness)
    }

    private var explicitVoiceID: String {
        workspace.calls.explicitVoice(for: workspaceID, harness: selectedHarness)
    }

    private var defaultVoiceID: String {
        workspace.calls.defaultVoice(for: selectedHarness)
    }

    private var savedVoiceID: String {
        workspace.calls.voice(for: workspaceID, harness: selectedHarness)
    }

    private var effectiveSavedVoiceID: String {
        if !savedVoiceID.isEmpty, activeOptions.contains(where: { $0.id == savedVoiceID }) {
            return savedVoiceID
        }
        return activeOptions.first(where: \.isDefault)?.id ?? activeOptions.first?.id ?? ""
    }

    private var focusedVoiceID: String {
        if let focused = focusedVoiceByHarness[selectedHarness],
           activeOptions.contains(where: { $0.id == focused }) {
            return focused
        }
        return effectiveSavedVoiceID
    }

    private var focusedOption: VoiceOption? {
        activeOptions.first { $0.id == focusedVoiceID } ?? activeOptions.first
    }

    private var accentColor: Color {
        switch selectedHarness {
        case .antigravity: Color(red: 0.22, green: 0.56, blue: 0.98)
        case .codex: Color(red: 0.16, green: 0.63, blue: 0.94)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if routes.count > 1 {
                    Picker("Execution harness", selection: $selectedHarness) {
                        ForEach(routes) { route in
                            Text(route.harness.title).tag(route.harness)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                    .accessibilityIdentifier("voice-harness-picker")
                }

                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ChatTheme.background.ignoresSafeArea())
            .navigationTitle("Voice settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        preview.stop()
                        dismiss()
                    }
                    .accessibilityIdentifier("voice-settings-done")
                }
            }
            .onChange(of: selectedHarness) { _, newHarness in
                preview.stop()
                Task { await loadRouteIfNeeded(for: newHarness) }
            }
            .onDisappear { preview.stop() }
            .task {
                await loadRouteIfNeeded(for: selectedHarness)
                for route in routes where route.harness != selectedHarness {
                    await loadRouteIfNeeded(for: route.harness)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var content: some View {
        if let unavailable = activeRoute.unavailableMessage, activeRoute.loadCatalog == nil {
            unavailableView(message: unavailable)
        } else if loadingHarnesses.contains(selectedHarness) && activeCatalog == nil {
            VStack(spacing: 14) {
                Spacer()
                ProgressView()
                Text("Loading \(selectedHarness.title) voices…")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("voice-settings-loading")
        } else if let failure = failures[selectedHarness], activeOptions.isEmpty {
            unavailableView(message: failure, canRetry: true)
        } else if activeOptions.isEmpty {
            unavailableView(message: "This voice route uses the host’s configured voice.")
        } else {
            selectorStage
        }
    }

    private func unavailableView(message: String, canRetry: Bool = false) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "waveform.slash")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(ChatTheme.muted)
            Text(selectedHarness.pickerTitle)
                .font(.title3.weight(.semibold))
                .foregroundStyle(ChatTheme.ink)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(ChatTheme.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if canRetry {
                Button("Try again") {
                    Task { await loadRouteIfNeeded(for: selectedHarness, force: true) }
                }
                .buttonStyle(.bordered)
            }
            if let pair {
                Button("Pair voice route…", action: pair)
                    .buttonStyle(.bordered)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var selectorStage: some View {
        let options = activeOptions
        let current = focusedOption ?? options[0]
        let isSavedSelection = current.id == effectiveSavedVoiceID
        let isDefaultForAll = current.id == defaultVoiceID && explicitVoiceID.isEmpty
        let supportsPreview = (activeCatalog?.supportsPreview == true) || activeRoute.simulatePreview
        let currentIndex = options.firstIndex(where: { $0.id == current.id }) ?? 0

        return ScrollView {
            VStack(spacing: 14) {
                VStack(spacing: 4) {
                    Text(selectedHarness.pickerTitle)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("voice-selector-title")
                    Text("\(selectedHarness.subtitle) · Applies on your next call")
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.muted)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("voice-selector-subtitle")
                }
                .padding(.top, 4)
                .padding(.horizontal, 20)

                ZStack {
                    TabView(selection: Binding(
                        get: { focusedVoiceID },
                        set: { newValue in
                            if focusedVoiceByHarness[selectedHarness] != newValue {
                                preview.stop()
                                focusedVoiceByHarness[selectedHarness] = newValue
                            }
                        }
                    )) {
                        ForEach(options) { option in
                            VStack(spacing: 12) {
                                Button {
                                    if supportsPreview {
                                        preview.toggle(voice: option, route: activeRoute)
                                    }
                                } label: {
                                    VoiceOrbView(
                                        harness: selectedHarness,
                                        seed: option.id,
                                        isLoading: preview.state == .loading(option.id),
                                        isPlaying: preview.isPlaying(for: option.id)
                                    )
                                    .frame(width: 178, height: 178)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(preview.isActive(for: option.id) ? "Stop \(option.name) preview" : "Hear \(option.name)")
                                .accessibilityIdentifier("voice-orb-\(option.id)")

                                VStack(spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(option.name)
                                            .font(.title.weight(.semibold))
                                            .foregroundStyle(ChatTheme.ink)
                                            .accessibilityIdentifier("voice-current-name")
                                        if option.id == effectiveSavedVoiceID {
                                            Text(explicitVoiceID.isEmpty ? (defaultVoiceID.isEmpty ? "Default" : "All agents") : "Selected")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(accentColor)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(accentColor.opacity(0.16), in: Capsule())
                                                .accessibilityIdentifier("voice-active-badge")
                                        }
                                    }
                                    if let description = option.description, !description.isEmpty {
                                        Text(description)
                                            .font(.subheadline)
                                            .foregroundStyle(ChatTheme.muted)
                                            .accessibilityIdentifier("voice-current-description")
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .tag(option.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .frame(height: 254)

                    if options.count > 1 {
                        HStack {
                            stepButton(direction: -1, options: options, currentIndex: currentIndex)
                            Spacer()
                            stepButton(direction: 1, options: options, currentIndex: currentIndex)
                        }
                        .padding(.horizontal, 12)
                        .offset(y: -36)
                    }
                }

                previewControl(for: current, supportsPreview: supportsPreview)

                pageDots(options: options, currentIndex: currentIndex)

                VStack(spacing: 12) {
                    Button {
                        workspace.calls.setVoice(current.id, for: workspaceID, harness: selectedHarness)
                    } label: {
                        HStack(spacing: 8) {
                            if isSavedSelection {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                            }
                            Text(isSavedSelection ? "Using \(current.name)" : "Use \(current.name)")
                                .font(.body.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .foregroundStyle(isSavedSelection ? ChatTheme.ink : .white)
                        .background(
                            isSavedSelection ? ChatTheme.raised : accentColor,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay {
                            if isSavedSelection {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(ChatTheme.border, lineWidth: 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("voice-select-button")

                    Button {
                        workspace.calls.setDefaultVoice(current.id, for: selectedHarness, clearingOverrides: true)
                    } label: {
                        HStack(spacing: 8) {
                            if isDefaultForAll {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(isDefaultForAll ? "Default for all agents" : "Use \(current.name) for all agents")
                                .font(.subheadline.weight(.medium))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .foregroundStyle(isDefaultForAll ? ChatTheme.muted : ChatTheme.ink)
                        .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(ChatTheme.border, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isDefaultForAll)
                    .accessibilityIdentifier("voice-default-all-button")

                    HStack(spacing: 12) {
                        if !explicitVoiceID.isEmpty && !defaultVoiceID.isEmpty {
                            let defaultName = VoiceCatalog.option(for: defaultVoiceID, harness: selectedHarness).name
                            Button("Use all-agent default (\(defaultName))") {
                                workspace.calls.setVoice("", for: workspaceID, harness: selectedHarness)
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    focusedVoiceByHarness[selectedHarness] = defaultVoiceID
                                }
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                            .accessibilityIdentifier("voice-reset-default")
                        } else if !savedVoiceID.isEmpty {
                            Button("Use host default") {
                                workspace.calls.setVoice("", for: workspaceID, harness: selectedHarness)
                                workspace.calls.setDefaultVoice("", for: selectedHarness, clearingOverrides: false)
                                if let defaultOption = options.first(where: \.isDefault) ?? options.first {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        focusedVoiceByHarness[selectedHarness] = defaultOption.id
                                    }
                                }
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                            .accessibilityIdentifier("voice-reset-default")
                        }
                        if let pair {
                            Button("Pair voice route…", action: pair)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(ChatTheme.muted)
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 20)

                if routes.count > 1 {
                    harnessSummaryCard
                        .padding(.horizontal, 20)
                        .padding(.top, 4)
                }
            }
            .padding(.bottom, 28)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func stepButton(direction: Int, options: [VoiceOption], currentIndex: Int) -> some View {
        let count = options.count
        let nextIndex = (currentIndex + direction + count) % count
        return Button {
            preview.stop()
            withAnimation(.easeInOut(duration: 0.22)) {
                focusedVoiceByHarness[selectedHarness] = options[nextIndex].id
            }
        } label: {
            Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ChatTheme.ink.opacity(0.85))
                .frame(width: 44, height: 44)
                .background(ChatTheme.surface.opacity(0.75), in: Circle())
                .overlay { Circle().strokeBorder(ChatTheme.border, lineWidth: 0.5) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(direction < 0 ? "Previous voice" : "Next voice")
        .accessibilityIdentifier(direction < 0 ? "voice-previous" : "voice-next")
    }

    @ViewBuilder
    private func previewControl(for option: VoiceOption, supportsPreview: Bool) -> some View {
        VStack(spacing: 8) {
            if supportsPreview {
                Button {
                    preview.toggle(voice: option, route: activeRoute)
                } label: {
                    HStack(spacing: 8) {
                        switch preview.state {
                        case .loading(let id) where id == option.id:
                            ProgressView()
                                .controlSize(.small)
                            Text("Connecting sample…")
                        case .playing(let id) where id == option.id:
                            Image(systemName: "stop.fill")
                                .font(.caption.weight(.semibold))
                            Text("Playing · Tap to stop")
                        default:
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.caption.weight(.semibold))
                            Text("Hear \(option.name)")
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(preview.isActive(for: option.id) ? accentColor : ChatTheme.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        preview.isActive(for: option.id) ? accentColor.opacity(0.16) : ChatTheme.raised,
                        in: Capsule()
                    )
                    .overlay {
                        Capsule().strokeBorder(
                            preview.isActive(for: option.id) ? accentColor.opacity(0.45) : ChatTheme.border,
                            lineWidth: 0.75
                        )
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("voice-preview-button")

                if case .failed(let failedVoice, let message) = preview.state, failedVoice == option.id {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(ChatTheme.warning)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .accessibilityIdentifier("voice-preview-error")
                }
            } else {
                Text("Update this host to preview voices before calling.")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
        }
    }

    private func pageDots(options: [VoiceOption], currentIndex: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                let isCurrent = index == currentIndex
                Button {
                    preview.stop()
                    withAnimation(.easeInOut(duration: 0.22)) {
                        focusedVoiceByHarness[selectedHarness] = option.id
                    }
                } label: {
                    Capsule()
                        .fill(isCurrent ? accentColor : ChatTheme.ink.opacity(0.24))
                        .frame(width: isCurrent ? 22 : 7, height: 7)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.name)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityIdentifier("voice-dot-\(option.id)")
            }
        }
    }

    private var harnessSummaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CONFIGURED VOICES")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChatTheme.muted)
                .tracking(0.4)
            VStack(spacing: 0) {
                ForEach(Array(routes.enumerated()), id: \.element.id) { index, route in
                    let explicit = workspace.calls.explicitVoice(for: workspaceID, harness: route.harness)
                    let globalDefault = workspace.calls.defaultVoice(for: route.harness)
                    let displayName: String = if !explicit.isEmpty {
                        VoiceCatalog.option(for: explicit, harness: route.harness).name
                    } else if !globalDefault.isEmpty {
                        "All agents (\(VoiceCatalog.option(for: globalDefault, harness: route.harness).name))"
                    } else {
                        "Host default (\(VoiceCatalog.option(for: route.harness.defaultVoiceID, harness: route.harness).name))"
                    }
                    Button {
                        selectedHarness = route.harness
                    } label: {
                        HStack {
                            Text(route.harness.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ChatTheme.ink)
                            Spacer()
                            Text(displayName)
                                .font(.subheadline)
                                .foregroundStyle(route.harness == selectedHarness ? accentColor : ChatTheme.muted)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("voice-summary-\(route.harness.rawValue)")
                    if index < routes.count - 1 {
                        Divider().overlay(ChatTheme.sidebarDivider)
                    }
                }
            }
            .background(ChatTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ChatTheme.border, lineWidth: 0.5)
            }
        }
    }

    private func loadRouteIfNeeded(for harness: VoiceHarness, force: Bool = false) async {
        guard let route = routes.first(where: { $0.harness == harness }),
              let loadCatalog = route.loadCatalog else { return }
        if !force, loadedCatalogs[harness] != nil || loadingHarnesses.contains(harness) { return }
        loadingHarnesses.insert(harness)
        failures[harness] = nil
        defer { loadingHarnesses.remove(harness) }
        do {
            let catalog = try await loadCatalog()
            loadedCatalogs[harness] = catalog
            let options = VoiceCatalog.resolve(wireVoices: catalog.voices, for: harness)
            let savedExplicit = workspace.calls.explicitVoice(for: workspaceID, harness: harness)
            if !options.isEmpty, !savedExplicit.isEmpty, !options.contains(where: { $0.id == savedExplicit }) {
                workspace.calls.setVoice("", for: workspaceID, harness: harness)
            }
            let savedDefault = workspace.calls.defaultVoice(for: harness)
            if !options.isEmpty, !savedDefault.isEmpty, !options.contains(where: { $0.id == savedDefault }) {
                workspace.calls.setDefaultVoice("", for: harness, clearingOverrides: false)
            }
            if focusedVoiceByHarness[harness] == nil {
                let effective = workspace.calls.voice(for: workspaceID, harness: harness)
                focusedVoiceByHarness[harness] = options.first(where: { $0.id == effective })?.id
                    ?? options.first(where: \.isDefault)?.id
                    ?? options.first?.id
            }
        } catch {
            if !Task.isCancelled {
                failures[harness] = "Couldn’t load \(harness.title)’s voices from the host."
            }
        }
    }
}

private struct VoiceOrbView: View {
    let harness: VoiceHarness
    let seed: String
    let isLoading: Bool
    let isPlaying: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hueShift: Double {
        let hash = seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Double(abs(hash) % 100) / 100.0
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 : 1.0 / 30.0)) { context in
            let phase = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            let speed = isPlaying ? 2.4 : isLoading ? 1.5 : 0.65
            let t = phase * speed + hueShift * .pi * 2
            let scale = isPlaying ? 1.0 + 0.055 * sin(t * 2.1) : 1.0 + 0.02 * sin(t)

            ZStack {
                switch harness {
                case .antigravity:
                    antigravityOrb(t: t)
                case .codex:
                    codexOrb(t: t)
                }
            }
            .scaleEffect(scale)
            .animation(.easeInOut(duration: 0.25), value: isPlaying)
        }
    }

    private func antigravityOrb(t: Double) -> some View {
        let primary = Color(red: 0.36 + 0.08 * hueShift, green: 0.56, blue: 0.98)
        let secondary = Color(red: 0.68, green: 0.79, blue: 1.0)
        return ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [primary.opacity(isPlaying ? 0.42 : 0.24), primary.opacity(0.06), .clear],
                        center: .center, startRadius: 20, endRadius: 100
                    )
                )
            // Organic diffused cloud lobes inspired by Antigravity's native Gemini Live orb.
            ForEach(0..<3, id: \.self) { index in
                let angle = t * (index == 0 ? 0.7 : index == 1 ? -0.55 : 0.45) + Double(index) * 2.1
                let radius: CGFloat = isPlaying ? 24 : 16
                Ellipse()
                    .fill(
                        RadialGradient(
                            colors: [secondary.opacity(0.82), primary.opacity(0.45), .clear],
                            center: .center, startRadius: 6, endRadius: 64
                        )
                    )
                    .frame(width: 118, height: 96)
                    .offset(x: cos(angle) * radius, y: sin(angle) * radius)
                    .blur(radius: 16)
            }
            // Subtle dot-matrix texture inside the orb matching Antigravity's voice picker aesthetic.
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let maxRadius = min(size.width, size.height) * 0.38
                let step: CGFloat = 10
                var y = center.y - maxRadius
                while y <= center.y + maxRadius {
                    var x = center.x - maxRadius
                    while x <= center.x + maxRadius {
                        let dx = x - center.x
                        let dy = y - center.y
                        let dist = hypot(dx, dy)
                        if dist < maxRadius {
                            let falloff = max(0, 1 - dist / maxRadius)
                            let pulse = isPlaying ? (0.55 + 0.45 * sin(t * 2.5 + Double(dist) * 0.08)) : 1.0
                            let alpha = 0.28 * falloff * pulse
                            let dotRect = CGRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4)
                            context.fill(Path(ellipseIn: dotRect), with: .color(.white.opacity(alpha)))
                        }
                        x += step
                    }
                    y += step
                }
            }
            .frame(width: 170, height: 170)
        }
    }

    private func codexOrb(t: Double) -> some View {
        let deep = Color(red: 0.07, green: 0.45 + 0.08 * hueShift, blue: 0.88)
        let sky = Color(red: 0.42, green: 0.78, blue: 0.99)
        let highlight = Color(red: 0.90, green: 0.96, blue: 1.0)
        return ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [sky.opacity(isPlaying ? 0.36 : 0.20), .clear],
                        center: .center, startRadius: 48, endRadius: 102
                    )
                )
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [highlight, sky, deep],
                            startPoint: UnitPoint(x: 0.2 + 0.25 * cos(t), y: 0.1 + 0.2 * sin(t)),
                            endPoint: UnitPoint(x: 0.8 - 0.2 * cos(t), y: 0.9 - 0.2 * sin(t))
                        )
                    )
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [.white.opacity(0.75), sky.opacity(0.25), .clear],
                            center: UnitPoint(x: 0.35 + 0.14 * sin(t * 1.1), y: 0.32 + 0.12 * cos(t * 0.9)),
                            startRadius: 4, endRadius: 68
                        )
                    )
                    .blur(radius: 10)
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [deep.opacity(0.65), .clear],
                            center: UnitPoint(x: 0.68 - 0.14 * cos(t * 0.8), y: 0.72 - 0.12 * sin(t)),
                            startRadius: 6, endRadius: 62
                        )
                    )
                    .blur(radius: 12)
            }
            .frame(width: 146, height: 146)
            .clipShape(Circle())
            .overlay {
                Circle()
                    .strokeBorder(.white.opacity(isPlaying ? 0.34 : 0.16), lineWidth: 1)
            }
            .shadow(color: sky.opacity(isPlaying ? 0.45 : 0.25), radius: isPlaying ? 26 : 18)
        }
    }
}
