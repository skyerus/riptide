import RiptideCore
import SwiftUI

struct ChatComposerSettings {
    var options: [SessionConfigOption] = []
    var reportedModelName: String? = nil
    var configuring = false
    var working = false
    var error: String? = nil
    var select: (String, String) async -> Bool = { _, _ in false }

    var modelName: String? {
        let model = options.first { $0.category == .model }?.currentName
        return model ?? (options.contains { $0.category == .executionRuntime } ? nil : reportedModelName)
    }
    var hasChoices: Bool { options.contains { !$0.pickerChoices.isEmpty } }

    fileprivate var drawerOptions: [SessionConfigOption] {
        guard let runtime = options.first(where: { $0.category == .executionRuntime && !$0.pickerChoices.isEmpty })
        else { return [] }
        let model = options.first { $0.category == .model && !$0.pickerChoices.isEmpty }
        return [model, runtime].compactMap { $0 }
    }

    fileprivate var inlineIntelligence: SessionConfigOption? {
        guard let option = options.first(where: { $0.category == .thoughtLevel }),
              (2...10).contains(option.pickerChoices.count) else { return nil }
        return option
    }

    fileprivate var advancedOptions: [SessionConfigOption] {
        let drawerIDs = Set(drawerOptions.map(\.id))
        let intelligenceID = inlineIntelligence?.id
        return options.filter { !$0.pickerChoices.isEmpty && !drawerIDs.contains($0.id) && $0.id != intelligenceID }
    }
}

struct ChatModelControls: View {
    let settings: ChatComposerSettings
    @Binding var isExpanded: Bool
    var compact = false

