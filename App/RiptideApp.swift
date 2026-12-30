import RiptideCore
import SwiftUI
#if DEBUG
import UIKit
#if targetEnvironment(simulator)
import UserNotifications
#endif
#endif

@main
struct RiptideApp: App {
    @UIApplicationDelegateAdaptor(RiptideNotificationDelegate.self) private var notificationDelegate
    private let roster: [AgentChatModel]
    private let preferences: UserDefaults
    private let remotes: RemoteStore
    @State private var workspace: WorkspaceState
    #if DEBUG
    @State private var seededBusyInbox = false
    #if targetEnvironment(simulator)
    @Environment(\.scenePhase) private var scenePhase
    @State private var callFixture: MoonpoolCallFixture?
    @State private var scheduledNotificationFixture = false
    #endif
    #endif

    init() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let namespace = environment["RIPTIDE_FIXTURE_NAMESPACE"].flatMap(UUID.init(uuidString:))
        let demos = environment["RIPTIDE_DEMO"] == "1" || (namespace != nil && environment["RIPTIDE_DEMO"] != "0")
        let historyDelay = Self.demoFixtureDelay(
            environment: environment,
            flag: "RIPTIDE_DELAYED_CHAT_HISTORY",
            msKey: "RIPTIDE_DELAYED_CHAT_HISTORY_MS",
            standard: .seconds(14),
            fast: .milliseconds(900)
        )
        var targets = AgentTarget.demos
        let showAntigravityDemo = demos && environment["RIPTIDE_FIXTURE_ANTIGRAVITY_DEMO"] == "1"
        let showMultiUserDemo = demos && environment["RIPTIDE_FIXTURE_MULTI_USER_DEMO"] == "1"
        let showActionCardDemo = demos && environment["RIPTIDE_FIXTURE_ACTION_CARD_DEMO"] == "1"
        let showActionCardRecoveryDemo = demos && environment["RIPTIDE_FIXTURE_ACTION_CARD_RECOVERY"] == "1"
        let showActivityTitlesDemo = demos && environment["RIPTIDE_FIXTURE_ACTIVITY_TITLES"] == "1"
        if showMultiUserDemo || showActionCardDemo || showActionCardRecoveryDemo {
            targets = [
                AgentTarget(id: "sable-socials", name: "Sable Socials", mainSessionID: "demo-sable-socials-main", cwd: "/demo")
            ]
        } else if showActivityTitlesDemo {
            targets = [
                AgentTarget(id: "socials-demo", name: "Socials Desk", mainSessionID: "demo-socials-main", cwd: "/demo",
                            activityTitle: "Daily X feed digest check"),
                AgentTarget(id: "hermes", name: "Hermes VPS", mainSessionID: "demo-hermes-main", cwd: "/demo",
                            activityTitle: "Activity title tool rollout"),
                AgentTarget(id: "finance-demo", name: "Accounts Desk", mainSessionID: "demo-finance-main", cwd: "/demo",
                            activityTitle: "Companies House director verification"),
                AgentTarget(id: "studio-demo", name: "Studio Ops", mainSessionID: "demo-studio-main", cwd: "/demo",
                            activityTitle: "Verified team mailbox setup"),
                AgentTarget(id: "openclaw", name: "Release Bot", mainSessionID: "demo-openclaw-main", cwd: "/demo")
            ]
        }
        if showAntigravityDemo {
            targets.insert(AgentTarget(id: "antigravity", name: "Hermes", mainSessionID: "demo-antigravity-main", cwd: "/demo"), at: 0)
        }
        #if targetEnvironment(simulator)
        if namespace != nil && demos && environment["RIPTIDE_MOONPOOL_CALL"] == "1",
           let target = targets.first(where: { $0.id == (environment["RIPTIDE_MOONPOOL_AGENT"] ?? "hermes") }) {
            _callFixture = State(initialValue: MoonpoolCallFixture(agentID: target.id, name: target.name))
        }
        #endif
        let base = demos ? targets.map { Self.makeDemo($0, namespace: namespace, historyDelay: historyDelay) } : []
        let busy = demos && namespace != nil && environment["RIPTIDE_BUSY_WORKSPACE"] == "1"
        roster = base + (busy ? (1...12).map { index in
            let id = "ops-\(index)"
            return Self.makeDemo(
                AgentTarget(id: id, name: "Ops \(index)", mainSessionID: "\(id)-main", cwd: "/demo/\(id)"),
                namespace: namespace,
                catalog: (1...24).map { "Incident \($0) review" })
        } : [])
        preferences = namespace.flatMap { UserDefaults(suiteName: "app.riptide.fixture.\($0.uuidString)") } ?? .standard
        #else
        let namespace: UUID? = nil
        roster = []
        preferences = .standard
        #endif
        #if DEBUG
        let remoteVault: any RemoteConnectionVaultStore
        if let keychainPrefix = environment["RIPTIDE_FIXTURE_KEYCHAIN_PREFIX"], !keychainPrefix.isEmpty {
            let scopedVault = KeychainRemoteVault(servicePrefix: keychainPrefix)
            if environment["RIPTIDE_FIXTURE_RECOVERY_KEYS"] == "1", scopedVault.allPrimaryCredentials().isEmpty {
                for _ in 0..<3 {
                    try? scopedVault.saveCredential(SSHDeviceIdentity().privateCredential, id: UUID(), purpose: nil)
                }
            }
            remoteVault = scopedVault
        } else if namespace != nil {
            if environment["RIPTIDE_FIXTURE_RECOVERY_KEYS"] == "1" {
                let seededCreds = (0..<3).map { _ in (UUID(), String?.none, SSHDeviceIdentity().privateCredential) }
                remoteVault = EphemeralRemoteVault(syncMode: .iCloudKeychain, seededCredentials: seededCreds)
            } else {
                remoteVault = EphemeralRemoteVault()
            }
        } else {
            remoteVault = KeychainRemoteVault()
        }
        remotes = RemoteStore(defaults: preferences, vault: remoteVault)
        #else
        remotes = RemoteStore(defaults: preferences, vault: KeychainRemoteVault())
        #endif
        let state = WorkspaceState(roster: roster, remotes: remotes,
                                   defaults: preferences, avatarNamespace: namespace)
        #if DEBUG
        if environment["RIPTIDE_INITIAL_TAB"] == "jobs" {
            state.showSidebar(.jobs)
        } else if environment["RIPTIDE_FIXTURE_JOBS_DEMO"] == "1" {
            state.openMainChat("hermes")
        }
        #endif
        _workspace = State(initialValue: state)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if workspace.needsFirstAgent {
                    FirstAgentOnboarding(remotes: remotes)
                } else {
                    WorkspaceNavigation(workspace: workspace)
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            .fullScreenCover(isPresented: Binding(
                get: { callFixture != nil }, set: { if !$0 { callFixture = nil } }
            )) {
                if let callFixture {
                    AgentCallScreen(call: callFixture, agentID: callFixture.agentID, context: nil,
                                    accessibilityPrefix: "native-voice", minimize: { self.callFixture = nil }) {
                        EmptyView()
                    }
                }
            }
            #endif
            .environment(workspace.avatars)
            .modifier(MoonpoolAppearance())
            .defaultAppStorage(preferences)
            .task {
                workspace.warmAllWorkspaces()
                await seedBusyInbox()
            }
            #if DEBUG && targetEnvironment(simulator)
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .background, !scheduledNotificationFixture,
                      let rawMarkdown = ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_NOTIFICATION_MARKDOWN"],
                      !rawMarkdown.isEmpty else { return }
                scheduledNotificationFixture = true
                let entry = WorkspaceAttention(
                    chat: WorkspaceChatID(workspace: "hermes", chat: "demo-hermes-main"),
                    title: "Hermes",
                    reason: .reply,
                    replyText: rawMarkdown
                )
                let content = UNMutableNotificationContent()
                content.title = "Riptide"
                content.body = entry.notificationBody
                content.sound = .default
                content.userInfo = ["workspace": entry.chat.workspace, "chat": entry.chat.chat]
                let request = UNNotificationRequest(
                    identifier: "riptide-fixture-notification-preview",
                    content: content,
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1.5, repeats: false)
                )
                UNUserNotificationCenter.current().add(request)
            }
            #endif
        }
    }

    @MainActor
    private func seedBusyInbox() async {
        #if DEBUG
        guard !seededBusyInbox,
              ProcessInfo.processInfo.environment["RIPTIDE_BUSY_INBOX"] == "1" else { return }
        seededBusyInbox = true
        for model in roster where model.target.id.hasPrefix("ops-") {
            await model.showMain()
            model.submit("Show an approval")
        }
        #endif
    }

    #if DEBUG
    private static func demoFixtureDelay(
        environment: [String: String],
        flag: String,
        msKey: String,
        standard: Duration,
        fast: Duration
    ) -> Duration {
        let fastMode = environment["RIPTIDE_DEMO_FAST_DELAYS"] == "1"
        if let ms = environment[msKey].flatMap(Int.init), ms > 0 {
            let explicit = Duration.milliseconds(ms)
            return fastMode ? min(explicit, fast) : explicit
        }
        guard environment[flag] == "1" else { return .zero }
        return fastMode ? fast : standard
    }

    private static func makeDemo(_ target: AgentTarget, namespace: UUID?, catalog: [String] = [],
                                 historyDelay: Duration = .zero) -> AgentChatModel {
        var directory = URL.applicationSupportDirectory.appending(path: "RiptideFixtures", directoryHint: .isDirectory)
        if let id = namespace {
            directory.append(path: id.uuidString, directoryHint: .isDirectory)
        }
        let file = directory.appending(path: "\(target.id).json")
        do {
            let pairingDemo = target.id == "hermes" && AgentPairingFixture.isEnabled
            let progressDemo = ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_ASSISTANT_PROGRESS"] == "1"
            let observedTurnDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_OBSERVED_TURN"] == "1"
            let compactionDemo = (target.id == "hermes" || target.id == "antigravity")
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_CONTEXT_COMPACTION"] == "1"
            let antigravityDemo = target.id == "antigravity"
            let shoppingDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_SHOPPING_DEMO"] == "1"
            let inlinePurchaseDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_INLINE_PURCHASE_DEMO"] == "1"
            let multiUserDemo = target.id == "sable-socials"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_MULTI_USER_DEMO"] == "1"
            let actionCardDemo = target.id == "sable-socials"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_ACTION_CARD_DEMO"] == "1"
            let actionCardRecoveryDemo = target.id == "sable-socials"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_ACTION_CARD_RECOVERY"] == "1"
            let nativeDemoShowcase = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_NATIVE_DEMO"] == "1"
            let browserDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_BROWSER_DEMO"] == "1"
            let signetOAuthDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_SIGNET_OAUTH_DEMO"] == "1"
            let cronMandateDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_CRON_MANDATE_DEMO"] == "1"
            let jobsDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_JOBS_DEMO"] == "1"
            let chatImageDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_CHAT_IMAGE_DEMO"] == "1"
            let longHistoryDemo = target.id == "hermes"
                && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_LONG_HISTORY"] == "1"
            let fixtureLocalSender = (multiUserDemo || actionCardDemo || actionCardRecoveryDemo)
                ? (ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_LOCAL_SENDER"] ?? "Skye")
                : nil
            let environment = ProcessInfo.processInfo.environment
            let transport = try FixtureTransport(target: target, file: file, catalog: catalog,
                                                historyDelay: historyDelay,
                                                catalogDelay: Self.demoFixtureDelay(
                                                    environment: environment,
                                                    flag: "RIPTIDE_DELAYED_CHAT_CATALOG",
                                                    msKey: "RIPTIDE_DELAYED_CHAT_CATALOG_MS",
                                                    standard: .seconds(5),
                                                    fast: .milliseconds(800)
                                                ),
                                                imageDelay: Self.demoFixtureDelay(
                                                    environment: environment,
                                                    flag: "RIPTIDE_DELAYED_CHAT_IMAGES",
                                                    msKey: "RIPTIDE_DELAYED_CHAT_IMAGES_MS",
                                                    standard: .seconds(4),
                                                    fast: .milliseconds(700)
                                                ),
                                                jobsDelay: Self.demoFixtureDelay(
                                                    environment: environment,
                                                    flag: "RIPTIDE_DELAYED_JOBS",
                                                    msKey: "RIPTIDE_DELAYED_JOBS_MS",
                                                    standard: .seconds(4),
                                                    fast: .milliseconds(700)
                                                ),
                                                usageDelay: Self.demoFixtureDelay(
                                                    environment: environment,
                                                    flag: "RIPTIDE_DELAYED_USAGE",
                                                    msKey: "RIPTIDE_DELAYED_USAGE_MS",
                                                    standard: .seconds(4),
                                                    fast: .milliseconds(700)
                                                ),
                                                signetDelay: Self.demoFixtureDelay(
                                                    environment: environment,
                                                    flag: "RIPTIDE_DELAYED_SIGNET",
                                                    msKey: "RIPTIDE_DELAYED_SIGNET_MS",
                                                    standard: .seconds(4),
                                                    fast: .milliseconds(700)
                                                ),
                                                pairingDemo: pairingDemo,
                                                progressDemo: progressDemo, observedTurnDemo: observedTurnDemo,
                                                compactionDemo: compactionDemo,
                                                antigravityDemo: antigravityDemo,
                                                shoppingDemo: shoppingDemo,
                                                inlinePurchaseDemo: inlinePurchaseDemo,
                                                multiUserDemo: multiUserDemo,
                                                actionCardDemo: actionCardDemo,
                                                actionCardRecoveryDemo: actionCardRecoveryDemo,
                                                nativeDemoShowcase: nativeDemoShowcase,
                                                browserDemo: browserDemo,
                                                signetOAuthDemo: signetOAuthDemo,
                                                cronMandateDemo: cronMandateDemo,
                                                jobsDemo: jobsDemo,
                                                chatImageDemo: chatImageDemo,
                                                longHistoryDemo: longHistoryDemo,
                                                localSender: fixtureLocalSender,
                                                purchaseScreenshotData: (shoppingDemo || inlinePurchaseDemo) ? Self.fixtureCheckoutScreenshotPNG() : nil,
                                                chatImageData: chatImageDemo ? Self.fixtureChatImagePNG() : nil,
                                                timeoutOnSteer: target.id == "hermes"
                                                    && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_TIMEOUT_ON_STEER"] == "1",
                                                reportsContextOnLoad:
                                                    ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_OMIT_CONTEXT_ON_LOAD"] != "1")
            let useCache = namespace != nil && ProcessInfo.processInfo.environment["RIPTIDE_FIXTURE_USE_CACHE"] == "1"
            if useCache {
                let cacheWorkspace = namespace.map { "fixture-\($0.uuidString)-\(target.id)" } ?? "fixture-\(target.id)"
                let historyCache = ChatHistoryCache(workspace: cacheWorkspace)
                let snapshotCache = WorkspaceSnapshotCache(workspace: cacheWorkspace)
                let cachedTransport = transport
                return AgentChatModel(target: target, historyCache: historyCache, snapshotCache: snapshotCache,
                                      initialLocalSender: fixtureLocalSender, connect: {
                    ACPClient(transport: cachedTransport)
                })
            }
            return AgentChatModel(target: target, client: ACPClient(transport: transport),
                                  initialLocalSender: fixtureLocalSender)
        } catch {
            return AgentChatModel(target: target, unavailable: "Saved demo chats could not be opened.")
        }
    }

    private static func fixtureChatImagePNG() -> Data? {
        let size = CGSize(width: 800, height: 600)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.pngData { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            let colors = [
                UIColor(red: 0.04, green: 0.11, blue: 0.18, alpha: 1).cgColor,
                UIColor(red: 0.11, green: 0.25, blue: 0.34, alpha: 1).cgColor,
                UIColor(red: 0.44, green: 0.68, blue: 0.72, alpha: 1).cgColor,
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.58, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            UIColor(red: 0.75, green: 0.96, blue: 0.94, alpha: 0.85).setFill()
            cg.fillEllipse(in: CGRect(x: 520, y: 92, width: 120, height: 120))
            UIColor(red: 0.03, green: 0.09, blue: 0.14, alpha: 0.72).setFill()
            cg.fill(CGRect(x: 0, y: 390, width: size.width, height: 210))
            UIColor(red: 0.72, green: 0.94, blue: 0.92, alpha: 0.28).setFill()
            cg.fill(CGRect(x: 495, y: 404, width: 170, height: 12))
            cg.fill(CGRect(x: 520, y: 432, width: 120, height: 8))
            cg.fill(CGRect(x: 545, y: 454, width: 70, height: 6))
        }
    }

    private static func fixtureCheckoutScreenshotPNG() -> Data? {
        let size = CGSize(width: 780, height: 520)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.pngData { ctx in
            let cg = ctx.cgContext
            UIColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1).setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            // Browser chrome bar
            UIColor(red: 0.13, green: 0.15, blue: 0.18, alpha: 1).setFill()
            cg.fill(CGRect(x: 0, y: 0, width: size.width, height: 54))
            let urlBar = UIBezierPath(roundedRect: CGRect(x: 24, y: 12, width: size.width - 48, height: 30), cornerRadius: 8)
            UIColor(red: 0.21, green: 0.24, blue: 0.28, alpha: 1).setFill()
            urlBar.fill()
            ("🔒  https://www.amazon.co.uk/gp/buy/spc/handlers/display.html" as NSString).draw(
                at: CGPoint(x: 38, y: 19),
                withAttributes: [
                    .font: UIFont.monospacedSystemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: UIColor(white: 0.92, alpha: 1)
                ]
            )

            // Main checkout card
            let cardRect = CGRect(x: 24, y: 74, width: 472, height: 422)
            UIColor.white.setFill()
            UIBezierPath(roundedRect: cardRect, cornerRadius: 14).fill()
            UIColor(white: 0.88, alpha: 1).setStroke()
            UIBezierPath(roundedRect: cardRect, cornerRadius: 14).stroke()

            ("Review your order" as NSString).draw(
                at: CGPoint(x: 44, y: 94),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 22, weight: .bold),
                    .foregroundColor: UIColor(white: 0.1, alpha: 1)
                ]
            )
            ("Delivery: Tomorrow, 8am – 1pm · Prime" as NSString).draw(
                at: CGPoint(x: 44, y: 128),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 14, weight: .semibold),
                    .foregroundColor: UIColor(red: 0.04, green: 0.48, blue: 0.31, alpha: 1)
                ]
            )

            // Product row
            let thumbRect = CGRect(x: 44, y: 164, width: 96, height: 96)
            UIColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1).setFill()
            UIBezierPath(roundedRect: thumbRect, cornerRadius: 10).fill()
            ("AP" as NSString).draw(
                at: CGPoint(x: 72, y: 194),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 26, weight: .bold),
                    .foregroundColor: UIColor(white: 0.35, alpha: 1)
                ]
            )
            ("AeroPress Original Coffee Maker" as NSString).draw(
                at: CGPoint(x: 156, y: 168),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 16, weight: .semibold),
                    .foregroundColor: UIColor(white: 0.1, alpha: 1)
                ]
            )
            ("Clear · Includes 100 paper micro-filters\nQty: 1  ·  Sold by Amazon UK" as NSString).draw(
                at: CGPoint(x: 156, y: 194),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .regular),
                    .foregroundColor: UIColor(white: 0.42, alpha: 1)
                ]
            )
            ("£34.99" as NSString).draw(
                at: CGPoint(x: 156, y: 236),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .bold),
                    .foregroundColor: UIColor(white: 0.1, alpha: 1)
                ]
            )

            // Shipping & Payment
            UIColor(white: 0.9, alpha: 1).setFill()
            cg.fill(CGRect(x: 44, y: 282, width: 432, height: 1))
            ("Shipping address\n221B Baker St, London NW1 6XE" as NSString).draw(
                at: CGPoint(x: 44, y: 300),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 14, weight: .regular),
                    .foregroundColor: UIColor(white: 0.2, alpha: 1)
                ]
            )
            ("Payment method\nVisa ending in 4242" as NSString).draw(
                at: CGPoint(x: 44, y: 364),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 14, weight: .regular),
                    .foregroundColor: UIColor(white: 0.2, alpha: 1)
                ]
            )

            // Right summary panel
            let summaryRect = CGRect(x: 514, y: 74, width: 242, height: 274)
            UIColor.white.setFill()
            UIBezierPath(roundedRect: summaryRect, cornerRadius: 14).fill()
            UIColor(white: 0.88, alpha: 1).setStroke()
            UIBezierPath(roundedRect: summaryRect, cornerRadius: 14).stroke()

            let ctaRect = CGRect(x: 532, y: 94, width: 206, height: 42)
            UIColor(red: 1.0, green: 0.85, blue: 0.08, alpha: 1).setFill()
            UIBezierPath(roundedRect: ctaRect, cornerRadius: 21).fill()
            ("Place your order" as NSString).draw(
                at: CGPoint(x: 576, y: 106),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                    .foregroundColor: UIColor(white: 0.08, alpha: 1)
                ]
            )

            ("Items:               £34.99\nPostage & Packing:   £0.00" as NSString).draw(
                at: CGPoint(x: 532, y: 158),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular),
                    .foregroundColor: UIColor(white: 0.32, alpha: 1)
                ]
            )
            UIColor(white: 0.9, alpha: 1).setFill()
            cg.fill(CGRect(x: 532, y: 214, width: 206, height: 1))
            ("Order Total:" as NSString).draw(
                at: CGPoint(x: 532, y: 232),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 16, weight: .bold),
                    .foregroundColor: UIColor(red: 0.69, green: 0.15, blue: 0.02, alpha: 1)
                ]
            )
            ("£34.99" as NSString).draw(
                at: CGPoint(x: 672, y: 232),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold),
                    .foregroundColor: UIColor(red: 0.69, green: 0.15, blue: 0.02, alpha: 1)
                ]
            )
        }
    }
    #endif
}
