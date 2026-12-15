import CryptoKit
import Observation
import RiptideCore
import SwiftUI
import UserNotifications
import UIKit

struct WorkspaceChatNotification: Sendable {
    let chat: WorkspaceChatID
    let date: Date
    let replyPreview: String?
    let replyLocator: NotificationReplyLocator?

    init?(_ notification: UNNotification) {
        let content = notification.request.content
        guard let workspace = content.userInfo["workspace"] as? String,
              let session = content.userInfo["chat"] as? String,
              (1...200).contains(workspace.utf8.count), (1...300).contains(session.utf8.count) else { return nil }
        chat = WorkspaceChatID(workspace: workspace, chat: session)
        date = notification.date
        replyLocator = (content.userInfo["replyEventID"] as? String).flatMap {
            NotificationReplyLocator(workspace: workspace, chat: session, eventID: $0)
        }
        let body = NotificationPreviewText.renderedNotificationBody(content.body)
        // Existing push senders put the reply excerpt in the alert body and use fixed text for other alerts.
        replyPreview = (1...180).contains(body.unicodeScalars.count) &&
            !AttentionReason.allCases.contains { $0.title == body } ? body : nil
    }
}

@MainActor
final class RiptideNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var opened: ((WorkspaceChatNotification?) -> Void)?
    static var received: ((WorkspaceChatNotification) -> Void)?
    static var shouldPresentInForeground: ((WorkspaceChatNotification) -> Bool)?
    static var receivedToken: ((String) -> Void)?
    static var failedRegistration: (() -> Void)?
    static var pendingOpen: (WorkspaceChatNotification?, Bool)?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Self.receivedToken?(token.map { String(format: "%02x", $0) }.joined())
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Self.failedRegistration?()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        guard let route = WorkspaceChatNotification(notification) else { return [] }
        return await MainActor.run {
            if route.replyPreview != nil || route.replyLocator != nil {
                Self.received?(route)
            }
            guard Self.shouldPresentInForeground?(route) == true else { return [] }
            return [.banner, .list, .sound]
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let route = WorkspaceChatNotification(response.notification)
        Task { @MainActor in
            if let opened = Self.opened { opened(route) }
            else { Self.pendingOpen = (route, true) }
            // UIKit uses the completion handler to update the app's foreground snapshot.
            completionHandler()
        }
    }
}

@MainActor @Observable
final class WorkspaceAlerts {
    private let defaults = UserDefaults.standard
    private let center = UNUserNotificationCenter.current()
    private let credentialID = UUID(uuidString: "00000000-0000-4000-8000-000000000021")!
    private let deviceID: UUID
    private var recent: [WorkspaceAttention.ID: Date] = [:]
    private var revision = 0
    private var token: String?
    private var liveActivityToken: String?
    @ObservationIgnored private var registrationTask: Task<Void, Never>?
    @ObservationIgnored private var changingRelay = false
    private(set) var relayAddress: String
    private(set) var policy: AttentionPolicy
    private(set) var message: String?
    private(set) var pushEnabled = false
    private var pushWorkspaces = Set<String>()
    private struct CallMute {
        let id: UUID
        let chat: WorkspaceChatID
        let updatePush: ((Bool) async throws -> Void)?
        let renewal: Task<Void, Never>?
    }

    @ObservationIgnored private var callMute: CallMute?
    @ObservationIgnored private var callMuteCleanup: Task<Void, Never>?
    weak var remotes: RemoteStore?
    var visibleChat: (() -> WorkspaceChatID?)?
    var openWorkspace: ((WorkspaceChatNotification?) -> Void)?
    var preloadReply: ((WorkspaceChatNotification) -> Void)?

    init() {
        policy = (try? JSONDecoder().decode(AttentionPolicy.self,
                                           from: defaults.data(forKey: "alerts.policy") ?? Data())) ?? .init()
        relayAddress = defaults.string(forKey: "alerts.relay-address") ?? ""
        if let storedID = defaults.string(forKey: "alerts.device-id").flatMap(UUID.init(uuidString:)) {
            deviceID = storedID
        } else {
            deviceID = UUID()
            defaults.set(deviceID.uuidString, forKey: "alerts.device-id")
        }
    }

