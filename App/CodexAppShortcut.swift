import AppIntents
import Observation

struct OpenCodexInRiptideIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Codex in Riptide"
    static let openAppWhenRun = true

    @available(iOS 26, *)
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        CodexShortcutRoute.shared.request()
        return .result()
    }
}

struct RiptideAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenCodexInRiptideIntent(),
            phrases: ["Open Codex in \(.applicationName)"],
            shortTitle: "Open Codex",
            systemImageName: "chevron.left.forwardslash.chevron.right"
        )
    }
}

@MainActor @Observable
final class CodexShortcutRoute {
    static let shared = CodexShortcutRoute()
    private(set) var pending = false

    private init() {}

    func request() { pending = true }

    func consume() -> Bool {
        guard pending else { return false }
        pending = false
        return true
    }
}