    var body: some View {
        let summary = ModelSelectionSummary(settings: settings)
        if settings.hasChoices {
            Button {
                isExpanded.toggle()
            } label: {
                ModelSelectionLabel(summary: summary, chevron: isExpanded ? "chevron.up" : "chevron.down",
                                    compact: compact)
                    .font(.footnote)
                    .padding(.horizontal, compact ? 5 : 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Model and intelligence")
            .accessibilityValue(summary.accessibilityValue)
            .accessibilityIdentifier("model-options")
        } else if let name = settings.modelName {
            HStack(spacing: 5) {
                HarnessMark(harness: summary.harness)
                if !compact {
                    Text(summary.displayTitle)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 5 : 6)
            .frame(minHeight: 44)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityIdentifier("current-model")
        }
    }
}

struct FastModeButton: View {
    let settings: ChatComposerSettings

    var body: some View {
        if let option = settings.options.first(where: { $0.fastMode != nil }),
           let enabled = option.fastMode, let standard = option.standardSpeedID, let fast = option.fastSpeedID {
            Button {
                Task { await settings.select(option.id, enabled ? standard : fast) }
            } label: {
                Image(systemName: enabled ? "bolt.fill" : "bolt")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(enabled ? ChatTheme.sidebarAccent : ChatTheme.muted)
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(settings.configuring || settings.working)
            .accessibilityLabel("Fast mode")
            .accessibilityValue(enabled ? "On" : "Off")
            .accessibilityAddTraits(enabled ? .isSelected : [])
            .accessibilityIdentifier("fast-mode")
        }
    }
}

struct ChatModelPicker: ViewModifier {
    let settings: ChatComposerSettings
    let composerHeight: CGFloat
    let chatID: String?
    @Binding var isExpanded: Bool
    @State private var sheet: ModelPickerPage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let visible = isExpanded && settings.hasChoices
        content
            .overlay(alignment: .bottom) {
                if visible {
                    ZStack(alignment: .bottom) {
                        Button { isExpanded = false } label: {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss model controls")
                        .accessibilityIdentifier("dismiss-model-picker")

                        QuickModelPicker(settings: settings) { page in
                            isExpanded = false
                            sheet = page
                        }
                        .padding(.bottom, 4)
                    }
                    .padding(.bottom, composerHeight)
                    .transition(.opacity)
                    .accessibilityAction(.escape) { isExpanded = false }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: visible)
            .sheet(item: $sheet) { page in
                ModelPickerSheet(settings: settings, page: page)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(.regularMaterial)
            }
            .onChange(of: chatID) {
                isExpanded = false
                sheet = nil
            }
    }
}

private enum ModelPickerPage: Hashable, Identifiable {
    case advanced
    case option(String)

    var id: Self { self }
}

private enum ComposerHarness: Equatable {
    case antigravity
    case codex
    case claude
    case generic

    init(settings: ChatComposerSettings) {
        let runtime = settings.options.first { $0.category == .executionRuntime }
        let runtimeTokens = [runtime?.currentValue, runtime?.currentName]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        let modelOption = settings.options.first { $0.category == .model }
        let modelTokens = [
            modelOption?.currentValue,
            modelOption?.currentName,
            modelOption?.currentChoice?.group,
            settings.reportedModelName,
        ]
        .compactMap { $0?.lowercased() }
        .joined(separator: " ")

        if runtimeTokens.contains("antigravity") {
            self = .antigravity
        } else if runtimeTokens.contains("codex") || runtimeTokens.contains("openai") {
            self = .codex
        } else if runtimeTokens.contains("claude") || runtimeTokens.contains("anthropic") {
            self = .claude
        } else if modelTokens.contains("gemini") || modelTokens.contains("antigravity") {
            self = .antigravity
        } else if modelTokens.contains("claude") || modelTokens.contains("anthropic") {
            self = .claude
        } else if modelTokens.contains("gpt") || modelTokens.contains("codex") || modelTokens.contains("openai") || modelTokens.contains("6.2 ") {
            self = .codex
        } else {
            self = .generic
        }
    }
}

private struct HarnessMark: View {
    let harness: ComposerHarness
    var size: CGFloat = 15

    var body: some View {
        Group {
            switch harness {
            case .antigravity:
                AntigravityMarkShape()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.24, green: 0.52, blue: 0.98),
                                Color(red: 0.35, green: 0.72, blue: 1.0),
                            ],
                            startPoint: .bottomLeading,
                            endPoint: .topTrailing
                        )
                    )
                    .frame(width: size, height: size)
            case .codex:
                CodexMarkShape()
                    .stroke(
                        ChatTheme.ink.opacity(0.82),
                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: size, height: size)
            case .claude:
                ClaudeMarkShape()
                    .stroke(
                        Color(red: 0.85, green: 0.46, blue: 0.33),
                        style: StrokeStyle(lineWidth: 1.55, lineCap: .round)
                    )
                    .frame(width: size, height: size)
            case .generic:
                RiptideIcon(glyph: .agents, size: size, weight: 1.5)
                    .foregroundStyle(ChatTheme.ink.opacity(0.78))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct AntigravityMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - s) * 0.5
        let oy = rect.minY + (rect.height - s) * 0.5
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

        var p = Path()
        p.move(to: pt(0.50, 0.10))
        p.addCurve(to: pt(0.89, 0.86), control1: pt(0.64, 0.10), control2: pt(0.82, 0.56))
        p.addCurve(to: pt(0.74, 0.88), control1: pt(0.91, 0.92), control2: pt(0.81, 0.93))
        p.addCurve(to: pt(0.50, 0.62), control1: pt(0.66, 0.79), control2: pt(0.59, 0.62))
        p.addCurve(to: pt(0.26, 0.88), control1: pt(0.41, 0.62), control2: pt(0.34, 0.79))
        p.addCurve(to: pt(0.11, 0.86), control1: pt(0.19, 0.93), control2: pt(0.09, 0.92))
        p.addCurve(to: pt(0.50, 0.10), control1: pt(0.18, 0.56), control2: pt(0.36, 0.10))
        p.closeSubpath()
        return p
    }
}

private struct CodexMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let cx = rect.midX
        let cy = rect.midY
        let outerR = s * 0.41
        let innerR = s * 0.17

        var p = Path()
        for i in 0..<6 {
            let a0 = CGFloat(i) * (.pi / 3) - .pi / 2
            let a1 = a0 + .pi / 3
            let aMid = a0 + .pi / 6
            let start = CGPoint(x: cx + cos(a0) * innerR, y: cy + sin(a0) * innerR)
            let tip = CGPoint(x: cx + cos(aMid) * outerR, y: cy + sin(aMid) * outerR)
            let end = CGPoint(x: cx + cos(a1) * outerR * 0.86, y: cy + sin(a1) * outerR * 0.86)
            p.move(to: start)
            p.addQuadCurve(to: end, control: tip)
        }
        return p
    }
}

private struct ClaudeMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        let cx = rect.midX
        let cy = rect.midY
        let innerR = s * 0.10
        let outerR = s * 0.44

        var p = Path()
        for i in 0..<8 {
            let angle = CGFloat(i) * (.pi / 4) - .pi / 8
            p.move(to: CGPoint(x: cx + cos(angle) * innerR, y: cy + sin(angle) * innerR))
            p.addLine(to: CGPoint(x: cx + cos(angle) * outerR, y: cy + sin(angle) * outerR))
        }
        return p
    }
}

private struct ModelSelectionSummary {
    let harness: ComposerHarness
    let title: String
    let displayTitle: String
    let intelligence: String?
    var accessibilityValue: String { [title, intelligence].compactMap { $0 }.joined(separator: ", ") }