    var pushAvailable: Bool { pushEnvironment != nil }
    var hasHermesPairing: Bool { !hermesProfiles.isEmpty }

    private var hermesProfiles: [RemoteProfile] {
        remotes?.profiles.filter { $0.kind == .hermes && $0.isMuxPaired } ?? []
    }

    func relayInbox() async -> [RelayedAttention]? {
        guard let relay else { return [] }
        return try? await relay.inbox()
    }

    func activate() {
        RiptideNotificationDelegate.opened = { [weak self] in self?.openWorkspace?($0) }
        RiptideNotificationDelegate.received = { [weak self] in self?.preloadReply?($0) }
        RiptideNotificationDelegate.shouldPresentInForeground = { [weak self] route in
            guard let self, self.policy.delivery != .off else { return false }
            if self.visibleChat?() == route.chat { return false }
            if self.callMute?.chat == route.chat { return false }
            return true
        }
        if let pending = RiptideNotificationDelegate.pendingOpen {
            RiptideNotificationDelegate.pendingOpen = nil
            openWorkspace?(pending.0)
        }
        Task {
            var seen = Set<WorkspaceChatID>()
            for notification in await center.deliveredNotifications().sorted(by: { $0.date > $1.date }) {
                guard let route = WorkspaceChatNotification(notification), route.replyPreview != nil || route.replyLocator != nil,
                      seen.insert(route.chat).inserted else { continue }
                preloadReply?(route)
            }
        }
        RiptideNotificationDelegate.receivedToken = { [weak self] token in
            self?.token = token
            Task { await self?.syncPush() }
        }
        RiptideNotificationDelegate.failedRegistration = { [weak self] in
            self?.pushEnabled = false
            self?.message = "This build couldn’t register for push. Local alerts are still available."
        }
        if policy.delivery != .off, (relay != nil || hasHermesPairing), pushAvailable {
            Task {
                guard await self.permissionsAllowed(), self.policy.delivery != .off else { return }
                UIApplication.shared.registerForRemoteNotifications()
                if self.token != nil {
                    await self.syncPush()
                }
            }
        }
    }

    func updateLiveActivityToken(_ newToken: String?) {
        let normalized = newToken?.isEmpty == false ? newToken : nil
        guard liveActivityToken != normalized else { return }
        liveActivityToken = normalized
        guard policy.delivery != .off, policy.liveActivities, pushAvailable,
              (relay != nil || hasHermesPairing) else { return }
        Task { await syncPush() }
    }

