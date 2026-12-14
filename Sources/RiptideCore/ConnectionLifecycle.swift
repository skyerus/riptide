import Foundation
import Network
import Synchronization

public enum ConnectionPhase: Equatable, Sendable {
    case idle
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case offline(String?)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isOffline: Bool {
        if case .offline = self { return true }
        return false
    }

    public var isConnectingOrReconnecting: Bool {
        switch self {
        case .connecting, .reconnecting:
            return true
        case .idle, .connected, .offline:
            return false
        }
    }

    public var statusLabel: String? {
        switch self {
        case .idle, .connected:
            return nil
        case .connecting:
            return "Connecting…"
        case .reconnecting(let attempt):
            return attempt > 1 ? "Reconnecting (\(attempt))…" : "Reconnecting…"
        case .offline(let reason):
            if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return reason
            }
            return "Offline"
        }
    }
}

public struct WorkspaceConnectionSummaryInput: Equatable, Sendable {
    public let hostKey: SSHHostKey?
    public let phase: ConnectionPhase

    public init(hostKey: SSHHostKey?, phase: ConnectionPhase) {
        self.hostKey = hostKey
        self.phase = phase
    }
}

public enum WorkspaceConnectionStatus: Equatable, Sendable {
    case connected
    case connecting
    case reconnecting
    case offline(String?)

    /// Aggregates per-agent phases into the global header pill status.
    ///
    /// Once at least one agent on a shared mux host (`SSHHostKey`) is `.connected`, degraded
    /// background siblings on that same host (`.connecting`, `.reconnecting`, or `.offline`)
    /// do not hold the global header pill hostage—their individual status dots and chat headers
    /// still report their own phase.
    public static func aggregate(
        entries: [WorkspaceConnectionSummaryInput],
        initialConnectGraceElapsed: Bool
    ) -> Self {
        guard !entries.isEmpty else { return .connected }

        let liveSharedHosts = Set(
            entries.compactMap { entry -> SSHHostKey? in
                guard entry.phase.isConnected else { return nil }
                return entry.hostKey
            }
        )

        func isBlocking(_ entry: WorkspaceConnectionSummaryInput) -> Bool {
            guard let hostKey = entry.hostKey else { return true }
            return !liveSharedHosts.contains(hostKey)
        }

        if entries.contains(where: { entry in
            guard case .reconnecting = entry.phase else { return false }
            return isBlocking(entry)
        }) {
            return .reconnecting
        }

        if entries.contains(where: { $0.phase == .connecting && isBlocking($0) }) {
            // Avoid flashing "Connecting…" during a fast WSS cold-open handshake (~150–300 ms).
            if !initialConnectGraceElapsed {
                return .connected
            }
            return .connecting
        }

        for entry in entries {
            if case .offline(let reason) = entry.phase, isBlocking(entry) {
                return .offline(reason)
            }
        }

        return .connected
    }
}

public enum AppWakeupKind: Equatable, Sendable {
    /// Backgrounded briefly (< 10s): perform a fast liveness probe on the existing socket.
    case probe
    /// Backgrounded long enough (>= 10s) that iOS likely suspended sockets: immediately reconnect.
    case reconnect

    public static func classify(
        backgroundedAt: Date?,
        now: Date = .now,
        longBackgroundThreshold: TimeInterval = 10
    ) -> AppWakeupKind? {
        // iOS goes inactive without suspending for Control Center, alerts, and the app switcher.
        guard let backgroundedAt else { return nil }
        return now.timeIntervalSince(backgroundedAt) >= longBackgroundThreshold ? .reconnect : .probe
    }

    /// Speculative parallel replacement delay for shared host mux wakeups.
    ///
    /// Brief background intervals (< 10s) give the existing socket a 120ms ping head start so
    /// healthy sockets stay untouched. Once backgrounded >= 20s (past the daemon's 15s WebSocket
    /// ping timeout), dial a fresh replacement immediately at t=0ms in parallel with the ping.
    public static func replacementDelay(
        backgroundedAt: Date?,
        now: Date = .now,
        longBackgroundThreshold: TimeInterval = 10,
        immediateReplacementThreshold: TimeInterval = 20
    ) -> Duration {
        guard let backgroundedAt else { return .milliseconds(120) }
        let elapsed = now.timeIntervalSince(backgroundedAt)
        if elapsed >= immediateReplacementThreshold {
            return .zero
        }
        if elapsed >= longBackgroundThreshold {
            return .milliseconds(50)
        }
        return .milliseconds(120)
    }
}

