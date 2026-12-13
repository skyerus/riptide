import Foundation

public enum TerminalPendingModifier: String, Sendable, Equatable {
    case ctrl
    case meta
}

public enum TerminalHostPlatform: String, Codable, Sendable, Equatable {
    case mac
    case linux
    case windows
    case unknown

    public static func infer(from label: String?) -> TerminalHostPlatform {
        let value = label?.lowercased() ?? ""
        if value.contains("mac") || value.contains("imac") || value.contains("darwin") {
            return .mac
        }
        if value.contains("windows") || value.contains("win") {
            return .windows
        }
        if value.contains("linux") || value.contains("ubuntu") || value.contains("debian") || value.contains("vps") {
            return .linux
        }
        return .unknown
    }
}

public enum ModifiedTerminalInput: Equatable, Sendable {
    case write(String)
    case paste
}

/// Ported directly from T3 Code's `terminalInput.ts`.
public enum TerminalInputEncoder {
    public static func applyCtrlModifier(_ input: String) -> String {
        guard let first = input.first else { return input }
        let lower = String(first).lowercased()
        if let scalar = lower.unicodeScalars.first, scalar >= "a", scalar <= "z" {
            return String(UnicodeScalar(scalar.value - 96)!)
        }
        switch first {
        case "@", " ": return "\u{00}"
        case "[": return "\u{1B}"
        case "\\": return "\u{1C}"
        case "]": return "\u{1D}"
        case "^": return "\u{1E}"
        case "_": return "\u{1F}"
        case "?": return "\u{7F}"
        default: return input
        }
    }

    /// Use the device clipboard for host paste chords; forwarding Ctrl+V to PowerShell pastes the host clipboard.
    public static func resolveModifiedInput(
        data: String,
        modifier: TerminalPendingModifier,
        hostPlatform: TerminalHostPlatform
    ) -> ModifiedTerminalInput {
        let pasteModifier: TerminalPendingModifier = hostPlatform == .mac ? .meta : .ctrl
        if modifier == pasteModifier && data.lowercased() == "v" {
            return .paste
        }

        if data.count == 3, data.hasPrefix("\u{1B}["), let direction = data.last,
           ["A", "B", "C", "D"].contains(direction) {
            let code = modifier == .ctrl ? 5 : 3
            return .write("\u{1B}[1;\(code)\(direction)")
        }

        if modifier == .ctrl {
            return .write(applyCtrlModifier(data))
        }
        return .write("\u{1B}\(data)")
    }