    func setPolicy(_ value: AttentionPolicy) async {
        revision += 1
        let requestRevision = revision
        message = nil
        if value.delivery != .off && (policy.delivery == .off || value.approvals != policy.approvals || value.replies != policy.replies) {
            let permitted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true
            guard requestRevision == revision else { return }
            if !permitted { message = "Allow notifications in iOS Settings to receive alerts." }
        }
        policy = value
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: "alerts.policy") }
        if value.delivery == .off {
            center.removeAllPendingNotificationRequests()
            await syncPush()
        } else {
            activate()
            await syncPush()
        }
    }

    func pair(origin: String, bearer: String) async throws {
        guard let candidate = AttentionRelay(origin: origin, bearer: bearer) else { throw NativeVoiceError.invalidEndpoint }
        guard !changingRelay else { throw NativeVoiceError.expired }
        changingRelay = true
        defer { changingRelay = false }
        _ = try await candidate.presence()
        try Task.checkCancellation()
        revision += 1
        await registrationTask?.value
        if !relayAddress.isEmpty, let old = relay, let environment = pushEnvironment,
           old.origin != candidate.origin {
            try await old.updateDevice(id: deviceID, token: nil, environment: environment, policy: .init())
        }
        try KeychainToken.save(bearer, for: credentialID, purpose: "desktop-attention")
        relayAddress = candidate.origin.absoluteString
        defaults.set(relayAddress, forKey: "alerts.relay-address")
        message = "Private relay connected."
        changingRelay = false
        activate()
        await syncPush()
    }

    func unpair() async throws {
        guard !changingRelay else { throw NativeVoiceError.expired }
        changingRelay = true
        defer { changingRelay = false }
        revision += 1
        await registrationTask?.value
        if let relay, let environment = pushEnvironment {
            try await relay.updateDevice(id: deviceID, token: nil, environment: environment, policy: .init())
        }
        try KeychainToken.remove(credentialID, purpose: "desktop-attention")
        relayAddress = ""
        defaults.removeObject(forKey: "alerts.relay-address")
        pushEnabled = false
        message = nil
        changingRelay = false
        activate()
        await syncPush()
    }

    func beginCall(_ id: UUID, chat: WorkspaceChatID) {
        let updatePush = callMuteRoute(id, chat: chat)
        let previous = callMuteCleanup
        let renewal = updatePush.map { update in
            Task {
                await previous?.value
                while !Task.isCancelled {
                    // Finish any in-flight renewal before sending the release.
                    let refresh = Task {
                        do { try await update(true); return true }
                        catch { return false }
                    }
                    let renewed = await refresh.value
                    do { try await Task.sleep(for: .seconds(renewed ? 30 : 10)) }
                    catch { break }
                }
            }
        }
        callMute = CallMute(id: id, chat: chat, updatePush: updatePush, renewal: renewal)
    }

    func endCall(_ id: UUID) {
        guard let mute = callMute, mute.id == id else { return }
        callMute = nil
        mute.renewal?.cancel()
        guard let updatePush = mute.updatePush else { return }
        callMuteCleanup = finishVoiceInBackground {
            await mute.renewal?.value
            try? await updatePush(false)
        }
    }

    private func callMuteRoute(_ id: UUID, chat: WorkspaceChatID) -> ((Bool) async throws -> Void)? {
        guard pushAvailable else { return nil }
        if let relay {
            let deviceID = self.deviceID
            return { try await relay.setCallReplyMute(device: deviceID, call: id, chat: chat, active: $0) }
        }
        guard let profile = hermesProfiles.first(where: { $0.id.uuidString == chat.workspace }),
              let credential = remotes?.bearer(for: profile) else { return nil }
        return { try await profile.setHermesCallReplyMute(credential: credential, call: id, chat: chat, active: $0) }
    }

    private func isMutedByCall(_ entry: WorkspaceAttention) -> Bool {
        entry.reason == .reply && callMute?.chat == entry.chat
    }

    func receive(_ entry: WorkspaceAttention, appIsActive: Bool) {
        guard !appIsActive, policy.delivery != .off, !isMutedByCall(entry) else { return }
        guard !pushWorkspaces.contains(entry.chat.workspace) else { return }
        let now = Date()
        recent = recent.filter { now.timeIntervalSince($0.value) < 90 }
        guard recent[entry.id] == nil else { return }
        recent[entry.id] = now
        let current = revision
        Task {
            let presence = self.policy.delivery == .whenAway ? try? await self.relay?.presence(workspace: entry.chat.workspace) : nil
            guard self.revision == current, !self.isMutedByCall(entry),
                  self.policy.allows(entry.reason, appIsActive: false, desktop: presence) else { return }
            let content = UNMutableNotificationContent()
            content.title = "Riptide"
            content.body = entry.notificationBody
            content.sound = .default
            content.userInfo = ["workspace": entry.chat.workspace, "chat": entry.chat.chat]
            let identifier = SHA256.hash(data: Data("\(entry.chat.workspace)\n\(entry.chat.chat)\n\(entry.reason.rawValue)".utf8))
                .map { String(format: "%02x", $0) }.joined()
            try? await self.center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        }
    }

    private var pushEnvironment: String? {
        guard let environment = Bundle.main.object(forInfoDictionaryKey: "RiptidePushEnvironment") as? String,
              ["development", "production"].contains(environment) else { return nil }
        return environment
    }

    private var relay: AttentionRelay? {
        guard !relayAddress.isEmpty,
              let bearer = KeychainToken.read(credentialID, purpose: "desktop-attention") else { return nil }
        return AttentionRelay(origin: relayAddress, bearer: bearer)
    }

    private func permissionsAllowed() async -> Bool {
        let settings = await center.notificationSettings()
        return [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
    }

    private func syncPush() async {
        guard !changingRelay else { return }
        let previous = registrationTask
        let work = Task { [weak self] in
            await previous?.value
            guard let self, !self.changingRelay else { return }
            await self.writePushRegistration()
        }
        registrationTask = work
        await work.value
    }

    private struct PushRegistrationReceipt: Codable, Equatable {
        let tokenHash: String
        let liveActivityTokenHash: String
        let environment: String
        let policy: AttentionPolicy
        let preloadKeyHash: String
        let registeredAt: Date

        func matches(_ other: PushRegistrationReceipt) -> Bool {
            tokenHash == other.tokenHash
                && liveActivityTokenHash == other.liveActivityTokenHash
                && environment == other.environment
                && policy == other.policy
                && preloadKeyHash == other.preloadKeyHash
        }
    }

    private static let pushReceiptsKey = "alerts.hermes-push-receipts"
    private static let pushReceiptRefreshInterval: TimeInterval = 6 * 60 * 60

    private func loadPushReceipts() -> [String: PushRegistrationReceipt] {
        guard let data = defaults.data(forKey: Self.pushReceiptsKey),
              let decoded = try? JSONDecoder().decode([String: PushRegistrationReceipt].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func savePushReceipts(_ receipts: [String: PushRegistrationReceipt]) {
        if let data = try? JSONEncoder().encode(receipts) {
            defaults.set(data, forKey: Self.pushReceiptsKey)
        }
    }

    private static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func writePushRegistration() async {
        guard let environment = pushEnvironment else { pushEnabled = false; return }
        let current = revision
        let value = policy
        let allowed = await permissionsAllowed()
        guard current == revision else { return }
        let remoteToken = value.delivery != .off && allowed ? token : nil
        let activityToken = remoteToken != nil && value.liveActivities ? liveActivityToken : nil
        if value.delivery != .off && allowed && remoteToken == nil { return }
        if let relay {
            do {
                try await relay.updateDevice(
                    id: deviceID, token: remoteToken, environment: environment, policy: value,
                    liveActivityToken: activityToken
                )
                guard revision == current else { return }
                pushEnabled = remoteToken != nil
                if pushEnabled { message = "Push device registered with the private relay." }
            } catch {
                guard revision == current else { return }
                pushEnabled = false
                message = "Couldn’t update push. Check the private relay or use iOS Settings to turn alerts off immediately."
            }
        }
        let profiles = hermesProfiles
        guard !profiles.isEmpty else {
            pushWorkspaces = []
            if relay == nil { pushEnabled = false }
            return
        }
        let hermesToken = relay == nil ? remoteToken : nil
        let hermesActivityToken = relay == nil ? activityToken : nil
        let tokenHash = Self.sha256Hex(hermesToken ?? "")
        let activityTokenHash = Self.sha256Hex(hermesActivityToken ?? "")
        let now = Date()
        var receipts = loadPushReceipts()
        var receiptsChanged = false
        let activeIDs = Set(profiles.map { $0.id.uuidString })
        let pruned = receipts.filter { activeIDs.contains($0.key) }
        if pruned.count != receipts.count {
            receipts = pruned
            receiptsChanged = true
        }
        var registered = Set<String>()
        for profile in profiles {
            guard revision == current else { return }
            guard let credential = remotes?.bearer(for: profile) else { continue }
            let preloads = NotificationReplyStore.shared
            let preloadKey: String?
            if hermesToken != nil && value.replies {
                preloadKey = try? preloads?.prepareRoute(for: profile)
            } else {
                preloads?.removeWorkspace(profile.id)
                preloadKey = nil
            }
            let profileID = profile.id.uuidString
            let desired = PushRegistrationReceipt(
                tokenHash: tokenHash,
                liveActivityTokenHash: activityTokenHash,
                environment: environment,
                policy: value,
                preloadKeyHash: Self.sha256Hex(preloadKey ?? ""),
                registeredAt: now
            )
            if let existing = receipts[profileID],
               existing.matches(desired),
               now.timeIntervalSince(existing.registeredAt) < Self.pushReceiptRefreshInterval {
                if hermesToken != nil { registered.insert(profileID) }
                continue
            }
            do {
                try await profile.registerHermesNotifications(credential: credential, token: hermesToken,
                                                               environment: environment, policy: value,
                                                               replyPreloadKey: preloadKey,
                                                               liveActivityToken: hermesActivityToken)
                receipts[profileID] = desired
                receiptsChanged = true
                if hermesToken != nil { registered.insert(profileID) }
            } catch { continue }
        }
        if receiptsChanged {
            savePushReceipts(receipts)
        }
        guard revision == current else { return }
        pushWorkspaces = registered
        if relay == nil {
            pushEnabled = !registered.isEmpty
            if pushEnabled { message = "Push is connected to Hermes." }
            else if remoteToken != nil { message = "Couldn’t connect to Hermes push. Check the SSH host’s notification relay." }
        }
    }
}

struct WorkspaceAlertSettings: View {
    @Environment(WorkspaceAlerts.self) private var alerts
    @Environment(\.dismiss) private var dismiss
    @State private var origin = ""
    @State private var bearer = ""
    @State private var issue: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Deliver alerts", selection: binding(\.delivery)) {
                        ForEach(AttentionDelivery.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Approvals and input", isOn: binding(\.approvals))
                        .tint(nil)
                    Toggle("Replies I missed", isOn: binding(\.replies))
                        .tint(nil)
                    Toggle("Live Activity", isOn: binding(\.liveActivities))
                        .tint(nil)
                        .accessibilityIdentifier("alerts-live-activity")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Live Activity shows running agents and approval requests on your Lock Screen and Dynamic Island.")
                        if alerts.policy.liveActivities && !RiptideLiveActivityManager.shared.areLiveActivitiesEnabled() {
                            Text("Enable Live Activities for Riptide in iOS Settings to display it on the Lock Screen.")
                        }
                        Text("When I’m away keeps the Inbox current but holds alerts for workspaces you’re using on a desktop. It won’t mute other workspaces.")
                    }
                    .foregroundStyle(ChatTheme.muted)
                }
                .listRowBackground(ChatTheme.surface)
                Section {
                    TextField("Relay URL", text: $origin, prompt: Text("https://private-relay.example").foregroundStyle(ChatTheme.muted))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Relay pairing token", text: $bearer, prompt: Text("Relay pairing token").foregroundStyle(ChatTheme.muted))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(alerts.relayAddress.isEmpty ? "Connect relay" : "Update relay") {
                        update { try await alerts.pair(origin: origin, bearer: bearer); bearer = "" }
                    }
                    .disabled(busy || origin.isEmpty || bearer.isEmpty)
                    if !alerts.relayAddress.isEmpty {
                        Button("Disconnect relay", role: .destructive) {
                            update { try await alerts.unpair(); origin = "" }
                        }
                        .disabled(busy)
                    }
                } header: {
                    Text("Desktop presence")
                } footer: {
                    Text(alerts.pushAvailable
                         ? (alerts.hasHermesPairing
                            ? "Hermes can send push through your existing SSH pairing when the host relay is running."
                            : "For alerts while the app is asleep, configure push and event publishers on your private relay.")
                         : "This build can alert for live connections while iOS is still running Riptide. Alerts while the app is suspended require a push-enabled build and private relay.")
                        .foregroundStyle(ChatTheme.muted)
                }
                .listRowBackground(ChatTheme.surface)
                if let line = issue ?? alerts.message { Text(line).font(.footnote).foregroundStyle(ChatTheme.muted) }
            }
            .scrollContentBackground(.hidden)
            .background(ChatTheme.background)
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear { origin = alerts.relayAddress }
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<AttentionPolicy, Value>) -> Binding<Value> {
        Binding(get: { alerts.policy[keyPath: keyPath] }) { value in
            var newPolicy = alerts.policy
            newPolicy[keyPath: keyPath] = value
            Task { await alerts.setPolicy(newPolicy) }
        }
    }

    private func update(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do { try await work() }
            catch { issue = error.localizedDescription }
        }
    }
}