public enum ReconnectBackoff: Sendable {
    public static let schedule: [Duration] = [
        .milliseconds(500),
        .milliseconds(1_500),
        .seconds(3),
        .seconds(6),
        .seconds(10),
        .seconds(15)
    ]

    public static func delay(forAttempt attempt: Int) -> Duration {
        guard !schedule.isEmpty else { return .seconds(15) }
        let index = min(max(attempt - 1, 0), schedule.count - 1)
        return schedule[index]
    }
}

public struct NetworkPathSnapshot: Equatable, Sendable {
    public let isSatisfied: Bool
    public let interfaceSignature: String

    public init(isSatisfied: Bool, interfaceSignature: String) {
        self.isSatisfied = isSatisfied
        self.interfaceSignature = interfaceSignature
    }

    init(_ path: NWPath) {
        isSatisfied = path.status == .satisfied
        var names: [String] = []
        if path.usesInterfaceType(.wifi) { names.append("wifi") }
        if path.usesInterfaceType(.cellular) { names.append("cellular") }
        if path.usesInterfaceType(.wiredEthernet) { names.append("wired") }
        if path.usesInterfaceType(.loopback) { names.append("loopback") }
        if path.usesInterfaceType(.other) { names.append("other") }
        interfaceSignature = names.joined(separator: ",")
    }
}

public final class NetworkReachabilityMonitor: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var monitor: NWPathMonitor?
        var lastSnapshot: NetworkPathSnapshot?
        var isSatisfied = true
        var continuation: AsyncStream<Void>.Continuation?
    }

    public let restoredEvents: AsyncStream<Void>
    private let queue = DispatchQueue(label: "app.riptide.network-reachability", qos: .utility)
    private let onRestored: (@Sendable () -> Void)?
    private let state: Mutex<State>

    public init(onRestored: (@Sendable () -> Void)? = nil) {
        self.onRestored = onRestored
        var streamContinuation: AsyncStream<Void>.Continuation?
        restoredEvents = AsyncStream { continuation in
            streamContinuation = continuation
        }
        state = Mutex(State(continuation: streamContinuation))
    }

    deinit {
        stop()
        state.withLock { $0.continuation?.finish() }
    }

    public var isSatisfied: Bool {
        state.withLock(\.isSatisfied)
    }

    public func start() {
        let monitor = NWPathMonitor()
        let started: Bool = state.withLock { current in
            guard current.monitor == nil else { return false }
            current.monitor = monitor
            return true
        }
        guard started else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handle(snapshot: NetworkPathSnapshot(path))
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        let existing: NWPathMonitor? = state.withLock { current in
            let active = current.monitor
            current.monitor = nil
            current.lastSnapshot = nil
            return active
        }
        existing?.pathUpdateHandler = nil
        existing?.cancel()
    }

    public static func shouldNotifyRestored(
        from previous: NetworkPathSnapshot?,
        to current: NetworkPathSnapshot
    ) -> Bool {
        guard let previous, current.isSatisfied else { return false }
        return !previous.isSatisfied || previous.interfaceSignature != current.interfaceSignature
    }

    func handle(snapshot: NetworkPathSnapshot) {
        let notify: (shouldNotify: Bool, continuation: AsyncStream<Void>.Continuation?) = state.withLock { current in
            let previous = current.lastSnapshot
            current.lastSnapshot = snapshot
            current.isSatisfied = snapshot.isSatisfied
            return (Self.shouldNotifyRestored(from: previous, to: snapshot), current.continuation)
        }
        guard notify.shouldNotify else { return }
        onRestored?()
        notify.continuation?.yield(())
    }
}
