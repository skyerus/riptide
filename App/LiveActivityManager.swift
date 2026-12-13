import ActivityKit
import Foundation
import RiptideCore

/// Manages iOS ActivityKit Live Activities for `AgentActivity`,
/// mirroring T3 Code's `T3LiveActivityManager` lifecycle and APNs push token handling.
final class RiptideLiveActivityManager: @unchecked Sendable {
    static let shared = RiptideLiveActivityManager()

    private let lock = NSLock()
    private var pushTokenListener: (@Sendable (String, String) -> Void)?
    private var observerTasks: [String: Task<Void, Never>] = [:]

    func areLiveActivitiesEnabled() -> Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func setPushTokenListener(_ listener: (@Sendable (String, String) -> Void)?) {
        lock.withLock { pushTokenListener = listener }
    }

    func dismissEnded() {
        Task {
            for activity in Activity<LiveActivityAttributes>.activities
            where activity.content.state.name == AgentActivityConstants.activityName && activity.activityState == .ended {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    func activeIds() -> [String] {
        let activities = Activity<LiveActivityAttributes>.activities.filter {
            $0.content.state.name == AgentActivityConstants.activityName
                && ($0.activityState == .active || $0.activityState == .stale)
        }
        for activity in activities {
            observePushTokens(forActivityID: activity.id)
        }
        return activities.map(\.id)
    }

    func pushToken(for activityId: String) -> String? {
        guard let activity = Activity<LiveActivityAttributes>.activities.first(where: { $0.id == activityId }),
              let tokenData = activity.pushToken
        else { return nil }
        return Self.hex(tokenData)
    }

    func start(propsJson: String, staleDate: Date?, preferPushToken: Bool) async -> String? {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
        dismissEnded()
        let state = LiveActivityAttributes.ContentState(
            name: AgentActivityConstants.activityName,
            props: propsJson
        )
        let content = ActivityContent(state: state, staleDate: staleDate)
        if preferPushToken {
            do {
                let activity = try Activity.request(
                    attributes: LiveActivityAttributes(url: nil),
                    content: content,
                    pushType: .token
                )
                observePushTokens(forActivityID: activity.id)
                return activity.id
            } catch {
                // Fall back to local-only Live Activity when APNs push entitlement isn't present
                // (e.g., local debug or simulator builds).
            }
        }
        do {
            let activity = try Activity.request(
                attributes: LiveActivityAttributes(url: nil),
                content: content,
                pushType: nil
            )
            return activity.id
        } catch {
            return nil
        }
    }

    func update(activityId: String, propsJson: String, staleDate: Date?) async {
        guard let activity = Activity<LiveActivityAttributes>.activities.first(where: { $0.id == activityId }) else {
            return
        }
        let state = LiveActivityAttributes.ContentState(
            name: AgentActivityConstants.activityName,
            props: propsJson
        )
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
    }

    func end(activityId: String, finalPropsJson: String?, dismissAfter: TimeInterval) async {
        guard let activity = Activity<LiveActivityAttributes>.activities.first(where: { $0.id == activityId }) else {
            return
        }
        cancelObserver(for: activityId)
        if let finalPropsJson {
            let state = LiveActivityAttributes.ContentState(
                name: AgentActivityConstants.activityName,
                props: finalPropsJson
            )
            let dismissalDate = Date().addingTimeInterval(dismissAfter)
            await activity.end(
                ActivityContent(state: state, staleDate: nil),
                dismissalPolicy: .after(dismissalDate)
            )
        } else {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    func endAll() async {
        let activities = Activity<LiveActivityAttributes>.activities.filter {
            $0.content.state.name == AgentActivityConstants.activityName
        }
        for activity in activities {
            cancelObserver(for: activity.id)
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func observePushTokens(forActivityID activityId: String) {
        let alreadyObserving = lock.withLock { observerTasks[activityId] != nil }
        guard !alreadyObserving else { return }

        let task = Task { [weak self] in
            guard let activity = Activity<LiveActivityAttributes>.activities.first(where: { $0.id == activityId }) else {
                self?.cancelObserver(for: activityId)
                return
            }
            for await tokenData in activity.pushTokenUpdates {
                guard let self else { return }
                let token = Self.hex(tokenData)
                let listener = self.lock.withLock { self.pushTokenListener }
                listener?(activityId, token)
            }
            self?.cancelObserver(for: activityId)
        }
        lock.withLock { observerTasks[activityId] = task }
    }

    private func cancelObserver(for activityId: String) {
        let task = lock.withLock { observerTasks.removeValue(forKey: activityId) }
        task?.cancel()
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// Bridges `WorkspaceState` agent turn/attention state into iOS Live Activities.
@MainActor
final class WorkspaceLiveActivityCoordinator {
    private let manager: RiptideLiveActivityManager
    private var previousActive: [WorkspaceChatID: AgentActivityInput] = [:]
    private var recentTerminals: [WorkspaceChatID: AgentActivityInput] = [:]
    private var lastPublishedProps: String?
    private var syncTask: Task<Void, Never>?
    private var tokenListenerInstalled = false

    init(manager: RiptideLiveActivityManager = .shared) {
        self.manager = manager
    }

    func activate(alerts: WorkspaceAlerts) {
        guard !tokenListenerInstalled else { return }
        tokenListenerInstalled = true
        manager.setPushTokenListener { [weak alerts] _, token in
            Task { @MainActor in
                alerts?.updateLiveActivityToken(token)
            }
        }
    }

    func handleForeground(workspace: WorkspaceState) {
        manager.dismissEnded()
        if let activeID = manager.activeIds().first, let token = manager.pushToken(for: activeID) {
            workspace.alerts.updateLiveActivityToken(token)
        }
        sync(workspace: workspace)
    }

    func sync(workspace: WorkspaceState) {
        let enabled = workspace.alerts.policy.liveActivities
        let preferPushToken = workspace.alerts.pushAvailable
        let now = Date()

        #if DEBUG
        if let demoPayload = Self.debugFixturePayload(now: now) {
            scheduleSync(enabled: enabled, payload: demoPayload, preferPushToken: false, alerts: workspace.alerts)
            return
        }
        #endif

        let currentActive = workspace.liveActivitySnapshotInputs
        let currentActiveByChat = Dictionary(uniqueKeysWithValues: currentActive.map { ($0.chat, $0) })

        // Any chat that transitioned from active to idle becomes a recent terminal row for 15m.
        for (chat, previous) in previousActive where currentActiveByChat[chat] == nil {
            let phase: AgentActivityPhase = workspace.hasTurnError(for: chat) ? .failed : .completed
            recentTerminals[chat] = AgentActivityInput(
                chat: chat,
                agentName: previous.agentName,
                threadTitle: previous.threadTitle,
                modelTitle: previous.modelTitle,
                phase: phase,
                updatedAt: now
            )
        }
        // Clear terminal records for chats that became active again or expired.
        for chat in currentActiveByChat.keys {
            recentTerminals.removeValue(forKey: chat)
        }
        recentTerminals = recentTerminals.filter { AgentActivityAggregator.isRecentTerminal($0.value, now: now) }
        previousActive = currentActiveByChat

        let allInputs = currentActive + Array(recentTerminals.values)
        let payload = AgentActivityAggregator.makePayload(states: allInputs, now: now)
        scheduleSync(enabled: enabled, payload: payload, preferPushToken: preferPushToken, alerts: workspace.alerts)
    }

    private struct PendingSync {
        let enabled: Bool
        let payload: AgentActivityPayload?
        let preferPushToken: Bool
        weak var alerts: WorkspaceAlerts?
    }

    private var pendingSync: PendingSync?

    private func scheduleSync(
        enabled: Bool,
        payload: AgentActivityPayload?,
        preferPushToken: Bool,
        alerts: WorkspaceAlerts
    ) {
        pendingSync = PendingSync(enabled: enabled, payload: payload, preferPushToken: preferPushToken, alerts: alerts)
        guard syncTask == nil else { return }
        syncTask = Task { [weak self] in
            while let self, let next = self.pendingSync {
                self.pendingSync = nil
                await self.apply(
                    enabled: next.enabled,
                    payload: next.payload,
                    preferPushToken: next.preferPushToken,
                    alerts: next.alerts
                )
            }
            self?.syncTask = nil
        }
    }

    private func apply(
        enabled: Bool,
        payload: AgentActivityPayload?,
        preferPushToken: Bool,
        alerts: WorkspaceAlerts?
    ) async {
        guard enabled else {
            lastPublishedProps = nil
            await manager.endAll()
            alerts?.updateLiveActivityToken(nil)
            return
        }

        let activeIds = manager.activeIds()

        guard let payload else {
            if !activeIds.isEmpty {
                lastPublishedProps = nil
                await manager.endAll()
                alerts?.updateLiveActivityToken(nil)
            }
            return
        }

        let activeCount = payload.activeCount ?? 0
        guard let propsJson = payload.encodedJSONString() else { return }

        if activeCount > 0 {
            let staleDate = Date().addingTimeInterval(AgentActivityConstants.staleAfterSeconds)
            if let existingID = activeIds.first {
                guard propsJson != lastPublishedProps else { return }
                lastPublishedProps = propsJson
                await manager.update(activityId: existingID, propsJson: propsJson, staleDate: staleDate)
            } else {
                lastPublishedProps = propsJson
                if let startedID = await manager.start(
                    propsJson: propsJson,
                    staleDate: staleDate,
                    preferPushToken: preferPushToken
                ), let token = manager.pushToken(for: startedID) {
                    alerts?.updateLiveActivityToken(token)
                }
            }
        } else {
            // All agents finished: transition active Live Activity to terminal summary and dismiss after 5 minutes.
            guard let existingID = activeIds.first else {
                lastPublishedProps = nil
                return
            }
            lastPublishedProps = nil
            await manager.end(
                activityId: existingID,
                finalPropsJson: propsJson,
                dismissAfter: AgentActivityConstants.dismissAfterSeconds
            )
            alerts?.updateLiveActivityToken(nil)
        }
    }

    #if DEBUG
    private static func debugFixturePayload(now: Date) -> AgentActivityPayload? {
        guard let mode = ProcessInfo.processInfo.environment["RIPTIDE_LIVE_ACTIVITY_DEMO"], !mode.isEmpty else {
            return nil
        }
        if mode == "done" {
            let completed = AgentActivityInput(
                chat: WorkspaceChatID(workspace: "hermes", chat: "demo-hermes-main"),
                agentName: "Hermes",
                threadTitle: "Release readiness audit",
                phase: .completed,
                updatedAt: now
            )
            return AgentActivityAggregator.makePayload(states: [], terminalState: completed, now: now)
        }
        let inputs: [AgentActivityInput] = [
            AgentActivityInput(
                chat: WorkspaceChatID(workspace: "hermes", chat: "demo-hermes-main"),
                agentName: "Hermes",
                threadTitle: "Deploy staging build",
                phase: .waitingForApproval,
                updatedAt: now
            ),
            AgentActivityInput(
                chat: WorkspaceChatID(workspace: "codex", chat: "demo-codex-main"),
                agentName: "Codex",
                threadTitle: "Refactor relay transport",
                phase: .running,
                updatedAt: now.addingTimeInterval(-45)
            ),
            AgentActivityInput(
                chat: WorkspaceChatID(workspace: "openclaw", chat: "demo-openclaw-main"),
                agentName: "OpenClaw",
                threadTitle: "Summarize weekly metrics",
                phase: .running,
                updatedAt: now.addingTimeInterval(-90)
            ),
        ]
        return AgentActivityAggregator.makePayload(states: inputs, now: now)
    }
    #endif
}
