import Foundation
import Observation
import RiptideCore
import UIKit

struct TerminalPresentation: Identifiable, Equatable {
    let id = UUID()
    let workspaceID: String
    let deviceName: String
    let sourceChat: WorkspaceChatID?
    let initialTerminalID: String?
}

@MainActor @Observable
final class DeviceTerminalController {
    enum ConnectionState: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    struct StreamBuffer {
        static let maxBytes = 512 * 1024
        var resetGeneration: Int = 0
        var chunks: [String] = []
        var totalBytes: Int = 0
        var baseSequence: Int = 0
        var endSequence: Int = 0

        mutating func reset(with text: String) {
            resetGeneration += 1
            chunks.removeAll(keepingCapacity: true)
            totalBytes = 0
            baseSequence = 0
            endSequence = 0
            if !text.isEmpty {
                let bounded = text.utf8.count > Self.maxBytes ? String(text.utf8.suffix(Self.maxBytes)) ?? text : text
                chunks.append(bounded)
                totalBytes = bounded.utf8.count
                endSequence = 1
            }
        }

        mutating func append(_ text: String) {
            guard !text.isEmpty else { return }
            chunks.append(text)
            totalBytes += text.utf8.count
            endSequence += 1
            // Keep bounded memory and chunk count while preserving latest output.
            while chunks.count > 1 && (totalBytes > Self.maxBytes || chunks.count > 1500) {
                let removed = chunks.removeFirst()
                totalBytes = max(0, totalBytes - removed.utf8.count)
                baseSequence += 1
            }
        }

        func slice(after sequence: Int) -> String {
            let startOffset = max(0, sequence - baseSequence)
            guard startOffset < chunks.count else { return "" }
            if startOffset == 0 && chunks.count == 1 { return chunks[0] }
            return chunks[startOffset...].joined()
        }
    }

    let workspaceID: String
    var deviceName: String
    private(set) var workspacePath: String
    private(set) var hostname: String?
    private(set) var hostPlatform: TerminalHostPlatform
    private(set) var connectionState: ConnectionState = .idle
    private(set) var sessions: [TerminalSessionSummary] = []
    private(set) var activeTerminalID: String = TerminalMenuLogic.defaultTerminalID
    @ObservationIgnored private var buffers: [String: StreamBuffer] = [:]
    private(set) var sessionErrors: [String: String] = [:]
    var pendingModifier: TerminalPendingModifier? = nil
    var resetInputToken: Int = 0
    var dismissKeyboardToken: Int = 0
    var focusRequestToken: Int = 0
    var captureRequestToken: Int = 0

    @ObservationIgnored private var transport: (any JSONMessageTransport)?
    @ObservationIgnored private var readerTask: Task<Void, Never>?
    @ObservationIgnored private var writerTask: Task<Void, Never>?
    @ObservationIgnored private var writeContinuation: AsyncStream<Data>.Continuation?
    @ObservationIgnored private var surfaceSink: (terminalID: String, handler: (String, Bool) -> Void)?
    @ObservationIgnored private var cachedAccessoryKey: (TerminalHostPlatform, TerminalPendingModifier?, Bool)?
    @ObservationIgnored private var cachedAccessoryJSONValue: String = ""
    @ObservationIgnored private var lastGridByTerminal: [String: (cols: Int, rows: Int)] = [:]
    @ObservationIgnored private var currentGrid: (cols: Int, rows: Int) = (80, 24)
    @ObservationIgnored private var openedOnConnection = Set<String>()
    @ObservationIgnored private var pendingInitialOpen = false
    @ObservationIgnored private var isDisconnecting = false

    init(workspaceID: String, deviceName: String, defaultWorkspace: String) {
        self.workspaceID = workspaceID
        self.deviceName = deviceName
        self.workspacePath = defaultWorkspace
        self.hostPlatform = TerminalHostPlatform.infer(from: deviceName)
    }

    var activeSummary: TerminalSessionSummary? {
        sessions.first { $0.terminalId == activeTerminalID }
    }

    var activeBuffer: StreamBuffer {
        buffers[activeTerminalID] ?? StreamBuffer()
    }

    var activeStatus: TerminalSessionStatus {
        activeSummary?.status ?? (connectionState == .connected ? .starting : .starting)
    }

    var activeError: String? {
        sessionErrors[activeTerminalID]
    }

    var isActiveRunning: Bool {
        let status = activeStatus
        return connectionState == .connected && (status == .running || status == .starting)
    }