    /// Strip unsafe C0/DEL bytes and convert CRLF/LF to CR so raw-mode TUIs don't read LF as Ctrl+J.
    public static func encodePaste(_ text: String) -> String {
        let normalizedNewlines = text
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        var result = String()
        result.reserveCapacity(normalizedNewlines.count)
        for scalar in normalizedNewlines.unicodeScalars {
            let v = scalar.value
            let isUnsafe = (v <= 0x08) || v == 0x0B || v == 0x0C || (v >= 0x0E && v <= 0x1F) || v == 0x7F
            if isUnsafe {
                result.append(" ")
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

public enum TerminalAppearanceScheme: String, Sendable, Equatable {
    case light
    case dark
}

/// Ported directly from T3 Code's `terminalTheme.ts` (Pierre Light & Dark palettes for Ghostty).
public struct TerminalThemeSpec: Equatable, Sendable {
    public let background: String
    public let foreground: String
    public let mutedForeground: String
    public let border: String
    public let cursorForeground: String
    public let cursorBackground: String
    public let palette: [String]

    public init(
        background: String,
        foreground: String,
        mutedForeground: String,
        border: String,
        cursorForeground: String,
        cursorBackground: String,
        palette: [String]
    ) {
        self.background = background
        self.foreground = foreground
        self.mutedForeground = mutedForeground
        self.border = border
        self.cursorForeground = cursorForeground
        self.cursorBackground = cursorBackground
        self.palette = palette
    }

    public static let pierreLight = TerminalThemeSpec(
        background: "#fcfcfc",
        foreground: "#1F1F21",
        mutedForeground: "#8E8E95",
        border: "#eeeeef",
        cursorForeground: "#009fff",
        cursorBackground: "#fcfcfc",
        palette: [
            "#1F1F21", "#ff2e3f", "#0dbe4e", "#ffca00",
            "#009fff", "#c635e4", "#08c0ef", "#c6c6c8",
            "#6C6C71", "#ff2e3f", "#0dbe4e", "#ffca00",
            "#009fff", "#c635e4", "#08c0ef", "#c6c6c8",
        ]
    )

    public static let pierreDark = TerminalThemeSpec(
        background: "#0a0a0a",
        foreground: "#e4e4e7",
        mutedForeground: "#8E8E95",
        border: "#222626",
        cursorForeground: "#37efb3",
        cursorBackground: "#0a0a0a",
        palette: [
            "#141415", "#ff2e3f", "#0dbe4e", "#ffca00",
            "#009fff", "#c635e4", "#08c0ef", "#c6c6c8",
            "#52525b", "#ff2e3f", "#0dbe4e", "#ffca00",
            "#009fff", "#c635e4", "#08c0ef", "#fafafa",
        ]
    )

    public static func theme(for scheme: TerminalAppearanceScheme) -> TerminalThemeSpec {
        scheme == .light ? .pierreLight : .pierreDark
    }

    public func ghosttyThemeConfig() -> String {
        var lines = [
            "background = \(background)",
            "foreground = \(foreground)",
            "cursor-color = \(cursorForeground)",
            "cursor-text = \(cursorBackground)",
        ]
        for (index, color) in palette.enumerated() {
            lines.append("palette = \(index)=\(color)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

public enum TerminalAccessoryAction: Equatable, Sendable {
    case send(key: String, label: String, data: String)
    case clear(key: String, label: String)
    case modifier(key: String, label: String, modifier: TerminalPendingModifier)

    public var key: String {
        switch self {
        case .send(let key, _, _), .clear(let key, _), .modifier(let key, _, _):
            return key
        }
    }

    public var label: String {
        switch self {
        case .send(_, let label, _), .clear(_, let label), .modifier(_, let label, _):
            return label
        }
    }
}

/// Wire JSON matching `T3Terminal`'s `TerminalAccessoryBar.Item`.
public struct TerminalAccessoryItemSpec: Codable, Equatable, Sendable {
    public let key: String
    public let label: String?
    public let systemImage: String?
    public let accessibilityLabel: String?
    public let active: Bool?
    public let trailing: Bool?

    public init(
        key: String,
        label: String? = nil,
        systemImage: String? = nil,
        accessibilityLabel: String? = nil,
        active: Bool? = nil,
        trailing: Bool? = nil
    ) {
        self.key = key
        self.label = label
        self.systemImage = systemImage
        self.accessibilityLabel = accessibilityLabel
        self.active = active
        self.trailing = trailing
    }
}

/// Exact T3 Code mobile terminal keyboard accessory toolbar layout.
public enum TerminalAccessoryLayout {
    public static func actions(for hostPlatform: TerminalHostPlatform) -> [TerminalAccessoryAction] {
        let modifiers: [TerminalAccessoryAction] = hostPlatform == .mac
            ? [
                .modifier(key: "cmd", label: "CMD", modifier: .meta),
                .modifier(key: "ctrl", label: "CTRL", modifier: .ctrl),
            ]
            : [
                .modifier(key: "ctrl", label: "CTRL", modifier: .ctrl),
                .modifier(key: "alt", label: "ALT", modifier: .meta),
            ]
        return [
            .send(key: "up", label: "↑", data: "\u{1B}[A"),
            .send(key: "down", label: "↓", data: "\u{1B}[B"),
            .send(key: "left", label: "←", data: "\u{1B}[D"),
            .send(key: "right", label: "→", data: "\u{1B}[C"),
            .send(key: "esc", label: "esc", data: "\u{1B}"),
        ] + modifiers + [
            .send(key: "tab", label: "tab", data: "\t"),
            .clear(key: "clear", label: "CLEAR"),
            .send(key: "tilde", label: "~", data: "~"),
            .send(key: "pipe", label: "|", data: "|"),
            .send(key: "slash", label: "/", data: "/"),
            .send(key: "dash", label: "-", data: "-"),
        ]
    }

    public static func itemsJSON(
        hostPlatform: TerminalHostPlatform,
        pendingModifier: TerminalPendingModifier?,
        canOperate: Bool
    ) -> String {
        guard canOperate else { return "" }
        var items = actions(for: hostPlatform).map { action in
            let isActive: Bool
            if case .modifier(_, _, let mod) = action {
                isActive = pendingModifier == mod
            } else {
                isActive = false
            }
            return TerminalAccessoryItemSpec(
                key: action.key,
                label: action.label,
                active: isActive ? true : nil
            )
        }
        items.append(TerminalAccessoryItemSpec(
            key: "paste",
            systemImage: "doc.on.clipboard",
            accessibilityLabel: "Paste",
            trailing: true
        ))
        items.append(TerminalAccessoryItemSpec(
            key: "dismiss",
            systemImage: "keyboard.chevron.compact.down",
            accessibilityLabel: "Dismiss keyboard",
            trailing: true
        ))
        guard let data = try? JSONEncoder().encode(items),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return json
    }
}

public enum TerminalSessionStatus: String, Codable, Sendable, Equatable {
    case starting
    case running
    case exited
    case error
}

public struct TerminalSessionSummary: Identifiable, Codable, Equatable, Sendable {
    public let terminalId: String
    public let cwd: String
    public let shell: String?
    public let cols: Int
    public let rows: Int
    public let status: TerminalSessionStatus
    public let exitCode: Int?
    public let hasRunningSubprocess: Bool
    public let updatedAt: Double

    public var id: String { terminalId }

    public init(
        terminalId: String,
        cwd: String,
        shell: String? = nil,
        cols: Int = 80,
        rows: Int = 24,
        status: TerminalSessionStatus = .running,
        exitCode: Int? = nil,
        hasRunningSubprocess: Bool = false,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.terminalId = terminalId
        self.cwd = cwd
        self.shell = shell
        self.cols = cols
        self.rows = rows
        self.status = status
        self.exitCode = exitCode
        self.hasRunningSubprocess = hasRunningSubprocess
        self.updatedAt = updatedAt
    }

    public var displayLabel: String {
        TerminalMenuLogic.displayLabel(for: terminalId)
    }

    public var statusLabel: String {
        TerminalMenuLogic.statusLabel(status: status, hasRunningSubprocess: hasRunningSubprocess)
    }

    public var cwdBasename: String {
        TerminalMenuLogic.basename(cwd)
    }
}

/// Ported from T3 Code's `terminalMenu.ts`.
public enum TerminalMenuLogic {
    public static let defaultTerminalID = "default"
    public static let minFontSize: Double = 8.0
    public static let maxFontSize: Double = 20.0
    public static let defaultFontSize: Double = 12.0
    public static let fontSizeStep: Double = 1.0

    public static func normalizeFontSize(_ value: Double) -> Double {
        let clamped = min(maxFontSize, max(minFontSize, value))
        return (clamped * 2).rounded() / 2
    }

    public static func displayLabel(for terminalID: String) -> String {
        if terminalID == defaultTerminalID {
            return "Terminal 1"
        }
        if terminalID.hasPrefix("terminal-"),
           let suffix = Int(terminalID.dropFirst("terminal-".count)), suffix > 0 {
            return "Terminal \(suffix)"
        }
        return terminalID
    }

    public static func statusLabel(status: TerminalSessionStatus, hasRunningSubprocess: Bool) -> String {
        switch status {
        case .running:
            return hasRunningSubprocess ? "Running" : "Ready"
        case .starting:
            return "Starting"
        case .exited:
            return "Exited"
        case .error:
            return "Error"
        }
    }

    public static func nextTerminalID(existingIDs: [String], activeID: String? = nil) -> String {
        var existing = Set(existingIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        if let activeID = activeID?.trimmingCharacters(in: .whitespacesAndNewlines), !activeID.isEmpty {
            existing.insert(activeID)
        }
        if !existing.contains(defaultTerminalID) {
            return defaultTerminalID
        }
        var index = 2
        while existing.contains("terminal-\(index)") {
            index += 1
        }
        return "terminal-\(index)"
    }

    public static func basename(_ path: String?) -> String {
        guard let path, !path.isEmpty else { return "" }
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return URL(fileURLWithPath: trimmed).lastPathComponent
    }
}

// MARK: - Wire Protocol (matching Host/riptide_terminal.py)

public enum TerminalWireCommand: Sendable, Equatable {
    case list
    case open(terminalId: String, cols: Int, rows: Int, cwd: String? = nil, restart: Bool = false)
    case write(terminalId: String, data: String)
    case resize(terminalId: String, cols: Int, rows: Int)
    case clear(terminalId: String)
    case close(terminalId: String)
    case ping

    private static let encodeLock = NSLock()
    private static let sharedEncoder = JSONEncoder()

    public func encodeJSON() throws -> Data {
        struct Payload: Encodable {
            let op: String
            var terminalId: String?
            var cols: Int?
            var rows: Int?
            var cwd: String?
            var restart: Bool?
            var data: String?
        }
        let payload: Payload
        switch self {
        case .list:
            payload = Payload(op: "list")
        case .open(let id, let cols, let rows, let cwd, let restart):
            payload = Payload(op: "open", terminalId: id, cols: cols, rows: rows, cwd: cwd, restart: restart ? true : nil)
        case .write(let id, let data):
            payload = Payload(op: "write", terminalId: id, data: data)
        case .resize(let id, let cols, let rows):
            payload = Payload(op: "resize", terminalId: id, cols: cols, rows: rows)
        case .clear(let id):
            payload = Payload(op: "clear", terminalId: id)
        case .close(let id):
            payload = Payload(op: "close", terminalId: id)
        case .ping:
            payload = Payload(op: "ping")
        }
        Self.encodeLock.lock()
        defer { Self.encodeLock.unlock() }
        return try Self.sharedEncoder.encode(payload)
    }
}

public enum TerminalWireEvent: Sendable, Equatable {
    case ready(workspace: String, hostPlatform: TerminalHostPlatform, hostname: String?, shell: String?, sessions: [TerminalSessionSummary])
    case sessions([TerminalSessionSummary])
    case snapshot(summary: TerminalSessionSummary, history: String)
    case output(terminalId: String, data: String)
    case cleared(terminalId: String)
    case exited(terminalId: String, exitCode: Int)
    case closed(terminalId: String)
    case error(terminalId: String?, message: String)
    case pong

    private static let decodeLock = NSLock()
    private static let sharedDecoder = JSONDecoder()

    public static func decodeJSON(_ data: Data) throws -> TerminalWireEvent {
        struct Envelope: Decodable {
            let event: String
            let workspace: String?
            let hostPlatform: String?
            let hostname: String?
            let shell: String?
            let sessions: [TerminalSessionSummary]?
            let terminalId: String?
            let cwd: String?
            let cols: Int?
            let rows: Int?
            let status: TerminalSessionStatus?
            let exitCode: Int?
            let hasRunningSubprocess: Bool?
            let updatedAt: Double?
            let history: String?
            let data: String?
            let message: String?
        }
        let raw: Envelope = try {
            Self.decodeLock.lock()
            defer { Self.decodeLock.unlock() }
            return try Self.sharedDecoder.decode(Envelope.self, from: data)
        }()
        switch raw.event {
        case "ready":
            return .ready(
                workspace: raw.workspace ?? "/",
                hostPlatform: TerminalHostPlatform(rawValue: raw.hostPlatform ?? "") ?? .unknown,
                hostname: raw.hostname,
                shell: raw.shell,
                sessions: raw.sessions ?? []
            )
        case "sessions":
            return .sessions(raw.sessions ?? [])
        case "snapshot":
            let summary = TerminalSessionSummary(
                terminalId: raw.terminalId ?? TerminalMenuLogic.defaultTerminalID,
                cwd: raw.cwd ?? "/",
                shell: raw.shell,
                cols: raw.cols ?? 80,
                rows: raw.rows ?? 24,
                status: raw.status ?? .running,
                exitCode: raw.exitCode,
                hasRunningSubprocess: raw.hasRunningSubprocess ?? false,
                updatedAt: raw.updatedAt ?? Date().timeIntervalSince1970
            )
            return .snapshot(summary: summary, history: raw.history ?? "")
        case "output":
            return .output(
                terminalId: raw.terminalId ?? TerminalMenuLogic.defaultTerminalID,
                data: raw.data ?? ""
            )
        case "cleared":
            return .cleared(terminalId: raw.terminalId ?? TerminalMenuLogic.defaultTerminalID)
        case "exited":
            return .exited(
                terminalId: raw.terminalId ?? TerminalMenuLogic.defaultTerminalID,
                exitCode: raw.exitCode ?? 0
            )
        case "closed":
            return .closed(terminalId: raw.terminalId ?? TerminalMenuLogic.defaultTerminalID)
        case "error":
            return .error(terminalId: raw.terminalId, message: raw.message ?? "Terminal error.")
        case "pong":
            return .pong
        default:
            return .error(terminalId: raw.terminalId, message: "Unknown terminal event: \(raw.event)")
        }
    }
}

// MARK: - Interactive Demo / Fixture Terminal Transport

/// Interactive simulated device shell for Demo mode (`RIPTIDE_DEMO=1`) and automated UI tests.
/// Speaks the exact same JSON-lines protocol as `Host/riptide_terminal.py`.
public final class FixtureTerminalTransport: JSONMessageTransport, @unchecked Sendable {
    private struct SimSession {
        let terminalId: String
        var cwd: String
        var cols: Int
        var rows: Int
        var status: TerminalSessionStatus
        var history: String
        var lineBuffer: String
        var commandHistory: [String]
        var historyIndex: Int?
        var updatedAt: Double
    }

    public let incoming: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let state = FixtureTerminalState()

    public init(deviceName: String, workspace: String = "/srv/workspace", hostPlatform: TerminalHostPlatform = .linux) {
        let (stream, cont) = AsyncThrowingStream.makeStream(of: Data.self)
        self.incoming = stream
        self.continuation = cont
        let state = self.state
        Task {
            await state.configure(
                deviceName: deviceName,
                workspace: workspace,
                hostPlatform: hostPlatform,
                emit: { payload in
                    if let data = try? JSONSerialization.data(withJSONObject: payload) {
                        cont.yield(data)
                    }
                }
            )
            await state.sendReady()
        }
    }

    public func send(_ message: Data) async throws {
        await state.handle(message)
    }

    public func close() async {
        await state.shutdown()
        continuation.finish()
    }
}

private actor FixtureTerminalState {
    private struct Session {
        let id: String
        var cwd: String
        var cols: Int
        var rows: Int
        var status: TerminalSessionStatus = .running
        var history: String = ""
        var line: String = ""
        var commands: [String] = []
        var cursor: Int? = nil
        var updatedAt: Double = Date().timeIntervalSince1970
    }

    private var deviceName = "riptide-host"
    private var workspace = "/srv/workspace"
    private var hostPlatform: TerminalHostPlatform = .linux
    private var emit: (@Sendable ([String: Any]) -> Void)?
    private var sessions: [String: Session] = [:]

    func configure(
        deviceName: String,
        workspace: String,
        hostPlatform: TerminalHostPlatform,
        emit: @escaping @Sendable ([String: Any]) -> Void
    ) {
        self.deviceName = deviceName
        self.workspace = workspace
        self.hostPlatform = hostPlatform
        self.emit = emit
    }

    func sendReady() {
        emit?([
            "event": "ready",
            "workspace": workspace,
            "hostPlatform": hostPlatform.rawValue,
            "hostname": hostnameSlug,
            "shell": "/bin/zsh",
            "sessions": sessionSummaries(),
        ])
    }

    func shutdown() {
        sessions.removeAll()
        emit = nil
    }

    private var hostnameSlug: String {
        let slug = deviceName.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return slug.isEmpty ? "riptide-host" : slug
    }

    private func prompt(for cwd: String) -> String {
        let displayCwd = cwd == workspace ? "~/workspace" : cwd
        return "\u{1B}[1;32magent@\(hostnameSlug)\u{1B}[0m:\u{1B}[1;34m\(displayCwd)\u{1B}[0m$ "
    }

    private func summaryDict(_ s: Session) -> [String: Any] {
        [
            "terminalId": s.id,
            "cwd": s.cwd,
            "shell": "/bin/zsh",
            "cols": s.cols,
            "rows": s.rows,
            "status": s.status.rawValue,
            "hasRunningSubprocess": false,
            "updatedAt": s.updatedAt,
        ]
    }

    private func sessionSummaries() -> [[String: Any]] {
        sessions.values
            .sorted { $0.updatedAt > $1.updatedAt }
            .map(summaryDict)
    }

    private func appendOutput(_ id: String, _ text: String) {
        guard var s = sessions[id], !text.isEmpty else { return }
        s.history += text
        s.updatedAt = Date().timeIntervalSince1970
        sessions[id] = s
        emit?(["event": "output", "terminalId": id, "data": text])
    }

    func handle(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = obj["op"] as? String else { return }

        if op == "ping" {
            emit?(["event": "pong"])
            return
        }
        if op == "list" {
            emit?(["event": "sessions", "sessions": sessionSummaries()])
            return
        }

        let id = (obj["terminalId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? TerminalMenuLogic.defaultTerminalID
        switch op {
        case "open":
            let cols = max(1, (obj["cols"] as? Int) ?? 80)
            let rows = max(1, (obj["rows"] as? Int) ?? 24)
            let restart = (obj["restart"] as? Bool) ?? false
            if restart || sessions[id] == nil || sessions[id]?.status != .running {
                let banner = "\u{1B}[2mConnected to \(deviceName) (\(hostnameSlug)) · /bin/zsh\u{1B}[0m\r\n" + prompt(for: workspace)
                sessions[id] = Session(id: id, cwd: workspace, cols: cols, rows: rows, history: banner)
            } else if var existing = sessions[id] {
                existing.cols = cols
                existing.rows = rows
                existing.updatedAt = Date().timeIntervalSince1970
                sessions[id] = existing
            }
            if let s = sessions[id] {
                var snap = summaryDict(s)
                snap["event"] = "snapshot"
                snap["history"] = s.history
                emit?(snap)
                emit?(["event": "sessions", "sessions": sessionSummaries()])
            }
        case "resize":
            guard var s = sessions[id] else { return }
            s.cols = max(1, (obj["cols"] as? Int) ?? s.cols)
            s.rows = max(1, (obj["rows"] as? Int) ?? s.rows)
            sessions[id] = s
        case "clear":
            guard var s = sessions[id] else { return }
            s.history = ""
            sessions[id] = s
            emit?(["event": "cleared", "terminalId": id])
            appendOutput(id, prompt(for: s.cwd))
        case "close":
            sessions.removeValue(forKey: id)
            emit?(["event": "closed", "terminalId": id])
            emit?(["event": "sessions", "sessions": sessionSummaries()])
        case "write":
            guard let input = obj["data"] as? String else { return }
            handleWrite(id: id, input: input)
        default:
            break
        }
    }

    private func handleWrite(id: String, input: String) {
        guard sessions[id]?.status == .running else { return }
        if input == "\u{1B}[A" {
            navigateHistory(id: id, delta: -1)
            return
        }
        if input == "\u{1B}[B" {
            navigateHistory(id: id, delta: 1)
            return
        }

        for scalar in input.unicodeScalars {
            guard var s = sessions[id], s.status == .running else { break }
            switch scalar.value {
            case 0x03: // Ctrl+C
                s.line = ""
                s.cursor = nil
                sessions[id] = s
                appendOutput(id, "^C\r\n" + prompt(for: s.cwd))
            case 0x0C: // Ctrl+L
                sessions[id] = s
                appendOutput(id, "\u{1B}[2J\u{1B}[H" + prompt(for: s.cwd) + s.line)
            case 0x7F, 0x08: // Backspace
                if !s.line.isEmpty {
                    s.line.removeLast()
                    sessions[id] = s
                    appendOutput(id, "\u{08} \u{08}")
                }
            case 0x0D, 0x0A: // Enter
                let command = s.line.trimmingCharacters(in: .whitespacesAndNewlines)
                s.line = ""
                s.cursor = nil
                if !command.isEmpty {
                    s.commands.append(command)
                }
                sessions[id] = s
                appendOutput(id, "\r\n")
                executeCommand(id: id, command: command)
            default:
                if scalar.value >= 0x20 {
                    let ch = String(scalar)
                    s.line.append(ch)
                    sessions[id] = s
                    appendOutput(id, ch)
                }
            }
        }
    }

    private func navigateHistory(id: String, delta: Int) {
        guard var s = sessions[id], !s.commands.isEmpty else { return }
        let eraseCount = s.line.count
        let nextIndex: Int
        if let cur = s.cursor {
            nextIndex = max(0, min(s.commands.count, cur + delta))
        } else if delta < 0 {
            nextIndex = s.commands.count - 1
        } else {
            return
        }
        let replacement = nextIndex < s.commands.count ? s.commands[nextIndex] : ""
        s.cursor = nextIndex < s.commands.count ? nextIndex : nil
        s.line = replacement
        sessions[id] = s
        let clear = String(repeating: "\u{08} \u{08}", count: eraseCount)
        appendOutput(id, clear + replacement)
    }

    private func executeCommand(id: String, command: String) {
        guard var s = sessions[id] else { return }
        if command.isEmpty {
            appendOutput(id, prompt(for: s.cwd))
            return
        }
        let parts = command.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let cmd = parts[0]
        switch cmd {
        case "pwd":
            appendOutput(id, "\(s.cwd)\r\n" + prompt(for: s.cwd))
        case "whoami":
            appendOutput(id, "agent\r\n" + prompt(for: s.cwd))
        case "uname":
            appendOutput(id, "Linux \(hostnameSlug) 6.8.0-51-generic aarch64 GNU/Linux\r\n" + prompt(for: s.cwd))
        case "ls":
            let listing = "\u{1B}[1;34mApp/\u{1B}[0m  \u{1B}[1;34mHost/\u{1B}[0m  \u{1B}[1;34mSources/\u{1B}[0m  \u{1B}[1;34mTests/\u{1B}[0m  Package.swift  README.md\r\n"
            appendOutput(id, listing + prompt(for: s.cwd))
        case "git":
            let sub = parts.count > 1 ? parts[1] : "status"
            if sub == "status" {
                let out = "On branch main\r\nYour branch is up to date with 'origin/main'.\r\n\r\nnothing to commit, working tree clean\r\n"
                appendOutput(id, out + prompt(for: s.cwd))
            } else {
                appendOutput(id, "3aa0c61 feat(runtime): support host-wide default execution runtime (#159)\r\n8e19ea0 Add generic interactive action-card MCP tool (#158)\r\n" + prompt(for: s.cwd))
            }
        case "echo":
            let body = command.dropFirst(4).trimmingCharacters(in: .whitespaces)
            appendOutput(id, "\(body)\r\n" + prompt(for: s.cwd))
        case "clear":
            appendOutput(id, "\u{1B}[2J\u{1B}[H" + prompt(for: s.cwd))
        case "help":
            appendOutput(id, "Available commands: ls, pwd, git status, git log, uname, whoami, echo, clear, exit\r\n" + prompt(for: s.cwd))
        case "exit":
            s.status = .exited
            sessions[id] = s
            appendOutput(id, "logout\r\n")
            emit?(["event": "exited", "terminalId": id, "exitCode": 0])
            emit?(["event": "sessions", "sessions": sessionSummaries()])
        default:
            appendOutput(id, "\u{1B}[33mzsh: command not found:\u{1B}[0m \(cmd)\r\n" + prompt(for: s.cwd))
        }
    }
}