    init(settings: ChatComposerSettings) {
        let resolvedHarness = ComposerHarness(settings: settings)
        let effort = settings.options.first { $0.category == .thoughtLevel }?.currentName
        let runtime = settings.options.first { $0.category == .executionRuntime }?.currentName
        let fullTitle = settings.modelName ?? runtime ?? effort ?? "Model options"
        harness = resolvedHarness
        title = fullTitle
        if resolvedHarness == .antigravity, fullTitle.hasPrefix("Gemini "), fullTitle.count > 7 {
            displayTitle = String(fullTitle.dropFirst(7))
        } else {
            displayTitle = fullTitle
        }
        intelligence = settings.modelName == nil ? nil : effort
    }
}

private struct ModelSelectionLabel: View {
    let summary: ModelSelectionSummary
    let chevron: String
    var compact = false
    var usesFullTitle = false

    var body: some View {
        HStack(spacing: compact ? 3 : 4) {
            HarnessMark(harness: summary.harness, size: compact ? 15 : 14)
            if !compact {
                Text(usesFullTitle ? summary.title : summary.displayTitle)
                    .fontWeight(.medium)
                    .foregroundStyle(ChatTheme.ink.opacity(0.86))
                    .lineLimit(1)
                    .accessibilityHidden(true)
                if let intelligence = summary.intelligence {
                    Text(intelligence)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .accessibilityHidden(true)
                }
            }
            Image(systemName: chevron)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(ChatTheme.muted.opacity(0.8))
                .accessibilityHidden(true)
        }
    }
}

private struct QuickModelPicker: View {
    let settings: ChatComposerSettings
    let open: (ModelPickerPage) -> Void

    var body: some View {
        let options = settings.drawerOptions
        let hasAdvancedOptions = !settings.advancedOptions.isEmpty
        VStack(spacing: 5) {
            if options.isEmpty && hasAdvancedOptions {
                let summary = ModelSelectionSummary(settings: settings)
                Button { open(.advanced) } label: {
                    ModelSelectionLabel(summary: summary, chevron: "chevron.right", usesFullTitle: true)
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Advanced")
                .accessibilityValue(summary.accessibilityValue)
                .accessibilityIdentifier("advanced-model-controls")
            } else {
                ForEach(options) { option in
                    if option.id != options.first?.id { Divider() }
                    Button { open(.option(option.id)) } label: {
                        HStack(spacing: 8) {
                            ModelOptionLabel(option: option)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.pickerTitle)
                    .accessibilityValue(option.currentName ?? "")
                    .accessibilityIdentifier("config-picker-\(option.id)")
                }
            }

            if let effort = settings.inlineIntelligence {
                IntelligenceSteps(option: effort, choices: effort.pickerChoices) { choice in
                    Task { await settings.select(effort.id, choice.id) }
                }
                .disabled(settings.configuring || settings.working)
            }
            if !options.isEmpty && hasAdvancedOptions {
                Button { open(.advanced) } label: {
                    Label("Advanced", systemImage: "chevron.right")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("advanced-model-controls")
            }
            ModelControlStatus(settings: settings)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 340)
        .chatGlass(in: RoundedRectangle(cornerRadius: 26))
        .padding(.horizontal, ChatTheme.gutter)
    }
}

private struct IntelligenceSteps: View {
    let option: SessionConfigOption
    let choices: [SessionConfigOption.Choice]
    let select: (SessionConfigOption.Choice) -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var preview: Int? = nil
    private let trackHeight: CGFloat = 54
    private let trackInset: CGFloat = 5

    private var active: Int? { choices.firstIndex { $0.id == option.currentValue } }

    var body: some View {
        GeometryReader { geometry in
            let thumb = min(trackHeight - trackInset * 2, max(0, geometry.size.width - trackInset * 2))
            let start = trackInset + thumb / 2
            let step = max(0, geometry.size.width - start * 2) / CGFloat(choices.count - 1)
            let center: (Int) -> CGFloat = { start + CGFloat($0) * step }
            let selected = preview ?? active
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(ChatTheme.ink.opacity(0.16))
                    .overlay { Capsule().strokeBorder(ChatTheme.border) }
                if let selected {
                    Capsule().fill(ChatTheme.ink)
                        .frame(width: center(selected) + thumb / 2 - trackInset, height: thumb)
                        .offset(x: trackInset)
                }
                ForEach(choices.indices, id: \.self) { index in
                    if index != selected {
                        Circle().fill(index < (selected ?? 0) ? ChatTheme.background.opacity(0.32) : ChatTheme.ink.opacity(0.30))
                            .frame(width: 8, height: 8)
                            .offset(x: center(index) - 4)
                    }
                }
                if let selected {
                    Circle().fill(.white)
                        .overlay { Circle().strokeBorder(.black.opacity(0.07)) }
                        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                        .frame(width: thumb, height: thumb)
                        .offset(x: center(selected) - thumb / 2)
                }
            }
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($preview) { value, preview, _ in
                    if isEnabled { preview = index(at: value.location.x, start: start, step: step) }
                }
                .onEnded { value in
                    if isEnabled, let index = index(at: value.location.x, start: start, step: step) {
                        select(choices[index])
                    }
                }
            )
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: selected)
        }
        .frame(height: trackHeight)
        .opacity(isEnabled ? 1 : 0.6)
        .overlay {
            if let preview, preview != active, choices.indices.contains(preview) {
                Text(choices[preview].name)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ChatTheme.background, in: Capsule())
                    .offset(y: -34)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Intelligence")
        .accessibilityValue(option.currentName ?? "Agent default")
        .accessibilityIdentifier("intelligence-steps")
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            let index = active ?? -1
            switch direction {
            case .increment:
                if choices.indices.contains(index + 1) { select(choices[index + 1]) }
            case .decrement:
                if choices.indices.contains(index - 1) { select(choices[index - 1]) }
            @unknown default: break
            }
        }
    }