    var activeDisplayLabel: String {
        TerminalMenuLogic.displayLabel(for: activeTerminalID)
    }

    var subtitleText: String {
        switch connectionState {
        case .idle, .connecting:
            return "Connecting · \(deviceName)"
        case .failed:
            return "Offline · \(deviceName)"
        case .connected:
            let status = TerminalMenuLogic.statusLabel(
                status: activeStatus,
                hasRunningSubprocess: activeSummary?.hasRunningSubprocess ?? false
            )
            let location = activeSummary.map(\.cwdBasename).flatMap { $0.isEmpty ? nil : $0 } ?? deviceName
            return "\(status) · \(location)"
        }
    }

    var sharedGrid: [Int] {
        guard let summary = activeSummary, summary.cols > 0, summary.rows > 0 else { return [] }
        return [summary.cols, summary.rows]
    }

    func attachSurface(terminalID: String, handler: @escaping (String, Bool) -> Void) {
        surfaceSink = (terminalID, handler)
        let snapshotText = (buffers[terminalID] ?? StreamBuffer()).slice(after: 0)
        handler(snapshotText, true)
    }

    func detachSurface() {
        surfaceSink = nil
    }

    var accessoryJSON: String {
        let key = (hostPlatform, pendingModifier, isActiveRunning)
        if let cached = cachedAccessoryKey, cached.0 == key.0 && cached.1 == key.1 && cached.2 == key.2 {
            return cachedAccessoryJSONValue
        }
        let encoded = TerminalAccessoryLayout.itemsJSON(
            hostPlatform: key.0,
            pendingModifier: key.1,
            canOperate: key.2
        )
        cachedAccessoryKey = key
        cachedAccessoryJSONValue = encoded
        return encoded
    }