    private func index(at position: CGFloat, start: CGFloat, step: CGFloat) -> Int? {
        guard step > 0 else { return nil }
        return Int(min(max(0, ((position - start) / step).rounded()), CGFloat(choices.count - 1)))
    }
}

private struct ModelPickerSheet: View {
    let settings: ChatComposerSettings
    let page: ModelPickerPage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .advanced: advanced
                case .option(let optionID): ModelOptionChoices(settings: settings, optionID: optionID)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var advanced: some View {
        List {
            Section {
                ForEach(settings.advancedOptions) { option in
                    NavigationLink(value: option.id) { ModelOptionLabel(option: option) }
                        .accessibilityLabel(option.pickerTitle)
                        .accessibilityValue(option.currentName ?? "")
                        .accessibilityIdentifier("config-picker-\(option.id)")
                }
            }
            ModelControlStatus(settings: settings)
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: String.self) { optionID in
            ModelOptionChoices(settings: settings, optionID: optionID)
        }
    }
}

private struct ModelOptionLabel: View {
    let option: SessionConfigOption

    var body: some View {
        HStack(spacing: 4) {
            Text(option.pickerTitle)
                .layoutPriority(1)
            Spacer(minLength: 6)
            Text(option.currentName ?? "Agent default")
                .foregroundStyle(ChatTheme.muted)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
    }
}

private struct ModelOptionChoices: View {
    let settings: ChatComposerSettings
    let optionID: String
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        if let option = settings.options.first(where: { $0.id == optionID }) {
            if option.category == .model && option.choices.count > 8 {
                choiceList(option).searchable(text: $search, prompt: "Find a model")
            } else {
                choiceList(option)
            }
        } else {
            ContentUnavailableView("Setting unavailable", systemImage: "slider.horizontal.3")
        }
    }

    private func choiceList(_ option: SessionConfigOption) -> some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let choices = option.pickerChoices.filter {
            query.isEmpty || [$0.name, $0.id, $0.group].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(query) }
        }
        let groups = Dictionary(grouping: choices, by: \.group)
        var seen = Set<String?>()
        let groupOrder = choices.map(\.group).filter { seen.insert($0).inserted }
        return List {
            ModelControlStatus(settings: settings)
            ForEach(groupOrder, id: \.self) { group in
                Section {
                    ForEach(groups[group] ?? []) { choice in
                        choiceRow(choice, option: option)
                    }
                } header: {
                    if let group { Text(group).textCase(nil) }
                }
            }
            if choices.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle(option.pickerTitle)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func choiceRow(_ choice: SessionConfigOption.Choice, option: SessionConfigOption) -> some View {
        let selected = option.currentValue == choice.id
        return Button {
            guard !selected else { dismiss(); return }
            Task {
                if await settings.select(option.id, choice.id) { dismiss() }
            }
        } label: {
            HStack {
                Text(choice.name)
                Spacer()
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(settings.configuring || settings.working)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("config-\(option.id)-\(choice.id)")
    }
}

private struct ModelControlStatus: View {
    let settings: ChatComposerSettings

    var body: some View {
        if settings.configuring {
            ProgressView("Updating…").font(.footnote)
        } else if let error = settings.error {
            Text(error).font(.footnote).foregroundStyle(ChatTheme.warning)
        } else if settings.working {
            Text("Changes are available after the reply finishes.")
                .font(.footnote)
                .foregroundStyle(ChatTheme.muted)
        }
    }
}

private extension SessionConfigOption {
    var pickerTitle: String {
        switch category {
        case .thoughtLevel: "Intelligence"
        case .executionRuntime: "Execution runtime"
        case .speed, .serviceTier: "Speed"
        case .model, .modelConfig: name
        }
    }

    var pickerChoices: [Choice] {
        guard category == .thoughtLevel else { return choices }
        return choices.filter { !["none", "minimal"].contains($0.id.lowercased()) }
    }
}