    func ensureConnected(
        initialTerminalID: String? = nil,
        makeTransport: () -> (any JSONMessageTransport)?
    ) {
        if let requested = initialTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
            activeTerminalID = requested
        }
        if connectionState == .connected {
            if !openedOnConnection.contains(activeTerminalID) {
                openSession(activeTerminalID, restart: false)
            }
            return
        }
        if connectionState == .connecting {
            return
        }
        reconnect(makeTransport: makeTransport)
    }

    func reconnect(makeTransport: () -> (any JSONMessageTransport)?) {
        disconnect(resetState: false)
        guard let newTransport = makeTransport() else {
            connectionState = .failed("This device requires a paired SSH key to open a terminal.")
            return
        }
        isDisconnecting = false
        transport = newTransport
        connectionState = .connecting
        openedOnConnection.removeAll()
        sessionErrors.removeAll()
        pendingInitialOpen = true

        let (outboundStream, outboundContinuation) = AsyncStream<Data>.makeStream()
        writeContinuation = outboundContinuation
        writerTask = Task.detached(priority: .userInitiated) {
            for await payload in outboundStream {
                if Task.isCancelled { break }
                try? await newTransport.send(payload)
            }
        }

        readerTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                for try await frame in newTransport.incoming {
                    if Task.isCancelled { break }
                    guard let event = try? TerminalWireEvent.decodeJSON(frame) else { continue }
                    await MainActor.run { [weak self] in
                        self?.handle(event: event)
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled, !self.isDisconnecting else { return }
                    self.connectionState = .failed("The terminal connection closed.")
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled, !self.isDisconnecting else { return }
                    self.connectionState = .failed(error.localizedDescription)
                }
            }
        }
    }

    func disconnect(resetState: Bool = true) {
        isDisconnecting = true
        readerTask?.cancel()
        readerTask = nil
        writeContinuation?.finish()
        writeContinuation = nil
        writerTask?.cancel()
        writerTask = nil
        let existing = transport
        transport = nil
        openedOnConnection.removeAll()
        if let existing {
            Task { await existing.close() }
        }
        if resetState {
            connectionState = .idle
            sessions.removeAll()
            buffers.removeAll()
            sessionErrors.removeAll()
            pendingModifier = nil
        }
    }

    func selectSession(_ terminalID: String) {
        guard terminalID != activeTerminalID || !openedOnConnection.contains(terminalID) else { return }
        activeTerminalID = terminalID
        pendingModifier = nil
        sessionErrors[terminalID] = nil
        if connectionState == .connected && !openedOnConnection.contains(terminalID) {
            openSession(terminalID, restart: false)
        }
    }

    func openNewSession() {
        let nextID = TerminalMenuLogic.nextTerminalID(
            existingIDs: sessions.map(\.terminalId),
            activeID: activeTerminalID
        )
        activeTerminalID = nextID
        pendingModifier = nil
        sessionErrors[nextID] = nil
        openSession(nextID, restart: false)
    }

    func restartActiveSession() {
        pendingModifier = nil
        sessionErrors[activeTerminalID] = nil
        openSession(activeTerminalID, restart: true)
    }

    func clearActiveSession() {
        pendingModifier = nil
        send(.clear(terminalId: activeTerminalID))
    }

    func closeActiveSession() -> Bool {
        let closingID = activeTerminalID
        pendingModifier = nil
        send(.close(terminalId: closingID))
        openedOnConnection.remove(closingID)
        buffers.removeValue(forKey: closingID)
        sessionErrors.removeValue(forKey: closingID)
        sessions.removeAll { $0.terminalId == closingID }
        if let fallback = sessions.first(where: { $0.status == .running || $0.status == .starting }) ?? sessions.first {
            activeTerminalID = fallback.terminalId
            if !openedOnConnection.contains(fallback.terminalId) {
                openSession(fallback.terminalId, restart: false)
            }
            return false
        }
        activeTerminalID = TerminalMenuLogic.defaultTerminalID
        return true
    }

    func reportGrid(cols: Int, rows: Int) {
        let normalized = (max(1, cols), max(1, rows))
        currentGrid = normalized
        guard connectionState == .connected else { return }
        let id = activeTerminalID
        if let prev = lastGridByTerminal[id], prev.cols == normalized.0, prev.rows == normalized.1 {
            return
        }
        lastGridByTerminal[id] = normalized
        send(.resize(terminalId: id, cols: normalized.0, rows: normalized.1))
    }

    func sendInput(_ data: String) {
        guard isActiveRunning, !data.isEmpty else { return }
        if let modifier = pendingModifier {
            pendingModifier = nil
            let resolved = TerminalInputEncoder.resolveModifiedInput(
                data: data,
                modifier: modifier,
                hostPlatform: hostPlatform
            )
            switch resolved {
            case .paste:
                if let text = UIPasteboard.general.string, !text.isEmpty {
                    pasteText(text)
                }
            case .write(let encoded):
                send(.write(terminalId: activeTerminalID, data: encoded))
            }
            return
        }
        send(.write(terminalId: activeTerminalID, data: data))
    }

    func pasteText(_ rawText: String) {
        guard isActiveRunning else { return }
        pendingModifier = nil
        let encoded = TerminalInputEncoder.encodePaste(rawText)
        guard !encoded.isEmpty else { return }
        let id = activeTerminalID
        let chunkSize = 4096
        if encoded.utf8.count <= chunkSize {
            send(.write(terminalId: id, data: encoded))
            return
        }
        Task { [weak self] in
            var index = encoded.startIndex
            while index < encoded.endIndex {
                guard let self, self.isActiveRunning else { return }
                let end = encoded.index(index, offsetBy: chunkSize, limitedBy: encoded.endIndex) ?? encoded.endIndex
                let slice = String(encoded[index..<end])
                self.send(.write(terminalId: id, data: slice))
                index = end
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    func handleAccessoryAction(_ key: String) {
        if key == "dismiss" {
            dismissKeyboardToken += 1
            return
        }
        resetInputToken += 1
        if key == "paste" {
            pendingModifier = nil
            if let text = UIPasteboard.general.string, !text.isEmpty {
                pasteText(text)
            }
            return
        }
        let actions = TerminalAccessoryLayout.actions(for: hostPlatform)
        guard let action = actions.first(where: { $0.key == key }) else { return }
        switch action {
        case .modifier(_, _, let mod):
            pendingModifier = (pendingModifier == mod) ? nil : mod
        case .clear:
            clearActiveSession()
        case .send(_, _, let data):
            sendInput(data)
        }
    }

    func openSession(_ terminalID: String, restart: Bool) {
        openedOnConnection.insert(terminalID)
        let grid = lastGridByTerminal[terminalID] ?? currentGrid
        send(.open(terminalId: terminalID, cols: grid.cols, rows: grid.rows, cwd: nil, restart: restart))
    }

    private func send(_ command: TerminalWireCommand) {
        guard let writeContinuation, let payload = try? command.encodeJSON() else { return }
        writeContinuation.yield(payload)
    }

    private func handle(event: TerminalWireEvent) {
        switch event {
        case .ready(let workspace, let platform, let hostname, _, let listed):
            self.workspacePath = workspace
            if platform != .unknown {
                self.hostPlatform = platform
            }
            self.hostname = hostname
            self.sessions = listed
            self.connectionState = .connected
            if pendingInitialOpen {
                pendingInitialOpen = false
                openSession(activeTerminalID, restart: false)
            }

        case .sessions(let listed):
            self.sessions = listed

        case .snapshot(let summary, let history):
            upsertSession(summary)
            var buffer = buffers[summary.terminalId] ?? StreamBuffer()
            buffer.reset(with: history)
            buffers[summary.terminalId] = buffer
            sessionErrors[summary.terminalId] = nil
            if surfaceSink?.terminalID == summary.terminalId {
                surfaceSink?.handler(history, true)
            }

        case .output(let terminalID, let data):
            var buffer = buffers[terminalID] ?? StreamBuffer()
            buffer.append(data)
            buffers[terminalID] = buffer
            if !data.isEmpty, surfaceSink?.terminalID == terminalID {
                surfaceSink?.handler(data, false)
            }

        case .cleared(let terminalID):
            var buffer = buffers[terminalID] ?? StreamBuffer()
            buffer.reset(with: "")
            buffers[terminalID] = buffer
            if surfaceSink?.terminalID == terminalID {
                surfaceSink?.handler("", true)
            }

        case .exited(let terminalID, let exitCode):
            if let index = sessions.firstIndex(where: { $0.terminalId == terminalID }) {
                let prev = sessions[index]
                sessions[index] = TerminalSessionSummary(
                    terminalId: prev.terminalId,
                    cwd: prev.cwd,
                    shell: prev.shell,
                    cols: prev.cols,
                    rows: prev.rows,
                    status: .exited,
                    exitCode: exitCode,
                    hasRunningSubprocess: false,
                    updatedAt: Date().timeIntervalSince1970
                )
            }

        case .closed(let terminalID):
            openedOnConnection.remove(terminalID)
            buffers.removeValue(forKey: terminalID)
            sessions.removeAll { $0.terminalId == terminalID }

        case .error(let terminalID, let message):
            if let terminalID {
                sessionErrors[terminalID] = message
            } else {
                connectionState = .failed(message)
            }

        case .pong:
            break
        }
    }

    private func upsertSession(_ summary: TerminalSessionSummary) {
        if let index = sessions.firstIndex(where: { $0.terminalId == summary.terminalId }) {
            sessions[index] = summary
        } else {
            sessions.insert(summary, at: 0)
        }
    }
}

@MainActor @Observable
final class TerminalWorkspaceStore {
    private static let fontSizeKey = "app.riptide.terminalFontSize.v1"
    private let defaults: UserDefaults
    private var controllers: [String: DeviceTerminalController] = [:]

    var fontSize: Double {
        didSet {
            let normalized = TerminalMenuLogic.normalizeFontSize(fontSize)
            if fontSize != normalized {
                fontSize = normalized
                return
            }
            defaults.set(normalized, forKey: Self.fontSizeKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.object(forKey: Self.fontSizeKey) as? Double
        self.fontSize = TerminalMenuLogic.normalizeFontSize(stored ?? TerminalMenuLogic.defaultFontSize)
    }

    func adjustFontSize(delta: Double) {
        fontSize = TerminalMenuLogic.normalizeFontSize(fontSize + delta)
    }

    func controller(for workspaceID: String, deviceName: String, defaultWorkspace: String) -> DeviceTerminalController {
        if let existing = controllers[workspaceID] {
            existing.deviceName = deviceName
            return existing
        }
        let created = DeviceTerminalController(
            workspaceID: workspaceID,
            deviceName: deviceName,
            defaultWorkspace: defaultWorkspace
        )
        controllers[workspaceID] = created
        return created
    }

    func liveSessions(for workspaceID: String) -> [TerminalSessionSummary] {
        guard let controller = controllers[workspaceID], controller.connectionState == .connected else {
            return []
        }
        return controller.sessions.filter { $0.status == .running || $0.status == .starting }
    }

    func liveSessionCount(for workspaceID: String) -> Int {
        liveSessions(for: workspaceID).count
    }

    func forget(_ workspaceID: String) {
        controllers.removeValue(forKey: workspaceID)?.disconnect()
    }
}
